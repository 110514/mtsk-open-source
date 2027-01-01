//
//  MTSKReadPageContainer.swift
//  mtsk
//
//  Ported from 香色闺阁 (ReadPageContainer).
//  UIPageViewController reading container with PageCurl simulation, double-sided reflection,
//  horizontal/vertical scroll, and object pool recycling.
//

import UIKit

public enum ReaderPositionChangeReason: Equatable {
    case userNavigation
    case repagination
    case chapterChange
    case programmaticSeek
    case speechFollow
}

public protocol MTSKReadPageContainerDelegate: AnyObject {
    func pageContainer(_ container: MTSKReadPageContainer, didChangeToPageIndex pageIndex: Int, inChapter chapterIndex: Int)
    func pageContainer(_ container: MTSKReadPageContainer, didChangeToPageIndex pageIndex: Int, inChapter chapterIndex: Int, reason: ReaderPositionChangeReason)
    func pageContainerDidBeginUserNavigation(_ container: MTSKReadPageContainer)
    func pageContainerDidRequestPreviousChapter(_ container: MTSKReadPageContainer)
    func pageContainerDidRequestNextChapter(_ container: MTSKReadPageContainer)
    func pageContainerDidTapCenter(_ container: MTSKReadPageContainer)
    func pageContainer(_ container: MTSKReadPageContainer, didSelectText text: String)
    func pageContainer(_ container: MTSKReadPageContainer, configureRole selection: ReaderRoleSelection)
    func pageContainer(_ container: MTSKReadPageContainer, didPerformAction context: ReaderSelectionActionContext)
}

public extension MTSKReadPageContainerDelegate {
    func pageContainer(_ container: MTSKReadPageContainer, didChangeToPageIndex pageIndex: Int, inChapter chapterIndex: Int, reason: ReaderPositionChangeReason) {
        pageContainer(container, didChangeToPageIndex: pageIndex, inChapter: chapterIndex)
    }
    func pageContainer(_ container: MTSKReadPageContainer, configureRole selection: ReaderRoleSelection) {}
    func pageContainer(_ container: MTSKReadPageContainer, didPerformAction context: ReaderSelectionActionContext) {}
    func pageContainerDidBeginUserNavigation(_ container: MTSKReadPageContainer) {}
}

public final class MTSKReadPageContainer: UIPageViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate, MTSKReadPageViewControllerDelegate, UIGestureRecognizerDelegate {
    public weak var pageDelegate: MTSKReadPageContainerDelegate?

    public var turnPageType: Int = 0 {
        didSet {
            // 翻页类型变更时需要重新配置容器（由父容器重建或切换）
        }
    }

    /// Controls tap and programmatic transitions. Swipes follow the unified reader motion policy.
    public var pageTurnAnimationEnabled: Bool = true {
        didSet {
            guard oldValue != pageTurnAnimationEnabled else { return }
            updatePageTurnInteraction()
        }
    }

    /// Controls whether reader page-turn animations respect iOS Reduce Motion.
    public var followsSystemReduceMotion: Bool = true {
        didSet {
            guard oldValue != followsSystemReduceMotion else { return }
            updatePageTurnInteraction()
        }
    }

    /// 测试注入用；正常运行时为 nil，统一由 `motionPolicy(systemReduceMotion:)` 读取系统减弱动态效果状态。
    var systemReduceMotionOverride: Bool? {
        didSet {
            guard oldValue != systemReduceMotionOverride else { return }
            updatePageTurnInteraction()
        }
    }

    var motionPolicy: ReaderPageTurnPolicy.MotionPolicy {
        motionPolicy(systemReduceMotion: nil)
    }

    func motionPolicy(systemReduceMotion: Bool? = nil) -> ReaderPageTurnPolicy.MotionPolicy {
        ReaderPageTurnPolicy.MotionPolicy(
            pageTurnAnimationEnabled: pageTurnAnimationEnabled,
            followsSystemReduceMotion: followsSystemReduceMotion,
            systemReduceMotionEnabled: systemReduceMotion ?? systemReduceMotionOverride ?? UIAccessibility.isReduceMotionEnabled
        )
    }

    public var themeBackgroundColor: UIColor = .systemBackground {
        didSet {
            guard oldValue != themeBackgroundColor else { return }
            syncContainerBackgroundColor()
            forEachKnownPageVC { $0.themeBackgroundColor = themeBackgroundColor }
            viewControllers?.forEach { ($0 as? MTSKReadPageContainerBg)?.applyBackTint(themeBackgroundColor) }
            refreshWipeBackgroundLuminance()
        }
    }

    public var themeBackgroundImage: UIImage? {
        didSet {
            guard oldValue !== themeBackgroundImage else { return }
            syncContainerBackgroundColor()
            forEachKnownPageVC { $0.themeBackgroundImage = themeBackgroundImage }
        }
    }

    /// 无页待排版或启用纸纹/壁纸时保持容器底透明，透出宿主 `backgroundImageView` 与阅读纸底，
    /// 避免首开等待分页或边缘回弹时用纯底色盖掉壁纸并闪成平色白屏。
    private func syncContainerBackgroundColor() {
        viewIfLoaded?.backgroundColor = (currentChapterPageModels.isEmpty || themeBackgroundImage != nil)
            ? .clear
            : themeBackgroundColor
    }

    var themeSubTextColor: UIColor? {
        didSet { currentVisiblePageVC?.themeSubTextColor = themeSubTextColor }
    }

    public var themeTextColor: UIColor = .label {
        didSet {
            guard oldValue != themeTextColor else { return }
            currentVisiblePageVC?.themeTextColor = themeTextColor
            refreshWipeBackgroundLuminance()
        }
    }

    public var speakingColor: UIColor = UIColor.systemOrange.withAlphaComponent(0.18) {
        didSet {
            guard oldValue != speakingColor else { return }
            currentVisiblePageVC?.speakingColor = speakingColor
        }
    }

    public var supportedSelectionMenuItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases) {
        didSet {
            guard oldValue != supportedSelectionMenuItems else { return }
            forEachKnownPageVC { $0.supportedSelectionMenuItems = supportedSelectionMenuItems }
        }
    }

    var viewportLayout: ReaderViewportLayout? {
        didSet {
            guard oldValue != viewportLayout else { return }
            forEachKnownPageVC { $0.viewportLayout = viewportLayout }
        }
    }

    public var topMargin: CGFloat = 40
    public var bottomMargin: CGFloat = 40
    public var leftMargin: CGFloat = 20
    public var rightMargin: CGFloat = 20

    /// 页内信息可见性。变更时同步到容器已知的**所有**页（在屏与对象池），保证设置面板里
    /// 拨动开关或修改页眉/页脚字号字重后当前页及复用页立即生效。
    public var pageInfoVisibility = ReaderPageInfoVisibility() {
        didSet {
            guard oldValue != pageInfoVisibility else { return }
            forEachKnownPageVC { vc in
                vc.pageInfoVisibility = pageInfoVisibility
                vc.viewIfLoaded?.setNeedsLayout()
            }
        }
    }

    /// 页内挂件位置契约。与可见性一样，变更时同步到所有已知页。
    public var widgetInsets = ReaderPageWidgetInsets() {
        didSet {
            guard oldValue != widgetInsets else { return }
            forEachKnownPageVC { vc in
                vc.widgetInsets = widgetInsets
                vc.viewIfLoaded?.setNeedsLayout()
            }
        }
    }

    /// 当前全书章节数。目录变化时只分发给页刷新页脚，**不重新排版**。
    public var totalChapterCount: Int = 1 {
        didSet {
            guard oldValue != totalChapterCount else { return }
            forEachKnownPageVC { $0.totalChapterCount = totalChapterCount }
        }
    }

    /// 书名：供「书名（每章首页）」页眉/页脚模块使用，只分发给已知页。
    public var bookTitle: String = "" {
        didSet {
            guard oldValue != bookTitle else { return }
            forEachKnownPageVC { $0.bookTitle = bookTitle }
        }
    }

    /// 全书页码估算所需的章节页数：当前章 + 已预排版的相邻章（章序号 -> 页数）。
    /// 只刷新页内栏，不触发正文重排。
    private var knownBookPageChapterCounts: [Int: Int] {
        var counts: [Int: Int] = [:]
        if !currentChapterPageModels.isEmpty {
            counts[currentChapterIndex] = currentChapterPageModels.count
        }
        for (index, pages) in adjacentChapterPageModels where index != currentChapterIndex && !pages.isEmpty {
            counts[index] = pages.count
        }
        return counts
    }

    private func publishBookPageChapterCounts() {
        let counts = knownBookPageChapterCounts
        forEachKnownPageVC { vc in
            if vc.bookPageChapterPageCounts != counts {
                vc.bookPageChapterPageCounts = counts
            }
        }
    }

    /// 时钟与电量。由 SwiftUI 表层下发，容器只负责分发给页。
    public var pageInfoSnapshot = ReaderPageInfoSnapshot(clockText: "", batteryLevel: nil) {
        didSet {
            guard oldValue != pageInfoSnapshot else { return }
            forEachKnownPageVC { $0.pageInfoSnapshot = pageInfoSnapshot }
        }
    }

    /// 遍历容器已知的全部页：**在屏的每一张**（转场期间 `viewControllers` 里
    /// 可能同时挂着源页与目标页）+ 对象池。
    ///
    /// 只更新 `currentVisiblePageVC` 会漏掉正在参与交互式翻页、以及刚被转场
    /// 撤下还没回池的那一张——它们随后会被复用或重新显示，页脚就会停在旧值。
    private func forEachKnownPageVC(_ body: (MTSKReadPageViewController) -> Void) {
        var seen = Set<ObjectIdentifier>()
        let candidates = (viewControllers ?? []).compactMap { $0 as? MTSKReadPageViewController } + idlePageVCPool
        for vc in candidates where seen.insert(ObjectIdentifier(vc)).inserted {
            body(vc)
        }
    }

    // 章节内当前所有页面的模型数组
    public private(set) var currentChapterPageModels: [MTSKPageViewModel] = []
    public private(set) var currentChapterIndex: Int = 0
    public private(set) var currentPageIndex: Int = 0

    /// 工具栏是否处于可见状态（为 true 时点按任意正文区域均收起工具栏，不触发翻页）
    public var isChromeVisible: Bool = false

    // 相邻章节预排版缓存 (1:1 复刻香色闺阁 dicContents: [chapterIndex: [MTSKPageViewModel]])
    var chapterWindow: ((Int) -> ReaderChapterWindow)?

    private func neighborIndex(from center: Int, direction: ReaderChapterDirection) -> Int? {
        guard let window = chapterWindow?(center) else {
            // 独立分页容器只接收调用方提供的邻章页。
            return direction == .previous
                ? adjacentChapterPageModels.keys.filter { $0 < center }.max()
                : adjacentChapterPageModels.keys.filter { $0 > center }.min()
        }
        let neighbor = direction == .previous ? window.previous : window.next
        guard let index = neighbor.index else { return nil }
        if let page = adjacentChapterPageModels[index]?.first, !neighbor.matches(index, id: page.chapterID) { return nil }
        return index
    }

    private func neighborPages(_ direction: ReaderChapterDirection) -> [MTSKPageViewModel]? {
        neighborIndex(from: currentChapterIndex, direction: direction).flatMap { adjacentChapterPageModels[$0] }
    }

    public private(set) var adjacentChapterPageModels: [Int: [MTSKPageViewModel]] = [:]

    // 控制器对象池：避免翻页过程中的内存频繁分配与释放
    private var idlePageVCPool: [MTSKReadPageViewController] = []
    private var idleBgVCPool: [MTSKReadPageContainerBg] = []

    var frameCache = MTSKReaderTextFrameCache() {
        didSet {
            guard oldValue !== frameCache else { return }
            forEachKnownPageVC { vc in
                vc.textViewL.frameCache = frameCache
                vc.textViewR.frameCache = frameCache
            }
        }
    }

    public var currentVisiblePageVC: MTSKReadPageViewController? {
        if let first = viewControllers?.first as? MTSKReadPageViewController {
            return first
        }
        return viewControllers?.compactMap { $0 as? MTSKReadPageViewController }.first
    }

    #if DEBUG
    // 只在独立的 UI 测试进程中覆盖翻页策略，不更改设备的辅助功能设置。
    private static let pageTurnTestMotion: Bool? = {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("-ui-testing"),
              process.arguments.contains("-ui-test-reading-fixture") else { return nil }
        switch process.environment["MTSK_UI_PAGE_TURN_REDUCE_MOTION"] {
        case "1": return true
        case "0": return false
        default: return nil
        }
    }()
    #endif

    // MARK: - 工厂方法

    public static func create(turnPageType: Int) -> MTSKReadPageContainer {
        let style: UIPageViewController.TransitionStyle
        let orientation: UIPageViewController.NavigationOrientation

        switch turnPageType {
        // 4: 纸页、5: 微光 —— 建在左右平移容器上，滚动时由 contentOffset 驱动叠放或光影渐隐效果（见下）。
        case 1: // 仿真翻页
            style = .pageCurl
            orientation = .horizontal
        case 2: // 上下平移
            style = .scroll
            orientation = .vertical
        default: // 0: 左右平移
            style = .scroll
            orientation = .horizontal
        }

        let options: [UIPageViewController.OptionsKey: Any] = [
            .spineLocation: NSNumber(value: UIPageViewController.SpineLocation.min.rawValue)
        ]

        let container = MTSKReadPageContainer(
            transitionStyle: style,
            navigationOrientation: orientation,
            options: options
        )
        container.turnPageType = turnPageType
        #if DEBUG
        container.systemReduceMotionOverride = pageTurnTestMotion
        #endif

        if turnPageType == 1 {
            container.isDoubleSided = true // 仿真翻页必须开启双面渲染
        }

        container.dataSource = container
        container.delegate = container
        return container
    }

    private var boundaryPanGesture: UIPanGestureRecognizer?
    private var zoneTapGesture: UITapGestureRecognizer?
    private var zoneTapDelegateProxy: ZoneTapGestureDelegate?
    private(set) var pageTurnPanGesture: UIPanGestureRecognizer?
    private var reducedMotionSwipeTracker = ReaderPageTurnPolicy.ReducedMotionSwipe.Tracker()
    private var lastAnimatesSwipes: Bool?
    private var isReducedMotionSwipeActive = false
    private var isBoundaryPanActive = false
    private var lastBoundaryRequestTime: Date = .distantPast

    public override func viewDidLoad() {
        super.viewDidLoad()
        if turnPageType == 0 || turnPageType == 2 { view.clipsToBounds = true }
        syncContainerBackgroundColor()
        refreshWipeBackgroundLuminance()
        setupBoundaryPanGesture()
        NotificationCenter.default.addObserver(
            self, selector: #selector(reduceMotionDidChange(_:)),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil
        )
        updatePageTurnInteraction()
        if turnPageType == Self.paperTurnPageType || turnPageType == Self.lightWipeTurnPageType
            || turnPageType == Self.waterRippleTurnPageType {
            installScrollEffect()
        }
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        refreshWipeBackgroundLuminance()
    }

    // MARK: - 纸页（turnPageType 4）与微光（turnPageType 5）

    /// 「纸页」：左边那张纸盖在右边那张上。往后翻时当前页带着纸边阴影滑走、下一页原地不动；
    /// 往前翻时上一页从左边盖回来。手势、点按区域、分页数据全部沿用左右平移，只改滚动中各页的位置。
    public static let paperTurnPageType = 4

    /// 「微光」：双页原地不动，柔和羽化渐变伴随明暗光带水平扫过。
    /// 手势、点按区域、分页数据全部沿用左右平移，只改滚动中各页的合成与光影。
    public static let lightWipeTurnPageType = 5
    public static let waterRippleTurnPageType = 6

    private var scrollOffsetObservation: NSKeyValueObservation?
    lazy var lightWipeCoordinator = MTSKLightWipeLayerCoordinator()
    private var waterRipple: MTSKWaterRippleLayer?
    private var waterRippleUpdateScheduled = false
    private var cachedWipeBackgroundLuminance: CGFloat = 0.85

    private var horizontalScrollView: UIScrollView? {
        view.subviews.compactMap { $0 as? UIScrollView }.first
    }

    private func refreshWipeBackgroundLuminance() {
        cachedWipeBackgroundLuminance = MTSKLightWipeTransitionSpec.estimatedBackgroundLuminance(
            backgroundColor: themeBackgroundColor,
            fallbackTextColor: themeTextColor,
            traitCollection: traitCollection
        )
    }

    private func installScrollEffect() {
        guard let scrollView = horizontalScrollView else { return }
        scrollOffsetObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
            // UIScrollView 的 contentOffset 只在主线程变化。
            MainActor.assumeIsolated { self?.applyScrollEffect(in: scrollView) }
        }
    }

    private func applyScrollEffect(in scrollView: UIScrollView) {
        if turnPageType == Self.paperTurnPageType {
            applyPaperEffect(in: scrollView)
        } else if turnPageType == Self.lightWipeTurnPageType {
            lightWipeCoordinator.apply(
                in: scrollView,
                backgroundLuminance: cachedWipeBackgroundLuminance,
                currentVisibleVCView: currentVisiblePageVC?.view,
                reduceMotion: motionPolicy.effectiveReduceMotion
            )
        } else if turnPageType == Self.waterRippleTurnPageType {
            scheduleWaterRippleUpdate(in: scrollView)
        }
    }

    private func scheduleWaterRippleUpdate(in scrollView: UIScrollView) {
        guard !waterRippleUpdateScheduled else { return }
        waterRippleUpdateScheduled = true
        // Drawing inside UIKit's offset observer can reenter page layout and
        // reset the interactive scroll before the next page is committed.
        DispatchQueue.main.async { [weak self, weak scrollView] in
            guard let self else { return }
            self.waterRippleUpdateScheduled = false
            guard let scrollView, self.horizontalScrollView === scrollView else { return }
            self.updateWaterRipple(in: scrollView)
        }
    }

    private func updateWaterRipple(in scrollView: UIScrollView) {
        let width = scrollView.bounds.width
        guard motionPolicy.animatesSwipes,
              currentVisiblePageVC?.viewIfLoaded?.superview != nil, width > 1 else {
            waterRipple?.reset()
            return
        }
        // The horizontal page queue rests on its middle slot.
        let departure = scrollView.contentOffset.x - width
        let progress = abs(departure) / width
        guard progress > 0, progress < 1 else {
            waterRipple?.reset()
            return
        }
        let layer = waterRipple ?? MTSKWaterRippleLayer()
        waterRipple = layer
        layer.update(in: view, progress: progress, forwards: departure > 0, color: themeTextColor)
    }

    private func applyPaperEffect(in scrollView: UIScrollView) {
        let width = scrollView.bounds.width
        guard width > 1 else { return }
        let stacks = motionPolicy.animatesSwipes
        let originX = scrollView.contentOffset.x
        for page in scrollView.subviews where abs(page.bounds.width - width) < 1 {
            // 用 center 而不是 frame：frame 会把我们自己加的 transform 算进去。
            let position = (page.center.x - page.bounds.width / 2 - originX) / width
            let layer = page.layer
            if stacks, position > 0.0005, position < 1 {
                // 右边那张：钉在原位，垫在下面。
                page.transform = CGAffineTransform(translationX: -position * width, y: 0)
                layer.zPosition = 0
                layer.shadowOpacity = 0
            } else {
                page.transform = .identity
                layer.zPosition = 1
                let travel = abs(position)
                guard stacks, travel > 0.0005, travel < 1 else {
                    layer.shadowOpacity = 0
                    continue
                }
                // 左边那张：右缘投一道柔影，起步时迅速出现，快翻完时变淡；iPad 双栏页阴影略深更有书页厚度感。
                let isDoubleSpread = currentVisiblePageVC?.isDoubleColumn == true
                layer.masksToBounds = false
                layer.shadowColor = UIColor.black.cgColor
                layer.shadowRadius = isDoubleSpread ? 16 : 12
                layer.shadowOffset = CGSize(width: isDoubleSpread ? 6 : 4, height: 0)
                layer.shadowPath = UIBezierPath(rect: CGRect(x: page.bounds.width - 2, y: 0,
                                                             width: 2, height: page.bounds.height)).cgPath
                let maxOpacity = isDoubleSpread ? 0.34 : 0.28
                layer.shadowOpacity = Float(maxOpacity * min(travel * 8, 1) * (1 - travel * 0.6))
            }
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let slide, slide.strip.bounds.size != view.bounds.size { cancelSlide() }
        updatePageTurnInteraction()
        if turnPageType == Self.lightWipeTurnPageType, let scrollView = horizontalScrollView {
            applyScrollEffect(in: scrollView)
        }
    }

    public override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil {
            disarmTransitionWatchdog()
            if slide != nil || slideTarget.distance != 0 { cancelSlide() }
            clearActiveTransitionVisualEffects(in: horizontalScrollView)
            return
        }
        updatePageTurnInteraction()
    }

    private func resetPaperEffect(in scrollView: UIScrollView?) {
        guard let scrollView else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for page in scrollView.subviews {
            page.transform = .identity
            page.layer.zPosition = 0
            page.layer.shadowOpacity = 0
            page.layer.shadowPath = nil
        }
        CATransaction.commit()
    }

    private func clearActiveTransitionVisualEffects(in scrollView: UIScrollView?) {
        waterRipple?.reset()
        if turnPageType == Self.lightWipeTurnPageType {
            lightWipeCoordinator.resetAll(in: scrollView)
        } else if turnPageType == Self.paperTurnPageType {
            resetPaperEffect(in: scrollView)
        }
    }

    @objc private func reduceMotionDidChange(_ notification: Notification) {
        updatePageTurnInteraction()
    }

    func updatePageTurnInteraction(reduceMotion: Bool? = nil) {
        guard isViewLoaded else { return }
        let policy = motionPolicy(systemReduceMotion: reduceMotion)
        let animatesSwipes = policy.animatesSwipes
        let swipePolicyChanged = (lastAnimatesSwipes != nil && lastAnimatesSwipes != animatesSwipes)
        lastAnimatesSwipes = animatesSwipes
        if slide != nil && !policy.animatesTapAndProgrammatic { cancelSlide() }

        let pageScrollView = horizontalScrollView
        if !animatesSwipes {
            clearActiveTransitionVisualEffects(in: pageScrollView)
        } else if swipePolicyChanged, turnPageType == Self.lightWipeTurnPageType {
            lightWipeCoordinator.clearProgrammaticState()
        }

        pageScrollView?.isScrollEnabled = animatesSwipes
        boundaryPanGesture?.isEnabled = animatesSwipes
        if !animatesSwipes { isBoundaryPanActive = false }
        if transitionStyle == .pageCurl {
            for gesture in gestureRecognizers
                where gesture is UIPanGestureRecognizer && gesture !== pageTurnPanGesture && gesture !== boundaryPanGesture
                    && gesture.isEnabled != animatesSwipes {
                gesture.isEnabled = animatesSwipes
            }
        }

        // 边缘返回优先；其失败后正文翻页才开始。不能相互 require(toFail:)，
        // 否则会形成环，使两个手势都不能及时响应。
        if let pageScrollView, let popGesture = navigationController?.interactivePopGestureRecognizer {
            pageScrollView.panGestureRecognizer.require(toFail: popGesture)
        }
        if let popGesture = navigationController?.interactivePopGestureRecognizer {
            boundaryPanGesture?.require(toFail: popGesture)
            // PageCurl uses its own recognizers rather than the scroll view.
            for gesture in gestureRecognizers
                where gesture is UIPanGestureRecognizer && gesture !== pageTurnPanGesture && gesture !== boundaryPanGesture {
                gesture.require(toFail: popGesture)
            }
        }

        if animatesSwipes {
            let hadFallbackPan = pageTurnPanGesture != nil || isReducedMotionSwipeActive
            reducedMotionSwipeTracker.reset()
            isReducedMotionSwipeActive = false
            if let pageTurnPanGesture {
                view.removeGestureRecognizer(pageTurnPanGesture)
            }
            pageTurnPanGesture = nil
            if hadFallbackPan {
                DispatchQueue.main.async { [weak self] in self?.refreshAdjacentBoundaryIfPossible() }
            }
            return
        }

        if pageTurnPanGesture == nil {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePageTurnPan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            pan.cancelsTouchesInView = true
            view.addGestureRecognizer(pan)
            pageTurnPanGesture = pan
        }
        pageTurnPanGesture?.isEnabled = true
        if let popGesture = navigationController?.interactivePopGestureRecognizer {
            pageTurnPanGesture?.require(toFail: popGesture)
        }
    }

    private func setupBoundaryPanGesture() {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleBoundaryPan(_:)))
        pan.delegate = self
        pan.cancelsTouchesInView = false
        view.addGestureRecognizer(pan)
        self.boundaryPanGesture = pan

        // 九宫格点按挂在容器 view 上：翻页时页 VC 会被换下，挂在页 VC 上的
        // 点按手势会在动画中被取消，导致连续点按只有第一下有效。
        let zoneTap = UITapGestureRecognizer(target: self, action: #selector(handleZoneTap(_:)))
        // zoneTap 不能直接用 self 作 delegate：下方 gestureRecognizerShouldBegin 对所有
        // UITapGestureRecognizer 返回 false（用于禁掉 UIPageViewController 自带点按），
        // 直接挂上会把 zoneTap 一并禁死。单独用代理只做 shouldReceive 过滤，避免点内嵌媒体/控制按钮变成翻页。
        let zoneDelegate = ZoneTapGestureDelegate { [weak self] touch in
            guard let self else { return false }
            return !ReaderInlineMedia.isControlTouch(touch)
                && !(self.currentVisiblePageVC?.isMenuTouch(touch) ?? false)
        }
        zoneTap.delegate = zoneDelegate
        self.zoneTapDelegateProxy = zoneDelegate
        view.addGestureRecognizer(zoneTap)
        self.zoneTapGesture = zoneTap
    }

    @objc private func handleZoneTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        // 长按选词/拖光标刚结束的抬手不能触发翻页（此前靠页 VC 侧的
        // require(toFail:) 保证，手势上移后改用时间窗）。
        if Date().timeIntervalSince(MTSKReadPageViewController.lastSelectionGestureEnd) < 0.35 {
            return
        }

        // 若有选区或操作条展开，轻点正文任意处先收起选区，不误触发翻页或工具栏。
        if let visibleVC = currentVisiblePageVC, visibleVC.hasTextSelection {
            visibleVC.clearSelection()
            return
        }

        // 关键体验：工具栏/菜单处于呼出展示状态时，点击页面任意正文区域均统一作为收起工具栏交互，绝不误触翻页！
        if isChromeVisible {
            pageDelegate?.pageContainerDidTapCenter(self)
            return
        }

        // 轻点已有划线正文时激活该条划线，弹出改色/记笔记/删除栏。
        if slide == nil, let visibleVC = currentVisiblePageVC,
           visibleVC.handleTapOnExistingAnnotation(at: gesture.location(in: visibleVC.view)) {
            return
        }

        let point = gesture.location(in: view)
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        let configuration = ReaderTapZoneConfiguration(rawValue:
            UserDefaults.standard.string(forKey: ReaderTapZoneConfiguration.key) ?? ReaderTapZoneConfiguration.standard)
        let gridAction = configuration.action(at: point, size: bounds.size).rawValue

        switch gridAction {
        case 1:
            pageDelegate?.pageContainerDidTapCenter(self)
        case 2:
            turnByTap(-1)
        case 3:
            turnByTap(1)
        default:
            break
        }
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if ReaderInlineMedia.isControlTouch(touch) || (currentVisiblePageVC?.isMenuTouch(touch) ?? false) {
            return false
        }
        if gestureRecognizer === pageTurnPanGesture || gestureRecognizer === boundaryPanGesture,
           let visibleVC = currentVisiblePageVC,
           visibleVC.isSelectionGestureActive || visibleVC.isTouchingSelectionCursor(touch) {
            return false
        }
        return true
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // 香色闺阁核心机制：禁用 UIPageViewController 内部自带的默认点击翻页手势，由自研九宫格手势完全调度
        if gestureRecognizer is UITapGestureRecognizer {
            return false
        }
        if gestureRecognizer == boundaryPanGesture {
            guard !isChromeVisible,
                  !(currentVisiblePageVC?.isSelectionGestureActive ?? false) else { return false }
            // 若存在相邻章节的预排版缓存条目（nil vs 非 nil），由 UIPageViewController 原生手势处理，边界手势不应拦截
            return ReaderPageTurnPolicy.shouldBeginBoundaryPan(
                currentPage: currentPageIndex,
                pageCount: currentChapterPageModels.count,
                hasPreviousAdjacentEntry: neighborPages(.previous) != nil,
                hasNextAdjacentEntry: neighborPages(.next) != nil
            )
        }
        if gestureRecognizer == pageTurnPanGesture {
            guard !motionPolicy.animatesSwipes,
                  !isChromeVisible,
                  !(currentVisiblePageVC?.isSelectionGestureActive ?? false),
                  let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            return ReaderPageTurnPolicy.ReducedMotionSwipe.shouldBegin(
                translation: pan.translation(in: view),
                velocity: pan.velocity(in: view),
                isVerticalPaging: turnPageType == 2
            )
        }
        return true
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // 仅在边界 Pan 手势与滑动翻页手势之间协同，避免任意手势竞争造成掉帧
        if gestureRecognizer == boundaryPanGesture, otherGestureRecognizer is UIPanGestureRecognizer {
            return true
        }
        return false
    }

    @objc func handleBoundaryPan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            isBoundaryPanActive = true
            return
        case .ended, .cancelled, .failed:
            isBoundaryPanActive = false
        default:
            return
        }
        // A missing neighbor may arrive during a boundary drag, without a
        // UIPageViewController transition (and thus without a finish callback).
        DispatchQueue.main.async { [weak self] in self?.refreshAdjacentBoundaryIfPossible() }
        guard gesture.state == .ended else { return }
        guard !currentChapterPageModels.isEmpty else { return }

        let now = Date()
        guard now.timeIntervalSince(lastBoundaryRequestTime) > ReaderPageTurnPolicy.boundaryRequestCooldown else { return }

        let request = ReaderPageTurnPolicy.boundaryChapterRequest(
            translation: gesture.translation(in: view),
            isVerticalPaging: turnPageType == 2,
            currentPage: currentPageIndex,
            pageCount: currentChapterPageModels.count,
            hasPreviousChapterPages: neighborPages(.previous)?.isEmpty == false,
            hasNextChapterPages: neighborPages(.next)?.isEmpty == false
        )
        switch request {
        case .nextChapter:
            lastBoundaryRequestTime = now
            pageDelegate?.pageContainerDidBeginUserNavigation(self)
            pageDelegate?.pageContainerDidRequestNextChapter(self)
        case .previousChapter:
            lastBoundaryRequestTime = now
            pageDelegate?.pageContainerDidBeginUserNavigation(self)
            pageDelegate?.pageContainerDidRequestPreviousChapter(self)
        case .none:
            break
        }
    }

    @objc func handlePageTurnPan(_ gesture: UIPanGestureRecognizer) {
        let endsGesture = gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed
        if endsGesture {
            isReducedMotionSwipeActive = false
            DispatchQueue.main.async { [weak self] in self?.refreshAdjacentBoundaryIfPossible() }
        }
        guard !motionPolicy.animatesSwipes else {
            reducedMotionSwipeTracker.reset()
            isReducedMotionSwipeActive = false
            return
        }

        let isVerticalPaging = (turnPageType == 2)
        let translation = gesture.translation(in: view)

        switch gesture.state {
        case .began:
            isReducedMotionSwipeActive = true
            reducedMotionSwipeTracker.begin(translation: translation, isVerticalPaging: isVerticalPaging)
        case .changed:
            isReducedMotionSwipeActive = true
            reducedMotionSwipeTracker.update(translation: translation, isVerticalPaging: isVerticalPaging)
        case .ended:
            let decision = reducedMotionSwipeTracker.finish(
                translation: translation,
                velocity: gesture.velocity(in: view),
                axisLength: isVerticalPaging ? view.bounds.height : view.bounds.width,
                isVerticalPaging: isVerticalPaging
            )
            guard !isChromeVisible,
                  !(currentVisiblePageVC?.isSelectionGestureActive ?? false) else { return }
            switch decision {
            case .none:
                break
            case .next:
                pageDelegate?.pageContainerDidBeginUserNavigation(self)
                gotoNextPage(animated: false)
            case .previous:
                pageDelegate?.pageContainerDidBeginUserNavigation(self)
                gotoPreviousPage(animated: false)
            }
        case .cancelled, .failed:
            reducedMotionSwipeTracker.reset()
        default:
            break
        }
    }

    // MARK: - 数据注入与翻页调度

    public func setAdjacentPages(_ pagesByChapter: [Int: [MTSKPageViewModel]]) {
        if isTransitionBusy {
            pendingAdjacentPages = pagesByChapter
            return
        }
        updateAdjacentPageSnapshot(pagesByChapter)
        refreshAdjacentBoundaryIfPossible()
    }

    private struct BoundarySnapshot: Equatable {
        let neighbor: ReaderChapterWindow.Neighbor?
        let page: MTSKPageViewModel?
    }
    private var publishedPrevious: BoundarySnapshot?
    private var publishedNext: BoundarySnapshot?

    private func updateAdjacentPageSnapshot(_ pagesByChapter: [Int: [MTSKPageViewModel]]) {
        let window = chapterWindow?(currentChapterIndex)
        adjacentChapterPageModels = pagesByChapter
        publishBookPageChapterCounts()
        let previous = BoundarySnapshot(neighbor: window?.previous, page: neighborPages(.previous)?.last)
        let next = BoundarySnapshot(neighbor: window?.next, page: neighborPages(.next)?.first)
        if currentPageIndex == 0 && (publishedPrevious?.page != previous.page ||
            (publishedPrevious != nil && publishedPrevious != previous)) {
            needsAdjacentBoundaryRefresh = true
        }
        if currentPageIndex == currentChapterPageModels.count - 1 && (publishedNext?.page != next.page ||
            (publishedNext != nil && publishedNext != next)) {
            needsAdjacentBoundaryRefresh = true
        }
        publishedPrevious = previous
        publishedNext = next
    }

    private(set) var needsAdjacentBoundaryRefresh = false

    private func refreshAdjacentBoundaryIfPossible() {
        guard needsAdjacentBoundaryRefresh, !isTransitionBusy,
              !currentChapterPageModels.isEmpty, let visible = currentVisiblePageVC,
              let model = visible.pageModel, model.chapterIndex == currentChapterIndex,
              model.pageIndex == currentPageIndex else { return }
        let pans = gestureRecognizers
            + [pageTurnPanGesture, boundaryPanGesture].compactMap { $0 }
            + view.subviews.compactMap { $0 as? UIScrollView }.map(\.panGestureRecognizer)
        guard !isReducedMotionSwipeActive, !isBoundaryPanActive,
              !pans.contains(where: { $0.state == .began || $0.state == .changed }) else { return }
        needsAdjacentBoundaryRefresh = false
        // UIKit can remember a nil neighbor queried before prefetch finished.
        // Rebind the visible page without changing its model or reporting a turn.
        let transitionID = beginProgrammaticTransition()
        setViewControllers([visible], direction: .forward, animated: false) { [weak self] _ in
            self?.finishProgrammaticTransition(transitionID)
        }
    }

    public func setChapterPages(
        models: [MTSKPageViewModel],
        chapterIndex: Int,
        initialPageIndex: Int,
        animated: Bool = false,
        reason: ReaderPositionChangeReason = .chapterChange
    ) {
        if slide != nil || slideTarget.distance != 0 { cancelSlide() }
        if isTransitionBusy {
            pendingChapter = ChapterPresentation(models: models, chapterIndex: chapterIndex,
                                                 pageIndex: initialPageIndex, animated: animated, reason: reason)
            pendingNavigation = nil
            clearPendingRelativeDelta()
            pendingHighlight = nil
            return
        }
        // 非忙时落版不改 pendingRelativeDelta：它可能是跨章连翻的剩余步数，
        // 要在新章落定后由 schedulePendingPresentation 继续兑现。
        pendingSpeakingPageIndex = nil
        pendingSpeakingLeftRange = nil
        pendingSpeakingRightRange = nil
        self.currentChapterPageModels = models
        self.currentChapterIndex = chapterIndex
        syncContainerBackgroundColor()
        let targetIndex = max(0, min(initialPageIndex, max(0, models.count - 1)))
        self.currentPageIndex = targetIndex
        if let window = chapterWindow?(chapterIndex) {
            adjacentChapterPageModels = adjacentChapterPageModels.filter { index, pages in
                window.matchesNeighbor(index, id: pages.first?.chapterID ?? "")
            }
        }
        publishBookPageChapterCounts()

        // 适时回收未挂载的过量缓存实例，保持内存轻量
        if idlePageVCPool.count > 6 {
            idlePageVCPool.removeAll(where: Self.isDetachedIdleController)
        }
        if idleBgVCPool.count > 4 {
            idleBgVCPool.removeAll(where: Self.isDetachedIdleController)
        }

        guard !models.isEmpty, targetIndex < models.count else { return }
        let targetModel = models[targetIndex]

        let pageVC = dequeueIdlePageVC()
        configurePageVC(pageVC, with: targetModel)

        programmaticTransition = true
        show(pageVC: pageVC, direction: .forward, animated: animated, reason: reason)
    }

    /// 目录补齐只改变同章 `chapterID / chapterIndex / chapterURL` 时原地更新分页模型身份，
    /// 不重调 `setViewControllers`，避免闪屏或打断用户翻页。
    func reconcileCurrentChapterIdentity(chapterID: String, chapterIndex: Int, chapterURL: String) {
        let previousIndex = currentChapterIndex
        currentChapterIndex = chapterIndex
        currentChapterPageModels = currentChapterPageModels.map {
            $0.updatingIdentity(chapterID: chapterID, chapterIndex: chapterIndex, chapterURL: chapterURL)
        }
        forEachKnownPageVC { vc in
            guard vc.pageModel?.chapterIndex == previousIndex else { return }
            vc.updatePageModelIdentity(chapterID: chapterID, chapterIndex: chapterIndex, chapterURL: chapterURL)
        }
        if previousIndex != chapterIndex {
            adjacentChapterPageModels.removeAll()
            pendingAdjacentPages = nil
            publishedPrevious = nil
            publishedNext = nil
        }
        publishBookPageChapterCounts()
    }

    // MARK: - 可中断的平移点按

    /// UIKit 保留已落定页及原生拖动手势。临时图层只承载当前页快照和真实邻页，
    /// 到达整页时再无动画交给 UIPageViewController，避免同时发起两次系统转场。
    @MainActor private final class Slide {
        let strip: UIView
        let incoming: MTSKReadPageViewController
        let step: Int
        let offset: CGPoint
        var animator: UIViewPropertyAnimator?
        var start: CGFloat = 0

        init(strip: UIView, incoming: MTSKReadPageViewController, step: Int, offset: CGPoint) {
            self.strip = strip
            self.incoming = incoming
            self.step = step
            self.offset = offset
        }

        func remove() {
            animator?.stopAnimation(true)
            animator = nil
            incoming.view.removeFromSuperview()
            strip.removeFromSuperview()
        }
    }

    private var slide: Slide?
    var slideLoad = ReaderPageTurnPolicy.SlideChapterLoad()
    private var slideTarget = ReaderPageTurnPolicy.SlideTarget()

    func turnByTap(_ step: Int) {
        pageDelegate?.pageContainerDidBeginUserNavigation(self)
        if let request = slideLoad.pending {
            if step == request.step {
                request.turns.tap(step, at: CACurrentMediaTime())
                return
            }
            slideLoad.pending = nil
        }
        guard (turnPageType == 0 || turnPageType == 2), motionPolicy.animatesTapAndProgrammatic,
              UIApplication.shared.applicationState == .active,
              view.window != nil, pendingChapter == nil, pendingNavigation == nil else {
            if step > 0 { gotoNextPage() } else { gotoPreviousPage() }
            return
        }
        pendingHighlight = nil
        pendingSpeakingPageIndex = nil
        pendingSpeakingLeftRange = nil
        pendingSpeakingRightRange = nil
        slideTarget.tap(step, at: CACurrentMediaTime())
        if let slide {
            animateSlide(slide)
        } else if !isTransitionBusy {
            startSlide()
        }
    }

    private func startSlide() {
        guard slideTarget.distance != 0 else { return }
        let step = slideTarget.distance.signum()
        var chapter = currentChapterIndex
        var index = currentPageIndex + step
        if index < 0 || index >= currentChapterPageModels.count {
            if let target = neighborIndex(from: chapter, direction: step > 0 ? .next : .previous) {
                chapter = target
                index = step > 0 ? 0 : pageCount(inChapter: target) - 1
            }
            if chapter == currentChapterIndex || model(at: index, inChapter: chapter) == nil {
                // 跨章本身占一步。等该请求加载成功且边界页确实落定再扣除。
                slideLoad.pending = .init(source: currentChapterIndex, turns: slideTarget)
                slideTarget = .init()
                if step > 0 { pageDelegate?.pageContainerDidRequestNextChapter(self) }
                else { pageDelegate?.pageContainerDidRequestPreviousChapter(self) }
                return
            }
        }
        let bounds = view.bounds
        guard let target = model(at: index, inChapter: chapter),
              bounds.width > 1, bounds.height > 1, view.window != nil,
              motionPolicy.animatesTapAndProgrammatic,
              UIApplication.shared.applicationState == .active,
              let snapshot = currentVisiblePageVC?.view.snapshotView(afterScreenUpdates: true) else {
            slideTarget = .init()
            if step > 0 { gotoNextPage(animated: false) } else { gotoPreviousPage(animated: false) }
            return
        }
        let offset = turnPageType == 2 ? CGPoint(x: 0, y: CGFloat(step) * bounds.height)
                                       : CGPoint(x: CGFloat(step) * bounds.width, y: 0)
        let strip = UIView(frame: bounds)
        strip.isUserInteractionEnabled = false
        strip.accessibilityElementsHidden = true
        snapshot.frame = strip.bounds
        strip.addSubview(snapshot)
        let incoming = dequeueIdlePageVC()
        configurePageVC(incoming, with: target)
        incoming.view.frame = strip.bounds.offsetBy(dx: offset.x, dy: offset.y)
        strip.addSubview(incoming.view)
        let motion = Slide(strip: strip, incoming: incoming, step: step, offset: offset)
        slide = motion
        view.addSubview(strip)
        incoming.view.layoutIfNeeded()
        animateSlide(motion)
    }

    private func animateSlide(_ motion: Slide) {
        let strip = motion.strip
        let offset = motion.offset
        // 读取屏幕已经显示的位移。模型层在动画开始时就已写入终点。
        if let animator = motion.animator {
            if let transform = strip.layer.presentation()?.affineTransform() {
                let position = offset.x == 0 ? -transform.ty / offset.y : -transform.tx / offset.x
                motion.start = min(1, max(0, position))
            }
            animator.stopAnimation(true)
            UIView.performWithoutAnimation {
                strip.transform = CGAffineTransform(translationX: -offset.x * motion.start, y: -offset.y * motion.start)
            }
        }
        let forward = slideTarget.distance.signum() == motion.step
        let remaining = forward ? 1 - motion.start : motion.start
        let end = forward ? CGAffineTransform(translationX: -offset.x, y: -offset.y) : .identity
        let continuous = forward && abs(slideTarget.distance) > 1
        let animator = UIViewPropertyAnimator(duration: slideTarget.duration(fractionRemaining: remaining),
                                              curve: continuous ? .linear : .easeOut) {
            strip.transform = end
        }
        motion.animator = animator
        animator.addCompletion { [weak self, weak motion, weak animator] position in
            guard let self, let motion, self.slide === motion, motion.animator === animator else { return }
            motion.animator = nil
            self.slide = nil
            motion.remove()
            guard position == .end else { self.cancelSlide(); return }
            if forward {
                self.slideTarget.landed(motion.step)
                self.show(pageVC: motion.incoming, direction: motion.step > 0 ? .forward : .reverse,
                          animated: false, reason: .userNavigation)
            } else {
                self.schedulePendingPresentation()
            }
        }
        animator.startAnimation()
    }

    private func cancelSlide() {
        slideTarget = .init()
        let motion = slide
        slide = nil
        motion?.remove()
        schedulePendingPresentation()
    }

    private var isAnimatingTransition: Bool = false
    private var programmaticTransition: Bool = false
    private var transitionID: UInt64 = 0
    private var drainScheduled = false
    private struct ChapterPresentation {
        let models: [MTSKPageViewModel]
        let chapterIndex: Int
        let pageIndex: Int
        let animated: Bool
        let reason: ReaderPositionChangeReason
    }
    private struct SpeechPresentation {
        let pageIndex: Int
        let left: NSRange?
        let right: NSRange?
        let autoFollow: Bool
        let animated: Bool
    }
    private enum NavigationRequest {
        case page(Int, Bool)
        case speech(SpeechPresentation)
    }
    private var pendingChapter: ChapterPresentation?
    private var pendingAdjacentPages: [Int: [MTSKPageViewModel]]?
    private var pendingNavigation: NavigationRequest?
    /// 动画未完成时点按翻页的计数队列。原单槽 pendingNavigation 会让一次
    /// 动画内的多次点按互相覆盖（快速连点被吞、进度不动）；相对翻页改为
    /// 按净步数累计，落地时一次合并跳多页，反向点按自动抵消。绝对跳页
    /// （.page）与听书跟随（.speech）仍是单槽并优先于累计步数。
    private var pendingRelativeDelta: Int = 0
    private var pendingRelativeAnimated: Bool = true
    private var pendingHighlight: SpeechPresentation?

    private func queueRelativeDelta(_ step: Int, animated: Bool) {
        if pendingRelativeDelta == 0 {
            pendingRelativeAnimated = animated
        } else {
            // 任一步以无动画入队（如关动画设置），合并跳转也不动画化，保证跟手。
            pendingRelativeAnimated = pendingRelativeAnimated && animated
        }
        pendingRelativeDelta = ReaderPageTurnPolicy.accumulatedDelta(current: pendingRelativeDelta, step: step)
        schedulePendingPresentation()
    }

    private func clearPendingRelativeDelta() {
        pendingRelativeDelta = 0
        pendingRelativeAnimated = true
    }

    /// 把累计的相对翻页步数合并为一次跳转：章内整段跳完；到章界时先落到
    /// 章界页或直接跨章，剩余步数存回队列，下一轮落地后继续。
    private func applyPendingRelativeDelta() {
        let delta = pendingRelativeDelta
        guard delta != 0, !currentChapterPageModels.isEmpty else {
            clearPendingRelativeDelta()
            return
        }
        let animated = pendingRelativeAnimated
        clearPendingRelativeDelta()
        switch ReaderPageTurnPolicy.relativeDeltaLeg(
            delta: delta, currentPage: currentPageIndex, pageCount: currentChapterPageModels.count
        ) {
        case .none:
            break
        case let .goToPage(page):
            gotoPageInternal(at: page, animated: animated, reason: .userNavigation)
        case let .goToPageKeepingRemainder(page, remainder):
            pendingRelativeDelta = remainder
            pendingRelativeAnimated = animated
            gotoPageInternal(at: page, animated: animated, reason: .userNavigation)
        case let .crossChapter(remainder):
            // 相邻章已排版时跨章落地会触发下一轮 drain 兑现剩余步数；未排版
            // 时只发起跨章请求（章节加载落地与否容器不可知），不留剩余步数，
            // 避免最后一章停留板上时队列永远悬挂。
            if delta > 0 {
                if neighborPages(.next)?.isEmpty == false {
                    pendingRelativeDelta = remainder
                    pendingRelativeAnimated = animated
                }
                gotoNextPage(animated: animated)
            } else {
                if neighborPages(.previous)?.isEmpty == false {
                    pendingRelativeDelta = remainder
                    pendingRelativeAnimated = animated
                }
                gotoPreviousPage(animated: animated)
            }
        }
    }
    private var needsPositionReport = false
    private var pendingPositionReportReason: ReaderPositionChangeReason = .userNavigation
    private var activeTransitionReason: ReaderPositionChangeReason = .userNavigation
    private var isTransitionBusy: Bool { slide != nil || isAnimatingTransition || programmaticTransition || drainScheduled }

    /// 过渡的兜底期限。UIPageViewController 偶尔只回调 willTransitionTo、不回调 didFinish
    /// （或丢掉 setViewControllers 的完成回调），过渡标记就永远不落，之后的翻页、换章、听书跟随
    /// 全部排队卡住。正常卷页/平移动画 0.3～0.5 秒，期限放宽到 2.5 秒，手指还按着就继续等。
    var transitionWatchdogInterval: TimeInterval = 2.5
    private var transitionWatchdog: DispatchWorkItem?

    private func armTransitionWatchdog() {
        transitionWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.transitionWatchdogFired() }
        transitionWatchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + transitionWatchdogInterval, execute: item)
    }

    private func disarmTransitionWatchdog() {
        transitionWatchdog?.cancel()
        transitionWatchdog = nil
    }

    private func transitionWatchdogFired() {
        transitionWatchdog = nil
        guard isAnimatingTransition || programmaticTransition else { return }
        if isPageTurnTouchActive {
            armTransitionWatchdog()
            return
        }
        // 作废在途的完成回调：它们迟到时按 transitionID 对不上，直接忽略。
        transitionID &+= 1
        isAnimatingTransition = false
        programmaticTransition = false
        clearActiveTransitionVisualEffects(in: horizontalScrollView)
        // UIKit 可能已经换上了新页、只是没回调：以屏幕上实际那一页为准。
        if let model = currentVisiblePageVC?.pageModel,
           model.chapterIndex != currentChapterIndex || model.pageIndex != currentPageIndex {
            if commitVisiblePage(model) {
                reportPositionUnlessSuperseded(reason: activeTransitionReason)
            }
        }
        schedulePendingPresentation()
    }

    /// 手指还在拖、或页面还在惯性滚动：这不是卡住，是用户在慢慢翻。
    private var isPageTurnTouchActive: Bool {
        let scrollViews = view.subviews.compactMap { $0 as? UIScrollView }
        if scrollViews.contains(where: { $0.isTracking || $0.isDragging || $0.isDecelerating }) { return true }
        if isReducedMotionSwipeActive || isBoundaryPanActive { return true }
        let pans = gestureRecognizers
            + [pageTurnPanGesture, boundaryPanGesture].compactMap { $0 }
            + scrollViews.map(\.panGestureRecognizer)
        return pans.contains { $0.state == .began || $0.state == .changed }
    }

    private func beginProgrammaticTransition() -> UInt64 {
        transitionID &+= 1
        programmaticTransition = true
        armTransitionWatchdog()
        return transitionID
    }

    private func finishProgrammaticTransition(_ id: UInt64) {
        guard programmaticTransition, transitionID == id else { return }
        programmaticTransition = false
        isAnimatingTransition = false
        disarmTransitionWatchdog()
        schedulePendingPresentation()
    }

    private func schedulePendingPresentation() {
        guard !isTransitionBusy else { return }
        guard pendingChapter != nil || pendingAdjacentPages != nil || pendingNavigation != nil ||
                pendingRelativeDelta != 0 || slideTarget.distance != 0 ||
                pendingHighlight != nil || needsAdjacentBoundaryRefresh else { return }
        drainScheduled = true
        // UIKit must finish unwinding its delegate/completion before another bind.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.drainScheduled = false
            guard !self.isTransitionBusy else { return }
            if let pages = self.pendingAdjacentPages {
                self.pendingAdjacentPages = nil
                self.updateAdjacentPageSnapshot(pages)
            }
            if let chapter = self.pendingChapter {
                self.pendingChapter = nil
                self.setChapterPages(models: chapter.models, chapterIndex: chapter.chapterIndex,
                                     initialPageIndex: chapter.pageIndex, animated: chapter.animated,
                                     reason: chapter.reason)
                if self.isTransitionBusy { return }
            }
            if let navigation = self.pendingNavigation {
                self.pendingNavigation = nil
                switch navigation {
                case let .page(index, animated): self.gotoPage(at: index, animated: animated)
                case let .speech(value): self.applySpeechPresentation(value)
                }
                if self.isTransitionBusy { return }
            }
            if self.pendingRelativeDelta != 0 {
                self.applyPendingRelativeDelta()
                if self.isTransitionBusy { return }
            }
            if self.slideTarget.distance != 0 {
                self.startSlide()
                if self.isTransitionBusy { return }
            }
            if let highlight = self.pendingHighlight {
                self.pendingHighlight = nil
                self.applySpeechPresentation(highlight)
            }
            // A queued seek may be invalid after repagination. Still acknowledge
            // the installed chapter so the bridge doesn't wait forever for it.
            if self.needsPositionReport, !self.isTransitionBusy {
                self.reportPositionUnlessSuperseded(reason: self.pendingPositionReportReason)
            }
            self.refreshAdjacentBoundaryIfPossible()
        }
    }

    private func applySpeechPresentation(_ value: SpeechPresentation) {
        updateSpeakingRanges(forPage: value.pageIndex, left: value.left, right: value.right,
                             autoFollow: value.autoFollow, animated: value.animated)
    }

    private func reportPositionUnlessSuperseded(reason: ReaderPositionChangeReason) {
        if pendingChapter != nil || pendingNavigation != nil || pendingRelativeDelta != 0 {
            needsPositionReport = true
            pendingPositionReportReason = reason
            return
        }
        needsPositionReport = false
        pageDelegate?.pageContainer(self, didChangeToPageIndex: currentPageIndex, inChapter: currentChapterIndex, reason: reason)
    }
    private var pendingSpeakingPageIndex: Int?
    private var pendingSpeakingLeftRange: NSRange?
    private var pendingSpeakingRightRange: NSRange?

    public func gotoPage(at index: Int, animated: Bool) {
        slideLoad.pending = nil
        if slide != nil || slideTarget.distance != 0 { cancelSlide() }
        if isTransitionBusy { pendingHighlight = nil }
        pendingSpeakingPageIndex = nil
        pendingSpeakingLeftRange = nil
        pendingSpeakingRightRange = nil
        gotoPageInternal(at: index, animated: animated)
    }

    private func gotoPageInternal(at index: Int, animated: Bool, reason: ReaderPositionChangeReason = .programmaticSeek) {
        if isTransitionBusy {
            pendingNavigation = .page(index, animated)
            // 绝对跳页（进度条/听书）优先于此前累计的点按步数；其后新点按
            // 重新累计，待本次跳转落地后继续兑现。
            clearPendingRelativeDelta()
            return
        }
        guard index >= 0, index < currentChapterPageModels.count else { return }
        let direction: UIPageViewController.NavigationDirection = (index >= currentPageIndex) ? .forward : .reverse
        currentPageIndex = index
        let model = currentChapterPageModels[index]

        let pageVC = dequeueIdlePageVC()
        configurePageVC(pageVC, with: model)

        programmaticTransition = true
        show(pageVC: pageVC, direction: direction, animated: animated, reason: reason)
    }

    public func updateSpeakingRanges(
        forPage pageIndex: Int,
        left: NSRange?,
        right: NSRange?,
        autoFollow: Bool,
        animated: Bool
    ) {
        if autoFollow { slideLoad.pending = nil }
        if autoFollow && (slide != nil || slideTarget.distance != 0) { cancelSlide() }
        if isTransitionBusy {
            let value = SpeechPresentation(pageIndex: pageIndex, left: left, right: right,
                                           autoFollow: autoFollow, animated: animated)
            if autoFollow {
                pendingNavigation = .speech(value)
                pendingHighlight = nil
                clearPendingRelativeDelta()
            } else {
                pendingHighlight = value
            }
            return
        }
        guard pageIndex >= 0, pageIndex < currentChapterPageModels.count else {
            pendingSpeakingPageIndex = nil
            currentVisiblePageVC?.updateSpeakingRanges(left: nil, right: nil)
            return
        }

        if currentPageIndex == pageIndex {
            pendingSpeakingPageIndex = nil
            pendingSpeakingLeftRange = nil
            pendingSpeakingRightRange = nil
            currentVisiblePageVC?.updateSpeakingRanges(left: left, right: right)
        } else if autoFollow {
            pendingSpeakingPageIndex = pageIndex
            pendingSpeakingLeftRange = left
            pendingSpeakingRightRange = right
            gotoPageInternal(at: pageIndex, animated: animated, reason: .speechFollow)
        } else {
            pendingSpeakingPageIndex = nil
            pendingSpeakingLeftRange = nil
            pendingSpeakingRightRange = nil
            currentVisiblePageVC?.updateSpeakingRanges(left: nil, right: nil)
        }
    }

    public func gotoPreviousPage(animated: Bool? = nil) {
        if isTransitionBusy { pendingHighlight = nil }
        let resolvedAnimation = animated ?? motionPolicy.animatesTapAndProgrammatic
        if isTransitionBusy {
            queueRelativeDelta(-1, animated: resolvedAnimation)
            return
        }
        if currentPageIndex > 0 {
            gotoPage(at: currentPageIndex - 1, animated: resolvedAnimation)
        } else if let prevPages = neighborPages(.previous), !prevPages.isEmpty {
            let targetModel = prevPages[prevPages.count - 1]
            let pageVC = dequeueIdlePageVC()
            configurePageVC(pageVC, with: targetModel)
            show(pageVC: pageVC, direction: .reverse, animated: resolvedAnimation, reason: .userNavigation)
        } else {
            pageDelegate?.pageContainerDidRequestPreviousChapter(self)
        }
    }

    var canAdvanceAutomatically: Bool {
        !isTransitionBusy && !isPageTurnTouchActive && currentVisiblePageVC?.pageModel != nil
    }

    func hasPreparedAutomaticPage(nextChapterIndex: Int?) -> Bool {
        currentPageIndex < currentChapterPageModels.count - 1
            || (nextChapterIndex == neighborIndex(from: currentChapterIndex, direction: .next) && neighborPages(.next)?.isEmpty == false)
    }

    public func gotoNextPage(animated: Bool? = nil) {
        if isTransitionBusy { pendingHighlight = nil }
        let resolvedAnimation = animated ?? motionPolicy.animatesTapAndProgrammatic
        if isTransitionBusy {
            queueRelativeDelta(1, animated: resolvedAnimation)
            return
        }
        if currentPageIndex < currentChapterPageModels.count - 1 {
            gotoPage(at: currentPageIndex + 1, animated: resolvedAnimation)
        } else if let nextPages = neighborPages(.next), !nextPages.isEmpty {
            let targetModel = nextPages[0]
            let pageVC = dequeueIdlePageVC()
            configurePageVC(pageVC, with: targetModel)
            show(pageVC: pageVC, direction: .forward, animated: resolvedAnimation, reason: .userNavigation)
        } else {
            pageDelegate?.pageContainerDidRequestNextChapter(self)
        }
    }

    private func show(
        pageVC: MTSKReadPageViewController,
        direction: UIPageViewController.NavigationDirection,
        animated: Bool,
        reason: ReaderPositionChangeReason
    ) {
        activeTransitionReason = reason
        let id = beginProgrammaticTransition()
        let presentedModel = pageVC.pageModel
        var viewControllersToShow: [UIViewController] = [pageVC]

        let isAppActive = UIApplication.shared.applicationState == .active
        let safeAnimated = motionPolicy.resolvesAnimated(animated, isAppActive: isAppActive)
        if let current = currentVisiblePageVC, current !== pageVC {
            current.stopInlineMedia()
        }
        if !safeAnimated || pageVC.view.superview == nil {
            // Reused pages must use the current viewport before presentation.
            pageVC.view.frame = view.bounds
            pageVC.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }

        // 核心：严格复刻香色闺阁 showPage:direction:animated: 机制
        // 1. 当 safeAnimated 为 true 且为仿真翻页 (transitionStyle == .pageCurl, isDoubleSided == true) 时，
        //    UIPageViewController 在执行卷页动画时强制要求提供两页 [pageVC, bgVC]（正面与反面镜像）。
        // 2. 当 safeAnimated 为 false（如初始化排版、跳章或后台切前台）时，
        //    UIPageViewControllerSpineLocationMin 强制要求只能提供一页 [pageVC]。
        if safeAnimated, isDoubleSided, transitionStyle == .pageCurl {
            let bgVC = dequeueIdleBgVC(excluding: pageVC)
            bgVC.chapterIndex = pageVC.pageModel?.chapterIndex ?? currentChapterIndex
            bgVC.pageIndex = pageVC.pageModel?.pageIndex ?? currentPageIndex
            bgVC.applyBackTint(themeBackgroundColor)
            if pageVC.view.bounds.width <= 1 || pageVC.view.bounds.height <= 1 {
                pageVC.view.frame = self.view.bounds
            }
            pageVC.view.layoutIfNeeded()
            bgVC.mirrored(by: pageVC.view)
            viewControllersToShow.append(bgVC)
        }

        if turnPageType == Self.lightWipeTurnPageType {
            if safeAnimated {
                preparePageVCForPresentation(pageVC)
                lightWipeCoordinator.programmaticDirection = direction
                lightWipeCoordinator.programmaticTargetVCView = pageVC.view
            } else {
                lightWipeCoordinator.resetAll(in: horizontalScrollView)
            }
        }

        let load = slideLoad.pending
        setViewControllers(viewControllersToShow, direction: direction, animated: safeAnimated) { [weak self] completed in
            guard let self, self.programmaticTransition, self.transitionID == id else {
                if let load { self?.slideLoad.finish(load, success: false) }
                return
            }
            defer {
                self.clearActiveTransitionVisualEffects(in: self.horizontalScrollView)
                if self.turnPageType == Self.lightWipeTurnPageType,
                   let scrollView = self.horizontalScrollView {
                    self.applyScrollEffect(in: scrollView)
                }
                self.finishProgrammaticTransition(id)
            }
            guard completed, let model = presentedModel else {
                if let load { self.slideLoad.finish(load, success: false) }
                return
            }
            guard self.commitVisiblePage(model) else {
                if let load { self.slideLoad.finish(load, success: false) }
                return
            }
            if let load {
                self.slideLoad.landed(load, chapter: model.chapterIndex, page: model.pageIndex,
                                      count: self.currentChapterPageModels.count) { [weak self] turns in
                    guard let self, self.currentChapterIndex == model.chapterIndex,
                          self.currentPageIndex == model.pageIndex, self.pendingNavigation == nil,
                          self.pendingChapter == nil else { return }
                    self.slideTarget = turns
                    self.schedulePendingPresentation()
                }
            }
            self.reportPositionUnlessSuperseded(reason: reason)
        }
    }

    // MARK: - 对象池复用管理 (Object Pool, 严格遵从香色闺阁 idlePageVC: 规范)
    // 核心安全原则：仅当 vc.parent == nil 且 vc.viewIfLoaded?.superview == nil 时，
    // 且非当前参与查询/展示的控制器时，才允许取出复用。严禁复用正在参与转场或当前页面！

    private static func isDetachedIdleController(_ controller: UIViewController) -> Bool {
        controller.parent == nil && controller.viewIfLoaded?.superview == nil
    }

    private func firstIdleController<T: UIViewController>(
        in pool: [T],
        excluding: UIViewController?
    ) -> T? {
        let activeVCs: Set<UIViewController> = {
            var set = Set(viewControllers ?? [])
            if let excluding { set.insert(excluding) }
            return set
        }()
        return pool.first { !activeVCs.contains($0) && Self.isDetachedIdleController($0) }
    }

    private func dequeueIdlePageVC(excluding: UIViewController? = nil) -> MTSKReadPageViewController {
        if let idle = firstIdleController(in: idlePageVCPool, excluding: excluding) {
            return idle
        }

        let newVC = MTSKReadPageViewController()
        newVC.delegate = self
        newVC.supportedSelectionMenuItems = supportedSelectionMenuItems
        idlePageVCPool.append(newVC)
        return newVC
    }

    private func dequeueIdleBgVC(excluding: UIViewController? = nil) -> MTSKReadPageContainerBg {
        if let idle = firstIdleController(in: idleBgVCPool, excluding: excluding) {
            return idle
        }

        let newBgVC = MTSKReadPageContainerBg()
        idleBgVCPool.append(newBgVC)
        return newBgVC
    }

    var onInlineAction: ((String, String, String, String) -> Void)?
    var inlineMediaViewFactory: ReaderInlineMediaViewFactory?
    var annotationProvider: ((MTSKPageViewModel) -> (left: [ReaderTextAnnotationItem], right: [ReaderTextAnnotationItem]))?

    var paragraphLayers: [String: ReaderParagraphLayer] = [:] {
        didSet { if oldValue != paragraphLayers, isViewLoaded { refreshAnnotations() } }
    }

    func refreshAnnotations() {
        forEachKnownPageVC { applyAnnotations(to: $0) }
    }

    private func applyAnnotations(to vc: MTSKReadPageViewController) {
        let page = vc.pageModel
        vc.textViewL.setParagraphLayer(page.flatMap { paragraphLayers[$0.chapterID] }, chapterID: page?.chapterID ?? "", sourceID: page?.sourceID ?? "",
                                       range: page?.sourceUTF16Range ?? NSRange())
        vc.textViewR.setParagraphLayer(page.flatMap { paragraphLayers[$0.chapterID] }, chapterID: page?.chapterID ?? "", sourceID: page?.sourceID ?? "",
                                       range: page?.secondarySourceUTF16Range ?? NSRange())
        guard let model = page, let provider = annotationProvider else {
            vc.applyAnnotations(left: [], right: [])
            return
        }
        let resolved = provider(model)
        vc.applyAnnotations(left: resolved.left, right: resolved.right)
    }

    private func preparePageVCForPresentation(_ vc: MTSKReadPageViewController) {
        guard isViewLoaded, view.bounds.width > 1, view.bounds.height > 1 else { return }
        if vc.view.superview == nil, vc.view.frame != view.bounds {
            vc.view.frame = view.bounds
            vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
        vc.view.layoutIfNeeded()
    }

    private func configurePageVC(_ vc: MTSKReadPageViewController, with model: MTSKPageViewModel) {
        vc.textViewL.frameCache = frameCache
        vc.textViewR.frameCache = frameCache
        vc.onInlineAction = { [weak self] action, sourceID, chapterURL, chapterTitle in self?.onInlineAction?(action, sourceID, chapterURL, chapterTitle) }
        vc.inlineMediaViewFactory = { [weak self] attachment, frame, chapterURL in
            self?.inlineMediaViewFactory?(attachment, frame, chapterURL)
        }
        vc.themeBackgroundColor = themeBackgroundColor
        vc.themeBackgroundImage = themeBackgroundImage
        vc.themeTextColor = themeTextColor
        vc.themeSubTextColor = themeSubTextColor
        vc.speakingColor = speakingColor
        vc.viewportLayout = viewportLayout
        vc.topMargin = topMargin
        vc.bottomMargin = bottomMargin
        vc.leftMargin = leftMargin
        vc.rightMargin = rightMargin
        vc.pageInfoVisibility = pageInfoVisibility
        vc.widgetInsets = widgetInsets
        vc.pageInfoSnapshot = pageInfoSnapshot
        vc.totalChapterCount = totalChapterCount
        vc.bookTitle = bookTitle
        vc.bookPageChapterPageCounts = knownBookPageChapterCounts
        vc.isDoubleColumn = model.isDoubleColumnSpread
        vc.pageModel = model
        #if DEBUG
        if Self.pageTurnTestMotion != nil {
            // 将测试坐标绑定在实际正文视图上，翻页复用时随该页模型更新。保留原文标签。
            let policy = motionPolicy
            let swipe = policy.animatesSwipes ? "native" : "reduced"
            let tap = policy.animatesTapAndProgrammatic ? "animated" : "instant"
            vc.textViewL.accessibilityValue = "page|\(turnPageType)|\(swipe)|\(tap)|\(model.chapterIndex)|\(model.pageIndex)|\(model.totalPages)|\(model.sourceUTF16Range.location)"
        }
        #endif
        applyAnnotations(to: vc)
        if pendingSpeakingPageIndex == model.pageIndex {
            vc.updateSpeakingRanges(left: pendingSpeakingLeftRange, right: pendingSpeakingRightRange)
        } else {
            vc.updateSpeakingRanges(left: nil, right: nil)
        }
    }

    private func pageInfo(for viewController: UIViewController) -> (chapterIndex: Int, pageIndex: Int)? {
        if let pageVC = viewController as? MTSKReadPageViewController, let model = pageVC.pageModel {
            return (model.chapterIndex, model.pageIndex)
        } else if let bgVC = viewController as? MTSKReadPageContainerBg {
            return (bgVC.chapterIndex, bgVC.pageIndex)
        }
        return nil
    }

    private func model(at pageIndex: Int, inChapter chapterIndex: Int) -> MTSKPageViewModel? {
        if chapterIndex == currentChapterIndex {
            guard pageIndex >= 0, pageIndex < currentChapterPageModels.count else { return nil }
            return currentChapterPageModels[pageIndex]
        }
        if let pages = adjacentChapterPageModels[chapterIndex] {
            guard pageIndex >= 0, pageIndex < pages.count else { return nil }
            return pages[pageIndex]
        }
        return nil
    }

    private func pageCount(inChapter chapterIndex: Int) -> Int {
        if chapterIndex == currentChapterIndex {
            return currentChapterPageModels.count
        }
        return adjacentChapterPageModels[chapterIndex]?.count ?? 0
    }

    /// 动画期间目录和排版都可能变化。以最新待发布的页面验证 UIKit 返回的控制器。
    private func commitVisiblePage(_ model: MTSKPageViewModel) -> Bool {
        if model.chapterIndex == currentChapterIndex {
            currentPageIndex = model.pageIndex
            return true
        }
        var latest = pendingAdjacentPages ?? adjacentChapterPageModels
        let validNeighbor = chapterWindow?(currentChapterIndex)
            .matchesNeighbor(model.chapterIndex, id: model.chapterID) ?? true
        guard validNeighbor, let pages = latest[model.chapterIndex], pages.indices.contains(model.pageIndex),
              pages[model.pageIndex] == model else {
            if pendingChapter == nil {
                pendingChapter = ChapterPresentation(models: currentChapterPageModels,
                    chapterIndex: currentChapterIndex, pageIndex: currentPageIndex,
                    animated: false, reason: .chapterChange)
            }
            clearPendingRelativeDelta()
            slideTarget = .init()
            return false
        }
        pendingAdjacentPages = nil
        latest.removeValue(forKey: model.chapterIndex)
        latest[currentChapterIndex] = currentChapterPageModels
        currentChapterPageModels = pages
        currentChapterIndex = model.chapterIndex
        currentPageIndex = model.pageIndex
        updateAdjacentPageSnapshot(latest)
        return true
    }

    public func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let info = pageInfo(for: viewController) else { return nil }
        let currentChap = info.chapterIndex
        let currentIdx = info.pageIndex

        if isDoubleSided {
            // 仿真翻页 (PageCurl 双面渲染):
            // 1. 如果传入的是背面背景页，其前一页是该页的正面内容
            if viewController is MTSKReadPageContainerBg {
                guard let targetModel = model(at: currentIdx, inChapter: currentChap) else { return nil }
                let pageVC = dequeueIdlePageVC(excluding: viewController)
                configurePageVC(pageVC, with: targetModel)
                return pageVC
            } else {
                // 2. 如果传入的是正面内容页，其前一页是 (prevChap, prevIdx) 的反面背景页
                let prevChap: Int
                let prevIdx: Int
                if currentIdx > 0 {
                    prevChap = currentChap
                    prevIdx = currentIdx - 1
                } else {
                    guard let target = neighborIndex(from: currentChap, direction: .previous) else { return nil }
                    prevChap = target
                    let count = pageCount(inChapter: prevChap)
                    guard count > 0 else { return nil }
                    prevIdx = count - 1
                }

                guard let prevModel = model(at: prevIdx, inChapter: prevChap) else { return nil }
                let tempPageVC = dequeueIdlePageVC(excluding: viewController)
                configurePageVC(tempPageVC, with: prevModel)
                if tempPageVC.view.bounds.width <= 1 || tempPageVC.view.bounds.height <= 1 {
                    tempPageVC.view.frame = self.view.bounds
                }
                tempPageVC.view.layoutIfNeeded()

                let bgVC = dequeueIdleBgVC(excluding: viewController)
                bgVC.chapterIndex = prevChap
                bgVC.pageIndex = prevIdx
                bgVC.applyBackTint(themeBackgroundColor)
                bgVC.mirrored(by: tempPageVC.view)
                return bgVC
            }
        } else {
            // 左右平移 / 上下平移 (Scroll):
            let prevChap: Int
            let prevIdx: Int
            if currentIdx > 0 {
                prevChap = currentChap
                prevIdx = currentIdx - 1
            } else {
                guard let target = neighborIndex(from: currentChap, direction: .previous) else { return nil }
                prevChap = target
                let count = pageCount(inChapter: prevChap)
                guard count > 0 else { return nil }
                prevIdx = count - 1
            }

            guard let prevModel = model(at: prevIdx, inChapter: prevChap) else { return nil }
            let prevVC = dequeueIdlePageVC(excluding: viewController)
            configurePageVC(prevVC, with: prevModel)
            if turnPageType == Self.lightWipeTurnPageType {
                preparePageVCForPresentation(prevVC)
            }
            return prevVC
        }
    }

    public func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let info = pageInfo(for: viewController) else { return nil }
        let currentChap = info.chapterIndex
        let currentIdx = info.pageIndex
        let currentChapterTotal = pageCount(inChapter: currentChap)

        if isDoubleSided {
            // 仿真翻页 (PageCurl 双面渲染):
            // 1. 如果传入的是正面内容页，其后一页是当前页面的背面透光反转页
            if !(viewController is MTSKReadPageContainerBg), let currentVC = viewController as? MTSKReadPageViewController {
                let bgVC = dequeueIdleBgVC(excluding: viewController)
                bgVC.chapterIndex = currentChap
                bgVC.pageIndex = currentIdx
                bgVC.applyBackTint(themeBackgroundColor)
                if currentVC.view.bounds.width <= 1 || currentVC.view.bounds.height <= 1 {
                    currentVC.view.frame = self.view.bounds
                }
                currentVC.view.layoutIfNeeded()
                bgVC.mirrored(by: currentVC.view)
                return bgVC
            } else {
                // 2. 如果传入的是背面透光反转页，其后一页是 (nextChap, nextIdx) 的正面内容
                let nextChap: Int
                let nextIdx: Int
                if currentIdx < currentChapterTotal - 1 {
                    nextChap = currentChap
                    nextIdx = currentIdx + 1
                } else {
                    guard let target = neighborIndex(from: currentChap, direction: .next) else { return nil }
                    nextChap = target
                    guard pageCount(inChapter: nextChap) > 0 else { return nil }
                    nextIdx = 0
                }

                guard let nextModel = model(at: nextIdx, inChapter: nextChap) else { return nil }
                let nextVC = dequeueIdlePageVC(excluding: viewController)
                configurePageVC(nextVC, with: nextModel)
                return nextVC
            }
        } else {
            // 左右平移 / 上下平移 (Scroll):
            let nextChap: Int
            let nextIdx: Int
            if currentIdx < currentChapterTotal - 1 {
                nextChap = currentChap
                nextIdx = currentIdx + 1
            } else {
                guard let target = neighborIndex(from: currentChap, direction: .next) else { return nil }
                nextChap = target
                guard pageCount(inChapter: nextChap) > 0 else { return nil }
                nextIdx = 0
            }

            guard let nextModel = model(at: nextIdx, inChapter: nextChap) else { return nil }
            let nextVC = dequeueIdlePageVC(excluding: viewController)
            configurePageVC(nextVC, with: nextModel)
            if turnPageType == Self.lightWipeTurnPageType {
                preparePageVCForPresentation(nextVC)
            }
            return nextVC
        }
    }

    // MARK: - UIPageViewControllerDelegate

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        willTransitionTo pendingViewControllers: [UIViewController]
    ) {
        currentVisiblePageVC?.clearSelection()
        if turnPageType == Self.lightWipeTurnPageType, let scrollView = horizontalScrollView {
            applyScrollEffect(in: scrollView)
        }
        guard !programmaticTransition else { return }
        isAnimatingTransition = true
        slideLoad.pending = nil
        if slide != nil { cancelSlide() }
        armTransitionWatchdog()
        pageDelegate?.pageContainerDidBeginUserNavigation(self)
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        guard !programmaticTransition else { return }
        defer {
            clearActiveTransitionVisualEffects(in: horizontalScrollView)
            if turnPageType == Self.lightWipeTurnPageType,
               let scrollView = horizontalScrollView {
                applyScrollEffect(in: scrollView)
            }
            isAnimatingTransition = false
            disarmTransitionWatchdog()
            schedulePendingPresentation()
        }
        guard completed else { return }
        for case let previous as MTSKReadPageViewController in previousViewControllers
        where previous !== currentVisiblePageVC {
            previous.stopInlineMedia()
        }
        guard let visibleVC = currentVisiblePageVC, let model = visibleVC.pageModel else { return }
        guard commitVisiblePage(model) else { return }
        reportPositionUnlessSuperseded(reason: .userNavigation)
        if pendingSpeakingPageIndex == self.currentPageIndex {
            visibleVC.updateSpeakingRanges(left: pendingSpeakingLeftRange, right: pendingSpeakingRightRange)
            pendingSpeakingPageIndex = nil
            pendingSpeakingLeftRange = nil
            pendingSpeakingRightRange = nil
        }
    }

    // MARK: - MTSKReadPageViewControllerDelegate

    public func pageViewControllerDidTapCenter(_ controller: MTSKReadPageViewController) {
        pageDelegate?.pageContainerDidTapCenter(self)
    }

    public func pageViewControllerDidTapPrevious(_ controller: MTSKReadPageViewController) {
        turnByTap(-1)
    }

    public func pageViewControllerDidTapNext(_ controller: MTSKReadPageViewController) {
        turnByTap(1)
    }

    public func pageViewController(_ controller: MTSKReadPageViewController, configureRole selection: ReaderRoleSelection) {
        pageDelegate?.pageContainer(self, configureRole: selection)
    }

    public func pageViewController(_ controller: MTSKReadPageViewController, didSelectText text: String) {
        pageDelegate?.pageContainer(self, didSelectText: text)
    }

    public func pageViewController(_ controller: MTSKReadPageViewController, didPerformAction context: ReaderSelectionActionContext) {
        pageDelegate?.pageContainer(self, didPerformAction: context)
    }
}

/// 仅供 zoneTap 使用的轻量 delegate：只过滤触摸来源（控件、选区菜单），不拦截手势识别。
private final class ZoneTapGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    private let shouldReceiveTouch: (UITouch) -> Bool

    init(shouldReceiveTouch: @escaping (UITouch) -> Bool) {
        self.shouldReceiveTouch = shouldReceiveTouch
        super.init()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        shouldReceiveTouch(touch)
    }
}
