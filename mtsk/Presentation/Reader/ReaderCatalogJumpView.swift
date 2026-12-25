import SwiftUI

enum ReaderCatalogJumpOverlayPhase: Equatable {
    case loading(title: String, showsChrome: Bool)
    case waitingForFirstFrame(title: String, showsChrome: Bool)
    case failed(title: String, message: String)

    var title: String {
        switch self {
        case .loading(let title, _), .waitingForFirstFrame(let title, _), .failed(let title, _):
            return title
        }
    }
}

enum ReaderCatalogJumpRecoveryPolicy {
    static func actions(for issue: ReaderIssue?, canSwitchSource: Bool) -> [ReaderRecoveryAction] {
        guard let issue else {
            var fallback: [ReaderRecoveryAction] = [.retryFailedLoad]
            if canSwitchSource {
                fallback.append(.switchSource)
            }
            fallback.append(.openCatalog)
            return fallback
        }

        var result = issue.actions
        if issue.context != .catalogLoad && result.contains(.openCatalog) {
            result.removeAll { $0 == .reloadCatalog }
        }
        if canSwitchSource, !result.contains(.switchSource) {
            let insertIndex = result.firstIndex(where: { $0 == .reloadCatalog || $0 == .openCatalog || $0 == .copyDiagnostics || $0 == .dismiss || $0 == .closeReader }) ?? result.endIndex
            result.insert(.switchSource, at: insertIndex)
        }
        if !canSwitchSource {
            result.removeAll { $0 == .switchSource }
        }
        if !result.contains(.openCatalog) {
            let insertIndex = result.firstIndex(where: { $0 == .copyDiagnostics || $0 == .dismiss || $0 == .closeReader }) ?? result.endIndex
            result.insert(.openCatalog, at: insertIndex)
        }

        let priorityOrder: [ReaderRecoveryAction] = [
            .openLogin, .openPayment, .retryFailedLoad, .switchSource, .openCatalog,
            .reloadCatalog, .skipFailedChapter, .recoverFirstChapter, .copyDiagnostics, .dismiss, .closeReader
        ]
        var seen = Set<ReaderRecoveryAction>()
        var ordered: [ReaderRecoveryAction] = []
        for candidate in priorityOrder where result.contains(candidate) && seen.insert(candidate).inserted {
            ordered.append(candidate)
        }
        for candidate in result where seen.insert(candidate).inserted {
            ordered.append(candidate)
        }
        return ordered
    }

    static func isPrimary(_ action: ReaderRecoveryAction) -> Bool {
        switch action {
        case .openLogin, .openPayment, .retryFailedLoad, .switchSource, .openCatalog:
            return true
        case .reloadCatalog, .skipFailedChapter, .recoverFirstChapter, .copyDiagnostics, .dismiss, .closeReader:
            return false
        }
    }

    static func displayTitle(for action: ReaderRecoveryAction) -> String {
        action.rawValue
    }

    static func accessibilityIdentifier(for action: ReaderRecoveryAction) -> String {
        switch action {
        case .retryFailedLoad:
            return "reader.catalog.jump.retry"
        case .switchSource:
            return "reader.catalog.jump.switchSource"
        case .openCatalog:
            return "reader.catalog.jump.backToCatalog"
        case .openLogin:
            return "reader.catalog.jump.login"
        case .openPayment:
            return "reader.catalog.jump.payment"
        case .reloadCatalog:
            return "reader.catalog.jump.reloadCatalog"
        case .skipFailedChapter:
            return "reader.catalog.jump.skip"
        case .recoverFirstChapter:
            return "reader.catalog.jump.recoverFirst"
        case .copyDiagnostics:
            return "reader.catalog.jump.diagnostics"
        case .dismiss:
            return "reader.catalog.jump.dismiss"
        case .closeReader:
            return "reader.catalog.jump.close"
        }
    }
}

/// 目录跳转等待与失败恢复页：先铺与正文一致的不透明纸张承托退场目录，
/// 杜绝旧正文闪现；首帧真正落页后再撤下纸面。失败态统一复用 `ReaderMessageCard`。
struct ReaderCatalogJumpLoadingPage: View {
    let phase: ReaderCatalogJumpOverlayPhase
    let theme: ReaderThemeOption
    let textColor: Color
    let backgroundColor: Color
    let failureIssue: ReaderIssue?
    let recoveryActions: [ReaderRecoveryAction]
    let failureActionDescriptors: [ReaderActionDescriptor]
    let hidesFailureCard: Bool
    let onCancel: () -> Void
    let onAction: (ReaderRecoveryAction) -> Void

    private var canSwitchSource: Bool {
        recoveryActions.contains(.switchSource)
    }

    var body: some View {
        ReaderCatalogJumpSurface(theme: theme, backgroundColor: backgroundColor) {
            switch phase {
            case .loading(let title, let showsChrome), .waitingForFirstFrame(let title, let showsChrome):
                if showsChrome {
                    ReaderCatalogJumpWaitingView(
                        message: "正在加载《\(title)》",
                        textColor: textColor,
                        accessibilityIdentifier: "reader.catalog.jump.loading"
                    ) {
                        if canSwitchSource {
                            ReaderCatalogJumpActionButton(
                                title: "换源",
                                textColor: textColor,
                                identifier: "reader.catalog.jump.switchSource",
                                action: { onAction(.switchSource) }
                            )
                        }
                        ReaderCatalogJumpActionButton(
                            title: "取消",
                            textColor: textColor,
                            identifier: "reader.catalog.jump.cancel",
                            action: onCancel
                        )
                    }
                }

            case .failed(let title, let message):
                if !hidesFailureCard {
                    let cardTitle = failureIssue?.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    ReaderMessageCard(
                        iconName: "exclamationmark.triangle.fill",
                        title: (cardTitle?.isEmpty == false ? cardTitle : nil) ?? "《\(title)》加载失败",
                        message: message,
                        suggestion: failureIssue?.recoverySuggestion,
                        actions: failureActionDescriptors,
                        compact: true
                    )
                    .padding(.horizontal, AppSpacing.standard)
                    .transition(.opacity)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("reader.catalog.jump.loading")
                }
            }
        }
    }
}
