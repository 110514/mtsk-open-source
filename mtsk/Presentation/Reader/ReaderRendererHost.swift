//
//  ReaderRendererHost.swift
//  mtsk
//
//  Created by Codex on 2026/5/3.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum ReaderSpeechFollowMode: Equatable {
    case following
    case browsing
}

/// 同一页码在正文替换、重排或引擎重建后可能代表完全不同的文字。
struct ReaderViewportIdentity: Equatable {
    let engineID: ObjectIdentifier
    let bookID: String
    let chapterID: String
    let chapterIndex: Int
    let pageIndex: Int
    let totalPages: Int
    let contentRevision: String
    let layoutRevision: UInt64
    let size: CGSize
}

@MainActor
final class ReaderViewportReader {
    weak var host: MTSKReaderEngineHostViewController?
    var bookID = ""
    private(set) var confirmed: ReaderViewportIdentity?
    private(set) var layoutSignature: String?

    func confirm(_ identity: ReaderViewportIdentity?, layoutSignature: String?) {
        confirmed = identity
        self.layoutSignature = layoutSignature
    }

    static func identity(for host: MTSKReaderEngineHostViewController, bookID: String,
                         sample: MTSKReadScrollContainer.ViewportSample) -> ReaderViewportIdentity {
        ReaderViewportIdentity(engineID: ObjectIdentifier(host), bookID: bookID,
            chapterID: sample.chapterID, chapterIndex: sample.chapterIndex,
            pageIndex: sample.pageIndex, totalPages: sample.totalPages,
            contentRevision: sample.contentRevision, layoutRevision: host.layoutRevision,
            size: host.view.bounds.size)
    }

    func accepts(_ identity: ReaderViewportIdentity, signature: String?) -> Bool {
        confirmed == identity && signature != nil && layoutSignature == signature
    }

    func sample(chapterID: String, pageIndex: Int, signature: String?) -> MTSKReadScrollContainer.ViewportSample? {
        guard let host, !host.isRestoringClampedPosition,
              let sample = host.scrollViewportSample,
              sample.chapterID == chapterID, sample.pageIndex == pageIndex,
              accepts(Self.identity(for: host, bookID: bookID, sample: sample), signature: signature) else { return nil }
        return sample
    }
}

struct ReaderRendererHost: View {
    let bookID: String
    let chapterID: String
    let chapterIndex: Int
    let chapterURL: String
    let chapterSourceID: String
    let bookTitle: String
    let chapterTitle: String
    let text: String
    let contentRevision: String
    let attributedText: ReaderAttributedText?
    let adjacentPageCandidates: [ReaderAdjacentChapterPageCandidate]
    let initialPage: Int
    let initialTextOffset: Int
    let jumpToLastPage: Bool
    let gesturesEnabled: Bool
    let fontName: String
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let alignment: NSTextAlignment
    let typography: ReaderTypographySettings
    var typesetStyle: ReaderTypesetStyle = .classic
    var dialogueHighlight = ReaderDialogueHighlightSettings()
    let pageTurnAnimationEnabled: Bool
    var followsSystemReduceMotion: Bool = true
    /// 页内信息可见性（章节标题 / 章节页进度 / 全书百分比 / 时间 / 电池 / 电量）。
    /// 由 SwiftUI 表层一路传进 UIKit 阅读内核，避免内核自己另画一套。
    let pageInfoVisibility: ReaderPageInfoVisibility
    /// 时钟与电量。SwiftUI 表层是唯一来源，内核不再自起 timer。
    let pageInfoSnapshot: ReaderPageInfoSnapshot
    let useDoubleColumnOnPad: Bool
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let topMargin: CGFloat
    let bottomMargin: CGFloat
    /// 页内挂件位置契约（相对页面边缘的绝对距离）。此前 widgetBottom /
    /// widgetTitleLeft / widgetTitleTop 只声明未下传，导致 iPad 上页脚位置
    /// 由 bottomMargin 推导而偏移约 26pt。
    let widgetInsets: ReaderPageWidgetInsets
    let turnPageType: Int
    let totalChapterCount: Int
    let textColor: Color
    let readerBackgroundColor: Color
    @Binding var currentPage: Int
    @Binding var totalPages: Int
    let onConsumeJumpToLast: () -> Void
    let onPageSelectionChange: (ReaderVisiblePageSelection) -> Void
    var onPageRangesChange: (String, [ReaderPageRange]) -> Void = { _, _ in }
    let onPaginationComplete: (Int) -> Void
    var isChromeVisible: Bool = false
    let onCenterTap: () -> Void
    let onReachLeadingEdge: () -> Void
    let onReachTrailingEdge: () -> Void
    let slideLoad: ReaderPageTurnPolicy.SlideChapterLoad
    var speechPosition: ReadAloudSpeechPosition? = nil
    var speechFollowMode: ReaderSpeechFollowMode = .following
    var onUserPageNavigation: () -> Void = {}
    var restoreTextOffset: Bool = false
    var initialLineOffsetFraction: Double? = nil
    var initialHeaderOffset: Double? = nil
    var navigationRevision: Int = 0
    var mediaHTML: String = ""
    var contentTitle: String = ""
    var onInlineAction: ((String, String, String, String) -> Void)? = nil
    var paragraphLayer: ReaderParagraphLayer? = nil
    var inlineMediaViewFactory: ReaderInlineMediaViewFactory? = nil
    var backgroundTheme: ReaderThemeOption? = nil
    var viewportInsets: UIEdgeInsets? = nil
    var isViewportReady = true
    var defersAdjacentPagination = false
    var allowsSwipeUpExit = false
    var onSwipeUpExit: () -> Void = {}
    var allowsCustomSwipeGestures = false
    var supportedCustomSwipeActions: Set<ReaderSwipeGestureAction> = Set(ReaderSwipeGestureAction.allCases)
    var supportedSelectionMenuItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases)
    var onCustomSwipeGesture: (ReaderSwipeDirection, ReaderSwipeGestureAction) -> Void = { _, _ in }
    var onSwipeHintChange: (ReaderSwipeGestureHintState?) -> Void = { _ in }
    var onReadFromSelection: ((ReaderRoleSelection, String) -> Void)? = nil
    var annotations: [BookAnnotationEntry] = []
    var onSelectionAction: ((ReaderSelectionActionContext, String) -> Void)? = nil
    var viewportReader: ReaderViewportReader? = nil
    var autoReadNavigation: ReaderAutoReadNavigation? = nil

    var body: some View {
        MTSKUIKitReaderBridgeView(
            bookID: bookID,
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            chapterURL: chapterURL,
            chapterSourceID: chapterSourceID,
            bookTitle: bookTitle,
            chapterTitle: chapterTitle,
            text: text,
            contentRevision: contentRevision,
            adjacentCandidates: adjacentPageCandidates,
            initialPage: initialPage,
            initialTextOffset: restoreTextOffset ? initialTextOffset : nil,
            initialLineOffsetFraction: restoreTextOffset ? initialLineOffsetFraction : nil,
            initialHeaderOffset: restoreTextOffset ? initialHeaderOffset : nil,
            navigationRevision: navigationRevision,
            jumpToLastPage: jumpToLastPage,
            onConsumeJumpToLast: onConsumeJumpToLast,
            currentPage: $currentPage,
            totalPages: $totalPages,
            turnPageType: turnPageType,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            paragraphSpacing: CGFloat(typography.paragraphSpacing),
            wordSpacing: CGFloat(typography.wordSpacing),
            fontName: fontName,
            fontWeight: typography.fontWeight,
            titleStyle: MTSKChapterTitleStyle(
                sizeOffset: typography.titleFontSizeOffset,
                weight: typography.titleFontWeight,
                wordSpacing: typography.titleWordSpacing,
                lineSpacing: typography.titleLineSpacing,
                topSpacing: typography.titleTopSpacing,
                bottomSpacing: typography.titleBottomSpacing,
                alignment: typography.titleAlignmentRaw == 1 ? .center : (typography.titleAlignmentRaw == 2 ? .right : .left)
            ),
            alignment: alignment,
            headIndentCharacters: CGFloat(typography.headIndentCharacters),
            typesetStyle: typesetStyle,
            dialogueHighlight: dialogueHighlight,
            pageTurnAnimationEnabled: pageTurnAnimationEnabled,
            followsSystemReduceMotion: followsSystemReduceMotion,
            isDoubleColumnOnPad: useDoubleColumnOnPad,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            topMargin: topMargin,
            bottomMargin: bottomMargin,
            textColor: textColor,
            backgroundColor: readerBackgroundColor,
            totalChapterCount: totalChapterCount,
            pageInfoVisibility: pageInfoVisibility,
            widgetInsets: widgetInsets,
            pageInfoSnapshot: pageInfoSnapshot,
            isChromeVisible: isChromeVisible,
            speechPosition: speechPosition,
            speechFollowMode: speechFollowMode,
            onPageSelectionChange: onPageSelectionChange,
            onPageRangesChange: onPageRangesChange,
            onPaginationComplete: onPaginationComplete,
            onCenterTap: onCenterTap,
            onReachLeadingEdge: onReachLeadingEdge,
            onReachTrailingEdge: onReachTrailingEdge,
            slideLoad: slideLoad,
            onUserPageNavigation: onUserPageNavigation,
            mediaHTML: mediaHTML,
            contentTitle: contentTitle,
            onInlineAction: onInlineAction,
            paragraphLayer: paragraphLayer,
            inlineMediaViewFactory: inlineMediaViewFactory,
            backgroundTheme: backgroundTheme,
            viewportInsets: viewportInsets,
            isViewportReady: isViewportReady,
            defersAdjacentPagination: defersAdjacentPagination,
            allowsSwipeUpExit: allowsSwipeUpExit,
            onSwipeUpExit: onSwipeUpExit,
            allowsCustomSwipeGestures: allowsCustomSwipeGestures,
            supportedCustomSwipeActions: supportedCustomSwipeActions,
            supportedSelectionMenuItems: supportedSelectionMenuItems,
            onCustomSwipeGesture: onCustomSwipeGesture,
            onSwipeHintChange: onSwipeHintChange,
            onReadFromSelection: onReadFromSelection,
            annotations: annotations,
            onSelectionAction: onSelectionAction,
            viewportReader: viewportReader,
            autoReadNavigation: autoReadNavigation
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension ReaderPreferencesStore {
    func scrollSublineLayoutSignature(
        fontName: String? = nil,
        screenWidth: Double,
        contentRevision: String
    ) -> String {
        ReaderScrollSublinePosition.makeLayoutSignature(
            fontName: fontName ?? self.fontName,
            fontSize: Double(fontSize),
            lineSpacing: Double(lineSpacing),
            paragraphSpacing: Double(paragraphSpacing),
            wordSpacing: Double(wordSpacing),
            fontWeight: fontWeight,
            headIndentCharacters: Double(headIndentCharacters),
            alignmentRaw: alignmentRaw,
            horizontalPadding: Double(horizontalPadding),
            titleFontSizeOffset: titleFontSizeOffset,
            titleFontWeight: titleFontWeight,
            titleLineSpacing: titleLineSpacing,
            titleTopSpacing: titleTopSpacing,
            titleBottomSpacing: titleBottomSpacing,
            screenWidth: screenWidth,
            contentRevision: contentRevision
        )
    }
}
