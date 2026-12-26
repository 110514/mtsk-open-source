//
//  MTSKReaderTypesettingPipeline.swift
//  mtsk
//
//  纯函数、无副作用的统一排版管线：文本构造、章首标题块测量与自适应拟合、
//  CoreText 分页/滚动切片、精排与双栏配对。
//  同时供实际阅读内核（MTSKReaderEngineHostViewController）与排版实时预览复用，
//  确保两者在字距小数精度、首行缩进、精排、对话高亮、内联媒体和章首标题上完全一致。
//

import CoreGraphics
import CoreText
import UIKit

struct MTSKReaderTypesettingConfig: Equatable, Hashable {
    var fontName: String
    var fontSize: CGFloat
    var lineSpacing: CGFloat
    var alignmentRaw: Int
    var typography: ReaderTypographySettings
    var typesetStyle: ReaderTypesetStyle
    var textColor: UIColor
    var dialogueHighlight: ReaderDialogueHighlightSettings
    var allowsDoubleColumn: Bool
    var turnPageType: Int
    var viewportBounds: CGRect
    var safeAreaInsets: UIEdgeInsets
    var horizontalPadding: CGFloat
    var topMargin: CGFloat
    var bottomMargin: CGFloat
    var widgetInsets: ReaderPageWidgetInsets
    var pageInfoVisibility: ReaderPageInfoVisibility

    init(
        fontName: String = "",
        fontSize: CGFloat = 20,
        lineSpacing: CGFloat = 10,
        alignmentRaw: Int = ReaderLayoutPreset.defaultAlignmentRaw,
        typography: ReaderTypographySettings = .standardReader,
        typesetStyle: ReaderTypesetStyle = .classic,
        textColor: UIColor = .label,
        dialogueHighlight: ReaderDialogueHighlightSettings = .init(),
        allowsDoubleColumn: Bool = false,
        turnPageType: Int = 0,
        viewportBounds: CGRect,
        safeAreaInsets: UIEdgeInsets = .zero,
        horizontalPadding: CGFloat = 20,
        topMargin: CGFloat = 40,
        bottomMargin: CGFloat = 40,
        widgetInsets: ReaderPageWidgetInsets = ReaderPageWidgetInsets(),
        pageInfoVisibility: ReaderPageInfoVisibility = ReaderPageInfoVisibility()
    ) {
        self.fontName = fontName
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.alignmentRaw = alignmentRaw
        self.typography = typography
        self.typesetStyle = typesetStyle
        self.textColor = textColor
        self.dialogueHighlight = dialogueHighlight
        self.allowsDoubleColumn = allowsDoubleColumn
        self.turnPageType = turnPageType
        self.viewportBounds = viewportBounds
        self.safeAreaInsets = safeAreaInsets
        self.horizontalPadding = horizontalPadding
        self.topMargin = topMargin
        self.bottomMargin = bottomMargin
        self.widgetInsets = widgetInsets
        self.pageInfoVisibility = pageInfoVisibility
    }

    init(
        fontName: String,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        paragraphSpacing: CGFloat,
        wordSpacing: CGFloat,
        fontWeight: Double,
        headIndentCharacters: CGFloat,
        alignment: NSTextAlignment,
        titleStyle: MTSKChapterTitleStyle,
        typesetStyle: ReaderTypesetStyle,
        textColor: UIColor,
        dialogueHighlight: ReaderDialogueHighlightSettings,
        allowsDoubleColumn: Bool,
        turnPageType: Int,
        viewportBounds: CGRect,
        safeAreaInsets: UIEdgeInsets,
        horizontalPadding: CGFloat,
        topMargin: CGFloat,
        bottomMargin: CGFloat,
        widgetInsets: ReaderPageWidgetInsets,
        pageInfoVisibility: ReaderPageInfoVisibility
    ) {
        self.init(
            fontName: fontName,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            alignmentRaw: Self.alignmentRaw(for: alignment),
            typography: ReaderTypographySettings(
                headIndentCharacters: Double(headIndentCharacters),
                fontWeight: fontWeight,
                wordSpacing: Double(wordSpacing),
                paragraphSpacing: Double(paragraphSpacing),
                titleWordSpacing: titleStyle.wordSpacing,
                titleLineSpacing: titleStyle.lineSpacing,
                titleTopSpacing: titleStyle.topSpacing,
                titleBottomSpacing: titleStyle.bottomSpacing,
                titleFontWeight: titleStyle.weight,
                titleFontSizeOffset: titleStyle.sizeOffset,
                titleAlignmentRaw: Self.titleAlignmentRaw(for: titleStyle.alignment)
            ),
            typesetStyle: typesetStyle,
            textColor: textColor,
            dialogueHighlight: dialogueHighlight,
            allowsDoubleColumn: allowsDoubleColumn,
            turnPageType: turnPageType,
            viewportBounds: viewportBounds,
            safeAreaInsets: safeAreaInsets,
            horizontalPadding: horizontalPadding,
            topMargin: topMargin,
            bottomMargin: bottomMargin,
            widgetInsets: widgetInsets,
            pageInfoVisibility: pageInfoVisibility
        )
    }

    var isScrollMode: Bool {
        turnPageType == 3
    }

    var alignment: NSTextAlignment {
        Self.textAlignment(from: alignmentRaw)
    }

    var titleStyle: MTSKChapterTitleStyle {
        MTSKChapterTitleStyle(
            sizeOffset: typography.titleFontSizeOffset,
            weight: typography.titleFontWeight,
            wordSpacing: typography.titleWordSpacing,
            lineSpacing: typography.titleLineSpacing,
            topSpacing: typography.titleTopSpacing,
            bottomSpacing: typography.titleBottomSpacing,
            alignment: Self.titleTextAlignment(from: typography.titleAlignmentRaw)
        )
    }

    static func textAlignment(from raw: Int) -> NSTextAlignment {
        switch raw {
        case 1: return .center
        case 2: return .right
        case 3: return .justified
        default: return .left
        }
    }

    static func alignmentRaw(for alignment: NSTextAlignment) -> Int {
        switch alignment {
        case .center: return 1
        case .right: return 2
        case .justified: return 3
        default: return 0
        }
    }

    static func titleTextAlignment(from raw: Int) -> NSTextAlignment {
        switch raw {
        case 1: return .center
        case 2: return .right
        default: return .left
        }
    }

    static func titleAlignmentRaw(for alignment: NSTextAlignment) -> Int {
        switch alignment {
        case .center: return 1
        case .right: return 2
        default: return 0
        }
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(fontName)
        hasher.combine(fontSize)
        hasher.combine(lineSpacing)
        hasher.combine(alignmentRaw)
        hasher.combine(typography)
        hasher.combine(typesetStyle)
        hasher.combine(textColor)
        hasher.combine(dialogueHighlight)
        hasher.combine(allowsDoubleColumn)
        hasher.combine(turnPageType)
        hasher.combine(viewportBounds.origin.x)
        hasher.combine(viewportBounds.origin.y)
        hasher.combine(viewportBounds.size.width)
        hasher.combine(viewportBounds.size.height)
        hasher.combine(safeAreaInsets.top)
        hasher.combine(safeAreaInsets.left)
        hasher.combine(safeAreaInsets.bottom)
        hasher.combine(safeAreaInsets.right)
        hasher.combine(horizontalPadding)
        hasher.combine(topMargin)
        hasher.combine(bottomMargin)
        hasher.combine(widgetInsets)
        hasher.combine(pageInfoVisibility)
    }
}

struct MTSKReaderTypesettingOutput: Equatable {
    let viewportLayout: ReaderViewportLayout
    let titleBlock: MTSKChapterTitleBlock?
    let attributedString: NSAttributedString
    let slices: [MTSKTextSlice]
    let pageHeights: [CGFloat]
    let pageModels: [MTSKPageViewModel]
    let isPartial: Bool

    init(
        viewportLayout: ReaderViewportLayout,
        titleBlock: MTSKChapterTitleBlock?,
        attributedString: NSAttributedString,
        slices: [MTSKTextSlice],
        pageHeights: [CGFloat],
        pageModels: [MTSKPageViewModel],
        isPartial: Bool = false
    ) {
        self.viewportLayout = viewportLayout
        self.titleBlock = titleBlock
        self.attributedString = attributedString
        self.slices = slices
        self.pageHeights = pageHeights
        self.pageModels = pageModels
        self.isPartial = isPartial
    }

    var pages: [NSAttributedString] {
        slices.map(\.attributedString)
    }

    var pageRanges: [NSRange] {
        slices.map(\.sourceUTF16Range)
    }

    /// Maximum UTF-16 offset covered by the sliced pages so far (exclusive).
    var maxSlicedUTF16Offset: Int {
        slices.last.map { NSMaxRange($0.sourceUTF16Range) } ?? 0
    }

    /// Returns true when the sliced output covers `offset` (or the full chapter was already sliced).
    func coversUTF16Offset(_ offset: Int) -> Bool {
        guard attributedString.length > 0 else { return true }
        guard isPartial else { return true }
        let clamped = min(max(0, offset), attributedString.length - 1)
        return maxSlicedUTF16Offset > clamped
    }

    func updatingViewportLayout(_ newLayout: ReaderViewportLayout) -> MTSKReaderTypesettingOutput {
        MTSKReaderTypesettingOutput(
            viewportLayout: newLayout,
            titleBlock: titleBlock,
            attributedString: attributedString,
            slices: slices,
            pageHeights: pageHeights,
            pageModels: pageModels,
            isPartial: isPartial
        )
    }
}

enum MTSKReaderTypesettingPipeline {
    static func viewportLayout(for config: MTSKReaderTypesettingConfig) -> ReaderViewportLayout {
        ReaderViewportLayout(
            bounds: config.viewportBounds,
            safeAreaInsets: config.safeAreaInsets,
            horizontalPadding: config.horizontalPadding,
            topMargin: config.topMargin,
            bottomMargin: config.bottomMargin,
            widgetInsets: config.widgetInsets,
            visibility: config.pageInfoVisibility,
            allowsDoubleColumn: config.allowsDoubleColumn,
            fontSize: config.fontSize,
            isScroll: config.isScrollMode
        )
    }

    static func makeAttributedString(
        from rawText: String,
        html: String = "",
        columnSize: CGSize,
        config: MTSKReaderTypesettingConfig
    ) -> NSAttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = config.lineSpacing
        let paragraphSpacing = CGFloat(config.typography.paragraphSpacing)
        paragraphStyle.paragraphSpacing = paragraphSpacing.isFinite ? max(0, paragraphSpacing) : 14
        // 对齐与首行缩进分别由用户设置和 firstLineHeadIndent 控制。
        paragraphStyle.alignment = config.alignment
        paragraphStyle.headIndent = 0
        if config.typesetStyle == .refined {
            paragraphStyle.hyphenationFactor = MTSKCJKTypesetter.refinedHyphenationFactor
        }

        let resolved = ReaderFontWeightResolver.resolvedFont(
            name: config.fontName,
            size: config.fontSize,
            weight: config.typography.fontWeight
        )
        let font = resolved.font
        let headIndentCharacters = CGFloat(config.typography.headIndentCharacters)
        // 首行缩进只影响排版，不改变正文字符，因此保持与 SpeechCue 相同的 UTF-16 坐标。
        // 使用实际字体的两个汉字宽度，避免把字号近似成缩进后产生视觉偏差。
        paragraphStyle.firstLineHeadIndent = ReaderCJKIndentMetrics.firstLineIndent(
            fontName: config.fontName,
            fontSize: config.fontSize,
            characterCount: headIndentCharacters
        )

        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: config.textColor,
            .paragraphStyle: paragraphStyle
        ]
        if let stroke = resolved.syntheticStrokeWidth {
            attributes[.strokeWidth] = stroke
            attributes[.strokeColor] = config.textColor
        }
        let wordSpacing = CGFloat(config.typography.wordSpacing)
        if wordSpacing.isFinite, abs(wordSpacing) > 0.001 {
            attributes[.kern] = wordSpacing
        }
        let result = NSMutableAttributedString(string: rawText, attributes: attributes)
        ReaderDialogueHighlightRenderer.apply(to: result, settings: config.dialogueHighlight)
        adjustLeadingFullWidthIndent(
            in: result,
            sourceText: rawText,
            fontName: config.fontName,
            fontSize: config.fontSize,
            desiredIndent: paragraphStyle.firstLineHeadIndent
        )
        ReaderInlineMedia.decorate(
            result,
            html: html,
            fontSize: config.fontSize,
            maxWidth: columnSize.width,
            maxHeight: max(config.fontSize, columnSize.height - config.fontSize - config.lineSpacing * 2),
            font: font
        )
        if config.typesetStyle == .refined {
            let signpost = ReaderPerformance.begin("RefinedTypeset")
            MTSKCJKTypesetter.apply(to: result, lineWidth: columnSize.width)
            ReaderPerformance.end("RefinedTypeset", id: signpost)
        }
        assert(result.string == rawText, "Reader layout must not mutate source text")
        return result
    }

    /// 章首大标题块；标题为空或章节标题不可读时返回 nil。
    static func chapterTitleBlock(
        chapterTitle: String,
        contentTitle: String = "",
        width: CGFloat,
        availableHeight: CGFloat? = nil,
        maxNegativeTopSpacing: CGFloat = 0,
        anchorOffset: CGFloat = 0,
        config: MTSKReaderTypesettingConfig
    ) -> MTSKChapterTitleBlock? {
        MTSKChapterTitleBlock.make(
            title: ReaderInlineMedia.displayTitle(contentTitle: contentTitle, chapterTitle: chapterTitle),
            bodyFontSize: config.fontSize,
            fontName: config.fontName,
            fontWeight: config.typography.fontWeight,
            style: config.titleStyle,
            width: width,
            availableHeight: availableHeight,
            maxNegativeTopSpacing: maxNegativeTopSpacing,
            anchorOffset: anchorOffset
        )
    }

    private static func resolvedTitleBlock(
        chapterTitle: String,
        contentTitle: String,
        attrString: NSAttributedString,
        layout: ReaderViewportLayout,
        config: MTSKReaderTypesettingConfig
    ) -> MTSKChapterTitleBlock? {
        let columnSize = layout.columnSize
        let columnCount = layout.isDoubleColumn ? 2 : 1
        let maxNegativeTop = config.isScrollMode ? 0 : layout.maxTitleUpwardShift
        let anchorOffset = config.isScrollMode ? 0 : layout.chapterHeadingAnchorOffset
        let rawTitleBlock = chapterTitleBlock(
            chapterTitle: chapterTitle,
            contentTitle: contentTitle,
            width: columnSize.width,
            availableHeight: layout.titleSpacingReferenceHeight,
            maxNegativeTopSpacing: maxNegativeTop,
            anchorOffset: anchorOffset,
            config: config
        )
        return config.isScrollMode
            ? rawTitleBlock
            : rawTitleBlock?.fitting(
                body: attrString,
                columnSize: columnSize,
                columnCount: columnCount,
                maxNegativeTopSpacing: maxNegativeTop,
                spacingReferenceHeight: layout.titleSpacingReferenceHeight
            )
    }

    /// 判断在文字排版参数未变、仅容器尺寸变化时，是否可直接复用先前构造的 `NSAttributedString`。
    static func canReuseAttributedString(
        typesetStyle: ReaderTypesetStyle,
        hasMediaHTML: Bool,
        previousColumnSize: CGSize,
        nextColumnSize: CGSize
    ) -> Bool {
        if hasMediaHTML {
            return abs(previousColumnSize.width - nextColumnSize.width) <= 0.5
                && abs(previousColumnSize.height - nextColumnSize.height) <= 0.5
        }
        if typesetStyle == .refined {
            return abs(previousColumnSize.width - nextColumnSize.width) <= 0.5
        }
        return true
    }

    private enum SliceStopCondition {
        case allPages
        case preview(targetUTF16Offset: Int, prioritizeChapterStart: Bool, columnsPerPage: Int)
    }

    /// 分页保留整页画布；滚动片段按实际行位置衔接，不能把页底空白带进正文。
    /// 正式阅读器专用完整分页入口，始终返回整章全部分页。
    static func slicePages(
        _ attrString: NSAttributedString,
        in size: CGSize,
        firstPageReserved: CGFloat = 0,
        firstPageColumnCount: Int = 1,
        config: MTSKReaderTypesettingConfig
    ) -> (slices: [MTSKTextSlice], heights: [CGFloat]) {
        guard let result = slicePagesInternal(
            attrString,
            in: size,
            firstPageReserved: firstPageReserved,
            firstPageColumnCount: firstPageColumnCount,
            config: config,
            stopCondition: .allPages,
            shouldCancel: { false }
        ) else {
            return ([], [])
        }
        return (result.slices, result.heights)
    }

    private static func slicePagesInternal(
        _ attrString: NSAttributedString,
        in size: CGSize,
        firstPageReserved: CGFloat,
        firstPageColumnCount: Int,
        config: MTSKReaderTypesettingConfig,
        stopCondition: SliceStopCondition,
        shouldCancel: () -> Bool
    ) -> (slices: [MTSKTextSlice], heights: [CGFloat], isPartial: Bool)? {
        guard !shouldCancel() else { return nil }
        guard attrString.length > 0, size.width >= 1, size.height >= 1 else { return ([], [], false) }

        let layout = MTSKHyphenatedLayout(attrString)
        let framesetter = CTFramesetterCreateWithAttributedString(layout.text)
        let safeReserved = firstPageReserved.isFinite ? max(firstPageReserved, 0) : 0
        let reserved = min(safeReserved, max(size.height, 0))
        let firstSize = CGSize(width: size.width, height: max(0, size.height - reserved))
        let path = CGPath(rect: CGRect(origin: .zero, size: size), transform: nil)
        let firstPath = CGPath(rect: CGRect(origin: .zero, size: firstSize), transform: nil)

        var slices: [MTSKTextSlice] = []
        var heights: [CGFloat] = []
        var scrollMetrics: [ScrollSliceMetrics?] = []
        var textPos = 0
        let totalLength = attrString.length
        let isScroll = config.isScrollMode
        let isPreview: Bool
        let previewTargetOffset: Int
        let previewPrioritizeStart: Bool
        let previewColumnsPerPage: Int
        switch stopCondition {
        case .allPages:
            isPreview = false
            previewTargetOffset = totalLength
            previewPrioritizeStart = false
            previewColumnsPerPage = 1
        case .preview(let targetUTF16Offset, let prioritizeChapterStart, let columnsPerPage):
            isPreview = true
            previewTargetOffset = min(max(0, targetUTF16Offset), max(0, totalLength - 1))
            previewPrioritizeStart = prioritizeChapterStart
            previewColumnsPerPage = max(1, columnsPerPage)
        }
        let justifyPages = config.typesetStyle == .refined && !isScroll

        func pageText(in range: NSRange) -> NSAttributedString {
            let slice = pageSlice(of: attrString, range: range)
            return justifyPages && NSMaxRange(range) < totalLength ? MTSKCJKTypesetter.markVerticalJustify(slice) : slice
        }

        func shouldStopAfterAppending(end: Int) -> Bool {
            guard isPreview else { return false }
            if previewPrioritizeStart {
                return slices.count >= previewColumnsPerPage
            }
            return end > previewTargetOffset && (slices.count % previewColumnsPerPage == 0)
        }

        while textPos < totalLength {
            if shouldCancel() { return nil }

            let isFirst = slices.count < firstPageColumnCount
            let frameHeight = isFirst ? firstSize.height : size.height
            let pagePath = isFirst ? firstPath : path
            let frame = CTFramesetterCreateFrame(
                framesetter,
                CFRangeMake(layout.offsets.layoutOffset(forSource: textPos), 0),
                pagePath,
                nil
            )
            let visibleRange = CTFrameGetVisibleStringRange(frame)
            var end = min(totalLength, layout.offsets.sourceOffset(forLayout: visibleRange.location + visibleRange.length))

            guard end > textPos else {
                // An unplaceable run must not swallow the next 500 characters or the rest
                // of the chapter. Isolate one complete grapheme and keep making progress.
                let fallbackRange = (attrString.string as NSString).rangeOfComposedCharacterSequence(at: textPos)
                slices.append(MTSKTextSlice(
                    attributedString: pageText(in: fallbackRange),
                    sourceUTF16Range: fallbackRange
                ))
                heights.append(size.height)
                if isScroll && !isPreview { scrollMetrics.append(nil) }
                textPos = NSMaxRange(fallbackRange)
                if shouldStopAfterAppending(end: textPos) { break }
                continue
            }

            var sourceRange = NSRange(location: textPos, length: end - textPos)
            var slice = pageText(in: sourceRange)
            if justifyPages, !layout.offsets.sourceBreaks.isEmpty {
                // Core Text can rewrap the final partial word when a chapter becomes a standalone page.
                // Leave any text below the actual canvas for the next page, using only source offsets.
                while true {
                    if shouldCancel() { return nil }
                    let local = MTSKHyphenatedLayout(slice)
                    let pageFrame = CTFramesetterCreateFrame(
                        CTFramesetterCreateWithAttributedString(local.text),
                        CFRange(),
                        pagePath,
                        nil
                    )
                    let visible = CTFrameGetVisibleStringRange(pageFrame)
                    let count = local.offsets.sourceOffset(forLayout: visible.location + visible.length)
                    guard count < sourceRange.length else { break }
                    let length = count > 0 ? count : (attrString.string as NSString).rangeOfComposedCharacterSequence(at: textPos).length
                    guard length < sourceRange.length else { break }
                    sourceRange.length = length
                    end = NSMaxRange(sourceRange)
                    slice = pageText(in: sourceRange)
                }
            }
            slices.append(MTSKTextSlice(attributedString: slice, sourceUTF16Range: sourceRange))
            if isScroll {
                if !isPreview {
                    scrollMetrics.append(scrollSliceMetrics(
                        slices[slices.count - 1],
                        in: size,
                        sourceFramesetter: framesetter,
                        offsets: layout.offsets,
                        hasNextSlice: end < totalLength
                    ))
                }
                heights.append(size.height)
            } else if end < totalLength || slices.count <= 2 {
                heights.append(size.height)
            } else {
                let lines = CTFrameGetLines(frame) as! [CTLine]
                if let lastLine = lines.last {
                    var origins = [CGPoint](repeating: .zero, count: lines.count)
                    CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), &origins)
                    var ascent: CGFloat = 0
                    var descent: CGFloat = 0
                    var leading: CGFloat = 0
                    CTLineGetTypographicBounds(lastLine, &ascent, &descent, &leading)
                    let usedHeight = frameHeight - origins[lines.count - 1].y + descent + max(0, leading)
                    heights.append(min(size.height, max(ceil(usedHeight) + 12, config.fontSize * 2)))
                } else {
                    heights.append(size.height)
                }
            }
            textPos = end
            if shouldStopAfterAppending(end: end) { break }
        }

        if isScroll && !isPreview {
            for index in slices.indices {
                if shouldCancel() { return nil }
                guard let metrics = scrollMetrics[index] else { continue }
                var height = metrics.minimumHeight
                if index + 1 < slices.count, let next = scrollMetrics[index + 1],
                   let gap = metrics.nextLineGap {
                    // Match the unbroken paragraph's baseline gap, including font
                    // fallback, line spacing and paragraph spacing. Measuring each
                    // rendered slice also accounts for its own first-line ascent.
                    height = max(height, metrics.lastBaseline + gap - next.firstBaseline)
                }
                heights[index] = height
            }
        }

        return (slices, heights, textPos < totalLength)
    }

    static func makePageModels(
        chapterTitle: String,
        contentTitle: String = "",
        chapterIndex: Int = 0,
        chapterID: String = "",
        chapterURL: String = "",
        sourceID: String = "",
        slices: [MTSKTextSlice],
        doubleColumn: Bool,
        titleBlock: MTSKChapterTitleBlock?
    ) -> [MTSKPageViewModel] {
        guard !slices.isEmpty else { return [] }
        let displayTitle = ReaderInlineMedia.displayTitle(contentTitle: contentTitle, chapterTitle: chapterTitle)
        var pageModels: [MTSKPageViewModel] = []
        if doubleColumn {
            var idx = 0
            let totalP = Int(ceil(Double(slices.count) / 2.0))
            while idx < slices.count {
                let leftText = slices[idx]
                let rightText = (idx + 1 < slices.count) ? slices[idx + 1] : nil
                let pageIdx = pageModels.count
                pageModels.append(
                    MTSKPageViewModel(
                        chapterIndex: chapterIndex,
                        chapterTitle: displayTitle,
                        titleMediaSource: contentTitle,
                        chapterID: chapterID,
                        chapterURL: chapterURL,
                        sourceID: sourceID,
                        pageIndex: pageIdx,
                        totalPages: totalP,
                        attributedString: leftText.attributedString,
                        secondaryAttributedString: rightText?.attributedString,
                        sourceUTF16Range: leftText.sourceUTF16Range,
                        secondarySourceUTF16Range: rightText?.sourceUTF16Range,
                        isDoubleColumnSpread: true,
                        titleBlock: pageIdx == 0 ? titleBlock : nil
                    )
                )
                idx += 2
            }
        } else {
            for (idx, slice) in slices.enumerated() {
                pageModels.append(
                    MTSKPageViewModel(
                        chapterIndex: chapterIndex,
                        chapterTitle: displayTitle,
                        titleMediaSource: contentTitle,
                        chapterID: chapterID,
                        chapterURL: chapterURL,
                        sourceID: sourceID,
                        pageIndex: idx,
                        totalPages: slices.count,
                        attributedString: slice.attributedString,
                        sourceUTF16Range: slice.sourceUTF16Range,
                        titleBlock: idx == 0 ? titleBlock : nil
                    )
                )
            }
        }
        return pageModels
    }

    /// 端到端纯函数排版：一次性计算视口、富文本、章首标题块、切片与分页模型。
    static func renderChapter(
        text: String,
        mediaHTML: String = "",
        contentTitle: String = "",
        chapterTitle: String,
        chapterIndex: Int = 0,
        chapterID: String = "",
        chapterURL: String = "",
        sourceID: String = "",
        config: MTSKReaderTypesettingConfig
    ) -> MTSKReaderTypesettingOutput {
        let layout = viewportLayout(for: config)
        let columnSize = layout.columnSize
        guard !text.isEmpty, columnSize.width >= 1, columnSize.height >= 1 else {
            return MTSKReaderTypesettingOutput(
                viewportLayout: layout,
                titleBlock: nil,
                attributedString: NSAttributedString(),
                slices: [],
                pageHeights: [],
                pageModels: []
            )
        }
        let attrString = makeAttributedString(from: text, html: mediaHTML, columnSize: columnSize, config: config)
        let columnCount = layout.isDoubleColumn ? 2 : 1
        let titleBlock = resolvedTitleBlock(
            chapterTitle: chapterTitle,
            contentTitle: contentTitle,
            attrString: attrString,
            layout: layout,
            config: config
        )
        let reserved = config.isScrollMode ? 0 : (titleBlock?.height ?? 0)
        let (slices, heights) = slicePages(
            attrString,
            in: columnSize,
            firstPageReserved: reserved,
            firstPageColumnCount: columnCount,
            config: config
        )
        let models = config.isScrollMode
            ? []
            : makePageModels(
                chapterTitle: chapterTitle,
                contentTitle: contentTitle,
                chapterIndex: chapterIndex,
                chapterID: chapterID,
                chapterURL: chapterURL,
                sourceID: sourceID,
                slices: slices,
                doubleColumn: layout.isDoubleColumn,
                titleBlock: titleBlock
            )
        return MTSKReaderTypesettingOutput(
            viewportLayout: layout,
            titleBlock: titleBlock,
            attributedString: attrString,
            slices: slices,
            pageHeights: heights,
            pageModels: models,
            isPartial: false
        )
    }

    enum ScrollPrewarmBoundary: Sendable {
        case leading
        case trailing
    }

    struct ScrollChapterSliceResult: @unchecked Sendable {
        let slices: [MTSKTextSlice]
        let heights: [CGFloat]
        let displayTitle: String
        let titleBlock: MTSKChapterTitleBlock?
        let titleWidth: CGFloat
    }

    /// 连续滚动相邻章节的非主执行域切片入口：供后台 `Task.detached` 调用，支持中途取消。
    static func sliceScrollChapter(
        text: String,
        mediaHTML: String = "",
        contentTitle: String = "",
        chapterTitle: String,
        columnSize: CGSize,
        config: MTSKReaderTypesettingConfig,
        prewarmBoundary: ScrollPrewarmBoundary? = nil,
        frameCache: MTSKReaderTextFrameCache? = nil,
        displayScale: CGFloat = 0,
        shouldCancel: () -> Bool = { false }
    ) -> ScrollChapterSliceResult? {
        guard !shouldCancel(), !text.isEmpty, columnSize.width >= 1, columnSize.height >= 1 else {
            return nil
        }
        let attrString = makeAttributedString(
            from: text,
            html: mediaHTML,
            columnSize: columnSize,
            config: config
        )
        guard !shouldCancel(),
              let sliced = slicePagesInternal(
                  attrString,
                  in: columnSize,
                  firstPageReserved: 0,
                  firstPageColumnCount: 1,
                  config: config,
                  stopCondition: .allPages,
                  shouldCancel: shouldCancel
              ),
              !sliced.slices.isEmpty else {
            return nil
        }
        let displayTitle = ReaderInlineMedia.displayTitle(contentTitle: contentTitle, chapterTitle: chapterTitle)
        let titleBlock = MTSKChapterTitleBlock.make(
            title: displayTitle,
            bodyFontSize: config.fontSize,
            fontName: config.fontName,
            fontWeight: config.typography.fontWeight,
            style: config.titleStyle,
            width: columnSize.width,
            availableHeight: columnSize.height
        )
        if let prewarmBoundary, let frameCache {
            let scale = displayScale > 0 ? displayScale : 1
            let alignedWidth = columnSize.width.isFinite ? (max(0, columnSize.width) * scale).rounded() / scale : 0
            if alignedWidth > 1 {
                let indices: Range<Int>
                switch prewarmBoundary {
                case .leading:
                    indices = 0..<min(3, sliced.slices.count)
                case .trailing:
                    indices = max(0, sliced.slices.count - 3)..<sliced.slices.count
                }
                for idx in indices {
                    if shouldCancel() { return nil }
                    let rawHeight = idx < sliced.heights.count ? sliced.heights[idx] : 0
                    let alignedHeight = rawHeight.isFinite ? (max(0, rawHeight) * scale).rounded() / scale : 0
                    guard alignedHeight > 1 else { continue }
                    frameCache.prewarm(
                        for: sliced.slices[idx].attributedString,
                        size: CGSize(width: alignedWidth, height: alignedHeight)
                    )
                }
            }
        }
        return ScrollChapterSliceResult(
            slices: sliced.slices,
            heights: sliced.heights,
            displayTitle: displayTitle,
            titleBlock: titleBlock,
            titleWidth: columnSize.width
        )
    }

    /// 预览专用、支持取消与按需早停的排版入口。
    /// - 当 `prioritizeChapterStart == true`（如标题/页眉分区）时，仅切出首屏（单栏 1 页 / 双栏 2 栏）即立刻返回。
    /// - 当 `prioritizeChapterStart == false`（如正文/页脚分区）时，切到覆盖 `targetUTF16Offset` 所在页（含双栏右栏）即停。
    /// - 支持通过 `cachedAttributedString` 在仅容器尺寸变化时复用已构造富文本。
    /// - 在构造阶段与逐页循环内检查 `shouldCancel()`，命中取消立即返回 `nil`。
    static func renderPreview(
        text: String,
        mediaHTML: String = "",
        contentTitle: String = "",
        chapterTitle: String,
        chapterIndex: Int = 0,
        chapterID: String = "",
        chapterURL: String = "",
        sourceID: String = "",
        config: MTSKReaderTypesettingConfig,
        targetUTF16Offset: Int = 0,
        prioritizeChapterStart: Bool = false,
        cachedAttributedString: NSAttributedString? = nil,
        shouldCancel: () -> Bool = { false }
    ) -> MTSKReaderTypesettingOutput? {
        guard !shouldCancel() else { return nil }
        let layout = viewportLayout(for: config)
        let columnSize = layout.columnSize
        guard !text.isEmpty, columnSize.width >= 1, columnSize.height >= 1 else {
            return MTSKReaderTypesettingOutput(
                viewportLayout: layout,
                titleBlock: nil,
                attributedString: NSAttributedString(),
                slices: [],
                pageHeights: [],
                pageModels: [],
                isPartial: false
            )
        }

        let attrString: NSAttributedString
        if let cached = cachedAttributedString, cached.string == text {
            attrString = cached
        } else {
            attrString = makeAttributedString(from: text, html: mediaHTML, columnSize: columnSize, config: config)
        }
        guard !shouldCancel() else { return nil }

        let columnCount = layout.isDoubleColumn ? 2 : 1
        let titleBlock = resolvedTitleBlock(
            chapterTitle: chapterTitle,
            contentTitle: contentTitle,
            attrString: attrString,
            layout: layout,
            config: config
        )
        guard !shouldCancel() else { return nil }

        let reserved = config.isScrollMode ? 0 : (titleBlock?.height ?? 0)
        guard let sliced = slicePagesInternal(
            attrString,
            in: columnSize,
            firstPageReserved: reserved,
            firstPageColumnCount: columnCount,
            config: config,
            stopCondition: .preview(
                targetUTF16Offset: targetUTF16Offset,
                prioritizeChapterStart: prioritizeChapterStart,
                columnsPerPage: columnCount
            ),
            shouldCancel: shouldCancel
        ) else {
            return nil
        }
        guard !shouldCancel() else { return nil }

        let models = config.isScrollMode
            ? []
            : makePageModels(
                chapterTitle: chapterTitle,
                contentTitle: contentTitle,
                chapterIndex: chapterIndex,
                chapterID: chapterID,
                chapterURL: chapterURL,
                sourceID: sourceID,
                slices: sliced.slices,
                doubleColumn: layout.isDoubleColumn,
                titleBlock: titleBlock
            )
        return MTSKReaderTypesettingOutput(
            viewportLayout: layout,
            titleBlock: titleBlock,
            attributedString: attrString,
            slices: sliced.slices,
            pageHeights: sliced.heights,
            pageModels: models,
            isPartial: sliced.isPartial
        )
    }

    static func pageIndex(forUTF16Offset offset: Int, in ranges: [NSRange]) -> Int {
        guard !ranges.isEmpty else { return 0 }
        let clamped = max(0, offset)
        if let exact = ranges.firstIndex(where: { NSLocationInRange(clamped, $0) }) {
            return exact
        }
        if let after = ranges.firstIndex(where: { clamped < $0.location }) {
            return max(0, after - 1)
        }
        return ranges.count - 1
    }

    static func pageIndex(forUTF16Offset offset: Int, in models: [MTSKPageViewModel]) -> Int {
        guard !models.isEmpty else { return 0 }
        let clamped = max(0, offset)
        if let exact = models.firstIndex(where: {
            NSLocationInRange(clamped, $0.sourceUTF16Range) ||
            ($0.secondarySourceUTF16Range.map { NSLocationInRange(clamped, $0) } ?? false)
        }) {
            return exact
        }
        if let after = models.firstIndex(where: { clamped < $0.sourceUTF16Range.location }) {
            return max(0, after - 1)
        }
        return models.count - 1
    }

    /// 页从段落中间开始时，单独排这一页的 CoreText 会把切片开头当成段首再缩进一次，
    /// 首行变窄后整页重新折行，页底最后一两行被挤出画布（分页量出 148 字、页面只画出 133 字）。
    /// 这里把续段首行的缩进还原成段内行的缩进，使逐页渲染与整章分页的折行一致。
    ///
    /// 页在段落中间结束时，在末字符上标 `continuesAttribute`，渲染时补做末行两端对齐。
    static func pageSlice(of text: NSAttributedString, range: NSRange) -> NSAttributedString {
        let slice = text.attributedSubstring(from: range)
        guard slice.length > 0 else { return slice }
        let source = text.string as NSString
        var mutable: NSMutableAttributedString?

        if range.location > 0, !isParagraphBreak(source.character(at: range.location - 1)),
           let style = slice.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
           style.firstLineHeadIndent != style.headIndent {
            let continuation = style.mutableCopy() as! NSMutableParagraphStyle
            continuation.firstLineHeadIndent = style.headIndent
            let firstParagraph = (slice.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            mutable = NSMutableAttributedString(attributedString: slice)
            mutable?.addAttribute(.paragraphStyle, value: continuation, range: firstParagraph)
        }

        let end = range.location + range.length
        if end < source.length, !isParagraphBreak(source.character(at: end - 1)) {
            if mutable == nil { mutable = NSMutableAttributedString(attributedString: slice) }
            mutable?.addAttribute(
                MTSKCJKTypesetter.continuesAttribute,
                value: true,
                range: NSRange(location: slice.length - 1, length: 1)
            )
        }
        return mutable ?? slice
    }

    // MARK: - Private Helpers

    private static func adjustLeadingFullWidthIndent(
        in attributedText: NSMutableAttributedString,
        sourceText: String,
        fontName: String,
        fontSize: CGFloat,
        desiredIndent: CGFloat
    ) {
        let string = sourceText as NSString
        guard string.length > 0 else { return }

        var paragraphLocation = 0
        while paragraphLocation < string.length {
            var paragraphStart = 0
            var paragraphEnd = 0
            var contentsEnd = 0
            string.getParagraphStart(
                &paragraphStart,
                end: &paragraphEnd,
                contentsEnd: &contentsEnd,
                for: NSRange(location: paragraphLocation, length: 0)
            )

            var fullWidthSpaceCount = 0
            while paragraphStart + fullWidthSpaceCount < contentsEnd,
                  string.character(at: paragraphStart + fullWidthSpaceCount) == 0x3000 {
                fullWidthSpaceCount += 1
            }

            if fullWidthSpaceCount > 0 {
                let paragraphStyle = (attributedText.attribute(
                    .paragraphStyle,
                    at: paragraphStart,
                    effectiveRange: nil
                ) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                let sourceIndent = ReaderCJKIndentMetrics.firstLineIndent(
                    fontName: fontName,
                    fontSize: fontSize,
                    characterCount: CGFloat(fullWidthSpaceCount)
                )
                // Some sources already prepend full-width spaces. Offset those
                // glyphs so the user-selected indent remains the final visual
                // indent instead of becoming source indent + reader indent.
                paragraphStyle.firstLineHeadIndent = desiredIndent - sourceIndent
                attributedText.addAttribute(
                    .paragraphStyle,
                    value: paragraphStyle,
                    range: NSRange(location: paragraphStart, length: paragraphEnd - paragraphStart)
                )
            }

            guard paragraphEnd > paragraphLocation else { break }
            paragraphLocation = paragraphEnd
        }
    }

    private struct ScrollSliceMetrics {
        let firstBaseline: CGFloat
        let lastBaseline: CGFloat
        let minimumHeight: CGFloat
        let nextLineGap: CGFloat?
    }

    private static func scrollSliceMetrics(
        _ slice: MTSKTextSlice,
        in size: CGSize,
        sourceFramesetter: CTFramesetter,
        offsets: MTSKHyphenationOffsets,
        hasNextSlice: Bool
    ) -> ScrollSliceMetrics? {
        // A bounded lookahead fits the following line, even for inline media.
        // Avoid a CGFLOAT_MAX canvas: subtracting its flipped coordinates loses
        // precision. This work runs when paginating, never in scroll callbacks.
        let height = max(1, size.height * 2)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: size.width, height: height), transform: nil)
        let layout = MTSKHyphenatedLayout(slice.attributedString)
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(layout.text), CFRange(), path, nil)
        let lines = CTFrameGetLines(frame) as! [CTLine]
        guard let last = lines.last,
              CTFrameGetVisibleStringRange(frame).length == layout.text.length else { return nil }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(), &origins)
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        CTLineGetTypographicBounds(last, nil, &descent, &leading)
        let lastBaseline = height - origins[origins.count - 1].y

        var nextLineGap: CGFloat?
        if hasNextSlice {
            let sourceFrame = CTFramesetterCreateFrame(
                sourceFramesetter,
                CFRange(location: offsets.layoutOffset(forSource: slice.sourceUTF16Range.location), length: 0),
                path,
                nil
            )
            let sourceLines = CTFrameGetLines(sourceFrame) as! [CTLine]
            let nextStart = offsets.layoutOffset(forSource: NSMaxRange(slice.sourceUTF16Range))
            if let next = sourceLines.firstIndex(where: {
                CTLineGetStringRange($0).location == nextStart
            }), next > 0 {
                var sourceOrigins = [CGPoint](repeating: .zero, count: sourceLines.count)
                CTFrameGetLineOrigins(sourceFrame, CFRange(), &sourceOrigins)
                nextLineGap = sourceOrigins[next - 1].y - sourceOrigins[next].y
            }
        }
        return ScrollSliceMetrics(
            firstBaseline: height - origins[0].y,
            lastBaseline: lastBaseline,
            minimumHeight: max(1, ceil(lastBaseline + descent + max(0, leading))),
            nextLineGap: nextLineGap
        )
    }

    private static func isParagraphBreak(_ char: unichar) -> Bool {
        char == 0x0A || char == 0x0D || char == 0x2029 || char == 0x2028
    }
}

struct MTSKRenderedTextFrame: @unchecked Sendable {
    let frame: CTFrame
    let laidOutLines: MTSKLaidOutLines
    let drawsLinesIndividually: Bool
    let hasInlineMedia: Bool
}

struct MTSKTextFramePrewarmItem: @unchecked Sendable {
    let attributedString: NSAttributedString
    let size: CGSize
}

/// 非主执行域的 CoreText 帧构建与线程安全缓存：供滚动预热队列与主线程画布共用，
/// 避免将后台构帧入口定义在 `@MainActor` 隔离的 `UIView` 子类内。
final class MTSKReaderTextFrameCache: @unchecked Sendable {
    private final class Entry: NSObject {
        weak var source: NSAttributedString?
        let rendered: MTSKRenderedTextFrame

        init(source: NSAttributedString, rendered: MTSKRenderedTextFrame) {
            self.source = source
            self.rendered = rendered
        }
    }

    private let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 24
        return cache
    }()

    private func cacheKey(for attributedString: NSAttributedString, size: CGSize) -> NSString {
        "\(Int(bitPattern: Unmanaged.passUnretained(attributedString).toOpaque()))|\(Int((size.width * 2).rounded()))|\(Int((size.height * 2).rounded()))" as NSString
    }

    func isCached(for attributedString: NSAttributedString, size: CGSize) -> Bool {
        let key = cacheKey(for: attributedString, size: size)
        return cache.object(forKey: key)?.source === attributedString
    }

    func frame(for attributedString: NSAttributedString, size: CGSize) -> MTSKRenderedTextFrame {
        let key = cacheKey(for: attributedString, size: size)
        if let cached = cache.object(forKey: key), cached.source === attributedString {
            return cached.rendered
        }
        let built = buildFrame(for: attributedString, size: size)
        cache.setObject(Entry(source: attributedString, rendered: built), forKey: key)
        return built
    }

    @discardableResult
    func prewarm(for attributedString: NSAttributedString, size: CGSize) -> Bool {
        guard size.width > 1, size.height > 1, attributedString.length > 0 else { return false }
        let key = cacheKey(for: attributedString, size: size)
        if let cached = cache.object(forKey: key), cached.source === attributedString {
            return false
        }
        let built = buildFrame(for: attributedString, size: size)
        cache.setObject(Entry(source: attributedString, rendered: built), forKey: key)
        return true
    }

    func removeAll() {
        cache.removeAllObjects()
    }

    private func buildFrame(for attributedString: NSAttributedString, size: CGSize) -> MTSKRenderedTextFrame {
        let layout = MTSKHyphenatedLayout(attributedString)
        let framesetter = CTFramesetterCreateWithAttributedString(layout.text)
        let path = CGPath(rect: CGRect(origin: .zero, size: size), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, layout.text.length), path, nil)

        var lines = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), &origins)
        var drawsLinesIndividually = false
        if let justified = MTSKCJKTypesetter.justifiedContinuationLine(
            lines: lines, origins: origins, attributedString: layout.text, frameWidth: size.width, offsets: layout.offsets) {
            lines[lines.count - 1] = justified
            drawsLinesIndividually = true
        }
        if layout.text.attribute(MTSKCJKTypesetter.verticalJustifyAttribute, at: 0, effectiveRange: nil) != nil {
            let adjusted = MTSKCJKTypesetter.verticallyJustifiedOrigins(
                lines: lines, origins: origins, string: layout.text.string as NSString, frameMinY: 0, offsets: layout.offsets)
            if adjusted != origins { drawsLinesIndividually = true }
            origins = adjusted
        }
        var hasInlineMedia = false
        attributedString.enumerateAttribute(
            ReaderInlineMedia.attribute,
            in: NSRange(location: 0, length: attributedString.length),
            options: []
        ) { value, _, stop in
            if value != nil {
                hasInlineMedia = true
                stop.pointee = true
            }
        }
        let laidOutLines = MTSKLaidOutLines(lines: lines, origins: origins, offsets: layout.offsets)
        return MTSKRenderedTextFrame(
            frame: frame,
            laidOutLines: laidOutLines,
            drawsLinesIndividually: drawsLinesIndividually,
            hasInlineMedia: hasInlineMedia
        )
    }
}
