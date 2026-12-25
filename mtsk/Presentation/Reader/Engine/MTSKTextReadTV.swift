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
    public var attributedString: NSAttributedString? {
        didSet {
            guard oldValue !== attributedString else { return }
            lastFrameString = nil
            accessibilityLabel = attributedString?.string
            updateFrameRef()
            updateAnnotationRects()
            updateSelectionRects()
            updateSpeakingRects()
            setNeedsDisplay()
        }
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
        didSet { guard oldValue != inlineMediaColor else { return }; mediaButtons.compactMap { $0 as? ReaderInlineMediaButton }.forEach { $0.commentColor = inlineMediaColor } }
    }
    private var mediaButtons: [UIView] = []
    private var mediaViewsByKey: [String: UIView] = [:]
    private var lastMediaString: NSAttributedString?
    private var lastMediaBounds = CGRect.zero
    private lazy var accessibleText = UIAccessibilityElement(accessibilityContainer: self)

    private final class CachedTextFrame: NSObject {
        weak var source: NSAttributedString?
        let frame: CTFrame
        let laidOutLines: MTSKLaidOutLines
        let drawsLinesIndividually: Bool

        init(source: NSAttributedString, frame: CTFrame, laidOutLines: MTSKLaidOutLines, drawsLinesIndividually: Bool) {
            self.source = source
            self.frame = frame
            self.laidOutLines = laidOutLines
            self.drawsLinesIndividually = drawsLinesIndividually
        }
    }

    private static let frameCache: NSCache<NSString, CachedTextFrame> = {
        let cache = NSCache<NSString, CachedTextFrame>()
        cache.countLimit = 24
        return cache
    }()

    private static func cacheKey(for attributedString: NSAttributedString, size: CGSize) -> NSString {
        "\(Int(bitPattern: Unmanaged.passUnretained(attributedString).toOpaque()))|\(Int((size.width * 2).rounded()))|\(Int((size.height * 2).rounded()))" as NSString
    }

    static func isFrameCached(for attributedString: NSAttributedString, size: CGSize) -> Bool {
        let key = cacheKey(for: attributedString, size: size)
        return frameCache.object(forKey: key)?.source === attributedString
    }

    static func prewarmFrame(for attributedString: NSAttributedString, size: CGSize) {
        guard size.width > 1, size.height > 1, attributedString.length > 0 else { return }
        let key = cacheKey(for: attributedString, size: size)
        if let cached = frameCache.object(forKey: key), cached.source === attributedString {
            return
        }
        frameCache.setObject(buildCachedFrame(for: attributedString, size: size), forKey: key)
    }

    private static func buildCachedFrame(for attributedString: NSAttributedString, size: CGSize) -> CachedTextFrame {
        let layout = MTSKHyphenatedLayout(attributedString)
        let framesetter = CTFramesetterCreateWithAttributedString(layout.text)
        let frameBounds = CGRect(origin: .zero, size: size)
        let path = CGPath(rect: frameBounds, transform: nil)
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
        let laidOutLines = MTSKLaidOutLines(lines: lines, origins: origins, offsets: layout.offsets)
        return CachedTextFrame(source: attributedString, frame: frame, laidOutLines: laidOutLines, drawsLinesIndividually: drawsLinesIndividually)
    }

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
            updateAccessibilityElements()
            return hadFrame
        }

        guard lastFrameString !== attributedString || lastFrameBounds != bounds else { return false }
        lastFrameString = attributedString
        lastFrameBounds = bounds
        let id = ReaderPerformance.begin("TextFrameBuild")
        defer { ReaderPerformance.end("TextFrameBuild", id: id) }

        let key = Self.cacheKey(for: attributedString, size: bounds.size)
        let resolved: CachedTextFrame
        if let cached = Self.frameCache.object(forKey: key), cached.source === attributedString {
            resolved = cached
        } else {
            resolved = Self.buildCachedFrame(for: attributedString, size: bounds.size)
            Self.frameCache.setObject(resolved, forKey: key)
        }
        self.frameRef = resolved.frame
        self.laidOutLines = resolved.laidOutLines
        self.drawsLinesIndividually = resolved.drawsLinesIndividually
        updateInlineMedia(in: resolved.frame, attributedString: attributedString)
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

    func verticalPosition(forTextOffset offset: Int) -> CGFloat? {
        guard frameRef != nil, let layout = laidOutLines else { return nil }
        let layoutOffset = layout.offsets.layoutOffset(forSource: offset)
        let lines = layout.lines
        let origins = layout.origins
        for (index, line) in lines.enumerated() {
            let range = CTLineGetStringRange(line)
            if layoutOffset >= range.location && layoutOffset < range.location + range.length {
                var ascent: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, nil, nil)
                return max(0, bounds.height - origins[index].y - ascent)
            }
        }
        return nil
    }

    func stopInlineMedia() {
        for view in mediaButtons {
            (view as? ReaderInlineCustomMediaView)?.stopInlineMediaPlayback()
        }
    }

    private func updateInlineMedia(in frame: CTFrame, attributedString: NSAttributedString) {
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
        isAccessibilityElement = mediaButtons.isEmpty
        guard !mediaButtons.isEmpty else { accessibilityElements = nil; return }
        accessibleText.accessibilityTraits = .staticText
        accessibleText.accessibilityIdentifier = accessibilityIdentifier
        accessibleText.accessibilityLabel = accessibilityLabel
        accessibleText.accessibilityFrameInContainerSpace = bounds
        accessibilityElements = [accessibleText] + mediaButtons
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
