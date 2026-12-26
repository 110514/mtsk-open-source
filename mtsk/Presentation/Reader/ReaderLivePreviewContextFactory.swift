import CoreGraphics
import Foundation
import UIKit

/// 统一生成排版编辑器的实时预览上下文。
///
/// 在线阅读页、本地阅读页、设置页与外部排版方案试用共用同一套规则：
/// 有真实章节正文时按真实内容预览，正文为空或尚未加载时回退到示例章节。
/// 各入口只负责提供当前阅读状态，不再各自决定回退条件与字段默认值。
enum ReaderLivePreviewContextFactory {
    /// 真实章节优先；正文去除空白后为空时回退为示例章节。
    static func liveOrSample(
        chapterTitle: String,
        contentTitle: String?,
        bodyText: String?,
        mediaHTML: String?,
        textOffset: Int,
        viewportSize: CGSize,
        safeAreaInsets: UIEdgeInsets,
        theme: ReaderThemeOption,
        dialogueHighlight: ReaderDialogueHighlightSettings,
        allowsDoubleColumn: Bool,
        turnPageType: Int,
        currentPageNumber: Int,
        totalPageCount: Int,
        bookProgress: Double,
        bookTitle: String = "",
        chapterIndex: Int = 0,
        chapterCount: Int = 1
    ) -> ReaderLivePreviewContext {
        let trimmedBody = bodyText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedBody.isEmpty else {
            return sample(
                viewportSize: viewportSize,
                safeAreaInsets: safeAreaInsets,
                theme: theme,
                dialogueHighlight: dialogueHighlight,
                allowsDoubleColumn: allowsDoubleColumn,
                turnPageType: turnPageType
            )
        }
        let clampedProgress = bookProgress.isFinite ? min(max(bookProgress, 0), 1) : 0
        return ReaderLivePreviewContext(
            chapterTitle: chapterTitle,
            contentTitle: contentTitle,
            bodyText: bodyText ?? "",
            mediaHTML: mediaHTML,
            textOffset: max(0, textOffset),
            isSampleContent: false,
            referenceViewportSize: viewportSize,
            referenceSafeAreaInsets: safeAreaInsets,
            theme: theme,
            dialogueHighlight: dialogueHighlight,
            allowsDoubleColumn: allowsDoubleColumn,
            turnPageType: turnPageType,
            currentPageNumber: max(1, currentPageNumber),
            totalPageCount: max(1, totalPageCount),
            bookProgress: clampedProgress,
            bookTitle: bookTitle,
            chapterIndex: max(0, chapterIndex),
            chapterCount: max(1, chapterCount)
        )
    }

    /// 设置页与外部方案试用使用的示例章节预览。
    static func sample(
        viewportSize: CGSize,
        safeAreaInsets: UIEdgeInsets,
        theme: ReaderThemeOption,
        dialogueHighlight: ReaderDialogueHighlightSettings = .init(),
        allowsDoubleColumn: Bool,
        turnPageType: Int
    ) -> ReaderLivePreviewContext {
        var sample = ReaderLivePreviewContext.sample(
            referenceViewportSize: viewportSize,
            referenceSafeAreaInsets: safeAreaInsets,
            theme: theme,
            allowsDoubleColumn: allowsDoubleColumn,
            turnPageType: turnPageType
        )
        sample.dialogueHighlight = dialogueHighlight
        return sample
    }
}
