//
//  MTSKReadPageViewController.swift
//  mtsk
//
//  Ported from 香色闺阁 (TextRPageContainerPage).
//  Individual page view controller with CoreText canvas, header/footer widgets,
//  and selection magnifier/cursors.
//

import UIKit

public struct MTSKTextSlice: Equatable {
    public let attributedString: NSAttributedString
    public let sourceUTF16Range: NSRange

    public init(attributedString: NSAttributedString, sourceUTF16Range: NSRange) {
        self.attributedString = attributedString
        self.sourceUTF16Range = sourceUTF16Range
    }
}

public struct MTSKPageViewModel: Equatable {
    public let chapterIndex: Int
    public let chapterTitle: String
    public let titleMediaSource: String
    public let chapterID: String
    public let chapterURL: String
    public let sourceID: String
    public let pageIndex: Int
    public let totalPages: Int
    public let attributedString: NSAttributedString
    public let secondaryAttributedString: NSAttributedString? // iPad 双栏右侧文字
    public let sourceUTF16Range: NSRange
    public let secondarySourceUTF16Range: NSRange?
    /// 即使章末双栏页只有左半栏正文（`secondaryAttributedString == nil`），也保持双栏布局与中脊阴影。
    public let isDoubleColumnSpread: Bool
    /// 章首页（第一页）顶部的大号标题块；其它页为 nil。
    public let titleBlock: MTSKChapterTitleBlock?

    public init(
        chapterIndex: Int,
        chapterTitle: String,
        titleMediaSource: String = "",
        chapterID: String = "",
        chapterURL: String = "",
        sourceID: String = "",
        pageIndex: Int,
        totalPages: Int,
        attributedString: NSAttributedString,
        secondaryAttributedString: NSAttributedString? = nil,
        sourceUTF16Range: NSRange = NSRange(location: 0, length: 0),
        secondarySourceUTF16Range: NSRange? = nil,
        isDoubleColumnSpread: Bool? = nil,
        titleBlock: MTSKChapterTitleBlock? = nil
    ) {
        self.titleBlock = titleBlock
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.titleMediaSource = titleMediaSource
        self.chapterID = chapterID
        self.chapterURL = chapterURL
        self.sourceID = sourceID
        self.pageIndex = pageIndex
        self.totalPages = totalPages
        self.attributedString = attributedString
        self.secondaryAttributedString = secondaryAttributedString
        self.sourceUTF16Range = sourceUTF16Range
        self.secondarySourceUTF16Range = secondarySourceUTF16Range
        self.isDoubleColumnSpread = isDoubleColumnSpread ?? (secondaryAttributedString != nil)
    }

    /// 当前页是否实际显示章首大标题（仅章首页且大标题文本测量高度 > 0）。
    func displaysChapterHeading(maxHeadingHeight: CGFloat? = nil) -> Bool {
        guard pageIndex == 0, let block = titleBlock else { return false }
        if let maxHeadingHeight {
            return block.resolvedMetrics(maxHeight: maxHeadingHeight).textHeight > 0
        }
        return block.textHeight > 0
    }

    /// 章节第一页实际显示章首大标题时隐藏页眉章节标题，避免重复；第二页起或无有效大标题时遵循原设置。
    func shouldShowHeaderChapterTitle(
        visibility: ReaderPageInfoVisibility,
        maxHeadingHeight: CGFloat? = nil
    ) -> Bool {
        visibility.showChapterTitle
            && !chapterTitle.isEmpty
            && !displaysChapterHeading(maxHeadingHeight: maxHeadingHeight)
    }
}

public protocol MTSKReadPageViewControllerDelegate: AnyObject {
    func pageViewControllerDidTapCenter(_ controller: MTSKReadPageViewController)
    func pageViewControllerDidTapPrevious(_ controller: MTSKReadPageViewController)
    func pageViewControllerDidTapNext(_ controller: MTSKReadPageViewController)
    func pageViewController(_ controller: MTSKReadPageViewController, didSelectText text: String)
    func pageViewController(_ controller: MTSKReadPageViewController, configureRole selection: ReaderRoleSelection)
    func pageViewController(_ controller: MTSKReadPageViewController, didPerformAction context: ReaderSelectionActionContext)
}

public extension MTSKReadPageViewControllerDelegate {
    func pageViewController(_ controller: MTSKReadPageViewController, configureRole selection: ReaderRoleSelection) {}
    func pageViewController(_ controller: MTSKReadPageViewController, didPerformAction context: ReaderSelectionActionContext) {}
}

public final class MTSKReadPageViewController: UIViewController, UIGestureRecognizerDelegate {
    public weak var delegate: MTSKReadPageViewControllerDelegate?
    var onInlineAction: ((String, String, String, String) -> Void)?
    var inlineMediaViewFactory: ReaderInlineMediaViewFactory?
    private let titleMediaButton = ReaderInlineMediaButton()

    public var pageModel: MTSKPageViewModel? {
        didSet {
            applyPageModel()
        }
    }

    public var isDoubleColumn: Bool = false {
        didSet {
            guard oldValue != isDoubleColumn else { return }
            updateLayout()
        }
    }

    public var themeBackgroundColor: UIColor = .systemBackground {
        didSet {
            guard oldValue != themeBackgroundColor else { return }
            viewIfLoaded?.backgroundColor = themeBackgroundColor
            updateSpineGutterAppearance()
        }
    }

    public var themeBackgroundImage: UIImage? {
        didSet {
            guard oldValue !== themeBackgroundImage else { return }
            applyBackgroundImage()
        }
    }

    var themeSubTextColor: UIColor? {
        didSet {
            guard oldValue != themeSubTextColor else { return }
            applyThemeTextColor()
        }
    }

    public var themeTextColor: UIColor = .label {
        didSet {
            guard oldValue != themeTextColor else { return }
            applyThemeTextColor()
        }
    }

    /// 页内信息可见性。六个开关的唯一真相来源，与 SwiftUI 外层状态栏共用同一份配置。
    public var pageInfoVisibility = ReaderPageInfoVisibility() {
        didSet {
            guard oldValue != pageInfoVisibility else { return }
            applyChromeContent()
        }
    }

    /// 页内挂件位置契约（相对页面边缘的绝对距离）。
    public var widgetInsets = ReaderPageWidgetInsets() {
        didSet {
            guard oldValue != widgetInsets else { return }
            view.setNeedsLayout()
        }
    }

    /// 当前全书章节数。属于**显示元数据**：目录变化时只刷新页脚百分比，
    /// 不重新排版正文、不动滚动位置。分页模型里不再固化这个值——相邻章节的
    /// 排版缓存因此不会带着旧分母复活。
    public var totalChapterCount: Int = 1 {
        didSet {
            guard oldValue != totalChapterCount else { return }
            applyChromeContent()
        }
    }

    /// 书名：用于「书名（每章首页）」页眉/页脚模块，由容器下发。
    public var bookTitle: String = "" {
        didSet {
            guard oldValue != bookTitle else { return }
            applyChromeContent()
        }
    }

    /// 时钟与电量。由 SwiftUI 表层下发，本类不自起 timer、不读 UIDevice。
    public var pageInfoSnapshot = ReaderPageInfoSnapshot(clockText: "", batteryLevel: nil) {
        didSet {
            guard oldValue != pageInfoSnapshot else { return }
            applyChromeContent()
        }
    }

    // 页面边距与挂件位置
    var viewportLayout: ReaderViewportLayout? { didSet { viewIfLoaded?.setNeedsLayout() } }

    public var topMargin: CGFloat = 40
    public var bottomMargin: CGFloat = 40
    public var leftMargin: CGFloat = 20
    public var rightMargin: CGFloat = 20

    // 视图组件
    private let backgroundImageView = UIImageView()
    public let titleLabel = UILabel()
    /// 章首页正文顶部的大号标题（只在第一页出现）。
    private let chapterHeadingLabel = UILabel()
    public let textViewL = MTSKTextReadTV()
    public let textViewR = MTSKTextReadTV()

    public var speakingColor: UIColor = UIColor.systemOrange.withAlphaComponent(0.18) {
        didSet {
            guard oldValue != speakingColor else { return }
            textViewL.speakingColor = speakingColor
            textViewR.speakingColor = speakingColor
        }
    }

    // 底部状态栏挂件
    public let footerWidget = UIView()
    public let timeLabel = UILabel()
    public let progressLabel = UILabel()
    public let batteryLabel = UILabel()
    let batteryIndicator = MTSKBatteryIndicatorView()
    /// 模块化页眉 / 页脚栏：按 `ReaderPageBarLayoutSolver` 排布左右槽位模块。
    let headerBarView = ReaderPageBarUIKitView()
    let footerBarView = ReaderPageBarUIKitView()

    // 选词交互组件
    private var selectionOverlay: ReaderSelectionOverlayController?
    public var supportedSelectionMenuItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases) {
        didSet {
            selectionOverlay?.supportedItems = supportedSelectionMenuItems
        }
    }
    private var editingAnnotation: ReaderTextAnnotationItem?

    /// 最近一次选词手势（长按/拖光标）结束的时间。九宫格点按已上移到容器，
    /// 用它排除“长按松手”被误判成一次点按翻页。
    static var lastSelectionGestureEnd = Date.distantPast

    private var currentActiveCanvas: MTSKTextReadTV?
    private var selectionAnchor: Int?
    private var isDraggingCursor = false
    private var draggingLeftCursor = false

    /// 长按进入「拖动按词」状态后的锚点：按下时的画布、文本、起点，以及拖动状态机。
    /// 为空表示还停在「静止长按选整段」阶段。
    private struct LongPressWordDrag {
        let canvas: MTSKTextReadTV
        let text: NSString
        let startPoint: CGPoint
        let paragraphRange: NSRange
        var dragState: ReaderSelectionDragState
    }

    private var longPressWordDrag: LongPressWordDrag?

    public override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
        setupGestures()
    }

    private func setupUI() {
        view.backgroundColor = themeBackgroundColor
        backgroundImageView.contentMode = .scaleToFill
        backgroundImageView.isUserInteractionEnabled = false
        backgroundImageView.accessibilityElementsHidden = true
        backgroundImageView.isOpaque = true
        backgroundImageView.frame = view.bounds
        backgroundImageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(backgroundImageView, at: 0)
        applyBackgroundImage()
        textViewL.speakingColor = speakingColor
        textViewR.speakingColor = speakingColor

        // 顶部章节标题
        titleLabel.font = pageInfoVisibility.headerStyle.font
        titleLabel.accessibilityIdentifier = "reader.page.title"
        view.addSubview(titleLabel)

        chapterHeadingLabel.numberOfLines = 0
        chapterHeadingLabel.accessibilityIdentifier = "reader.page.heading"
        chapterHeadingLabel.isHidden = true
        view.addSubview(chapterHeadingLabel)
        view.addSubview(titleMediaButton)
        titleMediaButton.onAction = { [weak self] action in
            guard let self, let model = self.pageModel else { return }
            self.onInlineAction?(action, model.sourceID, model.chapterURL, model.chapterTitle)
        }

        // 正文画布
        textViewL.accessibilityIdentifier = "reader.canvas.left"
        textViewR.accessibilityIdentifier = "reader.canvas.right"
        view.addSubview(textViewL)
        view.addSubview(textViewR)
        textViewR.isHidden = true

        // iPad 双栏书脊折痕阴影（仅在双栏模式下显示）
        spineGutterView.isUserInteractionEnabled = false
        spineGutterView.isHidden = true
        spineGutterView.accessibilityIdentifier = "reader.canvas.spine"
        spineGutterGradient.startPoint = CGPoint(x: 0, y: 0.5)
        spineGutterGradient.endPoint = CGPoint(x: 1, y: 0.5)
        spineGutterGradient.locations = [0, 0.42, 0.5, 0.58, 1]
        spineGutterView.layer.addSublayer(spineGutterGradient)
        view.addSubview(spineGutterView)
        updateSpineGutterAppearance()

        // 底部挂件
        footerWidget.backgroundColor = .clear
        view.addSubview(footerWidget)

        let footerFont = pageInfoVisibility.footerStyle.font
        timeLabel.font = footerFont
        timeLabel.lineBreakMode = .byTruncatingTail
        footerWidget.addSubview(timeLabel)

        progressLabel.font = footerFont
        progressLabel.lineBreakMode = .byTruncatingTail
        progressLabel.textAlignment = .right
        // 分页模式下 SwiftUI 外层状态栏整体关闭，页内信息只此一份；UI 测试
        // 依赖这个标识读取进度，所以由阅读内核的页脚继续提供。
        progressLabel.accessibilityIdentifier = "reader.progress"
        footerWidget.addSubview(progressLabel)

        batteryLabel.font = footerFont
        batteryLabel.lineBreakMode = .byTruncatingTail
        footerWidget.addSubview(batteryLabel)

        batteryIndicator.targetSize = pageInfoVisibility.footerStyle.batterySize
        footerWidget.addSubview(batteryIndicator)

        // 旧版固定页眉/页脚控件由模块化栏取代：实例保留以兼容旧引用，不再显示。
        titleLabel.isHidden = true
        footerWidget.isHidden = true
        view.addSubview(headerBarView)
        view.addSubview(footerBarView)

        applyThemeTextColor()

        // 选区浮层（左右水滴光标 + 放大镜 + 深色胶囊菜单）
        let overlay = ReaderSelectionOverlayController(hostView: view)
        overlay.supportedItems = supportedSelectionMenuItems
        overlay.onAction = { [weak self] action in
            self?.handleMenuAction(action)
        }
        selectionOverlay = overlay

        applyChromeContent()
    }

    private func applyBackgroundImage() {
        backgroundImageView.image = themeBackgroundImage
        backgroundImageView.isHidden = (themeBackgroundImage == nil)
    }

    private func applyThemeTextColor() {
        let color = themeSubTextColor ?? themeTextColor.withAlphaComponent(0.6)
        titleLabel.textColor = color
        chapterHeadingLabel.textColor = themeTextColor
        titleMediaButton.commentColor = color
        textViewL.inlineMediaColor = color
        textViewR.inlineMediaColor = color
        timeLabel.textColor = color
        progressLabel.textColor = color
        batteryLabel.textColor = color
        batteryIndicator.tint = color
        configureBars()
    }


    /// 顶部标题与底部页脚的默认基准行高（实际布局以 `ReaderPageFooterLayoutMetrics` 为准）。
    static let titleHeight = ReaderPageLayout.titleHeight
    static let footerHeight: CGFloat = ReaderViewportLayout.footerHeight

    static let longPressSelectionDefaultsKey = "tr_useLongPress"

    static var isLongPressTextSelectionEnabled: Bool {
        UserDefaults.standard.object(forKey: longPressSelectionDefaultsKey) as? Bool ?? true
    }

    private var longPressGesture: UILongPressGestureRecognizer?
    private var cursorPanGesture: UIPanGestureRecognizer?

    private func setupGestures() {
        // 九宫格点按已上移到容器（翻页动画中页 VC 会被换下，挂在这里连续
        // 点按只有第一下有效）。本页只保留长按选词与光标拖拽。
        // 长按：选词与放大镜
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.4
        longPress.delegate = self
        view.addGestureRecognizer(longPress)
        self.longPressGesture = longPress

        // 拖拽手势：仅用于光标滑动选区（严格受限，严禁拦截正文翻页）
        let panGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        panGesture.delegate = self
        view.addGestureRecognizer(panGesture)
        self.cursorPanGesture = panGesture
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === longPressGesture, !Self.isLongPressTextSelectionEnabled {
            return false
        }
        return !ReaderInlineMedia.isControlTouch(touch) && !(selectionOverlay?.isMenuTouch(touch) ?? false)
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === longPressGesture {
            return Self.isLongPressTextSelectionEnabled
        }
        if gestureRecognizer === cursorPanGesture {
            // 必须在光标显示且触摸点在光标把手感应范围内时才允许触发，其余滑动均放行给翻页容器
            guard let overlay = selectionOverlay, overlay.isShowingCursors else { return false }
            let point = gestureRecognizer.location(in: view)
            return overlay.hitTestCursorHandle(at: point, radiusPadding: 30) != nil
        }
        return true
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateLayout()
    }

    private func updateLayout() {
        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1 else { return }
        backgroundImageView.frame = bounds

        let layout = viewportLayout ?? ReaderViewportLayout(
            bounds: bounds, safeAreaInsets: ReaderViewportLayout.safeAreaInsets(in: view),
            horizontalPadding: leftMargin, topMargin: topMargin, bottomMargin: bottomMargin,
            widgetInsets: widgetInsets, visibility: pageInfoVisibility,
            allowsDoubleColumn: isDoubleColumn, fontSize: 20)
        let columnSize = viewportLayout?.columnSize ?? CGSize(
            width: isDoubleColumn ? (layout.body.width - ReaderViewportLayout.columnSpacing) / 2 : layout.body.width,
            height: layout.body.height)
        let maxHeadingHeight = max(columnSize.height, 0)

        // 模块化页眉 / 页脚：位置沿用 viewportLayout 的 title / footer 矩形
        titleLabel.isHidden = true
        footerWidget.isHidden = true
        titleMediaButton.isHidden = true
        headerBarView.frame = layout.title
        footerBarView.frame = layout.footer
        configureBars()

        // 章首页：标题块按实际文字高度与上下间距布局，正文从总高度下方开始（切页时第一页已按同样高度少排）。
        let showsChapterHeading = pageModel?.displaysChapterHeading(maxHeadingHeight: maxHeadingHeight) == true
        let headingMetrics = showsChapterHeading ? pageModel?.titleBlock?.resolvedMetrics(maxHeight: maxHeadingHeight) : nil
        let headingHeight = headingMetrics?.totalHeight ?? 0
        if showsChapterHeading, let block = pageModel?.titleBlock, let headingMetrics {
            chapterHeadingLabel.attributedText = block.attributedText(
                truncatingTail: block.truncatesTail || headingMetrics.textHeight < block.textHeight
            )
            chapterHeadingLabel.isHidden = false
            chapterHeadingLabel.frame = CGRect(
                x: layout.body.minX,
                y: layout.chapterHeadingBaselineY + headingMetrics.topSpacing,
                width: columnSize.width,
                height: headingMetrics.textHeight
            )
            chapterHeadingLabel.textColor = themeTextColor
        } else {
            chapterHeadingLabel.attributedText = nil
            chapterHeadingLabel.isHidden = true
        }
        textViewL.frame = CGRect(
            x: layout.body.minX,
            y: layout.body.minY + headingHeight,
            width: columnSize.width,
            height: max(0, columnSize.height - headingHeight)
        )
        if isDoubleColumn {
            textViewR.frame = textViewL.frame.offsetBy(dx: columnSize.width + ReaderViewportLayout.columnSpacing, dy: 0)
            textViewR.isHidden = false
            let gutterWidth: CGFloat = 24
            spineGutterView.frame = CGRect(x: layout.body.midX - gutterWidth / 2, y: 0, width: gutterWidth, height: bounds.height)
            spineGutterGradient.frame = spineGutterView.bounds
            spineGutterView.isHidden = false
        } else {
            textViewR.frame = .zero
            textViewR.isHidden = true
            spineGutterView.isHidden = true
        }
    }

    private let spineGutterView = UIView()
    private let spineGutterGradient = CAGradientLayer()

    private func updateSpineGutterAppearance() {
        var white: CGFloat = 0.5
        var alpha: CGFloat = 1
        let resolved = themeBackgroundColor.resolvedColor(with: traitCollection)
        if !resolved.getWhite(&white, alpha: &alpha) {
            var r: CGFloat = 0.5, g: CGFloat = 0.5, b: CGFloat = 0.5
            if resolved.getRed(&r, green: &g, blue: &b, alpha: &alpha) {
                white = 0.299 * r + 0.587 * g + 0.114 * b
            }
        }
        let peakAlpha: CGFloat = white < 0.35 ? 0.28 : 0.09
        let midAlpha: CGFloat = white < 0.35 ? 0.12 : 0.035
        spineGutterGradient.colors = [
            UIColor.black.withAlphaComponent(0).cgColor,
            UIColor.black.withAlphaComponent(midAlpha).cgColor,
            UIColor.black.withAlphaComponent(peakAlpha).cgColor,
            UIColor.black.withAlphaComponent(midAlpha).cgColor,
            UIColor.black.withAlphaComponent(0).cgColor
        ]
    }

    private func applyPageModel() {
        guard let model = pageModel else {
            titleLabel.text = nil
            titleLabel.isHidden = true
            chapterHeadingLabel.attributedText = nil
            chapterHeadingLabel.isHidden = true
            titleMediaButton.media = nil
            textViewL.onInlineAction = nil
            textViewR.onInlineAction = nil
            textViewL.inlineMediaViewFactory = nil
            textViewR.inlineMediaViewFactory = nil
            stopInlineMedia()
            progressLabel.text = nil
            textViewL.attributedString = nil
            textViewR.attributedString = nil
            applyChromeContent()
            return
        }

        let action: (String) -> Void = { [weak self] script in self?.onInlineAction?(script, model.sourceID, model.chapterURL, model.chapterTitle) }
        textViewL.onInlineAction = action
        textViewR.onInlineAction = action
        let mediaFactory: (ReaderInlineMediaAttachment, CGRect) -> UIView? = { [weak self] attachment, frame in
            self?.inlineMediaViewFactory?(attachment, frame, model.chapterURL)
        }
        textViewL.inlineMediaViewFactory = mediaFactory
        textViewR.inlineMediaViewFactory = mediaFactory
        titleMediaButton.media = ReaderInlineMedia.titleAttachment(model.titleMediaSource)
        textViewL.attributedString = model.attributedString
        if isDoubleColumn, let rightText = model.secondaryAttributedString {
            textViewR.attributedString = rightText
        } else {
            textViewR.attributedString = nil
        }

        clearSelection()
        applyChromeContent()
    }

    func stopInlineMedia() {
        textViewL.stopInlineMedia()
        textViewR.stopInlineMedia()
    }

    /// 按 `pageInfoVisibility` 重建页内标题与页脚。
    ///
    /// 这里是页内信息的唯一渲染点：每一项都严格跟随开关，关闭即不渲染、不占位，
    /// 不做任何兜底回退。分页模式下 SwiftUI 外层状态栏已整体关闭，因此不会有
    /// 第二套 UI 与这里重复。
    private func applyChromeContent() {
        titleLabel.isHidden = true
        footerWidget.isHidden = true
        configureBars()
        viewIfLoaded?.setNeedsLayout()
    }

    /// 模块化页眉 / 页脚：按当前页所属章节页序解析模块（含首页书名与标题去重），
    /// 交由 `ReaderPageBarLayoutSolver` 排布后写入 UIKit 栏视图。
    private func configureBars() {
        let textColor = themeSubTextColor ?? themeTextColor.withAlphaComponent(0.6)
        let bars = pageInfoVisibility.pageInfoBars
        let headerStyle = pageInfoVisibility.headerStyle
        let footerStyle = pageInfoVisibility.footerStyle
        guard let model = pageModel else {
            headerBarView.configure(
                result: ReaderPageBarLayoutSolver.empty(fontSize: CGFloat(headerStyle.fontSize), fontWeight: headerStyle.fontWeight),
                textColor: textColor, batteryLevel: pageInfoSnapshot.batteryLevel,
                accessibilityTitleIdentifier: true, accessibilityProgressIdentifier: false
            )
            footerBarView.configure(
                result: ReaderPageBarLayoutSolver.empty(fontSize: CGFloat(footerStyle.fontSize), fontWeight: footerStyle.fontWeight),
                textColor: textColor, batteryLevel: pageInfoSnapshot.batteryLevel,
                accessibilityTitleIdentifier: false, accessibilityProgressIdentifier: true
            )
            headerBarView.isHidden = true
            footerBarView.isHidden = true
            return
        }
        let chapterPageText = ReaderPageInfoText.chapterPage(pageIndex: model.pageIndex, totalPages: model.totalPages)
        let chapterProgressText = ReaderPageInfoText.chapterProgress(pageIndex: model.pageIndex, totalPages: model.totalPages)
        let bookProgressText = ReaderPageInfoText.bookProgress(
            chapterIndex: model.chapterIndex,
            pageIndex: model.pageIndex,
            totalPages: model.totalPages,
            chapterCount: totalChapterCount
        )
        let isFirstPage = model.pageIndex == 0
        let maxHeadingHeight: CGFloat = viewportLayout.map { max($0.columnSize.height, 0) } ?? .greatestFiniteMagnitude
        let headingShown = model.displaysChapterHeading(maxHeadingHeight: maxHeadingHeight)

        func resolved(
            leading: [ReaderPageInfoModuleKind],
            trailing: [ReaderPageInfoModuleKind]
        ) -> (leading: [ReaderPageBarResolvedModule], trailing: [ReaderPageBarResolvedModule]) {
            let raw = ReaderPageBarLayoutSolver.resolve(
                leading: leading,
                trailing: trailing,
                isChapterFirstPage: isFirstPage,
                bookTitle: bookTitle,
                chapterTitle: model.chapterTitle,
                chapterPageText: chapterPageText,
                chapterProgressText: chapterProgressText,
                bookProgressText: bookProgressText,
                bookPageText: nil,
                snapshot: pageInfoSnapshot
            )
            // 既有规则兼容：栏内没有「书名」模块时，章首页有效大标题可见则隐藏章节标题，避免重复
            let hasBookTitle = (leading + trailing).contains(.bookTitle)
            if isFirstPage, headingShown, !hasBookTitle {
                return (
                    raw.leading.filter { $0.kind != .chapterTitle },
                    raw.trailing.filter { $0.kind != .chapterTitle }
                )
            }
            return raw
        }

        let headerWidth = max(0, headerBarView.bounds.width > 0 ? headerBarView.bounds.width : (viewportLayout?.title.width ?? view.bounds.width))
        let headerResolved = resolved(leading: bars.headerLeading, trailing: bars.headerTrailing)
        let headerResult = ReaderPageBarLayoutSolver.layout(
            leading: headerResolved.leading,
            trailing: headerResolved.trailing,
            availableWidth: headerWidth,
            styleFontSize: CGFloat(headerStyle.fontSize),
            styleFontWeight: headerStyle.fontWeight
        )
        headerBarView.configure(
            result: headerResult,
            textColor: textColor,
            batteryLevel: pageInfoSnapshot.batteryLevel,
            accessibilityTitleIdentifier: true,
            accessibilityProgressIdentifier: false
        )
        headerBarView.isHidden = headerResult.isEmpty

        let footerWidth = max(0, footerBarView.bounds.width > 0 ? footerBarView.bounds.width : (viewportLayout?.footer.width ?? view.bounds.width))
        let footerResolved = resolved(leading: bars.footerLeading, trailing: bars.footerTrailing)
        let footerResult = ReaderPageBarLayoutSolver.layout(
            leading: footerResolved.leading,
            trailing: footerResolved.trailing,
            availableWidth: footerWidth,
            styleFontSize: CGFloat(footerStyle.fontSize),
            styleFontWeight: footerStyle.fontWeight
        )
        footerBarView.configure(
            result: footerResult,
            textColor: textColor,
            batteryLevel: pageInfoSnapshot.batteryLevel,
            accessibilityTitleIdentifier: false,
            accessibilityProgressIdentifier: true
        )
        footerBarView.isHidden = footerResult.isEmpty
    }

    private func applyHeaderTitleVisibility(maxHeadingHeight: CGFloat? = nil) {
        let resolvedMaxHeading = maxHeadingHeight ?? viewportLayout.map { max($0.columnSize.height, 0) }
        if let model = pageModel,
           model.shouldShowHeaderChapterTitle(
               visibility: pageInfoVisibility,
               maxHeadingHeight: resolvedMaxHeading
           ) {
            titleLabel.text = model.chapterTitle
            titleLabel.isHidden = false
        } else {
            titleLabel.text = nil
            titleLabel.isHidden = true
        }
        titleMediaButton.isHidden = titleLabel.isHidden || titleMediaButton.media == nil
    }

    /// 按 `ReaderPageFooterLayoutMetrics` 自适应排布页脚（支持单行压缩、缩小字号及双行折行）。
    /// 保证左右内容互不重叠、不裁切、不超出 `footerWidget.bounds`。
    private func layoutFooterItems() {
        let availableWidth = max(0, footerWidget.bounds.width)
        let availableHeight = max(0, footerWidget.bounds.height)
        guard !footerWidget.isHidden, availableWidth > 0, availableHeight > 0 else { return }

        let metrics = ReaderPageFooterLayoutMetrics.solve(
            availableWidth: availableWidth,
            timeText: timeLabel.isHidden ? nil : timeLabel.text,
            showsBattery: !batteryIndicator.isHidden,
            batteryLevelText: batteryLabel.isHidden ? nil : batteryLabel.text,
            progressText: progressLabel.isHidden ? nil : progressLabel.text,
            style: pageInfoVisibility.footerStyle,
            maximumHeight: availableHeight
        )
        guard metrics.lineCount > 0 else { return }

        timeLabel.font = metrics.leadingFont
        batteryLabel.font = metrics.leadingFont
        progressLabel.font = metrics.trailingFont
        batteryIndicator.targetSize = metrics.batterySize

        let rowHeight = min(metrics.rowHeight, availableHeight)
        let spacing = metrics.itemSpacing

        if metrics.lineCount == 1 {
            let rowY = max(0, (availableHeight - rowHeight) / 2)
            let trailingReserved: CGFloat
            if metrics.hasTrailing {
                if metrics.hasLeading {
                    let usable = max(0, availableWidth - metrics.minGroupGap)
                    let desiredTotal = metrics.leadingWidth + metrics.progressWidth
                    if desiredTotal > usable, desiredTotal > 0 {
                        let trailingShare = min(metrics.progressWidth, max(usable * 0.45, usable - metrics.leadingWidth))
                        trailingReserved = trailingShare + metrics.minGroupGap
                    } else {
                        trailingReserved = min(metrics.progressWidth, usable) + metrics.minGroupGap
                    }
                } else {
                    trailingReserved = min(metrics.progressWidth, availableWidth)
                }
            } else {
                trailingReserved = 0
            }

            let leadingLimit = max(0, availableWidth - trailingReserved)
            var cursorX: CGFloat = 0
            for item in [timeLabel, batteryIndicator, batteryLabel] as [UIView] where !item.isHidden {
                if cursorX > 0 { cursorX += spacing }
                let remaining = max(0, leadingLimit - cursorX)
                if item === timeLabel {
                    let width = min(metrics.timeWidth, remaining)
                    timeLabel.frame = CGRect(x: cursorX, y: rowY, width: width, height: rowHeight)
                } else if item === batteryIndicator {
                    let width = min(metrics.batterySize.width, remaining)
                    let height = min(metrics.batterySize.height, rowHeight)
                    batteryIndicator.frame = CGRect(
                        x: cursorX,
                        y: rowY + (rowHeight - height) / 2,
                        width: width,
                        height: height
                    )
                } else if item === batteryLabel {
                    let width = min(metrics.batteryLevelWidth, remaining)
                    batteryLabel.frame = CGRect(x: cursorX, y: rowY, width: width, height: rowHeight)
                }
                cursorX = item.frame.maxX
            }

            if !progressLabel.isHidden {
                let minTrailingX = cursorX > 0 ? (cursorX + metrics.minGroupGap) : 0
                let maxProgressWidth = max(0, availableWidth - minTrailingX)
                let width = min(metrics.progressWidth, maxProgressWidth)
                progressLabel.frame = CGRect(
                    x: max(minTrailingX, availableWidth - width),
                    y: rowY,
                    width: width,
                    height: rowHeight
                )
            }
        } else {
            // 2-row layout: row 1 leading left-aligned, row 2 trailing right-aligned.
            let totalContentHeight = min(metrics.totalHeight, availableHeight)
            let startY = max(0, (availableHeight - totalContentHeight) / 2)
            let clampedRowHeight = min(metrics.rowHeight, max(0, (availableHeight - metrics.rowSpacing) / 2))
            let row1Y = startY
            let row2Y = startY + clampedRowHeight + metrics.rowSpacing

            var cursorX: CGFloat = 0
            for item in [timeLabel, batteryIndicator, batteryLabel] as [UIView] where !item.isHidden {
                if cursorX > 0 { cursorX += spacing }
                let remaining = max(0, availableWidth - cursorX)
                if item === timeLabel {
                    let width = min(metrics.timeWidth, remaining)
                    timeLabel.frame = CGRect(x: cursorX, y: row1Y, width: width, height: clampedRowHeight)
                } else if item === batteryIndicator {
                    let width = min(metrics.batterySize.width, remaining)
                    let height = min(metrics.batterySize.height, clampedRowHeight)
                    batteryIndicator.frame = CGRect(
                        x: cursorX,
                        y: row1Y + (clampedRowHeight - height) / 2,
                        width: width,
                        height: height
                    )
                } else if item === batteryLabel {
                    let width = min(metrics.batteryLevelWidth, remaining)
                    batteryLabel.frame = CGRect(x: cursorX, y: row1Y, width: width, height: clampedRowHeight)
                }
                cursorX = item.frame.maxX
            }

            if !progressLabel.isHidden {
                let width = min(metrics.progressWidth, availableWidth)
                progressLabel.frame = CGRect(
                    x: max(0, availableWidth - width),
                    y: row2Y,
                    width: width,
                    height: clampedRowHeight
                )
            }
        }
    }

    // MARK: - 长按选词与放大镜 (Long Press & Loupe)

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard Self.isLongPressTextSelectionEnabled else {
            hideMagnifier()
            return
        }
        let point = gesture.location(in: view)
        let canvas = hitCanvas(at: point)

        switch gesture.state {
        case .began:
            // 新的一次长按开始，先丢掉上一轮的拖动锚点（未命中任何文字时也不能留旧锚点）。
            longPressWordDrag = nil
            guard let canvas, let frameRef = canvas.frameRef else { return }
            editingAnnotation = nil
            selectionOverlay?.hideMenu()
            currentActiveCanvas = canvas
            selectionAnchor = nil
            let canvasPoint = gesture.location(in: canvas)
            let fullString = canvas.attributedString?.string ?? ""

            if let hit = MTSKCoreTextUtil.shared.paragraphSelection(
                at: canvasPoint,
                in: frameRef,
                viewHeight: canvas.bounds.height,
                text: fullString,
                layout: canvas.laidOutLines
            ) {
                let range = MTSKCoreTextUtil.shared.trimmedSelectionRange(hit.range, in: fullString)
                selectionAnchor = hit.anchor
                canvas.selectedRange = range
                // 静止长按仍选整段；手指越过阈值后才换成「从按下的词开始按词吸附」。
                longPressWordDrag = LongPressWordDrag(
                    canvas: canvas,
                    text: fullString as NSString,
                    startPoint: point,
                    paragraphRange: range,
                    dragState: ReaderSelectionDragState(
                        anchorWord: ReaderSelectionGrab.wordRange(at: hit.anchor, in: fullString as NSString)
                    )
                )
                updateCursors(for: canvas, range: range)
                showMagnifier(at: point)
            }

        case .changed:
            if let drag = longPressWordDrag, let frameRef = drag.canvas.frameRef {
                let canvasPoint = gesture.location(in: drag.canvas)
                let hitIndex = MTSKCoreTextUtil.shared.nearestCharacterIndex(
                    at: canvasPoint,
                    in: frameRef,
                    viewHeight: drag.canvas.bounds.height,
                    layout: drag.canvas.laidOutLines
                )
                let translation = CGSize(
                    width: point.x - drag.startPoint.x,
                    height: point.y - drag.startPoint.y
                )
                guard let range = longPressWordDrag?.dragState.update(
                    hitIndex: hitIndex,
                    translation: translation,
                    text: drag.text
                ) else {
                    // 仍在防抖窗口内：选区维持长按时的整段。
                    showMagnifier(at: point)
                    return
                }
                if drag.canvas.selectedRange != range {
                    selectionAnchor = nil
                    drag.canvas.selectedRange = range
                    updateCursors(for: drag.canvas, range: range)
                }
            }
            if currentActiveCanvas?.selectedRange != nil {
                showMagnifier(at: point)
            }

        case .ended, .cancelled:
            longPressWordDrag = nil
            if currentActiveCanvas?.selectedRange != nil {
                Self.lastSelectionGestureEnd = Date()
                hideMagnifier()
                showCustomMenu()
            } else {
                hideMagnifier()
            }

        default:
            break
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: view)

        switch gesture.state {
        case .began:
            if let side = selectionOverlay?.hitTestCursorHandle(at: point, radiusPadding: 24) {
                isDraggingCursor = true
                draggingLeftCursor = (side == .left)
                editingAnnotation = nil
                selectionOverlay?.hideMenu()
            } else {
                isDraggingCursor = false
            }

        case .changed:
            guard isDraggingCursor, let canvas = currentActiveCanvas, let frameRef = canvas.frameRef,
                  let selectedRange = canvas.selectedRange else { return }
            let canvasPoint = gesture.location(in: canvas)
            guard let hitIndex = MTSKCoreTextUtil.shared.nearestCharacterIndex(
                at: canvasPoint,
                in: frameRef,
                viewHeight: canvas.bounds.height,
                layout: canvas.laidOutLines
            ) else { return }

            let maxLen = (canvas.attributedString?.string as NSString?)?.length ?? 0
            guard maxLen > 0 else { return }
            var newRange = selectedRange
            if draggingLeftCursor {
                let end = min(NSMaxRange(selectedRange), maxLen)
                let newLoc = min(max(0, hitIndex), max(0, end - 1))
                newRange = NSRange(location: newLoc, length: max(1, end - newLoc))
            } else {
                let start = max(0, min(selectedRange.location, maxLen - 1))
                let clampedHit = min(max(hitIndex, start + 1), maxLen)
                newRange = NSRange(location: start, length: max(1, clampedHit - start))
            }

            selectionAnchor = nil
            canvas.selectedRange = newRange
            updateCursors(for: canvas, range: newRange)
            showMagnifier(at: point)

        case .ended, .cancelled:
            if isDraggingCursor {
                Self.lastSelectionGestureEnd = Date()
                isDraggingCursor = false
                hideMagnifier()
                showCustomMenu()
            } else {
                hideMagnifier()
            }

        default:
            break
        }
    }

    private func showMagnifier(at point: CGPoint) {
        selectionOverlay?.showMagnifier(at: point, backgroundColor: themeBackgroundColor)
    }

    private func hideMagnifier() {
        selectionOverlay?.hideMagnifier()
    }

    private func hitCanvas(at point: CGPoint) -> MTSKTextReadTV? {
        if isDoubleColumn && textViewR.frame.contains(point) {
            return textViewR
        }
        if textViewL.frame.contains(point) {
            return textViewL
        }
        return nil
    }

    private func selectionRectsInView(for canvas: MTSKTextReadTV, range: NSRange) -> [CGRect] {
        guard let frameRef = canvas.frameRef else { return [] }
        let rects = MTSKCoreTextUtil.shared.rects(
            for: range,
            in: frameRef,
            viewHeight: canvas.bounds.height,
            layout: canvas.laidOutLines
        )
        return rects.map { canvas.convert($0, to: view) }
    }

    private func updateCursors(for canvas: MTSKTextReadTV, range: NSRange) {
        let rectsInView = selectionRectsInView(for: canvas, range: range)
        guard let firstInView = rectsInView.first, let lastInView = rectsInView.last else {
            selectionOverlay?.updateCursors(firstRect: nil, lastRect: nil)
            return
        }
        selectionOverlay?.updateCursors(firstRect: firstInView, lastRect: lastInView)
    }

    /// 供容器识别菜单内按钮点击，防止外层翻页点按手势截断按钮响应。
    func isMenuTouch(_ touch: UITouch) -> Bool {
        selectionOverlay?.isMenuTouch(touch) ?? false
    }

    /// 供容器判断触摸是否落在选区水滴光标拖拽感应范围内。
    func isTouchingSelectionCursor(_ touch: UITouch) -> Bool {
        guard let overlay = selectionOverlay, overlay.isShowingCursors else { return false }
        let point = touch.location(in: view)
        return overlay.hitTestCursorHandle(at: point, radiusPadding: 30) != nil
    }

    /// 正在进行长按选词、拖光标或当前已有选区/操作条展示。
    var isSelectionGestureActive: Bool {
        hasTextSelection
            || isDraggingCursor
            || longPressWordDrag != nil
            || longPressGesture?.state == .began
            || longPressGesture?.state == .changed
            || cursorPanGesture?.state == .began
            || cursorPanGesture?.state == .changed
    }

    /// 更新当前页左右的持久化划线与笔记装饰。
    func applyAnnotations(left: [ReaderTextAnnotationItem], right: [ReaderTextAnnotationItem]) {
        textViewL.annotations = left
        textViewR.annotations = right
    }

    /// 轻点已有划线区域时选中该标注并展示编辑条；未命中返回 false 以便继续常规翻页/呼出菜单。
    func handleTapOnExistingAnnotation(at pointInView: CGPoint) -> Bool {
        guard let canvas = hitCanvas(at: pointInView) else { return false }
        let pointInCanvas = view.convert(pointInView, to: canvas)
        guard let item = canvas.annotation(at: pointInCanvas) else { return false }

        clearSelection()
        currentActiveCanvas = canvas
        editingAnnotation = item
        selectionAnchor = nil
        canvas.selectedRange = item.range
        updateCursors(for: canvas, range: item.range)
        let rectsInView = selectionRectsInView(for: canvas, range: item.range)
        selectionOverlay?.presentMenu(mode: .existingAnnotation(item), rects: rectsInView)
        return true
    }

    /// 有选区或光标/菜单显示（长按选词、拖光标、已有划线菜单中）。
    var hasTextSelection: Bool {
        textViewL.selectedRange != nil
            || textViewR.selectedRange != nil
            || (selectionOverlay?.isShowingCursors ?? false)
            || (selectionOverlay?.isShowingMenu ?? false)
    }

    public func clearSelection() {
        textViewL.selectedRange = nil
        textViewR.selectedRange = nil
        editingAnnotation = nil
        selectionOverlay?.clearAll()
        currentActiveCanvas = nil
        selectionAnchor = nil
        longPressWordDrag = nil
    }

    public func updateSpeakingRanges(left: NSRange?, right: NSRange?) {
        textViewL.speakingRange = left
        textViewR.speakingRange = right
    }

    private var roleSelection: ReaderRoleSelection? {
        guard let canvas = currentActiveCanvas, let range = canvas.selectedRange,
              let text = canvas.attributedString?.string, let model = pageModel else { return nil }
        let base = canvas === textViewR ? model.secondarySourceUTF16Range : model.sourceUTF16Range
        guard let base, range.location >= 0, range.length > 0, NSMaxRange(range) <= (text as NSString).length else { return nil }
        return ReaderRoleSelection(chapterID: model.chapterID, sourceID: model.sourceID,
            chapterIndex: model.chapterIndex,
            range: NSRange(location: base.location + range.location, length: range.length),
            text: (text as NSString).substring(with: range), touchUTF16Offset: selectionAnchor.map { base.location + $0 })
    }

    private func handleMenuAction(_ action: ReaderSelectionMenuAction) {
        guard let selection = roleSelection, let model = pageModel else {
            clearSelection()
            return
        }
        // 端侧 AI 查词 PR6：在 clearSelection() 清空选区之前，先把"本页已显示文字 + 选区结束位置"
        // 存一份快照——这是本页已经渲染出来的文字，选区之后的内容永远不会被截进去。
        let dictionaryContextText = currentActiveCanvas.flatMap { canvas -> String? in
            guard let range = canvas.selectedRange, let text = canvas.attributedString?.string else { return nil }
            return ReadingAIContextBuilder.boundedPrecedingContext(fullText: text, uptoUTF16Offset: NSMaxRange(range))
        }
        var underlinePlan: ReaderUnderlineMenuPlan?
        if action == .underline, let canvas = currentActiveCanvas, let range = canvas.selectedRange {
            underlinePlan = ReaderUnderlineMenuPlanner.plan(
                selectedRange: range,
                chapterID: selection.chapterID,
                chapterIndex: selection.chapterIndex,
                annotations: canvas.annotations
            )
        }
        let context = ReaderSelectionActionContext(
            selection: selection,
            chapterTitle: model.chapterTitle,
            chapterURL: model.chapterURL,
            action: action,
            pendingAnnotationID: underlinePlan?.presentedItem?.id
        )

        switch action {
        case .lookupDictionary:
            clearSelection()
            ReaderDictionaryPresenter.present(term: selection.text, contextText: dictionaryContextText, from: self)

        case .copy:
            UIPasteboard.general.string = selection.text
            clearSelection()
            delegate?.pageViewController(self, didPerformAction: context)

        case .configureRole:
            clearSelection()
            delegate?.pageViewController(self, configureRole: selection)

        case .updateAnnotationStyle:
            delegate?.pageViewController(self, didPerformAction: context)

        case .underline:
            if let item = underlinePlan?.presentedItem, let canvas = currentActiveCanvas, let range = canvas.selectedRange,
               range == item.range {
                // 保留选区，菜单就地切换为颜色 / 样式条，用户可立即调整。
                editingAnnotation = item
                selectionOverlay?.presentMenu(
                    mode: .existingAnnotation(item),
                    rects: selectionRectsInView(for: canvas, range: range)
                )
            } else {
                clearSelection()
            }
            delegate?.pageViewController(self, didPerformAction: context)

        case .readFromHere, .share, .writeNote, .deleteAnnotation, .filterContent, .searchInBook:
            clearSelection()
            delegate?.pageViewController(self, didPerformAction: context)
        }
    }

    private func showCustomMenu() {
        guard let canvas = currentActiveCanvas, let range = canvas.selectedRange,
              let text = canvas.attributedString?.string else { return }
        let selectedSubstring = (text as NSString).substring(with: range)
        delegate?.pageViewController(self, didSelectText: selectedSubstring)
        let rectsInView = selectionRectsInView(for: canvas, range: range)
        let mode: ReaderSelectionMenuBar.Mode = editingAnnotation.map { .existingAnnotation($0) }
            ?? .newSelection
        selectionOverlay?.presentMenu(mode: mode, rects: rectsInView)
    }
}
