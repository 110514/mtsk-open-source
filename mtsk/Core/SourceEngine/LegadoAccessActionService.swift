//
//  LegadoAccessActionService.swift
//  mtsk
//
//  Created by Codex on 2026/5/8.
//

import Foundation
#if canImport(WebKit)
import WebKit
#endif

/// 书源 loginUi 行声明的 flex 子项样式（对标 Android FlexChildStyle）。
/// 由 LegadoLoginFormLayout 按 flex-wrap 规则用于表单排版。未知字段容忍缺失，保持向前兼容。
struct LegadoLoginUIStyle: Decodable, Hashable, Sendable {
    var layout_flexGrow: Float = 0
    var layout_flexShrink: Float = 1
    var layout_alignSelf: String = "auto"
    var layout_flexBasisPercent: Float = -1
    var layout_wrapBefore: Bool = false

    private enum CodingKeys: String, CodingKey {
        case layout_flexGrow, layout_flexShrink, layout_alignSelf, layout_flexBasisPercent, layout_wrapBefore
    }

    init(
        layout_flexGrow: Float = 0,
        layout_flexShrink: Float = 1,
        layout_alignSelf: String = "auto",
        layout_flexBasisPercent: Float = -1,
        layout_wrapBefore: Bool = false
    ) {
        self.layout_flexGrow = layout_flexGrow
        self.layout_flexShrink = layout_flexShrink
        self.layout_alignSelf = layout_alignSelf
        self.layout_flexBasisPercent = layout_flexBasisPercent
        self.layout_wrapBefore = layout_wrapBefore
    }

    /// 对标 Android `FlexChildStyle`：每个字段都有默认值，缺省的键取默认值
    /// （书源通常只写 flexGrow/flexBasisPercent）。数值与布尔也接受字符串写法，
    /// 与 GSON 读取数字/布尔时的宽松行为一致。合成的 Decodable 会把任何缺键
    /// 当成整个 loginUi 损坏，表单因此整体无法显示。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        layout_flexGrow = try Self.float(container, .layout_flexGrow) ?? layout_flexGrow
        layout_flexShrink = try Self.float(container, .layout_flexShrink) ?? layout_flexShrink
        layout_alignSelf = try container.decodeIfPresent(String.self, forKey: .layout_alignSelf) ?? layout_alignSelf
        layout_flexBasisPercent = try Self.float(container, .layout_flexBasisPercent) ?? layout_flexBasisPercent
        layout_wrapBefore = try Self.bool(container, .layout_wrapBefore) ?? layout_wrapBefore
    }

    private static func float(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> Float? {
        if let text = try? container.decodeIfPresent(String.self, forKey: key) {
            guard let value = Float(text.trimmingCharacters(in: .whitespaces)) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "not a number")
            }
            return value
        }
        return try container.decodeIfPresent(Float.self, forKey: key)
    }

    private static func bool(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> Bool? {
        if let text = try? container.decodeIfPresent(String.self, forKey: key) {
            switch text.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true": return true
            case "false": return false
            default:
                throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "not a boolean")
            }
        }
        return try container.decodeIfPresent(Bool.self, forKey: key)
    }
}

struct LegadoLoginUIRow: Decodable, Hashable, Identifiable, Sendable {
    let name: String
    let type: String
    let action: String?
    let style: LegadoLoginUIStyle?
    /// loginUi 的 `default`：输入框初始值 / 下拉与开关的初始选项（Android 同名字段）。
    let defaultValue: String?
    /// loginUi 的 `chars`：select / toggle 的候选项。
    let chars: [String]

    var id: String {
        "\(name)|\(type)|\(action ?? "")|\(style.map { "\($0.layout_flexGrow),\($0.layout_alignSelf),\($0.layout_wrapBefore)" } ?? "-")"
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case type
        case action
        case style
        case defaultValue = "default"
        case chars
    }

    init(
        name: String = "",
        type: String = "text",
        action: String? = nil,
        style: LegadoLoginUIStyle? = nil,
        defaultValue: String? = nil,
        chars: [String] = []
    ) {
        self.name = name
        self.type = type.isBlank ? "text" : type
        self.action = action
        self.style = style
        self.defaultValue = defaultValue
        self.chars = chars
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        let decodedType = try container.decodeIfPresent(String.self, forKey: .type) ?? "text"
        self.type = decodedType.isBlank ? "text" : decodedType
        self.action = try container.decodeIfPresent(String.self, forKey: .action)
        self.style = try container.decodeIfPresent(LegadoLoginUIStyle.self, forKey: .style)
        self.defaultValue = (try? container.decodeIfPresent(SourceScalar.self, forKey: .defaultValue))
            .flatMap(Self.optionText)
        self.chars = ((try? container.decodeIfPresent([SourceScalar].self, forKey: .chars)) ?? [])
            .compactMap(Self.optionText)
    }

    private static func optionText(_ scalar: SourceScalar) -> String? {
        switch scalar {
        case .string, .int, .double, .bool: return scalar.stringValue
        case .array, .object, .null: return nil
        }
    }

    var isButton: Bool { type.lowercased() == "button" }

    var isSelect: Bool {
        ["select", "toggle"].contains(type.lowercased()) && !chars.isEmpty
    }

    /// 输入类行（非按钮 / 占位说明）才有可编辑的值。
    var isValueRow: Bool {
        let lowered = type.lowercased()
        return lowered != "button" && !name.isEmpty
    }

    /// 从未保存过的字段用 loginUi 的 default 补齐；保存过的值（包括用户特意清空后保存的空值）一律保留。
    static func valuesApplyingDefaults(rows: [LegadoLoginUIRow], stored: [String: String]) -> [String: String] {
        var merged = stored
        for row in rows where row.isValueRow {
            guard merged[row.name] == nil, let fallback = row.defaultValue, !fallback.isEmpty else { continue }
            merged[row.name] = fallback
        }
        return merged
    }
}

struct LegadoPayActionResult: Sendable {
    let requestURL: String
    let method: HTTPMethod
    let finalURL: String?
    let statusCode: Int?
}

/// 退出登录结果：各项清除是否生效及清除的会话 Cookie 数量。
struct LegadoSignOutResult: Sendable {
    let removedLoginInfo: Bool
    let removedLoginHeader: Bool
    let removedSessionCookies: Int
    let removedWebCookies: Int
}

/// 登录状态校验结果
enum LegadoLoginVerificationResult: Equatable, Sendable {
    /// 校验通过（或校验脚本返回成功）
    case verified(message: String?)
    /// 校验未通过（包含具体原因）
    case unverified(reason: String)
    /// 该书源没有专用登录校验器（不是已适配的聚合源），无法向服务器核对
    case notApplicable
}

struct LegadoAccessActionService {
    private struct BookshelfEventTask {
        let id: UUID
        let task: Task<Void, Never>
    }
    @MainActor private static var bookshelfEvents: [String: BookshelfEventTask] = [:]

    private let responseLoader: ResponseLoader
    private let htmlXPathParser: HTMLXPathParser
    private let jsonPathParser: JSONPathParser
    private let javaScriptRuntime: JSRuntime
    private let urlNormalizer: URLNormalizer
    private let cookieManager: CookieManager
    private let environment: AppEnvironment
    /// Wipes one source's WebKit website data and returns how many cookies it
    /// held; `SourceWebsiteDataStoreProvider.clearWebsiteData(for:)` by default.
    private let clearWebsiteData: @Sendable (CookieOwner) async -> Int

    init(
        responseLoader: ResponseLoader,
        htmlXPathParser: HTMLXPathParser,
        jsonPathParser: JSONPathParser,
        javaScriptRuntime: JSRuntime,
        urlNormalizer: URLNormalizer,
        cookieManager: CookieManager = .shared,
        environment: AppEnvironment = .current,
        clearWebsiteData: (@Sendable (CookieOwner) async -> Int)? = nil
    ) {
        self.responseLoader = responseLoader
        self.htmlXPathParser = htmlXPathParser
        self.jsonPathParser = jsonPathParser
        self.javaScriptRuntime = javaScriptRuntime
        self.urlNormalizer = urlNormalizer
        self.cookieManager = cookieManager
        self.environment = environment
        self.clearWebsiteData = clearWebsiteData ?? { await Self.clearSharedWebsiteData(for: $0) }
    }

    private static func clearSharedWebsiteData(for owner: CookieOwner) async -> Int {
#if canImport(WebKit)
        await SourceWebsiteDataStoreProvider.shared.clearWebsiteData(for: owner)
#else
        0
#endif
    }

    /// 表单行解析失败时的显式错误。调用方不得用 try? 吞掉：无 loginUi（空数组）
    /// 与配置损坏必须区分，前者是“无表单入口”，后者要展示给用户修书源。
    enum LegadoLoginUIError: Error, LocalizedError {
        case malformedLoginUI

        var errorDescription: String? {
            "书源 loginUi 解析失败：不是合法的行对象或行数组"
        }
    }

    /// 抛错版行解析：loginUi 缺失返回 []；JSON 损坏则抛出。
    func loadLoginRows(for source: LegadoBookSource) throws -> [LegadoLoginUIRow] {
        guard let raw = source.loginUi?.trimmed, !raw.isEmpty else {
            return []
        }
        guard !LoginUiV2.isV2(raw) else {
            // V2 needs its own state, field keys and action dispatcher. Never downgrade it to V1.
            throw ReaderError.invalidSource("登录 UI V2 请使用动态表单入口")
        }
        let json: String
        if let script = explicitJavaScript(raw) {
            // 动态菜单可调用 loginUrl 中声明的函数，并读取当前登录状态。
            // 不调用 login()；菜单求值与提交登录是两个独立操作。
            let output = try makeAnalyzer().evaluateLegadoJS(
                script: try loginEvaluationScript("\(loginJavaScript(for: source) ?? "")\n\(script)", for: source),
                result: nil,
                params: runtimeParams(source: source, resultURL: source.bookSourceUrl, resultValues: [:]),
                executionContext: .baseSource
            )
            if let text = output as? String {
                json = text
            } else if let text = JSONSafeValue.string(from: output) {
                json = text
            } else {
                throw LegadoLoginUIError.malformedLoginUI
            }
        } else {
            json = raw
        }
        // Gson 宽松模式能读单引号 / 无引号键 / 尾逗号；标准 JSON 解析不了的先规整再试。
        guard let data = LegadoLenientJSON.normalized(json).data(using: .utf8) else {
            throw LegadoLoginUIError.malformedLoginUI
        }
        if let rows = try? JSONDecoder().decode([LegadoLoginUIRow].self, from: data) {
            return rows
        }
        if let row = try? JSONDecoder().decode(LegadoLoginUIRow.self, from: data) {
            return [row]
        }
        throw LegadoLoginUIError.malformedLoginUI
    }

    func loadLoginUiV2(for source: LegadoBookSource, stateJson: String) async throws -> LoginUiV2Render {
        let evaluator = LoginUiV2Evaluator(
            makeAnalyzer: { [self] in makeAnalyzer() }, timeout: environment.javaScriptTimeout
        )
        let json = try await evaluator.evalLoginUiV2(source: source, stateJson: stateJson)
        guard let rows = LoginUiV2.parseRender(json) else { throw LegadoLoginUIError.malformedLoginUI }
        return LoginUiV2Render(rows: rows, storedValues: storedLoginValues(for: source))
    }

    func runLoginActionV2(for source: LegadoBookSource, action: String, stateJson: String, formJson: String) async throws -> LoginUiV2.ActionResult {
        let evaluator = LoginUiV2Evaluator(
            makeAnalyzer: { [self] in makeAnalyzer() }, timeout: environment.javaScriptTimeout
        )
        return LoginUiV2.parseActionResult(try await evaluator.evalLoginActionV2(
            source: source, action: action, stateJson: stateJson, formJson: formJson
        ))
    }

    func saveLoginInfoV2(_ json: String, for source: LegadoBookSource) -> Bool {
        cookieManager.putLoginInfo(for: source.bookSourceUrl, info: json)
    }

    func loginRows(for source: LegadoBookSource) -> [LegadoLoginUIRow] {
        (try? loadLoginRows(for: source)) ?? []
    }

    /// Whether the source exposes an interactive login entry that can be
    /// opened before a search or reading request is blocked.
    func hasLoginEntry(for source: LegadoBookSource) -> Bool {
        if hasLoginUI(for: source) {
            return true
        }
        return (try? buildWebLoginURLRequest(source: source)) != nil
    }

    func storedLoginValues(for source: LegadoBookSource) -> [String: String] {
        cookieManager.getLoginInfoMap(for: source.bookSourceUrl)
    }

    @discardableResult
    func saveLoginValues(_ values: [String: String], for source: LegadoBookSource) -> Bool {
        let normalized = values.reduce(into: [String: String]()) { partial, pair in
            let key = pair.key.trimmed
            guard !key.isEmpty else { return }
            partial[key] = pair.value
        }
        guard !normalized.isEmpty,
              let json = JSONSafeValue.string(from: normalized, options: [.sortedKeys]) else {
            return cookieManager.putLoginInfo(for: source.bookSourceUrl, info: "")
        }
        return cookieManager.putLoginInfo(for: source.bookSourceUrl, info: json)
    }

    @discardableResult
    func removeLoginValues(for source: LegadoBookSource) -> Bool {
        cookieManager.removeLoginInfo(for: source.bookSourceUrl)
    }

    /// 退出登录：一次清除该书源的登录资料、登录 Header、本书源的 WebKit 网站数据
    /// 与本站会话 Cookie。只影响这一个书源：Cookie 分区和 WebKit 存储都按书源隔离，
    /// 同站的其他书源仍保持登录。这是显式的用户操作，不要在后台静默调用。
    ///
    /// - WebKit：清空本书源的整个网站数据存储（Cookie、localStorage、IndexedDB……），
    ///   并且先于原生 Cookie 清，免得并发的页面收回把旧会话再写回刚清空的分区。
    /// - 原生 Cookie：按站点清本书源的分区，范围 = bookSourceUrl 本站（仅合法
    ///   http/https）+ 书源脚本经 `cookie.*` 写过的主机（聚合源常把 token 写到多条
    ///   API 线路），随后撤销这些主机的读回授权。授权跨重启保留，不清掉的话脚本仍能
    ///   读回旧 token。
    func signOut(source: LegadoBookSource) async -> LegadoSignOutResult {
        let removedInfo = cookieManager.removeLoginInfo(for: source.bookSourceUrl)
        let removedHeader = cookieManager.removeLoginHeader(for: source.bookSourceUrl)
        // This source also saves qttoken in its settings JSON. Retain server,
        // media and comment preferences while removing the duplicated key.
        if DahuilangLoginProfile.matches(sourceKey: source.bookSourceUrl),
           let raw = cookieManager.getSourceVariable(for: source.bookSourceUrl) {
            if let data = raw.data(using: .utf8),
               var settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                settings.removeValue(forKey: "qttoken")
                settings.removeValue(forKey: "密钥")
                if let json = JSONSafeValue.string(from: settings) {
                    cookieManager.putSourceVariable(for: source.bookSourceUrl, value: json)
                }
            } else {
                cookieManager.putSourceVariable(for: source.bookSourceUrl, value: nil)
            }
        }
        var siteURLs: [URL] = []
        if let siteURL = Self.siteRootURL(for: source.bookSourceUrl) {
            siteURLs.append(siteURL)
        }
        for host in cookieManager.cookieHosts(writtenBy: source.bookSourceUrl) {
            guard !siteURLs.contains(where: { $0.host?.lowercased() == host }),
                  let hostURL = URL(string: "https://\(host)/") else {
                continue
            }
            siteURLs.append(hostURL)
        }
        let removedWeb = await clearWebsiteData(CookieOwner(sourceKey: source.bookSourceUrl))
        var removedSession = 0
        let jar = cookieManager.jar(forSourceKey: source.bookSourceUrl)
        for siteURL in siteURLs {
            let before = jar.httpCookies(for: siteURL).count
            jar.removeCookie(for: siteURL.absoluteString)
            removedSession += max(before - jar.httpCookies(for: siteURL).count, 0)
        }
        cookieManager.removeCookieHosts(writtenBy: source.bookSourceUrl)
        return LegadoSignOutResult(
            removedLoginInfo: removedInfo,
            removedLoginHeader: removedHeader,
            removedSessionCookies: removedSession,
            removedWebCookies: removedWeb
        )
    }

    /// Saved form fields alone do not establish a session. This only gates a
    /// subsequent server check; it must never be used as proof of login.
    func hasStoredLoginCredential(for source: LegadoBookSource) -> Bool {
        if !cookieManager.getLoginHeader(for: source.bookSourceUrl).trimmed.isEmpty { return true }
        var hosts = cookieManager.cookieHosts(writtenBy: source.bookSourceUrl)
        if let host = Self.siteRootURL(for: source.bookSourceUrl)?.host { hosts.append(host) }
        if let loginHost = Self.loginEntryHost(for: source) { hosts.append(loginHost) }
        let jar = cookieManager.jar(forSourceKey: source.bookSourceUrl)
        return Set(hosts.map { $0.lowercased() }).contains { host in
            guard let url = URL(string: "https://\(host)/") else { return false }
            return !jar.httpCookies(for: url).isEmpty
        }
    }

    func performLogin(source: LegadoBookSource, values: [String: String]) throws {
        guard !source.isLoginUiV2() else { throw ReaderError.invalidSource("登录 UI V2 需要通过表单动作登录") }
        let isQingtian = QingtianLoginProfile.matches(source: source)
        if isQingtian || ShushanLoginProfile.matches(sourceKey: source.bookSourceUrl)
            || DahuilangLoginProfile.matches(sourceKey: source.bookSourceUrl) {
            guard values["邮箱"]?.trimmed.isEmpty == false,
                  values["密码"]?.trimmed.isEmpty == false else {
                throw ReaderError.invalidSource("请先填写邮箱和密码")
            }
        }
        // 通常 login() 从已保存的表单取值。晴天的显式提交直接读 result，
        // 待凭证写入成功再保存表单，避免失败的切换覆盖原账号。
        guard isQingtian || saveLoginValues(values, for: source) else {
            throw ReaderError.storageFailure("登录资料保存失败，已停止登录，未执行登录脚本")
        }
        guard let loginScript = loginJavaScript(for: source), !loginScript.isEmpty else {
            if let loginURL = source.loginUrl?.trimmed, !loginURL.isEmpty {
                throw ReaderError.invalidSource("该书源使用网页登录，请切换到网页登录")
            }
            throw ReaderError.invalidSource("该书源没有提供登录脚本")
        }
        let loginInvocation: String
        if ShushanLoginProfile.matches(sourceKey: source.bookSourceUrl) {
            // Its login() swallows errors. Require this submission to persist
            // a key so a previously valid account cannot mask a failed login.
            loginInvocation = """
            var __shushanHeaderSaved = false;
            var __shushanSaveHeader = source.putLoginHeader;
            source.putLoginHeader = function(value) {
                var saved = __shushanSaveHeader.call(source, value);
                if (saved === true && String(value || '').trim()) __shushanHeaderSaved = true;
                return saved;
            };
            try {
                login.apply(this);
                if (!__shushanHeaderSaved) throw new Error("未保存新的书山登录凭证，请检查账号密码或服务器连接");
            } finally {
                source.putLoginHeader = __shushanSaveHeader;
            }
            """
        } else if DahuilangLoginProfile.matches(sourceKey: source.bookSourceUrl) {
            loginInvocation = dahuilangLoginInvocation
        } else if isQingtian {
            loginInvocation = """
            (function () {
                var saveCookie = cookie.setCookie;
                var log = java.log;
                var issuedToken = '';
                cookie.setCookie = function (url, value) {
                    var saved = saveCookie.call(cookie, url, value);
                    var match = /(?:^|;\\s*)qttoken=([^;\\s]+)/.exec(String(value || ''));
                    if (saved === true && match) issuedToken = match[1];
                    return saved;
                };
                // 原版在 request() 中打印请求参数，登录期间屏蔽这条源脚本日志。
                java.log = function () {};
                try {
                    if (login.call(this, true) !== true) throw new Error("晴天登录失败，请检查邮箱、密码和线路");
                    if (!issuedToken || getToken() !== issuedToken) {
                        throw new Error("未保存本次晴天登录凭证，请更新书源或退出旧账号后重试");
                    }
                } finally {
                    cookie.setCookie = saveCookie;
                    java.log = log;
                }
            }).call(this);
            """
        } else {
            loginInvocation = "login.apply(this);"
        }
        let script = """
        \(loginScript)
        if (typeof login === "function") {
          \(loginInvocation)
        } else {
          throw "Function login not implements!!!";
        }
        """
        _ = try makeAnalyzer().evaluateLegadoJS(
            script: try loginEvaluationScript(script, for: source),
            result: values,
            params: runtimeParams(source: source, resultURL: source.bookSourceUrl, resultValues: values),
            executionContext: .baseSource
        )
        if isQingtian, !saveLoginValues(values, for: source) {
            throw ReaderError.storageFailure("晴天已返回凭证，但登录资料保存失败")
        }
    }

    func performLoginButtonAction(
        source: LegadoBookSource,
        row: LegadoLoginUIRow,
        values: [String: String]
    ) throws -> URL? {
        guard !source.isLoginUiV2() else { throw ReaderError.invalidSource("登录 UI V2 需要通过表单动作执行") }
        guard let action = row.action?.trimmed, !action.isEmpty else {
            return nil
        }
        if let url = absoluteURLIfPossible(action) {
            return url
        }
        let loginScript = loginJavaScript(for: source) ?? ""
        if isLoginSubmission(row: row, source: source) {
            try performLogin(source: source, values: values)
            return nil
        }
        let script = """
        \(loginScript)
        \(action)
        """
        let output = try makeAnalyzer().evaluateLegadoJS(
            script: try loginEvaluationScript(script, for: source),
            result: values,
            params: runtimeParams(source: source, resultURL: source.bookSourceUrl, resultValues: values),
            executionContext: .baseSource
        )
        guard let text = stringValue(output)?.trimmed, !text.isEmpty else {
            return nil
        }
        return absoluteURLIfPossible(text)
    }

    /// Only these known sources' explicit account submission enters the login
    /// submit/resume flow. Registration/settings buttons keep their
    /// source-defined actions and do not implicitly submit account fields.
    func isLoginSubmission(row: LegadoLoginUIRow, source: LegadoBookSource) -> Bool {
        guard DahuilangLoginProfile.matches(sourceKey: source.bookSourceUrl)
                || ShushanLoginProfile.matches(sourceKey: source.bookSourceUrl)
                || QingtianLoginProfile.matches(source: source) else { return false }
        let action = (row.action ?? "").filter { !$0.isWhitespace }
            .trimmingCharacters(in: CharacterSet(charactersIn: ";"))
        return action == "login(true)"
    }

    /// 校验书源登录状态，只供登录状态标签使用，不卡登录页关闭。
    /// 只有已适配的聚合源有专用校验器（向源自己的账号接口查询）；其余书源一律
    /// `.notApplicable`。不能拿 loginCheckJs 去请求 bookSourceUrl 来“探测”：
    /// Android 只在 WebBook 的搜索/发现/详情/目录/正文请求里把它当响应变换执行
    /// （WebBook.kt:71/121/178/254/339），它可能调用 source.login() 等副作用；
    /// 聚合源的 bookSourceUrl 也常常不是 http(s) 网址（如 moyue://rapid）。
    func verifyLoginStatus(source: LegadoBookSource) async -> LegadoLoginVerificationResult {
        if ShushanLoginProfile.matches(sourceKey: source.bookSourceUrl) {
            return await verifyShushanLogin(source: source)
        }
        if DahuilangLoginProfile.matches(sourceKey: source.bookSourceUrl) {
            return await verifyDahuilangLogin(source: source)
        }
        if YujianLoginProfile.matches(sourceKey: source.bookSourceUrl) {
            return await verifyYujianLogin(source: source)
        }
        if QingtianLoginProfile.matches(source: source) {
            return await verifyQingtianLogin(source: source)
        }
        return .notApplicable
    }

    /// Explicit submissions must attempt the entered account. The source's
    /// login(true) otherwise short-circuits on an older qttoken, and catches
    /// network/account failures. Observe fresh Cookie persistence without
    /// changing the source's native bridges or exposing the token in errors.
    private var dahuilangLoginInvocation: String {
        """
        // 正式版不读写明文 HTTP 站点的 Cookie：若已选中的是 HTTP 服务器，登录凭证存不下来，
        // 验证必然失败。这里先改用源自带的第一个 HTTPS 线路（账号体系相同）。
        if (\(environment.buildFlavor == .capability ? "false" : "true")) {
            var __dahuilangCurrent = String(getArgument('server') || '');
            if (__dahuilangCurrent.indexOf('http://') === 0) {
                var __dahuilangSecure = host.filter(function(item) { return String(item).indexOf('https://') === 0; })[0];
                if (__dahuilangSecure) setArgument('server', __dahuilangSecure);
            }
        }
        var __dahuilangCookieSaved = false;
        var __dahuilangSaveCookie = cookie.setCookie;
        if (!String(result['邮箱'] || '').trim() || !String(result['密码'] || '').trim()) throw new Error("请先填写邮箱和密码");
        var __dahuilangPreviousServer = getArgument('server') || host[0];
        var __dahuilangServer = String(result['自定义服务器(可不填)'] || '').trim();
        if (__dahuilangServer.indexOf('https://') !== 0 && __dahuilangServer.indexOf('http://') !== 0) __dahuilangServer = getArgument('server') || host[0];
        cookie.removeCookie(__dahuilangServer);
        if (__dahuilangPreviousServer !== __dahuilangServer) cookie.removeCookie(__dahuilangPreviousServer);
        for (var __dahuilangHostIndex = 0; __dahuilangHostIndex < host.length; __dahuilangHostIndex++) cookie.removeCookie(host[__dahuilangHostIndex]);
        cookie.setCookie = function(url, value) {
            var saved = __dahuilangSaveCookie.call(cookie, url, value);
            if (saved === true && /(?:^|;\\s*)qttoken=[^;\\s]+/.test(String(value || ''))) __dahuilangCookieSaved = true;
            return saved;
        };
        try {
            login.call(this, true);
            if (!__dahuilangCookieSaved) throw new Error("未保存新的大灰狼登录凭证，请检查账号密码或服务器连接");
        } finally {
            cookie.setCookie = __dahuilangSaveCookie;
        }
        """
    }

    /// This source has no loginCheckJs. Its own checkStatus() accepts a
    /// /user_api response containing an id; a completed login script or a
    /// local cookie alone cannot prove that the server authenticated it.
    private func verifyDahuilangLogin(source: LegadoBookSource) async -> LegadoLoginVerificationResult {
        do {
            let request = try await Task.detached(priority: .userInitiated) {
                let builder = LegadoRequestBuilder(
                    javaScriptRuntime: javaScriptRuntime,
                    urlNormalizer: urlNormalizer,
                    analyzer: makeAnalyzer(),
                    cookieManager: cookieManager
                )
                return try builder.build(
                    ruleURL: """
                    <js>
                    var server = getArguments(source.getVariable(), 'server') || host[0];
                    if (!cookie.getKey(server, 'qttoken')) throw new Error("请先登录大灰狼账号");
                    server.replace(/\\/+$/, '') + '/user_api,' + JSON.stringify({
                        method: 'POST', headers: {Cookie: cookie.getCookie(server)}
                    });
                    </js>
                    """,
                    source: source,
                    baseURL: source.bookSourceUrl,
                    params: runtimeParams(source: source, resultURL: source.bookSourceUrl, resultValues: [:]),
                    resultURL: source.bookSourceUrl
                )
            }.value
            guard let url = URL(string: request.url), url.path == "/user_api",
                  SourceCookiePolicy.allowsAccess(
                    to: url, sourceKey: source.bookSourceUrl,
                    allowsInsecureHTTP: environment.buildFlavor == .capability,
                    cookieManager: cookieManager
                  ) else {
                return .unverified(reason: "当前大灰狼服务器未获会话授权，请使用 HTTPS 服务器重新登录")
            }
            let response = try await responseLoader.load(request)
            guard response.statusCode.map({ (200..<300).contains($0) }) ?? false,
                  let text = response.text, let data = text.data(using: .utf8),
                  let user = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = user["id"], !(id is NSNull),
                  !String(describing: id).trimmed.isEmpty else {
                return .unverified(reason: "大灰狼登录状态无效，请检查账号密码并重新登录")
            }
            let banned = String(describing: user["is_banned"] ?? "").lowercased()
            if ["true", "1"].contains(banned) {
                return .unverified(reason: "大灰狼账号已被限制，请在用户后台查看账号状态")
            }
            return .verified(message: "大灰狼账号认证通过")
        } catch {
            // 异常文本来自脚本抛出的错误或网络层，不含凭证；带上简要原因，别再只给一句笼统的话。
            let brief = String(error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            let detail = brief.isEmpty ? "" : "（\(brief)）"
            return .unverified(reason: "大灰狼账号验证失败\(detail)，请确认已登录并检查服务器连接")
        }
    }

    /// The legacy source checks its account key with /login. The v6 app token
    /// is accepted by /api/search and is separate from the website session.
    private func verifyShushanLogin(source: LegadoBookSource) async -> LegadoLoginVerificationResult {
        let isV6 = ShushanLoginProfile.isV6(source)
        let probe = if isV6 {
            """
            <js>
            if (!getToken.call(this).b64) throw new Error("请先登录书山账号");
            getHost.call(this) + '/api/search?keyword=mtsk-session-check&page=1&tab=novel,' + JSON.stringify({
                headers: buildHeaders.call(this)
            });
            </js>
            """
        } else {
            """
            <js>
            var accountKey = getSecretKey.call(this);
            if (!accountKey) throw new Error("请先登录书山账号");
            getServerHost.call(this) + '/login,' + JSON.stringify({
                method: 'POST',
                headers: {'Content-Type': 'application/json'},
                body: JSON.stringify({key: accountKey, timestamp: Math.floor(Date.now() / 1000)})
            });
            </js>
            """
        }
        do {
            let request = try await Task.detached(priority: .userInitiated) {
                let analyzer = makeAnalyzer()
                let builder = LegadoRequestBuilder(
                    javaScriptRuntime: javaScriptRuntime,
                    urlNormalizer: urlNormalizer,
                    analyzer: analyzer,
                    cookieManager: cookieManager
                )
                return try builder.build(
                    ruleURL: probe,
                    source: source,
                    baseURL: source.bookSourceUrl,
                    params: runtimeParams(source: source, resultURL: source.bookSourceUrl, resultValues: [:]),
                    resultURL: source.bookSourceUrl
                )
            }.value
            guard let url = URL(string: request.url),
                  ShushanLoginProfile.allowsCredentialAccess(to: url, sourceKey: source.bookSourceUrl),
                  url.path == (isV6 ? "/api/search" : "/login"),
                  url.scheme == "https" || environment.buildFlavor == .capability else {
                return .unverified(reason: "当前书山服务器不支持安全认证，请切换 HTTPS 服务器")
            }
            if isV6, !request.headers.contains(where: { name, value in
                name.lowercased() == "x-novel-deviceid" && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) {
                return .unverified(reason: "暂时无法读取本机的书山设备标识，请解锁设备后重试")
            }
            let response = try await responseLoader.load(request)
            let envelope = response.text.flatMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
            }
            let successfulHTTP = response.statusCode.map { (200..<300).contains($0) } ?? false
            let code = String(describing: envelope?["code"] ?? "")
            if isV6, (!successfulHTTP || code != "0"),
               let message = envelope?["message"] as? String, message.contains("设备"),
               ["上限", "超出", "超过", "已满", "超限", "数量限制"].contains(where: message.contains) {
                return .unverified(reason: "书山提示账号已达设备上限，请到书山用户中心核对已绑定的设备")
            }
            if [401, 403].contains(response.statusCode ?? 0) {
                return .unverified(reason: "书山登录凭证失效，请重新登录")
            }
            // 服务器故障时会返回 HTML / PHP 报错页而不是 JSON：按“服务器返回异常”提示，
            // 别落到笼统的“验证失败”，让用户知道该去换服务器而不是重输账号。
            guard successfulHTTP, let envelope else {
                return .unverified(reason: "当前书山服务器返回了异常内容（可能服务器故障），请在登录页点“服务器切换”换一个服务器后重试")
            }
            if isV6 {
                return code == "0"
                    ? .verified(message: "书山账号认证通过")
                    : .unverified(reason: "书山账号验证未通过，请重新登录或更换服务器")
            }
            let user = (envelope["data"] as? [String: Any])?["user"] as? [String: Any]
            guard code == "200", let user, !user.isEmpty else {
                return .unverified(reason: "书山登录状态无效，请检查账号密码并重新登录")
            }
            if user["status"] as? String == "封禁" {
                return .unverified(reason: "书山账号已被限制，请在用户中心查看账号状态")
            }
            return .verified(message: "书山账号认证通过")
        } catch {
            // Never surface the request body, which contains the encoded key.
            return .unverified(reason: "书山账号验证失败，请确认已登录并检查服务器连接")
        }
    }

    /// 晴天系源没有 loginCheckJs：用源自己的 `request('/user_api', 'POST', {}, false)`
    /// 只拼请求（不发送），再由我们按安全策略发出；返回用户 id 才算登录有效（与它的「检测登录」一致）。
    func buildQingtianVerificationRequest(source: LegadoBookSource) throws -> RequestDescriptor {
        let builder = LegadoRequestBuilder(
            javaScriptRuntime: javaScriptRuntime,
            urlNormalizer: urlNormalizer,
            analyzer: makeAnalyzer(),
            cookieManager: cookieManager
        )
        return try builder.build(
            ruleURL: """
            <js>
            var qtTokenValue = String(getToken() || "");
            if (qtTokenValue.length < 10) throw new Error("尚未登录");
            request('/user_api', 'POST', {}, false);
            </js>
            """,
            source: source,
            baseURL: source.bookSourceUrl,
            params: runtimeParams(source: source, resultURL: source.bookSourceUrl, resultValues: [:]),
            resultURL: source.bookSourceUrl
        )
    }

    private func verifyQingtianLogin(source: LegadoBookSource) async -> LegadoLoginVerificationResult {
        let request: RequestDescriptor
        do {
            request = try await Task.detached(priority: .userInitiated) {
                try buildQingtianVerificationRequest(source: source)
            }.value
        } catch {
            return .unverified(reason: "尚未检测到登录凭证，请在登录页登录账号")
        }
        guard let url = URL(string: request.url), url.path == "/user_api" else {
            return .unverified(reason: "账号接口地址异常，请切换线路或更新书源")
        }
        guard SourceCookiePolicy.allowsAccess(
            to: url, sourceKey: source.bookSourceUrl,
            allowsInsecureHTTP: environment.buildFlavor == .capability,
            cookieManager: cookieManager
        ) else {
            return .unverified(reason: "当前线路未获会话授权，请换用 HTTPS 线路后重新登录")
        }
        do {
            let response = try await responseLoader.load(request)
            guard response.statusCode.map({ (200..<300).contains($0) }) ?? false,
                  let text = response.text, let data = text.data(using: .utf8),
                  let user = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let id = user["id"], !(id is NSNull), !String(describing: id).trimmed.isEmpty else {
                return .unverified(reason: "登录状态无效或服务器返回异常，请切换线路或重新登录")
            }
            let banned = String(describing: user["is_banned"] ?? "").lowercased()
            if ["true", "1"].contains(banned) {
                return .unverified(reason: "账号已被限制，请在用户后台查看账号状态")
            }
            return .verified(message: "账号认证通过")
        } catch {
            return .unverified(reason: "账号验证失败，请确认已登录并检查线路连接")
        }
    }

    /// 含遇见没有 loginCheckJs：用源自己保存的 reader token 请求它自己的 `/reader/me`
    /// （与它「同步登录状态」按钮一致），返回了用户名才算登录有效。
    func buildYujianVerificationRequest(source: LegadoBookSource) throws -> RequestDescriptor {
        let analyzer = makeAnalyzer()
        let builder = LegadoRequestBuilder(
            javaScriptRuntime: javaScriptRuntime,
            urlNormalizer: urlNormalizer,
            analyzer: analyzer,
            cookieManager: cookieManager
        )
        // YuJianLoginState 声明在 loginUrl 脚本里（jsLib 里只有 YuJianState），所以要带上登录脚本。
        let loginScript = loginJavaScript(for: source) ?? ""
        return try builder.build(
            ruleURL: """
            <js>
            \(loginScript)
            var yjState = YuJianLoginState();
            var yjToken = String((yjState && yjState.readerToken) || "");
            if (!yjToken) throw new Error("尚未登录含遇见账号");
            YuJianApiUrl('/reader/me') + ',' + JSON.stringify(YuJianRequestOptions(null, yjToken));
            </js>
            """,
            source: source,
            baseURL: source.bookSourceUrl,
            params: runtimeParams(source: source, resultURL: source.bookSourceUrl, resultValues: [:]),
            resultURL: source.bookSourceUrl
        )
    }

    private func verifyYujianLogin(source: LegadoBookSource) async -> LegadoLoginVerificationResult {
        let request: RequestDescriptor
        do {
            request = try await Task.detached(priority: .userInitiated) {
                try buildYujianVerificationRequest(source: source)
            }.value
        } catch {
            return .unverified(reason: "尚未检测到含遇见登录凭证，请在登录页「开启网页登录」后点「同步登录状态」")
        }
        guard let url = URL(string: request.url) else {
            return .unverified(reason: "含遇见账号接口地址无效，请更新书源")
        }
        // 含遇见的账号接口是明文 HTTP：公开构建不向 HTTP 发送凭据（见 SourceCredentialPolicy）。
        guard url.scheme == "https" || environment.buildFlavor == .capability else {
            return .unverified(reason: "含遇见的账号服务器只提供 HTTP，当前构建不向 HTTP 服务器发送登录凭据，无法校验登录状态")
        }
        do {
            let response = try await responseLoader.load(request)
            guard response.statusCode.map({ (200..<300).contains($0) }) ?? false,
                  let text = response.text, let data = text.data(using: .utf8),
                  let me = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return .unverified(reason: "含遇见账号接口返回异常，请检查服务器或重新登录")
            }
            let username = String(describing: me["username"] ?? "").trimmed
            guard !username.isEmpty, username != "<null>" else {
                return .unverified(reason: "含遇见登录凭证已失效，请重新登录")
            }
            return .verified(message: "含遇见账号 \(username) 认证通过")
        } catch {
            return .unverified(reason: "含遇见账号验证失败，请确认已登录并检查服务器连接")
        }
    }

    func buildLoginRequest(source: LegadoBookSource) throws -> RequestDescriptor? {
        guard let loginURL = source.loginUrl?.trimmed, !loginURL.isEmpty else {
            return nil
        }
        guard loginJavaScript(for: source) == nil else {
            return nil
        }
        guard let loginDescriptor = XBSLoginDescriptor.parse(loginURL) else {
            return nil
        }
        let resolutionBaseURL = Self.loginResolutionBaseURL(for: source.bookSourceUrl)
        let analyzer = makeAnalyzer()
        let requestBuilder = LegadoRequestBuilder(
            javaScriptRuntime: javaScriptRuntime,
            urlNormalizer: urlNormalizer,
            analyzer: analyzer,
            cookieManager: cookieManager
        )
        let descriptor = try requestBuilder.build(
            ruleURL: loginDescriptor.url,
            context: actionContext(
                actionID: "login",
                source: source,
                baseURL: resolutionBaseURL,
                resultURL: loginDescriptor.url,
                book: ["bookUrl": resolutionBaseURL],
                chapter: [:],
                extras: ["src": resolutionBaseURL]
            )
        )
        return descriptor.mergingHeaders(loginDescriptor.httpHeaders)
    }

    /// mainJs is a complete program. Keep it out of the rule engine's
    /// line-based completion rewrite, as JSSourceEngine does for book actions.
    /// Direct eval retains strict directives and the action's completion value;
    /// sourceApi remains the runtime entity when legacy config shadows source.
    /// Declarative login scripts keep their existing evaluation path.
    private static let resultMapHelpersPrelude = """
    ;(function(r){if(!r||typeof r!=="object"||Array.isArray(r))return;var d=function(k,fn){if(typeof r[k]!=="function"&&!Object.prototype.hasOwnProperty.call(r,k)){Object.defineProperty(r,k,{value:fn,enumerable:false,configurable:true,writable:true});}};d("get",function(k){var s=String(k==null?"":k);return Object.prototype.hasOwnProperty.call(r,s)?r[s]:null;});d("getOrDefault",function(k,f){var s=String(k==null?"":k);return Object.prototype.hasOwnProperty.call(r,s)?r[s]:f;});d("containsKey",function(k){var s=String(k==null?"":k);return Object.prototype.hasOwnProperty.call(r,s);});d("size",function(){return Object.keys(r).length;});d("isEmpty",function(){return Object.keys(r).length===0;});d("keySet",function(){return Object.keys(r);});})(typeof result==="object"?result:null);
    """

    private static func insertingResultMapHelpers(into script: String) -> String {
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\"use strict\"") || trimmed.hasPrefix("'use strict'") {
            return "\"use strict\";\n\(resultMapHelpersPrelude)\n\(script)"
        }
        return "\(resultMapHelpersPrelude)\n\(script)"
    }

    private func loginEvaluationScript(_ script: String, for source: LegadoBookSource) throws -> String {
        guard source.isJsSource else {
            return Self.insertingResultMapHelpers(into: script)
        }
        let program = JSRuntime.legadoConstAdaptedScript(script)
        return """
        (function (sourceApi) {
        \(Self.resultMapHelpersPrelude)
        return eval(\(try JSSourceEngine.jsonLiteral(program)));
        }).call(this, source)
        """
    }

    /// Android Legado treats loginUrl as either a URL or the JavaScript body
    /// that declares `login()`. loginCheckJs is deliberately excluded here:
    /// it runs after ordinary requests and only decides whether a response
    /// still requires authentication.
    private func loginJavaScript(for source: LegadoBookSource) -> String? {
        // Android `BookSource.getLoginJs()`：JS 源的登录脚本就是整份 mainJs，`login()` 是其中的函数。
        // 仍要有登录界面（config.loginUi 的表单）才算脚本登录入口。
        if source.isJsSource, hasLoginUI(for: source) {
            return source.mainJs
        }
        // Android selects the script-based dialog from loginUi. In that mode
        // loginUrl is the JavaScript body even when it is not prefixed with
        // @js: or <js>; the same field is a URL only for the WebView login
        // path, where loginUi is absent.
        guard hasLoginUI(for: source) else {
            return nil
        }
        guard let raw = source.loginUrl?.trimmed, !raw.isEmpty else {
            return nil
        }
        return explicitJavaScript(raw) ?? raw
    }

    private func hasLoginUI(for source: LegadoBookSource) -> Bool {
        guard let raw = source.loginUi?.trimmed, !raw.isEmpty else { return false }
        if LoginUiV2.isV2(raw) { return true }
        // 判断入口时不执行动态菜单，避免在主线程求值及递归加载 loginUrl。
        if explicitJavaScript(raw) != nil { return true }
        return !loginRows(for: source).isEmpty
    }

    private func explicitJavaScript(_ raw: String) -> String? {
        let lowered = raw.lowercased()
        if lowered.hasPrefix("@js:") {
            return String(raw.dropFirst(4)).trimmed
        }
        if lowered.hasPrefix("<js>"),
           let closeRange = raw.range(of: "</js>", options: .caseInsensitive) {
            return String(raw[raw.index(raw.startIndex, offsetBy: 4)..<closeRange.lowerBound]).trimmed
        }
        if lowered.hasPrefix("<js>"), let closeRange = raw.range(of: "<", range: raw.index(raw.startIndex, offsetBy: 4)..<raw.endIndex) {
            return String(raw[raw.index(raw.startIndex, offsetBy: 4)..<closeRange.lowerBound]).trimmed
        }
        return nil
    }

    /// Explicit website visit for sources without a login rule. Start at the declared
    /// site's origin, without request options, credentials or a source-key query string.
    static func manualSiteLoginRequest(for source: LegadoBookSource) -> URLRequest? {
        guard source.loginUrl?.trimmed.isEmpty != false, source.loginUi?.trimmed.isEmpty != false,
              !source.isJsSource, let site = siteRootURL(for: source.bookSourceUrl),
              var origin = URLComponents(url: site, resolvingAgainstBaseURL: false),
              origin.user == nil, origin.password == nil else { return nil }
        origin.path = "/"
        origin.query = nil
        origin.fragment = nil
        return origin.url.map { URLRequest(url: $0) }
    }

    func buildWebLoginURLRequest(source: LegadoBookSource) throws -> URLRequest? {
        guard let descriptor = try buildLoginRequest(source: source) else {
            return nil
        }
        return try urlRequest(from: descriptor)
    }

    /// 只收纳与当前页面同站的 Cookie，不以“无匹配就全量导入”扩大收集范围。
    /// 已过期的 Cookie 不导入（读取侧同样按过期时间过滤，双层保证）。
    /// - Returns: 实际存入的同站 Cookie 数量（0 表示未采集到本站会话）。
    @discardableResult
    func storeWebLoginCookies(_ cookies: [HTTPCookie], pageURL: URL, sourceKey: String? = nil) -> Int {
        storeWebLoginCookies(cookies, candidateURLs: [pageURL], sourceKey: sourceKey)
    }

    /// 按一组候选站点 URL（如最终停留页、初始登录页、源站根地址）收纳未过期同站 Cookie，
    /// 避免登录跳转到子域或主站后漏收仅绑定在源站域名上的会话 Cookie。
    @discardableResult
    func storeWebLoginCookies(_ cookies: [HTTPCookie], candidateURLs: [URL], sourceKey: String? = nil) -> Int {
        let now = Date()
        let validURLs = Self.deduplicatedHTTPURLs(candidateURLs)
        guard !validURLs.isEmpty else { return 0 }
        let liveCookies = cookies.filter { cookie in
            guard let expiry = cookie.expiresDate else { return true }
            return expiry > now
        }
        guard !liveCookies.isEmpty else { return 0 }

        let jar = cookieManager.jar(forSourceKey: sourceKey)
        var storedKeys: Set<String> = []
        for url in validURLs {
            let matching = matchingCookies(liveCookies, for: url)
            guard !matching.isEmpty else { continue }
            jar.storeCookies(matching, for: url)
            if let sourceKey, let host = url.host {
                cookieManager.recordCookieHost(host, writtenBy: sourceKey)
            }
            for cookie in matching {
                storedKeys.insert("\(cookie.name)\u{0}\(cookie.domain)\u{0}\(cookie.path)")
            }
        }
        return storedKeys.count
    }

    func payActionRequest(
        source normalizedSource: NormalizedBookSource,
        chapterURL: String,
        chapterTitle: String?,
        nextChapterURL: String?
    ) throws -> RequestDescriptor {
        let source = LegadoExecutionSourceFactory.makeForAuthentication(from: normalizedSource)
        guard let payAction = source.ruleContent?.payAction?.trimmed, !payAction.isEmpty else {
            throw ReaderError.invalidSource("当前书源没有提供 payAction")
        }
        let analyzer = makeAnalyzer()
        let requestBuilder = LegadoRequestBuilder(
            javaScriptRuntime: javaScriptRuntime,
            urlNormalizer: urlNormalizer,
            analyzer: analyzer,
            cookieManager: cookieManager
        )
        return try requestBuilder.build(
            ruleURL: payAction,
            context: actionContext(
                actionID: "payAction",
                source: source,
                baseURL: chapterURL,
                resultURL: chapterURL,
                book: ["bookUrl": chapterURL],
                chapter: chapterParams(url: chapterURL, title: chapterTitle, nextChapterURL: nextChapterURL),
                extras: ["src": chapterURL]
            )
        )
    }

    func performPayAction(
        source: NormalizedBookSource,
        chapterURL: String,
        chapterTitle: String?,
        nextChapterURL: String?
    ) async throws -> LegadoPayActionResult {
        let request = try payActionRequest(
            source: source,
            chapterURL: chapterURL,
            chapterTitle: chapterTitle,
            nextChapterURL: nextChapterURL
        )
        let response = try await responseLoader.load(request)
        return LegadoPayActionResult(
            requestURL: request.url,
            method: request.method,
            finalURL: response.finalURL,
            statusCode: response.statusCode
        )
    }

    /// 通过 JS 引擎执行 payAction 脚本（对标 Android AnalyzeRule.evalJS）
    ///
    /// Android 完整流程:
    /// ```
    /// ReadMenu.payAction()
    ///   → alert("pay?") 确认对话框
    ///     → AnalyzeRule.evalJS(payAction)  // 在 Rhino JS 运行时中执行
    ///       → 脚本可调用 startBrowserAwait / getVerificationCode 等 API
    ///       → 返回值分支:
    ///         isAbsUrl() → 启动 WebViewActivity 打开支付网页
    ///         isTrue()   → 自动重试章节 (delContent + loadChapterList)
    /// ```
    ///
    /// - Returns: JS 执行结果字符串。调用方根据结果判断：
    ///   - 绝对 URL → 需要弹出内置浏览器让用户完成支付
    ///   - truthy → 购买已完成，自动刷新章节
    func evaluatePayActionViaJS(
        source normalizedSource: NormalizedBookSource,
        chapterURL: String,
        chapterTitle: String?,
        nextChapterURL: String?
    ) throws -> PayActionEvalResult {
        let source = LegadoExecutionSourceFactory.makeForAuthentication(from: normalizedSource)
        guard let payAction = source.ruleContent?.payAction?.trimmed, !payAction.isEmpty else {
            throw ReaderError.invalidSource("当前书源没有提供 payAction")
        }
        let analyzer = makeAnalyzer()
        _ = actionContext(
            actionID: "payAction",
            source: source,
            baseURL: chapterURL,
            resultURL: chapterURL,
            book: ["bookUrl": chapterURL],
            chapter: chapterParams(url: chapterURL, title: chapterTitle, nextChapterURL: nextChapterURL),
            extras: ["src": chapterURL]
        )
        let result = try analyzer.evaluateLegadoJS(
            script: payAction,
            result: nil,
            params: runtimeParams(source: source, resultURL: chapterURL, resultValues: [:])
        )
        let resultString = stringValue(result) ?? ""
        return PayActionEvalResult(rawResult: resultString, rawValue: result)
    }

    /// payAction JS 执行结果 —— 对标 Android evalJS 返回值的分支判断
    struct PayActionEvalResult {
        let rawResult: String
        let rawValue: Any?

        /// 是否为绝对 URL（对标 Android String.isAbsUrl）
        var isAbsUrl: Bool {
            guard !rawResult.isEmpty else { return false }
            return rawResult.hasPrefix("http://") || rawResult.hasPrefix("https://")
        }

        /// 是否为 truthy 值（对标 Android String.isTrue）
        var isTrue: Bool {
            if rawResult.isEmpty || rawResult == "null" { return false }
            let normalized = rawResult.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !["false", "no", "not", "0"].contains(normalized)
        }

        /// 解析为 URL
        var url: URL? {
            guard isAbsUrl else { return nil }
            return URL(string: rawResult)
        }
    }

    /// Runs the action emitted by this source for an inline reader image.
    /// Its shared jsLib and stored credentials use the same source authority as reading.
    func performReaderInlineAction(source: LegadoBookSource, script: String, bookURL: String, bookTitle: String, chapterURL: String, chapterTitle: String) throws {
        _ = try makeAnalyzer().evaluateLegadoJS(
            script: script, result: nil,
            params: LegadoRuntimeParams(key: nil, page: 1, baseURL: chapterURL,
                book: ["bookUrl": bookURL, "name": bookTitle],
                chapter: ["url": chapterURL, "chapterUrl": chapterURL, "title": chapterTitle],
                filters: [:], source: source, extras: ["src": chapterURL]),
            executionContext: .baseSource)
    }

    @discardableResult
    func performContentEvent(
        _ event: LegadoContentEvent,
        source: LegadoBookSource,
        book: [String: String],
        chapter: [String: String] = [:]
    ) throws -> Bool {
        guard source.hasContentEventListener,
              event != .clickCustomButton || source.hasContentCustomButton,
              let script = source.ruleContent?.callBackJs?.trimmed else { return false }
        let body = if script.hasPrefix("@js:") {
            String(script.dropFirst(4))
        } else if script.hasPrefix("<js>"), script.hasSuffix("</js>") {
            String(script.dropFirst(4).dropLast(5))
        } else {
            script
        }
        let output = try makeAnalyzer().evaluateLegadoJS(
            script: "var event = '\(event.rawValue)';\n" + body,
            result: nil,
            params: LegadoRuntimeParams(
                key: nil, page: 1, baseURL: chapter["url"] ?? book["bookUrl"] ?? source.bookSourceUrl,
                book: book, chapter: chapter, filters: [:], source: source
            ),
            executionContext: .baseSource
        )
        if let handled = output as? Bool { return handled }
        return stringValue(output)?.lowercased() == "true"
    }

    /// Queue source callbacks only after the corresponding local save or
    /// removal commits. Serializing per book keeps add/remove order intact.
    @MainActor
    func enqueueBookshelfEvent(_ event: LegadoContentEvent, source: LegadoBookSource, book: [String: String]) {
        guard event != .clickCustomButton, source.hasContentEventListener,
              let bookURL = book["bookUrl"], !bookURL.isEmpty else { return }
        let key = source.bookSourceUrl + "\u{0}" + bookURL
        let previous = Self.bookshelfEvents[key]?.task
        let id = UUID()
        let task = Task(priority: .utility) {
            await previous?.value
            await Task.detached(priority: .utility) {
                _ = try? performContentEvent(event, source: source, book: book)
            }.value
            if Self.bookshelfEvents[key]?.id == id { Self.bookshelfEvents[key] = nil }
        }
        Self.bookshelfEvents[key] = BookshelfEventTask(id: id, task: task)
    }

    func supplementalChapterContent(
        source: LegadoBookSource,
        book: [String: String],
        chapter: [String: String]
    ) async throws -> String? {
        guard let rule = source.ruleContent?.subContent?.trimmed, !rule.isEmpty,
              let chapterURL = chapter["url"], !chapterURL.isEmpty else { return nil }
        // Reuse the chapter request materializer. For a data URL the response
        // is the original parameter payload in the same form as the main rule.
        let analyzer = makeAnalyzer()
        let builder = LegadoRequestBuilder(
            javaScriptRuntime: javaScriptRuntime, urlNormalizer: urlNormalizer,
            analyzer: analyzer, cookieManager: cookieManager
        )
        let baseURL = book["chapterBaseUrl"] ?? book["tocUrl"] ?? book["bookUrl"] ?? source.bookSourceUrl
        let requestParams = LegadoRuntimeParams(
            key: nil, page: 1, baseURL: baseURL, book: book, chapter: chapter,
            filters: [:], source: source
        )
        let request = try builder.build(
            ruleURL: chapterURL, source: source, baseURL: baseURL,
            params: requestParams, resultURL: chapterURL
        )
        let response = try await responseLoader.load(request)
        try Task.checkCancellation()
        let node = LegadoRuleNode(value: response.text ?? "", baseURL: chapterURL, redirectURL: response.finalURL)
        let parseParams = LegadoRuntimeParams(
            key: nil, page: 1, baseURL: chapterURL, redirectURL: response.finalURL,
            book: book, chapter: chapter, filters: [:], source: source,
            extras: ["src": response.text ?? ""]
        )
        let text = try analyzer.string(rule: rule, node: node, params: parseParams).trimmed
        guard !text.isEmpty else { return nil }
        if let url = URL(string: text), let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()),
           url.host != nil {
            let follow = try builder.build(
                ruleURL: text, source: source, baseURL: chapterURL,
                params: parseParams, resultURL: response.finalURL
            )
            return try await responseLoader.load(follow).text?.trimmed
        }
        return text
    }

    private func makeAnalyzer() -> LegadoRuleAnalyzer {
        LegadoRuleAnalyzer(
            htmlXPathParser: htmlXPathParser,
            jsonPathParser: jsonPathParser,
            javaScriptRuntime: javaScriptRuntime,
            urlNormalizer: urlNormalizer
        )
    }

    private func runtimeParams(
        source: LegadoBookSource,
        resultURL: String?,
        resultValues: [String: String]
    ) -> LegadoRuntimeParams {
        LegadoRuntimeParams(
            key: nil,
            page: 1,
            baseURL: source.bookSourceUrl,
            book: ["bookUrl": source.bookSourceUrl],
            chapter: [:],
            filters: [:],
            source: source,
            extras: ["src": resultURL ?? source.bookSourceUrl, "loginData": resultValues]
        )
    }

    private func actionContext(
        actionID: String,
        source: LegadoBookSource,
        baseURL: String,
        resultURL: String?,
        book: [String: String],
        chapter: [String: String],
        extras: [String: Any]
    ) -> LegadoActionContext {
        LegadoActionContext(
            actionID: actionID,
            source: source,
            key: nil,
            page: 1,
            baseURL: baseURL,
            resultURL: resultURL,
            book: book,
            chapter: chapter,
            extras: extras
        )
    }

    private func chapterParams(url: String, title: String?, nextChapterURL: String?) -> [String: String] {
        var chapter = [
            "url": url,
            "title": title ?? ""
        ]
        if let nextChapterURL = nextChapterURL?.trimmed, !nextChapterURL.isEmpty {
            chapter["nextChapterUrl"] = nextChapterURL
            chapter["nextChapterURL"] = nextChapterURL
        }
        return chapter
    }

    private func absoluteURLIfPossible(_ raw: String) -> URL? {
        guard let url = URL(string: raw), url.scheme?.isEmpty == false else {
            return nil
        }
        return url
    }

    private func stringValue(_ value: Any) -> String? {
        switch value {
        case let text as String:
            return text
        case is NSNull:
            return nil
        default:
            return String(describing: value)
        }
    }

    private func urlRequest(from descriptor: RequestDescriptor) throws -> URLRequest {
        let url = try ResponseLoader.resolvedURL(for: descriptor)
        var request = URLRequest(url: url)
        request.httpMethod = descriptor.method.rawValue
        request.timeoutInterval = 30
        if descriptor.forbidCache {
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }
        var headers = descriptor.headers.filter {
            $0.key.caseInsensitiveCompare(CookieManager.cookieJarHeader) != .orderedSame
        }
        headers = SourceCredentialPolicy.sanitizedHeaders(
            headers,
            for: descriptor,
            targetURL: url,
            environment: environment,
            cookieManager: cookieManager
        )
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if SourceCredentialPolicy.allowsCredentialAccess(
            to: url,
            request: descriptor,
            environment: environment,
            cookieManager: cookieManager
        ) {
            cookieManager.jar(for: descriptor.cookieOwner).applyCookies(to: &request, for: url)
        }
        if let bodyData = descriptor.bodyData {
            request.httpBody = bodyData
        } else if descriptor.method == .post, !descriptor.bodyParams.isEmpty {
            let body = descriptor.bodyParams
                .map { key, value in "\(percentEncode(key))=\(percentEncode(value))" }
                .joined(separator: "&")
            request.httpBody = body.data(using: .utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            }
        }
        return request
    }

    private func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }

    private func matchingCookies(_ cookies: [HTTPCookie], for url: URL) -> [HTTPCookie] {
        Self.matchingSiteCookies(cookies, for: url)
    }

    private static func matchingSiteCookies(_ cookies: [HTTPCookie], for url: URL) -> [HTTPCookie] {
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            return cookies
        }
        return cookies.filter { cookie in
            let domain = cookie.domain
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .lowercased()
            return host == domain || host.hasSuffix(".\(domain)")
        }
    }

    /// 书源 key 对应的网站 URL（仅 http/https）。聚合键等非 URL 返回 nil，
    /// 调用方此时只清除资料与 Header，不碰 Cookie 罐。
    static func siteRootURL(for sourceKey: String) -> URL? {
        let trimmed = sourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let host = url.host, !host.isEmpty,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    /// 归一化站点键（协议 + 小写主机 + 端口）：用于显式筛选同站可同步会话的 XBS 书源。
    static func normalizedSiteKey(for sourceKey: String) -> String? {
        guard let url = siteRootURL(for: sourceKey),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    static func isNativeXBS(_ source: StoredSource) -> Bool {
        source.normalized.legadoSource == nil
            && SourceRuntimeEngine.isNativeXiangse(source.normalized.ruleEngine)
    }

    /// 筛选同一站点下启用且声明了登录入口的其他原生 XBS 书源（默认严格隔离，仅在用户主动选择同步时使用）。
    static func sameSiteXBSSiblings(
        for source: StoredSource,
        among allSources: [StoredSource]
    ) -> [StoredSource] {
        let baseAuth = LegadoExecutionSourceFactory.makeForAuthentication(from: source)
        guard isNativeXBS(source),
              let targetSite = normalizedSiteKey(for: baseAuth.bookSourceUrl) else {
            return []
        }
        return allSources.filter { candidate in
            guard candidate.alias != source.alias,
                  candidate.normalized.isEnabled,
                  isNativeXBS(candidate) else {
                return false
            }
            let auth = LegadoExecutionSourceFactory.makeForAuthentication(from: candidate)
            let hasLogin = !(auth.loginUrl?.trimmed.isEmpty ?? true)
                || !(auth.loginUi?.trimmed.isEmpty ?? true)
            guard hasLogin else { return false }
            return normalizedSiteKey(for: auth.bookSourceUrl) == targetSite
        }
        .sorted { lhs, rhs in
            lhs.source.sourceName.localizedStandardCompare(rhs.source.sourceName) == .orderedAscending
        }
    }

    /// 应用户主动操作，将已采集的 Web 登录 Cookie 复制到指定的同站 XBS 书源分区，返回实际写入会话的书源数。
    @discardableResult
    func syncWebLoginCookies(
        from sourceKey: String,
        to targets: [StoredSource],
        urls: [URL]
    ) -> Int {
        guard !targets.isEmpty else { return 0 }
        let scheme = Self.siteRootURL(for: sourceKey)?.scheme ?? "https"
        var allCandidates = urls
        if let root = Self.siteRootURL(for: sourceKey) {
            allCandidates.append(root)
        }
        for host in cookieManager.cookieHosts(writtenBy: sourceKey) {
            if let hostURL = URL(string: "\(scheme)://\(host)/") {
                allCandidates.append(hostURL)
            }
        }
        let targetPairs: [(source: StoredSource, authKey: String)] = targets.compactMap { target in
            guard Self.isNativeXBS(target), target.normalized.isEnabled else { return nil }
            let authKey = LegadoExecutionSourceFactory.makeForAuthentication(from: target).bookSourceUrl
            guard !authKey.trimmed.isEmpty, authKey != sourceKey else { return nil }
            return (target, authKey)
        }
        for pair in targetPairs {
            if let targetRoot = Self.siteRootURL(for: pair.authKey) {
                allCandidates.append(targetRoot)
            }
        }
        let uniqueURLs = Self.deduplicatedHTTPURLs(allCandidates)
        guard !uniqueURLs.isEmpty else { return 0 }

        let sourceJar = cookieManager.jar(forSourceKey: sourceKey)
        var syncedAliases: Set<String> = []
        for url in uniqueURLs {
            let cookies = sourceJar.httpCookies(for: url)
            guard !cookies.isEmpty else { continue }
            let host = url.host
            for pair in targetPairs {
                let targetJar = cookieManager.jar(forSourceKey: pair.authKey)
                targetJar.storeCookies(cookies, for: url)
                if let host, !host.isEmpty {
                    cookieManager.recordCookieHost(host, writtenBy: pair.authKey)
                }
                syncedAliases.insert(pair.source.alias)
            }
        }
        return syncedAliases.count
    }

    /// 用于登录页相对路径解析的基础地址：剥除香色 Cookie 分区 `#xbs:...` 等 URL 片段，
    /// 保持源站协议与主机完整，同时不改变 `source.bookSourceUrl` 的 Cookie 分区语义。
    private static func loginResolutionBaseURL(for sourceKey: String) -> String {
        let trimmed = sourceKey.trimmed
        guard let hashIndex = trimmed.firstIndex(of: "#") else { return trimmed }
        return String(trimmed[..<hashIndex])
    }

    private static func loginEntryHost(for source: LegadoBookSource) -> String? {
        guard let rawLoginUrl = source.loginUrl?.trimmed,
              !rawLoginUrl.isEmpty,
              let descriptor = XBSLoginDescriptor.parse(rawLoginUrl) else {
            return nil
        }
        if let url = URL(string: descriptor.url), let host = url.host, !host.isEmpty {
            return host
        }
        let baseString = loginResolutionBaseURL(for: source.bookSourceUrl)
        if let baseURL = URL(string: baseString),
           let resolved = URL(string: descriptor.url, relativeTo: baseURL),
           let host = resolved.host, !host.isEmpty {
            return host
        }
        return nil
    }

    private static func deduplicatedHTTPURLs(_ urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        var result: [URL] = []
        for url in urls {
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let host = url.host, !host.isEmpty else {
                continue
            }
            let key = "\(url.scheme?.lowercased() ?? "")://\(host.lowercased()):\(url.port ?? -1)\(url.path)"
            if seen.insert(key).inserted {
                result.append(url)
            }
        }
        return result
    }
}

private extension String {
    var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isBlank: Bool {
        trimmed.isEmpty
    }
}
