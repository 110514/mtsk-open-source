//
//  MTSKTextReadTV.swift
//  mtsk
//
//  Ported from 香色闺阁 (TextReadTV / TextReadTVBase).
//  Pure CoreText direct canvas rendering view. Zero bitmap memory churn.
//

import CoreGraphics
import CoreText
import Foundation
import UIKit

public final class MTSKTextReadTV: UIView {
    lazy var frameCache = MTSKReaderTextFrameCache()
    public var attributedString: NSAttributedString? {
        didSet {
            guard oldValue !== attributedString else { return }
            lastFrameString = nil
            updateFrameRef()
            updateAnnotationRects()
            updateSelectionRects()
            updateSpeakingRects()
            setNeedsDisplay()
        }
    }

    private var explicitAccessibilityLabel: String?

    public override var accessibilityLabel: String? {
        get { explicitAccessibilityLabel ?? attributedString?.string }
        set { explicitAccessibilityLabel = newValue }
    }

    public var selectedRange: NSRange? {
        didSet {
            guard oldValue != selectedRange else { return }
            updateSelectionRects()
            setNeedsDisplay()
        }
    }

    public var speakingRange: NSRange? {
        didSet {
            guard oldValue != speakingRange else { return }
            updateSpeakingRects()
            setNeedsDisplay()
        }
    }

    public var selectedColor: UIColor = BookHighlightColor.terracotta.highlightFillUIColor {
        didSet { if oldValue != selectedColor { setNeedsDisplay() } }
    }

    public var speakingColor: UIColor = UIColor.systemGreen.withAlphaComponent(0.25) {
        didSet { if oldValue != speakingColor { setNeedsDisplay() } }
    }

    /// 持久化划线与笔记装饰列表（局部范围，相对本画布 `attributedString` 的 UTF-16 Range）。
    public var annotations: [ReaderTextAnnotationItem] = [] {
        didSet {
            guard oldValue != annotations else { return }
            updateAnnotationRects()
            setNeedsDisplay()
        }
    }

    private struct RenderedAnnotation {
        let item: ReaderTextAnnotationItem
        let rects: [CGRect]
    }

    var onInlineAction: ((String) -> Void)?
    var inlineMediaViewFactory: ((ReaderInlineMediaAttachment, CGRect) -> UIView?)?
    var inlineMediaColor: UIColor = .secondaryLabel {
        didSet {
            guard oldValue != inlineMediaColor else { return }
            mediaButtons.compactMap { $0 as? ReaderInlineMediaButton }.forEach { $0.commentColor = inlineMediaColor }
            paragraphButtons.forEach { $0.tintColor = inlineMediaColor }
        }
    }
    private var paragraphLayer: ReaderParagraphLayer?
    private var paragraphRange = NSRange()
    private var paragraphButtons: [UIButton] = []

    func setParagraphLayer(_ layer: ReaderParagraphLayer?, chapterID: String, sourceID: String, range: NSRange) {
        let active = layer?.chapterID == chapterID && layer?.sourceID == sourceID ? layer : nil
        guard active !== paragraphLayer || (active != nil && range != paragraphRange) else { return }
        paragraphLayer = active
        paragraphRange = range
        layoutParagraphButtons()
    }

    private func layoutParagraphButtons() {
        guard paragraphLayer != nil || !paragraphButtons.isEmpty else { return }
        paragraphButtons.forEach { $0.removeFromSuperview() }
        paragraphButtons.removeAll(keepingCapacity: true)
        defer { updateAccessibilityElements() }
        guard let layer = paragraphLayer, let frameRef, let attributedString else { return }
        for mark in layer.visible(in: paragraphRange) {
            let offset = mark.end - paragraphRange.location
            guard offset > 0, offset <= attributedString.length else { continue }
            let glyph = (attributedString.string as NSString).rangeOfComposedCharacterSequence(at: offset - 1)
            guard let rect = MTSKCoreTextUtil.shared.rects(for: glyph, in: frameRef, viewHeight: bounds.height,
                                                          layout: laidOutLines).last else { continue }
            let button = UIButton(type: .system)
            button.accessibilityIdentifier = "reader.paragraph.\(mark.index)"
            button.accessibilityLabel = String(localized: "查看第 \(mark.index + 1) 段评论")
            button.tintColor = inlineMediaColor
            let size = min(17, max(12, rect.height * 0.68))
            // 宽裕时紧跟末字，满行时借用页边距，不挤动已分页的文字。
            let edge = min(bounds.maxX + 17, (superview?.bounds.maxX ?? frame.maxX) - frame.minX)
            let center = CGPoint(x: min(edge - size / 2, rect.maxX + 4 + size / 2), y: rect.midY)
            let symbol = UIImage.SymbolConfiguration(pointSize: size, weight: .medium)
            button.setImage(UIImage(systemName: "ellipsis.bubble", withConfiguration: symbol), for: .normal)
            button.frame = CGRect(x: center.x - 19, y: center.y - 15, width: 38, height: 30)
            button.addAction(UIAction { [weak self, weak layer] _ in
                guard let self, let layer, layer === self.paragraphLayer else { return }
                layer.open(mark)
            }, for: .touchUpInside)
            addSubview(button)
            paragraphButtons.append(button)
        }
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) || paragraphButtons.contains { $0.frame.contains(point) }
    }

    private var mediaButtons: [UIView] = []
    private var mediaViewsByKey: [String: UIView] = [:]
    private var lastMediaString: NSAttributedString?
    private var lastMediaBounds = CGRect.zero
    private lazy var accessibleText = UIAccessibilityElement(accessibilityContainer: self)

    private(set) var frameRef: CTFrame?
    /// 实际绘制用的行与行原点（CoreText 坐标）。页底对齐、续段末行两端对齐时与 frame 自带的不同，
    /// 命中、选区与朗读高亮必须统一读这里。
    private(set) var laidOutLines: MTSKLaidOutLines?
    private var drawsLinesIndividually = false
    private var lastFrameString: NSAttributedString?
    private var lastFrameBounds = CGRect.null
    private var selectedRects: [CGRect] = []
    private var speakingRects: [CGRect] = []
    private var renderedAnnotations: [RenderedAnnotation] = []

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setupView()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView()
    }

    private func setupView() {
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        layer.drawsAsynchronously = true
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if updateFrameRef() {
            updateAnnotationRects()
            updateSelectionRects()
            updateSpeakingRects()
            setNeedsDisplay()
        }
    }

    @discardableResult
    public func updateFrameRef() -> Bool {
        guard bounds.width > 1, bounds.height > 1,
              let attributedString, attributedString.length > 0 else {
            let hadFrame = (frameRef != nil || lastFrameString != nil)
            lastFrameString = nil
            lastFrameBounds = .null
            frameRef = nil
            laidOutLines = nil
            drawsLinesIndividually = false
            stopInlineMedia()
            mediaButtons.forEach { $0.removeFromSuperview() }; mediaButtons.removeAll()
            mediaViewsByKey.removeAll()
            lastMediaString = nil
            layoutParagraphButtons()
            updateAccessibilityElements()
            return hadFrame
        }

        guard lastFrameString !== attributedString || lastFrameBounds != bounds else { return false }
        lastFrameString = attributedString
        lastFrameBounds = bounds
        let id = ReaderPerformance.begin("TextFrameBuild")
        defer { ReaderPerformance.end("TextFrameBuild", id: id) }

        let resolved = frameCache.frame(for: attributedString, size: bounds.size)
        self.frameRef = resolved.frame
        self.laidOutLines = resolved.laidOutLines
        self.drawsLinesIndividually = resolved.drawsLinesIndividually
        updateInlineMedia(in: resolved.frame, attributedString: attributedString, hasInlineMedia: resolved.hasInlineMedia)
        layoutParagraphButtons()
        return true
    }

    /// A line anchor survives width/font changes without estimating character
    /// progress from a row's pixel height (paragraphs and media are not uniform).
    func textOffset(atVerticalPosition y: CGFloat) -> Int? {
        guard frameRef != nil, let layout = laidOutLines else { return nil }
        let lines = layout.lines
        let origins = layout.origins
        for (index, line) in lines.enumerated() {
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, nil, &descent, nil)
            if bounds.height - origins[index].y + descent >= y {
                return layout.offsets.sourceOffset(forLayout: CTLineGetStringRange(line).location)
            }
        }
        return lines.last.map { layout.offsets.sourceOffset(forLayout: CTLineGetStringRange($0).location) }
    }

    struct VerticalLineAnchor: Equatable {
        let sourceOffset: Int
        let lineTop: CGFloat
        let lineHeight: CGFloat
        let lineOffsetFraction: CGFloat
    }

    /// Returns the actual line intersecting the viewport top edge together with
    /// the fraction of that line scrolled above `y` (`0...0.99`), guaranteeing
    /// that `sourceOffset` and `lineOffsetFraction` belong to the exact same line.
    func verticalLineAnchor(atVerticalPosition y: CGFloat) -> VerticalLineAnchor? {
        guard frameRef != nil, let layout = laidOutLines, !layout.lines.isEmpty else { return nil }
        let lines = layout.lines
        let origins = layout.origins
        for (index, line) in lines.enumerated() {
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            let lineTop = bounds.height - origins[index].y - ascent
            let lineBottom = bounds.height - origins[index].y + descent
            guard lineBottom > y + 0.001 else { continue }
            let lineHeight = max(0, lineBottom - lineTop)
            let sourceOffset = layout.offsets.sourceOffset(forLayout: CTLineGetStringRange(line).location)
            let fraction: CGFloat
            if y >= lineTop, lineHeight > 0.5 {
                fraction = min(max((y - lineTop) / lineHeight, 0), 0.99)
            } else {
                fraction = 0
            }
            return VerticalLineAnchor(
                sourceOffset: sourceOffset,
                lineTop: max(0, lineTop),
                lineHeight: lineHeight,
                lineOffsetFraction: fraction
            )
        }
        guard let lastLine = lines.last else { return nil }
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        CTLineGetTypographicBounds(lastLine, &ascent, &descent, nil)
        let lineTop = bounds.height - origins[lines.count - 1].y - ascent
        let lineHeight = max(0, ascent + descent)
        let sourceOffset = layout.offsets.sourceOffset(forLayout: CTLineGetStringRange(lastLine).location)
        return VerticalLineAnchor(
            sourceOffset: sourceOffset,
            lineTop: max(0, lineTop),
            lineHeight: lineHeight,
            lineOffsetFraction: 0
        )
    }

    func verticalLineMetrics(forTextOffset offset: Int) -> (lineTop: CGFloat, lineHeight: CGFloat)? {
        guard frameRef != nil, let layout = laidOutLines, !layout.lines.isEmpty else { return nil }
        let layoutOffset = layout.offsets.layoutOffset(forSource: offset)
        let lines = layout.lines
        let origins = layout.origins
        for (index, line) in lines.enumerated() {
            let range = CTLineGetStringRange(line)
            if layoutOffset >= range.location && layoutOffset < range.location + range.length {
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                return (max(0, bounds.height - origins[index].y - ascent), max(0, ascent + descent))
            }
        }
        if let lastLine = lines.last {
            let lastRange = CTLineGetStringRange(lastLine)
            if layoutOffset >= lastRange.location + lastRange.length {
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                CTLineGetTypographicBounds(lastLine, &ascent, &descent, nil)
                return (max(0, bounds.height - origins[lines.count - 1].y - ascent), max(0, ascent + descent))
            }
        }
        return nil
    }

    func verticalPosition(forTextOffset offset: Int) -> CGFloat? {
        verticalLineMetrics(forTextOffset: offset)?.lineTop
    }

    func verticalPosition(forTextOffset offset: Int, lineOffsetFraction: CGFloat?) -> CGFloat? {
        guard let metrics = verticalLineMetrics(forTextOffset: offset) else { return nil }
        guard let fraction = lineOffsetFraction, fraction.isFinite, fraction > 0, metrics.lineHeight > 0.5 else {
            return metrics.lineTop
        }
        return metrics.lineTop + min(max(fraction, 0), 0.99) * metrics.lineHeight
    }

    func stopInlineMedia() {
        for view in mediaButtons {
            (view as? ReaderInlineCustomMediaView)?.stopInlineMediaPlayback()
        }
    }

    private func updateInlineMedia(in frame: CTFrame, attributedString: NSAttributedString, hasInlineMedia: Bool) {
        if !hasInlineMedia {
            if !mediaButtons.isEmpty {
                stopInlineMedia()
                mediaButtons.forEach { $0.removeFromSuperview() }
                mediaButtons.removeAll()
                mediaViewsByKey.removeAll()
                updateAccessibilityElements()
            }
            lastMediaString = attributedString
            lastMediaBounds = bounds
            return
        }
        guard lastMediaString !== attributedString || lastMediaBounds != bounds else { return }
        let sameDocument = lastMediaString === attributedString
        lastMediaString = attributedString
        lastMediaBounds = bounds
        if !sameDocument {
            stopInlineMedia()
            mediaButtons.forEach { $0.removeFromSuperview() }
            mediaButtons.removeAll()
            mediaViewsByKey.removeAll()
        }
        guard let layout = laidOutLines else { return }
        let lines = layout.lines
        let origins = layout.origins
        var nextViewsByKey: [String: UIView] = [:]
        var nextMediaButtons: [UIView] = []
        for (index, line) in lines.enumerated() {
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                guard let media = attributes[ReaderInlineMedia.attribute.rawValue] as? ReaderInlineMediaAttachment else { continue }
                let runLayout = attributes[ReaderInlineMedia.runLayoutAttribute.rawValue] as? ReaderInlineMediaRunLayout
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                let width = CGFloat(CTRunGetTypographicBounds(run, CFRangeMake(0, 0), &ascent, &descent, nil))
                var position = CGPoint.zero
                CTRunGetPositions(run, CFRangeMake(0, 1), &position)
                let leadingGap = min(max(0, runLayout?.leadingGap ?? 0), max(0, width - 1))
                let buttonWidth = runLayout?.bubbleSize.width ?? max(1, width - leadingGap)
                let buttonHeight = runLayout?.bubbleSize.height ?? (ascent + descent)
                let buttonAscent = runLayout?.ascent ?? ascent
                let rect = CGRect(
                    x: origins[index].x + position.x + leadingGap,
                    y: bounds.height - origins[index].y - position.y - buttonAscent,
                    width: buttonWidth, height: buttonHeight
                )
                let key = "\(CTRunGetStringRange(run).location)|\(media.action)"
                let mediaView: UIView
                if sameDocument, let existing = mediaViewsByKey.removeValue(forKey: key) {
                    existing.frame = rect
                    mediaView = existing
                } else if let customView = inlineMediaViewFactory?(media, rect) {
                    customView.frame = rect
                    addSubview(customView)
                    mediaView = customView
                } else {
                    let button = ReaderInlineMediaButton(frame: rect)
                    button.commentColor = inlineMediaColor
                    button.media = media
                    button.onAction = { [weak self] script in self?.onInlineAction?(script) }
                    let wrapped: UIView = media.action.hasPrefix("local-image:") || media.action.hasPrefix("local-pdf:")
                        ? ReaderPublicationMediaView(bitmap: button) : button
                    addSubview(wrapped)
                    mediaView = wrapped
                }
                nextViewsByKey[key] = mediaView
                nextMediaButtons.append(mediaView)
            }
        }
        if sameDocument {
            for stale in mediaViewsByKey.values {
                (stale as? ReaderInlineCustomMediaView)?.stopInlineMediaPlayback()
                stale.removeFromSuperview()
            }
        }
        mediaViewsByKey = nextViewsByKey
        mediaButtons = nextMediaButtons
        updateAccessibilityElements()
    }

    private func updateAccessibilityElements() {
        // A single accessible UIView hides its descendants from VoiceOver, including note and table buttons.
        isAccessibilityElement = mediaButtons.isEmpty && paragraphButtons.isEmpty
        // 带按钮时画布只作容器，正文只通过 accessibleText 暴露一次。
        accessibilityTraits = isAccessibilityElement ? .staticText : []
        guard !isAccessibilityElement else { accessibilityElements = nil; return }
        accessibleText.accessibilityTraits = .staticText
        accessibleText.accessibilityIdentifier = accessibilityIdentifier
        accessibleText.accessibilityLabel = accessibilityLabel
        accessibleText.accessibilityFrameInContainerSpace = bounds
        accessibleText.accessibilityValue = accessibilityValue
        // 正文覆盖整页，优先命中段尾按钮，避免点击被正文元素拦截。
        accessibilityElements = paragraphButtons + [accessibleText] + mediaButtons
    }

    private func updateSelectionRects() {
        guard let frameRef, let selectedRange else {
            selectedRects = []
            return
        }
        selectedRects = MTSKCoreTextUtil.shared.rects(for: selectedRange, in: frameRef, viewHeight: bounds.height, layout: laidOutLines)
    }

    private func updateSpeakingRects() {
        guard let frameRef, let speakingRange else {
            speakingRects = []
            return
        }
        speakingRects = MTSKCoreTextUtil.shared.rects(for: speakingRange, in: frameRef, viewHeight: bounds.height, layout: laidOutLines)
    }

    private func updateAnnotationRects() {
        guard let frameRef, !annotations.isEmpty else {
            renderedAnnotations = []
            return
        }
        let maxLen = attributedString?.length ?? 0
        renderedAnnotations = annotations.compactMap { item in
            let loc = max(0, item.range.location)
            let len = min(item.range.length, max(0, maxLen - loc))
            guard len > 0 else { return nil }
            let rects = MTSKCoreTextUtil.shared.rects(
                for: NSRange(location: loc, length: len),
                in: frameRef,
                viewHeight: bounds.height,
                layout: laidOutLines
            )
            guard !rects.isEmpty else { return nil }
            return RenderedAnnotation(item: item, rects: rects)
        }
    }

    /// 轻点画布时检测是否命中已画线/笔记区间（优先返回范围最短的标注）。
    public func annotation(at point: CGPoint) -> ReaderTextAnnotationItem? {
        let hits = renderedAnnotations.filter { rendered in
            rendered.rects.contains { $0.insetBy(dx: -4, dy: -6).contains(point) }
        }
        return hits.min(by: { $0.item.range.length < $1.item.range.length })?.item
    }

    public override func draw(_ rect: CGRect) {
        super.draw(rect)
        guard let ctx = UIGraphicsGetCurrentContext(), let frameRef else { return }

        // 0. 绘制持久化划线与笔记装饰
        if !renderedAnnotations.isEmpty {
            for rendered in renderedAnnotations {
                drawAnnotation(rendered, in: ctx)
            }
        }

        // 1. 绘制高亮背景（选区或 TTS 朗读）- UIKit 坐标系
        if !selectedRects.isEmpty {
            ctx.saveGState()
            ctx.setFillColor(selectedColor.cgColor)
            for r in selectedRects {
                ctx.fill(r)
            }
            ctx.restoreGState()
        }

        if !speakingRects.isEmpty {
            ctx.saveGState()
            ctx.setFillColor(speakingColor.cgColor)
            for r in speakingRects {
                let highlightRect = r.insetBy(dx: -2, dy: -1)
                UIBezierPath(
                    roundedRect: highlightRect,
                    cornerRadius: min(3, highlightRect.height / 2)
                ).fill()
            }
            ctx.restoreGState()
        }

        // 2. 坐标反转进入 CoreText 渲染体系
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1.0, y: -1.0)

        // 3. 矢量文字渲染。页底对齐时逐行按调整后的原点绘制。
        if drawsLinesIndividually, let layout = laidOutLines {
            for (line, origin) in zip(layout.lines, layout.origins) {
                ctx.textPosition = origin
                CTLineDraw(line, ctx)
            }
        } else {
            CTFrameDraw(frameRef, ctx)
        }
        ctx.restoreGState()
    }

    private func drawAnnotation(_ rendered: RenderedAnnotation, in ctx: CGContext) {
        let strokeColor = rendered.item.color.strokeUIColor
        ctx.saveGState()
        switch rendered.item.style {
        case .highlight:
            ctx.setFillColor(rendered.item.color.highlightFillUIColor.cgColor)
            for r in rendered.rects {
                let fillRect = r.insetBy(dx: -1.5, dy: -0.5)
                UIBezierPath(roundedRect: fillRect, cornerRadius: 3).fill()
            }
        case .underline:
            ctx.setStrokeColor(strokeColor.cgColor)
            ctx.setLineWidth(1.6)
            ctx.setLineCap(.round)
            for r in rendered.rects where r.width >= 1 {
                let y = r.maxY - 1.5
                ctx.move(to: CGPoint(x: r.minX, y: y))
                ctx.addLine(to: CGPoint(x: r.maxX, y: y))
            }
            ctx.strokePath()
        case .wave:
            ctx.setStrokeColor(strokeColor.cgColor)
            ctx.setLineWidth(1.4)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            let wavelength: CGFloat = 7.0
            let amplitude: CGFloat = 1.6
            for r in rendered.rects where r.width >= 2 {
                let baseY = r.maxY - 2.0
                let path = UIBezierPath()
                path.move(to: CGPoint(x: r.minX, y: baseY))
                var x = r.minX
                var phase: CGFloat = 1
                while x < r.maxX {
                    let nextX = min(x + wavelength / 2, r.maxX)
                    let midX = (x + nextX) / 2
                    let progress = (nextX - x) / (wavelength / 2)
                    path.addQuadCurve(
                        to: CGPoint(x: nextX, y: baseY),
                        controlPoint: CGPoint(x: midX, y: baseY + phase * amplitude * progress)
                    )
                    x = nextX
                    phase = -phase
                }
                path.lineWidth = 1.4
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.stroke()
            }
        }

        if rendered.item.hasNote, let lastRect = rendered.rects.last {
            // 在划线末段尾端画一枚迷你笔记角标圆点/线，不与正文字形重叠。
            let badgeX = min(lastRect.maxX + 2, max(4, bounds.width - 7))
            let badgeY = lastRect.maxY - 5
            let dotRect = CGRect(x: badgeX, y: badgeY, width: 5, height: 5)
            ctx.setFillColor(strokeColor.cgColor)
            ctx.fillEllipse(in: dotRect)
        }
        ctx.restoreGState()
    }
}
