//
//  MTSKReadScrollContainer.swift
//  mtsk
//
//  Ported from 香色闺阁 (ReadScrollContainer / TextRScrollContainer).
//  Seamless continuous vertical reading container with CADisplayLink sub-pixel auto-read.
//

import UIKit

public final class MTSKReadScrollCell: UITableViewCell {
    public static let reuseID = "MTSKReadScrollCell"

    var bodyLeft: CGFloat = 20
    var bodyRight: CGFloat = 20
    var headerTopSpacing: CGFloat = 0
    var headerBottomSpacing: CGFloat = 14
    var headerFont: UIFont = .systemFont(ofSize: 24, weight: .bold)
    var headerTextHeight: CGFloat = 30
    var headerTextColor: UIColor = .label
    var headerAlignment: NSTextAlignment = .left
    var trailingSpacing: CGFloat = 0

    public let textView = MTSKTextReadTV()
    public let chapterHeaderLabel = UILabel()
    let titleMediaButton = ReaderInlineMediaButton()

    public override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        setupUI()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupUI()
    }

    private func setupUI() {
        backgroundColor = .clear
        selectionStyle = .none

        chapterHeaderLabel.font = headerFont
        chapterHeaderLabel.textColor = headerTextColor
        chapterHeaderLabel.numberOfLines = 0
        chapterHeaderLabel.lineBreakMode = .byWordWrapping
        chapterHeaderLabel.isHidden = true
        contentView.addSubview(chapterHeaderLabel)
        contentView.addSubview(titleMediaButton)

        contentView.addSubview(textView)
        textView.accessibilityIdentifier = "reader.canvas.scroll"
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        trailingSpacing = 0
        textView.stopInlineMedia()
        textView.selectedRange = nil
        textView.speakingRange = nil
        textView.annotations = []
        textView.setParagraphLayer(nil, chapterID: "", sourceID: "", range: NSRange())
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let width = max(0, contentView.bounds.width - bodyLeft - bodyRight)
        if !chapterHeaderLabel.isHidden {
            if chapterHeaderLabel.attributedText == nil {
                chapterHeaderLabel.font = headerFont
            }
            chapterHeaderLabel.textColor = headerTextColor
            chapterHeaderLabel.numberOfLines = 0
            chapterHeaderLabel.frame = CGRect(x: bodyLeft, y: headerTopSpacing, width: width, height: headerTextHeight)
            titleMediaButton.isHidden = titleMediaButton.media == nil
            if let media = titleMediaButton.media {
                let size = media.size(fontSize: 16, maxWidth: 44, maxHeight: headerTextHeight)
                chapterHeaderLabel.frame.size.width = max(0, width - size.width - 8)
                let titleWidth = min(chapterHeaderLabel.frame.width, ceil(chapterHeaderLabel.sizeThatFits(chapterHeaderLabel.frame.size).width))
                // 标题和评论按钮当一组按标题对齐方式摆放；标签收窄到标题实际宽度，免得居中/居右时按钮压在字上。
                let slack = max(0, width - titleWidth - 8 - size.width)
                let groupX: CGFloat
                switch headerAlignment {
                case .center: groupX = bodyLeft + slack / 2
                case .right: groupX = bodyLeft + slack
                default: groupX = bodyLeft
                }
                chapterHeaderLabel.frame.origin.x = groupX
                chapterHeaderLabel.frame.size.width = titleWidth
                titleMediaButton.frame = CGRect(
                    x: groupX + titleWidth + 8,
                    y: headerTopSpacing + max(0, (headerTextHeight - size.height) / 2),
                    width: size.width,
                    height: size.height
                )
            }
            let textY = headerTopSpacing + headerTextHeight + headerBottomSpacing
            // 首行行高 = 切片高度 + 标题区（heightForRowAt），正文框要正好是切片高度；
            // 再减 4 会让这片最后一行被裁掉一截。
            textView.frame = CGRect(x: bodyLeft, y: textY, width: width, height: max(0, contentView.bounds.height - textY - trailingSpacing))
        } else {
            titleMediaButton.isHidden = true
            textView.frame = CGRect(x: bodyLeft, y: 0, width: width, height: max(0, contentView.bounds.height - trailingSpacing))
        }
    }
}

public protocol MTSKReadScrollContainerDelegate: AnyObject {
    func scrollContainer(_ container: MTSKReadScrollContainer, configureRole selection: ReaderRoleSelection)
    func scrollContainer(_ container: MTSKReadScrollContainer, didPerformAction context: ReaderSelectionActionContext)
    func scrollContainerDidTapCenter(_ container: MTSKReadScrollContainer)
    func scrollContainerDidBeginUserNavigation(_ container: MTSKReadScrollContainer)
    func scrollContainerDidEndScrolling(_ container: MTSKReadScrollContainer)
    func scrollContainer(_ container: MTSKReadScrollContainer, didProgressChapter chapterIndex: Int, pageIndex: Int)
    func scrollContainerRequestPreviousChapter(_ container: MTSKReadScrollContainer)
    func scrollContainerRequestNextChapter(_ container: MTSKReadScrollContainer)
}

public extension MTSKReadScrollContainerDelegate {
    func scrollContainer(_ container: MTSKReadScrollContainer, configureRole selection: ReaderRoleSelection) {}
    func scrollContainer(_ container: MTSKReadScrollContainer, didPerformAction context: ReaderSelectionActionContext) {}
    func scrollContainerDidBeginUserNavigation(_ container: MTSKReadScrollContainer) {}
    func scrollContainerDidEndScrolling(_ container: MTSKReadScrollContainer) {}
}

public final class MTSKReadScrollContainer: UIViewController, UITableViewDataSource, UITableViewDelegate, UITableViewDataSourcePrefetching, UIGestureRecognizerDelegate {
    public weak var scrollDelegate: MTSKReadScrollContainerDelegate?
    var onInlineAction: ((String, String, String, String) -> Void)?
    var inlineMediaViewFactory: ReaderInlineMediaViewFactory?
    var annotationProvider: ((_ chapter: ChapterSlice, _ slice: MTSKTextSlice) -> [ReaderTextAnnotationItem])?
    var selectionMagnifierBackgroundColor: UIColor = .systemBackground

    private struct ScrollSelectionState {
        let chapterIndex: Int
        let chapterID: String
        let chapterURL: String
        let chapterTitle: String
        let sourceID: String
        let sliceIndex: Int
        let sliceSourceLocation: Int
        var localRange: NSRange
        var editingAnnotation: ReaderTextAnnotationItem?
        var localAnchor: Int?
    }

    private var selectionOverlay: ReaderSelectionOverlayController?
    public var supportedSelectionMenuItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases) {
        didSet {
            selectionOverlay?.supportedItems = supportedSelectionMenuItems
        }
    }
    private var activeSelection: ScrollSelectionState?
    private var longPressGesture: UILongPressGestureRecognizer?
    private var cursorPanGesture: UIPanGestureRecognizer?
    private var isDraggingCursor = false
    private var draggingLeftCursor = false

    /// 长按进入「拖动按词」状态后的锚点：按下时的文本视图、文本、起点，以及拖动状态机。
    /// 为空表示还停在「静止长按选整段」阶段。
    private struct LongPressWordDrag {
        let textView: MTSKTextReadTV
        let text: NSString
        let startPoint: CGPoint
        let paragraphRange: NSRange
        var dragState: ReaderSelectionDragState
    }

    private var longPressWordDrag: LongPressWordDrag?

    var hasTextSelection: Bool {
        activeSelection != nil
            || (selectionOverlay?.isShowingCursors ?? false)
            || (selectionOverlay?.isShowingMenu ?? false)
    }

    var paragraphLayer: ReaderParagraphLayer? {
        didSet { if oldValue !== paragraphLayer, isViewLoaded { refreshAnnotations() } }
    }

    public func refreshAnnotations() {
        for cell in tableView.visibleCells {
            guard let scrollCell = cell as? MTSKReadScrollCell,
                  let path = tableView.indexPath(for: scrollCell),
                  chapters.indices.contains(path.section),
                  chapters[path.section].slices.indices.contains(path.row) else { continue }
            let chapter = chapters[path.section]
            let slice = chapter.slices[path.row]
            scrollCell.textView.annotations = annotationProvider?(chapter, slice) ?? []
            scrollCell.textView.setParagraphLayer(paragraphLayer, chapterID: chapter.chapterID, sourceID: chapter.sourceID,
                                           range: slice.sourceUTF16Range)
        }
    }

    public func clearSelection() {
        activeSelection = nil
        isDraggingCursor = false
        longPressWordDrag = nil
        tableView.isScrollEnabled = true
        selectionOverlay?.clearAll()
        for cell in tableView.visibleCells {
            (cell as? MTSKReadScrollCell)?.textView.selectedRange = nil
        }
    }

    public let tableView = UITableView(frame: .zero, style: .plain)
    var viewportLayout: ReaderViewportLayout? {
        didSet {
            guard oldValue != viewportLayout else { return }
            if oldValue?.body.size != viewportLayout?.body.size {
                headerMetricsCache.removeAll()
            }
            viewIfLoaded?.setNeedsLayout()
            // Apply the viewport before restoring the new chapter's text offset.
            if isViewLoaded { view.layoutIfNeeded() }
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let body = viewportLayout?.body ?? view.bounds
        tableView.frame = CGRect(x: 0, y: body.minY, width: view.bounds.width, height: body.height)
    }

    /// 工具栏是否处于可见状态（为 true 时点按任意正文区域均收起工具栏）
    public var isChromeVisible: Bool = false

    public var themeBackgroundColor: UIColor = .systemBackground {
        didSet {
            guard oldValue != themeBackgroundColor else { return }
            view.backgroundColor = themeBackgroundColor
            tableView.backgroundColor = themeBackgroundColor
        }
    }

    var themeSubTextColor: UIColor? {
        didSet {
            guard oldValue != themeSubTextColor else { return }
            if isViewLoaded, !chapters.isEmpty { tableView.reloadData() }
        }
    }

    public var themeTextColor: UIColor = .label {
        didSet {
            guard oldValue != themeTextColor else { return }
            if isViewLoaded, !chapters.isEmpty { tableView.reloadData() }
        }
    }

    public var speakingColor: UIColor = UIColor.systemOrange.withAlphaComponent(0.18) {
        didSet {
            guard oldValue != speakingColor else { return }
            if isViewLoaded, !chapters.isEmpty { tableView.reloadData() }
        }
    }

    private struct HeaderMetricsCacheKey: Hashable {
        let title: String
        let width: CGFloat
        let availableHeight: CGFloat?
        let fontSize: CGFloat
        let fontName: String
        let fontWeight: Double
        let titleStyle: MTSKChapterTitleStyle
    }

    private var headerMetricsCache: [HeaderMetricsCacheKey: (block: MTSKChapterTitleBlock?, font: UIFont, topSpacing: CGFloat, textHeight: CGFloat, bottomSpacing: CGFloat, totalHeight: CGFloat)] = [:]
    private var isApplyingBatchTypography = false
    var frameCache = MTSKReaderTextFrameCache()
    private let framePrewarmQueue = DispatchQueue(label: "com.mantou.mtsk.reader.scrollPrewarm", qos: .userInitiated)
    private var pendingTapEdgeScrollDirection: ReaderTapZoneConfiguration.Action?
    private static let maximumPrefetchItems = 18

    private var pixelScale: CGFloat {
        let scale = viewIfLoaded?.window?.screen.scale ?? traitCollection.displayScale
        return scale > 0 ? scale : 1
    }

    private func pixelAligned(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 0 }
        let scale = pixelScale
        return (value * scale).rounded() / scale
    }

    private func resolvedHeaderMetrics(for chapter: ChapterSlice, width: CGFloat) -> (block: MTSKChapterTitleBlock?, font: UIFont, topSpacing: CGFloat, textHeight: CGFloat, bottomSpacing: CGFloat, totalHeight: CGFloat) {
        if let precomputed = chapter.precomputedTitleBlock,
           let preWidth = chapter.precomputedTitleWidth,
           abs(preWidth - width) <= 0.5 {
            return (precomputed, precomputed.font, precomputed.topSpacing, precomputed.textHeight, precomputed.bottomSpacing, precomputed.height)
        }
        return resolvedChapterHeaderMetrics(for: chapter.chapterTitle, width: width)
    }

    /// 连续滚动模式下每章末尾到下一章标题之间的额外留白（pt）。
    /// 目标章间留白约 34pt（20pt 字号下，高于默认 24pt 段间空白以区分分章，同时与 14pt 默认标题下间距保持约 2.4:1 归属感）；
    /// 扣除用户已设的正向 `titleStyle.topSpacing`（最低保留 16pt 缓冲），避免双重叠加过大。
    /// 附在每章最后一片底部，避免 `.plain` UITableView section footer 吸底粘滞，
    /// 同时确保追加新章节时已有章节高度不变（ΔY == 0），不改动 `chapterHeaderMetrics` 的默认契约。
    var chapterEndSpacing: CGFloat {
        let targetGap = max(32, round(fontSize * 1.7))
        let existingTopSpacing = max(0, CGFloat(titleStyle.topSpacing))
        return max(16, targetGap - existingTopSpacing)
    }

    func applyTypographyIfNeeded(
        fontSize: CGFloat,
        fontName: String,
        fontWeight: Double,
        titleStyle: MTSKChapterTitleStyle,
        viewportLayout: ReaderViewportLayout
    ) {
        isApplyingBatchTypography = true
        self.fontSize = fontSize
        self.fontName = fontName
        self.fontWeight = fontWeight
        self.titleStyle = titleStyle
        isApplyingBatchTypography = false
        self.viewportLayout = viewportLayout
    }

    public var fontSize: CGFloat = 20 {
        didSet {
            guard oldValue != fontSize else { return }
            headerMetricsCache.removeAll()
            if isViewLoaded, !chapters.isEmpty, !isApplyingBatchTypography { tableView.reloadData() }
        }
    }

    public var fontName: String = "" {
        didSet {
            guard oldValue != fontName else { return }
            headerMetricsCache.removeAll()
            if isViewLoaded, !chapters.isEmpty, !isApplyingBatchTypography { tableView.reloadData() }
        }
    }

    public var fontWeight: Double = 0 {
        didSet {
            guard oldValue != fontWeight else { return }
            headerMetricsCache.removeAll()
            if isViewLoaded, !chapters.isEmpty, !isApplyingBatchTypography { tableView.reloadData() }
        }
    }

    public var titleStyle: MTSKChapterTitleStyle = .standard {
        didSet {
            guard oldValue != titleStyle else { return }
            headerMetricsCache.removeAll()
            if isViewLoaded, !chapters.isEmpty, !isApplyingBatchTypography { tableView.reloadData() }
        }
    }

    func chapterHeaderMetrics(for chapterTitle: String, width: CGFloat) -> (font: UIFont, topSpacing: CGFloat, textHeight: CGFloat, bottomSpacing: CGFloat, totalHeight: CGFloat) {
        let metrics = resolvedChapterHeaderMetrics(for: chapterTitle, width: width)
        return (metrics.font, metrics.topSpacing, metrics.textHeight, metrics.bottomSpacing, metrics.totalHeight)
    }

    private func resolvedChapterHeaderMetrics(for chapterTitle: String, width: CGFloat) -> (block: MTSKChapterTitleBlock?, font: UIFont, topSpacing: CGFloat, textHeight: CGFloat, bottomSpacing: CGFloat, totalHeight: CGFloat) {
        let trimmed = chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, width > 1, fontSize > 0 else {
            return (nil, .systemFont(ofSize: 20, weight: .bold), 0, 0, 0, 0)
        }
        let availableHeight = viewportLayout?.columnSize.height
        let cacheKey = HeaderMetricsCacheKey(
            title: trimmed,
            width: width,
            availableHeight: availableHeight,
            fontSize: fontSize,
            fontName: fontName,
            fontWeight: fontWeight,
            titleStyle: titleStyle
        )
        if let cached = headerMetricsCache[cacheKey] {
            return cached
        }
        guard let block = MTSKChapterTitleBlock.make(
            title: trimmed,
            bodyFontSize: fontSize,
            fontName: fontName,
            fontWeight: fontWeight,
            style: titleStyle,
            width: width,
            availableHeight: availableHeight
        ) else {
            return (nil, .systemFont(ofSize: 20, weight: .bold), 0, 0, 0, 0)
        }
        let metrics = (block as MTSKChapterTitleBlock?, block.font, block.topSpacing, block.textHeight, block.bottomSpacing, block.height)
        if headerMetricsCache.count > 100 {
            headerMetricsCache.removeAll()
        }
        headerMetricsCache[cacheKey] = metrics
        return metrics
    }

    /// 页内信息可见性。连续滚动模式的顶部页眉和底部页脚由 SwiftUI 覆盖层负责，
    /// 章首大标题（每章首行）归属「标题」设置，与「页眉 → 显示章节标题」独立解耦，
    /// 因此关闭页眉不会隐藏滚动模式中的章首大标题。
    public var pageInfoVisibility = ReaderPageInfoVisibility()

    // 章节数据列表：每一个元素为一个章节的所有分页切片
    public struct ChapterSlice: Equatable {
        public let chapterIndex: Int
        public let chapterID: String
        public let chapterTitle: String
        public let slices: [MTSKTextSlice]
        public let heights: [CGFloat]
        public let sourceID: String
        public let chapterURL: String
        public let titleMediaSource: String
        public let contentRevision: String
        public let precomputedTitleBlock: MTSKChapterTitleBlock?
        public let precomputedTitleWidth: CGFloat?

        public init(
            chapterIndex: Int,
            chapterID: String = "",
            chapterTitle: String,
            slices: [MTSKTextSlice],
            heights: [CGFloat],
            sourceID: String = "",
            chapterURL: String = "",
            titleMediaSource: String = "",
            contentRevision: String = "",
            precomputedTitleBlock: MTSKChapterTitleBlock? = nil,
            precomputedTitleWidth: CGFloat? = nil
        ) {
            self.chapterIndex = chapterIndex
            self.chapterID = chapterID
            self.chapterTitle = chapterTitle
            self.slices = slices
            self.heights = heights
            self.sourceID = sourceID
            self.chapterURL = chapterURL
            self.titleMediaSource = titleMediaSource
            self.contentRevision = contentRevision
            self.precomputedTitleBlock = precomputedTitleBlock
            self.precomputedTitleWidth = precomputedTitleWidth
        }
    }

    private struct PendingClampedRestore: Equatable {
        let chapterIndex: Int
        let desiredOffsetInSection: CGFloat
        let targetTextOffset: Int
        let targetLineOffsetFraction: CGFloat?
        let targetHeaderOffset: CGFloat?
    }

    public private(set) var chapters: [ChapterSlice] = []
    public private(set) var currentChapterIndex: Int = 0
    private var desiredChapters: [ChapterSlice]?
    private var pendingClampedRestore: PendingClampedRestore?

    var isRestoringClampedPosition: Bool {
        pendingClampedRestore != nil
    }

    var pendingClampedTargetTextOffset: Int? {
        pendingClampedRestore?.targetTextOffset
    }

    var pendingClampedTargetLineOffsetFraction: CGFloat? {
        pendingClampedRestore?.targetLineOffsetFraction
    }

    var pendingClampedTargetHeaderOffset: CGFloat? {
        pendingClampedRestore?.targetHeaderOffset
    }

    /// 当宿主确认已到达全书末章且目标文本已可见或滚动视图贴底时，解除临时截断恢复保护。
    @discardableResult
    func resolvePendingClampedRestoreAtEndOfBookIfVisible() -> Bool {
        guard let pending = pendingClampedRestore else { return false }
        let minY = -tableView.adjustedContentInset.top
        let maxY = max(minY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        if tableView.contentOffset.y >= maxY - 1.0 {
            pendingClampedRestore = nil
            return true
        }
        let target = max(0, pending.targetTextOffset)
        if let visiblePaths = tableView.indexPathsForVisibleRows {
            let isTargetVisible = visiblePaths.contains { path in
                guard chapters.indices.contains(path.section),
                      chapters[path.section].chapterIndex == pending.chapterIndex,
                      chapters[path.section].slices.indices.contains(path.row) else {
                    return false
                }
                let range = chapters[path.section].slices[path.row].sourceUTF16Range
                return range.location <= target && target <= NSMaxRange(range)
            }
            if isTargetVisible {
                pendingClampedRestore = nil
                return true
            }
        }
        return false
    }

    public var isActivelyScrolling: Bool {
        tableView.isTracking || tableView.isDragging || tableView.isDecelerating
    }

    private var activeSpeechChapterIndex: Int?
    private var activeSpeechRange: NSRange?

    var onAutoReadBoundary: ((Int) -> Void)?
    var onAutoReadSelection: (() -> Void)?
    var onAutoReadProgress: (() -> Void)?
    private var autoReadDisplayLink: CADisplayLink?
    var isAutoReading: Bool { autoReadDisplayLink != nil }
    private var autoReadPace = ReaderAutoReadPace.standard
    private var autoReadPath: IndexPath?
    private var autoReadUnits = 0.0
    private var autoReadSliceHeight: CGFloat = 0
    private var autoReadVelocity: CGFloat = 0
    private var autoReadRemainder: CGFloat = 0
    private var autoReadTailDistance: CGFloat?
    private var autoReadProgressElapsed: CGFloat = 0

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let pop = navigationController?.interactivePopGestureRecognizer {
            tableView.panGestureRecognizer.require(toFail: pop)
        }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        setupTableView()
        setupSelectionOverlay()
        setupTapGesture()
    }

    private func setupSelectionOverlay() {
        let overlay = ReaderSelectionOverlayController(hostView: view)
        overlay.supportedItems = supportedSelectionMenuItems
        overlay.onAction = { [weak self] action in
            self?.handleMenuAction(action)
        }
        selectionOverlay = overlay
    }

    private func setupTableView() {
        view.backgroundColor = themeBackgroundColor
        tableView.backgroundColor = themeBackgroundColor
        tableView.separatorStyle = .none
        tableView.showsVerticalScrollIndicator = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.prefetchDataSource = self
        tableView.register(MTSKReadScrollCell.self, forCellReuseIdentifier: MTSKReadScrollCell.reuseID)
        tableView.contentInsetAdjustmentBehavior = .never
        tableView.estimatedRowHeight = 0
        tableView.estimatedSectionHeaderHeight = 0
        tableView.estimatedSectionFooterHeight = 0
        tableView.frame = view.bounds
        view.addSubview(tableView)
    }

    private func setupTapGesture() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        tableView.addGestureRecognizer(tap)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.4
        longPress.delegate = self
        tableView.addGestureRecognizer(longPress)
        longPressGesture = longPress
        tap.require(toFail: longPress)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleCursorPan(_:)))
        pan.delegate = self
        view.addGestureRecognizer(pan)
        cursorPanGesture = pan
        tableView.panGestureRecognizer.require(toFail: pan)
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === cursorPanGesture {
            return selectionOverlay?.isShowingCursors ?? false
        }
        if gestureRecognizer === longPressGesture, !MTSKReadPageViewController.isLongPressTextSelectionEnabled {
            return false
        }
        return !ReaderInlineMedia.isControlTouch(touch) && !(selectionOverlay?.isMenuTouch(touch) ?? false)
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === longPressGesture {
            return MTSKReadPageViewController.isLongPressTextSelectionEnabled
        }
        if gestureRecognizer === cursorPanGesture {
            guard let overlay = selectionOverlay, overlay.isShowingCursors else { return false }
            let point = gestureRecognizer.location(in: view)
            return overlay.hitTestCursorHandle(at: point, radiusPadding: 30) != nil
        }
        return true
    }

    private func activeScrollCell(for state: ScrollSelectionState) -> MTSKReadScrollCell? {
        guard let section = chapters.firstIndex(where: { $0.chapterIndex == state.chapterIndex }) else { return nil }
        let indexPath = IndexPath(row: state.sliceIndex, section: section)
        return tableView.cellForRow(at: indexPath) as? MTSKReadScrollCell
    }

    private func selectionRectsInView(for textView: MTSKTextReadTV, range: NSRange) -> [CGRect] {
        guard let frameRef = textView.frameRef else { return [] }
        let rects = MTSKCoreTextUtil.shared.rects(
            for: range,
            in: frameRef,
            viewHeight: textView.bounds.height,
            layout: textView.laidOutLines
        )
        return rects.map { textView.convert($0, to: view) }
    }

    private func updateSelectionCursors(for textView: MTSKTextReadTV, range: NSRange) {
        let rects = selectionRectsInView(for: textView, range: range)
        selectionOverlay?.updateCursors(firstRect: rects.first, lastRect: rects.last)
    }

    private func presentSelectionMenu() {
        guard let state = activeSelection,
              let cell = activeScrollCell(for: state) else { return }
        let rects = selectionRectsInView(for: cell.textView, range: state.localRange)
        let mode: ReaderSelectionMenuBar.Mode = state.editingAnnotation.map { .existingAnnotation($0) }
            ?? .newSelection
        selectionOverlay?.presentMenu(mode: mode, rects: rects)
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard MTSKReadPageViewController.isLongPressTextSelectionEnabled else {
            selectionOverlay?.hideMagnifier()
            return
        }
        let pointInView = gesture.location(in: view)
        switch gesture.state {
        case .began:
            longPressWordDrag = nil
            let tablePoint = gesture.location(in: tableView)
            guard let path = tableView.indexPathForRow(at: tablePoint),
                  let cell = tableView.cellForRow(at: path) as? MTSKReadScrollCell,
                  chapters.indices.contains(path.section),
                  chapters[path.section].slices.indices.contains(path.row),
                  let frame = cell.textView.frameRef else { return }

            let chapter = chapters[path.section]
            let slice = chapter.slices[path.row]
            let text = slice.attributedString.string
            guard let hit = MTSKCoreTextUtil.shared.paragraphSelection(
                at: gesture.location(in: cell.textView),
                in: frame,
                viewHeight: cell.textView.bounds.height,
                text: text,
                layout: cell.textView.laidOutLines
            ) else { return }

            clearSelection()
            onAutoReadSelection?()
            let trimmed = MTSKCoreTextUtil.shared.trimmedSelectionRange(hit.range, in: text)
            activeSelection = ScrollSelectionState(
                chapterIndex: chapter.chapterIndex,
                chapterID: chapter.chapterID,
                chapterURL: chapter.chapterURL,
                chapterTitle: chapter.chapterTitle,
                sourceID: chapter.sourceID,
                sliceIndex: path.row,
                sliceSourceLocation: slice.sourceUTF16Range.location,
                localRange: trimmed,
                editingAnnotation: nil, localAnchor: hit.anchor
            )
            // 静止长按仍选整段；手指越过阈值后才换成「从按下的词开始按词吸附」。
            longPressWordDrag = LongPressWordDrag(
                textView: cell.textView,
                text: text as NSString,
                startPoint: pointInView,
                paragraphRange: trimmed,
                dragState: ReaderSelectionDragState(
                    anchorWord: ReaderSelectionGrab.wordRange(at: hit.anchor, in: text as NSString)
                )
            )
            cell.textView.selectedRange = trimmed
            updateSelectionCursors(for: cell.textView, range: trimmed)
            selectionOverlay?.showMagnifier(at: pointInView, backgroundColor: selectionMagnifierBackgroundColor)

        case .changed:
            if let drag = longPressWordDrag,
               var state = activeSelection,
               let cell = activeScrollCell(for: state),
               let frame = cell.textView.frameRef {
                let hitIndex = MTSKCoreTextUtil.shared.nearestCharacterIndex(
                    at: gesture.location(in: cell.textView),
                    in: frame,
                    viewHeight: cell.textView.bounds.height,
                    layout: cell.textView.laidOutLines
                )
                let translation = CGSize(
                    width: pointInView.x - drag.startPoint.x,
                    height: pointInView.y - drag.startPoint.y
                )
                guard let newRange = longPressWordDrag?.dragState.update(
                    hitIndex: hitIndex,
                    translation: translation,
                    text: drag.text
                ) else {
                    // 仍在防抖窗口内：选区维持长按时的整段。
                    selectionOverlay?.showMagnifier(at: pointInView, backgroundColor: selectionMagnifierBackgroundColor)
                    return
                }
                if state.localRange != newRange {
                    state.localRange = newRange
                    state.localAnchor = nil
                    activeSelection = state
                    cell.textView.selectedRange = newRange
                    updateSelectionCursors(for: cell.textView, range: newRange)
                }
            }
            if activeSelection != nil {
                selectionOverlay?.showMagnifier(at: pointInView, backgroundColor: selectionMagnifierBackgroundColor)
            }

        case .ended, .cancelled:
            longPressWordDrag = nil
            selectionOverlay?.hideMagnifier()
            if activeSelection != nil {
                presentSelectionMenu()
            }

        default:
            break
        }
    }

    @objc private func handleCursorPan(_ gesture: UIPanGestureRecognizer) {
        let pointInView = gesture.location(in: view)
        switch gesture.state {
        case .began:
            if let side = selectionOverlay?.hitTestCursorHandle(at: pointInView, radiusPadding: 24),
               activeSelection != nil {
                isDraggingCursor = true
                draggingLeftCursor = (side == .left)
                activeSelection?.editingAnnotation = nil
                tableView.isScrollEnabled = false
                selectionOverlay?.hideMenu()
            } else {
                isDraggingCursor = false
            }

        case .changed:
            guard isDraggingCursor,
                  var state = activeSelection,
                  let cell = activeScrollCell(for: state),
                  let frame = cell.textView.frameRef else { return }
            let textPoint = gesture.location(in: cell.textView)
            guard let hitIndex = MTSKCoreTextUtil.shared.nearestCharacterIndex(
                at: textPoint,
                in: frame,
                viewHeight: cell.textView.bounds.height,
                layout: cell.textView.laidOutLines
            ) else { return }

            let maxLen = (cell.textView.attributedString?.string as NSString?)?.length ?? 0
            guard maxLen > 0 else { return }
            let range = state.localRange
            let newRange: NSRange
            if draggingLeftCursor {
                let end = min(NSMaxRange(range), maxLen)
                let newLoc = min(max(0, hitIndex), max(0, end - 1))
                newRange = NSRange(location: newLoc, length: max(1, end - newLoc))
            } else {
                let start = max(0, min(range.location, maxLen - 1))
                let clampedEnd = min(max(hitIndex, start + 1), maxLen)
                newRange = NSRange(location: start, length: max(1, clampedEnd - start))
            }
            state.localRange = newRange
            state.localAnchor = nil
            activeSelection = state
            cell.textView.selectedRange = newRange
            updateSelectionCursors(for: cell.textView, range: newRange)
            selectionOverlay?.showMagnifier(at: pointInView, backgroundColor: selectionMagnifierBackgroundColor)

        case .ended, .cancelled:
            isDraggingCursor = false
            tableView.isScrollEnabled = true
            selectionOverlay?.hideMagnifier()
            if activeSelection != nil {
                presentSelectionMenu()
            }

        default:
            break
        }
    }

    private func handleMenuAction(_ action: ReaderSelectionMenuAction) {
        guard let state = activeSelection,
              let section = chapters.firstIndex(where: { $0.chapterIndex == state.chapterIndex }),
              chapters[section].slices.indices.contains(state.sliceIndex) else {
            clearSelection()
            return
        }
        let slice = chapters[section].slices[state.sliceIndex]
        let text = slice.attributedString.string as NSString
        guard state.localRange.location >= 0,
              state.localRange.length > 0,
              NSMaxRange(state.localRange) <= text.length else {
            clearSelection()
            return
        }
        let selectedText = text.substring(with: state.localRange)
        let roleSelection = ReaderRoleSelection(
            chapterID: state.chapterID,
            sourceID: state.sourceID,
            chapterIndex: state.chapterIndex,
            range: NSRange(location: state.sliceSourceLocation + state.localRange.location, length: state.localRange.length),
            text: selectedText, touchUTF16Offset: state.localAnchor.map { state.sliceSourceLocation + $0 }
        )
        var underlinePlan: ReaderUnderlineMenuPlan?
        if action == .underline, let cell = activeScrollCell(for: state) {
            underlinePlan = ReaderUnderlineMenuPlanner.plan(
                selectedRange: state.localRange,
                chapterID: state.chapterID,
                chapterIndex: state.chapterIndex,
                annotations: cell.textView.annotations
            )
        }
        let context = ReaderSelectionActionContext(
            selection: roleSelection,
            chapterTitle: state.chapterTitle,
            chapterURL: state.chapterURL,
            action: action,
            pendingAnnotationID: underlinePlan?.presentedItem?.id
        )
        // 端侧 AI 查词 PR6：上下文取自本 slice 已经渲染出来的文字，截到选区结束位置为止，
        // 物理上不会带出选区之后的内容。
        let dictionaryContextText = ReadingAIContextBuilder.boundedPrecedingContext(
            fullText: text as String, uptoUTF16Offset: NSMaxRange(state.localRange)
        )

        switch action {
        case .lookupDictionary:
            clearSelection()
            ReaderDictionaryPresenter.present(term: selectedText, contextText: dictionaryContextText, from: self)

        case .copy:
            UIPasteboard.general.string = selectedText
            clearSelection()
            scrollDelegate?.scrollContainer(self, didPerformAction: context)

        case .configureRole:
            clearSelection()
            scrollDelegate?.scrollContainer(self, configureRole: roleSelection)

        case .updateAnnotationStyle:
            scrollDelegate?.scrollContainer(self, didPerformAction: context)

        case .underline:
            if let item = underlinePlan?.presentedItem {
                // 保留选区，菜单就地切换为颜色 / 样式条。
                activeSelection?.editingAnnotation = item
                presentSelectionMenu()
            } else {
                clearSelection()
            }
            scrollDelegate?.scrollContainer(self, didPerformAction: context)

        case .readFromHere, .share, .writeNote, .deleteAnnotation, .filterContent, .searchInBook:
            clearSelection()
            scrollDelegate?.scrollContainer(self, didPerformAction: context)
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if hasTextSelection {
            clearSelection()
            return
        }
        if isChromeVisible {
            scrollDelegate?.scrollContainerDidTapCenter(self)
            return
        }
        if let path = tableView.indexPathForRow(at: gesture.location(in: tableView)),
           let cell = tableView.cellForRow(at: path) as? MTSKReadScrollCell,
           chapters.indices.contains(path.section),
           chapters[path.section].slices.indices.contains(path.row),
           let item = cell.textView.annotation(at: gesture.location(in: cell.textView)) {
            let chapter = chapters[path.section]
            let slice = chapter.slices[path.row]
            onAutoReadSelection?()
            activeSelection = ScrollSelectionState(
                chapterIndex: chapter.chapterIndex,
                chapterID: chapter.chapterID,
                chapterURL: chapter.chapterURL,
                chapterTitle: chapter.chapterTitle,
                sourceID: chapter.sourceID,
                sliceIndex: path.row,
                sliceSourceLocation: slice.sourceUTF16Range.location,
                localRange: item.range,
                editingAnnotation: item
            )
            cell.textView.selectedRange = item.range
            updateSelectionCursors(for: cell.textView, range: item.range)
            presentSelectionMenu()
            return
        }
        let point = gesture.location(in: view)
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        let configuration = ReaderTapZoneConfiguration(rawValue:
            UserDefaults.standard.string(forKey: ReaderTapZoneConfiguration.key) ?? ReaderTapZoneConfiguration.standard)
        performTapAction(configuration.action(at: point, size: bounds.size))
    }

    func performTapAction(_ action: ReaderTapZoneConfiguration.Action) {
        if action == .menu {
            scrollDelegate?.scrollContainerDidTapCenter(self)
            return
        }
        guard action != .none, !chapters.isEmpty else { return }
        pendingClampedRestore = nil
        scrollDelegate?.scrollContainerDidBeginUserNavigation(self)
        let minY = -tableView.adjustedContentInset.top
        let maxY = max(minY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        let current = tableView.contentOffset.y
        if action == .previous, current <= minY + 1 {
            pendingTapEdgeScrollDirection = .previous
            scrollDelegate?.scrollContainerRequestPreviousChapter(self)
        } else if action == .next, current >= maxY - 1 {
            pendingTapEdgeScrollDirection = .next
            scrollDelegate?.scrollContainerRequestNextChapter(self)
        } else {
            pendingTapEdgeScrollDirection = nil
            scrollByOnePage(direction: action)
        }
    }

    private func scrollByOnePage(direction: ReaderTapZoneConfiguration.Action, animated: Bool = true) {
        let minY = -tableView.adjustedContentInset.top
        let maxY = max(minY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        let current = tableView.contentOffset.y
        let distance = max(44, tableView.bounds.height - tableView.adjustedContentInset.top
            - tableView.adjustedContentInset.bottom - 44)
        let target = min(max(current + (direction == .previous ? -distance : distance), minY), maxY)
        guard abs(target - current) > 0.5 else { return }
        tableView.setContentOffset(CGPoint(x: tableView.contentOffset.x, y: target), animated: animated && tableView.window != nil)
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        flushDeferredChapterSyncIfNeeded()
        scrollDelegate?.scrollContainerDidEndScrolling(self)
    }

    /// Returns the actual line intersecting the top of the viewport along with
    /// its subline fraction (`0...0.99`) so offset and fraction belong to one line.
    struct ViewportSample {
        let contentRevision: String
        let totalPages: Int
        let chapterIndex: Int
        let chapterID: String
        let pageIndex: Int
        let textOffset: Int
        let lineOffsetFraction: CGFloat?
        let headerOffset: CGFloat?
    }

    var viewportSample: ViewportSample? {
        guard let path = activeReadingIndexPath(), chapters.indices.contains(path.section),
              chapters[path.section].slices.indices.contains(path.row) else { return nil }
        let chapter = chapters[path.section]
        let viewportTop = tableView.contentOffset.y + tableView.adjustedContentInset.top
        let header = path.row == 0 ? headerOffset(section: path.section, viewportTop: viewportTop) : nil
        let anchor = lineAnchor(at: path, viewportTop: viewportTop)
        return ViewportSample(contentRevision: chapter.contentRevision, totalPages: chapter.slices.count,
                              chapterIndex: chapter.chapterIndex, chapterID: chapter.chapterID,
                              pageIndex: path.row, textOffset: anchor.textOffset,
                              lineOffsetFraction: header == nil ? anchor.lineOffsetFraction : nil,
                              headerOffset: header)
    }

    private func lineAnchor(at path: IndexPath, viewportTop: CGFloat) -> (textOffset: Int, lineOffsetFraction: CGFloat?) {
        let range = chapters[path.section].slices[path.row].sourceUTF16Range
        let rect = tableView.rectForRow(at: path)
        guard let cell = tableView.cellForRow(at: path) as? MTSKReadScrollCell else {
            return (textOffset: range.location, lineOffsetFraction: nil)
        }
        cell.layoutIfNeeded()
        cell.textView.layoutIfNeeded()
        let y = max(0, viewportTop - rect.minY - cell.textView.frame.minY)
        if let lineAnchor = cell.textView.verticalLineAnchor(atVerticalPosition: y) {
            let maxValidOffset = range.length > 0 ? (NSMaxRange(range) - 1) : range.location
            let clampedOffset = min(max(range.location + max(0, lineAnchor.sourceOffset), range.location), maxValidOffset)
            return (textOffset: clampedOffset, lineOffsetFraction: lineAnchor.lineOffsetFraction)
        }
        return (textOffset: range.location, lineOffsetFraction: nil)
    }

    /// Approximate the top visible character within a slice rather than saving
    /// a raw pixel offset, which changes when paragraph spacing changes.
    private func headerOffset(section: Int, viewportTop: CGFloat) -> CGFloat? {
        let width = max(0, viewportLayout?.body.width ?? (view.bounds.width - 40))
        let height = resolvedHeaderMetrics(for: chapters[section], width: width).totalHeight
        guard height > 0 else { return nil }
        let rect = tableView.rectForRow(at: IndexPath(row: 0, section: section))
        let offset = viewportTop - rect.minY
        return offset >= 0 && offset < height ? offset : nil
    }

    private var isUpdatingChapters = false
    private var lastReportedChapterIndex: Int?
    private var lastReportedPageIndex: Int?

    public func setChapters(_ chapters: [ChapterSlice], scrollToChapter: Int = 0,
                            initialPage: Int = 0, initialTextOffset: Int? = nil,
                            initialHeaderOffset: CGFloat? = nil,
                            initialLineOffsetFraction: CGFloat? = nil) {
        isUpdatingChapters = true
        defer { isUpdatingChapters = false }
        self.chapters = chapters
        pendingTapEdgeScrollDirection = nil
        pendingClampedRestore = nil
        autoReadPath = nil
        autoReadTailDistance = nil
        self.desiredChapters = nil
        self.currentChapterIndex = scrollToChapter
        self.lastReportedChapterIndex = nil
        self.lastReportedPageIndex = nil
        tableView.reloadData()

        if let section = chapters.firstIndex(where: { $0.chapterIndex == scrollToChapter }),
           !chapters[section].slices.isEmpty {
            let row = min(max(initialPage, 0), chapters[section].slices.count - 1)
            let path = IndexPath(row: row, section: section)
            tableView.layoutIfNeeded()
            tableView.scrollToRow(at: path, at: .top, animated: false)
            let rect = tableView.rectForRow(at: path)
            let minY = -tableView.adjustedContentInset.top
            let maxY = max(minY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)

            func applyDesiredY(
                _ desiredY: CGFloat,
                maxY: CGFloat,
                textOffset: Int,
                lineFraction: CGFloat?,
                headerOffset: CGFloat?
            ) {
                tableView.contentOffset.y = min(max(desiredY, minY), maxY)
                if desiredY > maxY + 0.5 {
                    let sectionStartY = sectionVerticalOffset(forChapter: chapters[section].chapterIndex, in: chapters)
                    pendingClampedRestore = PendingClampedRestore(
                        chapterIndex: chapters[section].chapterIndex,
                        desiredOffsetInSection: desiredY - sectionStartY,
                        targetTextOffset: textOffset,
                        targetLineOffsetFraction: lineFraction,
                        targetHeaderOffset: headerOffset
                    )
                } else {
                    pendingClampedRestore = nil
                }
            }

            if let headerOffset = initialHeaderOffset, row == 0 {
                let width = max(0, viewportLayout?.body.width ?? (view.bounds.width - 40))
                let height = resolvedHeaderMetrics(for: chapters[section], width: width).totalHeight
                if height > 0 {
                    let clampedHeader = min(max(headerOffset, 0), max(height - 1, 0))
                    applyDesiredY(
                        rect.minY + clampedHeader - tableView.adjustedContentInset.top,
                        maxY: maxY,
                        textOffset: 0,
                        lineFraction: nil,
                        headerOffset: clampedHeader
                    )
                }
            } else if let offset = initialTextOffset, !(row == 0 && offset == 0 && initialLineOffsetFraction == nil) {
                let slice = chapters[section].slices[row]
                let range = slice.sourceUTF16Range
                let maxLocal = max(0, range.length - 1)
                let localOffset = min(max(0, offset - range.location), maxLocal)
                let fraction = min(max(CGFloat(localOffset) / CGFloat(max(range.length, 1)), 0), 1)
                tableView.layoutIfNeeded()
                let cell = tableView.cellForRow(at: path) as? MTSKReadScrollCell
                cell?.layoutIfNeeded()
                cell?.textView.layoutIfNeeded()
                let width = max(0, (viewportLayout?.body.width ?? (view.bounds.width - 40)))
                let defaultHeader: CGFloat = row == 0
                    ? resolvedHeaderMetrics(for: chapters[section], width: width).totalHeight
                    : 0
                let header = cell?.textView.frame.minY ?? defaultHeader
                let bodyHeight = row < chapters[section].heights.count ? pixelAligned(max(0, chapters[section].heights[row])) : 0
                let position: CGFloat
                if let cell, cell.textView.updateFrameRef() || cell.textView.frameRef != nil,
                   let exact = cell.textView.verticalPosition(forTextOffset: localOffset, lineOffsetFraction: initialLineOffsetFraction) {
                    position = exact
                } else if pixelAligned(width) > 1, bodyHeight > 1 {
                    let scratch = MTSKTextReadTV(frame: CGRect(origin: .zero, size: CGSize(width: pixelAligned(width), height: bodyHeight)))
                    scratch.attributedString = slice.attributedString
                    scratch.updateFrameRef()
                    position = scratch.verticalPosition(forTextOffset: localOffset, lineOffsetFraction: initialLineOffsetFraction)
                        ?? fraction * bodyHeight
                } else {
                    position = fraction * bodyHeight
                }
                let updatedMaxY = max(minY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
                applyDesiredY(
                    rect.minY + header + position - tableView.adjustedContentInset.top,
                    maxY: updatedMaxY,
                    textOffset: max(0, offset),
                    lineFraction: initialLineOffsetFraction,
                    headerOffset: nil
                )
            } else {
                let targetY = min(max(rect.minY - tableView.adjustedContentInset.top, minY), maxY)
                if rect.minY > 0 || tableView.contentOffset.y != targetY {
                    tableView.contentOffset.y = targetY
                }
                pendingClampedRestore = nil
            }
        }
        tableView.visibleCells.forEach { applySpeechRange(to: $0) }
    }

    /// 无缝同步相邻章节（对齐香色闺阁 ReadScrollContainer 多 section 拼接与 clearPreSection 偏移补偿）。
    /// - 惯性滚动进行中若需移除上方旧章节，先只追加下方新章节（ΔY = 0，不打断 UIScrollView 惯性减速），
    ///   待滚动停止后再回收上方章节并补偿 contentOffset.y。
    public func syncChapters(_ updatedChapters: [ChapterSlice], anchorChapterIndex: Int) {
        let sortedUpdated = updatedChapters.sorted { $0.chapterIndex < $1.chapterIndex }
        guard sortedUpdated != chapters else {
            desiredChapters = nil
            return
        }
        guard chapters.contains(where: { $0.chapterIndex == anchorChapterIndex }),
              sortedUpdated.contains(where: { $0.chapterIndex == anchorChapterIndex }) else {
            return
        }

        if isActivelyScrolling {
            // 惯性滚动期间保留当前已在 anchor 上方的章节，避免在减速中途负向改写 contentOffset；
            // 同时立即把新预排好的下一章追加到底部（ΔY == 0），确保跨章连续滑动永不触底反弹。
            let existingBeforeAnchor = chapters.filter { $0.chapterIndex < anchorChapterIndex }
            let updatedFromAnchor = sortedUpdated.filter { $0.chapterIndex >= anchorChapterIndex }
            let appendOnlyList = existingBeforeAnchor + updatedFromAnchor
            desiredChapters = sortedUpdated
            if appendOnlyList != chapters {
                applyChapterListPreservingOffset(appendOnlyList, anchorChapterIndex: anchorChapterIndex)
            }
            return
        }

        desiredChapters = nil
        applyChapterListPreservingOffset(sortedUpdated, anchorChapterIndex: anchorChapterIndex)
    }

    private func applyChapterListPreservingOffset(_ newChapters: [ChapterSlice], anchorChapterIndex: Int) {
        guard newChapters != chapters else { return }
        let previousFirstIndex = chapters.first?.chapterIndex
        let previousLastIndex = chapters.last?.chapterIndex
        let savedOffset = tableView.contentOffset
        let minY = -tableView.adjustedContentInset.top

        // 优先走纯尾部追加快速路径：跳过新旧列表全量 sectionVerticalOffset 累加。
        let isAppendOnly = newChapters.count > chapters.count &&
                           chapters == Array(newChapters.prefix(chapters.count))
        let deltaY: CGFloat
        if isAppendOnly {
            deltaY = 0
        } else {
            let oldOffsetBeforeAnchor = sectionVerticalOffset(forChapter: anchorChapterIndex, in: chapters)
            let newOffsetBeforeAnchor = sectionVerticalOffset(forChapter: anchorChapterIndex, in: newChapters)
            deltaY = newOffsetBeforeAnchor - oldOffsetBeforeAnchor
        }

        autoReadPath = nil
        autoReadTailDistance = nil

        if isAppendOnly {
            isUpdatingChapters = true
            let oldCount = chapters.count
            let newCount = newChapters.count
            let addedSections = IndexSet(integersIn: oldCount..<newCount)
            self.chapters = newChapters
            UIView.performWithoutAnimation {
                tableView.insertSections(addedSections, with: .none)
            }
            isUpdatingChapters = false
        } else {
            isUpdatingChapters = true
            let targetY = max(minY, savedOffset.y + deltaY)
            UIView.performWithoutAnimation {
                self.chapters = newChapters
                tableView.reloadData()
                if abs(deltaY) > 0.001 || abs(tableView.contentOffset.y - targetY) > 0.001 {
                    tableView.contentOffset = CGPoint(x: savedOffset.x, y: targetY)
                }
                tableView.layoutIfNeeded()
                if abs(tableView.contentOffset.y - targetY) > 0.5 {
                    tableView.contentOffset = CGPoint(x: savedOffset.x, y: targetY)
                }
            }
            isUpdatingChapters = false
            tableView.visibleCells.forEach { applySpeechRange(to: $0) }
        }

        if let pending = pendingClampedRestore, !isActivelyScrolling {
            if newChapters.contains(where: { $0.chapterIndex == pending.chapterIndex }) {
                isUpdatingChapters = true
                tableView.layoutIfNeeded()
                let sectionStartY = sectionVerticalOffset(forChapter: pending.chapterIndex, in: newChapters)
                let targetY = sectionStartY + pending.desiredOffsetInSection
                let newMaxY = max(minY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
                if newMaxY > tableView.contentOffset.y + 0.5 {
                    let clampedTargetY = min(max(targetY, minY), newMaxY)
                    UIView.performWithoutAnimation {
                        tableView.contentOffset = CGPoint(x: savedOffset.x, y: clampedTargetY)
                    }
                    tableView.layoutIfNeeded()
                    let reachedTarget = abs(clampedTargetY - targetY) <= 0.5
                    if reachedTarget {
                        pendingClampedRestore = nil
                    }
                    isUpdatingChapters = false
                    if reachedTarget {
                        scrollDelegate?.scrollContainerDidEndScrolling(self)
                    }
                    return
                } else {
                    isUpdatingChapters = false
                    if targetY <= newMaxY + 0.5 {
                        pendingClampedRestore = nil
                    }
                }
            } else {
                pendingClampedRestore = nil
            }
        }

        if let pendingTap = pendingTapEdgeScrollDirection {
            let didPrepend = pendingTap == .previous
                && previousFirstIndex != nil
                && (newChapters.first?.chapterIndex ?? Int.max) < previousFirstIndex!
            let didAppend = pendingTap == .next
                && previousLastIndex != nil
                && (newChapters.last?.chapterIndex ?? Int.min) > previousLastIndex!
            if didPrepend || didAppend {
                pendingTapEdgeScrollDirection = nil
                tableView.layoutIfNeeded()
                scrollByOnePage(direction: pendingTap)
            }
        }
    }

    private func sectionVerticalOffset(forChapter chapterIndex: Int, in list: [ChapterSlice]) -> CGFloat {
        guard let targetSection = list.firstIndex(where: { $0.chapterIndex == chapterIndex }) else { return 0 }
        var total: CGFloat = 0
        for section in 0..<targetSection {
            total += sectionHeight(for: list[section])
        }
        return total
    }

    public func sectionHeight(for chapter: ChapterSlice) -> CGFloat {
        guard !chapter.heights.isEmpty else { return 0 }
        var total: CGFloat = 0
        let width = max(0, (viewportLayout?.body.width ?? (view.bounds.width - 40)))
        let metrics = resolvedHeaderMetrics(for: chapter, width: width)
        for (row, baseHeight) in chapter.heights.enumerated() {
            if row == 0, metrics.totalHeight > 0 {
                total += baseHeight + metrics.totalHeight
            } else {
                total += baseHeight
            }
        }
        total += chapterEndSpacing
        return total
    }

    public func updateSpeechPosition(chapterIndex: Int, range: NSRange?, autoFollow: Bool) {
        activeSpeechChapterIndex = range == nil ? nil : chapterIndex
        activeSpeechRange = range

        guard let range,
              let section = chapters.firstIndex(where: { $0.chapterIndex == chapterIndex }) else {
            tableView.visibleCells.forEach { applySpeechRange(to: $0) }
            return
        }

        if autoFollow,
           let row = chapters[section].slices.firstIndex(where: {
               NSIntersectionRange($0.sourceUTF16Range, range).length > 0
           }),
           tableView.indexPathsForVisibleRows?.contains(IndexPath(row: row, section: section)) != true {
            pendingClampedRestore = nil
            tableView.scrollToRow(at: IndexPath(row: row, section: section), at: .middle, animated: true)
        }
        tableView.visibleCells.forEach { applySpeechRange(to: $0) }
    }

    // MARK: - CADisplayLink 自动阅读 (Auto-Read Engine)

    func startAutoRead(pace: Int) {
        pendingTapEdgeScrollDirection = nil
        pendingClampedRestore = nil
        autoReadPace = pace
        guard autoReadDisplayLink == nil else { return }
        let displayLink = CADisplayLink(target: self, selector: #selector(autoReadTiming(_:)))
        displayLink.add(to: .main, forMode: .default)
        autoReadDisplayLink = displayLink
    }

    func stopAutoRead() {
        autoReadDisplayLink?.invalidate()
        autoReadDisplayLink = nil
        autoReadPath = nil
        autoReadVelocity = 0
        autoReadRemainder = 0
        autoReadTailDistance = nil
        autoReadProgressElapsed = 0
    }

    /// CADisplayLink 强引用 target：离开屏幕时必须停掉，否则阅读页关了它还在跑、容器也释放不掉。
    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopAutoRead()
    }

    @objc private func autoReadTiming(_ link: CADisplayLink) {
        guard tableView.window?.windowScene?.activationState == .foregroundActive else { return }
        advanceAutoRead(elapsed: CGFloat(min(max(link.targetTimestamp - link.timestamp, 0), 0.1)))
    }

    func advanceAutoRead(elapsed: CGFloat) {
        guard isAutoReading, !isChromeVisible, !hasTextSelection, !isActivelyScrolling,
              !isUpdatingChapters, elapsed > 0,
              let path = activeReadingIndexPath(), chapters.indices.contains(path.section),
              chapters[path.section].slices.indices.contains(path.row) else { return }

        let insets = tableView.adjustedContentInset
        let viewportHeight = max(1, tableView.bounds.height - insets.top - insets.bottom)
        if autoReadPath != path {
            autoReadPath = path
            autoReadUnits = ReaderAutoReadPace.readingUnits(in: chapters[path.section].slices[path.row].attributedString.string)
            autoReadSliceHeight = tableView.rectForRow(at: path).height
        }
        let target = ReaderAutoReadPace.scrollVelocity(
            units: autoReadUnits, sectionHeight: autoReadSliceHeight,
            viewportHeight: viewportHeight, pace: autoReadPace
        )
        autoReadVelocity = autoReadVelocity > 0
            ? autoReadVelocity + (target - autoReadVelocity) * min(1, elapsed / 0.65)
            : target

        let maxY = max(-insets.top, tableView.contentSize.height - tableView.bounds.height + insets.bottom)
        let offset = tableView.contentOffset
        if offset.y >= maxY {
            // Allow time to read text still visible below the reading position at the end of the scroll range.
            let tail = autoReadTailDistance ?? min(tableView.contentSize.height, viewportHeight * 0.72)
            let remaining = tail - autoReadVelocity * elapsed
            autoReadTailDistance = remaining
            if remaining <= 0 { finishAutoReadTail() }
            return
        }

        autoReadTailDistance = nil
        let scale = max(tableView.traitCollection.displayScale, 1)
        let distance = autoReadRemainder + autoReadVelocity * elapsed
        let pixels = (distance * scale).rounded(.down)
        autoReadRemainder = distance - pixels / scale
        if pixels > 0 {
            tableView.contentOffset.y = min(maxY, offset.y + pixels / scale)
        }
        autoReadProgressElapsed += elapsed
        if autoReadProgressElapsed >= 2 {
            autoReadProgressElapsed = 0
            onAutoReadProgress?()
        }
    }

    private func finishAutoReadTail() {
        guard let lastChapter = chapters.last, !lastChapter.slices.isEmpty else { return }
        let page = lastChapter.slices.count - 1
        currentChapterIndex = lastChapter.chapterIndex
        lastReportedChapterIndex = lastChapter.chapterIndex
        lastReportedPageIndex = page
        scrollDelegate?.scrollContainer(self, didProgressChapter: lastChapter.chapterIndex, pageIndex: page)
        if chapters.last?.chapterIndex == lastChapter.chapterIndex {
            onAutoReadBoundary?(lastChapter.chapterIndex)
        }
    }

    // MARK: - UITableViewDataSource & Delegate

    public func numberOfSections(in tableView: UITableView) -> Int {
        chapters.count
    }

    public func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard section < chapters.count else { return 0 }
        return chapters[section].slices.count
    }

    public func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        guard indexPath.section < chapters.count else { return 44 }
        let chapter = chapters[indexPath.section]
        guard indexPath.row < chapter.heights.count else { return 44 }
        let baseHeight = chapter.heights[indexPath.row]
        var total = baseHeight
        // 章首大标题只在每章首行出现，与「页眉」开关解耦。
        if indexPath.row == 0 {
            let width = max(0, (viewportLayout?.body.width ?? (view.bounds.width - 40)))
            let metrics = resolvedHeaderMetrics(for: chapter, width: width)
            total += metrics.totalHeight
        }
        if indexPath.row == chapter.heights.count - 1 {
            total += chapterEndSpacing
        }
        return total
    }

    public func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: MTSKReadScrollCell.reuseID, for: indexPath) as! MTSKReadScrollCell
        cell.textView.frameCache = frameCache
        if let body = viewportLayout?.body {
            cell.bodyLeft = body.minX
            cell.bodyRight = max(0, view.bounds.width - body.maxX)
        }
        guard indexPath.section < chapters.count else { return cell }
        let chapter = chapters[indexPath.section]
        guard indexPath.row < chapter.slices.count else { return cell }

        let width = max(0, (viewportLayout?.body.width ?? (view.bounds.width - cell.bodyLeft - cell.bodyRight)))
        let metrics = resolvedHeaderMetrics(for: chapter, width: width)
        cell.headerTopSpacing = metrics.topSpacing
        cell.headerBottomSpacing = metrics.bottomSpacing
        cell.headerFont = metrics.font
        cell.headerTextHeight = metrics.textHeight
        cell.headerTextColor = themeTextColor
        cell.headerAlignment = titleStyle.alignment
        cell.trailingSpacing = (indexPath.row == chapter.slices.count - 1) ? chapterEndSpacing : 0

        let commentColor = themeSubTextColor ?? themeTextColor.withAlphaComponent(0.6)
        cell.titleMediaButton.commentColor = commentColor
        cell.textView.inlineMediaColor = commentColor

        if indexPath.row == 0, metrics.textHeight > 0, let block = metrics.block {
            cell.chapterHeaderLabel.attributedText = block.attributedText
            cell.chapterHeaderLabel.textColor = themeTextColor
            cell.chapterHeaderLabel.numberOfLines = 0
            cell.chapterHeaderLabel.isHidden = false
        } else {
            cell.chapterHeaderLabel.attributedText = nil
            cell.chapterHeaderLabel.text = nil
            cell.chapterHeaderLabel.isHidden = true
        }

        let action: (String) -> Void = { [weak self] script in self?.onInlineAction?(script, chapter.sourceID, chapter.chapterURL, chapter.chapterTitle) }
        cell.textView.onInlineAction = action
        cell.textView.inlineMediaViewFactory = { [weak self] attachment, frame in
            self?.inlineMediaViewFactory?(attachment, frame, chapter.chapterURL)
        }
        cell.titleMediaButton.onAction = action
        cell.titleMediaButton.media = indexPath.row == 0 ? ReaderInlineMedia.titleAttachment(chapter.titleMediaSource) : nil
        let slice = chapter.slices[indexPath.row]
        let baseHeight = indexPath.row < chapter.heights.count ? chapter.heights[indexPath.row] : cell.contentView.bounds.height
        let textY = (indexPath.row == 0 && metrics.textHeight > 0 && metrics.block != nil)
            ? (metrics.topSpacing + metrics.textHeight + metrics.bottomSpacing)
            : 0
        // 先将 textView 设为目标切片的精确尺寸（像素对齐，与后台预热一致）再赋 attributedString，使 CTFrame 只按目标尺寸构建/命中缓存一次。
        let alignedWidth = pixelAligned(width)
        let alignedHeight = pixelAligned(max(0, baseHeight))
        cell.textView.frame = CGRect(x: cell.bodyLeft, y: textY, width: alignedWidth, height: alignedHeight)
        cell.textView.speakingColor = speakingColor
        cell.textView.attributedString = slice.attributedString
        cell.textView.annotations = annotationProvider?(chapter, slice) ?? []
        cell.textView.setParagraphLayer(paragraphLayer, chapterID: chapter.chapterID, sourceID: chapter.sourceID,
                                           range: slice.sourceUTF16Range)
        if let selection = activeSelection,
           selection.chapterIndex == chapter.chapterIndex,
           selection.sliceIndex == indexPath.row {
            cell.textView.selectedRange = selection.localRange
        } else {
            cell.textView.selectedRange = nil
        }
        cell.textView.speakingRange = resolvedSpeechRange(for: slice, chapterIndex: chapter.chapterIndex)
        cell.setNeedsLayout()
        return cell
    }

    public func tableView(_ tableView: UITableView, prefetchRowsAt indexPaths: [IndexPath]) {
        let width = pixelAligned(max(0, viewportLayout?.body.width ?? (view.bounds.width - 40)))
        guard width > 1 else { return }
        var items: [MTSKTextFramePrewarmItem] = []
        items.reserveCapacity(min(indexPaths.count, Self.maximumPrefetchItems))
        for path in indexPaths {
            guard items.count < Self.maximumPrefetchItems else { break }
            guard chapters.indices.contains(path.section),
                  chapters[path.section].slices.indices.contains(path.row),
                  chapters[path.section].heights.indices.contains(path.row) else { continue }
            let height = pixelAligned(max(0, chapters[path.section].heights[path.row]))
            guard height > 1 else { continue }
            let attributed = chapters[path.section].slices[path.row].attributedString
            let size = CGSize(width: width, height: height)
            guard !frameCache.isCached(for: attributed, size: size) else { continue }
            items.append(MTSKTextFramePrewarmItem(attributedString: attributed, size: size))
        }
        guard !items.isEmpty else { return }
        framePrewarmQueue.async { [frameCache] in
            for item in items {
                frameCache.prewarm(for: item.attributedString, size: item.size)
            }
        }
    }

    private func resolvedSpeechRange(for slice: MTSKTextSlice, chapterIndex: Int) -> NSRange? {
        guard let activeSpeechRange, activeSpeechChapterIndex == chapterIndex else { return nil }
        let intersection = NSIntersectionRange(activeSpeechRange, slice.sourceUTF16Range)
        guard intersection.length > 0 else { return nil }
        return NSRange(
            location: intersection.location - slice.sourceUTF16Range.location,
            length: intersection.length
        )
    }

    private func applySpeechRange(to cell: UITableViewCell) {
        guard let indexPath = tableView.indexPath(for: cell),
              indexPath.section < chapters.count,
              indexPath.row < chapters[indexPath.section].slices.count else {
            return
        }
        let chapter = chapters[indexPath.section]
        applySpeechRange(
            to: cell,
            slice: chapter.slices[indexPath.row],
            chapterIndex: chapter.chapterIndex
        )
    }

    private func applySpeechRange(to cell: UITableViewCell, slice: MTSKTextSlice, chapterIndex: Int) {
        guard let cell = cell as? MTSKReadScrollCell else { return }
        cell.textView.speakingRange = resolvedSpeechRange(for: slice, chapterIndex: chapterIndex)
    }

    public func scrollToPage(_ pageIndex: Int, animated: Bool) {
        guard !chapters.isEmpty else { return }
        pendingClampedRestore = nil
        let section = chapters.firstIndex(where: { $0.chapterIndex == currentChapterIndex }) ?? 0
        guard chapters.indices.contains(section), !chapters[section].slices.isEmpty else { return }
        let row = min(max(pageIndex, 0), chapters[section].slices.count - 1)
        let path = IndexPath(row: row, section: section)
        tableView.scrollToRow(at: path, at: .top, animated: animated)
        if !animated {
            tableView.layoutIfNeeded()
            let rect = tableView.rectForRow(at: path)
            let minY = -tableView.adjustedContentInset.top
            let maxY = max(minY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
            tableView.contentOffset.y = min(max(rect.minY, minY), maxY)
        }
    }

    private var lastEdgeRequestTime: Date = .distantPast
    private var didReportUserNavigation = false

    func settledReadingPage() -> (chapter: Int, page: Int)? {
        guard let path = activeReadingIndexPath(), chapters.indices.contains(path.section),
              chapters[path.section].slices.indices.contains(path.row) else { return nil }
        currentChapterIndex = chapters[path.section].chapterIndex
        lastReportedChapterIndex = currentChapterIndex
        lastReportedPageIndex = path.row
        return (currentChapterIndex, path.row)
    }

    private func activeReadingIndexPath() -> IndexPath? {
        // 章、切片、行内偏移使用同一个视口顶点，避免跨行切片或跨章时提前认领下一页。
        let probeY = max(0, tableView.contentOffset.y + tableView.adjustedContentInset.top + 0.5)
        let probePoint = CGPoint(x: max(1, tableView.bounds.midX), y: probeY)
        if let probed = tableView.indexPathForRow(at: probePoint) {
            return probed
        }
        return tableView.indexPathsForVisibleRows?.sorted().first
    }

    public func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        (cell as? MTSKReadScrollCell)?.textView.stopInlineMedia()
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        pendingTapEdgeScrollDirection = nil
        pendingClampedRestore = nil
    }

    // 边界检测触发无缝前后章加载与页码进度同步
    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isUpdatingChapters else { return }
        if (scrollView.isTracking || scrollView.isDragging), hasTextSelection {
            clearSelection()
        }
        if scrollView.isTracking || scrollView.isDragging {
            if !didReportUserNavigation {
                didReportUserNavigation = true
                scrollDelegate?.scrollContainerDidBeginUserNavigation(self)
            }
        } else if !scrollView.isDecelerating {
            didReportUserNavigation = false
        }
        if let activePath = activeReadingIndexPath(), activePath.section < chapters.count {
            let chapterIdx = chapters[activePath.section].chapterIndex
            currentChapterIndex = chapterIdx
            if lastReportedChapterIndex != chapterIdx || lastReportedPageIndex != activePath.row {
                lastReportedChapterIndex = chapterIdx
                lastReportedPageIndex = activePath.row
                scrollDelegate?.scrollContainer(self, didProgressChapter: chapterIdx, pageIndex: activePath.row)
            }
        }

        guard !isAutoReading else { return }
        let now = Date()
        guard now.timeIntervalSince(lastEdgeRequestTime) > 1.0 else { return }

        let offsetY = scrollView.contentOffset.y
        if offsetY < -70 {
            lastEdgeRequestTime = now
            scrollDelegate?.scrollContainerRequestPreviousChapter(self)
        } else {
            let maxOffsetY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
            if offsetY > maxOffsetY + 70 {
                lastEdgeRequestTime = now
                scrollDelegate?.scrollContainerRequestNextChapter(self)
            }
        }
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard !decelerate else { return }
        didReportUserNavigation = false
        flushDeferredChapterSyncIfNeeded()
        scrollDelegate?.scrollContainerDidEndScrolling(self)
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        didReportUserNavigation = false
        flushDeferredChapterSyncIfNeeded()
        scrollDelegate?.scrollContainerDidEndScrolling(self)
    }

    private func flushDeferredChapterSyncIfNeeded() {
        guard !isActivelyScrolling, let pending = desiredChapters else { return }
        desiredChapters = nil
        // 锚点章节不在待应用列表或当前列表里时，偏移补偿会算错，直接放弃这次延迟同步，由宿主下次同步补上。
        guard pending.contains(where: { $0.chapterIndex == currentChapterIndex }),
              chapters.contains(where: { $0.chapterIndex == currentChapterIndex }) else { return }
        applyChapterListPreservingOffset(pending, anchorChapterIndex: currentChapterIndex)
    }
}
