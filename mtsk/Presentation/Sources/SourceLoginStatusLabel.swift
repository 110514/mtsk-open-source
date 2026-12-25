import SwiftUI

/// Saved account fields are not proof of server authentication. Adapted
/// aggregate sources ask their account API; every other source with saved
/// login data shows logged in until one of its real requests is rejected
/// (SourceLoginRejectionStore). Check again on entry, after the login sheet
/// closes (including logout) and when a rejection is recorded.
struct SourceLoginStatusLabel: View {
    let source: StoredSource
    var loggedOutTitle = "登录 / 注册"
    /// 顶栏用：只显示短文字，不带图标。
    var compact = false
    var iconOnly = false
    /// 仅图标模式下叠加登录状态圆点（已登录绿点、登录失效警示点）。
    var showsStatusDot = false

    @EnvironmentObject private var container: DependencyContainer
    @EnvironmentObject private var authCoordinator: SourceAuthenticationCoordinator
    @State private var status: SourceLoginDisplayStatus?
    @State private var requestRejected = false

    private var checkIdentity: String {
        "\(source.alias)::\(authCoordinator.pending?.id.uuidString ?? "idle")::\(requestRejected)"
    }

    var body: some View {
        let shown = status ?? .loggedOut
        Group {
            if iconOnly {
                Image(systemName: shown == .verified || shown == .savedUnverifiable
                      ? "person.crop.circle.fill" : "person.crop.circle")
                    .overlay(alignment: .topTrailing) {
                        if showsStatusDot, let dotKind = Self.statusDotKind(for: shown) {
                            Circle()
                                .fill(dotKind == .connected ? Color(.systemGreen) : InkPaper.danger)
                                .frame(width: 7, height: 7)
                                .overlay { Circle().strokeBorder(InkPaper.pageCanvas, lineWidth: 1.5) }
                                .offset(x: 2, y: -2)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityValue(shown.compactTitle(loggedOut: "未登录"))
            } else if compact {
                Text(shown.compactTitle(loggedOut: "登录"))
            } else {
                Label(shown.title(loggedOut: loggedOutTitle),
                      systemImage: shown == .verified ? "person.crop.circle.badge.checkmark" : "person.badge.key")
            }
        }
        .task(id: checkIdentity) {
            let identity = checkIdentity
            let alias = source.alias
            // 先显示上次的结论，后台再核对，避免每次进发现页都闪一下「待验证」。
            status = SourceLoginStatusMemory.shared.status(for: alias)
            guard authCoordinator.pending == nil else { return }
            let service = container.legadoAccessActionService
            let legado = LegadoExecutionSourceFactory.makeForAuthentication(from: source)
            let hasStoredCredential = !service.storedLoginValues(for: legado).isEmpty
                || service.hasStoredLoginCredential(for: legado)
            guard hasStoredCredential else {
                status = .loggedOut
                SourceLoginStatusMemory.shared.set(.loggedOut, for: alias)
                return
            }
            if status == nil || status == .loggedOut { status = .checking }
            let result = await service.verifyLoginStatus(source: legado)
            guard !Task.isCancelled, checkIdentity == identity else { return }
            let resolved = SourceLoginDisplayStatus(
                result,
                requestRejected: container.sourceLoginRejections.isRejected(alias: alias)
            )
            status = resolved
            SourceLoginStatusMemory.shared.set(resolved, for: alias)
        }
        .onReceive(container.sourceLoginRejections.$rejectedAliases) { aliases in
            requestRejected = aliases.contains(source.alias)
        }
    }

    static func statusDotKind(for status: SourceLoginDisplayStatus) -> SourceLoginStatusDotKind? {
        switch status {
        case .verified, .savedUnverifiable: return .connected
        case .unverified: return .warning
        case .loggedOut, .checking: return nil
        }
    }
}

enum SourceLoginStatusDotKind: Equatable, Sendable { case connected, warning }

enum SourceLoginDisplayStatus: Equatable {
    case loggedOut
    case checking
    case verified
    /// 书源没有专用登录校验器（不是已适配的聚合源；loginCheckJs 是响应变换，
    /// 不拿来探测），但已保存登录信息，且真实请求没被拒绝：按已登录展示。
    case savedUnverifiable
    /// 登录失效：专用校验器未通过，或（没有专用校验器时）书源的真实请求被拒绝。
    case unverified

    /// 专用校验器的结论优先：它当场查了账号接口，比之前某次请求被拒更可信；
    /// requestRejected 只在没有专用校验器（.notApplicable）时起作用。
    init(_ result: LegadoLoginVerificationResult, requestRejected: Bool = false) {
        switch result {
        case .verified: self = .verified
        case .notApplicable: self = requestRejected ? .unverified : .savedUnverifiable
        case .unverified: self = .unverified
        }
    }

    func title(loggedOut: String) -> String {
        switch self {
        case .loggedOut: return loggedOut
        case .checking: return "验证登录…"
        case .verified, .savedUnverifiable: return "已登录"
        case .unverified: return "登录失效"
        }
    }

    func compactTitle(loggedOut: String) -> String {
        switch self {
        case .loggedOut: return loggedOut
        case .checking: return "验证中"
        case .verified, .savedUnverifiable: return "已登录"
        case .unverified: return "登录失效"
        }
    }
}

/// 进程内记住每个书源最近一次的登录展示结论。
@MainActor
final class SourceLoginStatusMemory {
    static let shared = SourceLoginStatusMemory()
    private var values: [String: SourceLoginDisplayStatus] = [:]

    func status(for alias: String) -> SourceLoginDisplayStatus? { values[alias] }

    func set(_ status: SourceLoginDisplayStatus, for alias: String) {
        values[alias] = status == .checking ? nil : status
    }
}
