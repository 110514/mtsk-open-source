//
//  ReaderLivePreviewView.swift
//  mtsk
//
//  Side-effect-free live typography preview canvas & fullscreen preview overlay.
//  Reuses MTSKReaderTypesettingPipeline, MTSKTextReadTV, MTSKChapterTitleBlock,
//  ReaderViewportLayout, and ReaderScrollPageInfoOverlay against a fixed reference
//  viewport so actual-size, fit-page, and fullscreen previews match real reading 1:1.
//

import CoreText
import SwiftUI
import UIKit

enum ReaderLivePreviewMode: String, CaseIterable, Identifiable {
    case actualSize
    case fitPage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .actualSize: return "原大"
        case .fitPage: return "整页"
        }
    }
}

struct ReaderLivePreviewContext: Equatable {
    var chapterTitle: String
    var contentTitle: String?
    var bodyText: String
    var mediaHTML: String?
    var textOffset: Int
    var isSampleContent: Bool
    var referenceViewportSize: CGSize
    var referenceSafeAreaInsets: UIEdgeInsets
    var theme: ReaderThemeOption
    var dialogueHighlight: ReaderDialogueHighlightSettings
    var allowsDoubleColumn: Bool
    var turnPageType: Int
    var currentPageNumber: Int
    var totalPageCount: Int
    var bookProgress: Double
    /// 书名：用于「书名（每章首页）」页眉/页脚模块预览。
    var bookTitle: String = ""
    var chapterIndex: Int = 0
    var chapterCount: Int = 1

    static func sample(
        referenceViewportSize: CGSize,
        referenceSafeAreaInsets: UIEdgeInsets,
        theme: ReaderThemeOption,
        allowsDoubleColumn: Bool = false,
        turnPageType: Int = 0
    ) -> ReaderLivePreviewContext {
        let sampleBody = """
        暮色沿着青石长街缓缓漫开，檐下灯笼逐一亮起，暖黄的光晕落在微湿的石板路上，将远处的山影衬得愈发深沉。

        “雨快来了，先在廊下避一避吧。”沈砚收起手里的竹伞，轻声说道，“前头那段山路泥滑，天黑之前赶不到驿站，不如等云气散些再走。”

        风从竹林深处穿过来，吹得纸窗微微作响。案上的茶汤尚带着余温，翻开的旧书停在第七章，字里行间仍留着前人朱笔批注的痕迹。窗外细雨初落，敲在芭蕉叶上沙沙有声，屋内却格外安静，正好借着这一盏灯火细细品读。

        过了半晌，雨势渐稳，远处钟楼传来低沉的报时声。两人各自拾起行囊，相视一笑，推开木门步入微凉的夜色之中。石阶两旁的灯影在水洼里轻轻晃动，像是替远行的人照亮了下一段路程。
        """
        return ReaderLivePreviewContext(
            chapterTitle: "第七章 山雨欲来",
            contentTitle: "第七章 山雨欲来",
            bodyText: sampleBody,
            mediaHTML: nil,
            textOffset: 0,
            isSampleContent: true,
            referenceViewportSize: referenceViewportSize,
            referenceSafeAreaInsets: referenceSafeAreaInsets,
            theme: theme,
            dialogueHighlight: .init(),
            allowsDoubleColumn: allowsDoubleColumn,
            turnPageType: turnPageType,
            currentPageNumber: 1,
            totalPageCount: 6,
            bookProgress: 0.368,
            bookTitle: "红笺旧事",
            chapterIndex: 6,
            chapterCount: 24
        )
    }
    /// Resolves a valid positive preview viewport size without imposing artificial
    /// portrait clamps (e.g. iPhone landscape 852×393 stays 852×393, never clamped to 480).
    @MainActor
    static func resolvedReferenceSize(
        _ proposed: CGSize,
        fallback: CGSize? = nil
    ) -> CGSize {
        if proposed.width.isFinite, proposed.height.isFinite,
           proposed.width > 0, proposed.height > 0 {
            return proposed
        }
        if let fallback, fallback.width.isFinite, fallback.height.isFinite,
           fallback.width > 0, fallback.height > 0 {
            return fallback
        }
        let current = WindowMetrics.current.size
        if current.width.isFinite, current.height.isFinite,
           current.width > 0, current.height > 0 {
            return current
        }
        return WindowMetrics.fallback.size
    }
}

// MARK: - 3-Tier Invalidation Planner (Overlay-Only / Geometry Re-Slice / Full Text Rebuild)

enum ReaderPreviewFocusMode: Equatable, Hashable, Sendable {
    /// Editor preview keeps chapter page 0 fixed across all tabs.
    case chapterStart
    /// Fullscreen preview focuses the page covering `context.textOffset`.
    case readingAnchor

    init(isFullscreen: Bool) {
        self = isFullscreen ? .readingAnchor : .chapterStart
    }

    var prioritizesChapterStart: Bool {
        self == .chapterStart
    }
}

struct ReaderPreviewColorSignature: Equatable, Hashable, Sendable {
    let r: Int
    let g: Int
    let b: Int
    let a: Int
    let themeID: String

    init(color: UIColor, themeID: String) {
        var rf: CGFloat = 0
        var gf: CGFloat = 0
        var bf: CGFloat = 0
        var af: CGFloat = 0
        if color.getRed(&rf, green: &gf, blue: &bf, alpha: &af) {
            self.r = Int((rf * 1000).rounded())
            self.g = Int((gf * 1000).rounded())
            self.b = Int((bf * 1000).rounded())
            self.a = Int((af * 1000).rounded())
        } else {
            var white: CGFloat = 0
            if color.getWhite(&white, alpha: &af) {
                let w = Int((white * 1000).rounded())
                self.r = w
                self.g = w
                self.b = w
                self.a = Int((af * 1000).rounded())
            } else {
                self.r = -1
                self.g = -1
                self.b = -1
                self.a = -1
            }
        }
        self.themeID = themeID
    }
}

/// Tier 1 key: changes here require rebuilding `NSAttributedString` and/or chapter title text, then preview slicing.
struct ReaderPreviewTypographyTextKey: Equatable, Hashable, Sendable {
    let fontName: String
    let fontSize: Double
    let fontWeight: Double
    let lineSpacing: Double
    let paragraphSpacing: Double
    let wordSpacing: Double
    let headIndentCharacters: Double
    let alignmentRaw: Int
    let typesetStyleRaw: Int
    let titleAlignmentRaw: Int
    let titleFontSizeOffset: Double
    let titleFontWeight: Double
    let titleLineSpacing: Double
    let titleTopSpacing: Double
    let titleBottomSpacing: Double
    let titleWordSpacing: Double
    let dialogueHighlight: ReaderDialogueHighlightSettings
    let textColor: ReaderPreviewColorSignature
    let chapterTitle: String
    let contentTitle: String
    let bodyText: String
    let mediaHTML: String

    init(draft: ReaderLayoutPreferences, context: ReaderLivePreviewContext) {
        self.fontName = draft.fontName
        self.fontSize = draft.fontSize
        self.fontWeight = draft.fontWeight
        self.lineSpacing = draft.lineSpacing
        self.paragraphSpacing = draft.paragraphSpacing
        self.wordSpacing = draft.wordSpacing
        self.headIndentCharacters = draft.headIndentCharacters
        self.alignmentRaw = draft.alignmentRaw
        self.typesetStyleRaw = draft.typesetStyleRaw
        self.titleAlignmentRaw = draft.titleAlignmentRaw
        self.titleFontSizeOffset = draft.titleFontSizeOffset
        self.titleFontWeight = draft.titleFontWeight
        self.titleLineSpacing = draft.titleLineSpacing
        self.titleTopSpacing = draft.titleTopSpacing
        self.titleBottomSpacing = draft.titleBottomSpacing
        self.titleWordSpacing = draft.titleWordSpacing
        self.dialogueHighlight = context.dialogueHighlight
        self.textColor = ReaderPreviewColorSignature(
            color: UIColor(context.theme.textColor),
            themeID: context.theme.id
        )
        self.chapterTitle = context.chapterTitle
        self.contentTitle = context.contentTitle ?? ""
        self.bodyText = context.bodyText
        self.mediaHTML = context.mediaHTML ?? ""
    }
}

/// Tier 2 key: changes here recompute `ReaderViewportLayout` and only re-slice if body/column geometry or slice coverage changed.
struct ReaderPreviewViewportGeometryKey: Equatable, Hashable, Sendable {
    let viewportWidthHalfPt: Int
    let viewportHeightHalfPt: Int
    let safeTopHalfPt: Int
    let safeBottomHalfPt: Int
    let safeLeftHalfPt: Int
    let safeRightHalfPt: Int
    let horizontalPadding: Double
    let topMargin: Double
    let bottomMargin: Double
    let widgetTitleTop: Double
    let widgetBottom: Double
    let effectiveWidgetTitleLeft: Double
    let effectiveWidgetLeft: Double
    let effectiveWidgetRight: Double
    let showChapterTitle: Bool
    let showChapterProgress: Bool
    let showBookProgress: Bool
    let showTime: Bool
    let showBatteryView: Bool
    let showBatteryLabel: Bool
    let headerFontSize: Double
    let footerFontSize: Double
    /// 页眉 / 页脚四槽位模块：决定栏的真实高度与显示内容，变化时需要重新计算视口布局。
    let pageInfoBars: ReaderPageInfoBars
    let allowsDoubleColumn: Bool
    let turnPageType: Int
    let focusMode: ReaderPreviewFocusMode

    var isScrollMode: Bool {
        turnPageType == 3
    }

    init(
        draft: ReaderLayoutPreferences,
        context: ReaderLivePreviewContext,
        referenceSize: CGSize,
        focusMode: ReaderPreviewFocusMode
    ) {
        self.viewportWidthHalfPt = Int((referenceSize.width * 2).rounded())
        self.viewportHeightHalfPt = Int((referenceSize.height * 2).rounded())
        self.safeTopHalfPt = Int((context.referenceSafeAreaInsets.top * 2).rounded())
        self.safeBottomHalfPt = Int((context.referenceSafeAreaInsets.bottom * 2).rounded())
        self.safeLeftHalfPt = Int((context.referenceSafeAreaInsets.left * 2).rounded())
        self.safeRightHalfPt = Int((context.referenceSafeAreaInsets.right * 2).rounded())
        self.horizontalPadding = draft.horizontalPadding
        self.topMargin = draft.topMargin
        self.bottomMargin = draft.bottomMargin
        self.widgetTitleTop = draft.widgetTitleTop
        self.widgetBottom = draft.widgetBottom
        self.effectiveWidgetTitleLeft = draft.effectiveWidgetTitleLeft
        self.effectiveWidgetLeft = draft.effectiveWidgetLeft
        self.effectiveWidgetRight = draft.effectiveWidgetRight
        self.showChapterTitle = draft.showChapterTitle
        self.showChapterProgress = draft.showChapterProgress
        self.showBookProgress = draft.showBookProgress
        self.showTime = draft.showTime
        self.showBatteryView = draft.showBatteryView
        self.showBatteryLabel = draft.showBatteryLabel
        self.headerFontSize = draft.headerFontSize
        self.footerFontSize = draft.footerFontSize
        self.pageInfoBars = draft.pageInfoBars
        self.allowsDoubleColumn = context.allowsDoubleColumn
        self.turnPageType = context.turnPageType
        self.focusMode = focusMode
    }
}

struct ReaderLivePreviewRenderState: Equatable {
    let textKey: ReaderPreviewTypographyTextKey
    let geometryKey: ReaderPreviewViewportGeometryKey
    let viewportLayout: ReaderViewportLayout
    let isPartial: Bool
    let maxSlicedUTF16Offset: Int
}

enum ReaderLivePreviewInvalidationAction: Equatable {
    /// Only overlay/chrome properties changed (or widget/toggle tweaks that kept body & column geometry intact).
    /// Apply `viewportLayout` synchronously on MainActor with zero typesetting and zero background task.
    case overlayOnly(viewportLayout: ReaderViewportLayout)
    /// Body container / column geometry or required slice coverage changed while text typography is unchanged.
    /// Re-slice on background task reusing the cached `NSAttributedString`.
    case resliceOnly(viewportLayout: ReaderViewportLayout)
    /// Text typography, chapter content, dialogue highlight, or text color changed (or refined/media width changed).
    /// Rebuild `NSAttributedString` and slice on background task.
    case fullRebuild(viewportLayout: ReaderViewportLayout)
}

/// Pure, testable invalidation planner distinguishing overlay-only vs geometry-only vs full-text rebuilds.
struct ReaderLivePreviewInvalidationPlanner {
    /// Returns the slice coverage guaranteed by a newly scheduled background render task
    /// for `(context, focusMode)`. Chapter-start tasks only promise page 0 (offset 0),
    /// whereas reading-anchor tasks promise slicing past `context.textOffset`.
    private static func promisedCoverage(
        for context: ReaderLivePreviewContext,
        focusMode: ReaderPreviewFocusMode
    ) -> (isPartial: Bool, maxSlicedUTF16Offset: Int) {
        let totalUTF16 = context.bodyText.utf16.count
        guard totalUTF16 > 0 else {
            return (isPartial: false, maxSlicedUTF16Offset: 0)
        }
        if focusMode.prioritizesChapterStart {
            return (isPartial: true, maxSlicedUTF16Offset: 1)
        }
        let clampedTarget = min(max(0, context.textOffset), totalUTF16 - 1)
        let exclusiveEnd = clampedTarget + 1
        return (isPartial: exclusiveEnd < totalUTF16, maxSlicedUTF16Offset: exclusiveEnd)
    }

    static func plan(
        previous: ReaderLivePreviewRenderState?,
        draft: ReaderLayoutPreferences,
        context: ReaderLivePreviewContext,
        referenceSize: CGSize,
        focusMode: ReaderPreviewFocusMode = .chapterStart
    ) -> (action: ReaderLivePreviewInvalidationAction, nextState: ReaderLivePreviewRenderState) {
        let nextTextKey = ReaderPreviewTypographyTextKey(draft: draft, context: context)
        let nextGeometryKey = ReaderPreviewViewportGeometryKey(
            draft: draft,
            context: context,
            referenceSize: referenceSize,
            focusMode: focusMode
        )
        let nextLayout = ReaderViewportLayout.make(
            for: draft,
            bounds: CGRect(origin: .zero, size: referenceSize),
            safeAreaInsets: context.referenceSafeAreaInsets,
            allowsDoubleColumn: context.allowsDoubleColumn,
            isScroll: context.turnPageType == 3
        )
        let promised = promisedCoverage(for: context, focusMode: nextGeometryKey.focusMode)

        guard let previous else {
            let nextState = ReaderLivePreviewRenderState(
                textKey: nextTextKey,
                geometryKey: nextGeometryKey,
                viewportLayout: nextLayout,
                isPartial: promised.isPartial,
                maxSlicedUTF16Offset: promised.maxSlicedUTF16Offset
            )
            return (.fullRebuild(viewportLayout: nextLayout), nextState)
        }

        if previous.textKey != nextTextKey {
            let nextState = ReaderLivePreviewRenderState(
                textKey: nextTextKey,
                geometryKey: nextGeometryKey,
                viewportLayout: nextLayout,
                isPartial: promised.isPartial,
                maxSlicedUTF16Offset: promised.maxSlicedUTF16Offset
            )
            return (.fullRebuild(viewportLayout: nextLayout), nextState)
        }

        let prevCol = previous.viewportLayout.columnSize
        let nextCol = nextLayout.columnSize
        let columnWidthChanged = abs(prevCol.width - nextCol.width) > 0.01
        let columnHeightChanged = abs(prevCol.height - nextCol.height) > 0.01
        let prevSafe = ReaderTypographyLimits.safeTitleSpacings(
            top: draft.titleTopSpacing,
            bottom: draft.titleBottomSpacing,
            availableHeight: previous.viewportLayout.titleSpacingReferenceHeight,
            maxNegativeTopSpacing: previous.geometryKey.isScrollMode ? 0 : previous.viewportLayout.maxTitleUpwardShift
        )
        let nextSafe = ReaderTypographyLimits.safeTitleSpacings(
            top: draft.titleTopSpacing,
            bottom: draft.titleBottomSpacing,
            availableHeight: nextLayout.titleSpacingReferenceHeight,
            maxNegativeTopSpacing: nextGeometryKey.isScrollMode ? 0 : nextLayout.maxTitleUpwardShift
        )
        let effectiveTitleSpacingsChanged = abs(prevSafe.top - nextSafe.top) > 0.01
            || abs(prevSafe.bottom - nextSafe.bottom) > 0.01
        let hasChapterTitle = !ReaderInlineMedia.displayTitle(
            contentTitle: context.contentTitle ?? "",
            chapterTitle: context.chapterTitle
        ).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let headingAnchorOffsetChanged = hasChapterTitle
            && !nextGeometryKey.isScrollMode
            && abs(previous.viewportLayout.chapterHeadingAnchorOffset - nextLayout.chapterHeadingAnchorOffset) > 0.01
        let doubleColumnChanged = previous.viewportLayout.isDoubleColumn != nextLayout.isDoubleColumn
        let scrollModeChanged = previous.geometryKey.isScrollMode != nextGeometryKey.isScrollMode
        let totalUTF16 = context.bodyText.utf16.count
        let clampedTarget = totalUTF16 > 0 ? min(max(0, context.textOffset), totalUTF16 - 1) : 0
        let needsFurtherSlicing = totalUTF16 > 0
            && previous.isPartial
            && !nextGeometryKey.focusMode.prioritizesChapterStart
            && clampedTarget >= previous.maxSlicedUTF16Offset

        let needsReslice = columnWidthChanged
            || columnHeightChanged
            || effectiveTitleSpacingsChanged
            || headingAnchorOffsetChanged
            || doubleColumnChanged
            || scrollModeChanged
            || needsFurtherSlicing

        if !needsReslice {
            let nextState = ReaderLivePreviewRenderState(
                textKey: nextTextKey,
                geometryKey: nextGeometryKey,
                viewportLayout: nextLayout,
                isPartial: previous.isPartial,
                maxSlicedUTF16Offset: previous.maxSlicedUTF16Offset
            )
            return (.overlayOnly(viewportLayout: nextLayout), nextState)
        }

        let canReuse = MTSKReaderTypesettingPipeline.canReuseAttributedString(
            typesetStyle: draft.typesetStyle,
            hasMediaHTML: !(context.mediaHTML ?? "").isEmpty,
            previousColumnSize: prevCol,
            nextColumnSize: nextCol
        )
        let nextState = ReaderLivePreviewRenderState(
            textKey: nextTextKey,
            geometryKey: nextGeometryKey,
            viewportLayout: nextLayout,
            isPartial: promised.isPartial,
            maxSlicedUTF16Offset: promised.maxSlicedUTF16Offset
        )
        if canReuse {
            return (.resliceOnly(viewportLayout: nextLayout), nextState)
        } else {
            return (.fullRebuild(viewportLayout: nextLayout), nextState)
        }
    }
}

// MARK: - Live Preview View

struct ReaderLivePreviewView: View {
    let context: ReaderLivePreviewContext
    let draft: ReaderLayoutPreferences
    let activeSection: ReaderTypographySection
    let mode: ReaderLivePreviewMode
    let activeGuide: ReaderPreviewGuideKind?
    let appearanceLibrary: ReaderAppearanceLibrary
    var isFullscreen: Bool = false

    @Environment(\.windowMetrics) private var windowMetrics

    @State private var renderedOutput: MTSKReaderTypesettingOutput?
    @State private var showsInitialRenderPlaceholder = false
    @State private var committedRenderState: ReaderLivePreviewRenderState?
    @State private var inFlightRenderState: ReaderLivePreviewRenderState?
    @State private var latestOverlayLayout: ReaderViewportLayout?
    @State private var latestRequestID: UInt64 = 0
    @State private var renderTask: Task<Void, Never>?
    @State private var userPanOffset: CGSize = .zero
    @GestureState private var activeDragTranslation: CGSize = .zero

    private static let coalesceDebounceNs: UInt64 = 50_000_000

    private var focusMode: ReaderPreviewFocusMode {
        ReaderPreviewFocusMode(isFullscreen: isFullscreen)
    }

    static func effectiveTopElementVisibility(
        for pageModel: MTSKPageViewModel?,
        visibility: ReaderPageInfoVisibility,
        viewportLayout: ReaderViewportLayout,
        isScrollMode: Bool,
        isFullscreen: Bool = false,
        activeSection: ReaderTypographySection = .body
    ) -> (pageInfoVisibility: ReaderPageInfoVisibility, showsChapterHeading: Bool) {
        guard let pageModel else { return (visibility, false) }
        let headingMetrics: (topSpacing: CGFloat, textHeight: CGFloat, bottomSpacing: CGFloat, totalHeight: CGFloat)?
        if let block = pageModel.titleBlock, pageModel.pageIndex == 0 {
            if isScrollMode {
                headingMetrics = block.textHeight > 0
                    ? (block.topSpacing, block.textHeight, block.bottomSpacing, block.height)
                    : nil
            } else {
                let resolved = block.resolvedMetrics(maxHeight: max(viewportLayout.columnSize.height, 0))
                headingMetrics = resolved.textHeight > 0 ? resolved : nil
            }
        } else {
            headingMetrics = nil
        }
        let hasHeading = headingMetrics != nil

        if isFullscreen {
            guard !isScrollMode else { return (visibility, hasHeading) }
            // 全屏预览按真实阅读页规则解析页眉模块：
            // - 书名仅在章首页显示；
            // - 同侧有书名时章首页只显示书名，其余页显示章节标题；
            // - 整栏没有书名且章首页实际显示章首大标题时，隐藏章节标题避免与正文大标题重复。
            var effective = visibility
            var bars = visibility.pageInfoBars
            let isFirstPage = pageModel.pageIndex == 0
            let barHasBookTitle = bars.headerContains(.bookTitle)
            let hidesChapterTitleForHeading = isFirstPage && hasHeading && !barHasBookTitle
            func visibleOnThisPage(_ kinds: [ReaderPageInfoModuleKind]) -> [ReaderPageInfoModuleKind] {
                let sideHasBookTitle = kinds.contains(.bookTitle)
                return kinds.filter { kind in
                    switch kind {
                    case .bookTitle:
                        return isFirstPage
                    case .chapterTitle:
                        return !(isFirstPage && (sideHasBookTitle || hidesChapterTitleForHeading))
                    default:
                        return true
                    }
                }
            }
            bars.headerLeading = visibleOnThisPage(bars.headerLeading)
            bars.headerTrailing = visibleOnThisPage(bars.headerTrailing)
            effective.pageInfoBars = bars
            return (effective, hasHeading)
        }

        let headerText = pageModel.chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasValidHeader = visibility.pageInfoBars.headerContains(.chapterTitle)
            && !headerText.isEmpty
            && viewportLayout.title.width > 0
            && viewportLayout.title.height > 0
        guard hasValidHeader, let headingMetrics else {
            return (visibility, hasHeading)
        }

        let headingRect = CGRect(
            x: viewportLayout.body.minX,
            y: viewportLayout.chapterHeadingBaselineY + headingMetrics.topSpacing,
            width: viewportLayout.columnSize.width,
            height: headingMetrics.textHeight
        )
        guard viewportLayout.title.intersects(headingRect) else {
            return (visibility, true)
        }

        if activeSection == .header {
            return (visibility, false)
        }
        return (visibility.hidingHeaderChapterTitle(), true)
    }

    static func actualSizeTitleDefaultTopY(layout: ReaderViewportLayout, topSpacing: CGFloat?) -> CGFloat {
        let headingTopY = layout.chapterHeadingBaselineY + min(0, topSpacing ?? 0)
        return max(0, headingTopY - 14)
    }

    static func effectiveTitleGuideMetrics(
        titleBlock: MTSKChapterTitleBlock?,
        draft: ReaderLayoutPreferences,
        layout: ReaderViewportLayout,
        isScrollMode: Bool
    ) -> (topSpacing: CGFloat, textHeight: CGFloat, bottomSpacing: CGFloat, totalHeight: CGFloat) {
        if let titleBlock {
            if isScrollMode {
                return (titleBlock.topSpacing, titleBlock.textHeight, titleBlock.bottomSpacing, titleBlock.height)
            }
            return titleBlock.resolvedMetrics(maxHeight: max(layout.columnSize.height, 0))
        }
        let spacings = ReaderTypographyLimits.safeTitleSpacings(
            top: draft.titleTopSpacing,
            bottom: draft.titleBottomSpacing,
            availableHeight: layout.titleSpacingReferenceHeight,
            maxNegativeTopSpacing: isScrollMode ? 0 : layout.maxTitleUpwardShift
        )
        return (spacings.top, 0, spacings.bottom, 0)
    }

    static func canvasPresentation(
        isFullscreen: Bool,
        mode: ReaderLivePreviewMode,
        containerSize: CGSize,
        referenceSize: CGSize
    ) -> (scale: CGFloat, padding: CGFloat, cornerRadius: CGFloat, usesAutoFocusPan: Bool) {
        if isFullscreen {
            return (scale: 1, padding: 0, cornerRadius: 0, usesAutoFocusPan: false)
        }
        switch mode {
        case .fitPage:
            let pad: CGFloat = 12
            let availW = max(1, containerSize.width - pad * 2)
            let availH = max(1, containerSize.height - pad * 2)
            let scale = min(availW / max(1, referenceSize.width), availH / max(1, referenceSize.height))
            return (scale: scale, padding: pad, cornerRadius: 10, usesAutoFocusPan: false)
        case .actualSize:
            return (scale: 1, padding: 0, cornerRadius: 0, usesAutoFocusPan: true)
        }
    }

    private var referenceSize: CGSize {
        ReaderLivePreviewContext.resolvedReferenceSize(
            context.referenceViewportSize,
            fallback: windowMetrics.size
        )
    }

    private var inputTrigger: PreviewInputTrigger {
        PreviewInputTrigger(
            textKey: ReaderPreviewTypographyTextKey(draft: draft, context: context),
            geometryKey: ReaderPreviewViewportGeometryKey(
                draft: draft,
                context: context,
                referenceSize: referenceSize,
                focusMode: focusMode
            ),
            headerFontWeight: draft.headerFontWeight,
            footerFontWeight: draft.footerFontWeight,
            textOffset: context.textOffset
        )
    }

    var body: some View {
        GeometryReader { geometry in
            let containerSize = geometry.size
            ZStack {
                previewBackdrop

                if let output = renderedOutput {
                    let resolvedPage = selectPage(from: output)
                    let canvas = MTSKPreviewPageCanvasView(
                        referenceSize: referenceSize,
                        safeAreaInsets: context.referenceSafeAreaInsets,
                        theme: context.theme,
                        draft: draft,
                        output: output,
                        pageModel: resolvedPage.model,
                        displayPageIndex: resolvedPage.pageIndex,
                        displayTotalPages: resolvedPage.totalPages,
                        bookProgress: context.bookProgress,
                        bookTitle: context.bookTitle,
                        chapterIndex: context.chapterIndex,
                        chapterCount: context.chapterCount,
                        isScrollMode: context.turnPageType == 3,
                        isFullscreen: isFullscreen,
                        activeSection: activeSection,
                        activeGuide: activeGuide,
                        appearanceLibrary: appearanceLibrary
                    )
                    .frame(width: referenceSize.width, height: referenceSize.height)

                    let presentation = Self.canvasPresentation(
                        isFullscreen: isFullscreen,
                        mode: mode,
                        containerSize: containerSize,
                        referenceSize: referenceSize
                    )
                    if isFullscreen {
                        canvas
                            .frame(width: containerSize.width, height: containerSize.height, alignment: .topLeading)
                    } else if mode == .fitPage {
                        canvas
                            .scaleEffect(presentation.scale, anchor: .center)
                            .frame(
                                width: referenceSize.width * presentation.scale,
                                height: referenceSize.height * presentation.scale
                            )
                            .clipShape(RoundedRectangle(cornerRadius: presentation.cornerRadius, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: presentation.cornerRadius, style: .continuous)
                                    .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                            )
                            .shadow(color: Color.black.opacity(0.18), radius: 8, y: 3)
                    } else {
                        let baseOffset = computeActualSizeOffset(
                            containerSize: containerSize,
                            output: output,
                            pageModel: resolvedPage.model
                        )
                        let combinedOffset = clampedActualOffset(
                            CGSize(
                                width: baseOffset.width + userPanOffset.width + activeDragTranslation.width,
                                height: baseOffset.height + userPanOffset.height + activeDragTranslation.height
                            ),
                            containerSize: containerSize
                        )
                        canvas
                            .frame(width: containerSize.width, height: containerSize.height, alignment: .topLeading)
                            .offset(combinedOffset)
                            .clipped()
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 6)
                                    .updating($activeDragTranslation) { value, state, _ in
                                        state = value.translation
                                    }
                                    .onEnded { value in
                                        let proposed = CGSize(
                                            width: baseOffset.width + userPanOffset.width + value.translation.width,
                                            height: baseOffset.height + userPanOffset.height + value.translation.height
                                        )
                                        let clamped = clampedActualOffset(proposed, containerSize: containerSize)
                                        userPanOffset = CGSize(
                                            width: clamped.width - baseOffset.width,
                                            height: clamped.height - baseOffset.height
                                        )
                                    }
                            )
                    }
                } else {
                    ZStack {
                        context.theme.fallbackBackgroundColor
                        // 首次排版在后台进行；延迟显示占位，避免快速渲染时闪一下加载圈。
                        if showsInitialRenderPlaceholder {
                            VStack(spacing: 8) {
                                ProgressView()
                                    .progressViewStyle(.circular)
                                    .tint(context.theme.subTextColor)
                                Text("正在排版预览…")
                                    .appChromeFont(size: 12, weight: .medium)
                                    .foregroundStyle(context.theme.subTextColor)
                            }
                            .allowsHitTesting(false)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("正在排版预览")
                            .accessibilityIdentifier("reader.preview.rendering")
                        }
                    }
                }

                if !isFullscreen && context.isSampleContent {
                    VStack {
                        HStack {
                            Spacer()
                            Text("示例内容")
                                .appChromeFont(size: 11, weight: .medium)
                                .foregroundStyle(context.theme.textColor.opacity(0.78))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(context.theme.fallbackBackgroundColor.opacity(0.86))
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .stroke(context.theme.textColor.opacity(0.18), lineWidth: 0.6)
                                )
                                .padding(8)
                                .accessibilityIdentifier("reader.preview.sampleBadge")
                        }
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(width: containerSize.width, height: containerSize.height)
            .clipped()
        }
        .onAppear {
            handleInputChange()
        }
        .task(id: renderedOutput == nil) {
            guard renderedOutput == nil else {
                if showsInitialRenderPlaceholder { showsInitialRenderPlaceholder = false }
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, renderedOutput == nil else { return }
            showsInitialRenderPlaceholder = true
        }
        .onChangeCompat(of: inputTrigger) { _ in
            handleInputChange()
        }
        .onChangeCompat(of: activeSection) { _ in
            userPanOffset = .zero
        }
        .onChangeCompat(of: activeGuide) { _ in
            userPanOffset = .zero
        }
        .onChangeCompat(of: mode) { _ in
            userPanOffset = .zero
        }
        .onDisappear {
            renderTask?.cancel()
            renderTask = nil
            inFlightRenderState = nil
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(context.isSampleContent ? "排版实时预览，示例内容" : "排版实时预览")
        .accessibilityIdentifier("reader.preview.canvas")
    }

    private var previewBackdrop: some View {
        Group {
            if !isFullscreen && mode == .fitPage {
                Color.black.opacity(context.theme.isDark ? 0.35 : 0.10)
            } else {
                context.theme.fallbackBackgroundColor
            }
        }
    }

    private func handleInputChange() {
        // If a background render is already in flight and the incoming edit is purely overlay-only
        // relative to that in-flight state, apply the overlay layout immediately without cancelling.
        if renderTask != nil, let inFlight = inFlightRenderState {
            let probe = ReaderLivePreviewInvalidationPlanner.plan(
                previous: inFlight,
                draft: draft,
                context: context,
                referenceSize: referenceSize,
                focusMode: focusMode
            )
            if case .overlayOnly(let nextLayout) = probe.action {
                latestOverlayLayout = nextLayout
                inFlightRenderState = probe.nextState
                if let current = renderedOutput,
                   abs(current.viewportLayout.columnSize.width - nextLayout.columnSize.width) <= 0.01,
                   abs(current.viewportLayout.columnSize.height - nextLayout.columnSize.height) <= 0.01,
                   abs(current.viewportLayout.chapterHeadingAnchorOffset - nextLayout.chapterHeadingAnchorOffset) <= 0.01,
                   current.viewportLayout.isDoubleColumn == nextLayout.isDoubleColumn {
                    renderedOutput = current.updatingViewportLayout(nextLayout)
                }
                return
            }
        }

        let planned = ReaderLivePreviewInvalidationPlanner.plan(
            previous: committedRenderState,
            draft: draft,
            context: context,
            referenceSize: referenceSize,
            focusMode: focusMode
        )

        switch planned.action {
        case .overlayOnly(let nextLayout):
            if renderTask != nil {
                renderTask?.cancel()
                renderTask = nil
                inFlightRenderState = nil
                latestRequestID &+= 1
            }
            latestOverlayLayout = nextLayout
            committedRenderState = planned.nextState
            if let current = renderedOutput {
                renderedOutput = current.updatingViewportLayout(nextLayout)
            }

        case .resliceOnly(let nextLayout):
            scheduleBackgroundRender(
                nextState: planned.nextState,
                overlayLayout: nextLayout,
                cachedAttributedString: renderedOutput?.attributedString
            )

        case .fullRebuild(let nextLayout):
            scheduleBackgroundRender(
                nextState: planned.nextState,
                overlayLayout: nextLayout,
                cachedAttributedString: nil
            )
        }
    }

    private func scheduleBackgroundRender(
        nextState: ReaderLivePreviewRenderState,
        overlayLayout: ReaderViewportLayout,
        cachedAttributedString: NSAttributedString?
    ) {
        renderTask?.cancel()
        latestRequestID &+= 1
        let requestID = latestRequestID
        latestOverlayLayout = overlayLayout
        inFlightRenderState = nextState

        let debounceNs: UInt64 = renderedOutput != nil ? Self.coalesceDebounceNs : 0

        let config = makeTypesettingConfig()
        let text = context.bodyText
        let mediaHTML = context.mediaHTML ?? ""
        let contentTitle = context.contentTitle ?? ""
        let chapterTitle = context.chapterTitle
        let targetOffset = context.textOffset
        let prioritizeStart = nextState.geometryKey.focusMode.prioritizesChapterStart

        renderTask = Task.detached(priority: .userInitiated) {
            if debounceNs > 0 {
                try? await Task.sleep(nanoseconds: debounceNs)
                guard !Task.isCancelled else { return }
            }
            guard let output = MTSKReaderTypesettingPipeline.renderPreview(
                text: text,
                mediaHTML: mediaHTML,
                contentTitle: contentTitle,
                chapterTitle: chapterTitle,
                config: config,
                targetUTF16Offset: targetOffset,
                prioritizeChapterStart: prioritizeStart,
                cachedAttributedString: cachedAttributedString,
                shouldCancel: { Task.isCancelled }
            ) else {
                return
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled, self.latestRequestID == requestID else { return }
                let finalLayout = self.latestOverlayLayout ?? output.viewportLayout
                let finalOutput = output.updatingViewportLayout(finalLayout)
                self.renderedOutput = finalOutput
                self.committedRenderState = ReaderLivePreviewRenderState(
                    textKey: nextState.textKey,
                    geometryKey: self.inFlightRenderState?.geometryKey ?? nextState.geometryKey,
                    viewportLayout: finalLayout,
                    isPartial: finalOutput.isPartial,
                    maxSlicedUTF16Offset: finalOutput.maxSlicedUTF16Offset
                )
                self.inFlightRenderState = nil
                self.renderTask = nil

                if !self.focusMode.prioritizesChapterStart,
                   !finalOutput.coversUTF16Offset(self.context.textOffset) {
                    self.handleInputChange()
                }
            }
        }
    }

    private func makeTypesettingConfig() -> MTSKReaderTypesettingConfig {
        MTSKReaderTypesettingConfig(
            fontName: draft.fontName,
            fontSize: CGFloat(draft.fontSize),
            lineSpacing: CGFloat(draft.lineSpacing),
            alignmentRaw: draft.alignmentRaw,
            typography: draft.typographySettings,
            typesetStyle: draft.typesetStyle,
            textColor: UIColor(context.theme.textColor),
            dialogueHighlight: context.dialogueHighlight,
            allowsDoubleColumn: context.allowsDoubleColumn,
            turnPageType: context.turnPageType,
            viewportBounds: CGRect(origin: .zero, size: referenceSize),
            safeAreaInsets: context.referenceSafeAreaInsets,
            horizontalPadding: CGFloat(draft.horizontalPadding),
            topMargin: CGFloat(draft.topMargin),
            bottomMargin: CGFloat(draft.bottomMargin),
            widgetInsets: draft.widgetInsets,
            pageInfoVisibility: draft.pageInfoVisibility
        )
    }

    private struct ResolvedPreviewPage {
        let model: MTSKPageViewModel?
        let pageIndex: Int
        let totalPages: Int
    }

    private func selectPage(from output: MTSKReaderTypesettingOutput) -> ResolvedPreviewPage {
        let prioritizeStart = focusMode.prioritizesChapterStart
        if !output.pageModels.isEmpty {
            let targetIndex: Int
            if prioritizeStart {
                targetIndex = 0
            } else {
                targetIndex = MTSKReaderTypesettingPipeline.pageIndex(
                    forUTF16Offset: context.textOffset,
                    in: output.pageModels
                )
            }
            let clamped = min(max(targetIndex, 0), output.pageModels.count - 1)
            let displayTotal = (output.isPartial || context.isSampleContent)
                ? max(context.totalPageCount, output.pageModels.count)
                : output.pageModels.count
            return ResolvedPreviewPage(
                model: output.pageModels[clamped],
                pageIndex: clamped,
                totalPages: displayTotal
            )
        }

        // Scroll mode: synthesize a page model from the matching text slice.
        if !output.slices.isEmpty {
            let sliceIndex: Int
            if prioritizeStart {
                sliceIndex = 0
            } else {
                sliceIndex = MTSKReaderTypesettingPipeline.pageIndex(
                    forUTF16Offset: context.textOffset,
                    in: output.pageRanges
                )
            }
            let clamped = min(max(sliceIndex, 0), output.slices.count - 1)
            let slice = output.slices[clamped]
            let displayTitle = ReaderInlineMedia.displayTitle(
                contentTitle: context.contentTitle ?? "",
                chapterTitle: context.chapterTitle
            )
            let synthetic = MTSKPageViewModel(
                chapterIndex: 0,
                chapterTitle: displayTitle,
                titleMediaSource: context.contentTitle ?? "",
                pageIndex: clamped,
                totalPages: output.slices.count,
                attributedString: slice.attributedString,
                sourceUTF16Range: slice.sourceUTF16Range,
                titleBlock: clamped == 0 ? output.titleBlock : nil
            )
            let displayTotal = (output.isPartial || context.isSampleContent)
                ? max(context.totalPageCount, output.slices.count)
                : output.slices.count
            return ResolvedPreviewPage(model: synthetic, pageIndex: clamped, totalPages: displayTotal)
        }

        return ResolvedPreviewPage(
            model: nil,
            pageIndex: max(0, context.currentPageNumber - 1),
            totalPages: max(1, context.totalPageCount)
        )
    }

    private func computeActualSizeOffset(
        containerSize: CGSize,
        output: MTSKReaderTypesettingOutput,
        pageModel: MTSKPageViewModel?
    ) -> CGSize {
        let layout = output.viewportLayout
        let maxOffsetX = max(0, referenceSize.width - containerSize.width)
        let offsetX: CGFloat = maxOffsetX > 0 ? -(maxOffsetX / 2) : (containerSize.width - referenceSize.width) / 2

        let maxScrollY = max(0, referenceSize.height - containerSize.height)
        guard maxScrollY > 0 else {
            return CGSize(width: offsetX, height: (containerSize.height - referenceSize.height) / 2)
        }

        let targetTopY: CGFloat
        if activeGuide == .topMargin || activeGuide == .headerMargins || activeSection == .header {
            targetTopY = 0
        } else if activeGuide == .bottomMargin || activeGuide == .footerMargins || activeSection == .footer {
            targetTopY = maxScrollY
        } else if activeSection == .title {
            let metrics = pageModel?.titleBlock.map { block in
                context.turnPageType == 3
                    ? (topSpacing: block.topSpacing, textHeight: block.textHeight, bottomSpacing: block.bottomSpacing, totalHeight: block.height)
                    : block.resolvedMetrics(maxHeight: max(layout.columnSize.height, 0))
            }
            if activeGuide == .titleTopSpacing, let metrics, metrics.textHeight > 0 {
                let junctionY = layout.chapterHeadingBaselineY + metrics.topSpacing
                targetTopY = junctionY - containerSize.height * 0.35
            } else if activeGuide == .titleBottomSpacing, let metrics, metrics.textHeight > 0 {
                // Keep heading last line + first paragraph start centered in the preview viewport.
                let junctionY = layout.body.minY + metrics.totalHeight
                targetTopY = junctionY - containerSize.height * 0.48
            } else {
                targetTopY = Self.actualSizeTitleDefaultTopY(layout: layout, topSpacing: metrics?.topSpacing)
            }
        } else {
            // Body tab: focus around the current reading anchor within the page.
            let anchorFraction = anchorFractionInPage(pageModel: pageModel)
            let anchorY = layout.body.minY + layout.body.height * anchorFraction
            targetTopY = anchorY - containerSize.height * 0.25
        }

        let clampedY = min(max(targetTopY, 0), maxScrollY)
        return CGSize(width: offsetX, height: -clampedY)
    }

    private func anchorFractionInPage(pageModel: MTSKPageViewModel?) -> CGFloat {
        guard let pageModel else { return 0 }
        let range = pageModel.sourceUTF16Range
        let inLeft = range.length > 0 && NSLocationInRange(context.textOffset, range)
        let inRight = pageModel.secondarySourceUTF16Range.map { $0.length > 0 && NSLocationInRange(context.textOffset, $0) } ?? false
        guard inLeft || inRight, range.length > 0 else { return 0 }
        let localOffset = max(0, min(context.textOffset - range.location, range.length))
        return CGFloat(localOffset) / CGFloat(range.length)
    }

    private func clampedActualOffset(_ proposed: CGSize, containerSize: CGSize) -> CGSize {
        let minX: CGFloat
        let maxX: CGFloat
        if referenceSize.width > containerSize.width {
            minX = containerSize.width - referenceSize.width
            maxX = 0
        } else {
            let centered = (containerSize.width - referenceSize.width) / 2
            minX = centered
            maxX = centered
        }

        let minY: CGFloat
        let maxY: CGFloat
        if referenceSize.height > containerSize.height {
            minY = containerSize.height - referenceSize.height
            maxY = 0
        } else {
            let centered = (containerSize.height - referenceSize.height) / 2
            minY = centered
            maxY = centered
        }

        return CGSize(
            width: min(max(proposed.width, minX), maxX),
            height: min(max(proposed.height, minY), maxY)
        )
    }
}

private struct PreviewInputTrigger: Equatable {
    let textKey: ReaderPreviewTypographyTextKey
    let geometryKey: ReaderPreviewViewportGeometryKey
    let headerFontWeight: Double
    let footerFontWeight: Double
    let textOffset: Int
}

// MARK: - Fullscreen Preview Overlay

struct ReaderFullscreenPreviewOverlay: View {
    let context: ReaderLivePreviewContext
    let draft: ReaderLayoutPreferences
    let activeSection: ReaderTypographySection
    let appearanceLibrary: ReaderAppearanceLibrary
    let onDismiss: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ReaderLivePreviewView(
                context: context,
                draft: draft,
                activeSection: activeSection,
                mode: .actualSize,
                activeGuide: nil,
                appearanceLibrary: appearanceLibrary,
                isFullscreen: true
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(context.theme.fallbackBackgroundColor)
            .contentShape(Rectangle())
            .onTapGesture {
                onDismiss()
            }
            .ignoresSafeArea(.all)

            Button {
                AppHaptics.light()
                onDismiss()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .appChromeFont(size: 12, weight: .semibold)
                    Text("返回编辑")
                        .appChromeFont(size: 14, weight: .semibold)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.black.opacity(0.68))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(Color.white.opacity(0.22), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)
            .padding(.top, 12)
            .padding(.trailing, 16)
            .accessibilityLabel("返回编辑")
            .accessibilityIdentifier("reader.preview.fullscreenDismiss")
        }
        .transition(.opacity)
    }
}

// MARK: - Full Reference Page Canvas

private struct MTSKPreviewPageCanvasView: View {
    let referenceSize: CGSize
    let safeAreaInsets: UIEdgeInsets
    let theme: ReaderThemeOption
    let draft: ReaderLayoutPreferences
    let output: MTSKReaderTypesettingOutput
    let pageModel: MTSKPageViewModel?
    let displayPageIndex: Int
    let displayTotalPages: Int
    let bookProgress: Double
    let bookTitle: String
    /// 当前预览页所在章节序号与全书章节数：用于「全书页码」模块估算。
    let chapterIndex: Int
    let chapterCount: Int
    let isScrollMode: Bool
    let isFullscreen: Bool
    let activeSection: ReaderTypographySection
    let activeGuide: ReaderPreviewGuideKind?
    let appearanceLibrary: ReaderAppearanceLibrary

    private var previewSnapshot: ReaderPageInfoSnapshot {
        ReaderPageInfoSnapshot(clockText: "09:41", batteryLevel: 0.8)
    }

    private var chapterPageText: String {
        ReaderPageInfoText.chapterPage(pageIndex: displayPageIndex, totalPages: displayTotalPages)
    }

    private var chapterProgressText: String {
        ReaderPageInfoText.chapterProgress(pageIndex: displayPageIndex, totalPages: max(displayTotalPages, 1))
    }

    private var bookProgressText: String {
        let clamped = min(max(bookProgress.isFinite ? bookProgress : 0, 0), 1)
        return clamped.formatted(.percent.precision(.fractionLength(1)))
    }

    /// 全书页码：当前章使用真实页数，其余章节按已知章节平均页数估算（与阅读页同一口径）。
    private var bookPageText: String? {
        ReaderBookPageNumber.text(
            chapterIndex: chapterIndex,
            pageIndex: displayPageIndex,
            knownChapterPageCounts: [chapterIndex: max(displayTotalPages, 1)],
            totalChapterCount: max(chapterCount, 1)
        )
    }

    var body: some View {
        let topVisibility = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: pageModel,
            visibility: draft.pageInfoVisibility,
            viewportLayout: output.viewportLayout,
            isScrollMode: isScrollMode,
            isFullscreen: isFullscreen,
            activeSection: activeSection
        )
        ZStack(alignment: .topLeading) {
            // 1. Theme solid fallback + paper texture
            theme.fallbackBackgroundColor
            if let image = appearanceLibrary.image(for: theme) {
                ReaderBackgroundImage(
                    image: Image(uiImage: image),
                    style: theme.backgroundStyle ?? (theme.shouldTileImage ? .tile : .fill)
                )
                .opacity(theme.effectiveImageOpacity)
            }

            // 2. Real CoreText page canvas (chapter heading + left/right columns)
            if let pageModel {
                MTSKPreviewTextLayerView(
                    layout: output.viewportLayout,
                    pageModel: pageModel,
                    isScrollMode: isScrollMode,
                    showsChapterHeading: topVisibility.showsChapterHeading,
                    textColor: UIColor(theme.textColor),
                    subTextColor: UIColor(theme.subTextColor)
                )
                .frame(width: referenceSize.width, height: referenceSize.height)
            }

            // 3. Exact header & footer overlay
            ReaderScrollPageInfoOverlay(
                chapterTitle: pageModel?.chapterTitle ?? "",
                chapterPageText: chapterPageText,
                bookProgressText: bookProgressText,
                visibility: topVisibility.pageInfoVisibility,
                widgetInsets: draft.widgetInsets,
                snapshot: previewSnapshot,
                safeAreaInsets: safeAreaInsets,
                fontSize: CGFloat(draft.fontSize),
                textColor: theme.subTextColor,
                viewportLayout: output.viewportLayout,
                ignoresSafeArea: false,
                showsAccessibilityIdentifiers: false,
                chapterProgressText: chapterProgressText,
                bookTitle: bookTitle,
                bookPageText: bookPageText,
                isChapterFirstPage: displayPageIndex == 0
            )
            .frame(width: referenceSize.width, height: referenceSize.height)

            // 4. Transient margin / spacing guide overlay (only while actively adjusting)
            if let activeGuide {
                ReaderPreviewGuideOverlay(
                    guide: activeGuide,
                    referenceSize: referenceSize,
                    safeAreaInsets: safeAreaInsets,
                    layout: output.viewportLayout,
                    draft: draft,
                    titleBlock: pageModel?.titleBlock,
                    isScrollMode: isScrollMode
                )
                .frame(width: referenceSize.width, height: referenceSize.height)
                .allowsHitTesting(false)
            }
        }
        .frame(width: referenceSize.width, height: referenceSize.height)
        .clipped()
    }
}

// MARK: - UIKit CoreText Layer (MTSKTextReadTV + Chapter Heading)

private struct MTSKPreviewTextLayerView: UIViewRepresentable {
    let layout: ReaderViewportLayout
    let pageModel: MTSKPageViewModel
    let isScrollMode: Bool
    let showsChapterHeading: Bool
    let textColor: UIColor
    let subTextColor: UIColor

    func makeUIView(context: Context) -> PreviewCanvasHostView {
        PreviewCanvasHostView()
    }

    func updateUIView(_ view: PreviewCanvasHostView, context: Context) {
        view.configure(
            layout: layout,
            pageModel: pageModel,
            isScrollMode: isScrollMode,
            showsChapterHeading: showsChapterHeading,
            textColor: textColor,
            subTextColor: subTextColor
        )
    }

    final class PreviewCanvasHostView: UIView {
        private let headingLabel = UILabel()
        private let textViewL = MTSKTextReadTV()
        private let textViewR = MTSKTextReadTV()

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
            isUserInteractionEnabled = false

            headingLabel.numberOfLines = 0
            headingLabel.isHidden = true
            addSubview(headingLabel)

            textViewL.isUserInteractionEnabled = false
            addSubview(textViewL)

            textViewR.isUserInteractionEnabled = false
            textViewR.isHidden = true
            addSubview(textViewR)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(
            layout: ReaderViewportLayout,
            pageModel: MTSKPageViewModel,
            isScrollMode: Bool,
            showsChapterHeading: Bool,
            textColor: UIColor,
            subTextColor: UIColor
        ) {
            let columnSize = layout.columnSize
            let headingMetrics: (topSpacing: CGFloat, textHeight: CGFloat, bottomSpacing: CGFloat, totalHeight: CGFloat)?
            let truncatesTail: Bool
            if let block = pageModel.titleBlock, pageModel.pageIndex == 0 {
                if isScrollMode {
                    headingMetrics = block.textHeight > 0
                        ? (block.topSpacing, block.textHeight, block.bottomSpacing, block.height)
                        : nil
                    truncatesTail = false
                } else {
                    let maxHeadingHeight = max(columnSize.height, 0)
                    let resolved = block.resolvedMetrics(maxHeight: maxHeadingHeight)
                    headingMetrics = resolved.textHeight > 0 ? resolved : nil
                    truncatesTail = block.truncatesTail || resolved.textHeight < block.textHeight
                }
            } else {
                headingMetrics = nil
                truncatesTail = false
            }
            let headingHeight = headingMetrics?.totalHeight ?? 0

            if showsChapterHeading, let block = pageModel.titleBlock, let headingMetrics {
                headingLabel.attributedText = block.attributedText(truncatingTail: truncatesTail)
                headingLabel.textColor = textColor
                headingLabel.isHidden = false
                headingLabel.frame = CGRect(
                    x: layout.body.minX,
                    y: layout.chapterHeadingBaselineY + headingMetrics.topSpacing,
                    width: columnSize.width,
                    height: headingMetrics.textHeight
                )
            } else {
                headingLabel.isHidden = true
                headingLabel.attributedText = nil
            }

            textViewL.inlineMediaColor = subTextColor
            textViewL.frame = CGRect(
                x: layout.body.minX,
                y: layout.body.minY + headingHeight,
                width: columnSize.width,
                height: max(0, columnSize.height - headingHeight)
            )
            textViewL.attributedString = pageModel.attributedString

            if layout.isDoubleColumn, let rightText = pageModel.secondaryAttributedString {
                textViewR.inlineMediaColor = subTextColor
                textViewR.isHidden = false
                textViewR.frame = textViewL.frame.offsetBy(
                    dx: columnSize.width + ReaderViewportLayout.columnSpacing,
                    dy: 0
                )
                textViewR.attributedString = rightText
            } else {
                textViewR.isHidden = true
                textViewR.attributedString = nil
                textViewR.frame = .zero
            }
        }
    }
}

// MARK: - Transient Margin / Spacing Guide Overlay

private struct ReaderPreviewGuideOverlay: View {
    let guide: ReaderPreviewGuideKind
    let referenceSize: CGSize
    let safeAreaInsets: UIEdgeInsets
    let layout: ReaderViewportLayout
    let draft: ReaderLayoutPreferences
    let titleBlock: MTSKChapterTitleBlock?
    let isScrollMode: Bool

    private let guideColor = Color(red: 0.90, green: 0.34, blue: 0.24)
    private let baselineGuideColor = Color(red: 0.16, green: 0.54, blue: 0.88)

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch guide {
            case .topMargin:
                let protected = ReaderViewportLayout.protectedInsets(
                    safeAreaInsets: safeAreaInsets,
                    widgetInsets: draft.widgetInsets,
                    visibility: draft.pageInfoVisibility,
                    isScroll: false,
                    availableFooterWidth: layout.footer.width
                )
                let baselineY = protected.top
                let bandTop = min(baselineY, layout.body.minY)
                let bandHeight = abs(layout.body.minY - baselineY)
                if bandHeight > 0.5 {
                    Rectangle()
                        .fill((draft.topMargin < 0 ? baselineGuideColor : guideColor).opacity(0.14))
                        .frame(width: referenceSize.width, height: bandHeight)
                        .offset(y: bandTop)
                }
                baselineHorizontalLine(y: baselineY)
                baselineTag("默认 0")
                    .position(
                        x: max(46, referenceSize.width - 38),
                        y: baselineY <= 16 ? baselineY + 11 : max(12, baselineY - 11)
                    )
                dashedHorizontalLine(y: layout.body.minY)
                guidePill("上边距 \(signedOffsetText(draft.topMargin))")
                    .position(
                        x: referenceSize.width / 2,
                        y: min(referenceSize.height - 20, max(baselineY, layout.body.minY) + 16)
                    )

            case .bottomMargin:
                let protected = ReaderViewportLayout.protectedInsets(
                    safeAreaInsets: safeAreaInsets,
                    widgetInsets: draft.widgetInsets,
                    visibility: draft.pageInfoVisibility,
                    isScroll: false,
                    availableFooterWidth: layout.footer.width
                )
                let baselineY = referenceSize.height - protected.bottom
                let bandTop = min(baselineY, layout.body.maxY)
                let bandHeight = abs(baselineY - layout.body.maxY)
                if bandHeight > 0.5 {
                    Rectangle()
                        .fill((draft.bottomMargin < 0 ? baselineGuideColor : guideColor).opacity(0.14))
                        .frame(width: referenceSize.width, height: bandHeight)
                        .offset(y: bandTop)
                }
                baselineHorizontalLine(y: baselineY)
                baselineTag("默认 0")
                    .position(
                        x: max(46, referenceSize.width - 38),
                        y: baselineY >= referenceSize.height - 16 ? baselineY - 11 : min(referenceSize.height - 12, baselineY + 11)
                    )
                dashedHorizontalLine(y: layout.body.maxY)
                guidePill("下边距 \(signedOffsetText(draft.bottomMargin))")
                    .position(
                        x: referenceSize.width / 2,
                        y: max(20, min(baselineY, layout.body.maxY) - 16)
                    )

            case .horizontalMargin:
                let leftW = max(0, layout.body.minX)
                let rightX = layout.body.maxX
                let rightW = max(0, referenceSize.width - rightX)
                Rectangle()
                    .fill(guideColor.opacity(0.12))
                    .frame(width: leftW, height: referenceSize.height)
                Rectangle()
                    .fill(guideColor.opacity(0.12))
                    .frame(width: rightW, height: referenceSize.height)
                    .offset(x: rightX)
                dashedVerticalLine(x: layout.body.minX)
                dashedVerticalLine(x: layout.body.maxX)
                guidePill("左右边距 \(Int(draft.horizontalPadding.rounded()))")
                    .position(x: referenceSize.width / 2, y: layout.body.minY + 24)

            case .titleTopSpacing:
                let metrics = ReaderLivePreviewView.effectiveTitleGuideMetrics(
                    titleBlock: titleBlock,
                    draft: draft,
                    layout: layout,
                    isScrollMode: isScrollMode
                )
                let baselineY = layout.chapterHeadingBaselineY
                let headingTopY = baselineY + metrics.topSpacing
                let bandTop = min(baselineY, headingTopY)
                let bandHeight = abs(metrics.topSpacing)
                if bandHeight > 0.5 {
                    Rectangle()
                        .fill((metrics.topSpacing < 0 ? baselineGuideColor : guideColor).opacity(0.16))
                        .frame(width: layout.columnSize.width, height: bandHeight)
                        .offset(x: layout.body.minX, y: bandTop)
                }
                baselineHorizontalLine(y: baselineY)
                baselineTag(isScrollMode ? "默认 0" : "标题基准 0")
                    .position(
                        x: max(54, referenceSize.width - 48),
                        y: baselineY <= 16 ? baselineY + 11 : max(12, baselineY - 11)
                    )
                dashedHorizontalLine(y: headingTopY)
                guidePill("标题上间距 \(signedOffsetText(Double(metrics.topSpacing)))")
                    .position(
                        x: referenceSize.width / 2,
                        y: max(20, min(referenceSize.height - 20, max(baselineY, headingTopY) + 16))
                    )

            case .titleBottomSpacing:
                let metrics = ReaderLivePreviewView.effectiveTitleGuideMetrics(
                    titleBlock: titleBlock,
                    draft: draft,
                    layout: layout,
                    isScrollMode: isScrollMode
                )
                let gapTop = layout.chapterHeadingBaselineY + metrics.topSpacing + metrics.textHeight
                let bodyStartY = layout.body.minY + metrics.totalHeight
                let gapHeight = max(0, bodyStartY - gapTop)
                if gapHeight > 0.5 {
                    Rectangle()
                        .fill(guideColor.opacity(0.16))
                        .frame(width: layout.columnSize.width, height: gapHeight)
                        .offset(x: layout.body.minX, y: gapTop)
                }
                dashedHorizontalLine(y: gapTop)
                dashedHorizontalLine(y: bodyStartY)
                let minGapText = "\(Int(metrics.bottomSpacing.rounded()))"
                let actualGapText = "\(Int(gapHeight.rounded()))"
                let bottomGuideLabel = !isScrollMode && metrics.textHeight > 0 && gapHeight > metrics.bottomSpacing + 0.5
                    ? "标题下间距 ≥\(minGapText)（实际 \(actualGapText)）"
                    : "标题下间距 \(minGapText)"
                guidePill(bottomGuideLabel)
                    .position(x: referenceSize.width / 2, y: max(20, min(referenceSize.height - 20, gapTop + max(gapHeight / 2, 14))))

            case .headerMargins:
                let baselineY = ReaderViewportLayout.titleTopBaseline(safeAreaTop: safeAreaInsets.top)
                let offsetTop = min(baselineY, layout.title.minY)
                let offsetHeight = abs(layout.title.minY - baselineY)
                if offsetHeight > 0.5 {
                    Rectangle()
                        .fill(baselineGuideColor.opacity(0.14))
                        .frame(width: referenceSize.width, height: offsetHeight)
                        .offset(y: offsetTop)
                }
                baselineHorizontalLine(y: baselineY)
                baselineTag("安全基准 0")
                    .position(
                        x: max(54, referenceSize.width - 48),
                        y: baselineY <= 16 ? baselineY + 11 : max(12, baselineY - 11)
                    )
                Rectangle()
                    .stroke(guideColor.opacity(0.85), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .frame(width: max(1, layout.title.width), height: max(1, layout.title.height))
                    .offset(x: layout.title.minX, y: layout.title.minY)
                dashedHorizontalLine(y: layout.title.minY)
                dashedVerticalLine(x: layout.title.minX)
                guidePill("页眉 上 \(signedOffsetText(draft.widgetTitleTop)) · 左 \(Int(draft.effectiveWidgetTitleLeft.rounded()))")
                    .position(x: referenceSize.width / 2, y: min(referenceSize.height - 20, max(layout.title.maxY, baselineY) + 18))

            case .footerMargins:
                let baselineY = referenceSize.height - ReaderViewportLayout.footerBottomBaseline(safeAreaBottom: safeAreaInsets.bottom)
                let offsetTop = min(baselineY, layout.footer.maxY)
                let offsetHeight = abs(layout.footer.maxY - baselineY)
                if offsetHeight > 0.5 {
                    Rectangle()
                        .fill(baselineGuideColor.opacity(0.14))
                        .frame(width: referenceSize.width, height: offsetHeight)
                        .offset(y: offsetTop)
                }
                baselineHorizontalLine(y: baselineY)
                baselineTag("安全基准 0")
                    .position(
                        x: max(54, referenceSize.width - 48),
                        y: baselineY >= referenceSize.height - 16 ? baselineY - 11 : min(referenceSize.height - 12, baselineY + 11)
                    )
                Rectangle()
                    .stroke(guideColor.opacity(0.85), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .frame(width: max(1, layout.footer.width), height: max(1, layout.footer.height))
                    .offset(x: layout.footer.minX, y: layout.footer.minY)
                dashedHorizontalLine(y: layout.footer.maxY)
                dashedVerticalLine(x: layout.footer.minX)
                dashedVerticalLine(x: layout.footer.maxX)
                guidePill("页脚 下 \(signedOffsetText(draft.widgetBottom)) · 左 \(Int(draft.effectiveWidgetLeft.rounded())) · 右 \(Int(draft.effectiveWidgetRight.rounded()))")
                    .position(x: referenceSize.width / 2, y: max(20, min(layout.footer.minY, baselineY) - 18))
            }
        }
    }

    private func dashedHorizontalLine(y: CGFloat) -> some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: referenceSize.width, y: y))
        }
        .stroke(guideColor.opacity(0.82), style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
    }

    private func dashedVerticalLine(x: CGFloat) -> some View {
        Path { path in
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: referenceSize.height))
        }
        .stroke(guideColor.opacity(0.82), style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
    }

    private func baselineHorizontalLine(y: CGFloat) -> some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: referenceSize.width, y: y))
        }
        .stroke(baselineGuideColor.opacity(0.88), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
    }

    private func baselineTag(_ text: String) -> some View {
        Text(text)
            .appChromeFont(size: 10, weight: .semibold)
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(baselineGuideColor.opacity(0.90))
            )
    }

    private func signedOffsetText(_ value: Double) -> String {
        let rounded = Int(value.rounded())
        if rounded > 0 { return "+\(rounded)" }
        return "\(rounded)"
    }

    private func guidePill(_ text: String) -> some View {
        Text(text)
            .appChromeFont(size: 11, weight: .semibold)
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(guideColor.opacity(0.92))
            )
    }
}
