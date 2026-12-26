//
//  MTSKChapterTitleBlock.swift
//  mtsk
//
//  章节第一页正文顶部的大号标题块。
//
//  分页时第一页要给标题让出高度，页面视图又要按同一高度摆放标题和正文，
//  所以字体与高度只在这里算一次，切页和绘制共用，避免两边对不上。
//

import CoreText
import UIKit

/// 「排版 → 标题」设置在章首大标题上的取值。`standard` 与设置默认值
/// （大小 1、字重 3、字距 0、行距 10、上间距 0、下间距 14）对应；
/// 字号、字重、行距按与默认值的差调整，上/下间距直接采用绝对值（pt）。
public struct MTSKChapterTitleStyle: Equatable, Hashable, Sendable {
    public var sizeOffset: Double
    public var weight: Double
    public var wordSpacing: Double
    public var lineSpacing: Double
    public var topSpacing: Double
    public var bottomSpacing: Double
    public var alignment: NSTextAlignment

    public init(
        sizeOffset: Double = 1,
        weight: Double = 3,
        wordSpacing: Double = 0,
        lineSpacing: Double = 10,
        topSpacing: Double = 0,
        bottomSpacing: Double = 14,
        alignment: NSTextAlignment = .left
    ) {
        self.sizeOffset = sizeOffset
        self.weight = weight
        self.wordSpacing = wordSpacing
        self.lineSpacing = lineSpacing
        self.topSpacing = topSpacing
        self.bottomSpacing = bottomSpacing
        self.alignment = alignment
    }

    public static let standard = MTSKChapterTitleStyle()
    /// 「标题大小」每一档对应的字号变化（pt）。
    static let pointsPerSizeStep: CGFloat = 2
}

public struct MTSKChapterTitleBlock: Equatable {
    public let text: String
    public let font: UIFont
    let syntheticStrokeWidth: CGFloat?
    /// 标题基准线相对正文顶边 `body.minY` 的偏移（pt；分页模式下通常为负值，即在正文保护区上方）。
    public let anchorOffset: CGFloat
    /// 标题相对自身基准线的偏移/留白（pt；负值表示进入安全区上移）。
    public let topSpacing: CGFloat
    /// 标题文字实际占用高度（pt）。
    public let textHeight: CGFloat
    /// 标题下方到正文首行之间的最小留白（pt）。
    public let bottomSpacing: CGFloat
    /// 标题块在正文画布内占用的预留高度（`max(0, anchorOffset + topSpacing + textHeight + bottomSpacing)`；文字高度为 0 时返回 0）。
    public var height: CGFloat {
        guard textHeight > 0 else { return 0 }
        return max(0, anchorOffset + topSpacing + textHeight + bottomSpacing)
    }
    public let kern: CGFloat
    public let lineSpacing: CGFloat
    public let alignment: NSTextAlignment
    let truncatesTail: Bool
    public let attributedText: NSAttributedString

    /// 标题相对正文字号放大的倍数，参考番茄小说章首。
    public static let scale: CGFloat = 1.45

    private static func makeAttributedText(
        text: String,
        font: UIFont,
        syntheticStrokeWidth: CGFloat?,
        kern: CGFloat,
        lineSpacing: CGFloat,
        alignment: NSTextAlignment,
        truncatesTail: Bool
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = truncatesTail ? .byTruncatingTail : .byWordWrapping
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .kern: kern, .paragraphStyle: paragraph]
        if let syntheticStrokeWidth {
            attributes[.strokeWidth] = syntheticStrokeWidth
        }
        return NSAttributedString(string: text, attributes: attributes)
    }

    func attributedText(truncatingTail: Bool) -> NSAttributedString {
        truncatingTail == truncatesTail
            ? attributedText
            : Self.makeAttributedText(
                text: text,
                font: font,
                syntheticStrokeWidth: syntheticStrokeWidth,
                kern: kern,
                lineSpacing: lineSpacing,
                alignment: alignment,
                truncatesTail: truncatingTail
            )
    }

    /// 在给定正文预留高度上限内解析上间距、文字高度与下间距，保证返回预留总高度不超过 `maxHeight`。
    public func resolvedMetrics(maxHeight: CGFloat) -> (topSpacing: CGFloat, textHeight: CGFloat, bottomSpacing: CGFloat, totalHeight: CGFloat) {
        let limit = max(0, maxHeight)
        let fittedBaseTop = topSpacing < 0 ? topSpacing : 0
        guard textHeight > 0 else {
            return (fittedBaseTop, 0, 0, 0)
        }
        let upwardShift = max(0, -topSpacing)
        let positiveTop = max(0, topSpacing)
        let bottom = max(0, bottomSpacing)
        let currentReserved = max(0, anchorOffset + topSpacing + textHeight + bottom)
        if currentReserved <= limit {
            return (topSpacing, textHeight, bottom, currentReserved)
        }
        let spanBudget = (limit - anchorOffset) + upwardShift
        if spanBudget >= textHeight {
            let remainingPositive = spanBudget - textHeight
            let positiveSpacingSum = positiveTop + bottom
            if positiveSpacingSum <= remainingPositive || positiveSpacingSum <= 0 {
                return (topSpacing, textHeight, bottom, currentReserved)
            }
            let fittedPositiveTop = positiveTop > 0 ? ((positiveTop * remainingPositive) / positiveSpacingSum).rounded(.down) : 0
            let fittedBottom = bottom > 0 ? ((bottom * remainingPositive) / positiveSpacingSum).rounded(.down) : 0
            let fittedTop = topSpacing < 0 ? topSpacing : fittedPositiveTop
            let fittedReserved = max(0, anchorOffset + fittedTop + textHeight + fittedBottom)
            return (fittedTop, textHeight, fittedBottom, fittedReserved)
        }
        guard spanBudget > 0 else {
            return (fittedBaseTop, 0, 0, 0)
        }
        let fittedTextHeight = spanBudget
        let fittedReserved = max(0, anchorOffset + fittedBaseTop + fittedTextHeight)
        return (fittedBaseTop, fittedTextHeight, 0, fittedReserved)
    }

    /// Resolve the reservation once, against the same text and columns used by pagination.
    /// A fixed 40 pt body can be shorter than one line of a large/custom font or inline media.
    func fitting(
        body: NSAttributedString,
        columnSize: CGSize,
        columnCount: Int,
        maxNegativeTopSpacing: CGFloat? = nil,
        spacingReferenceHeight: CGFloat? = nil
    ) -> Self {
        let allowedNegative = maxNegativeTopSpacing ?? max(0, -topSpacing)
        let capped = ReaderTypographyLimits.safeTitleSpacings(
            top: Double(topSpacing),
            bottom: Double(bottomSpacing),
            availableHeight: spacingReferenceHeight ?? columnSize.height,
            maxNegativeTopSpacing: allowedNegative
        )
        let cappedBlock = MTSKChapterTitleBlock(
            text: text,
            font: font,
            syntheticStrokeWidth: syntheticStrokeWidth,
            anchorOffset: anchorOffset,
            topSpacing: capped.top,
            textHeight: textHeight,
            bottomSpacing: capped.bottom,
            kern: kern,
            lineSpacing: lineSpacing,
            alignment: alignment,
            truncatesTail: truncatesTail,
            attributedText: attributedText
        )

        let framesetter = CTFramesetterCreateWithAttributedString(body as CFAttributedString)
        func fits(reserving reserved: CGFloat) -> Bool {
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: columnSize.width,
                                          height: columnSize.height - reserved), transform: nil)
            var offset = 0
            for _ in 0..<columnCount {
                if offset >= body.length { return true }
                let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(offset, 0), path, nil)
                let visible = CTFrameGetVisibleStringRange(frame)
                guard visible.length > 0 else { return false }
                offset = visible.location + visible.length
            }
            return true
        }

        var reserved = min(cappedBlock.height, max(columnSize.height, 0))
        // The usual short title takes one probe. Only a crowded first page needs a search.
        if !fits(reserving: reserved) {
            var lower: CGFloat = 0
            var upper = reserved
            while upper - lower > 1 {
                let middle = floor((lower + upper) / 2)
                if fits(reserving: middle) { lower = middle } else { upper = middle }
            }
            reserved = lower
        }
        let metrics = cappedBlock.resolvedMetrics(maxHeight: reserved)
        let nextTruncates = truncatesTail || metrics.textHeight < textHeight
        return Self(
            text: text,
            font: font,
            syntheticStrokeWidth: syntheticStrokeWidth,
            anchorOffset: anchorOffset,
            topSpacing: metrics.topSpacing,
            textHeight: metrics.textHeight,
            bottomSpacing: metrics.bottomSpacing,
            kern: kern,
            lineSpacing: lineSpacing,
            alignment: alignment,
            truncatesTail: nextTruncates,
            attributedText: attributedText(truncatingTail: nextTruncates)
        )
    }

    public static func make(
        title: String,
        bodyFontSize: CGFloat,
        fontName: String = "",
        fontWeight: Double = 0,
        style: MTSKChapterTitleStyle = .standard,
        width: CGFloat,
        availableHeight: CGFloat? = nil,
        maxNegativeTopSpacing: CGFloat = 0,
        anchorOffset: CGFloat = 0
    ) -> MTSKChapterTitleBlock? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, width > 1, bodyFontSize > 0 else { return nil }
        let standard = MTSKChapterTitleStyle.standard
        let titleFontSize = max(
            (bodyFontSize * scale).rounded() + CGFloat(style.sizeOffset - standard.sizeOffset) * MTSKChapterTitleStyle.pointsPerSizeStep,
            bodyFontSize
        )
        let resolved = ReaderFontWeightResolver.resolvedFont(
            name: fontName,
            size: titleFontSize,
            weight: max(max(fontWeight + 1, 2) + (style.weight - standard.weight), 0)
        )
        let kern = CGFloat(style.wordSpacing)
        let lineSpacing = CGFloat(max(style.lineSpacing - standard.lineSpacing, 0))
        let attributed = Self.makeAttributedText(
            text: trimmed,
            font: resolved.font,
            syntheticStrokeWidth: resolved.syntheticStrokeWidth,
            kern: kern,
            lineSpacing: lineSpacing,
            alignment: style.alignment,
            truncatesTail: false
        )
        let bounds = attributed.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        let textHeight = ceil(bounds.height)
        let spacings = ReaderTypographyLimits.safeTitleSpacings(
            top: style.topSpacing,
            bottom: style.bottomSpacing,
            availableHeight: availableHeight,
            maxNegativeTopSpacing: maxNegativeTopSpacing
        )
        return MTSKChapterTitleBlock(
            text: trimmed,
            font: resolved.font,
            syntheticStrokeWidth: resolved.syntheticStrokeWidth,
            anchorOffset: anchorOffset,
            topSpacing: spacings.top,
            textHeight: textHeight,
            bottomSpacing: spacings.bottom,
            kern: kern,
            lineSpacing: lineSpacing,
            alignment: style.alignment,
            truncatesTail: false,
            attributedText: attributed
        )
    }
}
