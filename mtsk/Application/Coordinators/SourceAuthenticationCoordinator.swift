//
//  SourceAuthenticationCoordinator.swift
//  mtsk
//
//  登录/验证的唯一前台入口（状态侧）：
//  - 同一时刻只呈现一个登录页，避免多个书源同时弹窗。
//  - 异源新请求整体取代旧请求（新 requestID + 新 intent）；同源新请求
//    合并等待者：保留事务身份、整体替换 intent，正在输入的表单不重建。
//  - completion/cancel 都绑定 requestID：旧登录页的延迟回调与旧 sheet 的
//    dismiss 永远碰不到新请求（stale completion 直接丢弃；sheet binding
//    捕获建立时的 requestID，关闭只取消该事务）。
//  - 只负责“呈现与恢复资格”；会话本身仍由 LegadoAccessActionService 与
//    CookieManager 持有，不在此处存任何永久有效的“已登录”布尔值。
//
//  呈现侧唯一入口是 SourceAuthenticationHost（挂在 RootView）；产品页只发
//  request，不拥有 .sheet。恢复执行同样走 Host：调用方在 request 时登记一个
//  AuthResumeIntent，Host 凭一次性令牌执行它。
//
//  恢复语义分三层，缺一不可：
//  1. 协调器门禁：one-shot、超时、取代/取消即失效（本文件）。
//  2. 执行器上下文校验：action 内部用实时状态确认书源/书籍仍一致
//    （Reader 查 live repository + ReaderStore 书籍/代次绑定；Search 用
//    请求时冻结的 session snapshot）。
//  3. 只恢复读取操作：AuthResumeKind 是封闭枚举，付费/购买/签到等有副作用
//     的请求没有 case，进不了自动恢复通道（类型结构保证，不是注释约束）。
//

import Combine
import Foundation

/// 登录恢复令牌：一次性，发放即消费。附带请求时的书源/书籍/章节身份，
/// 供执行器与审计追踪；真正的上下文校验由 action 内部用实时状态完成。
struct SourceAuthResumeToken: Hashable, Sendable {
    let requestID: UUID
    let sourceAlias: String
    let bookID: String?
    let chapterID: String?
}

/// 可自动恢复的操作：封闭集合，只有明确安全的读取操作。
/// payAction/购买/签到/评论等有副作用的请求没有 case，无法进入恢复通道。
enum AuthResumeKind: Sendable, Equatable {
    /// 重试阅读器记录的失败章节/目录（ReaderStore 已做书籍/代次绑定）。
    case retryReaderFailedOperation
    /// 刷新书源详情当前条目（恒为当前选择，无历史包袱）。
    case reloadSourceDetailEntry
    /// 发现页登录后刷新请求时选中的书源与分类。
    case reloadDiscoverEntry
    /// 重跑聚合搜索中单个书源的请求时快照（session/keyword/page 冻结；
    /// SearchViewModel 按 snapshot 执行并报告真实 outcome）。
    case retrySourceSearch(snapshot: SearchSourceRetrySnapshot)
    /// 书籍详情/目录登录后刷新。
    case reloadBookDetail
    /// 视频播放页（选集目录或正片地址）登录后重试。
    case retryVideoPlayback
    /// 漫画阅读器（目录或章节内容）登录后重载当前章。
    case reloadComicChapter
    /// 有声书播放页（目录或音频地址）登录后重试。
    case retryAudioPlayback
}

/// 恢复执行结果：只有 failed 会触发 Host 的通用失败提示；
/// skipped 由执行器自行处理过 UX（如“已切换上下文”toast），Host 不再打扰。
enum AuthResumeOutcome: Sendable, Equatable {
    case resumed
    case skipped
    case failed
}

/// 请求时的恢复上下文（书籍/章节身份快照，用于令牌审计）。
struct AuthResumeContext: Sendable {
    let bookID: String?
    let chapterID: String?
}

/// 原子恢复意图：context 与 action 永远整体替换、整体保留，
/// 不存在 fieldwise merge。
struct AuthResumeIntent {
    let context: AuthResumeContext?
    let action: AuthResumeAction?
}

/// 一次登录恢复的执行体。闭包由请求方在主线程构造并由 @MainActor 协调器
/// 持有，不要求 Sendable；Host 在主线程执行它。
struct AuthResumeAction {
    let kind: AuthResumeKind
    let run: (SourceAuthResumeToken) async -> AuthResumeOutcome

    var failureMessage: String {
        switch kind {
        case .retryReaderFailedOperation:
            "登录后仍未恢复正文，请检查登录状态或更换书源"
        case .reloadSourceDetailEntry:
            "登录后刷新失败，请稍后重试"
        case .reloadDiscoverEntry:
            "登录后分类仍未加载成功，请检查书源规则或切换分类"
        case .retrySourceSearch:
            "登录后重搜该书源失败，请稍后重试"
        case .reloadBookDetail:
            "登录后刷新详情失败，请稍后重试"
        case .retryVideoPlayback:
            "登录后仍未获取到播放地址，请检查登录状态或更换书源"
        case .reloadComicChapter:
            "登录后仍未加载漫画章节，请检查登录状态或更换书源"
        case .retryAudioPlayback:
            "登录后仍未获取到音频地址，请检查登录状态或更换书源"
        }
    }
}

/// Host 失败提示项（alert item）。
struct SourceAuthResumeFailure: Identifiable {
    let id = UUID()
    let message: String
}

/// 认证状态机当前所处阶段：
/// idle: 无进行中的认证请求
/// prompting: 正在弹窗等待用户交互（表单/WebView）
/// authenticating: 用户正在提交表单或进行网页登录交互
/// verifying: 凭据/Cookie 已保存，正在执行 loginCheckJs 验证
/// resuming: 登录与验证通过，正在后台恢复最初被拦截的业务请求
/// failed: 恢复执行失败，等待用户确认或重新发起
enum SourceAuthPhase: Equatable, Sendable {
    case idle
    case prompting(requestID: UUID, sourceAlias: String, reason: String)
    case authenticating(requestID: UUID, sourceAlias: String)
    case verifying(requestID: UUID, sourceAlias: String)
    case resuming(requestID: UUID, sourceAlias: String)
    case failed(sourceAlias: String, message: String)
}

/// 进行中的认证事务：身份（id）+ 展示（source/reason）+ 恢复（intent）+
/// 时间（requestedAt）原子共存。任何取代都是整体替换。
struct PendingSourceAuthentication: Identifiable {
    let id: UUID
    let source: StoredSource
    let reason: String
    let intent: AuthResumeIntent?
    let requestedAt: Date
}

@MainActor
final class SourceAuthenticationCoordinator: ObservableObject {
    /// 当前前台认证事务。唯一呈现者是 SourceAuthenticationHost；
    /// 用户滑动关闭经 bindingForSheet 路由为带身份的 cancel。
    @Published private(set) var pending: PendingSourceAuthentication?
    @Published private(set) var requestReason: String?
    /// 认证状态机当前阶段
    @Published private(set) var phase: SourceAuthPhase = .idle
    /// 最近一次恢复失败（Host 展示后由 UI 消费清除）。
    @Published var resumeFailure: SourceAuthResumeFailure?

    private let requestTTL: TimeInterval
    private var activeResumeToken: SourceAuthResumeToken?
    /// Set by the container; when nil (tests), auth events stay Console-free.
    private let appLogger: AppLogger?

    /// 登录请求有效期：超时后令牌失效，避免隔日旧请求被恢复。
    init(requestTTL: TimeInterval = 15 * 60, appLogger: AppLogger? = nil) {
        self.requestTTL = requestTTL
        self.appLogger = appLogger
    }

    var isPrompting: Bool { pending != nil }

    /// 纯登录：整体取代当前事务且不带任何恢复意图。此前同源的 resume
    /// 不会被继承（fieldwise merge 已删除）。
    func requestLogin(source: StoredSource, reason: String) {
        replacePending(source: source, reason: reason, intent: nil)
    }

    /// 登录 + 恢复：intent 整体登记、整体取代。
    /// 同源并发请求合并为一个前台 sheet（仍只有一个），新 intent 生效。
    func requestLoginAndResume(
        source: StoredSource,
        reason: String,
        intent: AuthResumeIntent
    ) {
        replacePending(source: source, reason: reason, intent: intent)
    }

    private func replacePending(source: StoredSource, reason: String, intent: AuthResumeIntent?) {
        activeResumeToken = nil
        resumeFailure = nil
        // 同源合并：保留已展示页面的事务身份，只整体替换意图与原因，
        // 用户正在输入的表单不重建。异源则全新事务，旧页自然失效。
        // requestedAt 照常刷新，超时按最新请求算。
        let id: UUID
        if let current = pending, current.source.alias == source.alias {
            id = current.id
        } else {
            id = UUID()
        }
        let request = PendingSourceAuthentication(
            id: id,
            source: source,
            reason: reason,
            intent: intent,
            requestedAt: Date()
        )
        pending = request
        requestReason = reason
        phase = .prompting(requestID: id, sourceAlias: source.alias, reason: reason)
        appLogger?.log(
            "auth request: sourceID=\(source.alias) reason=\(reason) intent=\(intent != nil)",
            category: .auth
        )
    }

    /// 带身份的取消：ID 不符（旧 sheet 关晚了）直接忽略，保护新请求。
    func cancel(requestID: UUID) {
        guard let current = pending, current.id == requestID else { return }
        pending = nil
        requestReason = nil
        phase = .idle
        appLogger?.log("auth cancel: sourceID=\(current.source.alias)", category: .auth)
    }

    /// 用户开始提交表单或在 WebView 中进行登录提交
    func notifyAuthenticating(requestID: UUID) {
        guard let current = pending, current.id == requestID else { return }
        phase = .authenticating(requestID: current.id, sourceAlias: current.source.alias)
        appLogger?.log("auth authenticating: sourceID=\(current.source.alias)", category: .auth)
    }

    /// 凭据/Cookie 已保存，进入 loginCheckJs 校验阶段
    func notifyVerifying(requestID: UUID) {
        guard let current = pending, current.id == requestID else { return }
        phase = .verifying(requestID: current.id, sourceAlias: current.source.alias)
        appLogger?.log("auth verifying: sourceID=\(current.source.alias)", category: .auth)
    }

    /// loginCheckJs 校验失败，退回到等待用户修复状态
    func notifyVerificationFailed(requestID: UUID, reason: String) {
        guard let current = pending, current.id == requestID else { return }
        phase = .prompting(requestID: current.id, sourceAlias: current.source.alias, reason: reason)
        appLogger?.log("auth verification failed: sourceID=\(current.source.alias) reason=\(reason)", category: .auth)
    }

    /// 进入自动恢复原操作执行体阶段
    @discardableResult
    func notifyResuming(token: SourceAuthResumeToken) -> Bool {
        guard activeResumeToken == token, pending == nil else { return false }
        phase = .resuming(requestID: token.requestID, sourceAlias: token.sourceAlias)
        appLogger?.log("auth resuming: sourceID=\(token.sourceAlias)", category: .auth)
        return true
    }

    /// 恢复原操作结束
    func notifyResumeCompleted(token: SourceAuthResumeToken, outcome: AuthResumeOutcome, failureMessage: String? = nil) {
        guard activeResumeToken == token, pending == nil else { return }
        activeResumeToken = nil
        switch outcome {
        case .resumed, .skipped:
            phase = .idle
            appLogger?.log("auth resume completed (\(outcome)): sourceID=\(token.sourceAlias)", category: .auth)
        case .failed:
            let msg = failureMessage ?? "登录后恢复操作失败"
            phase = .failed(sourceAlias: token.sourceAlias, message: msg)
            resumeFailure = SourceAuthResumeFailure(message: msg)
            appLogger?.log("auth resume failed: sourceID=\(token.sourceAlias) message=\(msg)", category: .auth)
        }
    }

    /// 登录页“同步并继续”成功后凭呈现时的 requestID 消费；ID 不符
    /// （旧登录线程后完成）或超时返回 nil。发放即消费：一次登录只恢复一次。
    func completeAuthentication(requestID: UUID) -> (token: SourceAuthResumeToken, action: AuthResumeAction)? {
        guard let current = pending, current.id == requestID else {
            appLogger?.log("auth complete ignored: stale requestID", category: .auth, level: .debug)
            return nil
        }
        if Date().timeIntervalSince(current.requestedAt) > requestTTL {
            pending = nil
            requestReason = nil
            phase = .idle
            appLogger?.log("auth timeout: sourceID=\(current.source.alias)", category: .auth, level: .warning)
            return nil
        }
        guard let action = current.intent?.action else {
            // 纯登录：消费掉请求，不恢复任何操作。
            pending = nil
            requestReason = nil
            phase = .idle
            appLogger?.log("auth complete (login only): sourceID=\(current.source.alias)", category: .auth)
            return nil
        }
        let token = SourceAuthResumeToken(
            requestID: current.id,
            sourceAlias: current.source.alias,
            bookID: current.intent?.context?.bookID,
            chapterID: current.intent?.context?.chapterID
        )
        pending = nil
        requestReason = nil
        appLogger?.log("auth complete: sourceID=\(current.source.alias)", category: .auth)
        activeResumeToken = token
        return (token, action)
    }
}
