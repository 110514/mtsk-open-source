import SwiftUI

enum LocalCatalogJumpDecision {
    static func shouldEstablishWaitingSession(
        shouldDismissCatalog: Bool,
        isExplicitRetry: Bool
    ) -> Bool {
        shouldDismissCatalog || isExplicitRetry
    }

    static func shouldAcceptReflowPageSelection(
        expectedChapterIndex: Int?,
        usesOriginalEPUB: Bool,
        selectionChapterIndex: Int,
        expectedAnchorOffset: Int? = nil,
        selectionVisibleStartOffset: Int? = nil,
        selectionVisibleLength: Int? = nil,
        currentNavigationRevision: Int? = nil,
        expectedNavigationRevision: Int? = nil
    ) -> Bool {
        guard let expectedChapterIndex, !usesOriginalEPUB else { return true }
        guard selectionChapterIndex == expectedChapterIndex else { return false }
        if let expectedNavigationRevision, let currentNavigationRevision,
           currentNavigationRevision < expectedNavigationRevision {
            return false
        }
        if let expectedAnchorOffset,
           let visibleStart = selectionVisibleStartOffset,
           let visibleLength = selectionVisibleLength {
            let safeStart = max(0, visibleStart)
            let safeSpan = max(1, visibleLength)
            return safeStart <= expectedAnchorOffset && expectedAnchorOffset < safeStart + safeSpan
        }
        return true
    }

    static func canAutoCompleteOnSafetyTimeout(
        target: LocalCatalogJumpTarget,
        hasBlockingError: Bool,
        currentChapterIndex: Int,
        isChapterContentLoaded: Bool
    ) -> Bool {
        guard !target.usesOriginalEPUB,
              !target.requiresAnchorConfirmation,
              !hasBlockingError,
              currentChapterIndex == target.expectedChapterIndex,
              isChapterContentLoaded else {
            return false
        }
        return true
    }

    static func canCompleteReflowCatalogJump(
        target: LocalCatalogJumpTarget,
        chapterIndex: Int,
        currentChapterIndex: Int,
        hasBlockingError: Bool,
        fromConfirmedSelection: Bool,
        isRestoringClampedPosition: Bool
    ) -> Bool {
        guard !target.usesOriginalEPUB,
              target.expectedChapterIndex == chapterIndex,
              currentChapterIndex == chapterIndex,
              !hasBlockingError else {
            return false
        }
        if target.requiresAnchorConfirmation {
            return fromConfirmedSelection && !isRestoringClampedPosition
        }
        return true
    }

    static func awaitsInitialTargetConfirmation(
        hasInitialChapter: Bool,
        isEPUB: Bool,
        hasInitialChapterPath: Bool
    ) -> Bool {
        hasInitialChapter || (isEPUB && hasInitialChapterPath)
    }

    static func canPersistProgress(
        awaitsInitialTargetConfirmation: Bool,
        catalogWasRebuilt: Bool,
        hasActiveCatalogJump: Bool,
        hasBlockingError: Bool
    ) -> Bool {
        !awaitsInitialTargetConfirmation && !catalogWasRebuilt && !hasActiveCatalogJump && !hasBlockingError
    }
}

struct LocalReadingPositionSnapshot: Equatable {
    let chapter: Int
    let progression: Double
    let resourcePath: String?
    let targetPath: String?
    let originalTargetPath: String?
    let textOffset: Int?
    let initialTextOffset: Int?
    let legacyProgress: Double?
    let jumpToLastPage: Bool
    let visiblePage: Int
    let visiblePageCount: Int
    let lastVisibleLocalChapterIndex: Int?
    let lastVisibleOriginalEPUBReady: LocalEPUBReadySignal?
    let hasConfirmedContent: Bool
    let navigationRevision: Int
}

struct LocalCatalogJumpTarget: Equatable {
    enum RetryAction: Equatable {
        case chapter(ChapterItem)
        case bookmark(BookmarkEntry)
        case annotation(BookAnnotationEntry)
    }

    let generation: Int
    let title: String
    let expectedChapterIndex: Int
    let expectedNavigationRevision: Int
    let expectedOriginalDocumentPath: String?
    let expectedFragment: String?
    let expectedAnchorOffset: Int?
    let usesOriginalEPUB: Bool
    let retryAction: RetryAction
    let rollbackPosition: LocalReadingPositionSnapshot?

    var requiresAnchorConfirmation: Bool {
        expectedFragment != nil || expectedAnchorOffset != nil
    }

    init(
        generation: Int,
        title: String,
        expectedChapterIndex: Int,
        expectedNavigationRevision: Int,
        expectedOriginalDocumentPath: String?,
        expectedFragment: String? = nil,
        expectedAnchorOffset: Int? = nil,
        usesOriginalEPUB: Bool,
        retryAction: RetryAction,
        rollbackPosition: LocalReadingPositionSnapshot?
    ) {
        self.generation = generation
        self.title = title
        self.expectedChapterIndex = expectedChapterIndex
        self.expectedNavigationRevision = expectedNavigationRevision
        self.expectedOriginalDocumentPath = expectedOriginalDocumentPath
        self.expectedFragment = expectedFragment
        self.expectedAnchorOffset = expectedAnchorOffset
        self.usesOriginalEPUB = usesOriginalEPUB
        self.retryAction = retryAction
        self.rollbackPosition = rollbackPosition
    }
}

enum LocalCatalogJumpOverlayPhase: Equatable {
    case waiting(title: String, showsChrome: Bool)
    case failed(title: String, message: String)
}

/// 本地阅读器目录跳转等待与失败恢复页：不提供换源，仅提供取消、重试与返回目录。
struct LocalCatalogJumpLoadingPage: View {
    let phase: LocalCatalogJumpOverlayPhase
    let theme: ReaderThemeOption
    let textColor: Color
    let backgroundColor: Color
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onBackToCatalog: () -> Void

    var body: some View {
        ReaderCatalogJumpSurface(theme: theme, backgroundColor: backgroundColor) {
            switch phase {
            case .waiting(let title, let showsChrome):
                if showsChrome {
                    ReaderCatalogJumpWaitingView(
                        message: "正在打开《\(title)》",
                        textColor: textColor,
                        accessibilityIdentifier: "local.catalog.jump.loading"
                    ) {
                        ReaderCatalogJumpActionButton(
                            title: "取消",
                            textColor: textColor,
                            identifier: "local.catalog.jump.cancel",
                            action: onCancel
                        )
                    }
                }

            case .failed(let title, let message):
                VStack(spacing: AppSpacing.standard) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 26, weight: .regular))
                        .foregroundStyle(textColor.opacity(0.85))
                    Text("《\(title)》打开失败")
                        .appChromeFont(size: 15, weight: .semibold)
                        .foregroundStyle(textColor)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Text(message)
                        .appChromeFont(size: 13, weight: .regular)
                        .foregroundStyle(textColor.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                    HStack(spacing: 12) {
                        ReaderCatalogJumpActionButton(
                            title: "重试",
                            textColor: textColor,
                            identifier: "local.catalog.jump.retry",
                            action: onRetry
                        )
                        ReaderCatalogJumpActionButton(
                            title: "返回目录",
                            textColor: textColor,
                            identifier: "local.catalog.jump.backToCatalog",
                            action: onBackToCatalog
                        )
                    }
                }
                .padding(.horizontal, AppSpacing.large)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("local.catalog.jump.loading")
            }
        }
    }
}
