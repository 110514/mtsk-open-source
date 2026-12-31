//
//  JSRuntime.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation
import JavaScriptCore
import libxml2
import SwiftSoup
import zlib
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Legado 通知名称（书源管理操作）

extension Notification.Name {
    /// 请求禁用书源（由 JSRuntime/验证码浏览器发出，由 App 层监听执行）
    static let legadoDisableSourceRequested = Notification.Name("legado.disableSourceRequested")
    /// 请求删除书源（由 JSRuntime/验证码浏览器发出，由 App 层监听执行）
    static let legadoDeleteSourceRequested = Notification.Name("legado.deleteSourceRequested")
}

struct JSRuntimeEvaluationHooks {
    /// Caller-owned runtime objects for this evaluation. Native URL re-entry
    /// must retain these references while it materializes a nested AnalyzeUrl
    /// context; otherwise a standalone Android RuleData scope is silently
    /// replaced by a fresh dictionary-only parameter object.
    let runtimeParams: LegadoRuntimeParams?
    let setContent: ((Any, String?) -> Void)?
    let setResult: ((Any) -> Void)?
    let setBaseURL: ((String?) -> Void)?
    let setRedirectURL: ((String) -> Void)?
    let javaGetString: ((LegadoJavaGetterRequest) -> String)?
    let javaGetStringList: ((LegadoJavaGetterRequest) -> [Any]?)?
    let javaGetElement: ((String) -> Any?)?
    let javaGetElements: ((String) -> [Any])?
    /// Optional caller-owned synchronous refresh path.  A refresh invoked
    /// from a native bridge is already inside the current JSContext; callers
    /// that can safely re-enter on that same thread use this hook instead of
    /// starting a second task which would wait on the current realm lock.
    let refreshTocURL: ((String, String, [String: String]) -> String?)?
    /// Android `BaseSource.login()`: runs the source's loginUrl script in a
    /// new BaseSource evaluation. The caller owns that nested evaluation; a
    /// thrown error becomes the JavaScript exception of `source.login()`.
    let sourceLogin: (() throws -> Void)?
    /// HttpTTS `loginCheckJs` retry hook (`java.getResponse()`), preserving raw binary bytes in Swift.
    let javaGetResponse: (([String: String]) throws -> [String: Any])?
    /// HttpTTS `loginCheckJs` generic synchronous WebSocket hook (`java.webSocket`).
    /// Takes a JSON request string and returns a JSON result string.
    let javaWebSocket: ((String) throws -> String)?
    /// HttpTTS `loginCheckJs` base64 audio override hook (`java.setResponseBase64`).
    /// Only set during HTTP TTS synthesis; nil elsewhere so the call fails closed.
    let javaSetResponseBase64: ((String, String?) throws -> Void)?
    /// Batch content context (Android BatchContentContext) for `java.cacheContent`.
    let batchContext: BatchContentContext?

    init(
        runtimeParams: LegadoRuntimeParams? = nil,
        setContent: ((Any, String?) -> Void)? = nil,
        setResult: ((Any) -> Void)? = nil,
        setBaseURL: ((String?) -> Void)? = nil,
        setRedirectURL: ((String) -> Void)? = nil,
        javaGetString: ((LegadoJavaGetterRequest) -> String)? = nil,
        javaGetStringList: ((LegadoJavaGetterRequest) -> [Any]?)? = nil,
        javaGetElement: ((String) -> Any?)? = nil,
        javaGetElements: ((String) -> [Any])? = nil,
        refreshTocURL: ((String, String, [String: String]) -> String?)? = nil,
        sourceLogin: (() throws -> Void)? = nil,
        javaGetResponse: (([String: String]) throws -> [String: Any])? = nil,
        javaWebSocket: ((String) throws -> String)? = nil,
        javaSetResponseBase64: ((String, String?) throws -> Void)? = nil,
        batchContext: BatchContentContext? = nil
    ) {
        self.runtimeParams = runtimeParams
        self.setContent = setContent
        self.setResult = setResult
        self.setBaseURL = setBaseURL
        self.setRedirectURL = setRedirectURL
        self.javaGetString = javaGetString
        self.javaGetStringList = javaGetStringList
        self.javaGetElement = javaGetElement
        self.javaGetElements = javaGetElements
        self.refreshTocURL = refreshTocURL
        self.sourceLogin = sourceLogin
        self.javaGetResponse = javaGetResponse
        self.javaWebSocket = javaWebSocket
        self.javaSetResponseBase64 = javaSetResponseBase64
        self.batchContext = batchContext
    }
}

// MARK: - K4b-1 expired queued-task fast-drop (internal test hooks only)
//
// K4b-1 scope: drop queued tasks whose caller deadline already passed before
// they start executing JS. A task that already entered JavaScriptCore cannot
// be interrupted (JSC has no preemption); its side effects remain. This
// differs from Android Rhino, which observes instruction count and aborts on
// coroutine cancellation. iOS only guarantees: expired-but-not-started tasks
// never create/reuse a JSContext, never run script, never pollute the realm.

enum JSRuntimeDiagnosticEventKind: String, Sendable {
    case submitted
    case workerStarted
    case realmLockRequested
    case realmLockAcquired
    case jsStarted
    case jsFinished
    case timerCallbackStarted
    case timeoutDelivered
    case callerCompleted
    case executionFinished
    case realmCreated
    case realmEvicted
}

struct JSRuntimeDiagnosticEvent: Sendable {
    let timestampNanos: UInt64
    let scheduledDeadlineNanos: UInt64?
    let taskId: String
    let realmKey: String?
    let realmGeneration: UInt64?
    let kind: JSRuntimeDiagnosticEventKind
    let detail: String?

    init(
        timestampNanos: UInt64 = DispatchTime.now().uptimeNanoseconds,
        scheduledDeadlineNanos: UInt64? = nil,
        taskId: String,
        realmKey: String? = nil,
        realmGeneration: UInt64? = nil,
        kind: JSRuntimeDiagnosticEventKind,
        detail: String? = nil
    ) {
        self.timestampNanos = timestampNanos
        self.scheduledDeadlineNanos = scheduledDeadlineNanos
        self.taskId = taskId
        self.realmKey = realmKey
        self.realmGeneration = realmGeneration
        self.kind = kind
        self.detail = detail
    }
}

protocol JSRuntimeDiagnosticObserver: AnyObject, Sendable {
    func recordEvent(_ event: JSRuntimeDiagnosticEvent)
}

/// 复用 `ScriptExecutionCancellation` 作为异步求值取消令牌。
typealias JSRuntimeEvaluationCancellation = ScriptExecutionCancellation

/// Immutable caller deadline for one async evaluate() task. Checked at
/// worker start, after realm-lock acquisition, before evaluateScript, and
/// before returning success. evaluateSync() never carries a deadline.
struct JSTaskDeadline: Sendable {
    let deadlineNanos: UInt64
    let timeoutSeconds: TimeInterval
    let cancellation: JSRuntimeEvaluationCancellation?

    init(deadlineNanos: UInt64, timeoutSeconds: TimeInterval,
         cancellation: JSRuntimeEvaluationCancellation? = nil) {
        self.deadlineNanos = deadlineNanos
        self.timeoutSeconds = timeoutSeconds
        self.cancellation = cancellation
    }

    var isExpired: Bool {
        DispatchTime.now().uptimeNanoseconds >= deadlineNanos
    }

    func checkNotExpired() throws {
        try cancellation?.checkCancellation()
        if isExpired {
            throw ReaderError.jsTimeout("\(timeoutSeconds)s")
        }
    }
}

final class JSRuntime: @unchecked Sendable, MemoryPressureReleasable {
    private let environment: AppEnvironment
    private let cryptoBridge: CryptoBridge
    private let cookieManager: CookieManager
    private let cacheFileManager: CacheFileManager
    private let httpTransport: LegadoHTTPTransport?
    private let httpBridgeHandler: ((URLRequest, Bool, Bool) throws -> (HTTPURLResponse, Data))?
    /// Low-level Jsoup-compatible bridge used by java.get/head/post.  These
    /// calls intentionally bypass AnalyzeURL so their raw body, headers,
    /// redirect policy, and response shape remain independent of source URL
    /// options.
    private let lowLevelHTTPBridgeHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    private let logHandler: ((String) -> Void)?
    private let verificationCoordinator: SourceBrowserVerificationCoordinator
    private let stateLock = NSRecursiveLock()
    private let httpCallbackQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "mtsk.js.runtime.http"
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    // MARK: - K4b-1 fast-drop diagnostics (test-only, internal)

    private let diagnosticObserverLock = NSLock()
    private var _diagnosticObserver: (any JSRuntimeDiagnosticObserver)?
    var diagnosticObserver: (any JSRuntimeDiagnosticObserver)? {
        get {
            diagnosticObserverLock.lock()
            defer { diagnosticObserverLock.unlock() }
            return _diagnosticObserver
        }
        set {
            diagnosticObserverLock.lock()
            defer { diagnosticObserverLock.unlock() }
            _diagnosticObserver = newValue
        }
    }

    @inline(__always)
    var isDiagnosticActive: Bool {
        diagnosticObserverLock.lock()
        defer { diagnosticObserverLock.unlock() }
        return _diagnosticObserver != nil
    }

    private static let diagnosticTaskIdLock = NSLock()
    private static var diagnosticTaskIdCounter: UInt64 = 0
    static func nextDiagnosticTaskId() -> String {
        diagnosticTaskIdLock.lock()
        defer { diagnosticTaskIdLock.unlock() }
        diagnosticTaskIdCounter &+= 1
        return "t-\(diagnosticTaskIdCounter)"
    }

    func recordDiagnostic(
        taskId: String,
        realmKey: String? = nil,
        realmGeneration: UInt64? = nil,
        scheduledDeadlineNanos: UInt64? = nil,
        kind: JSRuntimeDiagnosticEventKind,
        detail: String? = nil
    ) {
        guard let observer = diagnosticObserver else { return }
        observer.recordEvent(
            JSRuntimeDiagnosticEvent(
                scheduledDeadlineNanos: scheduledDeadlineNanos,
                taskId: taskId,
                realmKey: realmKey,
                realmGeneration: realmGeneration,
                kind: kind,
                detail: detail
            )
        )
    }

    /// Clamp caller timeout to a finite range before converting to
    /// nanoseconds/milliseconds. Guards against NaN/infinity/huge values
    /// trapping on UInt64/Int conversion.
    private static func sanitizedJSTimeout(_ raw: TimeInterval) -> TimeInterval {
        guard raw.isFinite else { return 3.0 }
        return min(max(raw, 0.1), 3600)
    }

    // MARK: - Cache Size Limits (P0: prevent memory leaks)

    /// Maximum number of entries in scriptCache
    private let maxScriptCacheSize = 200
    /// Maximum number of entries per source in legadoVariables
    private let maxLegadoVariablesPerSource = 100
    /// Maximum number of sources in legadoVariables
    private let maxLegadoVariablesSources = 50
    /// Maximum number of object scopes retained for direct book/chapter field
    /// mutations.  Object fields use a separate store from java.put/get so a
    /// script changing `book.name` cannot accidentally become a Java variable.
    private let maxLegadoObjectFieldScopes = 50
    private let maxLegadoObjectFieldsPerScope = 100
    /// Maximum number of entries in sourceVariables
    private let maxSourceVariablesSize = 200
    /// Maximum number of source-created extraction directories retained as capabilities
    private let maxSourceArchiveDirectories = 32
    /// Default for sources without a device-binding contract.
    private let sourceSessionIdentifier = UUID().uuidString

    private var scriptCache: [String: String] = [:]
    private var scriptCacheAccessStamps: [String: Int] = [:]
    private var scriptCacheAccessClock = 0
    private let htmlXPathParser = HTMLXPathParser()
    private var legadoVariables: [String: [String: String]] = [:]
    private var legadoVariablesAccessStamps: [String: Int] = [:]
    private var legadoVariablesAccessClock = 0
    private var legadoVariableEntryAccessStamps: [String: [String: Int]] = [:]
    private var legadoVariableEntryAccessClock = 0
    private var legadoObjectFields: [String: [String: String]] = [:]
    private var legadoObjectFieldGenerations: [String: UInt64] = [:]
    private static let legadoObjectFieldGenerationLock = NSLock()
    private static var legadoObjectFieldGeneration: UInt64 = 0

    private static func withModelObjectLocks(
        _ objects: ArraySlice<LegadoRuntimeModelObject>,
        _ body: () -> Void
    ) {
        guard let first = objects.first else { return body() }
        first.withLock { withModelObjectLocks(objects.dropFirst(), body) }
    }

    private static func nextLegadoObjectFieldGeneration() -> UInt64 {
        legadoObjectFieldGenerationLock.lock()
        defer { legadoObjectFieldGenerationLock.unlock() }
        legadoObjectFieldGeneration += 1
        return legadoObjectFieldGeneration
    }

    private var legadoObjectFieldAccessStamps: [String: Int] = [:]
    private var legadoObjectFieldAccessClock = 0
    private var sourceVariables: [String: String] = [:]
    private var sourceVariablesAccessStamps: [String: Int] = [:]
    private var sourceVariablesAccessClock = 0
    private struct SourceEvaluationScope {
        let key: String
        let name: String
        let properties: LegadoSourcePropertyStore

        init(key: String, name: String) {
            self.key = key
            self.name = name
            properties = key.isEmpty ? LegadoSourcePropertyStore() : .shared
        }
    }

    /// The bound scope controls credentials and properties used by native bridges.
    private var sourceScopesByContext: [ObjectIdentifier: [SourceEvaluationScope]] = [:]
    private var sourceArchiveDirectories: Set<String> = []
    private var sourceArchiveDirectoryOrder: [String] = []
    private var nativeRedirectingHTTPSession: URLSession?
    private var nativeNonRedirectingHTTPSession: URLSession?
    /// Hook callbacks are installed once per JSContext and dispatch through
    /// the current evaluation session. This lets a persistent jsLib realm
    /// retain JavaScript functions without retaining one AnalyzeRule state.
    private let evaluationHooksLock = NSRecursiveLock()
    private var evaluationHooksByContext: [ObjectIdentifier: [JSRuntimeEvaluationHooks]] = [:]
    private var deadlinesByContext: [ObjectIdentifier: [JSTaskDeadline]] = [:]
    private let urlNormalizer = URLNormalizer()
    private var reusableContextPool: [PooledContext] = []
    private let maxReusableContextPoolSize = 2
    private var reusableContextCreationCount = 0

    var reusableContextPoolCount: Int {
        locked { reusableContextPool.count }
    }

    var reusableContextMissCount: Int {
        locked { reusableContextCreationCount }
    }

#if DEBUG
    /// 测试用：当前实例仍持有的池化 JSContext（普通池 + jsLib 共享 realm）快照。
    /// 不保留调用方引用，便于测试用弱引用分别观测 JSContext/VM 与 JSRuntime 是否释放。
    func debugRetainedContexts() -> [JSContext] {
        var contexts = locked { reusableContextPool.map(\.context) }
        let realms = locked { Array(jsLibRealms.values) }
        for realm in realms {
            realm.lock.lock()
            if let context = realm.pooledContext?.context {
                contexts.append(context)
            }
            realm.lock.unlock()
        }
        return contexts
    }
#endif

    private var jsLibRealms: [String: JSLibRealm] = [:]
    private var jsLibRealmAccessClock = 0
    private let maxJSLibContextPoolSize = 8
    /// All request options from the JS bridge are normalized by this runtime.
    /// The evaluator is weakly bound back to this JSRuntime only for executing
    /// option.js/dynamic-header scripts, so the request runtime itself has no
    /// JSRuntime dependency. Dynamic source headers use a fresh context so a
    /// nested header evaluation cannot overwrite bindings in an outer shared
    /// jsLib realm.
    private func makeAnalyzeURLScriptEvaluator(
        useSharedJSLibRealm: Bool
    ) -> LegadoScriptEvaluator {
        LegadoScriptEvaluator(executionContext: .analyzeURL) { [weak self] script, result, params in
            guard let self else {
                throw ReaderError.javaScriptExecutionFailed("JS runtime unavailable")
            }
            let analyzer = LegadoRuleAnalyzer(
                htmlXPathParser: self.htmlXPathParser,
                jsonPathParser: JSONPathParser(),
                javaScriptRuntime: self,
                urlNormalizer: self.urlNormalizer
            )
            return try analyzer.evaluateLegadoJS(
                script: script,
                result: result,
                params: params,
                executionContext: .analyzeURL,
                useSharedJSLibRealm: useSharedJSLibRealm
            )
        }
    }

    private lazy var analyzeURLRuntime: LegadoAnalyzeURLRuntime = {
        LegadoAnalyzeURLRuntime(
            urlNormalizer: urlNormalizer,
            scriptEvaluator: makeAnalyzeURLScriptEvaluator(useSharedJSLibRealm: true),
            headerScriptEvaluator: makeAnalyzeURLScriptEvaluator(useSharedJSLibRealm: false),
            cookieManager: cookieManager
        )
    }()

    /// Values belong to exactly one pooled JSContext. Cache a factory rather
    /// than the rule function so arguments.callee and function-local state
    /// receive a fresh function object on every invocation.
    /// NSCache key over a Swift String. Bridging a large non-ASCII script to NSString makes
    /// every hash/isEqual rebuild UTF-16 breadcrumbs; hashing and comparing the native UTF-8
    /// storage once is far cheaper (it was ~10% of a 1928-chapter TOC parse).
    final class ScriptCacheKey: NSObject {
        let text: String
        private let cachedHash: Int
        private let byteCount: Int

        // Canonically equivalent scripts with different UTF-8 compile separately;
        // byte-identical scripts still share one cache entry.
        init(_ text: String) {
            var t = text
            t.makeContiguousUTF8()
            let count = t.utf8.count
            self.text = t
            self.byteCount = count
            var hasher = Hasher()
            Self.withUTF8Bytes(of: t) { hasher.combine(bytes: $0) }
            hasher.combine(count)
            self.cachedHash = hasher.finalize()
        }

        override var hash: Int { cachedHash }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? ScriptCacheKey else { return false }
            if other === self { return true }
            guard other.cachedHash == cachedHash, other.byteCount == byteCount else { return false }
            guard byteCount > 0 else { return true }
            return Self.withUTF8Bytes(of: text) { lhs in
                Self.withUTF8Bytes(of: other.text) { rhs in
                    memcmp(lhs.baseAddress!, rhs.baseAddress!, byteCount) == 0
                }
            }
        }

        private static func withUTF8Bytes<Result>(
            of text: String,
            _ body: (UnsafeRawBufferPointer) -> Result
        ) -> Result {
            if let result = text.utf8.withContiguousStorageIfAvailable({
                body(UnsafeRawBufferPointer($0))
            }) {
                return result
            }
            return Array(text.utf8).withUnsafeBufferPointer {
                body(UnsafeRawBufferPointer($0))
            }
        }
    }

    /// NSCache 在 App 进入后台、收到内存告警时会在主线程上清空自己。直接存 JSValue 的话，就由主线程释放它，
    /// 而 `-[JSValue dealloc]` 要先拿这个 VM 的 JSLock：另一条线程上的脚本正同步等网络（java.ajax）时一直占着锁。
    /// SE 实测（2026-10-31，书山聚合详情请求卡 8 秒时切到后台）主线程在进入后台的回调里等锁超过 10 秒，
    /// 被系统看门狗杀掉（0x8BADF00D，scene-update watchdog）。包一层：被清出时把 JSValue 交给后台串行队列去释放，
    /// 主线程不等锁。命中、容量与成本都不变。
    final class CachedJSValue {
        static let releaseQueue = DispatchQueue(label: "com.mantou.mtsk.js-value-release", qos: .utility)
        let value: JSValue
        init(_ value: JSValue) { self.value = value }
        deinit {
            let value = value
            Self.releaseQueue.async { withExtendedLifetime(value) {} }
        }
    }

    private final class CompiledWrapperFactories {
        let values = NSCache<ScriptCacheKey, CachedJSValue>()
        init() {
            values.countLimit = 64
            values.totalCostLimit = 2 * 1_024 * 1_024
        }
    }

    private final class JSLibStringValueCache {
        var key: String?
        /// The exact text `value` was made from. The realm key is MD5 of the bytes, but the
        /// `jsLibContextKey` memo compares with `String ==`, which treats canonically
        /// equivalent texts as equal. A cached value is reused only for identical bytes.
        var text: String?
        var value: JSValue?
    }

    /// Byte-exact equality; Swift `String ==` folds canonically equivalent Unicode.
    private static func utf8BytesEqual(_ lhs: String, _ rhs: String) -> Bool {
        if let result = lhs.utf8.withContiguousStorageIfAvailable({ left in
            rhs.utf8.withContiguousStorageIfAvailable { right in
                left.count == right.count && (left.count == 0 || memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0)
            }
        }), let equal = result {
            return equal
        }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }

    private struct PooledContext {
        let wrapperFactories = CompiledWrapperFactories()
        let jsLibStringValue = JSLibStringValueCache()
        let context: JSContext
        /// Precompiled cleanup closure for `reusableContextPool` (`nil` for persistent `JSLibRealm`).
        /// Removes non-baseline globals and restores overwritten baseline bindings (`java`, `cache`,
        /// `__queryTTFObject`); returns `false` if a script left an unremovable or irrestorable mutation.
        let cleanupFunction: CachedJSValue?
    }

    /// Persistent context and serialization belong to one jsLib identity.
    /// The registry metadata is protected by stateLock; pooledContext and
    /// activeEvaluations are only touched while the realm lock is held (or
    /// while stateLock is held during registry selection).
    private static let realmGenerationLock = NSLock()
    private static var realmGenerationCounter: UInt64 = 0
    private static func nextRealmGeneration() -> UInt64 {
        realmGenerationLock.lock()
        defer { realmGenerationLock.unlock() }
        realmGenerationCounter &+= 1
        return realmGenerationCounter
    }

    private final class JSLibRealm {
        let key: String
        let generation: UInt64
        let lock = NSRecursiveLock()
        var pooledContext: PooledContext?
        var activeEvaluations = 0
        var lastAccess = 0
        /// Evaluations running in pooledContext on the thread that holds the
        /// lock; above 1 while a rule re-enters its own realm.
        var reentryDepth = 0

        init(key: String, generation: UInt64) {
            self.key = key
            self.generation = generation
        }
    }

    /// Handler for WebView JS bridge operations (java.webView, java.webViewGetOverrideUrl, etc.)
    /// This is a simple struct to hold the result of webview operations
    struct WebViewResult: Sendable {
        var source: String = ""
        var finalURL: String = ""
        var overrideURL: String = ""
    }

    struct WebViewRequest: Sendable {
        let html: String
        let url: String
        let js: String
        let sourceRegex: String?
        let overrideURLRegex: String?
        /// The source bound to the calling script; picks its cookie partition.
        var sourceKey: String? = nil
        /// Request headers to carry into the WebView (already credential-sanitized
        /// by the caller); empty for plain `java.webView` calls.
        var headers: [String: String] = [:]
        var forbidCookie: Bool = false
        /// Extra wait before evaluating `js`, e.g. for a challenge page to
        /// write its cookie and finish reloading.
        var jsDelay: TimeInterval = 0
    }

    private final class WebViewResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = WebViewResult()

        func set(_ newValue: WebViewResult) {
            lock.lock()
            value = newValue
            lock.unlock()
        }

        func get() -> WebViewResult {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private final class SourceBrowserContinuationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<SourceBrowserVerificationOutcome, Never>?

        init(_ continuation: CheckedContinuation<SourceBrowserVerificationOutcome, Never>) {
            self.continuation = continuation
        }

        func resume(_ result: SourceBrowserVerificationOutcome) {
            lock.lock()
            guard let continuation else {
                lock.unlock()
                return
            }
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: result)
        }
    }

    /// 前台弹窗仲裁钩子（由装配层注入）：返回 `false` 表示前台已有登录弹窗，禁止抢占呈现。
    var canPresentVerificationBrowser: (@MainActor () -> Bool)?

    /// 测试或定制容器可注入同步浏览器验证呈现器；默认使用 `SourceBrowserViewController`。
    var verificationBrowserPresenter: (@MainActor (SourceBrowserVerificationRequest) async -> SourceBrowserVerificationOutcome)?

    /// Async handler for WebView JS execution - set by the app container
    var webViewHandler: (@MainActor (_ request: WebViewRequest) async -> WebViewResult)?

    /// Synchronous hook for java.refreshTocUrl(). The handler is installed by
    /// DependencyContainer and should only be invoked from the JS background queue.
    var refreshTocURLHandler: ((_ sourceKey: String, _ bookURL: String, _ book: [String: String]) -> String?)?

    struct ToastRequest: Sendable, Equatable {
        let message: String
        let isLong: Bool
        /// Native-bound identity of the calling source; nil outside a source.
        let sourceKey: String?
    }

    /// Host sink for java.toast()/java.longToast() (Android `toastOnUi`).
    /// Called synchronously on the JS queue: implementations must only hand
    /// the request off, never block.
    var toastHandler: ((ToastRequest) -> Void)?

    /// Archive manager for file extraction
    private let archiveManager: ArchiveManager
    private let ttfRegistry = TTFQueryRegistry()

    init(
        environment: AppEnvironment,
        cryptoBridge: CryptoBridge,
        cookieManager: CookieManager = .shared,
        cacheFileManager: CacheFileManager = .shared,
        archiveManager: ArchiveManager = .shared,
        httpTransport: LegadoHTTPTransport? = nil,
        httpBridgeHandler: ((URLRequest, Bool, Bool) throws -> (HTTPURLResponse, Data))? = nil,
        lowLevelHTTPBridgeHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))? = nil,
        logHandler: ((String) -> Void)? = nil,
        verificationCoordinator: SourceBrowserVerificationCoordinator = .shared
    ) {
        self.environment = environment
        self.cryptoBridge = cryptoBridge
        self.cookieManager = cookieManager
        self.cacheFileManager = cacheFileManager
        self.archiveManager = archiveManager
        // Default runtimes use the same cookie/redirect boundary as app-
        // injected runtimes. An explicit fixture bridge keeps its own path.
        self.httpTransport = httpTransport ?? (httpBridgeHandler == nil
            ? LegadoHTTPTransport(timeout: environment.requestTimeout, cookieManager: cookieManager)
            : nil)
        self.httpBridgeHandler = httpBridgeHandler
        self.lowLevelHTTPBridgeHandler = lowLevelHTTPBridgeHandler
        self.logHandler = logHandler
        self.verificationCoordinator = verificationCoordinator
        MemoryPressureCoordinator.shared.register(self)
    }

    deinit {
        MemoryPressureCoordinator.shared.unregister(self)
        nativeRedirectingHTTPSession?.finishTasksAndInvalidate()
        nativeNonRedirectingHTTPSession?.finishTasksAndInvalidate()
    }

    func evaluate(
        script: String,
        config: [String: Any],
        params: [String: Any],
        result: Any?,
        diagnosticTaskId: String? = nil
    ) async throws -> Any {
        let cancellation = JSRuntimeEvaluationCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let timeout = Self.sanitizedJSTimeout(environment.javaScriptTimeout)
                let isDiag = isDiagnosticActive
                // Test labels travel via this internal parameter, never via
                // caller-controlled `config` fields.
                let taskId = diagnosticTaskId ?? (isDiag ? Self.nextDiagnosticTaskId() : "")
                let realmKey = isDiag ? jsLibContextKey(config: config) : nil
                let deadlineNanos = DispatchTime.now().uptimeNanoseconds &+ UInt64(timeout * 1_000_000_000)
                let scheduledDeadlineNanos: UInt64? = isDiag ? deadlineNanos : nil
                let taskDeadline = JSTaskDeadline(deadlineNanos: deadlineNanos, timeoutSeconds: timeout, cancellation: cancellation)

                if isDiag {
                    recordDiagnostic(
                        taskId: taskId,
                        realmKey: realmKey,
                        scheduledDeadlineNanos: scheduledDeadlineNanos,
                        kind: .submitted
                    )
                }

                let evaluation = ScriptAsyncCompletion<Any>(continuation)
                cancellation.addObserver {
                    evaluation.finish(.failure(CancellationError()))
                }
                let timeoutWorkItem = DispatchWorkItem {
                    if isDiag {
                        self.recordDiagnostic(
                            taskId: taskId,
                            realmKey: realmKey,
                            scheduledDeadlineNanos: scheduledDeadlineNanos,
                            kind: .timerCallbackStarted
                        )
                    }
                    let didResume = evaluation.finish(.failure(ReaderError.jsTimeout("\(timeout)s")))
                    // 取消观察者也会尝试结束调用，先让超时结果取得完成权。
                    if didResume { cancellation.cancel() }
                    if didResume, isDiag {
                        self.recordDiagnostic(
                            taskId: taskId,
                            realmKey: realmKey,
                            scheduledDeadlineNanos: scheduledDeadlineNanos,
                            kind: .timeoutDelivered
                        )
                        self.recordDiagnostic(
                            taskId: taskId,
                            realmKey: realmKey,
                            scheduledDeadlineNanos: scheduledDeadlineNanos,
                            kind: .callerCompleted,
                            detail: "timeout"
                        )
                    }
                }
                evaluation.setTimeoutWorkItem(timeoutWorkItem)
                ScriptWorkerPool.shared.submit({
                    if isDiag {
                        self.recordDiagnostic(
                            taskId: taskId,
                            realmKey: realmKey,
                            scheduledDeadlineNanos: scheduledDeadlineNanos,
                            kind: .workerStarted
                        )
                    }

                    if cancellation.isCancelled { return }

                    // Checkpoint 1: drop tasks already expired before the worker runs.
                    if taskDeadline.isExpired {
                        if isDiag {
                            self.recordDiagnostic(
                                taskId: taskId,
                                realmKey: realmKey,
                                scheduledDeadlineNanos: scheduledDeadlineNanos,
                                kind: .executionFinished,
                                detail: "fastDrop:workerStart"
                            )
                        }
                        let didResume = evaluation.finish(.failure(ReaderError.jsTimeout("\(timeout)s")))
                        if didResume, isDiag {
                            self.recordDiagnostic(
                                taskId: taskId,
                                realmKey: realmKey,
                                scheduledDeadlineNanos: scheduledDeadlineNanos,
                                kind: .callerCompleted,
                                detail: "timeout:fastDrop"
                            )
                        }
                        return
                    }

                    do {
                        let value = try autoreleasepool {
                            try self.evaluateSynchronously(
                                script: script,
                                config: config,
                                params: params,
                                result: result,
                                deadline: taskDeadline,
                                diagnosticTaskId: isDiag ? taskId : nil
                            )
                        }
                        try cancellation.checkCancellation()
                        // Checkpoint 4: re-arbitrate before returning success so a
                        // late timer does not report an over-budget success.
                        // Known limit: a script already running inside JSC is NOT
                        // interrupted; only queued/not-started work is dropped.
                        if taskDeadline.isExpired {
                            throw ReaderError.jsTimeout("\(timeout)s")
                        }
                        let didResume = evaluation.finish(.success(value))
                        if isDiag {
                            if didResume {
                                self.recordDiagnostic(
                                    taskId: taskId,
                                    realmKey: realmKey,
                                    scheduledDeadlineNanos: scheduledDeadlineNanos,
                                    kind: .callerCompleted,
                                    detail: "success"
                                )
                            } else {
                                self.recordDiagnostic(
                                    taskId: taskId,
                                    realmKey: realmKey,
                                    scheduledDeadlineNanos: scheduledDeadlineNanos,
                                    kind: .executionFinished,
                                    detail: "resultDiscarded:success"
                                )
                            }
                        }
                    } catch {
                        let didResume = evaluation.finish(.failure(error))
                        if isDiag {
                            if didResume {
                                self.recordDiagnostic(
                                    taskId: taskId,
                                    realmKey: realmKey,
                                    scheduledDeadlineNanos: scheduledDeadlineNanos,
                                    kind: .callerCompleted,
                                    detail: "error:\(error)"
                                )
                            } else {
                                self.recordDiagnostic(
                                    taskId: taskId,
                                    realmKey: realmKey,
                                    scheduledDeadlineNanos: scheduledDeadlineNanos,
                                    kind: .executionFinished,
                                    detail: "resultDiscarded:error:\(error)"
                                )
                            }
                        }
                    }
                }, cancellation: cancellation)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + .milliseconds(Int(timeout * 1000)),
                    execute: timeoutWorkItem
                )
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    func evaluateSync(
        script: String,
        config: [String: Any],
        params: [String: Any],
        result: Any?,
        hooks: JSRuntimeEvaluationHooks? = nil,
        useSharedJSLibRealm: Bool = true
    ) throws -> Any {
        // Swift task workers do not guarantee a pool drain between rules.
        // Autoreleased JSValues retain their context/VM even after a fresh or
        // failed context leaves our registry. Drain at the evaluation boundary;
        // converted output and deliberately pooled contexts retain their owners.
        try autoreleasepool {
            try ScriptWorkerPool.checkCurrentCancellation()
            return try evaluateSynchronously(
                script: script,
                config: config,
                params: params,
                result: result,
                hooks: hooks,
                useSharedJSLibRealm: useSharedJSLibRealm
            )
        }
    }

    func legadoVariable(sourceKey: String, for key: String) -> String? {
        let sourceKey = normalizedSourceKey(sourceKey)
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        return locked {
            guard let bucket = legadoVariables[sourceKey] else { return nil }
            touchLegadoVariablesSource(sourceKey)
            touchLegadoVariableEntry(sourceKey: sourceKey, key: normalized)
            return bucket[normalized]
        }
    }

    /// Returns a copy of one Android-like variable scope. This is used only
    /// when a completed TOC chapter is materialized into its persistent
    /// ChapterItem; ordinary java.get/get callers continue to use the scoped
    /// lookup above.
    func legadoVariableSnapshot(sourceKey: String) -> [String: String] {
        let sourceKey = normalizedSourceKey(sourceKey)
        guard !sourceKey.isEmpty else { return [:] }
        return locked {
            guard let bucket = legadoVariables[sourceKey] else { return [:] }
            touchLegadoVariablesSource(sourceKey)
            for key in bucket.keys {
                touchLegadoVariableEntry(sourceKey: sourceKey, key: key)
            }
            return bucket
        }
    }

    /// Seeds the current Content chapter scope from variables captured by the
    /// ChapterItem handoff. The values remain in the current chapter scope;
    /// they are never promoted to the source or book namespace.
    func seedLegadoVariables(sourceKey: String, values: [String: String]) {
        for (key, value) in values {
            setLegadoVariable(sourceKey: sourceKey, key: key, value: value)
        }
    }

    /// Replaces one Android-like variable scope with the current snapshot.
    /// An empty snapshot is meaningful: it clears values left by an earlier
    /// Content evaluation instead of merging with that stale state.
    func replaceLegadoVariables(sourceKey: String, values: [String: String]) {
        resetLegadoVariableScope(sourceKey: sourceKey)
        seedLegadoVariables(sourceKey: sourceKey, values: values)
    }

    /// Starts a fresh Android-like variable bucket for a newly materialized
    /// TOC chapter. Chapter scope IDs are stable across a refresh, so the
    /// existing bucket must be removed before the chapter rules run; values
    /// from a previous parse must not leak into the new BookChapter.
    func resetLegadoVariableScope(sourceKey: String) {
        let sourceKey = normalizedSourceKey(sourceKey)
        guard !sourceKey.isEmpty else { return }
        locked {
            legadoVariables.removeValue(forKey: sourceKey)
            legadoVariablesAccessStamps.removeValue(forKey: sourceKey)
            legadoVariableEntryAccessStamps.removeValue(forKey: sourceKey)
        }
    }

    func setLegadoVariable(sourceKey: String, key: String, value: String) {
        let sourceKey = normalizedSourceKey(sourceKey)
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        return locked {
            if legadoVariables[sourceKey] == nil,
               legadoVariables.count >= maxLegadoVariablesSources,
               let oldestSourceKey = oldestLegadoVariablesSourceKey() {
                legadoVariables.removeValue(forKey: oldestSourceKey)
                legadoVariablesAccessStamps.removeValue(forKey: oldestSourceKey)
                legadoVariableEntryAccessStamps.removeValue(forKey: oldestSourceKey)
            }

            var bucket = legadoVariables[sourceKey] ?? [:]

            while bucket[normalized] == nil,
                  bucket.count >= maxLegadoVariablesPerSource,
                  let oldestKey = oldestLegadoVariableEntryKey(sourceKey: sourceKey) {
                bucket.removeValue(forKey: oldestKey)
                legadoVariableEntryAccessStamps[sourceKey]?.removeValue(forKey: oldestKey)
            }

            bucket[normalized] = value
            legadoVariables[sourceKey] = bucket
            touchLegadoVariablesSource(sourceKey)
            touchLegadoVariableEntry(sourceKey: sourceKey, key: normalized)
        }
    }

    @discardableResult
    func removeLegadoVariable(sourceKey: String, key: String) -> Bool {
        let sourceKey = normalizedSourceKey(sourceKey)
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        return locked {
            guard var bucket = legadoVariables[sourceKey], bucket[normalized] != nil else {
                return false
            }
            bucket.removeValue(forKey: normalized)
            legadoVariables[sourceKey] = bucket.isEmpty ? nil : bucket
            legadoVariableEntryAccessStamps[sourceKey]?.removeValue(forKey: normalized)
            if bucket.isEmpty {
                legadoVariablesAccessStamps.removeValue(forKey: sourceKey)
                legadoVariableEntryAccessStamps.removeValue(forKey: sourceKey)
            }
            return true
        }
    }

    @discardableResult
    private func removeSourceVariable(sourceKey: String) -> Bool {
        locked {
            let key = normalizedSourceKey(sourceKey)
            guard sourceVariables[key] != nil else { return false }
            sourceVariables.removeValue(forKey: key)
            sourceVariablesAccessStamps.removeValue(forKey: key)
            return true
        }
    }

    /// Returns the persisted direct-property values for one Android rule-data
    /// object. Values are encoded individually so numbers, booleans, arrays
    /// and null survive a new JavaScriptCore evaluation without becoming
    /// strings. The scope is already authorized by the native bridge caller.
    private func legadoObjectFieldsJSON(scopeID: String) -> String {
        let normalizedScope = normalizedSourceKey(scopeID)
        guard !normalizedScope.isEmpty else { return "{}" }
        return locked {
            guard let bucket = legadoObjectFields[normalizedScope], !bucket.isEmpty else {
                return "{}"
            }
            var object: [String: Any] = [:]
            for (key, encodedValue) in bucket {
                guard let data = encodedValue.data(using: .utf8),
                      let value = try? JSONSerialization.jsonObject(
                          with: data,
                          options: [.fragmentsAllowed]
                      ) else {
                    object[key] = encodedValue
                    continue
                }
                object[key] = value
            }
            guard JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object),
                  let json = String(data: data, encoding: .utf8) else {
                return "{}"
            }
            touchLegadoObjectFieldScope(normalizedScope)
            return json
        }
    }

    /// Returns the typed direct-property values for a model object so the
    /// native runtime model can observe mutations made by JavaScript after an
    /// evaluation completes.
    func legadoObjectFieldSnapshot(scopeID: String) -> [String: Any] {
        guard let data = legadoObjectFieldsJSON(scopeID: scopeID).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            return [:]
        }
        return dictionary
    }

    /// Pull direct-property mutations made by the active JS evaluation back
    /// into its caller-owned model objects before a native bridge re-enters
    /// AnalyzeUrl. The normal post-evaluation sync is too late for a script
    /// such as `source.header = ...; java.ajax(...)`: AnalyzeUrl must observe
    /// the same mutable BookSource instance during that nested request.
    func refreshRuntimeModelObjects(from params: LegadoRuntimeParams) {
        let sourceKey = params.source.bookSourceUrl
        let objects: [(LegadoRuntimeModelObject, String)] = [
            (params.modelObjects.source, "\(sourceKey)::source-object::"),
            (params.modelObjects.book, "\(sourceKey)::book-object::"),
            (params.modelObjects.chapter, "\(sourceKey)::chapter-object::")
        ] + (params.modelObjects.ruleData.map {
            [($0, "\(sourceKey)::rule-data-object::")]
        } ?? [])
        // Keep bucket JSON and generations coherent while preserving entry order.
        locked {
            let entries = objects.compactMap { object, prefix -> (object: LegadoRuntimeModelObject, scopeID: String, generation: UInt64)? in
                let scopeID = normalizedSourceKey(prefix + object.identity)
                guard let bucket = legadoObjectFields[scopeID], !bucket.isEmpty,
                      let generation = legadoObjectFieldGenerations[scopeID] else { return nil }
                return (object, scopeID, generation)
            }
            var fingerprints: [ObjectIdentifier: [LegadoRuntimeModelObject.RuntimeFieldStamp]] = [:]
            for entry in entries {
                fingerprints[ObjectIdentifier(entry.object), default: []].append(
                    LegadoRuntimeModelObject.RuntimeFieldStamp(scopeID: entry.scopeID, generation: entry.generation)
                )
            }
            // Two runtimes can share one model object but not this runtime's lock. Hold
            // every involved object's lock (always in the same order, so two runtimes
            // cannot deadlock) from the stamp comparison to the stamp write: the stamp
            // then always describes the values that are actually installed.
            var seen = Set<ObjectIdentifier>()
            let involved = entries.map(\.object)
                .filter { seen.insert(ObjectIdentifier($0)).inserted }
                .sorted { ObjectIdentifier($0) < ObjectIdentifier($1) }
            Self.withModelObjectLocks(involved[...]) {
                var unchangedObjects = Set<ObjectIdentifier>()
                for entry in entries {
                    let identity = ObjectIdentifier(entry.object)
                    if let fingerprint = fingerprints[identity],
                       entry.object.appliedRuntimeFieldStamp == fingerprint {
                        unchangedObjects.insert(identity)
                    }
                }
                // This is the only model writer; replaying the same bucket sequence is idempotent.
                for entry in entries {
                    if unchangedObjects.contains(ObjectIdentifier(entry.object)) {
                        touchLegadoObjectFieldScope(entry.scopeID)
                        continue
                    }
                    for (key, value) in legadoObjectFieldSnapshot(scopeID: entry.scopeID) {
                        entry.object.setValue(value, forKey: key)
                    }
                }
                for entry in entries where !unchangedObjects.contains(ObjectIdentifier(entry.object)) {
                    if let fingerprint = fingerprints.removeValue(forKey: ObjectIdentifier(entry.object)) {
                        entry.object.appliedRuntimeFieldStamp = fingerprint
                    }
                }
            }
        }
    }

    /// Persists one direct property from a JavaScriptCore setter. The value is
    /// supplied as JSON by the bootstrap so its original JS type is retained.
    private func setLegadoObjectField(
        scopeID: String,
        key: String,
        encodedValue: String
    ) -> Bool {
        let normalizedScope = normalizedSourceKey(scopeID)
        let normalizedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedScope.isEmpty,
              !normalizedKey.isEmpty,
              let data = encodedValue.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil else {
            return false
        }
        return locked {
            if legadoObjectFields[normalizedScope] == nil,
               legadoObjectFields.count >= maxLegadoObjectFieldScopes,
               let oldest = legadoObjectFieldAccessStamps.min(by: { $0.value < $1.value })?.key {
                legadoObjectFields.removeValue(forKey: oldest)
                legadoObjectFieldGenerations.removeValue(forKey: oldest)
                legadoObjectFieldAccessStamps.removeValue(forKey: oldest)
            }
            var bucket = legadoObjectFields[normalizedScope] ?? [:]
            if bucket[normalizedKey] == nil,
               bucket.count >= maxLegadoObjectFieldsPerScope,
               let oldestKey = bucket.keys.first {
                bucket.removeValue(forKey: oldestKey)
            }
            bucket[normalizedKey] = encodedValue
            legadoObjectFields[normalizedScope] = bucket
            legadoObjectFieldGenerations[normalizedScope] = Self.nextLegadoObjectFieldGeneration()
            touchLegadoObjectFieldScope(normalizedScope)
            return true
        }
    }

    private func touchLegadoObjectFieldScope(_ scopeID: String) {
        legadoObjectFieldAccessClock &+= 1
        legadoObjectFieldAccessStamps[scopeID] = legadoObjectFieldAccessClock
    }

    private func touchLegadoVariablesSource(_ sourceKey: String) {
        legadoVariablesAccessClock &+= 1
        legadoVariablesAccessStamps[sourceKey] = legadoVariablesAccessClock
    }

    private func oldestLegadoVariablesSourceKey() -> String? {
        legadoVariablesAccessStamps.min(by: { $0.value < $1.value })?.key
    }

    private func touchLegadoVariableEntry(sourceKey: String, key: String) {
        legadoVariableEntryAccessClock &+= 1
        var stamps = legadoVariableEntryAccessStamps[sourceKey] ?? [:]
        stamps[key] = legadoVariableEntryAccessClock
        legadoVariableEntryAccessStamps[sourceKey] = stamps
    }

    private func oldestLegadoVariableEntryKey(sourceKey: String) -> String? {
        legadoVariableEntryAccessStamps[sourceKey]?.min(by: { $0.value < $1.value })?.key
    }

    private static let rhinoContextCompatibilityScript = """
    (function (g) {
      if (!Object.prototype.hasOwnProperty.call(g, "__legadoNativeProxy")) {
        Object.defineProperty(g, "__legadoNativeProxy", {
          value: typeof g.Proxy === "function" ? g.Proxy : null,
          enumerable: false,
          configurable: false,
          writable: false
        });
      }
      if (!String.prototype.__legadoReplaceAllPatched) {
        var nativeReplaceAll = String.prototype.replaceAll;
        Object.defineProperty(String.prototype, "replaceAll", {
          value: function (pattern, replacement) {
            if (pattern instanceof RegExp && !pattern.global) {
              var flags = String(pattern.flags || "");
              if (flags.indexOf("g") === -1) flags += "g";
              return String(this).replace(new RegExp(pattern.source, flags), replacement);
            }
            if (typeof nativeReplaceAll === "function") {
              return nativeReplaceAll.call(this, pattern, replacement);
            }
            return String(this).split(String(pattern)).join(String(replacement));
          },
          enumerable: false,
          configurable: true,
          writable: true
        });
        Object.defineProperty(String.prototype, "__legadoReplaceAllPatched", {
          value: true,
          enumerable: false,
          configurable: false,
          writable: false
        });
      }
    })(typeof globalThis !== "undefined" ? globalThis : this);
    """

    private func makeContext() throws -> JSContext {
        guard let ctx = JSContext() else {
            throw ReaderError.javaScriptExecutionFailed("JavaScriptCore unavailable")
        }
        injectNativeBridges(into: ctx)
        injectEvaluationHookBridges(into: ctx)
        ctx.evaluateScript(Self.bootstrapScript)
        ctx.evaluateScript(Self.rhinoContextCompatibilityScript)
        return ctx
    }

    private func setActiveDeadline(_ deadline: JSTaskDeadline?, for context: JSContext) {
        let contextID = ObjectIdentifier(context)
        evaluationHooksLock.lock()
        if let deadline {
            deadlinesByContext[contextID, default: []].append(deadline)
        } else if var stack = deadlinesByContext[contextID] {
            _ = stack.popLast()
            if stack.isEmpty {
                deadlinesByContext.removeValue(forKey: contextID)
            } else {
                deadlinesByContext[contextID] = stack
            }
        }
        evaluationHooksLock.unlock()
    }

    func registerActiveDeadline(_ deadline: JSTaskDeadline?, for context: JSContext) -> (() -> Void)? {
        guard let deadline else { return nil }
        setActiveDeadline(deadline, for: context)
        return { self.setActiveDeadline(nil, for: context) }
    }

    func currentDeadline(for context: JSContext) -> JSTaskDeadline? {
        evaluationHooksLock.lock()
        let deadline = deadlinesByContext[ObjectIdentifier(context)]?.last
        evaluationHooksLock.unlock()
        return deadline
    }

    private func setActiveEvaluationHooks(_ hooks: JSRuntimeEvaluationHooks?, for context: JSContext) {
        let contextID = ObjectIdentifier(context)
        evaluationHooksLock.lock()
        if let hooks {
            evaluationHooksByContext[contextID, default: []].append(hooks)
        } else if var stack = evaluationHooksByContext[contextID] {
            _ = stack.popLast()
            if stack.isEmpty {
                evaluationHooksByContext.removeValue(forKey: contextID)
            } else {
                evaluationHooksByContext[contextID] = stack
            }
        }
        evaluationHooksLock.unlock()
    }

    private func currentEvaluationHooks(for context: JSContext) -> JSRuntimeEvaluationHooks? {
        evaluationHooksLock.lock()
        let hooks = evaluationHooksByContext[ObjectIdentifier(context)]?.last
        evaluationHooksLock.unlock()
        return hooks
    }

    /// Install hook entry points once per context. The JavaScript functions
    /// retained by a shared jsLib therefore resolve the current evaluation
    /// session instead of capturing the first AnalyzeRule state forever.
    private func injectEvaluationHookBridges(into context: JSContext) {
        let nativeSetContent: @convention(block) (JSValue?, JSValue?) -> Void = { [weak self] value, baseURL in
            guard let self,
                  let context = JSContext.current(),
                  let hooks = self.currentEvaluationHooks(for: context) else { return }
            hooks.setContent?(self.bridgeValue(value), self.bridgeString(baseURL))
        }
        let nativeSetResult: @convention(block) (JSValue?) -> Void = { [weak self] value in
            guard let self,
                  let context = JSContext.current(),
                  let hooks = self.currentEvaluationHooks(for: context) else { return }
            hooks.setResult?(self.bridgeValue(value))
        }
        let nativeSetBaseURL: @convention(block) (JSValue?) -> Void = { [weak self] value in
            guard let self,
                  let context = JSContext.current(),
                  let hooks = self.currentEvaluationHooks(for: context) else { return }
            hooks.setBaseURL?(self.bridgeString(value))
        }
        let nativeSetRedirectURL: @convention(block) (JSValue?) -> Void = { [weak self] value in
            guard let self,
                  let context = JSContext.current(),
                  let hooks = self.currentEvaluationHooks(for: context),
                  let redirectURL = self.bridgeString(value) else { return }
            hooks.setRedirectURL?(redirectURL)
        }
        context.setObject(nativeSetContent, forKeyedSubscript: "_nativeLegadoSetContent" as NSString)
        context.setObject(nativeSetResult, forKeyedSubscript: "_nativeLegadoSetResult" as NSString)
        context.setObject(nativeSetBaseURL, forKeyedSubscript: "_nativeLegadoSetBaseURL" as NSString)
        context.setObject(nativeSetRedirectURL, forKeyedSubscript: "_nativeLegadoSetRedirectURL" as NSString)

        let nativeJavaGetString: @convention(block) (String) -> JSValue? = { [weak self] payload in
            guard let self,
                  let context = JSContext.current(),
                  let javaGetString = self.currentEvaluationHooks(for: context)?.javaGetString else { return nil }
            let value = javaGetString(self.javaGetterRequest(
                payloadJSON: payload,
                defaultUnescape: true
            ))
            return self.jsValue(from: value, in: context)
        }
        let nativeJavaGetStringList: @convention(block) (String) -> JSValue? = { [weak self] payload in
            guard let self,
                  let context = JSContext.current(),
                  let javaGetStringList = self.currentEvaluationHooks(for: context)?.javaGetStringList else { return nil }
            let value = javaGetStringList(self.javaGetterRequest(
                payloadJSON: payload,
                defaultUnescape: false
            ))
            return self.jsValue(from: value, in: context)
        }
        let nativeJavaGetElement: @convention(block) (JSValue?) -> JSValue? = { [weak self] ruleValue in
            guard let self,
                  let context = JSContext.current(),
                  let javaGetElement = self.currentEvaluationHooks(for: context)?.javaGetElement else { return nil }
            let value = javaGetElement(self.bridgeString(ruleValue) ?? "")
            return self.jsValue(from: value, in: context, markJSONProviderObjects: true)
        }
        let nativeJavaGetElements: @convention(block) (JSValue?) -> JSValue? = { [weak self] ruleValue in
            guard let self,
                  let context = JSContext.current(),
                  let javaGetElements = self.currentEvaluationHooks(for: context)?.javaGetElements else { return nil }
            let value = javaGetElements(self.bridgeString(ruleValue) ?? "")
            return self.jsValue(from: value, in: context, markJSONProviderObjects: true)
        }
        context.setObject(nativeJavaGetString, forKeyedSubscript: "_nativeJavaGetString" as NSString)
        context.setObject(nativeJavaGetStringList, forKeyedSubscript: "_nativeJavaGetStringList" as NSString)
        context.setObject(nativeJavaGetElement, forKeyedSubscript: "_nativeJavaGetElement" as NSString)
        context.setObject(nativeJavaGetElements, forKeyedSubscript: "_nativeJavaGetElements" as NSString)

        // Returns nil on success, or the failure text for the JavaScript
        // wrapper to throw, like the response bridges' error envelope.
        let nativeSourceLogin: @convention(block) () -> String? = { [weak self] in
            guard let self, let context = JSContext.current() else { return nil }
            guard let sourceLogin = self.currentEvaluationHooks(for: context)?.sourceLogin else {
                return "source.login is unavailable in this evaluation"
            }
            do {
                try sourceLogin()
                return nil
            } catch ReaderError.javaScriptExecutionFailed(let message) {
                return message
            } catch {
                return error.localizedDescription
            }
        }
        context.setObject(nativeSourceLogin, forKeyedSubscript: "_nativeSourceLogin" as NSString)

        let nativeJavaGetResponse: @convention(block) (JSValue?) -> JSValue? = { [weak self] headersValue in
            guard let self, let context = JSContext.current() else { return nil }
            guard let javaGetResponse = self.currentEvaluationHooks(for: context)?.javaGetResponse else {
                return self.jsValue(from: ["__error": "java.getResponse is unavailable in this evaluation"], in: context)
            }
            var headers: [String: String] = [:]
            if let dict = headersValue?.toDictionary() {
                for (k, v) in dict {
                    headers[String(describing: k)] = String(describing: v)
                }
            }
            do {
                let payload = try javaGetResponse(headers)
                return self.jsValue(from: payload, in: context)
            } catch {
                return self.jsValue(from: ["__error": error.localizedDescription], in: context)
            }
        }
        context.setObject(nativeJavaGetResponse, forKeyedSubscript: "_nativeJavaGetResponse" as NSString)

        // Generic synchronous WebSocket bridge (`java.webSocket`): takes a JSON
        // request string and returns a JSON result string. Unavailable outside
        // HttpTTS loginCheckJs evaluation, failing closed.
        let nativeJavaWebSocket: @convention(block) (String) -> String = { [weak self] requestJSON in
            guard let self, let context = JSContext.current() else {
                return "{\"ok\":false,\"status\":0,\"error\":\"java.webSocket is unavailable in this evaluation\"}"
            }
            guard let javaWebSocket = self.currentEvaluationHooks(for: context)?.javaWebSocket else {
                return "{\"ok\":false,\"status\":0,\"error\":\"java.webSocket is unavailable in this evaluation\"}"
            }
            do {
                return try javaWebSocket(requestJSON)
            } catch {
                let escaped = error.localizedDescription
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                    .replacingOccurrences(of: "\n", with: "\\n")
                    .replacingOccurrences(of: "\r", with: "\\r")
                return "{\"ok\":false,\"status\":0,\"error\":\"\(escaped)\"}"
            }
        }
        context.setObject(nativeJavaWebSocket, forKeyedSubscript: "_nativeJavaWebSocket" as NSString)
        // Returns nil on success, or the failure text for the JavaScript
        // wrapper to throw, like the source-login bridge above.
        let nativeJavaSetResponseBase64: @convention(block) (JSValue?, JSValue?) -> String? = { [weak self] base64Value, contentTypeValue in
            guard let self, let context = JSContext.current() else {
                return "java.setResponseBase64 is unavailable in this evaluation"
            }
            guard let javaSetResponseBase64 = self.currentEvaluationHooks(for: context)?.javaSetResponseBase64 else {
                return "java.setResponseBase64 is unavailable in this evaluation"
            }
            let base64 = self.bridgeString(base64Value) ?? ""
            let contentType = self.bridgeString(contentTypeValue)
            do {
                try javaSetResponseBase64(base64, contentType)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        context.setObject(nativeJavaSetResponseBase64, forKeyedSubscript: "_nativeJavaSetResponseBase64" as NSString)

    }

    private static let pooledContextCleanupFactoryScript = """
    (function(g) {
        var preserved = Object.create(null);
        var baselineValues = Object.create(null);
        var baselineKeys = Object.getOwnPropertyNames(g);
        for (var i = 0; i < baselineKeys.length; i++) {
            var k = baselineKeys[i];
            preserved[k] = true;
            try { baselineValues[k] = g[k]; } catch (_) {}
        }
        return function() {
            var clean = true;
            var keys = Object.getOwnPropertyNames(g);
            for (var j = 0; j < keys.length; j++) {
                var key = keys[j];
                if (!preserved[key]) {
                    try {
                        if (!delete g[key]) { clean = false; }
                    } catch (_) { clean = false; }
                }
            }
            if (typeof Object.getOwnPropertySymbols === "function") {
                var symbols = Object.getOwnPropertySymbols(g);
                for (var s = 0; s < symbols.length; s++) {
                    try {
                        if (!delete g[symbols[s]]) { clean = false; }
                    } catch (_) { clean = false; }
                }
            }
            for (var m = 0; m < baselineKeys.length; m++) {
                var bk = baselineKeys[m];
                try {
                    if (!Object.is(g[bk], baselineValues[bk])) {
                        g[bk] = baselineValues[bk];
                        if (!Object.is(g[bk], baselineValues[bk])) { clean = false; }
                    }
                } catch (_) { clean = false; }
            }
            return clean;
        };
    })(this)
    """

    private func makePooledContext(includeCleanup: Bool) -> PooledContext? {
        guard let context = try? makeContext() else { return nil }
        guard includeCleanup else {
            return PooledContext(context: context, cleanupFunction: nil)
        }
        guard let cleanup = context.evaluateScript(Self.pooledContextCleanupFactoryScript),
              context.exception == nil,
              !cleanup.isUndefined,
              !cleanup.isNull else {
            return nil
        }
        return PooledContext(
            context: context,
            cleanupFunction: CachedJSValue(cleanup)
        )
    }

    private func shouldReuseContext(config: [String: Any]) -> Bool {
        guard let jsLib = config["jsLib"] as? String else { return true }
        return Self.isBlank(jsLib)
    }

    /// 只找第一个非空白字符就返回。以前用 `trimmingCharacters(...).isEmpty`，对几十 KB 的 jsLib
    /// 每次执行都要整份裁剪一遍（86KB 约 1.5ms），目录一章要执行二十多次脚本，几千章就是两分钟。
    static func isBlank(_ text: String) -> Bool {
        for scalar in text.unicodeScalars where !CharacterSet.whitespacesAndNewlines.contains(scalar) {
            return false
        }
        return true
    }

    private let jsLibKeyCacheLock = NSLock()
    private var lastJSLibKey: (jsLib: String, key: String)?

    private func jsLibContextKey(config: [String: Any]) -> String? {
        guard let jsLib = config["jsLib"] as? String else { return nil }
        guard !Self.isBlank(jsLib) else { return nil }
        // Android SharedJsScope keys the persistent realm by MD5(jsLib), not
        // by source identity or normalized text. Whitespace is executable
        // input for the identity; trimming is only for blank detection.
        // 同一份 jsLib 连续求值时直接复用上次的 MD5（同一个 String 存储，比较是 O(1)）。
        jsLibKeyCacheLock.lock()
        if let cached = lastJSLibKey, cached.jsLib == jsLib {
            jsLibKeyCacheLock.unlock()
            return cached.key
        }
        jsLibKeyCacheLock.unlock()
        let key = cryptoBridge.md5(jsLib)
        jsLibKeyCacheLock.lock()
        lastJSLibKey = (jsLib, key)
        jsLibKeyCacheLock.unlock()
        return key
    }

    private func acquireJSLibContext(
        config: [String: Any],
        deadline: JSTaskDeadline? = nil,
        diagnosticTaskId: String? = nil
    ) throws -> (key: String, realm: JSLibRealm, pooledContext: PooledContext)? {
        guard let key = jsLibContextKey(config: config) else { return nil }
        let isDiag = diagnosticTaskId != nil && isDiagnosticActive

        // Pre-check before touching the realm registry.
        try Task.checkCancellation()
        try deadline?.checkNotExpired()

        var evictedKey: String?
        var evictedGen: UInt64?
        var createdKey: String?
        var createdGen: UInt64?
        var poolCount = 0

        let realm = locked { () -> JSLibRealm in
            if let existing = jsLibRealms[key] {
                jsLibRealmAccessClock &+= 1
                existing.activeEvaluations += 1
                existing.lastAccess = jsLibRealmAccessClock
                return existing
            }
            if jsLibRealms.count >= maxJSLibContextPoolSize,
               let victim = jsLibRealms.values
                .filter({ $0.activeEvaluations == 0 })
                .min(by: { $0.lastAccess < $1.lastAccess }) {
                jsLibRealms.removeValue(forKey: victim.key)
                if isDiag {
                    evictedKey = victim.key
                    evictedGen = victim.generation
                }
            }
            let gen = Self.nextRealmGeneration()
            let created = JSLibRealm(key: key, generation: gen)
            jsLibRealmAccessClock &+= 1
            created.activeEvaluations = 1
            created.lastAccess = jsLibRealmAccessClock
            jsLibRealms[key] = created
            if isDiag {
                createdKey = key
                createdGen = gen
                poolCount = jsLibRealms.count
            }
            return created
        }

        if isDiag {
            if let evictedKey, let evictedGen {
                recordDiagnostic(
                    taskId: diagnosticTaskId ?? "pool",
                    realmKey: evictedKey,
                    realmGeneration: evictedGen,
                    kind: .realmEvicted,
                    detail: "pool-cap"
                )
            }
            if let createdKey, let createdGen {
                recordDiagnostic(
                    taskId: diagnosticTaskId ?? "pool",
                    realmKey: createdKey,
                    realmGeneration: createdGen,
                    kind: .realmCreated,
                    detail: "pool-size:\(poolCount)"
                )
            }
            recordDiagnostic(
                taskId: diagnosticTaskId ?? "worker",
                realmKey: key,
                realmGeneration: realm.generation,
                kind: .realmLockRequested
            )
        }

        realm.lock.lock()

        if isDiag {
            recordDiagnostic(
                taskId: diagnosticTaskId ?? "worker",
                realmKey: key,
                realmGeneration: realm.generation,
                kind: .realmLockAcquired
            )
        }

        // Checkpoint 2: drop expired tasks right after acquiring the realm
        // lock — release the lock immediately so waiters are not blocked.
        if ScriptWorkerPool.isCurrentExecutionCancelled || deadline?.isExpired == true || deadline?.cancellation?.isCancelled == true {
            if isDiag {
                recordDiagnostic(
                    taskId: diagnosticTaskId ?? "worker",
                    realmKey: key,
                    realmGeneration: realm.generation,
                    kind: .executionFinished,
                    detail: "fastDrop:realmLockAcquired"
                )
            }
            realm.lock.unlock()
            locked {
                realm.activeEvaluations = max(realm.activeEvaluations - 1, 0)
                if realm.activeEvaluations == 0,
                   jsLibRealms.count > maxJSLibContextPoolSize,
                   jsLibRealms[realm.key] === realm {
                    jsLibRealms.removeValue(forKey: realm.key)
                }
            }
            try ScriptWorkerPool.checkCurrentCancellation()
            try deadline?.checkNotExpired()
        }

        if realm.pooledContext == nil {
            realm.pooledContext = makePooledContext(includeCleanup: false)
        }
        guard let pooled = realm.pooledContext else {
            realm.lock.unlock()
            releaseFailedJSLibRealm(realm)
            return nil
        }
        return (key, realm, pooled)
    }

    private func releaseFailedJSLibRealm(_ realm: JSLibRealm) {
        locked {
            realm.activeEvaluations = max(realm.activeEvaluations - 1, 0)
            if realm.activeEvaluations == 0, jsLibRealms[realm.key] === realm {
                jsLibRealms.removeValue(forKey: realm.key)
            }
        }
    }

    private func releaseJSLibContext(
        _ realm: JSLibRealm,
        reusable: Bool,
        restoringExceptionHandler: ((JSContext?, JSValue?) -> Void)? = nil,
        diagnosticTaskId: String? = nil
    ) {
        if let pooledContext = realm.pooledContext {
            let context = pooledContext.context
            if let restoringExceptionHandler {
                context.exceptionHandler = restoringExceptionHandler
                context.exception = nil
            } else {
                JSContextExceptionSupport.resetExceptionHandler(on: context)
            }
            if !reusable {
                realm.pooledContext = nil
            }
        }
        realm.lock.unlock()

        let isDiag = diagnosticTaskId != nil && isDiagnosticActive
        var evictedKey: String?
        var evictedGen: UInt64?

        locked {
            realm.activeEvaluations = max(realm.activeEvaluations - 1, 0)
            if realm.activeEvaluations == 0,
               jsLibRealms.count > maxJSLibContextPoolSize,
               jsLibRealms[realm.key] === realm {
                jsLibRealms.removeValue(forKey: realm.key)
                if isDiag {
                    evictedKey = realm.key
                    evictedGen = realm.generation
                }
            }
        }

        if isDiag, let evictedKey, let evictedGen {
            recordDiagnostic(
                taskId: diagnosticTaskId ?? "pool",
                realmKey: evictedKey,
                realmGeneration: evictedGen,
                kind: .realmEvicted,
                detail: "over-capacity"
            )
        }
    }

    public func refreshJSLib(for jsLib: String?) {
        guard let jsLib, !Self.isBlank(jsLib) else { return }
        let key = cryptoBridge.md5(jsLib)
        locked {
            lastJSLibKey = nil
            if let realm = jsLibRealms.removeValue(forKey: key) {
                realm.lock.lock()
                realm.pooledContext = nil
                realm.lock.unlock()
            }
        }
    }

    private func acquireReusableContext() -> PooledContext? {
        if let pooled = locked({ reusableContextPool.popLast() }) {
            return pooled
        }
        guard let created = makePooledContext(includeCleanup: true) else { return nil }
        locked { reusableContextCreationCount &+= 1 }
        return created
    }

    private func releaseReusableContext(_ pooledContext: PooledContext, reusable: Bool) {
        let context = pooledContext.context
        JSContextExceptionSupport.resetExceptionHandler(on: context)
        guard reusable, let cleanupFunction = pooledContext.cleanupFunction else { return }
        let cleanupResult = cleanupFunction.value.call(withArguments: [])
        let isClean = context.exception == nil && cleanupResult?.toBool() == true
        context.exception = nil
        guard isClean else { return }
        locked {
            guard reusableContextPool.count < maxReusableContextPoolSize else { return }
            reusableContextPool.append(pooledContext)
        }
    }

    /// 内存告警时仅清空闲置池化上下文；交给后台释放队列避免主线程在 JSLock 上阻塞。
    func releaseCachesUnderPressure() {
        let evicted = locked { () -> [PooledContext] in
            let snapshot = reusableContextPool
            reusableContextPool.removeAll()
            return snapshot
        }
        guard !evicted.isEmpty else { return }
        CachedJSValue.releaseQueue.async { withExtendedLifetime(evicted) {} }
    }

    private func evaluateSynchronously(
        script: String,
        config: [String: Any],
        params: [String: Any],
        result: Any?,
        hooks: JSRuntimeEvaluationHooks? = nil,
        useSharedJSLibRealm: Bool = true,
        deadline: JSTaskDeadline? = nil,
        diagnosticTaskId: String? = nil
    ) throws -> Any {
        // evaluateSync() passes no deadline and stays ungoverned.
        let jsLibContext = try (useSharedJSLibRealm
            ? acquireJSLibContext(config: config, deadline: deadline, diagnosticTaskId: diagnosticTaskId)
            : nil)
        // Evaluation hooks are dispatched dynamically per JSContext stack and
        // popped in defer; pooled contexts reset all non-baseline globals and
        // restore overwritten baseline bindings (`java`, `cache`) before reuse.
        let canReuseContext = jsLibContext == nil && shouldReuseContext(config: config)
        let pooledContext = canReuseContext ? acquireReusableContext() : nil
        let context: JSContext
        if let jsLibContext {
            context = jsLibContext.pooledContext.context
        } else if let pooledContext {
            context = pooledContext.context
        } else {
            context = try makeContext()
        }
        bindSourceScope(sourceIdentity(from: config), name: sourceName(from: config), to: context)
        // A rule can re-enter its own jsLib realm on this thread (source.login(),
        // java.getString with a JavaScript rule). The inner evaluation hands the
        // context back as it found it: JavaScriptCore calls the exception handler
        // without a nil check, so clearing the enclosing one crashed the process
        // on the next uncaught exception, and dropping the pooled context on an
        // inner failure discarded the realm the enclosing rule still runs in.
        let isRealmReentry = (jsLibContext?.realm.reentryDepth ?? 0) > 0
        let enclosingExceptionHandler = isRealmReentry ? context.exceptionHandler : nil
        jsLibContext?.realm.reentryDepth += 1
        var shouldReturnContextToPool = false
        let restoreDeadline = registerActiveDeadline(deadline, for: context)
        defer {
            restoreDeadline?()
            unbindSourceScope(from: context)
            if let jsLibContext {
                jsLibContext.realm.reentryDepth -= 1
                releaseJSLibContext(
                    jsLibContext.realm,
                    reusable: shouldReturnContextToPool || isRealmReentry,
                    restoringExceptionHandler: enclosingExceptionHandler,
                    diagnosticTaskId: diagnosticTaskId
                )
            } else if let pooledContext {
                releaseReusableContext(pooledContext, reusable: shouldReturnContextToPool)
            } else {
                JSContextExceptionSupport.resetExceptionHandler(on: context)
            }
        }

        // 仅在 exceptionHandler 内保存 JSValue 引用，避免在 JSC 异常回调栈中调用
        // `toString()` 再次触发 `notifyException:` 形成无限递归；待 evaluateScript/call
        // 退栈后再通过 C API 格式化异常文本。
        var hasCapturedException = false
        var capturedException: JSValue?
        context.exceptionHandler = { _, exception in
            hasCapturedException = true
            capturedException = exception
        }
        func makeExecutionError(missingResultMessage: String = "脚本未返回结果") -> Error {
            guard hasCapturedException else {
                return ReaderError.javaScriptExecutionFailed(missingResultMessage)
            }
            let exception = capturedException
            capturedException = nil
            hasCapturedException = false
            let message = JSContextExceptionSupport.formatException(
                exception,
                in: context,
                fallback: "未知异常"
            )
            return ReaderError.javaScriptExecutionFailed(message)
        }

        // Checkpoint 3: never initialize or enter JSContext for expired tasks.
        try ScriptWorkerPool.checkCurrentCancellation()
        try deadline?.checkNotExpired()

        try injectConfigAndParams(
            config: config, params: params, jsLibKey: jsLibContext?.key,
            jsLibStringCache: jsLibContext?.pooledContext.jsLibStringValue, into: context)
        try injectJSON(name: "result", object: result ?? NSNull(), into: context)
        if let hooks {
            setActiveEvaluationHooks(hooks, for: context)
        }
        defer {
            if hooks != nil {
                setActiveEvaluationHooks(nil, for: context)
            }
        }

        // PR-B/091: direct-sync realms never run the rule-engine preamble, so
        // Array.prototype.toArray is undefined here (measured: bridged arrays
        // report Array.isArray true with intact prototype). Install the same
        // copy-semantics shim the analyzer scope uses; Android Rhino exposes
        // java.util.List.toArray() on search results.
        let bridgedArrayNormalization = """
        if (Array.prototype.toArray === undefined) { try { Object.defineProperty(Array.prototype, "toArray", { value: function() { return this.slice(); }, enumerable: false, configurable: true, writable: true }); } catch (_) {} }
        """
        let factoryCache = (jsLibContext?.pooledContext ?? pooledContext)?.wrapperFactories.values
        let factoryKey = ScriptCacheKey(script)

        try ScriptWorkerPool.checkCurrentCancellation()
        try deadline?.checkNotExpired()

        if isDiagnosticActive, let taskId = diagnosticTaskId {
            recordDiagnostic(
                taskId: taskId,
                realmKey: jsLibContext?.key,
                realmGeneration: jsLibContext?.realm.generation,
                kind: .jsStarted
            )
        }
        defer {
            if isDiagnosticActive, let taskId = diagnosticTaskId {
                recordDiagnostic(
                    taskId: taskId,
                    realmKey: jsLibContext?.key,
                    realmGeneration: jsLibContext?.realm.generation,
                    kind: .jsFinished
                )
            }
        }

        let functionValue: JSValue?
        if let factory = factoryCache?.object(forKey: factoryKey)?.value {
            // This preamble has observable effects if a rule removed the shim.
            // Run it on hits too, preserving the previous evaluation contract.
            context.evaluateScript(bridgedArrayNormalization)
            functionValue = !hasCapturedException ? factory.call(withArguments: []) : nil
        } else {
            let functionSource = """
            (function() {
            \(scriptBodyForWrapper(script))
            })
            """
            if let factoryCache {
                let factory = context.evaluateScript("\(bridgedArrayNormalization)(function() { return \(functionSource); })")
                if let factory, !hasCapturedException {
                    factoryCache.setObject(CachedJSValue(factory), forKey: factoryKey, cost: script.utf8.count)
                    functionValue = factory.call(withArguments: [])
                } else { functionValue = nil }
            } else {
                functionValue = context.evaluateScript("\(bridgedArrayNormalization)\(functionSource)")
            }
        }

        guard let functionValue, !hasCapturedException else {
            throw makeExecutionError()
        }
        guard let jsValue = functionValue.call(withArguments: []), !hasCapturedException else {
            throw makeExecutionError()
        }
        let output = convert(jsValue)
        shouldReturnContextToPool = jsLibContext != nil || pooledContext != nil
        return output
    }

    /// Kept out of line on purpose: `evaluateSynchronously` recurses on the native
    /// stack (nested jsLib realms, `source.login()`), and the temporaries here must
    /// not grow every nested frame. `LegadoSourceLoginTests` verifies bounded recursion.
    @inline(never)
    private func injectConfigAndParams(
        config: [String: Any],
        params: [String: Any],
        jsLibKey: String?,
        jsLibStringCache: JSLibStringValueCache?,
        into context: JSContext
    ) throws {
        var cachedJSLibValue: JSValue?
        if let jsLibKey, let jsLibStringCache, let jsLibText = config["jsLib"] as? String {
            // The holder survives PooledContext copies and is protected by the realm lock.
            let cachedValueIsCurrent = jsLibStringCache.key == jsLibKey && jsLibStringCache.value != nil
                && jsLibStringCache.text.map { Self.utf8BytesEqual($0, jsLibText) } == true
            if !cachedValueIsCurrent {
                jsLibStringCache.key = jsLibKey
                jsLibStringCache.text = jsLibText
                jsLibStringCache.value = JSValue(object: jsLibText, in: context)
            }
            cachedJSLibValue = jsLibStringCache.value
        }
        if let cachedJSLibValue {
            var configWithoutJSLib = config
            configWithoutJSLib.removeValue(forKey: "jsLib")
            try injectJSON(name: "config", object: configWithoutJSLib, into: context)
            context.objectForKeyedSubscript("config")?.setValue(cachedJSLibValue, forProperty: "jsLib")

            if var sourceFields = params["runtimeSourceFields"] as? [String: Any],
               let sourceJSLib = sourceFields["jsLib"] as? String,
               let configJSLib = config["jsLib"] as? String,
               Self.utf8BytesEqual(sourceJSLib, configJSLib) {
                sourceFields.removeValue(forKey: "jsLib")
                var paramsWithoutJSLib = params
                paramsWithoutJSLib["runtimeSourceFields"] = sourceFields
                try injectJSON(name: "params", object: paramsWithoutJSLib, into: context)
                let runtimeSourceFields = context.objectForKeyedSubscript("params")?.objectForKeyedSubscript("runtimeSourceFields")
                runtimeSourceFields?.setValue(cachedJSLibValue, forProperty: "jsLib")
            } else {
                try injectJSON(name: "params", object: params, into: context)
            }
        } else {
            try injectJSON(name: "config", object: config, into: context)
            try injectJSON(name: "params", object: params, into: context)
        }
    }

    private func injectJSON(name: String, object: Any, into context: JSContext) throws {
        let sanitized = sanitizeJSONObject(object)
        context.setObject(sanitized, forKeyedSubscript: name as NSString)
    }

    /// Rhino accepts assignments to `const` bindings, while JavaScriptCore
    /// throws. Legado scripts therefore run with `const` declarations adapted
    /// to `let`. Callers that place rule text inside a string literal (for
    /// example a direct-eval source) must adapt that text themselves because
    /// the wrapper-level scan leaves string literals untouched.
    ///
    /// The adaptation is a pure function of the text. Chapter-list rules run
    /// the same wrapper text for every chapter, so the result is memoized.
    static func legadoConstAdaptedScript(_ original: String) -> String {
        // 整条流水线（箭头函数参数括号 + const 放宽）都是纯函数，缓存键用原始文本、先查缓存。
        // 以前括号替换的正则放在查缓存之前，每次求值都要对整段脚本扫一遍；目录里同一段
        // 规则脚本要为每一章各跑几十次，几千章时这里占了三分之一以上的时间。
        let key = ScriptCacheKey(original)
        if let cached = constAdaptationCache.object(forKey: key) {
            return cached.text
        }
        let script = parenthesizingBareDestructuredArrowParameters(original)
        let adapted = script.contains("const") ? safeLoosenConstDeclarations(script) : script
        constAdaptationCache.setObject(
            ScriptCacheKey(adapted),
            forKey: key,
            cost: original.utf8.count + adapted.utf8.count
        )
        return adapted
    }

    /// Rhino accepts an arrow function whose only parameter is a bare destructuring pattern
    /// (`list.map([a, b] => ...)`); JavaScriptCore rejects it. Such text is never valid JavaScript
    /// otherwise, so wrapping the pattern in parentheses cannot change any working script.
    private static let bareDestructuredArrowPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(\[\s*[A-Za-z_$][\w$]*(?:\s*,\s*[A-Za-z_$][\w$]*)*\s*\]|\{\s*[A-Za-z_$][\w$]*(?:\s*,\s*[A-Za-z_$][\w$]*)*\s*\})\s*=>"#
    )

    static func parenthesizingBareDestructuredArrowParameters(_ script: String) -> String {
        guard script.contains("=>"), let regex = bareDestructuredArrowPattern else { return script }
        let range = NSRange(script.startIndex..., in: script)
        return regex.stringByReplacingMatches(in: script, range: range, withTemplate: "($1) =>")
    }

    private static let constAdaptationCache: NSCache<ScriptCacheKey, ScriptCacheKey> = {
        let cache = NSCache<ScriptCacheKey, ScriptCacheKey>()
        cache.countLimit = 256
        // UTF-16 code units of key plus value.
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private static func safeLoosenConstDeclarations(_ script: String) -> String {
        // Fast-path: if script doesn't contain "const", skip scanning
        guard script.contains("const") else { return script }

        let chars = Array(script)
        var result = ""
        result.reserveCapacity(chars.count)
        var i = 0
        let n = chars.count

        var templateBraceStack: [Int] = []

        enum LexerState {
            case normal
            case singleQuoteString
            case doubleQuoteString
            case templateLiteral
            case singleLineComment
            case multiLineComment
            case regexLiteral(inCharClass: Bool)
        }

        var state: LexerState = .normal
        var lastSignificantChar: Character? = nil
        var lastTokenWasRegexLiteral = false
        var lastClosedControlParen = false
        var lastClosedBlock = false
        var parenIsControl: [Bool] = []
        var braceIsBlock: [Bool] = []
        var lineCommentRanges: [(start: Int, end: Int)] = []

        func isIdentifierChar(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "_" || c == "$"
        }

        func isJavaScriptWhitespace(_ c: Character) -> Bool {
            c.isWhitespace || c == "\u{2028}" || c == "\u{2029}" || c == "\u{FEFF}"
        }

        func isJavaScriptLineTerminator(_ c: Character) -> Bool {
            c.isNewline || c == "\u{2028}" || c == "\u{2029}"
        }

        func skipJavaScriptTrivia(from index: Int) -> Int {
            var p = index
            while p < n {
                if isJavaScriptWhitespace(chars[p]) {
                    p += 1
                    continue
                }
                if chars[p] == "/" && p + 1 < n && chars[p + 1] == "/" {
                    p += 2
                    while p < n && !isJavaScriptLineTerminator(chars[p]) {
                        p += 1
                    }
                    continue
                }
                if chars[p] == "/" && p + 1 < n && chars[p + 1] == "*" {
                    p += 2
                    while p + 1 < n && !(chars[p] == "*" && chars[p + 1] == "/") {
                        p += 1
                    }
                    if p + 1 < n {
                        p += 2
                    }
                    continue
                }
                break
            }
            return p
        }

        func skipJavaScriptTriviaBackwards(from index: Int) -> Int {
            var p = index
            while p >= 0 {
                while p >= 0 && isJavaScriptWhitespace(chars[p]) {
                    p -= 1
                }

                // Walk backwards over a block comment, including comments
                // containing identifier-looking text.
                if p >= 1 && chars[p - 1] == "*" && chars[p] == "/" {
                    p -= 2
                    while p >= 1 && !(chars[p - 1] == "/" && chars[p] == "*") {
                        p -= 1
                    }
                    if p >= 1 {
                        p -= 2
                    }
                    continue
                }

                // The forward scanner records only real line-comment ranges.
                // Consult those ranges here instead of treating every `//`
                // inside a string or regex literal as a comment marker. The
                // recorded range ends before LF, CRLF, U+2028 or U+2029, so
                // the whitespace loop above reaches it for all line endings.
                if let comment = lineCommentRanges.last(where: {
                    $0.start <= p && p <= $0.end
                }) {
                    p = comment.start - 1
                    continue
                }
                break
            }
            return p
        }

        func previousWord(before index: Int) -> String? {
            var p = skipJavaScriptTriviaBackwards(from: index - 1)
            var word: [Character] = []
            while p >= 0 && isIdentifierChar(chars[p]) {
                word.append(chars[p])
                p -= 1
            }
            guard !word.isEmpty else { return nil }
            return String(word.reversed())
        }

        func isConstKeyword(at index: Int) -> Bool {
            guard index + 5 <= n else { return false }
            return chars[index] == "c" &&
                   chars[index + 1] == "o" &&
                   chars[index + 2] == "n" &&
                   chars[index + 3] == "s" &&
                   chars[index + 4] == "t"
        }

        func isConstDeclaration(startIndex: Int) -> Bool {
            guard isConstKeyword(at: startIndex) else { return false }
            guard startIndex + 5 < n else { return false }
            let firstAfterKeyword = chars[startIndex + 5]
            let hasCommentTrivia = firstAfterKeyword == "/"
                && startIndex + 6 < n
                && (chars[startIndex + 6] == "/" || chars[startIndex + 6] == "*")
            guard isJavaScriptWhitespace(firstAfterKeyword) || hasCommentTrivia
                || firstAfterKeyword == "[" || firstAfterKeyword == "{" else {
                return false
            }
            let p = skipJavaScriptTrivia(from: startIndex + 5)
            guard p < n else { return false }
            let next = chars[p]
            return next.isLetter || next == "_" || next == "$" || next == "[" || next == "{"
        }

        func canBeRegexStart(beforeIndex index: Int) -> Bool {
            if lastTokenWasRegexLiteral {
                return false
            }
            if lastClosedControlParen || lastClosedBlock {
                return true
            }
            guard let last = lastSignificantChar else { return true }
            if "([{:;,?!&|^~+-*%<>=/".contains(last) {
                return true
            }
            if let word = previousWord(before: index) {
                let exprKeywords: Set<String> = [
                    "return", "case", "typeof", "delete", "void", "in", "instanceof",
                    "yield", "await", "throw", "new", "do", "else"
                ]
                if exprKeywords.contains(word) {
                    return true
                }
            }
            return false
        }

        while i < n {
            let c = chars[i]
            switch state {
            case .singleQuoteString:
                result.append(c)
                if c == "\\" && i + 1 < n {
                    i += 1
                    result.append(chars[i])
                } else if c == "'" {
                    state = .normal
                    lastSignificantChar = "'"
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = false
                }
                i += 1

            case .doubleQuoteString:
                result.append(c)
                if c == "\\" && i + 1 < n {
                    i += 1
                    result.append(chars[i])
                } else if c == "\"" {
                    state = .normal
                    lastSignificantChar = "\""
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = false
                }
                i += 1

            case .templateLiteral:
                result.append(c)
                if c == "\\" && i + 1 < n {
                    i += 1
                    result.append(chars[i])
                } else if c == "`" {
                    state = .normal
                    lastSignificantChar = "`"
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = false
                } else if c == "$" && i + 1 < n && chars[i + 1] == "{" {
                    i += 1
                    result.append(chars[i])
                    templateBraceStack.append(1)
                    state = .normal
                    lastSignificantChar = "{"
                }
                i += 1

            case .singleLineComment:
                result.append(c)
                if isJavaScriptLineTerminator(c) {
                    state = .normal
                }
                i += 1

            case .multiLineComment:
                result.append(c)
                if c == "*" && i + 1 < n && chars[i + 1] == "/" {
                    i += 1
                    result.append(chars[i])
                    state = .normal
                }
                i += 1

            case .regexLiteral(let inCharClass):
                result.append(c)
                if c == "\\" && i + 1 < n {
                    i += 1
                    result.append(chars[i])
                } else if c == "[" && !inCharClass {
                    state = .regexLiteral(inCharClass: true)
                } else if c == "]" && inCharClass {
                    state = .regexLiteral(inCharClass: false)
                } else if c == "/" && !inCharClass {
                    state = .normal
                    lastSignificantChar = "/"
                    lastTokenWasRegexLiteral = true
                    lastClosedControlParen = false
                    lastClosedBlock = false
                } else if isJavaScriptLineTerminator(c) {
                    state = .normal
                }
                i += 1

            case .normal:
                if c == "/" && i + 1 < n && chars[i + 1] == "/" {
                    var commentEnd = i + 2
                    while commentEnd < n && !isJavaScriptLineTerminator(chars[commentEnd]) {
                        commentEnd += 1
                    }
                    lineCommentRanges.append((start: i, end: max(i + 1, commentEnd - 1)))
                    result.append(c)
                    i += 1
                    result.append(chars[i])
                    state = .singleLineComment
                    i += 1
                } else if c == "/" && i + 1 < n && chars[i + 1] == "*" {
                    result.append(c)
                    i += 1
                    result.append(chars[i])
                    state = .multiLineComment
                    i += 1
                } else if c == "/" && canBeRegexStart(beforeIndex: i) {
                    result.append(c)
                    state = .regexLiteral(inCharClass: false)
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = false
                    i += 1
                } else if c == "'" {
                    result.append(c)
                    state = .singleQuoteString
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = false
                    i += 1
                } else if c == "\"" {
                    result.append(c)
                    state = .doubleQuoteString
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = false
                    i += 1
                } else if c == "`" {
                    result.append(c)
                    state = .templateLiteral
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = false
                    i += 1
                } else if !templateBraceStack.isEmpty && c == "{" {
                    templateBraceStack[templateBraceStack.count - 1] += 1
                    result.append(c)
                    lastSignificantChar = "{"
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = false
                    i += 1
                } else if !templateBraceStack.isEmpty && c == "}" {
                    templateBraceStack[templateBraceStack.count - 1] -= 1
                    if templateBraceStack.last == 0 {
                        templateBraceStack.removeLast()
                        state = .templateLiteral
                        lastSignificantChar = "`"
                    } else {
                        lastSignificantChar = "}"
                    }
                    result.append(c)
                    i += 1
                } else if c == "(" {
                    let controlKeywords: Set<String> = ["if", "while", "for", "with", "switch", "catch"]
                    parenIsControl.append(controlKeywords.contains(previousWord(before: i) ?? ""))
                    result.append(c)
                    lastSignificantChar = c
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = false
                    i += 1
                } else if c == ")" {
                    let closesControl = parenIsControl.popLast() ?? false
                    result.append(c)
                    lastSignificantChar = c
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = closesControl
                    lastClosedBlock = false
                    i += 1
                } else if c == "{" {
                    let blockKeywords: Set<String> = ["else", "try", "finally", "do"]
                    let isBlock = lastClosedControlParen
                        || lastSignificantChar == ")"
                        || blockKeywords.contains(previousWord(before: i) ?? "")
                        || lastSignificantChar == nil
                        || lastSignificantChar == ";"
                    braceIsBlock.append(isBlock)
                    result.append(c)
                    lastSignificantChar = c
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = false
                    i += 1
                } else if c == "}" {
                    let closesBlock = braceIsBlock.popLast() ?? false
                    result.append(c)
                    lastSignificantChar = c
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = closesBlock
                    i += 1
                } else if c == "c" {
                    let prevIsId = i > 0 && isIdentifierChar(chars[i - 1])
                    if !prevIsId && isConstDeclaration(startIndex: i) {
                        result.append("let")
                        i += 5
                        lastSignificantChar = "t"
                        lastTokenWasRegexLiteral = false
                        lastClosedControlParen = false
                        lastClosedBlock = false
                        continue
                    }
                    result.append(c)
                    lastSignificantChar = "c"
                    lastTokenWasRegexLiteral = false
                    lastClosedControlParen = false
                    lastClosedBlock = false
                    i += 1
                } else {
                    result.append(c)
                    if !isJavaScriptWhitespace(c) {
                        lastSignificantChar = c
                        lastTokenWasRegexLiteral = false
                        lastClosedControlParen = false
                        lastClosedBlock = false
                    }
                    i += 1
                }
            }
        }
        return result
    }

    private func scriptBodyForWrapper(_ script: String) -> String {
        let leadingWhitespace = script.prefix { $0.isWhitespace }
        let bodyStart = script.index(script.startIndex, offsetBy: leadingWhitespace.count)
        let body: String
        if script[bodyStart...].prefix(4).lowercased().hasPrefix("@js:") {
            let prefixEnd = script.index(bodyStart, offsetBy: 4)
            body = String(leadingWhitespace) + script[prefixEnd...]
        } else {
            body = script
        }
        return Self.legadoConstAdaptedScript(body)
    }

    private func sanitizeJSONObject(_ value: Any) -> Any {
        switch value {
        case let elements as LegadoJSoupElementsPayload:
            return [
                "__legadoJsoupElements": elements.elements,
                "__legadoJsoupOwnerHTML": elements.ownerHTML
            ]
        case let dictionary as [String: Any]:
            return dictionary.mapValues(sanitizeJSONObject)
        case let array as [Any]:
            return array.map(sanitizeJSONObject)
        case let string as String:
            return string
        case let number as NSNumber:
            return number
        case is NSNull:
            return NSNull()
        case let data as Data:
            return data.base64EncodedString()
        default:
            return String(describing: value)
        }
    }

    private func convert(_ value: JSValue) -> Any {
        if value.isString {
            return value.toString() ?? ""
        }
        if value.isBoolean {
            return value.toBool()
        }
        if value.isNumber {
            return value.toDouble()
        }
        if value.isNull || value.isUndefined {
            return NSNull()
        }
        if let indexedBytes = indexedByteArray(from: value) {
            return indexedBytes
        }
        if value.isObject, value.isInstance(of: value.context.objectForKeyedSubscript("String" as NSString)) {
            return value.toString() ?? ""
        }
        let isJSONProviderObject = value.hasProperty("__legadoJSONProviderObject")
        if let object = Self.exportedForSwift(value).toObject() {
            if isJSONProviderObject {
                return LegadoJavaScriptOutput(
                    value: object,
                    contentOrigin: .normal
                )
            }
            return object
        }
        return value.toString() ?? ""
    }

    /// Legado 前导把 jsoup Elements 包装的方法与标记设为不可枚举（让 `for…in` 和 Rhino 一样只给下标），
    /// toObject() 只看可枚举属性，所以交回前先请前导把它们换回带标记的普通对象。
    /// 只有本次求值创建过 Elements（前导置位）时才调用；没有这个前导的上下文原样返回。
    private static func exportedForSwift(_ value: JSValue) -> JSValue {
        guard value.isObject, let context = value.context,
              let global = context.globalObject,
              global.forProperty("__legadoJsoupElementsCreated")?.toBool() == true,
              let exporter = global.forProperty("__legadoExportForSwift"),
              exporter.isObject,
              let exported = exporter.call(withArguments: [value]),
              !exported.isUndefined else {
            return value
        }
        return exported
    }

    private func bridgeValue(_ value: JSValue?) -> Any {
        guard let value, !value.isNull, !value.isUndefined else {
            return NSNull()
        }
        return convert(value)
    }

    private func bridgeString(_ value: JSValue?) -> String? {
        guard let value, !value.isNull, !value.isUndefined else {
            return nil
        }
        return value.toString()
    }

    private func javaGetterRequest(
        payloadJSON: String,
        defaultUnescape: Bool
    ) -> LegadoJavaGetterRequest {
        let meta = (try? JSONSerialization.jsonObject(with: Data(payloadJSON.utf8))) as? [String: Any] ?? [:]
        let rawContent = meta["mContent"]
        let mContent: Any? = {
            guard let rawContent, !(rawContent is NSNull) else { return nil }
            return rawContent
        }()
        return LegadoJavaGetterRequest(
            rule: meta["rule"] as? String,
            mContent: mContent,
            hasExplicitContent: jsonFlag(meta["hasExplicitContent"]),
            isURL: jsonFlag(meta["isURL"]),
            unescape: meta["unescape"] == nil ? defaultUnescape : jsonFlag(meta["unescape"]),
            contentOrigin: (meta["contentOrigin"] as? String).flatMap(LegadoContentOrigin.init(rawValue:))
        )
    }

    private func jsonFlag(_ value: Any?) -> Bool {
        switch value {
        case let number as NSNumber:
            return number.boolValue || number.intValue != 0
        case let bool as Bool:
            return bool
        case let string as String:
            let text = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return text == "1" || text == "true"
        default:
            return false
        }
    }

    private func jsNull(in context: JSContext) -> JSValue {
        JSValue(nullIn: context)!
    }

    private func jsValue(
        from value: Any?,
        in context: JSContext,
        markJSONProviderObjects: Bool = false
    ) -> JSValue {
        guard let value, !(value is NSNull) else {
            return jsNull(in: context)
        }
        if let string = value as? String {
            return JSValue(object: string, in: context)!
        }
        if let number = value as? NSNumber {
            return JSValue(object: number, in: context)!
        }
        if let array = value as? [Any] {
            let jsArray = context.evaluateScript("[]") ?? jsNull(in: context)
            for item in array {
                jsArray.invokeMethod(
                    "push",
                    withArguments: [
                        jsValue(
                            from: item,
                            in: context,
                            markJSONProviderObjects: markJSONProviderObjects
                        )
                    ]
                )
            }
            if markJSONProviderObjects {
                markAsJSONProviderObject(jsArray)
            }
            return jsArray
        }
        if let array = value as? NSArray {
            return jsValue(
                from: array.map { $0 as Any },
                in: context,
                markJSONProviderObjects: markJSONProviderObjects
            )
        }
        if let dictionary = value as? [String: Any] {
            let object = JSValue(newObjectIn: context) ?? jsNull(in: context)
            for (key, item) in dictionary {
                object.setValue(
                    jsValue(
                        from: item,
                        in: context,
                        markJSONProviderObjects: markJSONProviderObjects
                    ),
                    forProperty: key
                )
            }
            if markJSONProviderObjects {
                markAsJSONProviderObject(object)
            }
            return object
        }
        if let dictionary = value as? NSDictionary {
            var bridged: [String: Any] = [:]
            for case let (key as String, item) in dictionary {
                bridged[key] = item
            }
            return jsValue(
                from: bridged,
                in: context,
                markJSONProviderObjects: markJSONProviderObjects
            )
        }
        if let bool = value as? Bool {
            return JSValue(object: bool, in: context)!
        }
        if let jsValue = JSValue(object: value, in: context) {
            return jsValue
        }
        return JSValue(object: String(describing: value), in: context) ?? jsNull(in: context)
    }

    private func markAsJSONProviderObject(_ object: JSValue) {
        object.defineProperty(
            "__legadoJSONProviderObject",
            descriptor: [
                "value": true,
                "enumerable": false,
                "configurable": true,
                "writable": false
            ]
        )
    }

    private func indexedByteArray(from value: JSValue, shouldContinue: (() -> Bool)? = nil) -> [NSNumber]? {
        guard value.isObject, !value.isString, value.hasProperty("length") else {
            return nil
        }
        let length = Int(value.forProperty("length").toInt32())
        guard length >= 0, length <= 50 * 1024 * 1024 else {
            return nil
        }
        if length == 0 {
            return []
        }
        let first = value.atIndex(0)
        guard first?.isNumber == true else {
            return nil
        }
        var output: [NSNumber] = []
        output.reserveCapacity(length)
        for index in 0..<length {
            if index.isMultiple(of: 4096), shouldContinue?() == false { return nil }
            guard let item = value.atIndex(index), item.isNumber else {
                return nil
            }
            output.append(NSNumber(value: Int(item.toInt32())))
        }
        return output
    }

    private func injectNativeBridges(into context: JSContext) {
        // 注意：下方注入到 JSContext 全局的原生桥闭包一律 `[unowned self]` 捕获运行时。
        // 池化上下文由 JSRuntime 强持有；若闭包强引用 self，会形成 runtime → pool → JSContext → block → runtime 循环，
        // 导致每个 HTTPTTSProvider 的 JSContext 都永不释放。上下文只在 runtime 存活期间被求值，unowned 不会悬空。
        let md5: @convention(block) (String) -> String = { [unowned self] input in
            self.cryptoBridge.md5(input)
        }
        let sha1: @convention(block) (String) -> String = { [unowned self] input in
            self.cryptoBridge.sha1(input)
        }
        let sha256: @convention(block) (String) -> String = { [unowned self] input in
            self.cryptoBridge.sha256(input)
        }
        let hmacSHA256: @convention(block) (String, String) -> String = { [unowned self] input, key in
            self.cryptoBridge.hmacSHA256(message: input, key: key)
        }
        let md5_16: @convention(block) (String) -> String = { [unowned self] input in
            self.cryptoBridge.md5_16(input)
        }
        let digestHex: @convention(block) (String, String) -> String = { [unowned self] input, algorithm in
            self.cryptoBridge.digestHex(input, algorithm: algorithm)
        }
        let hmacHex: @convention(block) (String, String, String) -> String = { [unowned self] input, algorithm, key in
            self.cryptoBridge.hmacHex(message: input, algorithm: algorithm, key: key)
        }
        let nativeDigestBase64Str: @convention(block) (String, String) -> String = { [unowned self] input, algorithm in
            self.cryptoBridge.digestBase64Str(input, algorithm: algorithm)
        }
        let nativeHMacBase64: @convention(block) (String, String, String) -> String = { [unowned self] input, algorithm, key in
            self.cryptoBridge.hmacBase64(message: input, algorithm: algorithm, key: key)
        }
        let aesDecryptCBC: @convention(block) (String, String, String) -> String = { [unowned self] cipher, key, iv in
            (try? self.cryptoBridge.aesDecryptCBC(base64Cipher: cipher, key: key, iv: iv)) ?? ""
        }
        let aesEncryptCBC: @convention(block) (String, String, String) -> String = { [unowned self] plain, key, iv in
            (try? self.cryptoBridge.aesEncryptCBC(plain: plain, key: key, iv: iv)) ?? ""
        }
        let atob: @convention(block) (String) -> String = { input in
            guard let data = Data(base64Encoded: input) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        let btoa: @convention(block) (String) -> String = { input in
            Data(input.utf8).base64EncodedString()
        }
        let nativeLog: @convention(block) (String) -> Void = { [unowned self] message in
            self.emitLog("[js] \(self.truncated(message, limit: 500))")
        }
        let nativeBase64Decode: @convention(block) (String) -> String = { [unowned self] input in
            guard let data = self.decodedBase64Data(input) else { return "" }
            if let utf8 = String(data: data, encoding: .utf8) {
                return utf8
            }
            let gb18030Encoding = String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                )
            )
            if let gb18030 = String(data: data, encoding: gb18030Encoding) {
                return gb18030
            }
            return String(decoding: data, as: UTF8.self)
        }
        let nativeBase64DecodeWithCharset: @convention(block) (String, String) -> String = { [unowned self] input, charset in
            guard let data = self.decodedBase64Data(input) else { return "" }
            let encoding = self.stringEncoding(for: charset) ?? .utf8
            return String(data: data, encoding: encoding) ?? String(decoding: data, as: UTF8.self)
        }
        let nativeBase64DecodeWithFlags: @convention(block) (String, Int) -> String = { [unowned self] input, flags in
            guard let data = self.decodedBase64Data(input, flags: flags) else { return "" }
            return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        }
        let nativeBase64DecodeToByteArray: @convention(block) (String, Int) -> [NSNumber] = { [unowned self] input, flags in
            guard let data = self.decodedBase64Data(input, flags: flags) else { return [] }
            return data.map { NSNumber(value: Int($0)) }
        }
        let nativeBase64Encode: @convention(block) (String, Int) -> String = { input, flags in
            let data = Data(input.utf8)
            // Android Base64.DEFAULT wraps output at 76 columns. NO_WRAP(2)
            // disables that wrapping; CRLF(4) selects CRLF line endings.
            var options: Data.Base64EncodingOptions = []
            if flags & 2 == 0 {
                options.insert(.lineLength76Characters)
                options.insert(.endLineWithLineFeed)
                if flags & 4 != 0 {
                    options.insert(.endLineWithCarriageReturn)
                }
            }
            var encoded = data.base64EncodedString(options: options)

            // URL_SAFE(8)：用 - 替代 +，用 _ 替代 /
            if flags & 8 != 0 {
                encoded = encoded
                    .replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
            }
            // NO_PADDING(1)：去除尾部 = 填充
            if flags & 1 != 0 {
                encoded = encoded.trimmingCharacters(in: CharacterSet(charactersIn: "="))
            }
            return encoded
        }
        let nativeBase64EncodeBytes: @convention(block) ([NSNumber], Int) -> String = { input, flags in
            let data = Data(input.map { UInt8(truncating: $0) })
            var options: Data.Base64EncodingOptions = []
            if flags & 2 == 0 {
                options.insert(.lineLength76Characters)
                options.insert(.endLineWithLineFeed)
                if flags & 4 != 0 {
                    options.insert(.endLineWithCarriageReturn)
                }
            }
            var encoded = data.base64EncodedString(options: options)
            if flags & 8 != 0 {
                encoded = encoded
                    .replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
            }
            if flags & 1 != 0 {
                encoded = encoded.trimmingCharacters(in: CharacterSet(charactersIn: "="))
            }
            return encoded
        }
        let nativeStrToBytes: @convention(block) (String, String) -> [NSNumber] = { [unowned self] input, charset in
            let encoding = self.stringEncoding(for: charset) ?? .utf8
            let data = input.data(using: encoding) ?? Data(input.utf8)
            return data.map { NSNumber(value: Int8(bitPattern: $0)) }
        }
        let nativeMessageDigestBytes: @convention(block) (String, [NSNumber]?) -> [NSNumber]? = { [unowned self] algorithm, byteNumbers in
            guard let byteNumbers else { return nil }
            var data = Data(capacity: byteNumbers.count)
            for num in byteNumbers {
                data.append(UInt8(truncatingIfNeeded: num.intValue))
            }
            guard let digest = try? self.cryptoBridge.digestData(data, algorithm: algorithm) else {
                return nil
            }
            return digest.map { NSNumber(value: Int8(bitPattern: $0)) }
        }
        let nativeBytesToStr: @convention(block) (JSValue?, String) -> String = { [unowned self] bytes, charset in
            guard let data = self.byteData(from: bytes) else { return "" }
            let encoding = self.stringEncoding(for: charset) ?? .utf8
            return String(data: data, encoding: encoding) ?? String(decoding: data, as: UTF8.self)
        }
        let nativeHexDecodeToByteArray: @convention(block) (String) -> [NSNumber] = { [unowned self] hex in
            self.hexData(from: hex)?.map { NSNumber(value: Int($0)) } ?? []
        }
        let nativeHexDecodeToString: @convention(block) (String) -> String = { [unowned self] hex in
            guard let data = self.hexData(from: hex) else { return "" }
            return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        }
        let nativeHexEncodeToString: @convention(block) (String) -> String = { input in
            Data(input.utf8).map { String(format: "%02x", $0) }.joined()
        }
        let nativeTimeFormat: @convention(block) (Double) -> String = { [unowned self] milliseconds in
            self.formattedTime(milliseconds: milliseconds, pattern: "yyyy/MM/dd HH:mm", timeZone: .current)
        }
        let nativeTimeFormatUTC: @convention(block) (Double, String, Double) -> String = { [unowned self] milliseconds, pattern, offsetMilliseconds in
            let seconds = self.utcOffsetSeconds(from: offsetMilliseconds)
            let timeZone = TimeZone(secondsFromGMT: seconds) ?? TimeZone(secondsFromGMT: 0) ?? .current
            return self.formattedTime(milliseconds: milliseconds, pattern: pattern, timeZone: timeZone)
        }
        let nativeTraditionalToSimplified: @convention(block) (String) -> String = { input in
            ChineseConverter.traditionalToSimplified(input)
        }
        let nativeSimplifiedToTraditional: @convention(block) (String) -> String = { input in
            ChineseConverter.simplifiedToTraditional(input)
        }
        let nativeSetCache: @convention(block) (String, String) -> Bool = { [unowned self] key, value in
            self.setScriptCacheValue(value, for: key)
            return true
        }
        let nativeGetCache: @convention(block) (String) -> String = { [unowned self] key in
            self.scriptCacheValue(for: key) ?? ""
        }
        let nativeXPathValues: @convention(block) (String, String) -> [String] = { [unowned self] source, xpath in
            self.xpathValues(source: source, xpath: xpath)
        }
        let nativeCSSSelect: @convention(block) (String, String) -> [String: Any] = { [unowned self] source, selector in
            self.cssSelect(source: source, selector: selector)
        }
        let nativeJsoupUnescapeEntities: @convention(block) (String, Bool) -> String = { input, inAttribute in
            // Jsoup's Parser.unescapeEntities(String, inAttribute) applies HTML5
            // entity rules, with the attribute flag controlling semicolonless
            // ambiguous ampersands. SwiftSoup exposes the same parser primitive.
            (try? Entities.unescape(string: input, strict: inAttribute)) ?? input
        }
        let nativeJsoupDocumentText: @convention(block) (String) -> String = { html in
            guard let document = try? SwiftSoup.parseBodyFragment(html, "") else { return "" }
            return (try? document.text()) ?? ""
        }
        let nativeLegadoPut: @convention(block) (String, String, String) -> String = { [unowned self] requestedScope, key, value in
            guard let scope = self.authorizedSourceScope(requestedScope) else { return "" }
            self.setLegadoVariable(sourceKey: scope, key: key, value: value)
            return value
        }
        let nativeLegadoGet: @convention(block) (String, String) -> String = { [unowned self] requestedScope, key in
            guard let scope = self.authorizedSourceScope(requestedScope) else { return "" }
            return self.legadoVariable(sourceKey: scope, for: key) ?? ""
        }
        let nativeLegadoRemove: @convention(block) (String, String) -> Bool = { [unowned self] requestedScope, key in
            guard let scope = self.authorizedSourceScope(requestedScope) else { return false }
            return self.removeLegadoVariable(sourceKey: scope, key: key)
        }
        let nativeLegadoObjectFieldsGet: @convention(block) (String) -> String = { [unowned self] requestedScope in
            guard let scope = self.authorizedSourceScope(requestedScope) else { return "{}" }
            return self.legadoObjectFieldsJSON(scopeID: scope)
        }
        let nativeLegadoObjectFieldPut: @convention(block) (String, String, String) -> Bool = { [unowned self] requestedScope, key, encodedValue in
            guard let scope = self.authorizedSourceScope(requestedScope) else { return false }
            return self.setLegadoObjectField(
                scopeID: scope,
                key: key,
                encodedValue: encodedValue
            )
        }
        let nativeSourceGetVariable: @convention(block) (String) -> String = { [unowned self] _ in
            guard let sourceKey = self.boundSourceKeyForCurrentContext() else { return "" }
            // The secure store is authoritative, including an explicit
            // removal during sign-out. Do not revive an old in-memory token.
            return self.cookieManager.getSourceVariable(for: sourceKey) ?? ""
        }
        let nativeSourcePutVariable: @convention(block) (String, String) -> Bool = { [unowned self] _, value in
            guard let sourceKey = self.boundSourceKeyForCurrentContext() else { return false }
            guard self.cookieManager.putSourceVariable(for: sourceKey, value: value) else { return false }
            self.setSourceVariable(sourceKey: sourceKey, value: value)
            return true
        }
        let nativeSourceRemoveVariable: @convention(block) (String) -> Bool = { [unowned self] _ in
            guard let sourceKey = self.boundSourceKeyForCurrentContext() else { return false }
            guard self.cookieManager.putSourceVariable(for: sourceKey, value: nil) else { return false }
            self.removeSourceVariable(sourceKey: sourceKey)
            return true
        }
        let nativeSourceGetLoginHeader: @convention(block) (String) -> String = { [unowned self] _ in
            guard let sourceKey = self.boundSourceKeyForCurrentContext() else { return "" }
            return self.cookieManager.getLoginHeader(for: sourceKey)
        }
        let nativeSourcePutLoginHeader: @convention(block) (String, String) -> Bool = { [unowned self] _, header in
            guard let sourceKey = self.boundSourceKeyForCurrentContext() else { return false }
            return self.cookieManager.putLoginHeader(for: sourceKey, header: header)
        }
        let nativeSourceRemoveLoginHeader: @convention(block) (String) -> Bool = { [unowned self] _ in
            guard let sourceKey = self.boundSourceKeyForCurrentContext() else { return false }
            return self.cookieManager.removeLoginHeader(for: sourceKey)
        }
        let nativeSourceGetLoginInfo: @convention(block) (String) -> String = { [unowned self] _ in
            guard let sourceKey = self.boundSourceKeyForCurrentContext() else { return "" }
            return self.cookieManager.getLoginInfo(for: sourceKey)
        }
        let nativeSourceGetLoginInfoMap: @convention(block) (String) -> String = { [unowned self] _ in
            guard let sourceKey = self.boundSourceKeyForCurrentContext() else { return "{}" }
            let info = self.cookieManager.getLoginInfoMap(for: sourceKey)
            return JSONSafeValue.string(from: info) ?? "{}"
        }
        let nativeSourcePutLoginInfo: @convention(block) (String, String) -> Bool = { [unowned self] _, info in
            guard let sourceKey = self.boundSourceKeyForCurrentContext() else { return false }
            return self.cookieManager.putLoginInfo(for: sourceKey, info: info)
        }
        let nativeSourceRemoveLoginInfo: @convention(block) (String) -> Bool = { [unowned self] _ in
            guard let sourceKey = self.boundSourceKeyForCurrentContext() else { return false }
            return self.cookieManager.removeLoginInfo(for: sourceKey)
        }
        let nativeAbsoluteURL: @convention(block) (String, String) -> String = { [unowned self] base, path in
            self.urlNormalizer.absoluteURL(base: base, path: path) ?? path
        }
        let nativeAjax: @convention(block) (String, JSValue?) -> String = { [unowned self] rawURL, baseHeaders in
            let response = self.performNativeRequest(
                rawURL: rawURL,
                baseHeaders: self.dictionaryToStrings(baseHeaders),
                defaultMethod: "GET",
                followRedirects: true
            )
            return response.errorMessage ?? response.body
        }
        let nativeHTTPGet: @convention(block) (String, JSValue?) -> JSValue? = { [unowned self] rawURL, headers in
            let response = self.performLowLevelRequest(
                rawURL: rawURL,
                baseHeaders: self.dictionaryToStrings(headers),
                method: "GET"
            )
            guard let context = JSContext.current() else {
                return nil
            }
            return self.httpResponseObject(response, in: context)
        }
        let nativeHTTPGetRedirecting: @convention(block) (String, JSValue?) -> JSValue? = { [unowned self] rawURL, headers in
            let response = self.performNativeRequest(
                rawURL: rawURL,
                baseHeaders: self.dictionaryToStrings(headers),
                defaultMethod: "GET",
                followRedirects: true
            )
            guard let context = JSContext.current() else {
                return nil
            }
            return self.httpResponseObject(response, in: context)
        }
        let nativeHTTPGetAll: @convention(block) (JSValue?, JSValue?) -> JSValue? = { [unowned self] urls, headers in
            guard let context = JSContext.current() else {
                return nil
            }
            let rawURLs = (urls?.toArray() ?? []).map { self.stringValue($0) }
            do {
                let responses = try self.performNativeBatch(
                    rawURLs: rawURLs,
                    baseHeaders: self.dictionaryToStrings(headers),
                    followRedirects: true
                )
                let output = JSValue(newArrayIn: context)
                for (index, response) in responses.enumerated() {
                    output?.setObject(self.httpResponseObject(response, in: context), atIndexedSubscript: index)
                }
                return output
            } catch {
                let output = JSValue(newObjectIn: context)
                output?.setObject(true, forKeyedSubscript: "__legadoError" as NSString)
                output?.setObject(error.localizedDescription, forKeyedSubscript: "errorMessage" as NSString)
                return output
            }
        }
        let nativeAjaxTestAll: @convention(block) (JSValue?, JSValue?, JSValue?) -> JSValue? = { [unowned self] urls, timeout, skipRateLimit in
            guard let context = JSContext.current() else {
                return nil
            }
            let rawURLs = (urls?.toArray() ?? []).map { self.stringValue($0) }
            let timeoutMs: Int = {
                if let timeout, !timeout.isUndefined, !timeout.isNull {
                    let val = Int(timeout.toInt32())
                    return val > 0 ? val : 10000
                }
                return 10000
            }()
            let skipRate = skipRateLimit?.toBool() ?? false
            let responses = self.performNativeAjaxTestAll(
                rawURLs: rawURLs,
                timeoutMs: timeoutMs,
                skipRateLimit: skipRate
            )
            let output = JSValue(newArrayIn: context)
            for (index, response) in responses.enumerated() {
                output?.setObject(self.httpResponseObject(response, in: context), atIndexedSubscript: index)
            }
            return output
        }
        let nativeHTTPConnect: @convention(block) (String, JSValue?, JSValue?) -> JSValue? = { [unowned self] rawURL, headers, replaceSourceHeadersValue in
            let replaceSourceHeaders = replaceSourceHeadersValue?.toBool() ?? false
            var response = self.performNativeRequest(
                rawURL: rawURL,
                baseHeaders: self.dictionaryToStrings(headers),
                defaultMethod: "GET",
                followRedirects: true,
                replaceSourceHeaders: replaceSourceHeaders
            )
            // Android connect() catches transport failures and returns the
            // synthetic StrResponse(url, stackTrace) constructor result. It
            // must not be treated like ajaxAll(), whose failed request
            // propagates through the response bridge.
            if let errorMessage = response.errorMessage {
                response = NativeHTTPResponse(
                    body: errorMessage,
                    headers: [:],
                    statusCode: 200,
                    finalURL: nil,
                    statusMessage: "OK"
                )
            }
            guard let context = JSContext.current() else {
                return nil
            }
            return self.httpResponseObject(response, in: context)
        }
        let nativeHTTPPost: @convention(block) (String, JSValue?, JSValue?) -> JSValue? = { [unowned self] rawURL, body, headers in
            let response = self.performLowLevelRequest(
                rawURL: rawURL,
                baseHeaders: self.dictionaryToStrings(headers),
                method: "POST",
                body: self.stringValue(body)
            )
            guard let context = JSContext.current() else {
                return nil
            }
            return self.httpResponseObject(response, in: context)
        }
        let nativeHTTPHead: @convention(block) (String, JSValue?) -> JSValue? = { [unowned self] rawURL, headers in
            let response = self.performLowLevelRequest(
                rawURL: rawURL,
                baseHeaders: self.dictionaryToStrings(headers),
                method: "HEAD"
            )
            guard let context = JSContext.current() else {
                return nil
            }
            return self.httpResponseObject(response, in: context)
        }
        let nativeRefreshTocURL: @convention(block) (String, String, JSValue?) -> String = { [unowned self] sourceKey, bookURL, bookValue in
            guard !Thread.isMainThread else {
                self.emitLog("[refreshTocUrl] skipped on main thread")
                return ""
            }
            let trimmedSourceKey = sourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedBookURL = bookURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSourceKey.isEmpty, !trimmedBookURL.isEmpty else {
                return ""
            }
            let bookDictionary = self.dictionaryToStrings(bookValue)
            // The context owns this installed block. Capturing the injection
            // context here would keep every fresh/discarded VM alive forever.
            if let currentContext = JSContext.current(),
               let reentrantHandler = self.currentEvaluationHooks(for: currentContext)?.refreshTocURL {
                return reentrantHandler(trimmedSourceKey, trimmedBookURL, bookDictionary) ?? ""
            }
            return self.refreshTocURLHandler?(trimmedSourceKey, trimmedBookURL, bookDictionary) ?? ""
        }

        // Cookie management native bridges
        // Write operations are allowed for any host the source chooses (login
        // state lives on the site's own domain). Reads are restricted to the
        // source's same-origin or hosts this source has written to (persisted
        // by CookieManager), preventing cookie theft across unrelated sites.
        let nativeCookieGet: @convention(block) (String) -> String = { [unowned self] url in
            guard self.currentSourceMayReadCookies(for: url) else { return "" }
            return self.currentSourceCookieJar().getCookie(for: url)
        }
        let nativeCookieSet: @convention(block) (String, String) -> Bool = { [unowned self] url, cookie in
            guard self.currentSourceMayWriteCookies(for: url) else { return false }
            let accepted = self.currentSourceCookieJar().setCookie(for: url, cookieString: cookie)
            if accepted {
                self.recordWrittenCookieHost(for: url)
            }
            return accepted
        }
        let nativeCookieReplace: @convention(block) (String, String) -> Bool = { [unowned self] url, cookies in
            guard self.currentSourceMayWriteCookies(for: url) else { return false }
            let accepted = self.currentSourceCookieJar().replaceCookie(for: url, cookieString: cookies)
            if accepted {
                self.recordWrittenCookieHost(for: url)
            }
            return accepted
        }
        let nativeCookieRemove: @convention(block) (String) -> Bool = { [unowned self] url in
            guard self.currentSourceMayWriteCookies(for: url) else { return false }
            let accepted = self.currentSourceCookieJar().removeCookie(for: url)
            if accepted {
                self.recordWrittenCookieHost(for: url)
            }
            return accepted
        }
        let nativeCookieGetAll: @convention(block) (String) -> String = { [unowned self] url in
            guard self.currentSourceMayReadCookies(for: url) else { return "[]" }
            let cookies = self.currentSourceCookieJar().getCookies(for: url)
            return JSONSafeValue.string(from: cookies) ?? "[]"
        }

        // WebView JS bridge native bridges
        let nativeWebView: @convention(block) (String, String, String) -> String = { [weak self] html, url, js in
            guard let self = self, let handler = self.webViewHandler else {
                return ""
            }
            let result = self.performWebViewCall(
                request: WebViewRequest(
                    html: html,
                    url: url,
                    js: js,
                    sourceRegex: nil,
                    overrideURLRegex: nil,
                    sourceKey: self.boundSourceKeyForCurrentContext()
                ),
                handler: handler
            )
            return result.source
        }
        let nativeWebViewGetSource: @convention(block) (String, String, String, String) -> String = { [weak self] html, url, js, sourceRegex in
            guard let self = self, let handler = self.webViewHandler else {
                return ""
            }
            let result = self.performWebViewCall(
                request: WebViewRequest(
                    html: html,
                    url: url,
                    js: js.isEmpty ? "document.documentElement.outerHTML" : js,
                    sourceRegex: sourceRegex,
                    overrideURLRegex: nil,
                    sourceKey: self.boundSourceKeyForCurrentContext()
                ),
                handler: handler
            )
            return result.source
        }
        let nativeWebViewGetOverrideUrl: @convention(block) (String, String, String, String) -> String = { [weak self] html, url, js, overrideURLRegex in
            guard let self = self, let handler = self.webViewHandler else {
                return ""
            }
            let result = self.performWebViewCall(
                request: WebViewRequest(
                    html: html,
                    url: url,
                    js: js.isEmpty ? "window.location.href" : js,
                    sourceRegex: nil,
                    overrideURLRegex: overrideURLRegex,
                    sourceKey: self.boundSourceKeyForCurrentContext()
                ),
                handler: handler
            )
            return self.nonBlank(result.overrideURL) ?? ""
        }
        let nativeWebViewGetOverrideUrlWithJS: @convention(block) (String, String, String, String) -> String = { [weak self] html, url, js, overrideURLRegex in
            guard let self = self, let handler = self.webViewHandler else {
                return ""
            }
            let result = self.performWebViewCall(
                request: WebViewRequest(
                    html: html,
                    url: url,
                    js: js.isEmpty ? "window.location.href" : js,
                    sourceRegex: nil,
                    overrideURLRegex: overrideURLRegex,
                    sourceKey: self.boundSourceKeyForCurrentContext()
                ),
                handler: handler
            )
            return self.nonBlank(result.overrideURL) ?? ""
        }

        // Cache file management native bridges
        let nativeCachePutFile: @convention(block) (String, String) -> Bool = { [unowned self] key, value in
            self.cacheFileManager.putFile(key, value: value)
        }
        let nativeCacheGetFile: @convention(block) (String) -> String = { [unowned self] key in
            self.cacheFileManager.getFile(key)
        }
        let nativeCacheReadFile: @convention(block) (String) -> [NSNumber] = { [unowned self] path in
            guard let data = self.cacheFileManager.readSourceFile(path) else { return [] }
            return data.map { NSNumber(value: Int($0)) }
        }
        let nativeReadTxtFile: @convention(block) (String, String) -> String = { [unowned self] path, charsetName in
            self.cacheFileManager.readSourceTxtFile(path, charsetName: charsetName.isEmpty ? nil : charsetName)
        }
        let nativeCacheDeleteFile: @convention(block) (String) -> Bool = { [unowned self] key in
            self.cacheFileManager.deleteFile(key)
        }
        let nativeCacheCacheFile: @convention(block) (String, Int) -> String = { [unowned self] url, saveTime in
            // Android parity (oracle/cachefile-content): java.cacheFile
            // returns the file CONTENT, fetched through the unified
            // transport (source headers/cookies/redirects), never a key.
            self.cacheFileManager.cacheFileContent(url, saveTime: saveTime > 0 ? saveTime : nil) { fetchURL in
                self.performNativeDataRequest(
                    rawURL: fetchURL,
                    baseHeaders: [:],
                    defaultMethod: "GET",
                    followRedirects: true
                )
            }
        }
        let nativeDownloadFile: @convention(block) (String, JSValue?) -> String = { [unowned self] url, headers in
            guard let data = self.performNativeDataRequest(
                rawURL: url,
                baseHeaders: self.dictionaryToStrings(headers),
                defaultMethod: "GET",
                followRedirects: true
            ) else {
                return ""
            }
            return self.cacheFileManager.storeDownloadedFile(data, sourceURL: url)
        }
        let nativeCacheImportScript: @convention(block) (String) -> String = { [unowned self] urlOrKey in
            self.cacheFileManager.importScript(urlOrKey)
        }
        let nativeCacheExists: @convention(block) (String) -> Bool = { [unowned self] key in
            self.cacheFileManager.exists(key)
        }
        let nativeCacheFileSize: @convention(block) (String) -> Int = { [unowned self] key in
            Int(self.cacheFileManager.fileSize(key))
        }

        // Symmetric/Asymmetric crypto native bridges
        let nativeSymmetricEncrypt: @convention(block) (String, String, String, String) -> String = { [unowned self] data, algo, key, iv in
            let crypto = try? self.cryptoBridge.createSymmetricCrypto(trans: algo, key: key, iv: iv)
            return crypto?.encrypt(data) ?? ""
        }
        let nativeSymmetricDecrypt: @convention(block) (String, String, String, String) -> String = { [unowned self] data, algo, key, iv in
            let crypto = try? self.cryptoBridge.createSymmetricCrypto(trans: algo, key: key, iv: iv)
            return crypto?.decrypt(data) ?? ""
        }
        // Byte-array-in / byte-array-out symmetric decrypt for java.util.Cipher bridge.
        // Accepts ciphertext as a JSValue array-of-numbers, key bytes array, iv bytes array.
        // Returns decrypted plaintext as a JSValue array-of-numbers.
        let nativeSymmetricEncryptBytes: @convention(block) (JSValue, String, JSValue, JSValue) -> JSValue = { [unowned self] plainJSValue, algo, keyJSValue, ivJSValue in
            let context = JSContext.current()!
            guard let plainData = self.byteData(from: plainJSValue),
                  let keyData = self.byteData(from: keyJSValue) else {
                return JSValue(undefinedIn: context)
            }
            let ivData = self.byteData(from: ivJSValue) ?? Data()
            guard !keyData.isEmpty else { return JSValue(undefinedIn: context) }
            guard let encrypted = try? self.cryptoBridge.encryptSymmetricData(
                plainData,
                transformation: algo.uppercased(),
                key: keyData,
                iv: ivData
            ) else { return JSValue(undefinedIn: context) }
            let result = encrypted.map { NSNumber(value: Int8(bitPattern: $0)) }
            return JSValue(object: result, in: context)
        }
        let nativeSymmetricDecryptBytes: @convention(block) (JSValue, String, JSValue, JSValue) -> JSValue = { [unowned self] cipherJSValue, algo, keyJSValue, ivJSValue in
            let context = JSContext.current()!
            guard let cipherData = self.byteData(from: cipherJSValue),
                  let keyData = self.byteData(from: keyJSValue) else {
                return JSValue(undefinedIn: context)
            }
            let ivData = self.byteData(from: ivJSValue) ?? Data()
            guard !cipherData.isEmpty, !keyData.isEmpty else { return JSValue(undefinedIn: context) }
            guard let decrypted = try? self.cryptoBridge.decryptSymmetricData(
                cipherData,
                transformation: algo.uppercased(),
                key: keyData,
                iv: ivData
            ) else { return JSValue(undefinedIn: context) }
            let result = decrypted.map { NSNumber(value: Int($0)) }
            return JSValue(object: result, in: context)
        }
        let nativeAsymmetricEncrypt: @convention(block) (String, String, String, Bool) -> String = { [unowned self] data, trans, key, usePublicKey in
            self.cryptoBridge.asymmetricEncrypt(
                data,
                algorithm: trans,
                key: key,
                usePublicKey: usePublicKey
            )
        }
        let nativeAsymmetricEncryptHex: @convention(block) (String, String, String, Bool) -> String = { [unowned self] data, trans, key, usePublicKey in
            let base64 = self.cryptoBridge.asymmetricEncrypt(
                data,
                algorithm: trans,
                key: key,
                usePublicKey: usePublicKey
            )
            guard let encrypted = Data(base64Encoded: base64) else { return "" }
            return encrypted.map { String(format: "%02x", $0) }.joined()
        }
        let nativeAsymmetricDecrypt: @convention(block) (String, String, String, Bool) -> String = { [unowned self] data, trans, key, usePublicKey in
            self.cryptoBridge.asymmetricDecrypt(
                data,
                algorithm: trans,
                key: key,
                usePublicKey: usePublicKey
            )
        }
        let nativeSign: @convention(block) (String, String, String) -> String = { [unowned self] data, algorithm, privateKey in
            self.cryptoBridge.sign(data, algorithm: algorithm, privateKey: privateKey)
        }
        let nativeSignHex: @convention(block) (String, String, String) -> String = { [unowned self] data, algorithm, privateKey in
            self.cryptoBridge.signHex(data, algorithm: algorithm, privateKey: privateKey)
        }
        let nativeVerify: @convention(block) (String, String, String, String) -> Bool = { [unowned self] data, signature, algorithm, publicKey in
            self.cryptoBridge.verify(
                data,
                signature: signature,
                algorithm: algorithm,
                publicKey: publicKey
            )
        }

        // Archive native bridges
        let nativeUnzipFile: @convention(block) (String) -> String = { [unowned self] path in
            guard let safePath = self.sourceLocalFilePath(path) else { return "" }
            return self.registerSourceArchiveDirectory(self.archiveManager.unzipFile(path: safePath))
        }
        let nativeUnrarFile: @convention(block) (String, String) -> String = { [unowned self] path, password in
            guard let safePath = self.sourceLocalFilePath(path) else { return "" }
            return self.registerSourceArchiveDirectory(
                self.archiveManager.unrarFile(path: safePath, password: password.isEmpty ? nil : password)
            )
        }
        let nativeUn7zFile: @convention(block) (String, String) -> String = { [unowned self] path, password in
            guard let safePath = self.sourceLocalFilePath(path) else { return "" }
            return self.registerSourceArchiveDirectory(
                self.archiveManager.un7zFile(path: safePath, password: password.isEmpty ? nil : password)
            )
        }
        let nativeUnArchiveFile: @convention(block) (String) -> String = { [unowned self] path in
            guard let safePath = self.sourceLocalFilePath(path) else { return "" }
            return self.registerSourceArchiveDirectory(self.archiveManager.unArchiveFile(path: safePath))
        }
        let nativeGetZipStringContent: @convention(block) (String, String, String) -> String = { [unowned self] path, entryName, charsetName in
            guard let safeInput = self.sourceArchiveContentInput(path) else { return "" }
            return self.archiveManager.getZipStringContent(
                path: safeInput,
                entryName: entryName.isEmpty ? nil : entryName,
                charsetName: charsetName.isEmpty ? nil : charsetName
            )
        }
        let nativeGetZipByteArrayContent: @convention(block) (String, String) -> [NSNumber] = { [unowned self] path, entryName in
            guard let safeInput = self.sourceArchiveContentInput(path) else { return [] }
            guard let data = self.archiveManager.getZipByteArrayContent(
                path: safeInput,
                entryName: entryName.isEmpty ? nil : entryName
            ) else {
                return []
            }
            return data.map { NSNumber(value: Int($0)) }
        }
        let nativeGetRarStringContent: @convention(block) (String, String, String, String) -> String = { [unowned self] path, entryName, charsetName, password in
            guard let safeInput = self.sourceArchiveContentInput(path) else { return "" }
            return self.archiveManager.getRarStringContent(
                path: safeInput,
                entryName: entryName.isEmpty ? nil : entryName,
                charsetName: charsetName.isEmpty ? nil : charsetName,
                password: password.isEmpty ? nil : password
            )
        }
        let nativeGetRarByteArrayContent: @convention(block) (String, String, String) -> [NSNumber] = { [unowned self] path, entryName, password in
            guard let safeInput = self.sourceArchiveContentInput(path) else { return [] }
            guard let data = self.archiveManager.getRarByteArrayContent(
                path: safeInput,
                entryName: entryName.isEmpty ? nil : entryName,
                password: password.isEmpty ? nil : password
            ) else {
                return []
            }
            return data.map { NSNumber(value: Int($0)) }
        }
        let nativeGet7zStringContent: @convention(block) (String, String, String, String) -> String = { [unowned self] path, entryName, charsetName, password in
            guard let safeInput = self.sourceArchiveContentInput(path) else { return "" }
            return self.archiveManager.get7zStringContent(
                path: safeInput,
                entryName: entryName.isEmpty ? nil : entryName,
                charsetName: charsetName.isEmpty ? nil : charsetName,
                password: password.isEmpty ? nil : password
            )
        }
        let nativeGet7zByteArrayContent: @convention(block) (String, String, String) -> [NSNumber] = { [unowned self] path, entryName, password in
            guard let safeInput = self.sourceArchiveContentInput(path) else { return [] }
            guard let data = self.archiveManager.get7zByteArrayContent(
                path: safeInput,
                entryName: entryName.isEmpty ? nil : entryName,
                password: password.isEmpty ? nil : password
            ) else {
                return []
            }
            return data.map { NSNumber(value: Int($0)) }
        }
        let nativeGetTxtInFolder: @convention(block) (String) -> String = { [unowned self] path in
            guard let safePath = self.registeredSourceArchiveDirectory(path) else { return "" }
            return self.archiveManager.getTxtInFolder(folderPath: safePath)
        }
        let nativeURLEncoderEncode: @convention(block) (String, String) -> String = { [unowned self] value, charsetName in
            self.formURLEncodedString(value, charsetName: charsetName)
        }
        let nativeToNumChapter: @convention(block) (String) -> String = { [unowned self] text in
            self.chapterTitleWithArabicNumerals(from: text)
        }
        let nativeToURL: @convention(block) (String) -> [String: Any] = { [unowned self] raw in
            self.toURLValue(from: raw)
        }
        let nativeRandomUUID: @convention(block) () -> String = {
            UUID().uuidString
        }
        let nativeAndroidId: @convention(block) () -> String = { [unowned self] in
            guard let owner = self.boundSourceKeyForCurrentContext(),
                  ShushanLoginProfile.matches(sourceKey: owner) else { return self.sourceSessionIdentifier }
            return (try? KeychainCredentialStore.shared.shushanDeviceIdentifier()) ?? ""
        }
        let nativeGetWebViewUA: @convention(block) () -> String = {
            Self.defaultWebViewUserAgent(for: nil)
        }
        let nativeLogType: @convention(block) (Any?) -> String = { value in
            Self.jsValueType(value)
        }
        let nativeJavaGetFile: @convention(block) (String) -> String = { [unowned self] path in
            self.cacheFileManager.getFile(path)
        }
        let nativeJavaReadFile: @convention(block) (String) -> [NSNumber] = { [unowned self] path in
            guard let data = self.cacheFileManager.readSourceFile(path) else { return [] }
            return data.map { NSNumber(value: Int($0)) }
        }
        let nativeJSLibFile: @convention(block) (String) -> String = { [unowned self] urlOrKey in
            // jsLib comes from third-party source JSON and this global is callable
            // by any source script, so file:// entries get the same cache-root
            // sandbox as nativeTool.readTxtFile. Android SharedJsScope loads only
            // http(s) jsLib entries, so nothing outside the cache needs to load.
            self.cacheFileManager.readSourceTxtFile(urlOrKey)
        }

        // UI/Utility native bridges
        let nativeToast: @convention(block) (String, Int) -> Void = { [unowned self] message, isLong in
            self.emitLog("[toast] \(isLong == 1 ? "long: " : "")\(message)")
            self.toastHandler?(ToastRequest(
                message: message,
                isLong: isLong == 1,
                sourceKey: self.boundSourceKeyForCurrentContext()
            ))
        }
        let nativeHtmlFormat: @convention(block) (String) -> String = { [unowned self] html in
            self.htmlFormatKeepImg(html)
        }
        let nativeOpenUrl: @convention(block) (String, String) -> Void = { [unowned self] url, mimeType in
            self.openExternalURL(url, mimeType: mimeType)
        }
        let nativeCopyText: @convention(block) (String) -> Void = { [unowned self] text in
            self.emitLog("[copyText] \(self.truncated(text, limit: 160))")
            #if canImport(UIKit)
            UIPasteboard.general.string = text
            #endif
        }
        let nativeStartBrowser: @convention(block) (String, String, String) -> Void = { [unowned self] url, title, userAgent in
            self.emitLog("[startBrowser] host=\(URL(string: url)?.host ?? "local")")
            // Legado 的 startBrowser 进入应用内 WebView，用户完成登录/验证后
            // 仍然要把当前页面的 Cookie 留在书源 CookieStore 中。跳 Safari
            // 会切断这条链路，导致回到阅读器后仍被判定为未登录。
            self.presentSourceBrowser(
                url: url,
                title: title.isEmpty ? "书源网页" : title,
                html: nil,
                javaScript: nil,
                browserOptions: userAgent.isEmpty ? "" : "{\"userAgent\":\(String(reflecting: userAgent))}"
            )
        }
        let nativeShowBrowser: @convention(block) (String, String, String, String) -> Void = { [unowned self] url, html, javaScript, options in
            self.emitLog("[showBrowser] host=\(URL(string: url)?.host ?? "local"), html=\(html.isEmpty ? 0 : html.count), options=\(self.truncated(options, limit: 120))")
            self.presentSourceBrowser(
                url: url,
                title: "书源网页",
                html: html.isEmpty ? nil : html,
                javaScript: javaScript.isEmpty ? nil : javaScript,
                browserOptions: options
            )
        }
        let nativeStartBrowserAwait: @convention(block) (String, String, Bool, String) -> JSValue? = { [unowned self] url, title, refetchAfterSuccess, userAgent in
            self.emitLog("[startBrowserAwait] host=\(URL(string: url)?.host ?? "local"), refetch=\(refetchAfterSuccess)")
            // 对标 Android SourceVerificationHelp.getVerificationResult(useBrowser=true)
            return self.presentSourceBrowserAndWait(
                url: url,
                title: String(title),
                verificationEnable: true,
                refetchAfterSuccess: Bool(refetchAfterSuccess),
                userAgent: userAgent.isEmpty ? nil : userAgent
            )
        }
        let nativeGetVerificationCode: @convention(block) (String) -> String = { [unowned self] imageUrl in
            self.promptVerificationCodeWithImage(imageURL: imageUrl)
        }
        let nativeQueryTTF: @convention(block) (JSValue?, Bool, JSValue?) -> String = { [unowned self] value, useCache, headers in
            self.queryTTFID(value: value, useCache: useCache, headers: self.dictionaryToStrings(headers))
        }
        let nativeTTFGetGlyfByUnicode: @convention(block) (String, Int) -> String = { [unowned self] id, code in
            self.ttfRegistry.query(for: id)?.glyfByUnicode(code) ?? ""
        }
        let nativeTTFGetGlyfIDByUnicode: @convention(block) (String, Int) -> Int = { [unowned self] id, code in
            self.ttfRegistry.query(for: id)?.glyfIDByUnicode(code) ?? 0
        }
        let nativeTTFGetUnicodeByGlyf: @convention(block) (String, String) -> Int = { [unowned self] id, glyph in
            self.ttfRegistry.query(for: id)?.unicodeByGlyf(glyph) ?? 0
        }
        let nativeTTFIsBlankUnicode: @convention(block) (Int) -> Bool = { code in
            TTFQuery.isBlankUnicode(code)
        }
        let nativeReplaceFont: @convention(block) (String, String, String, Bool) -> String = { [unowned self] text, errorID, correctID, filter in
            self.ttfRegistry.replaceFont(text: text, errorID: errorID, correctID: correctID, filter: filter)
        }
        let nativeSingleFlight: @convention(block) (String, JSValue?, Double) -> Void = { [unowned self] name, action, timeoutMs in
            let currentCtx = JSContext.current()
            do {
                let concurrencyKey = try self.resolveSourceConcurrencyKey(name, context: currentCtx)
                try SourceLock.singleFlight(key: concurrencyKey, waitMs: timeoutMs) {
                    guard let action, !action.isUndefined, !action.isNull else { return }
                    action.call(withArguments: [])
                    if let exc = currentCtx?.exception, !exc.isUndefined, !exc.isNull {
                        let message = JSContextExceptionSupport.formatException(
                            exc,
                            in: currentCtx,
                            fallback: "singleFlight action threw"
                        )
                        throw ReaderError.javaScriptExecutionFailed(message)
                    }
                }
            } catch {
                if let currentCtx {
                    currentCtx.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: currentCtx)
                }
            }
        }
        let nativeLock: @convention(block) (String, JSValue?, Double) -> Void = { [unowned self] name, action, timeoutMs in
            let currentCtx = JSContext.current()
            do {
                let concurrencyKey = try self.resolveSourceConcurrencyKey(name, context: currentCtx)
                try SourceLock.lock(key: concurrencyKey, waitMs: timeoutMs) {
                    guard let action, !action.isUndefined, !action.isNull else { return }
                    action.call(withArguments: [])
                }
            } catch {
                if let currentCtx {
                    currentCtx.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: currentCtx)
                }
            }
        }
        let nativeTick: @convention(block) (String) -> Int32 = { [unowned self] name in
            let currentCtx = JSContext.current()
            do {
                let concurrencyKey = try self.resolveSourceConcurrencyKey(name, context: currentCtx)
                return Int32(SourceLock.tick(key: concurrencyKey))
            } catch {
                if let currentCtx {
                    currentCtx.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: currentCtx)
                }
                return 0
            }
        }
        let nativeSourceRefreshJSLib: @convention(block) (String, String) -> Void = { [weak self] sourceKey, jsLib in
            guard let self else { return }
            self.refreshJSLib(for: jsLib)
        }
        let nativeSourcePutConcurrent: @convention(block) (String, String) -> Void = { sourceKey, rate in
            HTTPSourceConcurrentRateLimiterStore.shared.updateConcurrentRate(key: sourceKey, rate: rate)
        }
        let nativeIsMainThread: @convention(block) () -> Bool = {
            Thread.isMainThread
        }
        let nativeIsNightTheme: @convention(block) () -> Bool = {
            #if canImport(UIKit)
            if Thread.isMainThread {
                return UITraitCollection.current.userInterfaceStyle == .dark
            }
            #endif
            return false
        }
        let nativeCacheContent: @convention(block) (JSValue?, JSValue?) -> [String: Any]? = { [weak self] rawChapter, rawContent in
            guard let self, let context = JSContext.current() else {
                return ["__error": "java.cacheContent 只能在批量正文规则中调用"]
            }
            guard let batchContext = self.currentEvaluationHooks(for: context)?.batchContext else {
                return ["__error": "java.cacheContent 只能在批量正文规则中调用"]
            }
            let content = rawContent?.toString() ?? ""
            let identifier: Any?
            if let rawChapter {
                if rawChapter.isNull || rawChapter.isUndefined {
                    identifier = nil
                } else if rawChapter.isNumber {
                    // Numbers (array indices or chapter indices) are strictly rejected!
                    identifier = rawChapter.toNumber()
                } else if rawChapter.isString {
                    identifier = rawChapter.toString()
                } else if rawChapter.isObject {
                    if let dict = rawChapter.toDictionary() {
                        identifier = dict
                    } else {
                        identifier = rawChapter
                    }
                } else {
                    identifier = nil
                }
            } else {
                identifier = nil
            }
            do {
                let saved = try batchContext.saveContent(identifier: identifier, content: content)
                return ["success": saved]
            } catch {
                return ["__error": error.localizedDescription]
            }
        }

        context.setObject(md5, forKeyedSubscript: "_nativeMD5" as NSString)
        context.setObject(sha1, forKeyedSubscript: "_nativeSHA1" as NSString)
        context.setObject(sha256, forKeyedSubscript: "_nativeSHA256" as NSString)
        context.setObject(hmacSHA256, forKeyedSubscript: "_nativeHmacSHA256" as NSString)
        context.setObject(md5_16, forKeyedSubscript: "_nativeMD5_16" as NSString)
        context.setObject(digestHex, forKeyedSubscript: "_nativeDigestHex" as NSString)
        context.setObject(hmacHex, forKeyedSubscript: "_nativeHmacHex" as NSString)
        context.setObject(nativeDigestBase64Str, forKeyedSubscript: "_nativeDigestBase64Str" as NSString)
        context.setObject(nativeHMacBase64, forKeyedSubscript: "_nativeHMacBase64" as NSString)
        context.setObject(aesDecryptCBC, forKeyedSubscript: "_nativeAesDecryptCBC" as NSString)
        context.setObject(aesEncryptCBC, forKeyedSubscript: "_nativeAesEncryptCBC" as NSString)
        context.setObject(atob, forKeyedSubscript: "atob" as NSString)
        context.setObject(btoa, forKeyedSubscript: "btoa" as NSString)
        context.setObject(nativeLog, forKeyedSubscript: "_nativeLog" as NSString)
        context.setObject(nativeBase64Decode, forKeyedSubscript: "_nativeBase64Decode" as NSString)
        context.setObject(nativeBase64DecodeWithCharset, forKeyedSubscript: "_nativeBase64DecodeWithCharset" as NSString)
        context.setObject(nativeBase64DecodeWithFlags, forKeyedSubscript: "_nativeBase64DecodeWithFlags" as NSString)
        context.setObject(nativeBase64Encode, forKeyedSubscript: "_nativeBase64Encode" as NSString)
        context.setObject(nativeBase64EncodeBytes, forKeyedSubscript: "_nativeBase64EncodeBytes" as NSString)
        context.setObject(nativeBase64DecodeToByteArray, forKeyedSubscript: "_nativeBase64DecodeToByteArray" as NSString)
        context.setObject(nativeStrToBytes, forKeyedSubscript: "_nativeStrToBytes" as NSString)
        context.setObject(nativeMessageDigestBytes, forKeyedSubscript: "_nativeMessageDigestBytes" as NSString)
        context.setObject(nativeBytesToStr, forKeyedSubscript: "_nativeBytesToStr" as NSString)
        context.setObject(nativeHexDecodeToByteArray, forKeyedSubscript: "_nativeHexDecodeToByteArray" as NSString)
        context.setObject(nativeHexDecodeToString, forKeyedSubscript: "_nativeHexDecodeToString" as NSString)
        context.setObject(nativeHexEncodeToString, forKeyedSubscript: "_nativeHexEncodeToString" as NSString)
        context.setObject(nativeTimeFormat, forKeyedSubscript: "_nativeTimeFormat" as NSString)
        context.setObject(nativeTimeFormatUTC, forKeyedSubscript: "_nativeTimeFormatUTC" as NSString)
        context.setObject(nativeTraditionalToSimplified, forKeyedSubscript: "_nativeT2S" as NSString)
        context.setObject(nativeSimplifiedToTraditional, forKeyedSubscript: "_nativeS2T" as NSString)
        context.setObject(nativeSetCache, forKeyedSubscript: "_nativeSetCache" as NSString)
        context.setObject(nativeGetCache, forKeyedSubscript: "_nativeGetCache" as NSString)
        context.setObject(nativeXPathValues, forKeyedSubscript: "_nativeXPathValues" as NSString)
        context.setObject(nativeCSSSelect, forKeyedSubscript: "_nativeCSSSelect" as NSString)
        context.setObject(nativeJsoupUnescapeEntities, forKeyedSubscript: "_nativeJsoupUnescapeEntities" as NSString)
        context.setObject(nativeJsoupDocumentText, forKeyedSubscript: "_nativeJsoupDocumentText" as NSString)
        context.setObject(nativeLegadoPut, forKeyedSubscript: "_nativeLegadoPut" as NSString)
        context.setObject(nativeLegadoGet, forKeyedSubscript: "_nativeLegadoGet" as NSString)
        context.setObject(nativeLegadoRemove, forKeyedSubscript: "_nativeLegadoRemove" as NSString)
        context.setObject(nativeLegadoObjectFieldsGet, forKeyedSubscript: "_nativeLegadoObjectFieldsGet" as NSString)
        context.setObject(nativeLegadoObjectFieldPut, forKeyedSubscript: "_nativeLegadoObjectFieldPut" as NSString)
        context.setObject(nativeSourceGetVariable, forKeyedSubscript: "_nativeSourceGetVariable" as NSString)
        context.setObject(nativeSourcePutVariable, forKeyedSubscript: "_nativeSourcePutVariable" as NSString)
        context.setObject(nativeSourceRemoveVariable, forKeyedSubscript: "_nativeSourceRemoveVariable" as NSString)
        context.setObject(nativeSourceGetLoginHeader, forKeyedSubscript: "_nativeSourceGetLoginHeader" as NSString)
        context.setObject(nativeSourcePutLoginHeader, forKeyedSubscript: "_nativeSourcePutLoginHeader" as NSString)
        context.setObject(nativeSourceRemoveLoginHeader, forKeyedSubscript: "_nativeSourceRemoveLoginHeader" as NSString)
        context.setObject(nativeSourceGetLoginInfo, forKeyedSubscript: "_nativeSourceGetLoginInfo" as NSString)
        context.setObject(nativeSourceGetLoginInfoMap, forKeyedSubscript: "_nativeSourceGetLoginInfoMap" as NSString)
        context.setObject(nativeSourcePutLoginInfo, forKeyedSubscript: "_nativeSourcePutLoginInfo" as NSString)
        context.setObject(nativeSourceRemoveLoginInfo, forKeyedSubscript: "_nativeSourceRemoveLoginInfo" as NSString)
        context.setObject(nativeAbsoluteURL, forKeyedSubscript: "_nativeAbsoluteURL" as NSString)
        context.setObject(nativeAjax, forKeyedSubscript: "_nativeAjax" as NSString)
        context.setObject(nativeHTTPGet, forKeyedSubscript: "_nativeHTTPGet" as NSString)
        context.setObject(nativeHTTPGetRedirecting, forKeyedSubscript: "_nativeHTTPGetRedirecting" as NSString)
        context.setObject(nativeHTTPGetAll, forKeyedSubscript: "_nativeHTTPGetAll" as NSString)
        context.setObject(nativeHTTPConnect, forKeyedSubscript: "_nativeHTTPConnect" as NSString)
        context.setObject(nativeHTTPPost, forKeyedSubscript: "_nativeHTTPPost" as NSString)
        context.setObject(nativeHTTPHead, forKeyedSubscript: "_nativeHTTPHead" as NSString)
        context.setObject(nativeRefreshTocURL, forKeyedSubscript: "_nativeRefreshTocUrl" as NSString)
        context.setObject(nativeCookieGet, forKeyedSubscript: "_nativeCookieGet" as NSString)
        context.setObject(nativeCookieSet, forKeyedSubscript: "_nativeCookieSet" as NSString)
        context.setObject(nativeCookieReplace, forKeyedSubscript: "_nativeCookieReplace" as NSString)
        context.setObject(nativeCookieRemove, forKeyedSubscript: "_nativeCookieRemove" as NSString)
        context.setObject(nativeCookieGetAll, forKeyedSubscript: "_nativeCookieGetAll" as NSString)
        context.setObject(nativeWebView, forKeyedSubscript: "_nativeWebView" as NSString)
        context.setObject(nativeWebViewGetSource, forKeyedSubscript: "_nativeWebViewGetSource" as NSString)
        context.setObject(nativeWebViewGetOverrideUrl, forKeyedSubscript: "_nativeWebViewGetOverrideUrl" as NSString)
        context.setObject(nativeWebViewGetOverrideUrlWithJS, forKeyedSubscript: "_nativeWebViewGetOverrideUrlWithJS" as NSString)
        context.setObject(nativeCachePutFile, forKeyedSubscript: "_nativeCachePutFile" as NSString)
        context.setObject(nativeCacheGetFile, forKeyedSubscript: "_nativeCacheGetFile" as NSString)
        context.setObject(nativeCacheReadFile, forKeyedSubscript: "_nativeCacheReadFile" as NSString)
        context.setObject(nativeReadTxtFile, forKeyedSubscript: "_nativeReadTxtFile" as NSString)
        context.setObject(nativeCacheDeleteFile, forKeyedSubscript: "_nativeCacheDeleteFile" as NSString)
        context.setObject(nativeCacheCacheFile, forKeyedSubscript: "_nativeCacheCacheFile" as NSString)
        context.setObject(nativeDownloadFile, forKeyedSubscript: "_nativeDownloadFile" as NSString)
        context.setObject(nativeCacheImportScript, forKeyedSubscript: "_nativeCacheImportScript" as NSString)
        context.setObject(nativeCacheExists, forKeyedSubscript: "_nativeCacheExists" as NSString)
        context.setObject(nativeCacheFileSize, forKeyedSubscript: "_nativeCacheFileSize" as NSString)
        context.setObject(nativeSymmetricEncrypt, forKeyedSubscript: "_nativeSymmetricEncrypt" as NSString)
        context.setObject(nativeSymmetricDecrypt, forKeyedSubscript: "_nativeSymmetricDecrypt" as NSString)
        context.setObject(nativeSymmetricEncryptBytes, forKeyedSubscript: "_nativeSymmetricEncryptBytes" as NSString)
        context.setObject(nativeSymmetricDecryptBytes, forKeyedSubscript: "_nativeSymmetricDecryptBytes" as NSString)
        context.setObject(nativeAsymmetricEncrypt, forKeyedSubscript: "_nativeAsymmetricEncrypt" as NSString)
        context.setObject(nativeAsymmetricEncryptHex, forKeyedSubscript: "_nativeAsymmetricEncryptHex" as NSString)
        context.setObject(nativeAsymmetricDecrypt, forKeyedSubscript: "_nativeAsymmetricDecrypt" as NSString)
        context.setObject(nativeSign, forKeyedSubscript: "_nativeSign" as NSString)
        context.setObject(nativeSignHex, forKeyedSubscript: "_nativeSignHex" as NSString)
        context.setObject(nativeVerify, forKeyedSubscript: "_nativeVerify" as NSString)
        context.setObject(nativeUnzipFile, forKeyedSubscript: "_nativeUnzipFile" as NSString)
        context.setObject(nativeUnrarFile, forKeyedSubscript: "_nativeUnrarFile" as NSString)
        context.setObject(nativeUn7zFile, forKeyedSubscript: "_nativeUn7zFile" as NSString)
        context.setObject(nativeUnArchiveFile, forKeyedSubscript: "_nativeUnArchiveFile" as NSString)
        context.setObject(nativeGetZipStringContent, forKeyedSubscript: "_nativeGetZipStringContent" as NSString)
        context.setObject(nativeGetZipByteArrayContent, forKeyedSubscript: "_nativeGetZipByteArrayContent" as NSString)
        context.setObject(nativeGetRarStringContent, forKeyedSubscript: "_nativeGetRarStringContent" as NSString)
        context.setObject(nativeGetRarByteArrayContent, forKeyedSubscript: "_nativeGetRarByteArrayContent" as NSString)
        context.setObject(nativeGet7zStringContent, forKeyedSubscript: "_nativeGet7zStringContent" as NSString)
        context.setObject(nativeGet7zByteArrayContent, forKeyedSubscript: "_nativeGet7zByteArrayContent" as NSString)
        context.setObject(nativeGetTxtInFolder, forKeyedSubscript: "_nativeGetTxtInFolder" as NSString)
        context.setObject(nativeURLEncoderEncode, forKeyedSubscript: "_nativeURLEncoderEncode" as NSString)
        context.setObject(nativeToNumChapter, forKeyedSubscript: "_nativeToNumChapter" as NSString)
        context.setObject(nativeToURL, forKeyedSubscript: "_nativeToURL" as NSString)
        context.setObject(nativeRandomUUID, forKeyedSubscript: "_nativeRandomUUID" as NSString)
        context.setObject(nativeAndroidId, forKeyedSubscript: "_nativeAndroidId" as NSString)
        context.setObject(nativeGetWebViewUA, forKeyedSubscript: "_nativeGetWebViewUA" as NSString)
        context.setObject(nativeLogType, forKeyedSubscript: "_nativeLogType" as NSString)
        context.setObject(nativeJavaGetFile, forKeyedSubscript: "_nativeJavaGetFile" as NSString)
        context.setObject(nativeJavaReadFile, forKeyedSubscript: "_nativeJavaReadFile" as NSString)
        context.setObject(nativeJSLibFile, forKeyedSubscript: "_nativeJSLibFile" as NSString)
        context.setObject(nativeToast, forKeyedSubscript: "_nativeToast" as NSString)
        context.setObject(nativeHtmlFormat, forKeyedSubscript: "_nativeHtmlFormat" as NSString)
        context.setObject(nativeOpenUrl, forKeyedSubscript: "_nativeOpenUrl" as NSString)
        context.setObject(nativeCopyText, forKeyedSubscript: "_nativeCopyText" as NSString)
        context.setObject(nativeStartBrowser, forKeyedSubscript: "_nativeStartBrowser" as NSString)
        context.setObject(nativeShowBrowser, forKeyedSubscript: "_nativeShowBrowser" as NSString)
        context.setObject(nativeStartBrowserAwait, forKeyedSubscript: "_nativeStartBrowserAwait" as NSString)
        context.setObject(nativeGetVerificationCode, forKeyedSubscript: "_nativeGetVerificationCode" as NSString)
        context.setObject(nativeQueryTTF, forKeyedSubscript: "_nativeQueryTTF" as NSString)
        context.setObject(nativeTTFGetGlyfByUnicode, forKeyedSubscript: "_nativeTTFGetGlyfByUnicode" as NSString)
        context.setObject(nativeTTFGetGlyfIDByUnicode, forKeyedSubscript: "_nativeTTFGetGlyfIdByUnicode" as NSString)
        context.setObject(nativeTTFGetUnicodeByGlyf, forKeyedSubscript: "_nativeTTFGetUnicodeByGlyf" as NSString)
        context.setObject(nativeTTFIsBlankUnicode, forKeyedSubscript: "_nativeTTFIsBlankUnicode" as NSString)
        context.setObject(nativeReplaceFont, forKeyedSubscript: "_nativeReplaceFont" as NSString)
        context.setObject(nativeSingleFlight, forKeyedSubscript: "_nativeSingleFlight" as NSString)
        context.setObject(nativeLock, forKeyedSubscript: "_nativeLock" as NSString)
        context.setObject(nativeTick, forKeyedSubscript: "_nativeTick" as NSString)
        context.setObject(nativeSourceRefreshJSLib, forKeyedSubscript: "_nativeSourceRefreshJSLib" as NSString)
        context.setObject(nativeSourcePutConcurrent, forKeyedSubscript: "_nativeSourcePutConcurrent" as NSString)
        context.setObject(nativeIsMainThread, forKeyedSubscript: "_nativeIsMainThread" as NSString)
        context.setObject(nativeIsNightTheme, forKeyedSubscript: "_nativeIsNightTheme" as NSString)
        context.setObject(nativeAjaxTestAll, forKeyedSubscript: "_nativeAjaxTestAll" as NSString)
        let nativeSystemNanoTime: @convention(block) () -> NSNumber = {
            NSNumber(value: Int64(DispatchTime.now().uptimeNanoseconds % 9_000_000_000_000_000))
        }
        let nativeGzip: @convention(block) (JSValue?, String) -> [NSNumber] = { [unowned self] input, charset in
            let data: Data
            if let input, let bytes = self.indexedByteArray(from: input) {
                data = Data(bytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            } else {
                let text = (input == nil || input!.isUndefined || input!.isNull) ? "" : (input!.toString() ?? "")
                let encoding = charset.isEmpty ? .utf8 : (self.stringEncoding(for: charset) ?? .utf8)
                data = text.data(using: encoding) ?? Data(text.utf8)
            }
            guard let compressed = self.gzipCompressData(data) else { return [] }
            return compressed.map { NSNumber(value: Int8(bitPattern: $0)) }
        }
        let nativeUnGzip: @convention(block) (JSValue?, String) -> Any? = { [unowned self, weak context] input, charset in
            let deadline = context.flatMap { self.currentDeadline(for: $0) }
            guard let input, let bytes = self.indexedByteArray(from: input, shouldContinue: {
                !Task.isCancelled && deadline?.isExpired != true && deadline?.cancellation?.isCancelled != true
            }) else {
                return charset.isEmpty ? [NSNumber]() : ""
            }
            let compressed = Data(bytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            guard let decompressed = try? LegadoZlibInflater.decode(compressed, windowBits: 47, checkCancellation: {
                try Task.checkCancellation()
                try deadline?.checkNotExpired()
            }) else {
                return charset.isEmpty ? [NSNumber]() : ""
            }
            if charset.isEmpty {
                return decompressed.map { NSNumber(value: Int8(bitPattern: $0)) }
            }
            let encoding = self.stringEncoding(for: charset) ?? .utf8
            return String(data: decompressed, encoding: encoding) ?? String(decoding: decompressed, as: UTF8.self)
        }
        let nativeOkHttpExecute: @convention(block) (String, String, JSValue?, JSValue?) -> [String: Any] = { [unowned self] url, method, body, headers in
            self.performOkHttpNativeRequest(rawURL: url, method: method, bodyValue: body, headersValue: headers)
        }
        let nativeJavaHTTPExecute: @convention(block) (String, String, JSValue?, JSValue?, JSValue?) -> [String: Any] = { [unowned self] url, method, body, headers, options in
            self.performOkHttpNativeRequest(
                rawURL: url, method: method, bodyValue: body, headersValue: headers,
                javaOptions: JavaHTTPOptions(options)
            )
        }
        let nativeThreadSleep: @convention(block) (Double) -> Bool = { [weak self, weak context] rawMilliseconds in
            guard let self else { return false }
            guard !Thread.isMainThread else { return false }
            guard rawMilliseconds.isFinite, rawMilliseconds > 0 else { return true }
            let clampedMs = min(rawMilliseconds, 15_000)
            let deadline = context.flatMap { self.currentDeadline(for: $0) }
            let endNanos: UInt64 = {
                let requestedEnd = DispatchTime.now().uptimeNanoseconds &+ UInt64(clampedMs * 1_000_000)
                if let deadline {
                    return min(requestedEnd, deadline.deadlineNanos)
                }
                return requestedEnd
            }()
            while true {
                if Task.isCancelled || deadline?.isExpired == true || deadline?.cancellation?.isCancelled == true {
                    return false
                }
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= endNanos {
                    return true
                }
                let remainingSeconds = Double(endNanos - now) / 1_000_000_000.0
                Thread.sleep(forTimeInterval: min(remainingSeconds, 0.025))
            }
        }
        let nativeHmacBytes: @convention(block) (JSValue?, JSValue?, String) -> [NSNumber] = { [unowned self] inputVal, keyVal, algorithm in
            let inputData: Data
            if let inputVal, let bytes = self.indexedByteArray(from: inputVal) {
                inputData = Data(bytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            } else {
                inputData = Data((inputVal?.toString() ?? "").utf8)
            }
            let keyData: Data
            if let keyVal, let bytes = self.indexedByteArray(from: keyVal) {
                keyData = Data(bytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            } else {
                keyData = Data((keyVal?.toString() ?? "").utf8)
            }
            guard let mac = self.cryptoBridge.hmacData(inputData, algorithm: algorithm, key: keyData) else { return [] }
            return mac.map { NSNumber(value: Int8(bitPattern: $0)) }
        }
        let nativeSupportsHmac: @convention(block) (String) -> Bool = { [cryptoBridge] algorithm in
            cryptoBridge.supportsHMACAlgorithm(algorithm)
        }
        let nativeSecureRandomBytes: @convention(block) (Int) -> [NSNumber] = { rawCount in
            let count = max(0, min(rawCount, 65_536))
            guard count > 0 else { return [] }
            var buffer = [UInt8](repeating: 0, count: count)
            let status = SecRandomCopyBytes(kSecRandomDefault, count, &buffer)
            if status != errSecSuccess {
                for i in 0..<count {
                    buffer[i] = UInt8.random(in: 0...255)
                }
            }
            return buffer.map { NSNumber(value: Int8(bitPattern: $0)) }
        }
        let nativeRsaSignBytes: @convention(block) (JSValue?, JSValue?, String) -> [NSNumber] = { [unowned self] dataVal, keyVal, algorithm in
            guard let dataVal, let dataBytes = self.indexedByteArray(from: dataVal),
                  let keyVal, let keyBytes = self.indexedByteArray(from: keyVal) else {
                return []
            }
            let payload = Data(dataBytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            let der = Data(keyBytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            guard let signed = self.cryptoBridge.signData(payload, algorithm: algorithm, privateKeyDER: der) else {
                return []
            }
            return signed.map { NSNumber(value: Int8(bitPattern: $0)) }
        }
        let nativeRsaVerifyBytes: @convention(block) (JSValue?, JSValue?, JSValue?, String) -> Bool = { [unowned self] dataVal, sigVal, keyVal, algorithm in
            guard let dataVal, let dataBytes = self.indexedByteArray(from: dataVal),
                  let sigVal, let sigBytes = self.indexedByteArray(from: sigVal),
                  let keyVal, let keyBytes = self.indexedByteArray(from: keyVal) else {
                return false
            }
            let payload = Data(dataBytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            let signature = Data(sigBytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            let der = Data(keyBytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            return self.cryptoBridge.verifyData(payload, signature: signature, algorithm: algorithm, publicKeyDER: der)
        }
        let nativeURLDecode: @convention(block) (String, String) -> String = { [unowned self] raw, charset in
            let plusNormalized = raw.replacingOccurrences(of: "+", with: " ")
            let bytes = Array(plusNormalized.utf8)
            var decoded = Data()
            decoded.reserveCapacity(bytes.count)
            var idx = 0
            while idx < bytes.count {
                if bytes[idx] == UInt8(ascii: "%"), idx + 2 < bytes.count,
                   let hi = Self.hexNibble(bytes[idx + 1]),
                   let lo = Self.hexNibble(bytes[idx + 2]) {
                    decoded.append((hi << 4) | lo)
                    idx += 3
                } else {
                    decoded.append(bytes[idx])
                    idx += 1
                }
            }
            let encoding = self.stringEncoding(for: charset) ?? .utf8
            return String(data: decoded, encoding: encoding) ?? String(decoding: decoded, as: UTF8.self)
        }
        let nativeSourcePropertyRead: @convention(block) (String) -> Any = { [weak self] key in
            guard let scope = self?.currentSourceScope() else { return NSNull() }
            return scope.properties.value(scope: scope.key, key: key) as Any? ?? NSNull()
        }
        let nativeSourcePropertyWrite: @convention(block) (String, JSValue?, JSValue?, Bool) -> [String: Any] = { [weak self]
            key, value, expected, conditional in
            guard let scope = self?.currentSourceScope() else { return ["status": -1, "previous": NSNull()] }
            let result = scope.properties.write(
                scope: scope.key, key: key, value: value?.isString == true ? value?.toString() : nil,
                expected: expected?.isString == true ? expected?.toString() : nil, conditional: conditional
            )
            return ["status": result.status.rawValue, "previous": result.previous as Any? ?? NSNull()]
        }
        let nativeInflate: @convention(block) (JSValue?, Bool, Bool) -> [NSNumber] = { [unowned self, weak context] input, nowrap, gzip in
            guard let context else { return [] }
            let deadline = self.currentDeadline(for: context)
            func check() throws {
                try Task.checkCancellation()
                try deadline?.checkNotExpired()
            }
            do {
                try check()
                guard let input, let bytes = self.indexedByteArray(from: input, shouldContinue: {
                    !Task.isCancelled && deadline?.isExpired != true && deadline?.cancellation?.isCancelled != true
                }) else {
                    try check()
                    throw LegadoZlibInflater.Failure.invalidStream
                }
                let compressed = Data(bytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
                let windowBits: Int32 = gzip ? 16 + MAX_WBITS : (nowrap ? -MAX_WBITS : MAX_WBITS)
                let decompressed = try LegadoZlibInflater.decode(compressed, windowBits: windowBits, checkCancellation: check)
                return decompressed.map { NSNumber(value: Int8(bitPattern: $0)) }
            } catch {
                let message = error as? LegadoZlibInflater.Failure == .outputLimit
                    ? "Inflated data exceeds its byte limit" : String(describing: error)
                context.exception = JSValue(newErrorFromMessage: "java.io.IOException: " + message, in: context)
                return []
            }
        }
        let nativeDeflate: @convention(block) (JSValue?, Bool) -> [NSNumber] = { [unowned self, weak context] input, nowrap in
            let deadline = context.flatMap { self.currentDeadline(for: $0) }
            let shouldContinue = {
                !Task.isCancelled && deadline?.isExpired != true && deadline?.cancellation?.isCancelled != true
            }
            let data: Data
            if let input, let bytes = self.indexedByteArray(from: input, shouldContinue: shouldContinue) {
                data = Data(bytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            } else {
                data = Data((input?.toString() ?? "").utf8)
            }
            guard let compressed = self.deflateZlibData(data, nowrap: nowrap, shouldContinue: shouldContinue) else { return [] }
            return compressed.map { NSNumber(value: Int8(bitPattern: $0)) }
        }
        context.setObject(nativeCacheContent, forKeyedSubscript: "_nativeCacheContent" as NSString)
        context.setObject(nativeSystemNanoTime, forKeyedSubscript: "_nativeSystemNanoTime" as NSString)
        context.setObject(nativeGzip, forKeyedSubscript: "_nativeGzip" as NSString)
        context.setObject(nativeUnGzip, forKeyedSubscript: "_nativeUnGzip" as NSString)
        context.setObject(nativeInflate, forKeyedSubscript: "_nativeInflate" as NSString)
        context.setObject(nativeDeflate, forKeyedSubscript: "_nativeDeflate" as NSString)
        context.setObject(nativeOkHttpExecute, forKeyedSubscript: "_nativeOkHttpExecute" as NSString)
        context.setObject(nativeJavaHTTPExecute, forKeyedSubscript: "_nativeJavaHTTPExecute" as NSString)
        context.setObject(nativeThreadSleep, forKeyedSubscript: "_nativeThreadSleep" as NSString)
        context.setObject(nativeHmacBytes, forKeyedSubscript: "_nativeHmacBytes" as NSString)
        context.setObject(nativeSupportsHmac, forKeyedSubscript: "_nativeSupportsHmac" as NSString)
        context.setObject(nativeSecureRandomBytes, forKeyedSubscript: "_nativeSecureRandomBytes" as NSString)
        let nativeRsaCryptBytes: @convention(block) (JSValue?, JSValue?, String, Bool, Bool) -> JSValue = { [unowned self] dataVal, keyVal, algo, encrypt, usePublicKey in
            let context = JSContext.current()!
            guard let dataVal, let dataBytes = self.indexedByteArray(from: dataVal),
                  let keyVal, let keyBytes = self.indexedByteArray(from: keyVal) else {
                return JSValue(undefinedIn: context)
            }
            let payload = Data(dataBytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            let der = Data(keyBytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            guard let out = self.cryptoBridge.rsaCryptData(payload, algorithm: algo, keyDER: der, encrypt: encrypt, usePublicKey: usePublicKey) else {
                return JSValue(undefinedIn: context)
            }
            return JSValue(object: out.map { NSNumber(value: Int8(bitPattern: $0)) }, in: context)
        }
        context.setObject(nativeRsaSignBytes, forKeyedSubscript: "_nativeRsaSignBytes" as NSString)
        context.setObject(nativeRsaVerifyBytes, forKeyedSubscript: "_nativeRsaVerifyBytes" as NSString)
        context.setObject(nativeRsaCryptBytes, forKeyedSubscript: "_nativeRsaCryptBytes" as NSString)
        context.setObject(nativeURLDecode, forKeyedSubscript: "_nativeURLDecode" as NSString)
        context.setObject(nativeSourcePropertyRead, forKeyedSubscript: "_nativeSourcePropertyRead" as NSString)
        context.setObject(nativeSourcePropertyWrite, forKeyedSubscript: "_nativeSourcePropertyWrite" as NSString)
        context.setObject(LegadoJsoupFactory(), forKeyedSubscript: "_nativeJsoupBridge" as NSString)
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"):
            return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"):
            return byte - UInt8(ascii: "A") + 10
        default:
            return nil
        }
    }

    private func openExternalURL(_ rawURL: String, mimeType: String?) {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 64 * 1024 else {
            emitLog("[openUrl] ignored invalid url")
            return
        }
        guard let url = URL(string: trimmed) else {
            emitLog("[openUrl] invalid url: \(truncated(trimmed, limit: 160))")
            return
        }
        emitLog("[openUrl] \(trimmed) (mime: \(mimeType ?? ""))")
        #if canImport(UIKit)
        DispatchQueue.main.async {
            UIApplication.shared.open(url)
        }
        #endif
    }

    // MARK: - 验证码对话框（增强版：图片显示 + 菜单）

    /// 增强版验证码输入 —— 对标 Android VerificationCodeDialog + VerificationCodeActivity
    ///
    /// 改进点（对标 Android）：
    /// 1. 使用 VerificationCodeViewController 实际显示验证码图片（原版只显示 URL 文字）
    /// 2. 支持"禁用书源"/"删除书源"操作菜单（对标 Android menu_disable_source / menu_delete_source）
    /// 3. 通过 SourceVerificationHelp 的 park/unpark 机制实现同步等待
    private func promptVerificationCodeWithImage(imageURL: String) -> String {
        let trimmed = imageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        emitLog("[getVerificationCode] \(truncated(trimmed, limit: 160))")

        #if canImport(UIKit)
        if Thread.isMainThread {
            openExternalURL(trimmed, mimeType: nil)
            return ""
        }

        // 书源作用域绑定在 JS 线程的 JSContext 上（bindSourceScope），主线程取不到：
        // 与 startBrowserAwait 一致，先在 JS 线程捕获，再切主线程呈现与回调。
        let sourceKey = currentSourceKey()
        let sourceName = currentSourceName()
        let semaphore = DispatchSemaphore(value: 0)
        final class WeakVCBox: @unchecked Sendable {
            weak var vc: UIViewController?
        }
        let vcBox = WeakVCBox()
        let lock = NSLock()
        var result = ""
        let workerCancellation = ScriptWorkerPool.currentCancellation

        DispatchQueue.main.async {
            guard workerCancellation?.isCancelled != true else {
                semaphore.signal()
                return
            }
            guard let presenter = Self.topViewController(),
                  !presenter.isBeingPresented,
                  !presenter.isBeingDismissed,
                  presenter.presentedViewController == nil else {
                if Self.topViewController() == nil {
                    self.openExternalURL(trimmed, mimeType: nil)
                }
                semaphore.signal()
                return
            }

            // 使用增强版验证码视图控制器
            let vc = VerificationCodeViewController(
                imageURL: trimmed,
                sourceKey: sourceKey.isEmpty ? nil : sourceKey,
                sourceName: sourceName.isEmpty ? nil : sourceName,
                completion: { code, action in
                    switch action {
                    case .confirm:
                        lock.lock()
                        result = code
                        lock.unlock()
                    case .disableSource:
                        self.handleSourceAction(.disableSource, sourceKey: sourceKey, sourceName: sourceName)
                    case .deleteSource:
                        self.handleSourceAction(.deleteSource, sourceKey: sourceKey, sourceName: sourceName)
                    case .cancel:
                        break
                    }
                    semaphore.signal()
                }
            )
            vcBox.vc = vc
            presenter.present(vc, animated: true)
        }

        let activeDeadline = JSContext.current().flatMap { currentDeadline(for: $0) }
        _ = ScriptWorkerPool.wait(
            semaphore: semaphore,
            until: DispatchTime.now() + .seconds(120),
            isExpired: { activeDeadline?.isExpired == true },
            onAbort: {
                DispatchQueue.main.async {
                    vcBox.vc?.dismiss(animated: true)
                }
            }
        )
        lock.lock()
        let value = result
        lock.unlock()
        return value
        #else
        return ""
        #endif
    }

    // MARK: - 内置浏览器验证闭环（由 SourceBrowserVerificationCoordinator 统一仲裁）

    private func presentSourceBrowserAndWait(
        url: String,
        title: String,
        verificationEnable: Bool,
        refetchAfterSuccess: Bool,
        userAgent: String? = nil
    ) -> JSValue? {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeDeadline = JSContext.current().flatMap { currentDeadline(for: $0) }
        let timeoutSeconds: TimeInterval = {
            guard let activeDeadline else { return 120 }
            let now = DispatchTime.now().uptimeNanoseconds
            guard activeDeadline.deadlineNanos > now else { return 0.05 }
            return min(120, TimeInterval(activeDeadline.deadlineNanos - now) / 1_000_000_000)
        }()

        let customPresenter = verificationBrowserPresenter
        #if canImport(UIKit)
        if customPresenter == nil && Thread.isMainThread {
            emitLog("[startBrowserAwait] 主线程不可用，回退到外部打开")
            openExternalURL(trimmedURL, mimeType: nil)
            guard let context = JSContext.current() else { return nil }
            let response = performNativeRequest(rawURL: url, baseHeaders: [:], defaultMethod: "GET", followRedirects: true)
            return httpResponseObject(response, in: context)
        }
        #else
        if customPresenter == nil {
            guard let context = JSContext.current() else { return nil }
            let response = performNativeRequest(rawURL: url, baseHeaders: [:], defaultMethod: "GET", followRedirects: true)
            return httpResponseObject(response, in: context)
        }
        #endif

        let request = SourceBrowserVerificationRequest(
            sourceKey: currentSourceKey(),
            sourceName: currentSourceName(),
            url: trimmedURL,
            title: title,
            verificationEnable: verificationEnable,
            refetchAfterSuccess: refetchAfterSuccess,
            userAgent: userAgent
        )
        let presenter: @MainActor (SourceBrowserVerificationRequest) async -> SourceBrowserVerificationOutcome = customPresenter ?? { [weak self] req in
            #if canImport(UIKit)
            guard let self else { return .cancelled }
            return await self.presentSourceBrowser(req)
            #else
            return .cancelled
            #endif
        }

        let resolution = verificationCoordinator.verifySynchronously(
            request,
            timeout: timeoutSeconds,
            isCancelled: {
                ScriptWorkerPool.isCurrentExecutionCancelled
                    || activeDeadline?.isExpired == true
                    || activeDeadline?.cancellation?.isCancelled == true
            },
            canPresentForeground: canPresentVerificationBrowser ?? { true },
            present: presenter
        )

        guard let context = JSContext.current() else { return nil }
        func failVerification(_ message: String) -> JSValue? {
            context.exception = JSValue(newErrorFromMessage: message, in: context)
            return nil
        }
        func makeResponse(body: String) -> JSValue? {
            httpResponseObject(
                NativeHTTPResponse(body: body, headers: [:], statusCode: nil, finalURL: trimmedURL),
                in: context
            )
        }

        switch resolution {
        case .completed(let outcome):
            if outcome.action == .disableSource { handleSourceAction(.disableSource) }
            else if outcome.action == .deleteSource { handleSourceAction(.deleteSource) }
            return makeResponse(body: outcome.body ?? "")

        case .coalesced(let outcome, let leaderURL):
            guard outcome.action == .confirm else {
                emitLog("[startBrowserAwait] 同源验证未完成，结束合并等待")
                return failVerification("验证已取消")
            }
            if trimmedURL == leaderURL, let body = outcome.body, !body.isEmpty {
                return makeResponse(body: body)
            }
            if refetchAfterSuccess {
                let response = performNativeRequest(rawURL: url, baseHeaders: [:], defaultMethod: "GET", followRedirects: true)
                if let errorMessage = response.errorMessage {
                    return failVerification(errorMessage)
                }
                return httpResponseObject(response, in: context)
            }
            return makeResponse(body: outcome.body ?? "")

        case .busyWithOtherSource(let activeSourceName):
            let activeDesc = activeSourceName.map { "「\($0)」" } ?? "其他书源"
            emitLog("[startBrowserAwait] 已有验证窗口在等待（\(activeDesc)），拒绝并发弹窗")
            return failVerification("已有\(activeDesc)正在进行验证，请先完成当前验证")

        case .cancelled:
            emitLog("[startBrowserAwait] 验证等待已取消")
            return failVerification("验证已取消")

        case .timedOut:
            emitLog("[startBrowserAwait] 等待验证超时")
            return failVerification("验证等待超时")
        }
    }

    private func presentSourceBrowser(
        url: String,
        title: String,
        html: String?,
        javaScript: String?,
        browserOptions: String = ""
    ) {
        #if canImport(UIKit)
        let sourceKey = currentSourceKey()
        let sourceName = currentSourceName()
        Task { @MainActor in
            guard let presenter = Self.topViewController() else {
                if !url.isEmpty { openExternalURL(url, mimeType: nil) }
                return
            }
            let vc = SourceBrowserViewController(
                url: url,
                title: title,
                sourceKey: sourceKey.isEmpty ? nil : sourceKey,
                sourceName: sourceName,
                verificationEnable: false,
                initialHTML: html,
                initialJavaScript: javaScript,
                presentationOptions: SourceBrowserOptions(json: browserOptions),
                httpHandler: { [weak self] rawURL in
                    guard let self else {
                        return SourceBrowserHTTPResult(body: "", headers: [:], statusCode: nil, finalURL: rawURL)
                    }
                    let response = self.performNativeRequest(
                        rawURL: rawURL,
                        baseHeaders: [:],
                        defaultMethod: "GET",
                        followRedirects: true
                    )
                    return SourceBrowserHTTPResult(
                        body: response.body,
                        headers: response.headers,
                        statusCode: response.statusCode,
                        finalURL: response.finalURL
                    )
                },
                completion: { _, _ in }
            )
            vc.present(from: presenter)
        }
        #else
        if !url.isEmpty { openExternalURL(url, mimeType: nil) }
        #endif
    }

    #if canImport(UIKit)
    @MainActor
    private func presentSourceBrowser(
        _ request: SourceBrowserVerificationRequest
    ) async -> SourceBrowserVerificationOutcome {
        final class ControllerBox: @unchecked Sendable {
            weak var controller: SourceBrowserViewController?
        }
        let controllerBox = ControllerBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let continuationBox = SourceBrowserContinuationBox(continuation)
                if Task.isCancelled {
                    continuationBox.resume(.cancelled)
                    return
                }
                guard let presenter = Self.topViewController(),
                      !presenter.isBeingPresented,
                      !presenter.isBeingDismissed,
                      presenter.presentedViewController == nil else {
                    if Self.topViewController() == nil {
                        openExternalURL(request.url, mimeType: nil)
                    }
                    continuationBox.resume(.cancelled)
                    return
                }

                let vc = SourceBrowserViewController(
                    url: request.url,
                    title: request.title,
                    sourceKey: request.sourceKey.isEmpty ? nil : request.sourceKey,
                    sourceName: request.sourceName,
                    verificationEnable: request.verificationEnable,
                    refetchAfterSuccess: request.refetchAfterSuccess,
                    presentationOptions: {
                        var options = SourceBrowserOptions()
                        options.userAgent = request.userAgent
                        return options
                    }(),
                    httpHandler: { [weak self] rawURL in
                        guard let self else {
                            return SourceBrowserHTTPResult(body: "", headers: [:], statusCode: nil, finalURL: rawURL)
                        }
                        let resp = self.performNativeRequest(
                            rawURL: rawURL,
                            baseHeaders: [:],
                            defaultMethod: "GET",
                            followRedirects: true
                        )
                        return SourceBrowserHTTPResult(
                            body: resp.body,
                            headers: resp.headers,
                            statusCode: resp.statusCode,
                            finalURL: resp.finalURL
                        )
                    },
                    completion: { body, action in
                        continuationBox.resume(SourceBrowserVerificationOutcome(body: body, action: action))
                    }
                )
                controllerBox.controller = vc

                let nc = UINavigationController(rootViewController: vc)
                nc.modalPresentationStyle = .fullScreen
                presenter.present(nc, animated: true)
            }
        } onCancel: {
            Task { @MainActor in
                controllerBox.controller?.dismissForHostCancellation()
            }
        }
    }
    #endif

    // MARK: - 书源信息辅助

    /// 获取当前执行的书源 key
    private func currentSourceKey() -> String {
        boundSourceKeyForCurrentContext() ?? ""
    }

    private func sourceIdentity(from config: [String: Any]) -> String {
        let sourceURL = (config["bookSourceUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !sourceURL.isEmpty { return sourceURL }
        return (config["bookSourceName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func sourceName(from config: [String: Any]) -> String {
        (config["bookSourceName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func bindSourceScope(_ sourceKey: String, name: String, to context: JSContext) {
        let contextID = ObjectIdentifier(context)
        let scope = SourceEvaluationScope(key: sourceKey, name: name)
        locked {
            sourceScopesByContext[contextID, default: []].append(scope)
        }
    }

    private func unbindSourceScope(from context: JSContext) {
        let contextID = ObjectIdentifier(context)
        locked {
            guard var stack = sourceScopesByContext[contextID] else { return }
            _ = stack.popLast()
            if stack.isEmpty {
                sourceScopesByContext.removeValue(forKey: contextID)
            } else {
                sourceScopesByContext[contextID] = stack
            }
        }
    }

    private func currentSourceScope() -> SourceEvaluationScope? {
        guard let context = JSContext.current() else { return nil }
        return locked {
            sourceScopesByContext[ObjectIdentifier(context)]?.last
        }
    }

    private func boundSourceKeyForCurrentContext() -> String? {
        // Keep the default namespace for existing native bridges. Only Java
        // properties distinguish anonymous evaluations from a named source.
        currentSourceScope().map { normalizedSourceKey($0.key) }
    }

    private func resolveSourceConcurrencyKey(_ rawName: String, context: JSContext?) throws -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || rawName.count > 256 {
            throw SourceLockError.invalidName("name 不能为空且长度不能超过 256")
        }
        var sourceKey: String? = nil
        if let currentContext = context ?? JSContext.current() {
            if let params = currentEvaluationHooks(for: currentContext)?.runtimeParams {
                sourceKey = nonBlank(params.source.bookSourceUrl)
            } else {
                let sourceObj = dictionaryValue(currentContext.objectForKeyedSubscript("source")?.toObject())
                sourceKey = nonBlank(stringValue(sourceObj["bookSourceUrl"] ?? sourceObj["sourceUrl"]))
                if sourceKey == nil {
                    let paramsObj = dictionaryValue(currentContext.objectForKeyedSubscript("params")?.toObject())
                    sourceKey = nonBlank(stringValue(paramsObj["sourceUrl"] ?? paramsObj["bookSourceUrl"]))
                }
                if sourceKey == nil, let bound = boundSourceKeyForCurrentContext(), bound != "__default_source__", bound.contains("://") {
                    sourceKey = bound
                }
            }
        }
        guard let resolvedKey = sourceKey?.trimmingCharacters(in: .whitespacesAndNewlines), !resolvedKey.isEmpty else {
            throw SourceLockError.missingSource("并发工具只能在书源、订阅源或朗读源中使用")
        }
        return "\(resolvedKey)@\(name)"
    }

    private func authorizedSourceScope(_ requestedScope: String) -> String? {
        guard let sourceKey = boundSourceKeyForCurrentContext() else { return nil }
        let requested = normalizedSourceKey(requestedScope)
        guard requested == sourceKey
                || requested.hasPrefix("\(sourceKey)::book::")
                || requested.hasPrefix("\(sourceKey)::chapter::")
                || requested.hasPrefix("\(sourceKey)::book-object::")
                || requested.hasPrefix("\(sourceKey)::chapter-object::")
                || requested.hasPrefix("\(sourceKey)::source-object::")
                || requested.hasPrefix("\(sourceKey)::ruleData::")
                || requested.hasPrefix("\(sourceKey)::rule-data-object::") else {
            return nil
        }
        return requested
    }

    private func currentSourceAllowsCredentialAccess(
        to urlString: String,
        sourceKeyOverride: String? = nil
    ) -> Bool {
        guard let sourceKey = sourceKeyOverride ?? boundSourceKeyForCurrentContext(),
              let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              SourceOriginPolicy.allowsCredentialAccess(to: url, sourceKey: sourceKey) else {
            return false
        }
        return url.scheme?.lowercased() == "https" || environment.buildFlavor == .capability
    }

    /// Cookie reads are limited to the source's own origin plus any host this
    /// source has written to. CookieManager persists that host list, so the
    /// read-back survives app restarts like Android's database-backed
    /// CookieStore.
    private func currentSourceMayReadCookies(for urlString: String) -> Bool {
        guard let sourceKey = boundSourceKeyForCurrentContext() else {
            return false
        }
        switch cookieAddress(for: urlString, sourceKey: sourceKey) {
        case .opaque:
            // Aggregate/locally-defined Legado sources may use their opaque
            // bookSourceUrl as a cookie namespace, bound to the current source.
            return true
        case .rejected:
            return false
        case .network(let url):
            guard let host = url.host?.lowercased() else { return false }
            let sameOrigin = SourceOriginPolicy.allowsCredentialAccess(to: url, sourceKey: sourceKey)
            let writtenByThisSource = cookieManager.sourceHasWrittenCookies(to: host, sourceKey: sourceKey)
            return (sameOrigin || writtenByThisSource)
                && (url.scheme?.lowercased() == "https" || environment.buildFlavor == .capability)
        }
    }

    /// Cookie writes are allowed for any host; the source is responsible for
    /// the hosts it chooses to touch, matching legado behavior where login
    /// cookies live on the site's own domain.
    private func currentSourceMayWriteCookies(for urlString: String) -> Bool {
        guard let sourceKey = boundSourceKeyForCurrentContext() else {
            return false
        }
        switch cookieAddress(for: urlString, sourceKey: sourceKey) {
        case .opaque:
            return true
        case .rejected:
            return false
        case .network(let url):
            return url.scheme?.lowercased() == "https" || environment.buildFlavor == .capability
        }
    }

    /// Where a script's cookie address points. Isolated: the same resolution
    /// the source's jar uses, so a host written without a scheme
    /// ("fanqienovel.com", as Android keys it) is `https://<host>/` inside the
    /// source's own partition. Shared jar (isolation off): the pre-partition
    /// rule, where a string without a host is only the source's own namespace.
    private func cookieAddress(for urlString: String, sourceKey: String) -> CookieAddress {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if cookieManager.isolatesByOwner {
            return CookieManager.resolveCookieAddress(trimmed, owner: CookieOwner(sourceKey: sourceKey))
        }
        guard let url = URL(string: trimmed) else { return .rejected }
        if url.host == nil {
            return trimmed == sourceKey ? .opaque(trimmed) : .rejected
        }
        return .network(url)
    }

    /// The cookie jar of the source bound to the running script: its own
    /// partition once isolation is on, the shared jar before that.
    private func currentSourceCookieJar() -> ScopedCookieJar {
        cookieManager.jar(forSourceKey: boundSourceKeyForCurrentContext())
    }

    private func recordWrittenCookieHost(for urlString: String) {
        guard let sourceKey = boundSourceKeyForCurrentContext(),
              case .network(let url) = cookieAddress(for: urlString, sourceKey: sourceKey),
              let host = url.host?.lowercased() else {
            return
        }
        cookieManager.recordCookieHost(host, writtenBy: sourceKey)
    }

    /// 获取 JS 值类型
    private static func jsValueType(_ value: Any?) -> String {
        guard let value else { return "undefined" }
        if value is NSNull { return "null" }
        if value is Bool { return "boolean" }
        if value is NSNumber { return "number" }
        if value is String { return "string" }
        if value is NSArray { return "array" }
        if value is NSDictionary { return "object" }
        return String(describing: Swift.type(of: value))
    }

    private static func defaultWebViewUserAgent(for _: URL?) -> String {
        HTTPUserAgent.mobileSafari
    }

    private func formURLEncodedString(_ value: String, charsetName: String) -> String {
        let normalizedCharset = charsetName.trimmingCharacters(in: .whitespacesAndNewlines)
        let encoding = Self.stringEncoding(forCharsetName: normalizedCharset) ?? .utf8
        guard let data = value.data(using: encoding, allowLossyConversion: true) else {
            return value
        }
        let safeBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._".utf8)
        var output = ""
        for byte in data {
            if byte == 0x20 {
                output.append("+")
            } else if safeBytes.contains(byte) {
                output.append(Character(UnicodeScalar(byte)))
            } else {
                output.append(String(format: "%%%02X", byte))
            }
        }
        return output
    }

    private func htmlFormatKeepImg(_ html: String) -> String {
        guard html.count <= 100_000 else {
            return regexHTMLFormatKeepImg(html)
        }
        let (protectedHTML, imagePlaceholders) = htmlByProtectingImages(html)
        let strippedHTML = protectedHTML.replacingOccurrences(
            of: #"<(script|style)\b[^>]*>[\s\S]*?</\1>"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        #if canImport(UIKit)
        if let data = strippedHTML.data(using: .utf8),
           let attributed = try? NSAttributedString(
                data: data,
                options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue
                ],
                documentAttributes: nil
           ) {
            return restoreProtectedImages(
                normalizeFormattedHTMLText(attributed.string),
                imagePlaceholders: imagePlaceholders
            )
        }
        #endif
        return regexHTMLFormatKeepImg(html)
    }

    private func regexHTMLFormatKeepImg(_ html: String) -> String {
        let (protectedHTML, imagePlaceholders) = htmlByProtectingImages(html)
        var formatted = protectedHTML

        formatted = formatted.replacingOccurrences(
            of: #"<(script|style)\b[^>]*>[\s\S]*?</\1>"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        formatted = formatted.replacingOccurrences(
            of: #"(?i)<\s*(br|/p|/div|/li|/tr|/h[1-6])\b[^>]*>"#,
            with: "\n",
            options: .regularExpression
        )
        formatted = formatted.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return restoreProtectedImages(
            normalizeFormattedHTMLText(formatted),
            imagePlaceholders: imagePlaceholders
        )
    }

    private func htmlByProtectingImages(_ html: String) -> (String, [(placeholder: String, tag: String)]) {
        let placeholderPrefix = "\u{E000}IMG"
        let placeholderSuffix = "\u{E001}"
        var imagePlaceholders: [(placeholder: String, tag: String)] = []
        var formatted = html

        if let imageRegex = try? NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: [.caseInsensitive]) {
            let range = NSRange(formatted.startIndex..<formatted.endIndex, in: formatted)
            for match in imageRegex.matches(in: formatted, range: range).reversed() {
                guard let stringRange = Range(match.range, in: formatted) else { continue }
                let placeholder = "\(placeholderPrefix)\(imagePlaceholders.count)\(placeholderSuffix)"
                imagePlaceholders.append((placeholder, String(formatted[stringRange])))
                formatted.replaceSubrange(stringRange, with: placeholder)
            }
        }
        return (formatted, imagePlaceholders)
    }

    private func normalizeFormattedHTMLText(_ text: String) -> String {
        var formatted = decodeBasicHTMLEntities(text)
        formatted = formatted
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{2007}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
        formatted = formatted.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        formatted = formatted.replacingOccurrences(of: #"\n[ \t]+"#, with: "\n", options: .regularExpression)
        formatted = formatted.replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
        formatted = formatted.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return formatted.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func restoreProtectedImages(
        _ text: String,
        imagePlaceholders: [(placeholder: String, tag: String)]
    ) -> String {
        var formatted = text
        for item in imagePlaceholders {
            formatted = formatted.replacingOccurrences(of: item.placeholder, with: item.tag)
        }
        return formatted.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func decodeBasicHTMLEntities(_ text: String) -> String {
        let basic = text.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#160;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
        guard let entityRegex = try? NSRegularExpression(pattern: #"&#(x[0-9A-Fa-f]+|\d+);"#) else {
            return basic
        }
        var output = basic
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        for match in entityRegex.matches(in: output, range: range).reversed() {
            guard let entityRange = Range(match.range(at: 1), in: output),
                  let fullRange = Range(match.range, in: output) else { continue }
            let token = String(output[entityRange])
            let scalarValue: UInt32?
            if token.lowercased().hasPrefix("x") {
                scalarValue = UInt32(token.dropFirst(), radix: 16)
            } else {
                scalarValue = UInt32(token, radix: 10)
            }
            guard let scalarValue, let scalar = UnicodeScalar(scalarValue) else { continue }
            output.replaceSubrange(fullRange, with: String(Character(scalar)))
        }
        return output
    }

    private static func stringEncoding(forCharsetName charsetName: String) -> String.Encoding? {
        let normalized = charsetName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return .utf8 }
        switch normalized {
        case "utf-8", "utf8":
            return .utf8
        case "gbk", "gb2312", "gb18030":
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            ))
        case "big5":
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5.rawValue)
            ))
        default:
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(normalized as CFString)
            guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
        }
    }

    private func chapterTitleWithArabicNumerals(from text: String) -> String {
        let pattern = #"第?[零〇一二两三四五六七八九十百千万亿]+(?=[章节回卷集话部])|(?<=第)[零〇一二两三四五六七八九十百千万亿]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return text
        }
        let nsText = text as NSString
        var output = text
        let range = NSRange(location: 0, length: nsText.length)
        for match in regex.matches(in: text, range: range).reversed() {
            let matched = nsText.substring(with: match.range)
            let hasPrefix = matched.hasPrefix("第")
            let numeral = hasPrefix ? String(matched.dropFirst()) : matched
            guard let number = Self.chineseNumeralValue(numeral) else { continue }
            let replacement = hasPrefix ? "第\(number)" : "\(number)"
            guard let stringRange = Range(match.range, in: output) else { continue }
            output.replaceSubrange(stringRange, with: replacement)
        }
        return output
    }

    private static func chineseNumeralValue(_ text: String) -> Int? {
        let digitValues: [Character: Int] = [
            "零": 0, "〇": 0,
            "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
        ]
        let unitValues: [Character: Int] = ["十": 10, "百": 100, "千": 1_000]
        if text.allSatisfy({ digitValues[$0] != nil }) {
            return text.reduce(0) { partial, character in
                partial * 10 + (digitValues[character] ?? 0)
            }
        }
        var total = 0
        var section = 0
        var number = 0
        var sawToken = false

        for ch in text {
            if let digit = digitValues[ch] {
                number = digit
                sawToken = true
            } else if let unit = unitValues[ch] {
                section += (number == 0 ? 1 : number) * unit
                number = 0
                sawToken = true
            } else if ch == "万" || ch == "亿" {
                let multiplier = ch == "亿" ? 100_000_000 : 10_000
                section += number
                total += max(section, 1) * multiplier
                section = 0
                number = 0
                sawToken = true
            } else {
                return nil
            }
        }
        guard sawToken else { return nil }
        return total + section + number
    }

    private func toURLValue(from raw: String) -> [String: Any] {
        guard let components = URLComponents(string: raw) else {
            return ["url": raw, "source": raw]
        }
        var result: [String: Any] = [
            "url": raw,
            "source": raw,
            "path": components.path
        ]
        if let scheme = components.scheme { result["protocol"] = scheme }
        if let host = components.host { result["host"] = host }
        if let query = components.query { result["query"] = query }
        if let port = components.port { result["port"] = port }
        return result
    }

    /// 获取当前执行的书源名称
    private func currentSourceName() -> String {
        if let scopeName = currentSourceScope()?.name, !scopeName.isEmpty {
            return scopeName
        }
        stateLock.lock()
        defer { stateLock.unlock() }
        return sourceVariables["__sourceName"] ?? ""
    }

    /// 处理书源禁用/删除操作（对标 Android menu_disable_source / menu_delete_source）
    ///
    /// Android 调用链：
    /// ```
    /// WebViewActivity.onOptionsItemSelected(menu_disable_source)
    ///   → ReadBookActivity.disableSource()
    ///     → bookSource.enable = false
    ///     → AppDb.dbBookSourceDao.update(bookSource)
    /// ```
    ///
    /// iOS 对齐：通过 NotificationCenter 通知上层执行实际数据库操作
    private func handleSourceAction(
        _ action: VerificationCodeAction,
        sourceKey: String? = nil,
        sourceName: String? = nil
    ) {
        // 回调可能在主线程触发（验证码弹窗 completion），那里取不到 JS 线程绑定的
        // 作用域，由调用方传入捕获好的键值；未传时沿用当前 JS 线程上的作用域。
        let key = sourceKey ?? currentSourceKey()
        let name = sourceName ?? currentSourceName()
        guard !key.isEmpty else {
            emitLog("[sourceAction] 无法识别书源标识")
            return
        }

        switch action {
        case .disableSource:
            emitLog("[sourceAction] 用户选择禁用书源: \(key) (\(name))")
            // 通过通知请求上层禁用书源
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .legadoDisableSourceRequested,
                    object: nil,
                    userInfo: ["sourceKey": key, "sourceName": name]
                )
            }
        case .deleteSource:
            emitLog("[sourceAction] 用户选择删除书源: \(key) (\(name))")
            // 通过通知请求上层删除书源
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .legadoDeleteSourceRequested,
                    object: nil,
                    userInfo: ["sourceKey": key, "sourceName": name]
                )
            }
        default:
            break
        }
    }

    private func queryTTFID(value: JSValue?, useCache: Bool, headers: [String: String]) -> String {
        do {
            guard let input = ttfInputData(from: value, headers: headers) else {
                return ""
            }
            return try ttfRegistry.queryID(
                for: input.data,
                cacheKey: useCache ? input.cacheKey : nil,
                useCache: useCache
            )
        } catch {
            emitLog("[queryTTF] \(error.localizedDescription)")
            return ""
        }
    }

    private func ttfInputData(from value: JSValue?, headers: [String: String]) -> (data: Data, cacheKey: String?)? {
        guard let value, !value.isUndefined, !value.isNull else {
            return nil
        }
        if value.isString, let text = value.toString() {
            return ttfInputData(fromString: text, headers: headers)
        }
        if let bytes = indexedByteArray(from: value) {
            let data = Data(bytes.map { UInt8(truncating: $0) })
            return (data, TTFQueryRegistry.sha256Hex(data))
        }
        if let object = value.toObject() {
            return ttfInputData(fromObject: object, headers: headers)
        }
        return nil
    }

    private func ttfInputData(fromObject object: Any, headers: [String: String]) -> (data: Data, cacheKey: String?)? {
        switch object {
        case let data as Data:
            return (data, TTFQueryRegistry.sha256Hex(data))
        case let array as [Any]:
            guard let data = byteData(fromArray: array) else { return nil }
            return (data, TTFQueryRegistry.sha256Hex(data))
        case let array as NSArray:
            guard let data = byteData(fromArray: array.map { $0 }) else { return nil }
            return (data, TTFQueryRegistry.sha256Hex(data))
        case let text as String:
            return ttfInputData(fromString: text, headers: headers)
        default:
            return nil
        }
    }

    private func ttfInputData(fromString rawText: String, headers: [String: String]) -> (data: Data, cacheKey: String?)? {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if isAbsoluteHTTPURL(text) {
            let cacheKey = TTFQueryRegistry.sha256Hex(Data(text.utf8))
            guard let data = performNativeDataRequest(
                rawURL: text,
                baseHeaders: headers,
                defaultMethod: "GET",
                followRedirects: true
            ) else {
                return nil
            }
            return (data, cacheKey)
        }

        if let data = cacheFileManager.readSourceFile(text) {
            return (data, TTFQueryRegistry.sha256Hex(Data(text.utf8)))
        }

        if let data = decodedBase64Data(text) {
            return (data, TTFQueryRegistry.sha256Hex(Data(text.utf8)))
        }

        return nil
    }

    private func decodedBase64Data(_ rawText: String, flags: Int = 0) -> Data? {
        let text: String
        if let comma = rawText.firstIndex(of: ","),
           rawText[..<comma].lowercased().contains("base64") {
            text = String(rawText[rawText.index(after: comma)...])
        } else {
            text = rawText
        }
        var compact = text
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: " ", with: "")
        if flags & 8 != 0 {
            compact = compact
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
        }
        let remainder = compact.count % 4
        if remainder != 0 {
            compact += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: compact)
    }

    private func isAbsoluteHTTPURL(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    /// Builds the exact descriptor used by the JS HTTP bridge. This method is
    /// internal so parity tests can compare it with ordinary source requests.
    func analyzeURLDescriptor(
        rawURL: String,
        baseHeaders: [String: String] = [:],
        replaceSourceHeaders: Bool = false,
        defaultMethod: HTTPMethod = .get
    ) throws -> RequestDescriptor {
        let context = try currentAnalyzeURLContext(fallbackURL: rawURL)
        return try analyzeURLRuntime.build(
            ruleURL: rawURL,
            context: context,
            extraHeaders: baseHeaders,
            replaceSourceHeaders: replaceSourceHeaders,
            defaultMethod: defaultMethod
        )
    }

    private func currentAnalyzeURLContext(fallbackURL rawURL: String) throws -> LegadoAnalyzeURLContext {
        let fallbackURL = rawURL
            .components(separatedBy: #"\s*,\s*(?=\{)"#)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? rawURL
        let context = JSContext.current()
        let config = dictionaryValue(context?.objectForKeyedSubscript("config")?.toObject())
        var sourceObject = config
        let carriedParams = context.flatMap { currentEvaluationHooks(for: $0)?.runtimeParams }
        if let carriedParams {
            refreshRuntimeModelObjects(from: carriedParams)
            // `config` is the immutable binding snapshot installed at the
            // start of the outer evaluation. Rebuild the nested source from
            // the caller-owned model object as well, so every downstream
            // AnalyzeUrl stage sees a live direct-property mutation even if
            // it reads `context.source` before applying its own overlay.
            for (key, value) in carriedParams.modelObjects.source.snapshot() {
                sourceObject[key] = value
            }
        }
        let sourceURL = nonBlank(stringValue(config["bookSourceUrl"] ?? config["sourceUrl"]))
            ?? nonBlank(currentSourceKey())
            ?? nonBlank(fallbackURL)
            ?? "https://invalid.local/"
        sourceObject["bookSourceUrl"] = sourceURL
        sourceObject["bookSourceName"] = nonBlank(stringValue(config["bookSourceName"]))
            ?? nonBlank(currentSourceName())
            ?? sourceURL
        let source: LegadoBookSource = (try? LegadoSourceAdapter.decodeLegadoSource(from: sourceObject))
            ?? LegadoBookSource(
                bookSourceUrl: sourceURL,
                bookSourceName: stringValue(sourceObject["bookSourceName"])
            )

        let paramsObject = dictionaryValue(context?.objectForKeyedSubscript("params")?.toObject())
        let baseURL = nonBlank(stringValue(paramsObject["baseUrl"] ?? paramsObject["baseURL"])) ?? source.bookSourceUrl
        let resultURL = nonBlank(stringValue(paramsObject["responseUrl"] ?? paramsObject["responseURL"] ?? paramsObject["redirectUrl"] ?? paramsObject["redirectURL"]))
            ?? nonBlank(fallbackURL)
            ?? baseURL
        let runtimeParams = LegadoRuntimeParams(
            key: nonBlank(stringValue(paramsObject["key"] ?? paramsObject["keyWord"])),
            page: Int(stringValue(paramsObject["page"] ?? paramsObject["pageIndex"])) ?? 1,
            baseURL: baseURL,
            redirectURL: resultURL,
            book: dictionaryToStrings(paramsObject["book"]),
            chapter: dictionaryToStrings(paramsObject["chapter"]),
            filters: dictionaryToStrings(paramsObject["filters"]),
            source: source,
            extras: paramsObject,
            ruleScope: carriedParams?.ruleScope,
            modelObjects: carriedParams?.modelObjects
        )
        return LegadoAnalyzeURLContext(
            source: source,
            baseURL: baseURL,
            resultURL: resultURL,
            params: runtimeParams,
            actionID: nonBlank(stringValue(paramsObject["actionID"]))
        )
    }

    #if canImport(UIKit)
    private static func topViewController(base: UIViewController? = nil) -> UIViewController? {
        let root: UIViewController? = {
            if let base {
                return base
            }
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
            return scene?.windows.first { $0.isKeyWindow }?.rootViewController
        }()

        if let navigation = root as? UINavigationController {
            return topViewController(base: navigation.visibleViewController)
        }
        if let tab = root as? UITabBarController,
           let selected = tab.selectedViewController {
            return topViewController(base: selected)
        }
        if let presented = root?.presentedViewController {
            return topViewController(base: presented)
        }
        return root
    }
    #endif

    /// Executes Android's low-level Jsoup bridge used by java.get/head/post.
    /// This path deliberately does not parse AnalyzeURL options, add source
    /// headers, encode form/JSON bodies, retry status codes, or follow
    /// redirects.  The only runtime policy it honors is the explicit
    /// CookieJar marker supplied by the JS bootstrap.
    private func performLowLevelRequest(
        rawURL: String,
        baseHeaders: [String: String],
        method: String,
        body: String? = nil
    ) -> NativeHTTPResponse {
        do {
            guard let url = resolveLowLevelURL(rawURL) else {
                throw ReaderError.networkFailure("invalid low-level URL")
            }

            let sourceRateLease = try acquireLowLevelSourceRateLease(fallbackURL: rawURL)
            defer {
                if let sourceRateLease {
                    releaseLowLevelSourceRateLease(sourceRateLease)
                }
            }

            var request = URLRequest(url: url)
            request.httpMethod = method.uppercased()
            request.timeoutInterval = environment.requestTimeout
            request.httpBody = body.map { Data($0.utf8) }

            let usesCookieJar = hasCookieJarHeader(baseHeaders)
            var headers = baseHeaders
            removeInternalCookieJarHeader(from: &headers)
            headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
            let credentialAccessAllowed = currentSourceAllowsCredentialAccess(to: url.absoluteString)
            let applyCookies = usesCookieJar && credentialAccessAllowed
            if applyCookies {
                currentSourceCookieJar().applyCookies(to: &request, for: url)
            }
            let requestMethod = request.httpMethod ?? "GET"
            emitLog("[js.http.low-level] \(requestMethod) \(truncated(url.absoluteString, limit: 180))")

            let (httpResponse, data) = try executeLowLevelHTTP(
                request: request,
                allowsInsecureSSL: environment.allowsInsecureCertificates
            )
            if applyCookies {
                currentSourceCookieJar().extractAndStoreCookies(
                    from: httpResponse,
                    for: httpResponse.url ?? url
                )
            }
            return lowLevelHTTPResponse(
                from: httpResponse,
                data: data,
                fallbackURL: url
            )
        } catch {
            emitLog("[js.http.low-level] \(truncated(rawURL, limit: 180)) failed: \(error.localizedDescription)")
            return NativeHTTPResponse(
                body: "",
                headers: [:],
                statusCode: nil,
                finalURL: nil,
                errorMessage: error.localizedDescription
            )
        }
    }

    private func acquireSourceRateLease(
        key: String?,
        rate: String?
    ) throws -> HTTPSourceConcurrentRateLease? {
        try HTTPSourceConcurrentRateLimiterStore.shared.acquireSync(key: key, rate: rate)
    }

    private func releaseSourceRateLease(_ lease: HTTPSourceConcurrentRateLease) {
        HTTPSourceConcurrentRateLimiterStore.shared.release(lease)
    }

    private func acquireLowLevelSourceRateLease(fallbackURL: String) throws -> HTTPSourceConcurrentRateLease? {
        let context = try currentAnalyzeURLContext(fallbackURL: fallbackURL)
        return try acquireSourceRateLease(
            key: context.source.bookSourceUrl,
            rate: context.source.concurrentRate
        )
    }

    private func releaseLowLevelSourceRateLease(_ lease: HTTPSourceConcurrentRateLease) {
        releaseSourceRateLease(lease)
    }

    private func resolveLowLevelURL(_ rawURL: String) -> URL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let absoluteURL = URL(string: trimmed), absoluteURL.scheme != nil {
            return absoluteURL
        }
        let context = try? currentAnalyzeURLContext(fallbackURL: trimmed)
        let base = context?.baseURL ?? currentSourceKey()
        guard let absolute = urlNormalizer.absoluteURL(base: base, path: trimmed) else {
            return nil
        }
        return URL(string: absolute)
    }

    private func executeLowLevelHTTP(
        request: URLRequest,
        allowsInsecureSSL: Bool
    ) throws -> (HTTPURLResponse, Data) {
        if let lowLevelHTTPBridgeHandler {
            return try lowLevelHTTPBridgeHandler(request)
        }

        let session = nativeHTTPSession(
            followRedirects: false,
            allowsInsecureSSL: allowsInsecureSSL
        )
        let box = LowLevelHTTPResponseBox()
        let semaphore = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, error in
            box.set(
                response: response as? HTTPURLResponse,
                data: data ?? Data(),
                error: error
            )
            semaphore.signal()
        }
        task.resume()
        let timeout = DispatchTime.now() + .milliseconds(Int(max(environment.requestTimeout, 1) * 1000))
        guard semaphore.wait(timeout: timeout) == .success else {
            task.cancel()
            invalidateNativeSessionIfNeeded(session, allowsInsecureSSL: allowsInsecureSSL)
            throw ReaderError.networkFailure("low-level HTTP request timed out")
        }
        invalidateNativeSessionIfNeeded(session, allowsInsecureSSL: allowsInsecureSSL)
        let result = box.snapshot()
        if let error = result.error {
            throw error
        }
        guard let response = result.response else {
            throw ReaderError.networkFailure("low-level HTTP request returned no response")
        }
        return (response, result.data)
    }

    private func lowLevelHTTPResponse(
        from response: HTTPURLResponse,
        data: Data,
        fallbackURL: URL
    ) -> NativeHTTPResponse {
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { partial, entry in
            partial[String(describing: entry.key)] = String(describing: entry.value)
        }
        // Jsoup's Connection.Response.body() decodes the response bytes but
        // does not apply AnalyzeURL's XML normalization (notably, it must not
        // inject an XML declaration into an otherwise declaration-less body).
        // Keep this low-level bridge on that raw response contract.
        let body = LoadedResponse.decodeText(
            from: data,
            headers: headers
        ).map { text in
            text.first == "\u{FEFF}" ? String(text.dropFirst()) : text
        } ?? String(decoding: data, as: UTF8.self)
        return NativeHTTPResponse(
            body: body,
            headers: headers,
            statusCode: response.statusCode,
            finalURL: (response.url ?? fallbackURL).absoluteString,
            statusMessage: HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
        )
    }

    private func gzipCompressData(_ data: Data) -> Data? {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            15 + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = 16 * 1024
        let status: Int32 = data.withUnsafeBytes { rawBuffer in
            if let base = rawBuffer.bindMemory(to: Bytef.self).baseAddress {
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base)
            }
            stream.avail_in = uInt(rawBuffer.count)
            var result: Int32 = Z_OK
            repeat {
                var chunk = [UInt8](repeating: 0, count: chunkSize)
                result = chunk.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    let step = zlib.deflate(&stream, Z_FINISH)
                    let produced = buffer.count - Int(stream.avail_out)
                    if produced > 0, let outBase = buffer.baseAddress {
                        output.append(outBase, count: produced)
                    }
                    return step
                }
            } while result == Z_OK
            return result
        }
        guard status == Z_STREAM_END else { return nil }
        return output
    }

    private func deflateZlibData(_ data: Data, nowrap: Bool, shouldContinue: () -> Bool) -> Data? {
        var stream = z_stream()
        let windowBits: Int32 = nowrap ? -MAX_WBITS : MAX_WBITS
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            windowBits,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        return data.withUnsafeBytes { rawBuffer -> Data? in
            if rawBuffer.count > 0, let base = rawBuffer.bindMemory(to: Bytef.self).baseAddress {
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base)
                stream.avail_in = uInt(rawBuffer.count)
            }
            var output = Data()
            let chunkSize = 64 * 1024
            repeat {
                guard shouldContinue() else { return nil }
                var chunk = [UInt8](repeating: 0, count: chunkSize)
                let status: Int32 = chunk.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    let step = zlib.deflate(&stream, Z_FINISH)
                    let produced = buffer.count - Int(stream.avail_out)
                    if produced > 0, let outBase = buffer.baseAddress {
                        output.append(outBase, count: produced)
                    }
                    return step
                }
                if status == Z_STREAM_END { break }
                if status != Z_OK { return nil }
            } while true
            return output
        }
    }

    private func performOkHttpNativeRequest(
        rawURL: String,
        method: String,
        bodyValue: JSValue?,
        headersValue: JSValue?,
        javaOptions: JavaHTTPOptions? = nil
    ) -> [String: Any] {
        let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            return ["body": "", "headers": [String: String](), "statusCode": 0, "url": "", "error": "Empty URL"]
        }
        let httpMethod = HTTPMethod(rawValue: method.uppercased()) ?? .get
        let headers = dictionaryToStrings(headersValue)
        let bodyData: Data?
        if let bodyValue, !bodyValue.isUndefined, !bodyValue.isNull {
            if let bytes = indexedByteArray(from: bodyValue) {
                bodyData = Data(bytes.map { UInt8(truncatingIfNeeded: $0.intValue) })
            } else {
                let text = bodyValue.toString() ?? ""
                bodyData = text.data(using: .utf8)
            }
        } else {
            bodyData = nil
        }

        let sourceKey = currentSourceKey()
        let descriptor = RequestDescriptor(
            url: trimmedURL,
            method: httpMethod,
            headers: headers,
            queryItems: [:],
            bodyParams: [:],
            bodyData: bodyData,
            forbidCookie: false,
            forbidCache: false,
            allowsInsecureSSL: false,
            cacheTime: nil,
            sourceRegex: nil,
            useWebView: false,
            webViewJs: nil,
            webViewJsDelay: 0,
            webViewSkipUrls: [],
            webViewSkipUrlsUnless: [],
            webViewFinishOnCommit: false,
            sourceConcurrencyKey: sourceKey.isEmpty ? nil : sourceKey,
            timeout: javaOptions?.timeout
        )
        do {
            if let javaOptions {
                let deadline = JSContext.current().flatMap { currentDeadline(for: $0) }
                let response = try executeNativeResponse(
                    descriptor,
                    followRedirects: javaOptions.followRedirects,
                    sourceKeyOverride: sourceKey.isEmpty ? nil : sourceKey,
                    javaOptions: javaOptions,
                    deadline: deadline
                )
                try deadline?.checkNotExpired()
                if response.truncated && !javaOptions.allowTruncation {
                    throw ReaderError.networkFailure("Java connection response exceeds its byte limit")
                }
                return [
                    "body": nativeHTTPResponse(from: response, descriptor: descriptor).body,
                    "rawBodyBase64": response.data.base64EncodedString(),
                    "rawBodyLength": response.data.count,
                    "headers": response.headers,
                    "statusCode": response.statusCode ?? 200,
                    "url": response.finalURL,
                    "truncated": response.truncated
                ]
            }
            let response = try executeNativeDescriptorThrowing(
                descriptor,
                followRedirects: true,
                sourceKeyOverride: sourceKey.isEmpty ? nil : sourceKey,
                commentReuseScopeID: currentCommentReuseScopeID(),
                skipRateLimit: false
            )
            return [
                "body": response.body,
                "headers": response.headers,
                "statusCode": response.statusCode ?? 200,
                "url": response.finalURL ?? trimmedURL
            ]
        } catch {
            emitLog("[okhttp3] request failed: \(httpMethod.rawValue) \(DiagnosticDescription.url(trimmedURL)) error=\(DiagnosticDescription.error(error))")
            return [
                "body": "",
                "headers": [String: String](),
                "statusCode": 0,
                "url": trimmedURL,
                "error": error.localizedDescription
            ]
        }
    }

    private func performNativeRequest(
        rawURL: String,
        baseHeaders: [String: String],
        defaultMethod: String,
        followRedirects: Bool,
        replaceSourceHeaders: Bool = false
    ) -> NativeHTTPResponse {
        let startedAt = Date()
        do {
            let descriptor = try analyzeURLDescriptor(
                rawURL: rawURL,
                baseHeaders: baseHeaders,
                replaceSourceHeaders: replaceSourceHeaders,
                defaultMethod: HTTPMethod(rawValue: defaultMethod.uppercased()) ?? .get
            )
            let response = try executeNativeDescriptorThrowing(descriptor, followRedirects: followRedirects)
            emitLog("[js.http] done: status=\(response.statusCode.map(String.init) ?? "nil") bytes=\(response.body.utf8.count) ms=\(Int(Date().timeIntervalSince(startedAt) * 1000)) url=\(DiagnosticDescription.url(descriptor.url))")
            return response
        } catch {
            // Log the transport identity separately from the source URL/options.
            // Those options may contain credentials, and redacting their tail
            // also used to discard the error needed to diagnose failed login.
            // DiagnosticDescription keeps the path and query keys only, and
            // does not parse through URL(string:) (nil on iOS 15/16 for raw CJK).
            let failure = error as NSError
            let underlying = (failure.userInfo[NSUnderlyingErrorKey] as? NSError) ?? failure
            emitLog("[js.http] request failed: \(defaultMethod.uppercased()) \(DiagnosticDescription.url(rawURL)) ms=\(Int(Date().timeIntervalSince(startedAt) * 1000)) error=\(DiagnosticDescription.error(underlying))")
            return NativeHTTPResponse(
                body: "",
                headers: [:],
                statusCode: nil,
                finalURL: nil,
                errorMessage: error.localizedDescription
            )
        }
    }

    func beginChapterCommentReuseScope(_ id: String) { httpTransport?.beginCommentReuseScope(id) }
    func endChapterCommentReuseScope(_ id: String) { httpTransport?.endCommentReuseScope(id) }

    private func currentCommentReuseScopeID() -> String? {
        guard let context = JSContext.current() else { return nil }
        return currentEvaluationHooks(for: context)?.runtimeParams?.ruleScope.chapterScopeID
    }

    private func performNativeAjaxTestAll(
        rawURLs: [String],
        timeoutMs: Int,
        skipRateLimit: Bool
    ) -> [NativeHTTPResponse] {
        guard !rawURLs.isEmpty else { return [] }
        let timeoutSeconds = max(0.001, Double(timeoutMs) / 1000.0)
        let context = (try? currentAnalyzeURLContext(fallbackURL: rawURLs[0]))
        let sourceKey = context?.source.bookSourceUrl ?? currentSourceKey()
        let reuseScopeID = currentCommentReuseScopeID()

        let results = LockedNativeHTTPBatchResults(count: rawURLs.count)
        let queue = OperationQueue()
        queue.name = "mtsk.js.ajaxTestAll"
        queue.maxConcurrentOperationCount = max(1, min(environment.maxSearchConcurrency, rawURLs.count))

        for (index, rawURL) in rawURLs.enumerated() {
            queue.addOperation { [weak self] in
                guard let self else { return }
                let startUptime = ProcessInfo.processInfo.systemUptime
                do {
                    let descriptor: RequestDescriptor
                    if let context {
                        let built = try self.analyzeURLRuntime.build(
                            ruleURL: rawURL,
                            context: context,
                            extraHeaders: [:],
                            defaultMethod: .get
                        )
                        descriptor = (built.timeout == nil) ? built.withTimeout(timeoutSeconds) : built
                    } else {
                        guard let parsedURL = URL(string: rawURL) else {
                            throw ReaderError.invalidRequestInfo
                        }
                        descriptor = RequestDescriptor(
                            url: parsedURL.absoluteString,
                            method: .get,
                            headers: [:],
                            queryItems: [:],
                            bodyParams: [:],
                            bodyData: nil,
                            forbidCookie: false,
                            forbidCache: false,
                            cacheTime: nil,
                            sourceRegex: nil,
                            useWebView: false,
                            webViewJs: nil,
                            webViewJsDelay: 0,
                            webViewSkipUrls: [],
                            webViewSkipUrlsUnless: [],
                            webViewFinishOnCommit: false,
                            sourceConcurrencyKey: sourceKey,
                            timeout: timeoutSeconds
                        )
                    }

                    let response = try self.executeNativeDescriptorThrowing(
                        descriptor,
                        followRedirects: true,
                        sourceKeyOverride: sourceKey,
                        commentReuseScopeID: reuseScopeID,
                        skipRateLimit: skipRateLimit
                    )
                    let elapsedMs = max(1, Int((ProcessInfo.processInfo.systemUptime - startUptime) * 1000))
                    let testResponse = NativeHTTPResponse(
                        body: response.body,
                        headers: response.headers,
                        statusCode: response.statusCode ?? 200,
                        finalURL: response.finalURL ?? rawURL,
                        statusMessage: response.statusMessage ?? "OK",
                        errorMessage: nil,
                        callTime: elapsedMs
                    )
                    results.set(.success(testResponse), at: index)
                } catch {
                    let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - startUptime) * 1000)
                    let errorCode = self.categorizeAjaxTestError(error, elapsedMs: elapsedMs, timeoutMs: timeoutMs)
                    let errorResponse = NativeHTTPResponse(
                        body: error.localizedDescription,
                        headers: [:],
                        statusCode: 200,
                        finalURL: rawURL,
                        statusMessage: "OK",
                        errorMessage: nil,
                        callTime: errorCode
                    )
                    results.set(.success(errorResponse), at: index)
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return (try? results.values()) ?? []
    }

    private func categorizeAjaxTestError(_ error: Error, elapsedMs: Int, timeoutMs: Int) -> Int {
        if elapsedMs >= timeoutMs {
            return -1
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return elapsedMs >= timeoutMs ? -1 : -2
            case .cannotFindHost, .dnsLookupFailed:
                return -3
            case .cannotConnectToHost:
                return -4
            case .networkConnectionLost, .notConnectedToInternet:
                return -5
            case .secureConnectionFailed, .serverCertificateUntrusted,
                 .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .serverCertificateHasUnknownRoot, .clientCertificateRejected,
                 .clientCertificateRequired:
                return -6
            default:
                return -7
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            switch Int32(nsError.code) {
            case POSIXError.ETIMEDOUT.rawValue:
                return -2
            case POSIXError.ECONNREFUSED.rawValue:
                return -4
            case POSIXError.ECONNRESET.rawValue, POSIXError.EPIPE.rawValue:
                return -5
            default:
                break
            }
        }
        if let readerError = error as? ReaderError {
            switch readerError {
            case .jsTimeout:
                return elapsedMs >= timeoutMs ? -1 : -2
            case .networkFailure(let msg) where msg.contains("超时"):
                return -1
            default:
                break
            }
        }
        return -7
    }

    private func performNativeBatch(
        rawURLs: [String],
        baseHeaders: [String: String],
        followRedirects: Bool
    ) throws -> [NativeHTTPResponse] {
        guard !rawURLs.isEmpty else { return [] }
        let context = try currentAnalyzeURLContext(fallbackURL: rawURLs[0])
        let descriptors = try rawURLs.map { rawURL in
            try analyzeURLRuntime.build(
                ruleURL: rawURL,
                context: context,
                extraHeaders: baseHeaders,
                defaultMethod: .get
            )
        }
        let sourceKey = context.source.bookSourceUrl
        let reuseScopeID = currentCommentReuseScopeID()
        let results = LockedNativeHTTPBatchResults(count: descriptors.count)
        let queue = OperationQueue()
        queue.name = "mtsk.js.ajaxAll"
        queue.maxConcurrentOperationCount = max(1, min(environment.maxSearchConcurrency, descriptors.count))
        for (index, descriptor) in descriptors.enumerated() {
            queue.addOperation { [weak self] in
                guard let self else { return }
                do {
                    let response = try self.executeNativeDescriptorThrowing(
                        descriptor,
                        followRedirects: followRedirects,
                        sourceKeyOverride: sourceKey,
                        commentReuseScopeID: reuseScopeID
                    )
                    results.set(.success(response), at: index)
                } catch {
                    results.set(.failure(error), at: index)
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return try results.values()
    }

    private func executeNativeDescriptorThrowing(
        _ descriptor: RequestDescriptor,
        followRedirects: Bool,
        sourceKeyOverride: String? = nil,
        commentReuseScopeID: String? = nil,
        skipRateLimit: Bool = false
    ) throws -> NativeHTTPResponse {
        // URL 选项里写了 {"webView":true} 的 java.ajax 必须真的走 WebView；
        // 以前这里只跳过 bodyJs，请求照样原生发出，验证页原样回到脚本手里。
        if descriptor.useWebView, descriptor.method == .get, !descriptor.binaryResponseMode,
           let webViewResponse = performDescriptorWebView(
               descriptor,
               targetURL: descriptor.url,
               js: descriptor.webViewJs?.isEmpty == false
                   ? descriptor.webViewJs!
                   : "document.documentElement.outerHTML",
               sourceRegex: descriptor.sourceRegex,
               overrideURLRegex: descriptor.overrideURLRegex,
               jsDelay: descriptor.webViewJsDelay,
               sourceKeyOverride: sourceKeyOverride
           ),
           !webViewResponse.source.isEmpty {
            return NativeHTTPResponse(
                body: webViewResponse.source,
                headers: [:],
                statusCode: 200,
                finalURL: webViewResponse.finalURL.isEmpty ? descriptor.url : webViewResponse.finalURL,
                statusMessage: "OK"
            )
        }
        let response = try executeNativeResponse(
            descriptor,
            followRedirects: followRedirects,
            sourceKeyOverride: sourceKeyOverride,
            commentReuseScopeID: commentReuseScopeID ?? currentCommentReuseScopeID(),
            skipRateLimit: skipRateLimit
        )
        var httpResponse = nativeHTTPResponse(from: response, descriptor: descriptor)
        // 原生请求撞上 JS Challenge（200 + x-challenge: cn-js）时转 WebView
        // 过验证；Cookie 由 WebViewRunner 同步回该书源分区，后续 ajax 直达。
        if descriptor.method == .get, !descriptor.binaryResponseMode, !descriptor.useWebView,
           JSChallengeDetector.isJSChallenge(statusCode: response.statusCode, headers: response.headers),
           let solved = solveJSChallengeViaWebView(
               descriptor,
               finalURL: response.finalURL,
               sourceKeyOverride: sourceKeyOverride
           ) {
            var headers = response.headers
            headers = headers.filter { $0.key.caseInsensitiveCompare("x-challenge") != .orderedSame }
            httpResponse = NativeHTTPResponse(
                body: solved.source,
                headers: headers,
                statusCode: 200,
                finalURL: solved.finalURL.isEmpty ? response.finalURL : solved.finalURL,
                statusMessage: "OK"
            )
        }
        if !descriptor.binaryResponseMode && !descriptor.useWebView,
           let bodyJs = descriptor.bodyJs?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bodyJs.isEmpty {
            httpResponse = try applyBodyJs(bodyJs, to: httpResponse, descriptor: descriptor)
        }
        return httpResponse
    }

    /// 把一次 AnalyzeUrl 描述符交给后台 WebView。请求头先按目标地址做凭据
    /// 过滤，显式 Cookie 不带（让 CookieJar 里刚同步的值权威）。
    private func performDescriptorWebView(
        _ descriptor: RequestDescriptor,
        targetURL: String,
        js: String,
        sourceRegex: String?,
        overrideURLRegex: String?,
        jsDelay: TimeInterval,
        sourceKeyOverride: String?
    ) -> WebViewResult? {
        guard let handler = webViewHandler, let url = URL(string: targetURL) else { return nil }
        var headers = SourceCredentialPolicy.sanitizedHeaders(
            descriptor.headers,
            sourceKey: sourceKeyOverride ?? descriptor.sourceConcurrencyKey,
            targetURL: url,
            forbidCookie: descriptor.forbidCookie,
            allowsInsecureHTTP: environment.buildFlavor == .capability,
            cookieManager: cookieManager
        )
        headers = headers.filter {
            $0.key.caseInsensitiveCompare("Cookie") != .orderedSame
                && $0.key.caseInsensitiveCompare(CookieManager.cookieJarHeader) != .orderedSame
        }
        return performWebViewCall(
            request: WebViewRequest(
                html: "",
                url: targetURL,
                js: js,
                sourceRegex: sourceRegex,
                overrideURLRegex: overrideURLRegex,
                // 分区必须和原生请求用的 CookieJar 属主一致，验证 Cookie 才回得来。
                sourceKey: descriptor.sourceConcurrencyKey
                    ?? sourceKeyOverride
                    ?? boundSourceKeyForCurrentContext(),
                headers: headers,
                forbidCookie: descriptor.forbidCookie,
                jsDelay: jsDelay
            ),
            handler: handler
        )
    }

    /// WebView 过 JS Challenge：最多两趟，第二趟吃第一趟同步回来的 Cookie。
    /// 仍是验证页或 WebView 不可用时返回 nil，调用方原样交付原生响应。
    private func solveJSChallengeViaWebView(
        _ descriptor: RequestDescriptor,
        finalURL: String,
        sourceKeyOverride: String?
    ) -> WebViewResult? {
        let targetURL = finalURL.hasPrefix("http") ? finalURL : descriptor.url
        for attempt in 1...2 {
            guard let result = performDescriptorWebView(
                descriptor,
                targetURL: targetURL,
                js: "document.documentElement.outerHTML",
                sourceRegex: nil,
                overrideURLRegex: nil,
                // 验证页写完 Cookie 会自动刷新；多等一秒让刷新后的正文落定。
                jsDelay: max(descriptor.webViewJsDelay, 1),
                sourceKeyOverride: sourceKeyOverride
            ) else {
                return nil
            }
            if !result.source.isEmpty, !JSChallengeDetector.isChallengeDocument(result.source) {
                emitLog("[js.http] js challenge solved via webview attempt=\(attempt) url=\(DiagnosticDescription.url(targetURL))")
                return result
            }
            emitLog("[js.http] js challenge webview still challenged attempt=\(attempt) url=\(DiagnosticDescription.url(targetURL))")
        }
        return nil
    }

    private func applyBodyJs(
        _ bodyJs: String,
        to response: NativeHTTPResponse,
        descriptor: RequestDescriptor
    ) throws -> NativeHTTPResponse {
        guard let context = JSContext.current() else {
            return response
        }
        let carriedHooks = currentEvaluationHooks(for: context)
        let carriedParams = carriedHooks?.runtimeParams
        let config = carriedParams?.config ?? [:]
        var paramsDict = carriedParams?.dictionaryValue ?? [:]
        if let finalURL = response.finalURL, !finalURL.isEmpty {
            paramsDict["baseUrl"] = finalURL
        }
        let evalResult = try evaluateSync(
            script: bodyJs,
            config: config,
            params: paramsDict,
            result: response.body,
            hooks: carriedHooks,
            useSharedJSLibRealm: false
        )
        let transformedText: String
        switch evalResult {
        case is NSNull:
            transformedText = ""
        case let str as String:
            transformedText = str
        default:
            transformedText = String(describing: evalResult)
        }
        return NativeHTTPResponse(
            body: transformedText,
            headers: response.headers,
            statusCode: response.statusCode,
            finalURL: response.finalURL,
            statusMessage: response.statusMessage,
            errorMessage: response.errorMessage
        )
    }

    /// Executes a descriptor without materializing its body. Text bridges and
    /// binary helpers share this boundary so transport semantics stay single-
    /// sourced.
    private func executeNativeResponse(
        _ descriptor: RequestDescriptor,
        followRedirects: Bool,
        sourceKeyOverride: String? = nil,
        commentReuseScopeID: String? = nil,
        skipRateLimit: Bool = false,
        javaOptions: JavaHTTPOptions? = nil,
        deadline: JSTaskDeadline? = nil
    ) throws -> LegadoHTTPResponse {
        let url: URL
        do {
            url = try ResponseLoader.resolvedURL(for: descriptor)
        } catch {
            // Still surfaces as invalidRequestInfo; log why the URL was rejected.
            emitLog("[js.http] url rejected: \(DiagnosticDescription.url(descriptor.url)) reason=\(DiagnosticDescription.error(error))")
            throw ReaderError.invalidRequestInfo
        }
        let sourceKey = sourceKeyOverride ?? descriptor.sourceConcurrencyKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceRateLease = skipRateLimit ? nil : try acquireSourceRateLease(
            key: sourceKey,
            rate: descriptor.concurrentRate
        )
        defer {
            if let sourceRateLease {
                releaseSourceRateLease(sourceRateLease)
            }
        }
        var request = URLRequest(url: url)
        request.httpMethod = descriptor.method.rawValue
        var bridgeTimeout = descriptor.timeout ?? environment.requestTimeout
        if let deadline {
            let now = DispatchTime.now().uptimeNanoseconds
            try deadline.checkNotExpired()
            bridgeTimeout = min(bridgeTimeout, Double(deadline.deadlineNanos - now) / 1_000_000_000)
        }
        request.timeoutInterval = min(javaOptions?.readTimeout ?? bridgeTimeout, bridgeTimeout)
        if descriptor.forbidCache {
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }
        var headers = descriptor.headers
        removeInternalCookieJarHeader(from: &headers)
        let headerNamesBeforePolicy = Set(headers.keys)
        headers = SourceCredentialPolicy.sanitizedHeaders(
            headers, sourceKey: sourceKey, targetURL: url,
            forbidCookie: descriptor.forbidCookie,
            allowsInsecureHTTP: environment.buildFlavor == .capability,
            cookieManager: cookieManager
        )
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.httpBody = descriptor.bodyData
        let allowsInsecureSSL = environment.allowsInsecureCertificates && descriptor.allowsInsecureSSL
        let credentialAccessAllowed = !descriptor.forbidCookie && SourceCookiePolicy.allowsAccess(
            to: url, sourceKey: sourceKey,
            allowsInsecureHTTP: environment.buildFlavor == .capability,
            cookieManager: cookieManager
        )
        let persistResponseCookies = !descriptor.forbidCookie && hasCookieJarHeader(descriptor.headers)
        // Header names only (values are credentials): shows whether the
        // source header script produced them and what the policy dropped.
        let sentHeaderNames = headers.map { $0.value.isEmpty ? "\($0.key)(empty)" : $0.key }.sorted()
        let droppedHeaderNames = headerNamesBeforePolicy.subtracting(headers.keys).sorted()
        emitLog("[js.http] \(descriptor.method.rawValue) \(truncated(url.absoluteString, limit: 180)) headers=[\(sentHeaderNames.joined(separator: ","))]\(droppedHeaderNames.isEmpty ? "" : " dropped=[\(droppedHeaderNames.joined(separator: ","))]")")

        if let httpTransport {
            let response = try httpTransport.performSync(
                LegadoHTTPRequest(
                    urlRequest: request,
                    policy: LegadoHTTPPolicy(
                        timeout: javaOptions == nil ? environment.requestTimeout : bridgeTimeout,
                        followRedirects: followRedirects,
                        forbidCookie: descriptor.forbidCookie,
                        forbidCache: descriptor.forbidCache,
                        allowsInsecureSSL: allowsInsecureSSL,
                        retryCount: descriptor.retryCount ?? 0,
                        retryOnHTTPStatus: descriptor.retryCount != nil,
                        sourceKey: sourceKey,
                        cookieAccessAllowed: !descriptor.forbidCookie,
                        allowsInsecureHTTPCookies: environment.buildFlavor == .capability,
                        applyCookies: true,
                        sendStoredCookies: true,
                        persistResponseCookies: persistResponseCookies,
                        proxyURL: descriptor.proxy?.url,
                        commentReuseScopeID: commentReuseScopeID,
                        maximumResponseBytes: javaOptions?.maximumResponseBytes,
                        initialResponseTimeout: javaOptions?.connectTimeout,
                        readTimeout: javaOptions?.readTimeout
                    )
                ),
                checkCancellation: { try deadline?.checkNotExpired() }
            )
            return response
        }

        if let httpBridgeHandler {
            if !descriptor.forbidCookie && credentialAccessAllowed {
                cookieManager.jar(forSourceKey: sourceKey).applyCookies(to: &request, for: url)
            }
            let (httpResponse, data) = try httpBridgeHandler(request, followRedirects, allowsInsecureSSL)
            let headers = httpResponse.allHeaderFields.reduce(into: [String: String]()) { partial, entry in
                partial[String(describing: entry.key)] = String(describing: entry.value)
            }
            if persistResponseCookies,
               SourceCookiePolicy.allowsAccess(to: httpResponse.url ?? url, sourceKey: sourceKey,
                   allowsInsecureHTTP: environment.buildFlavor == .capability, cookieManager: cookieManager) {
                cookieManager.jar(forSourceKey: sourceKey).extractAndStoreCookies(from: httpResponse, for: httpResponse.url ?? url)
            }
            let maximum = javaOptions?.maximumResponseBytes ?? data.count
            return LegadoHTTPResponse(
                data: data.count > maximum ? data.prefix(maximum) : data,
                statusCode: httpResponse.statusCode,
                headers: headers,
                finalURL: httpResponse.url?.absoluteString ?? url.absoluteString,
                truncated: data.count > maximum
            )
        }

        // The native fallback session intentionally has no URL cookie store;
        // apply the source-scoped jar explicitly at this boundary.
        if !descriptor.forbidCookie && credentialAccessAllowed {
            cookieManager.jar(forSourceKey: sourceKey).applyCookies(to: &request, for: url)
        }
        let session = nativeHTTPSession(followRedirects: followRedirects, allowsInsecureSSL: allowsInsecureSSL)
        let box = LegadoHTTPResponseBox()
        let semaphore = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, error in
            let httpResponse = response as? HTTPURLResponse
            let headers = httpResponse?.allHeaderFields.reduce(into: [String: String]()) { partial, entry in
                partial[String(describing: entry.key)] = String(describing: entry.value)
            } ?? [:]
            if persistResponseCookies, let httpResponse,
               SourceCookiePolicy.allowsAccess(to: httpResponse.url ?? url, sourceKey: sourceKey,
                   allowsInsecureHTTP: self.environment.buildFlavor == .capability, cookieManager: self.cookieManager) {
                self.cookieManager.jar(forSourceKey: sourceKey).extractAndStoreCookies(from: httpResponse, for: httpResponse.url ?? url)
            }
            box.set(
                LegadoHTTPResponse(
                    data: data ?? Data(),
                    statusCode: httpResponse?.statusCode,
                    headers: headers,
                    finalURL: httpResponse?.url?.absoluteString ?? url.absoluteString
                ),
                error: error
            )
            semaphore.signal()
        }
        task.resume()
        let timeout = DispatchTime.now() + .milliseconds(Int(max(environment.requestTimeout, 1) * 1000))
        switch ScriptWorkerPool.wait(semaphore: semaphore, until: timeout, slice: .milliseconds(100), onAbort: { task.cancel() }) {
        case .signaled:
            break
        case .cancelled:
            invalidateNativeSessionIfNeeded(session, allowsInsecureSSL: allowsInsecureSSL)
            throw CancellationError()
        case .timedOut:
            invalidateNativeSessionIfNeeded(session, allowsInsecureSSL: allowsInsecureSSL)
            throw ReaderError.networkFailure("HTTP request timed out")
        }
        invalidateNativeSessionIfNeeded(session, allowsInsecureSSL: allowsInsecureSSL)
        if let error = box.errorSnapshot() {
            throw error
        }
        guard let response = box.snapshot() else {
            throw ReaderError.networkFailure("HTTP request returned no response")
        }
        return response
    }

    private func nativeHTTPResponse(
        from response: LegadoHTTPResponse,
        descriptor: RequestDescriptor
    ) -> NativeHTTPResponse {
        let materialized = LegadoResponseMaterializer.materialize(
            response: response,
            charset: descriptor.charset,
            binaryResponse: descriptor.binaryResponseMode
        )
        return NativeHTTPResponse(
            body: materialized.text ?? "",
            headers: response.headers,
            statusCode: response.statusCode,
            finalURL: response.finalURL,
            statusMessage: response.statusCode.map { code in
                code == 200 ? "OK" : HTTPURLResponse.localizedString(forStatusCode: code)
            }
        )
    }

    private func performNativeDataRequest(
        rawURL: String,
        baseHeaders: [String: String],
        defaultMethod: String,
        followRedirects: Bool
    ) -> Data? {
        do {
            let descriptor = try analyzeURLDescriptor(
                rawURL: rawURL,
                baseHeaders: baseHeaders,
                defaultMethod: HTTPMethod(rawValue: defaultMethod.uppercased()) ?? .get
            )
            return try executeNativeResponse(descriptor, followRedirects: followRedirects).data
        } catch {
            emitLog("[queryTTF] \(truncated(rawURL, limit: 180)) failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func performWebViewCall(
        request: WebViewRequest,
        handler: @escaping @MainActor (WebViewRequest) async -> WebViewResult
    ) -> WebViewResult {
        guard !Thread.isMainThread else {
            emitLog("[webView] synchronous bridge called on main thread; skipped to avoid deadlock")
            return WebViewResult()
        }

        let activeDeadline = JSContext.current().flatMap { currentDeadline(for: $0) }
        if ScriptWorkerPool.isCurrentExecutionCancelled || activeDeadline?.isExpired == true {
            return WebViewResult()
        }

        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = WebViewResultBox()
        let timeoutSeconds = min(max(environment.requestTimeout, 1), 60)
        let waitDeadline = DispatchTime.now() + .milliseconds(Int(timeoutSeconds * 1000))

        let task = Task { @MainActor in
            defer { semaphore.signal() }
            guard !Task.isCancelled else { return }
            let output = await handler(request)
            guard !Task.isCancelled else { return }
            resultBox.set(output)
        }

        let waitResult = ScriptWorkerPool.wait(
            semaphore: semaphore,
            until: waitDeadline,
            isExpired: { activeDeadline?.isExpired == true },
            onAbort: { task.cancel() }
        )
        if waitResult == .cancelled {
            emitLog("[webView] synchronous bridge cancelled")
        } else if waitResult == .timedOut {
            emitLog("[webView] synchronous bridge timed out after \(timeoutSeconds)s")
        }
        return resultBox.get()
    }

    private func emitLog(_ message: String) {
        logHandler?(message)
    }

    private func truncated(_ text: String, limit: Int) -> String {
        if text.count <= limit {
            return text
        }
        return "\(text.prefix(limit))..."
    }

    private func httpResponseObject(_ response: NativeHTTPResponse, in context: JSContext) -> JSValue? {
        guard let object = JSValue(newObjectIn: context) else {
            return nil
        }
        if let errorMessage = response.errorMessage {
            object.setObject(true, forKeyedSubscript: "__legadoError" as NSString)
            object.setObject(errorMessage, forKeyedSubscript: "errorMessage" as NSString)
            return object
        }
        let bodyText = response.body
        let urlText = response.finalURL ?? ""
        let bodyBlock: @convention(block) () -> String = { bodyText }
        let stringBlock: @convention(block) () -> String = { bodyText }
        // 这些 block 会挂在同一 JSContext 的 JS 对象上：绝不能捕获 JSValue（JSValue 强持有
        // JSContext），否则形成 JSContext → JS 函数对象 → block → JSValue → JSContext 的
        // ObjC/JSC 级保留环，JSRuntime 释放后 JSC 堆仍无法回收。改为在调用时从
        // JSContext.current() 现场构造嵌套对象，block 只捕获纯 Swift 值。
        let makeRequestObject: (JSContext) -> JSValue? = { currentContext in
            let requestObject = JSValue(newObjectIn: currentContext)
            let currentURLBlock: @convention(block) () -> String = { urlText }
            requestObject?.setObject(currentURLBlock, forKeyedSubscript: "url" as NSString)
            requestObject?.setObject(urlText, forKeyedSubscript: "urlText" as NSString)
            requestObject?.setObject(currentURLBlock, forKeyedSubscript: "toString" as NSString)
            requestObject?.setObject(currentURLBlock, forKeyedSubscript: "valueOf" as NSString)
            return requestObject
        }
        let makeRawObject: (JSContext) -> JSValue? = { currentContext in
            let rawObject = JSValue(newObjectIn: currentContext)
            let requestBlock: @convention(block) () -> JSValue? = {
                guard let currentContext = JSContext.current() else { return nil }
                return makeRequestObject(currentContext)
            }
            rawObject?.setObject(requestBlock, forKeyedSubscript: "request" as NSString)
            rawObject?.setObject(stringBlock, forKeyedSubscript: "toString" as NSString)
            rawObject?.setObject(stringBlock, forKeyedSubscript: "valueOf" as NSString)
            return rawObject
        }
        let rawBlock: @convention(block) () -> JSValue? = {
            guard let currentContext = JSContext.current() else { return nil }
            return makeRawObject(currentContext)
        }
        object.setObject(bodyBlock, forKeyedSubscript: "body" as NSString)
        object.setObject(rawBlock, forKeyedSubscript: "raw" as NSString)
        object.setObject(stringBlock, forKeyedSubscript: "rawText" as NSString)
        object.setObject(stringBlock, forKeyedSubscript: "rawBody" as NSString)
        if let bodyFunction = object.objectForKeyedSubscript("body") {
            bodyFunction.setObject(stringBlock, forKeyedSubscript: "toString" as NSString)
            bodyFunction.setObject(stringBlock, forKeyedSubscript: "valueOf" as NSString)
        }
        object.setObject(stringBlock, forKeyedSubscript: "toString" as NSString)
        object.setObject(stringBlock, forKeyedSubscript: "valueOf" as NSString)
        object.setObject(bodyText, forKeyedSubscript: "bodyText" as NSString)
        object.setObject(bodyText, forKeyedSubscript: "text" as NSString)
        object.setObject(response.statusCode as Any, forKeyedSubscript: "statusCode" as NSString)
        object.setObject(response.statusMessage ?? "", forKeyedSubscript: "statusMessage" as NSString)
        object.setObject(urlText, forKeyedSubscript: "url" as NSString)
        object.setObject(response.headers, forKeyedSubscript: "__headers" as NSString)
        object.setObject(true, forKeyedSubscript: "__legadoResponse" as NSString)
        let headerLookup: @convention(block) (String) -> String = { name in
            let target = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !target.isEmpty else { return "" }
            for (key, value) in response.headers where key.lowercased() == target {
                return value
            }
            return ""
        }
        object.setObject(headerLookup, forKeyedSubscript: "header" as NSString)
        object.setObject(headerLookup, forKeyedSubscript: "headers" as NSString)
        if let callTime = response.callTime {
            let callTimeBlock: @convention(block) () -> Int = { callTime }
            object.setObject(callTimeBlock, forKeyedSubscript: "callTime" as NSString)
            object.setObject(callTime, forKeyedSubscript: "callTimeNumber" as NSString)
        }
        return object
    }

    private func nativeHTTPSession(followRedirects: Bool, allowsInsecureSSL: Bool = false) -> URLSession {
        if allowsInsecureSSL {
            let configuration = nativeHTTPSessionConfiguration()
            let delegate = RedirectControlDelegate(followRedirects: followRedirects, allowsInsecureSSL: true)
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: httpCallbackQueue)
        }
        return locked {
            if followRedirects, let nativeRedirectingHTTPSession {
                return nativeRedirectingHTTPSession
            }
            if !followRedirects, let nativeNonRedirectingHTTPSession {
                return nativeNonRedirectingHTTPSession
            }

            let configuration = nativeHTTPSessionConfiguration()
            let delegate = RedirectControlDelegate(followRedirects: followRedirects, allowsInsecureSSL: false)
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: httpCallbackQueue)
            if followRedirects {
                nativeRedirectingHTTPSession = session
            } else {
                nativeNonRedirectingHTTPSession = session
            }
            return session
        }
    }

    private func nativeHTTPSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = environment.requestTimeout
        configuration.timeoutIntervalForResource = environment.requestTimeout
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.waitsForConnectivity = true
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }

    private func invalidateNativeSessionIfNeeded(_ session: URLSession, allowsInsecureSSL: Bool) {
        guard allowsInsecureSSL else { return }
        session.finishTasksAndInvalidate()
    }

    private func dictionaryToStrings(_ value: Any?) -> [String: String] {
        if let jsValue = value as? JSValue {
            return dictionaryToStrings(jsValue.toObject())
        }
        if let dictionary = value as? [String: Any] {
            return dictionary.reduce(into: [String: String]()) { partial, entry in
                partial[entry.key] = stringValue(entry.value)
            }
        }
        if let dictionary = value as? NSDictionary {
            return dictionary.reduce(into: [String: String]()) { partial, pair in
                partial[String(describing: pair.key)] = stringValue(pair.value)
            }
        }
        return [:]
    }

    private func dictionaryValue(_ value: Any?) -> [String: Any] {
        if let jsValue = value as? JSValue {
            return dictionaryValue(jsValue.toObject())
        }
        if let dictionary = value as? [String: Any] {
            return dictionary
        }
        if let dictionary = value as? NSDictionary {
            return dictionary.reduce(into: [String: Any]()) { partial, entry in
                partial[String(describing: entry.key)] = entry.value
            }
        }
        return [:]
    }

    private func boolValue(_ value: Any?) -> Bool {
        if let jsValue = value as? JSValue {
            if jsValue.isBoolean {
                return jsValue.toBool()
            }
            return boolValue(jsValue.toObject())
        }
        switch value {
        case let bool as Bool:
            return bool
        case let number as NSNumber:
            return number.boolValue
        case let text as String:
            let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return ["1", "true", "yes", "on"].contains(normalized)
        default:
            return false
        }
    }

    private func hasCookieJarHeader(_ headers: [String: String]) -> Bool {
        headers.contains { key, value in
            key.caseInsensitiveCompare(CookieManager.cookieJarHeader) == .orderedSame
                && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }

    private func removeInternalCookieJarHeader(from headers: inout [String: String]) {
        let internalKeys = headers.keys.filter {
            $0.caseInsensitiveCompare(CookieManager.cookieJarHeader) == .orderedSame
        }
        for key in internalKeys {
            headers.removeValue(forKey: key)
        }
    }

    private func stringValue(_ value: Any?) -> String {
        switch value {
        case let jsValue as JSValue:
            if jsValue.isUndefined || jsValue.isNull {
                return ""
            }
            if jsValue.isObject, let object = jsValue.toObject() {
                return stringValue(object)
            }
            return jsValue.toString() ?? ""
        case let text as String:
            return text
        case let number as NSNumber:
            return number.stringValue
        case let bool as Bool:
            return bool ? "true" : "false"
        case let object as [String: Any]:
            if let text = JSONSafeValue.string(from: object) {
                return text
            }
            return ""
        case let array as [Any]:
            if let text = JSONSafeValue.string(from: array) {
                return text
            }
            return ""
        case is NSNull, nil:
            return ""
        default:
            return value.map { String(describing: $0) } ?? ""
        }
    }

    private func stringEncoding(for rawName: String?) -> String.Encoding? {
        guard let rawName else { return nil }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            .lowercased()
        guard !name.isEmpty else { return nil }
        switch name {
        case "utf-8", "utf8":
            return .utf8
        case "gbk", "gb2312", "gb_2312-80", "gb-2312", "gb18030", "gb-18030", "gb18030-2000":
            return String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                )
            )
        default:
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
        }
    }

    private func byteData(from value: Any?) -> Data? {
        if let jsValue = value as? JSValue {
            if jsValue.isUndefined || jsValue.isNull {
                return nil
            }
            if jsValue.isString {
                return jsValue.toString().map { Data($0.utf8) }
            }
            if let indexedBytes = indexedByteArray(from: jsValue) {
                return byteData(from: indexedBytes)
            }
            return byteData(from: jsValue.toObject())
        }
        if let data = value as? Data {
            return data
        }
        if let array = value as? [Any] {
            return byteData(fromArray: array)
        }
        if let array = value as? NSArray {
            return byteData(fromArray: array.map { $0 })
        }
        if let text = value as? String {
            return Data(text.utf8)
        }
        return nil
    }

    private func byteData(fromArray array: [Any]) -> Data? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(array.count)
        for value in array {
            let intValue: Int?
            switch value {
            case let number as NSNumber:
                intValue = number.intValue
            case let int as Int:
                intValue = int
            case let double as Double:
                intValue = Int(double)
            case let text as String:
                intValue = Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
            default:
                intValue = nil
            }
            guard let intValue else { return nil }
            bytes.append(UInt8(truncatingIfNeeded: intValue))
        }
        return Data(bytes)
    }

    private func hexData(from text: String) -> Data? {
        let compact = text
            .replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
            .lowercased()
        guard compact.count.isMultiple(of: 2),
              compact.unicodeScalars.allSatisfy({
                  (48 ... 57).contains($0.value) || (97 ... 102).contains($0.value)
              }) else {
            return nil
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(compact.count / 2)
        var index = compact.startIndex
        while index < compact.endIndex {
            let next = compact.index(index, offsetBy: 2)
            guard let byte = UInt8(compact[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    private func formattedTime(milliseconds: Double, pattern: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern.isEmpty ? "yyyy/MM/dd HH:mm" : pattern
        return formatter.string(from: Date(timeIntervalSince1970: milliseconds / 1000))
    }

    private func utcOffsetSeconds(from rawOffset: Double) -> Int {
        if abs(rawOffset) <= 24 {
            return Int(rawOffset * 3600)
        }
        return Int(rawOffset / 1000)
    }

    private func normalizedSourceKey(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? "__default_source__" : key
    }

    private func nonBlank(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func sourceLocalFilePath(_ reference: String) -> String? {
        nonBlank(cacheFileManager.sourceFilePath(reference))
    }

    private func sourceArchiveContentInput(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if isAbsoluteHTTPURL(trimmed) {
            return trimmed
        }
        if let safePath = sourceLocalFilePath(trimmed) {
            return safePath
        }
        guard trimmed.count.isMultiple(of: 2),
              trimmed.allSatisfy({ $0.isHexDigit }) else {
            return nil
        }
        return trimmed
    }

    private func registerSourceArchiveDirectory(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let canonicalURL = URL(fileURLWithPath: trimmed)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        guard let values = try? canonicalURL.resourceValues(forKeys: [.isDirectoryKey]),
              values.isDirectory == true else {
            return ""
        }
        var evictedPaths: [String] = []
        let registeredPath = locked {
            if sourceArchiveDirectories.insert(canonicalURL.path).inserted {
                sourceArchiveDirectoryOrder.append(canonicalURL.path)
            }
            while sourceArchiveDirectoryOrder.count > maxSourceArchiveDirectories {
                let evicted = sourceArchiveDirectoryOrder.removeFirst()
                sourceArchiveDirectories.remove(evicted)
                evictedPaths.append(evicted)
            }
            return canonicalURL.path
        }
        for evictedPath in evictedPaths {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: evictedPath, isDirectory: true))
        }
        return registeredPath
    }

    private func registeredSourceArchiveDirectory(_ path: String) -> String? {
        let canonicalPath = URL(fileURLWithPath: path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        return locked {
            sourceArchiveDirectories.contains(canonicalPath) ? canonicalPath : nil
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private func setScriptCacheValue(_ value: String, for key: String) {
        locked {
            if scriptCache[key] == nil,
               scriptCache.count >= maxScriptCacheSize,
               let oldestKey = oldestScriptCacheKey() {
                scriptCache.removeValue(forKey: oldestKey)
                scriptCacheAccessStamps.removeValue(forKey: oldestKey)
            }

            scriptCache[key] = value
            touchScriptCacheKey(key)
        }
    }

    private func scriptCacheValue(for key: String) -> String? {
        locked {
            guard let value = scriptCache[key] else { return nil }
            touchScriptCacheKey(key)
            return value
        }
    }

    private func touchScriptCacheKey(_ key: String) {
        scriptCacheAccessClock &+= 1
        scriptCacheAccessStamps[key] = scriptCacheAccessClock
    }

    private func oldestScriptCacheKey() -> String? {
        scriptCacheAccessStamps.min(by: { $0.value < $1.value })?.key
    }

    private func setSourceVariable(sourceKey: String, value: String) {
        locked {
            let key = normalizedSourceKey(sourceKey)

            if sourceVariables[key] == nil,
               sourceVariables.count >= maxSourceVariablesSize,
               let oldestKey = oldestSourceVariableKey() {
                sourceVariables.removeValue(forKey: oldestKey)
                sourceVariablesAccessStamps.removeValue(forKey: oldestKey)
            }

            sourceVariables[key] = value
            touchSourceVariable(key)
        }
    }

    private func touchSourceVariable(_ key: String) {
        sourceVariablesAccessClock &+= 1
        sourceVariablesAccessStamps[key] = sourceVariablesAccessClock
    }

    private func oldestSourceVariableKey() -> String? {
        sourceVariablesAccessStamps.min(by: { $0.value < $1.value })?.key
    }

    private func xpathValues(source: String, xpath: String) -> [String] {
        let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedXPath = xpath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSource.isEmpty, !trimmedXPath.isEmpty else {
            return []
        }
        guard let document = try? htmlXPathParser.document(html: trimmedSource) else {
            return []
        }

        if let nodes = try? htmlXPathParser.nodes(for: trimmedXPath, in: document), !nodes.isEmpty {
            var results: [String] = []
            for node in nodes {
                if let value = try? htmlXPathParser.firstString(for: "string(.)", in: document, node: node),
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    results.append(value)
                    continue
                }
                if let html = try? htmlXPathParser.firstString(for: ".", in: document, node: node, preferHTML: true),
                   !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    results.append(html)
                }
            }
            if !results.isEmpty {
                return results
            }
        }

        if let value = try? htmlXPathParser.string(for: trimmedXPath, in: document),
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [value]
        }
        if let html = try? htmlXPathParser.string(for: trimmedXPath, in: document, preferHTML: true),
           !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [html]
        }

        return []
    }

    private func cssSelect(source: String, selector: String) -> [String: Any] {
        // Android's Jsoup bridge examines the original response string when
        // choosing its parser. In particular, a leading newline before an
        // XML declaration must not be trimmed into XML mode accidentally.
        let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSelector = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSource.isEmpty, !trimmedSelector.isEmpty else {
            return ["ok": true, "nodes": []]
        }
        do {
            let document = try htmlXPathParser.document(
                html: source,
                markupMode: .auto,
                detection: .jsoup
            )
            let elements = try htmlXPathParser.elements(forCSSSelector: trimmedSelector, in: document)
            let nodes = elements.map { element -> [String: Any] in
                [
                    "__nativeCssNode": true,
                    "__html": element.html,
                    "__text": element.text,
                    "__attrs": element.attributes
                ]
            }
            return ["ok": true, "nodes": nodes]
        } catch {
            emitLog("[js.jsoup] selector failed \(truncated(trimmedSelector, limit: 120)): \(error.localizedDescription)")
            return ["ok": false, "nodes": []]
        }
    }

    private static let bootstrapScript = """
    var console = { log: function() {}, error: function() {} };
    function __wrapXPathValues(values) {
      if (!values || !values.length) return [];
      return values.map(function(v) {
        var text = (v === undefined || v === null) ? "" : String(v);
        return {
          __value: text,
          content: function() { return this.__value; },
          queryWithXPath: function(xpath) {
            return __wrapXPathValues(_nativeXPathValues(this.__value, String(xpath || "")));
          }
        };
      });
    }
    function __queryWithXPath(source, xpath) {
      return __wrapXPathValues(_nativeXPathValues(String(source || ""), String(xpath || "")));
    }
    if (!String.prototype.queryWithXPath) {
      String.prototype.queryWithXPath = function(xpath) {
        return __queryWithXPath(String(this), xpath);
      };
    }
    var nativeTool = {
      log: function(msg) {
        _nativeLog(String(msg === undefined || msg === null ? "" : msg));
        return msg;
      },
      base64Decode: function(input) {
        return _nativeBase64Decode(String(input === undefined || input === null ? "" : input));
      },
      base64DecodeToByteArray: function(input, flags) {
        return _nativeBase64DecodeToByteArray(
          String(input === undefined || input === null ? "" : input),
          Number(flags || 0)
        );
      },
      base64Encode: function(input) {
        return _nativeBase64Encode(String(input === undefined || input === null ? "" : input));
      },
      setCache: function(key, value) {
        var text = "";
        if (typeof value === "string") {
          text = value;
        } else if (value === undefined || value === null) {
          text = "";
        } else {
          try { text = JSON.stringify(value); } catch (_) { text = String(value); }
        }
        return _nativeSetCache(String(key || ""), text);
      },
      getCache: function(key) {
        return _nativeGetCache(String(key || ""));
      },
      stringByObject: function(value) {
        if (value === undefined || value === null) return "";
        if (typeof value === "string") return value;
        if (typeof value === "object") {
          try { return JSON.stringify(value); } catch (_) {}
        }
        return String(value);
      },
      dataByAesDecryptWithBase64StringWithKeyWithIv: function(cipherText, key, iv) {
        return _nativeAesDecryptCBC(String(cipherText || ""), String(key || ""), String(iv || ""));
      },
      XPathParserWithSource: function(source) {
        return {
          queryWithXPath: function(xpath) {
            return __queryWithXPath(String(source || ""), xpath);
          }
        };
      },
      readTxtFile: function(path, charsetName) {
        return _nativeReadTxtFile(
          String(path === undefined || path === null ? "" : path),
          String(charsetName || "")
        );
      }
    };
    var java = (typeof java === "object" && java) ? java : {};
    java.refreshTocUrl = java.refreshTocUrl || function() {
      try {
        if (typeof params === "object" && params) {
          if (params.book) {
            var bookUrl = String(params.book.bookUrl || params.book.url || params.book.tocUrl || params.book.chapterListUrl || "");
            if (typeof _nativeRefreshTocUrl === "function" && bookUrl) {
              var refreshed = _nativeRefreshTocUrl(String(source.bookSourceUrl || source.sourceUrl || ""), bookUrl, params.book);
              if (refreshed) {
                params.book.tocUrl = String(refreshed);
                params.book.chapterListUrl = String(refreshed);
                return String(refreshed);
              }
            }
            if (params.book.tocUrl) return String(params.book.tocUrl);
            if (params.book.chapterListUrl) return String(params.book.chapterListUrl);
            if (params.book.bookUrl) return String(params.book.bookUrl);
            if (params.book.url) return String(params.book.url);
          }
          if (params.baseUrl) return String(params.baseUrl);
        }
      } catch (_) {}
      return "";
    };
    java.toast = java.toast || function(msg) {
      _nativeToast(String(msg === undefined || msg === null ? "" : msg), 0);
    };
    java.log = java.log || function(msg) {
      _nativeLog(String(msg === undefined || msg === null ? "" : msg));
      return msg;
    };
    java.readFile = java.readFile || function(path) {
      return _nativeJavaReadFile(String(path === undefined || path === null ? "" : path));
    };
    java.getFile = java.getFile || function(path) {
      return _nativeJavaGetFile(String(path === undefined || path === null ? "" : path));
    };
    java.getTxtInFolder = java.getTxtInFolder || function(path) {
      return _nativeGetTxtInFolder(String(path === undefined || path === null ? "" : path));
    };
    java.androidId = java.androidId || function() {
      return _nativeAndroidId();
    };
    java.deviceID = java.deviceID || function() {
      return _nativeAndroidId();
    };
    function __queryTTFObject(id) {
      id = String(id || "");
      if (!id) return null;
      return {
        __ttfId: id,
        getGlyfByUnicode: function(code) { return _nativeTTFGetGlyfByUnicode(id, Number(code || 0)); },
        getGlyfIdByUnicode: function(code) { return _nativeTTFGetGlyfIdByUnicode(id, Number(code || 0)); },
        getUnicodeByGlyf: function(glyf) { return _nativeTTFGetUnicodeByGlyf(id, String(glyf || "")); },
        isBlankUnicode: function(code) { return _nativeTTFIsBlankUnicode(Number(code || 0)); }
      };
    }
    java.queryTTF = java.queryTTF || function(value, useCache, headers) {
      return __queryTTFObject(_nativeQueryTTF(value, useCache !== false, headers));
    };
    java.queryBase64TTF = java.queryBase64TTF || function(data) {
      return java.queryTTF(data, true);
    };
    java.singleFlight = java.singleFlight || function(name, action, timeoutMs) {
      if (typeof timeoutMs === "undefined" || timeoutMs === null) timeoutMs = 15000;
      _nativeSingleFlight(String(name || ""), action, Number(timeoutMs));
    };
    java.lock = java.lock || function(name, action, timeoutMs) {
      if (typeof timeoutMs === "undefined" || timeoutMs === null) timeoutMs = 15000;
      _nativeLock(String(name || ""), action, Number(timeoutMs));
    };
    java.tick = java.tick || function(name) {
      return _nativeTick(String(name || ""));
    };
    var cache = (typeof cache === "object" && cache) ? cache : {
      put: function(key, value) { return _nativeCachePutFile(String(key || ""), String(value === undefined || value === null ? "" : value)); },
      get: function(key) { return _nativeCacheGetFile(String(key || "")); },
      delete: function(key) { return _nativeCacheDeleteFile(String(key || "")); },
      putFile: function(key, value) { return _nativeCachePutFile(String(key || ""), String(value === undefined || value === null ? "" : value)); },
      getFile: function(key) { return _nativeCacheGetFile(String(key || "")); },
      readTxtFile: function(path, charsetName) {
        return _nativeReadTxtFile(String(path || ""), String(charsetName || ""));
      },
      cacheFile: function(url, saveTime) { return _nativeCacheCacheFile(String(url || ""), Number(saveTime || 0)); },
      importScript: function(urlOrKey) { return _nativeCacheImportScript(String(urlOrKey || "")); },
      exists: function(key) { return _nativeCacheExists(String(key || "")); },
      fileSize: function(key) { return _nativeCacheFileSize(String(key || "")); },
      putMemory: function(key, value) { return _nativeCachePutFile("__memory__:" + String(key || ""), String(value === undefined || value === null ? "" : value)); },
      putToMemory: function(key, value) { return _nativeCachePutFile("__memory__:" + String(key || ""), String(value === undefined || value === null ? "" : value)); },
      getMemory: function(key) { return _nativeCacheGetFile("__memory__:" + String(key || "")); },
      getFromMemory: function(key) { return _nativeCacheGetFile("__memory__:" + String(key || "")); },
      deleteMemory: function(key) { return _nativeCacheDeleteFile("__memory__:" + String(key || "")); }
    };
    if (typeof params === "object" && params) {
      params.nativeTool = nativeTool;
      params.java = java;
      params.cache = cache;
    }
    function __wordArray(hex) {
      return {
        hex: hex || "",
        toString: function(encoder) {
          if (!encoder || encoder === CryptoJS.enc.Hex) return this.hex;
          if (encoder === CryptoJS.enc.Utf8) {
            var bytes = [];
            for (var i = 0; i < this.hex.length; i += 2) {
              bytes.push(parseInt(this.hex.substr(i, 2), 16));
            }
            try {
              return decodeURIComponent(bytes.map(function(b) {
                return '%' + ('0' + b.toString(16)).slice(-2);
              }).join(''));
            } catch (_) {
              return "";
            }
          }
          return this.hex;
        }
      };
    }
    function __utf8ToHex(value) {
      var encoded = encodeURIComponent(String(value || ""));
      var hex = "";
      for (var i = 0; i < encoded.length; i++) {
        var ch = encoded.charAt(i);
        if (ch === "%" && i + 2 < encoded.length) {
          hex += encoded.substr(i + 1, 2).toLowerCase();
          i += 2;
        } else {
          hex += ("0" + encoded.charCodeAt(i).toString(16)).slice(-2);
        }
      }
      return hex;
    }
    var CryptoJS = {
      enc: {
        Hex: {
          stringify: function(value) { return value && value.hex ? value.hex : String(value || ""); }
        },
        Utf8: {
          stringify: function(value) { return typeof value === "string" ? value : (value && value.utf8 ? value.utf8 : (value && value.toString ? value.toString() : "")); },
          parse: function(value) { return { utf8: String(value || ""), toString: function() { return this.utf8; } }; }
        }
      },
      MD5: function(value) { return __wordArray(_nativeMD5(String(value || ""))); },
      SHA1: function(value) { return __wordArray(_nativeSHA1(String(value || ""))); },
      SHA256: function(value) { return __wordArray(_nativeSHA256(String(value || ""))); },
      HmacSHA256: function(value, key) { return __wordArray(_nativeHmacSHA256(String(value || ""), String(key || ""))); },
      AES: {
        decrypt: function(cipherText, key, options) {
          var iv = options && options.iv && options.iv.toString ? options.iv.toString(CryptoJS.enc.Utf8) : "";
          var textKey = key && key.toString ? key.toString(CryptoJS.enc.Utf8) : String(key || "");
          var utf8 = _nativeAesDecryptCBC(String(cipherText || ""), textKey, iv);
          return { utf8: utf8, toString: function(encoder) { return encoder === CryptoJS.enc.Hex ? __utf8ToHex(this.utf8) : this.utf8; } };
        },
        encrypt: function(plainText, key, options) {
          var iv = options && options.iv && options.iv.toString ? options.iv.toString(CryptoJS.enc.Utf8) : "";
          var textKey = key && key.toString ? key.toString(CryptoJS.enc.Utf8) : String(key || "");
          var base64 = _nativeAesEncryptCBC(String(plainText || ""), textKey, iv);
          return { toString: function() { return base64; } };
        }
      }
    };
    """
}

private struct JavaHTTPOptions {
    /// Keep binary bridge objects within the source runtime's memory budget.
    private static let maximumBridgeBytes = 8 * 1024 * 1024
    let followRedirects: Bool
    let timeout: TimeInterval?
    let connectTimeout: TimeInterval?
    let readTimeout: TimeInterval?
    let maximumResponseBytes: Int
    let allowTruncation: Bool

    init(_ options: JSValue?) {
        func seconds(_ name: String) -> TimeInterval? {
            guard let value = options?.forProperty(name), value.isNumber,
                  value.toDouble().isFinite, value.toDouble() > 0 else { return nil }
            return min(value.toDouble(), Double(Int32.max)) / 1000
        }

        followRedirects = options?.forProperty("followRedirects")?.toBool() ?? true
        timeout = seconds("timeout")
        connectTimeout = seconds("connectTimeout")
        readTimeout = seconds("readTimeout")
        allowTruncation = options?.forProperty("allowTruncation")?.toBool() ?? false
        let requested = options?.forProperty("maxBodySize")?.toDouble() ?? 0
        maximumResponseBytes = requested.isFinite && requested >= 1
            ? Int(min(requested, Double(Self.maximumBridgeBytes))) : Self.maximumBridgeBytes
    }
}

private struct NativeHTTPResponse: Sendable {
    let body: String
    let headers: [String: String]
    let statusCode: Int?
    let finalURL: String?
    let statusMessage: String?
    let errorMessage: String?
    let callTime: Int?

    init(
        body: String,
        headers: [String: String],
        statusCode: Int?,
        finalURL: String?,
        statusMessage: String? = nil,
        errorMessage: String? = nil,
        callTime: Int? = nil
    ) {
        self.body = body
        self.headers = headers
        self.statusCode = statusCode
        self.finalURL = finalURL
        self.statusMessage = statusMessage
        self.errorMessage = errorMessage
        self.callTime = callTime
    }
}

private final class LockedNativeHTTPBatchResults: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Result<NativeHTTPResponse, Error>?]

    init(count: Int) {
        storage = Array(repeating: nil, count: count)
    }

    func set(_ result: Result<NativeHTTPResponse, Error>, at index: Int) {
        lock.lock()
        storage[index] = result
        lock.unlock()
    }

    func values() throws -> [NativeHTTPResponse] {
        lock.lock()
        let snapshot = storage
        lock.unlock()
        return try snapshot.map { result in
            guard let result else {
                throw ReaderError.networkFailure("ajaxAll request returned no result")
            }
            return try result.get()
        }
    }
}

private final class LegadoHTTPResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var response: LegadoHTTPResponse?
    private var error: Error?

    func set(_ value: LegadoHTTPResponse, error: Error? = nil) {
        lock.lock()
        response = value
        self.error = error
        lock.unlock()
    }

    func snapshot() -> LegadoHTTPResponse? {
        lock.lock()
        let value = response
        lock.unlock()
        return value
    }

    func errorSnapshot() -> Error? {
        lock.lock()
        let value = error
        lock.unlock()
        return value
    }
}

private final class LowLevelHTTPResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var response: HTTPURLResponse?
    private var data = Data()
    private var error: Error?

    func set(response: HTTPURLResponse?, data: Data, error: Error?) {
        lock.lock()
        self.response = response
        self.data = data
        self.error = error
        lock.unlock()
    }

    func snapshot() -> (response: HTTPURLResponse?, data: Data, error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        return (response, data, error)
    }
}

private final class RedirectControlDelegate: NSObject, URLSessionTaskDelegate {
    private let followRedirects: Bool
    private let allowsInsecureSSL: Bool

    init(followRedirects: Bool, allowsInsecureSSL: Bool = false) {
        self.followRedirects = followRedirects
        self.allowsInsecureSSL = allowsInsecureSSL
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(followRedirects ? request : nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard allowsInsecureSSL,
              challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}
