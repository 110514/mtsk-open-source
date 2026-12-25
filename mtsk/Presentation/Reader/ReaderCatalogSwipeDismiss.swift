import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 阅读器全屏目录第一行手势区域与模态覆盖态快照（`.global` 坐标，由 `CatalogPageView` 通过 Preference 上报）。
/// 用于在不依赖任何私有 UIKit 视图类名的前提下精准落实 C3 手势起点与优先级仲裁。
struct ReaderCatalogHeaderGestureZone: Equatable {
    /// 第一行标题栏区域（向上延伸至目录顶边，包含顶部安全区，不含展开的搜索栏）。
    var frame: CGRect
    /// 第一行内不应触发拖动退出的控件热区（返回按钮、搜索按钮、未选分段等）。
    var excludedFrames: [CGRect]
    /// 当前是否处于允许列表正文区发起手势的分段（仅章节列表为 true；书签与笔记分段恒为 false，避免抢占系统 swipeActions）。
    var allowsBodySwipeDismiss: Bool
    /// 目录内部是否正在展示只读查看 sheet 或确认弹窗（为 true 时暂停目录退出手势）。
    var hasPresentedModal: Bool

    static let empty = ReaderCatalogHeaderGestureZone(
        frame: .zero,
        excludedFrames: [],
        allowsBodySwipeDismiss: true,
        hasPresentedModal: false
    )
}

struct ReaderCatalogHeaderGestureZoneKey: PreferenceKey {
    static var defaultValue: ReaderCatalogHeaderGestureZone = .empty

    static func reduce(value: inout ReaderCatalogHeaderGestureZone, nextValue: () -> ReaderCatalogHeaderGestureZone) {
        let next = nextValue()
        if next != .empty {
            value = next
        }
    }
}

/// 目录退场手势触点起点分类（唯一固定从左往右滑返回）。
public enum CatalogDismissGestureOrigin: Equatable, Sendable {
    /// 第一行非按钮缝隙或已选分段上的手势区。
    case headerDragZone
    /// 章节列表正文区域。
    case chapterListBody
    /// 书签或笔记页的屏幕左边缘返回热区（同 iOS 系统边缘返回）。
    case leftEdgeReturn
    /// 书签或笔记行正文区域（不安装返回手势，保留系统左滑行操作与右滑收行）。
    case bookmarkOrNoteRow
    /// 返回/搜索按钮、搜索输入、未选分段、文本选择或系统弹窗等排除控件。
    case excludedControl
}

/// 目录全屏覆层四方向原生转场与手势退出纯策略计算，供在线与本地小说阅读器共用。
public enum CatalogSwipeDismissPolicy {
    /// 交互手势退出方向唯一固定为从左往右（向右滑出返回正文）；
    /// 主题自定义方向仅用于打开目录、点返回按钮及点选章节/书签/笔记时的进出场动画。
    public static let interactiveSwipeDirection: ReaderCatalogDismissDirection = .right
    /// 书签/笔记页左侧边缘侧滑返回热区宽度（避免干扰行中间系统 swipeActions）。
    public static let bookmarkOrNoteLeftEdgeWidth: CGFloat = 32
    /// 主轴位移/速度必须显著大于正交分量，确保不干扰纵向滚动或横向行操作。
    public static let axisDominanceRatio: CGFloat = 1.5
    /// 兼容旧调用点名称（与 `axisDominanceRatio` 同值）。
    public static let horizontalRatio: CGFloat = axisDominanceRatio
    /// 触发退出的最小主轴位移比例（结合上下限，适配小屏 iPhone 到 iPad）。
    public static let dismissDistanceFraction: CGFloat = 0.28
    public static let minDismissDistance: CGFloat = 88
    public static let maxDismissDistance: CGFloat = 140
    /// 向上退出按「第一行到屏幕上边缘」的可用行程降低阈值。
    public static let upwardDismissTravelFraction: CGFloat = 0.55
    public static let minUpwardDismissDistance: CGFloat = 28
    public static let maxUpwardDismissDistance: CGFloat = 64
    /// 快速甩出时的最小位移与速度阈值。
    public static let flickMinTranslation: CGFloat = 24
    public static let upwardFlickMinTranslation: CGFloat = 16
    public static let flickMinVelocity: CGFloat = 650
    /// 松手时明显反向回拉的速度阈值（低于该值视为取消退出）。
    public static let cancelReverseVelocity: CGFloat = -120
    /// 转场期间底层正文暗色遮罩最大不透明度（C2.4：约 10.5% -> 0）。
    public static let maxScrimOpacity: CGFloat = 0.105

    /// 打开/退出/减弱动态效果基线时长与三次贝塞尔控制点（对齐预览与 C2.4 规范）。
    public static let openDuration: TimeInterval = 0.33
    public static let exitDuration: TimeInterval = 0.28
    public static let reducedMotionFadeDuration: TimeInterval = 0.15
    public static let openControlPoint1 = CGPoint(x: 0.20, y: 0.78)
    public static let openControlPoint2 = CGPoint(x: 0.21, y: 1.0)
    public static let exitControlPoint1 = CGPoint(x: 0.32, y: 0.02)
    public static let exitControlPoint2 = CGPoint(x: 0.18, y: 1.0)

    /// 判定某起点在当前方向与暂停状态下是否允许接收目录退场手势。
    /// 交互手势唯一固定为 `.right`（从左往右滑返回）；`.left` / `.up` / `.down` 仅用于点击或打开动画。
    public static func allowsGestureStart(
        direction: ReaderCatalogDismissDirection,
        origin: CatalogDismissGestureOrigin,
        isGesturePaused: Bool = false
    ) -> Bool {
        guard !isGesturePaused, direction == interactiveSwipeDirection else { return false }
        switch origin {
        case .headerDragZone, .chapterListBody, .leftEdgeReturn:
            return true
        case .bookmarkOrNoteRow, .excludedControl:
            // 书签/笔记行区域绝不安装返回手势，完整保留系统 swipeActions 与收行交互；按钮/输入框/弹窗优先。
            return false
        }
    }

    /// 沿选定物理退出方向的有符号位移（正值表示朝退出边缘移动，负值表示反向回拖）。
    public static func signedTravel(
        for translation: CGPoint,
        direction: ReaderCatalogDismissDirection
    ) -> CGFloat {
        switch direction {
        case .right: return translation.x
        case .left: return -translation.x
        case .down: return translation.y
        case .up: return -translation.y
        }
    }

    /// 沿选定物理退出方向的有符号速度（正值表示朝退出边缘加速，负值表示反向回拉）。
    public static func signedVelocity(
        for velocity: CGPoint,
        direction: ReaderCatalogDismissDirection
    ) -> CGFloat {
        switch direction {
        case .right: return velocity.x
        case .left: return -velocity.x
        case .down: return velocity.y
        case .up: return -velocity.y
        }
    }

    /// 与主轴垂直的分量绝对值。
    public static func orthogonalMagnitude(
        for vector: CGPoint,
        direction: ReaderCatalogDismissDirection
    ) -> CGFloat {
        direction.isHorizontal ? abs(vector.y) : abs(vector.x)
    }

    /// 沿指定方向的完整容器行程（用于将 1:1 跟手位移映射为 `fractionComplete` 0...1）。
    public static func axisSpan(
        for containerSize: CGSize,
        direction: ReaderCatalogDismissDirection
    ) -> CGFloat {
        let raw = direction.isHorizontal ? containerSize.width : containerSize.height
        return max(raw, 1)
    }

    /// 将拖动位移映射为受限交互进度（`0...1`），写入 `UIViewPropertyAnimator.fractionComplete`。
    public static func progress(
        for translation: CGPoint,
        containerSize: CGSize,
        direction: ReaderCatalogDismissDirection
    ) -> CGFloat {
        let travel = signedTravel(for: translation, direction: direction)
        let span = axisSpan(for: containerSize, direction: direction)
        return min(max(travel / span, 0), 1)
    }

    /// 目录完全离开屏幕（也是打开动画的起始位置）时沿指定方向的目标平移量（C1）。
    public static func dismissedTranslation(
        for containerSize: CGSize,
        direction: ReaderCatalogDismissDirection
    ) -> CGPoint {
        switch direction {
        case .right: return CGPoint(x: containerSize.width, y: 0)
        case .left: return CGPoint(x: -containerSize.width, y: 0)
        case .down: return CGPoint(x: 0, y: containerSize.height)
        case .up: return CGPoint(x: 0, y: -containerSize.height)
        }
    }

    /// 移动边缘轻阴影偏移方向：始终落在露出正文的移动边缘外侧。
    public static func edgeShadowOffset(for direction: ReaderCatalogDismissDirection) -> CGSize {
        switch direction {
        case .right: return CGSize(width: -6, height: 0)
        case .left: return CGSize(width: 6, height: 0)
        case .down: return CGSize(width: 0, height: -6)
        case .up: return CGSize(width: 0, height: 6)
        }
    }

    /// 判定四方向手势是否应由目录退场识别器接管（C3 完整策略）。
    public static func shouldBegin(
        translation: CGPoint,
        velocity: CGPoint,
        direction: ReaderCatalogDismissDirection,
        origin: CatalogDismissGestureOrigin = .headerDragZone,
        hasHorizontalScrollConflict: Bool = false,
        hasVerticalRefreshConflict: Bool = false,
        isGesturePaused: Bool = false
    ) -> Bool {
        guard allowsGestureStart(direction: direction, origin: origin, isGesturePaused: isGesturePaused) else {
            return false
        }
        if direction.isHorizontal && hasHorizontalScrollConflict {
            return false
        }
        if direction == .down && hasVerticalRefreshConflict {
            return false
        }
        let vector = (abs(translation.x) > 1 || abs(translation.y) > 1) ? translation : velocity
        let primary = signedTravel(for: vector, direction: direction)
        guard primary > 0 else { return false }
        let orthogonal = orthogonalMagnitude(for: vector, direction: direction)
        return primary > orthogonal * axisDominanceRatio
    }

    /// 默认向右方向的兼容判定入口（章节列表正文区右滑）。
    public static func shouldBegin(
        translation: CGPoint,
        velocity: CGPoint,
        hasHorizontalScrollConflict: Bool = false
    ) -> Bool {
        shouldBegin(
            translation: translation,
            velocity: velocity,
            direction: .right,
            origin: .chapterListBody,
            hasHorizontalScrollConflict: hasHorizontalScrollConflict
        )
    }

    /// 计算跟手横向偏移量（限制在 `[0, containerWidth]`）。
    public static func clampedOffset(translationX: CGFloat, containerWidth: CGFloat) -> CGFloat {
        guard containerWidth > 0 else { return max(0, translationX) }
        return min(max(0, translationX), containerWidth)
    }

    /// 根据进度 `0...1` 计算底层正文暗色遮罩不透明度（从 `maxScrimOpacity` 降至 `0`）。
    public static func scrimOpacity(forProgress progress: CGFloat) -> Double {
        let clamped = min(max(progress, 0), 1)
        return Double(maxScrimOpacity * (1 - clamped))
    }

    /// 计算底层正文遮罩不透明度（拖动越接近退出，遮罩越淡直至完全露出正文）。
    public static func scrimOpacity(for offsetX: CGFloat, containerWidth: CGFloat) -> Double {
        guard containerWidth > 0, offsetX > 0 else { return 0 }
        return scrimOpacity(forProgress: offsetX / containerWidth)
    }

    /// 计算水平方向容器宽度对应的位移退出阈值。
    public static func dismissThreshold(for containerWidth: CGFloat) -> CGFloat {
        guard containerWidth > 0 else { return minDismissDistance }
        return min(max(containerWidth * dismissDistanceFraction, minDismissDistance), maxDismissDistance)
    }

    /// 计算四方向位移退出阈值。
    /// - Parameter availableUpwardTravel: 向上退出时从触点/第一行到容器上边缘的实际可拖距离；非 `.up` 方向忽略。
    public static func dismissThreshold(
        for containerSize: CGSize,
        direction: ReaderCatalogDismissDirection,
        availableUpwardTravel: CGFloat? = nil
    ) -> CGFloat {
        switch direction {
        case .right, .left:
            return dismissThreshold(for: containerSize.width)
        case .down:
            let reference: CGFloat
            if containerSize.width > 0 && containerSize.height > 0 {
                reference = min(containerSize.width, containerSize.height)
            } else {
                reference = max(containerSize.width, containerSize.height)
            }
            guard reference > 0 else { return minDismissDistance }
            return min(max(reference * dismissDistanceFraction, minDismissDistance), maxDismissDistance)
        case .up:
            let fallbackTravel = containerSize.height > 0 ? containerSize.height * 0.12 : 84
            let travel = max(0, availableUpwardTravel ?? fallbackTravel)
            guard travel > 0 else { return minUpwardDismissDistance }
            let scaled = travel * upwardDismissTravelFraction
            return min(max(scaled, minUpwardDismissDistance), maxUpwardDismissDistance)
        }
    }

    /// 松手时按四方向进度、轴向速度与反向回拖判断是否完成退出。
    public static func shouldCompleteDismiss(
        translation: CGPoint,
        velocity: CGPoint,
        containerSize: CGSize,
        direction: ReaderCatalogDismissDirection,
        availableUpwardTravel: CGFloat? = nil
    ) -> Bool {
        let primaryVelocity = signedVelocity(for: velocity, direction: direction)
        guard primaryVelocity > cancelReverseVelocity else { return false }
        let primaryTravel = max(0, signedTravel(for: translation, direction: direction))
        let threshold = dismissThreshold(
            for: containerSize,
            direction: direction,
            availableUpwardTravel: availableUpwardTravel
        )
        if primaryTravel >= threshold {
            return true
        }
        let minFlick: CGFloat
        if direction == .up {
            let travelRef = availableUpwardTravel ?? (containerSize.height > 0 ? containerSize.height * 0.12 : 64)
            minFlick = min(upwardFlickMinTranslation, max(12, travelRef * 0.22))
        } else {
            minFlick = flickMinTranslation
        }
        return primaryTravel >= minFlick && primaryVelocity >= flickMinVelocity
    }

    /// 默认向右方向的兼容松手判定入口。
    public static func shouldCompleteDismiss(
        translationX: CGFloat,
        velocityX: CGFloat,
        containerWidth: CGFloat
    ) -> Bool {
        shouldCompleteDismiss(
            translation: CGPoint(x: translationX, y: 0),
            velocity: CGPoint(x: velocityX, y: 0),
            containerSize: CGSize(width: containerWidth, height: containerWidth),
            direction: .right
        )
    }

    /// 交互松手继续完成退场时的 `UIViewPropertyAnimator.continueAnimation` 时长缩放因子。
    public static func completionDurationFactor(
        currentFraction: CGFloat,
        axialVelocity: CGFloat
    ) -> CGFloat {
        let clamped = min(max(currentFraction, 0), 1)
        let baseRemaining = max(0.35, 1.0 - clamped * 0.65)
        let speedBoost: CGFloat = axialVelocity >= flickMinVelocity ? 0.72 : 1.0
        return max(0.30, min(1.0, baseRemaining * speedBoost))
    }

    /// 交互松手取消回弹时的 `continueAnimation` 时长缩放因子。
    public static func cancelDurationFactor(currentFraction: CGFloat) -> CGFloat {
        let clamped = min(max(currentFraction, 0), 1)
        return max(0.30, min(1.0, clamped * 0.9 + 0.15))
    }
}

/// 在线及本地小说阅读器全屏目录专用的原生 UIKit `UIViewPropertyAnimator` 转场与四方向手势容器（C1 / C2 / C3）。
/// - 持久化 UIKit 容器内挂载稳定的子 `UIHostingController`，内容更新仅刷新 `rootView` 不重建容器与动画器；
/// - 同一 `UIViewPropertyAnimator` 路径统一驱动打开、程序化退出、跟手退出与回拖取消；
/// - 独立暗色遮罩与移动边缘轻阴影；系统「减弱动态效果」开启时保留四方向手势与取消，改用不透明纸面隔开的约 150ms 淡出；
/// - 严格在动画器真实完成回调核对终点、会话 ID 与令牌后通知调用方卸载，不依赖固定 300ms 延迟猜测。
struct ReaderCatalogSwipeDismissContainer<Content: View>: View {
    @Binding var session: ReaderCatalogTransitionSession
    @Binding var isInteractiveDismissing: Bool
    var isGesturePaused: Bool = false
    var paperColor: Color = .clear
    let onInteractiveDismissCommit: (Int) -> Int?
    let onExitCompleted: (Int, Int, ReaderCatalogTransitionEndpoint) -> Void
    @ViewBuilder let content: () -> Content

    @EnvironmentObject private var container: DependencyContainer
    @Environment(\.appSkin) private var appSkin
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.locale) private var locale
    @Environment(\.legibilityWeight) private var legibilityWeight
    @Environment(\.windowMetrics) private var windowMetrics
    @Environment(\.readerSystemColorScheme) private var readerSystemColorScheme

    var body: some View {
        #if canImport(UIKit)
        ReaderCatalogTransitionHost(
            session: session,
            isGesturePaused: isGesturePaused,
            paperColor: paperColor,
            forwardedEnvironment: ReaderCatalogForwardedEnvironment(
                container: container,
                appSkin: appSkin,
                colorScheme: colorScheme,
                dynamicTypeSize: dynamicTypeSize,
                layoutDirection: layoutDirection,
                locale: locale,
                legibilityWeight: legibilityWeight,
                windowMetrics: windowMetrics,
                readerSystemColorScheme: readerSystemColorScheme
            ),
            onInteractiveDismissActiveChanged: { isInteractiveDismissing = $0 },
            onOpenCompleted: { sessionID, endpoint in
                var next = session
                if next.completeOpen(sessionID: sessionID, endpoint: endpoint) {
                    session = next
                }
            },
            onInteractiveDismissBegan: { sessionID in
                var next = session
                let accepted = next.beginInteractiveDismiss(sessionID: sessionID)
                if accepted { session = next }
                return accepted
            },
            onInteractiveDismissCancelled: { sessionID, endpoint in
                var next = session
                if next.cancelInteractiveDismiss(sessionID: sessionID, endpoint: endpoint) {
                    session = next
                }
            },
            onInteractiveDismissCommit: onInteractiveDismissCommit,
            onExitCompleted: { sessionID, closeToken, endpoint in
                isInteractiveDismissing = false
                onExitCompleted(sessionID, closeToken, endpoint)
            },
            content: content()
        )
        .ignoresSafeArea()
        #else
        content()
        #endif
    }
}

#if canImport(UIKit)
private struct ReaderCatalogForwardedEnvironment {
    let container: DependencyContainer
    let appSkin: AppSkin
    let colorScheme: ColorScheme
    let dynamicTypeSize: DynamicTypeSize
    let layoutDirection: LayoutDirection
    let locale: Locale
    let legibilityWeight: LegibilityWeight?
    let windowMetrics: WindowMetrics
    let readerSystemColorScheme: ColorScheme?
}

private struct ReaderCatalogHostedRootView<Content: View>: View {
    let content: Content
    let environment: ReaderCatalogForwardedEnvironment
    let onGestureZoneChange: (ReaderCatalogHeaderGestureZone) -> Void

    var body: some View {
        content
            .appContainerEnvironment(environment.container)
            .environment(\.appSkin, environment.appSkin)
            .environment(\.colorScheme, environment.colorScheme)
            .environment(\.dynamicTypeSize, environment.dynamicTypeSize)
            .environment(\.layoutDirection, environment.layoutDirection)
            .environment(\.locale, environment.locale)
            .environment(\.legibilityWeight, environment.legibilityWeight)
            .environment(\.windowMetrics, environment.windowMetrics)
            .environment(\.readerSystemColorScheme, environment.readerSystemColorScheme)
            .onPreferenceChange(ReaderCatalogHeaderGestureZoneKey.self, perform: onGestureZoneChange)
    }
}

private struct ReaderCatalogTransitionHost<Content: View>: UIViewControllerRepresentable {
    let session: ReaderCatalogTransitionSession
    let isGesturePaused: Bool
    let paperColor: Color
    let forwardedEnvironment: ReaderCatalogForwardedEnvironment
    let onInteractiveDismissActiveChanged: (Bool) -> Void
    let onOpenCompleted: (Int, ReaderCatalogTransitionEndpoint) -> Void
    let onInteractiveDismissBegan: (Int) -> Bool
    let onInteractiveDismissCancelled: (Int, ReaderCatalogTransitionEndpoint) -> Void
    let onInteractiveDismissCommit: (Int) -> Int?
    let onExitCompleted: (Int, Int, ReaderCatalogTransitionEndpoint) -> Void
    let content: Content

    func makeUIViewController(context: Context) -> ReaderCatalogTransitionViewController<Content> {
        let controller = ReaderCatalogTransitionViewController<Content>(
            initialContent: content,
            forwardedEnvironment: forwardedEnvironment
        )
        applyConfiguration(to: controller)
        return controller
    }

    func updateUIViewController(_ uiViewController: ReaderCatalogTransitionViewController<Content>, context: Context) {
        applyConfiguration(to: uiViewController)
        uiViewController.updateHostedContent(content, forwardedEnvironment: forwardedEnvironment)
        uiViewController.syncSessionState(session)
    }

    static func dismantleUIViewController(
        _ uiViewController: ReaderCatalogTransitionViewController<Content>,
        coordinator: ()
    ) {
        uiViewController.teardown()
    }

    private func applyConfiguration(to controller: ReaderCatalogTransitionViewController<Content>) {
        controller.isGesturePaused = isGesturePaused
        controller.paperColor = paperColor
        controller.onInteractiveDismissActiveChanged = onInteractiveDismissActiveChanged
        controller.onOpenCompleted = onOpenCompleted
        controller.onInteractiveDismissBegan = onInteractiveDismissBegan
        controller.onInteractiveDismissCancelled = onInteractiveDismissCancelled
        controller.onInteractiveDismissCommit = onInteractiveDismissCommit
        controller.onExitCompleted = onExitCompleted
        controller.overrideUserInterfaceStyle = forwardedEnvironment.colorScheme == .dark ? .dark : .light
    }
}

private final class ReaderCatalogTransitionViewController<Content: View>: UIViewController, UIGestureRecognizerDelegate {
    private enum ActiveAnimationKind: Equatable {
        case none
        case opening
        case interactiveDismiss
        case interactiveCancel
        case exiting(closeToken: Int)
    }

    var isGesturePaused: Bool = false {
        didSet { updatePanGestureEnabledState() }
    }
    var paperColor: Color = .clear {
        didSet {
            if paperCurtainView.alpha > 0.001 {
                paperCurtainView.backgroundColor = resolvedOpaquePaperColor()
            }
        }
    }
    var onInteractiveDismissActiveChanged: ((Bool) -> Void)?
    var onOpenCompleted: ((Int, ReaderCatalogTransitionEndpoint) -> Void)?
    var onInteractiveDismissBegan: ((Int) -> Bool)?
    var onInteractiveDismissCancelled: ((Int, ReaderCatalogTransitionEndpoint) -> Void)?
    var onInteractiveDismissCommit: ((Int) -> Int?)?
    var onExitCompleted: ((Int, Int, ReaderCatalogTransitionEndpoint) -> Void)?

    private let scrimView = UIView()
    private let paperCurtainView = UIView()
    private let catalogContainerView = UIView()
    private let hostingController: UIHostingController<ReaderCatalogHostedRootView<Content>>
    private var panGesture: UIPanGestureRecognizer?

    private var session = ReaderCatalogTransitionSession()
    private var headerGestureZone: ReaderCatalogHeaderGestureZone = .empty
    private var lastKnownBoundsSize: CGSize = .zero
    private var pendingOpenSessionID: Int?
    private var lastOpenedSessionID: Int = 0
    private var isInteractiveActiveReported = false

    private var currentAnimator: UIViewPropertyAnimator?
    private var reduceMotionPhase2Animator: UIViewPropertyAnimator?
    private var animatingKind: ActiveAnimationKind = .none
    private var animatingSessionID: Int?
    private var animatingCloseToken: Int?

    // 交互手势启动时锁定的方向、会话 ID 与参数（手势过程中配置变化不改当前会话）
    private var interactiveSessionID: Int?
    private var interactiveDirection: ReaderCatalogDismissDirection = .defaultDirection
    private var interactiveReduceMotion: Bool = false
    private var interactiveAvailableUpwardTravel: CGFloat = 84
    private var touchStartOrigin: CatalogDismissGestureOrigin = .excludedControl
    private var touchStartLocation: CGPoint = .zero
    private var touchStartedInHorizontalScroll = false
    private var touchStartedInRefreshingScroll = false

    private nonisolated(unsafe) var resignActiveObserver: NSObjectProtocol?

    init(initialContent: Content, forwardedEnvironment: ReaderCatalogForwardedEnvironment) {
        let placeholderRoot = ReaderCatalogHostedRootView(
            content: initialContent,
            environment: forwardedEnvironment,
            onGestureZoneChange: { _ in }
        )
        self.hostingController = UIHostingController(rootView: placeholderRoot)
        super.init(nibName: nil, bundle: nil)
        self.hostingController.rootView = makeHostedRootView(
            content: initialContent,
            forwardedEnvironment: forwardedEnvironment
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observer = resignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.clipsToBounds = false

        scrimView.backgroundColor = UIColor(red: 16.0 / 255.0, green: 25.0 / 255.0, blue: 22.0 / 255.0, alpha: 1.0)
        scrimView.alpha = 0
        scrimView.isUserInteractionEnabled = false
        scrimView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrimView)

        paperCurtainView.backgroundColor = resolvedOpaquePaperColor()
        paperCurtainView.alpha = 0
        paperCurtainView.isUserInteractionEnabled = false
        paperCurtainView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(paperCurtainView)

        catalogContainerView.backgroundColor = .clear
        catalogContainerView.clipsToBounds = false
        catalogContainerView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(catalogContainerView)

        addChild(hostingController)
        hostingController.view.backgroundColor = .clear
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        catalogContainerView.addSubview(hostingController.view)
        hostingController.didMove(toParent: self)

        NSLayoutConstraint.activate([
            scrimView.topAnchor.constraint(equalTo: view.topAnchor),
            scrimView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrimView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrimView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            paperCurtainView.topAnchor.constraint(equalTo: view.topAnchor),
            paperCurtainView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            paperCurtainView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            paperCurtainView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            catalogContainerView.topAnchor.constraint(equalTo: view.topAnchor),
            catalogContainerView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            catalogContainerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            catalogContainerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            hostingController.view.topAnchor.constraint(equalTo: catalogContainerView.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: catalogContainerView.bottomAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: catalogContainerView.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: catalogContainerView.trailingAnchor)
        ])

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delegate = self
        view.addGestureRecognizer(pan)
        panGesture = pan

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSceneInterruption()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let currentSize = view.bounds.size
        guard currentSize.width >= 1, currentSize.height >= 1 else { return }

        if catalogContainerView.layer.shadowOpacity > 0 {
            catalogContainerView.layer.shadowPath = UIBezierPath(rect: catalogContainerView.bounds).cgPath
        }

        if let pendingID = pendingOpenSessionID {
            pendingOpenSessionID = nil
            if session.sessionID == pendingID, session.phase == .opening {
                lastKnownBoundsSize = currentSize
                startOpenAnimation(sessionID: pendingID, direction: session.lockedDirection)
                return
            }
        }

        if lastKnownBoundsSize != .zero, lastKnownBoundsSize != currentSize {
            handleBoundsChange(to: currentSize)
        }
        lastKnownBoundsSize = currentSize
    }

    func updateHostedContent(_ content: Content, forwardedEnvironment: ReaderCatalogForwardedEnvironment) {
        hostingController.rootView = makeHostedRootView(
            content: content,
            forwardedEnvironment: forwardedEnvironment
        )
    }

    func syncSessionState(_ newSession: ReaderCatalogTransitionSession) {
        let previous = session
        session = newSession
        updatePanGestureEnabledState()

        switch newSession.phase {
        case .opening:
            guard newSession.sessionID != lastOpenedSessionID else { return }
            lastOpenedSessionID = newSession.sessionID
            if view.bounds.width < 1 || view.bounds.height < 1 {
                stopAllAnimators()
                catalogContainerView.alpha = 0
                pendingOpenSessionID = newSession.sessionID
            } else {
                pendingOpenSessionID = nil
                startOpenAnimation(sessionID: newSession.sessionID, direction: newSession.lockedDirection)
            }

        case .presented:
            pendingOpenSessionID = nil
            // 若外部直接以 `.presented` 挂载（未走 `.opening`），确保处于静止可见位。
            if animatingKind == .none && previous.phase != .presented {
                restoreRestingVisualState(direction: newSession.lockedDirection)
            }

        case .interactiveDismiss:
            break

        case let .exiting(_, closeToken):
            pendingOpenSessionID = nil
            if animatingSessionID == newSession.sessionID,
               animatingCloseToken == closeToken,
               case .exiting(let runningToken) = animatingKind,
               runningToken == closeToken {
                // 已在执行同一会话+令牌的退出动画（含交互松手接续），严禁重启或二次退场。
                return
            }
            if view.bounds.width < 1 || view.bounds.height < 1 {
                stopAllAnimators()
                let sid = newSession.sessionID
                DispatchQueue.main.async { [weak self] in
                    self?.onExitCompleted?(sid, closeToken, .end)
                }
            } else {
                startProgrammaticExit(
                    sessionID: newSession.sessionID,
                    closeToken: closeToken,
                    direction: newSession.lockedDirection
                )
            }

        case .idle:
            pendingOpenSessionID = nil
            if animatingKind != .none {
                stopAllAnimators()
            }
        }
    }

    func teardown() {
        pendingOpenSessionID = nil
        stopAllAnimators()
        reportInteractiveDismissActive(false)
        if let observer = resignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            resignActiveObserver = nil
        }
        if let pan = panGesture {
            pan.view?.removeGestureRecognizer(pan)
            pan.delegate = nil
            panGesture = nil
        }
        if hostingController.parent === self {
            hostingController.willMove(toParent: nil)
            hostingController.view.removeFromSuperview()
            hostingController.removeFromParent()
        }
    }

    // MARK: - Hosting Wrapper & Environment

    private func makeHostedRootView(
        content: Content,
        forwardedEnvironment: ReaderCatalogForwardedEnvironment
    ) -> ReaderCatalogHostedRootView<Content> {
        ReaderCatalogHostedRootView(
            content: content,
            environment: forwardedEnvironment,
            onGestureZoneChange: { [weak self] zone in
                guard let self, self.headerGestureZone != zone else { return }
                self.headerGestureZone = zone
                self.updatePanGestureEnabledState()
            }
        )
    }

    private func resolvedOpaquePaperColor() -> UIColor {
        let raw = UIColor(paperColor).resolvedColor(with: traitCollection)
        var alpha: CGFloat = 0
        raw.getRed(nil, green: nil, blue: nil, alpha: &alpha)
        if alpha < 0.01 {
            return UIColor.systemBackground.resolvedColor(with: traitCollection).withAlphaComponent(1.0)
        }
        return raw.withAlphaComponent(1.0)
    }

    private var effectiveIsGesturePaused: Bool {
        if isGesturePaused || headerGestureZone.hasPresentedModal {
            return true
        }
        if presentedViewController != nil || hostingController.presentedViewController != nil {
            return true
        }
        var ancestor = parent
        while let vc = ancestor {
            if let presented = vc.presentedViewController,
               !Self.isController(self, descendantOf: presented) {
                return true
            }
            ancestor = vc.parent
        }
        return false
    }

    private func updatePanGestureEnabledState() {
        guard let pan = panGesture else { return }
        let shouldEnable = (session.isOpenOrOpening || animatingKind == .interactiveDismiss) && !effectiveIsGesturePaused
        if pan.isEnabled != shouldEnable {
            pan.isEnabled = shouldEnable
        }
    }

    private func reportInteractiveDismissActive(_ active: Bool) {
        guard isInteractiveActiveReported != active else { return }
        isInteractiveActiveReported = active
        onInteractiveDismissActiveChanged?(active)
    }

    // MARK: - Open & Exit Animations (Single UIViewPropertyAnimator Path)

    private func startOpenAnimation(sessionID: Int, direction: ReaderCatalogDismissDirection) {
        stopAllAnimators()
        animatingSessionID = sessionID
        animatingCloseToken = nil
        animatingKind = .opening
        catalogContainerView.isUserInteractionEnabled = true

        let usesReduceMotion = UIAccessibility.isReduceMotionEnabled
        if usesReduceMotion {
            applyEdgeShadow(active: false, direction: direction)
            scrimView.alpha = 0
            catalogContainerView.transform = .identity
            catalogContainerView.alpha = 0
            paperCurtainView.backgroundColor = resolvedOpaquePaperColor()
            paperCurtainView.alpha = 0

            let halfDuration = CatalogSwipeDismissPolicy.reducedMotionFadeDuration * 0.5
            let phase1 = UIViewPropertyAnimator(duration: halfDuration, curve: .linear)
            phase1.addAnimations { [weak self] in
                self?.paperCurtainView.alpha = 1
            }
            phase1.addCompletion { [weak self] position in
                guard let self,
                      self.animatingSessionID == sessionID,
                      self.animatingKind == .opening else { return }
                guard position == .end else {
                    self.finishOpenVisuals(sessionID: sessionID, direction: direction, position: position)
                    return
                }
                let phase2 = UIViewPropertyAnimator(duration: halfDuration, curve: .linear)
                phase2.addAnimations { [weak self] in
                    self?.catalogContainerView.alpha = 1
                }
                phase2.addCompletion { [weak self] phase2Position in
                    guard let self,
                          self.animatingSessionID == sessionID,
                          self.animatingKind == .opening else { return }
                    self.finishOpenVisuals(sessionID: sessionID, direction: direction, position: phase2Position)
                }
                self.reduceMotionPhase2Animator = phase2
                phase2.startAnimation()
            }
            currentAnimator = phase1
            phase1.startAnimation()
            return
        }

        paperCurtainView.alpha = 0
        catalogContainerView.alpha = 1
        let offscreen = CatalogSwipeDismissPolicy.dismissedTranslation(for: view.bounds.size, direction: direction)
        catalogContainerView.transform = CGAffineTransform(translationX: offscreen.x, y: offscreen.y)
        scrimView.alpha = 0
        applyEdgeShadow(active: true, direction: direction)

        let timing = UICubicTimingParameters(
            controlPoint1: CatalogSwipeDismissPolicy.openControlPoint1,
            controlPoint2: CatalogSwipeDismissPolicy.openControlPoint2
        )
        let animator = UIViewPropertyAnimator(duration: CatalogSwipeDismissPolicy.openDuration, timingParameters: timing)
        animator.isUserInteractionEnabled = true
        animator.addAnimations { [weak self] in
            guard let self else { return }
            self.catalogContainerView.transform = .identity
            self.scrimView.alpha = CatalogSwipeDismissPolicy.maxScrimOpacity
        }
        animator.addCompletion { [weak self] position in
            guard let self,
                  self.animatingSessionID == sessionID,
                  self.animatingKind == .opening else { return }
            self.finishOpenVisuals(sessionID: sessionID, direction: direction, position: position)
        }
        currentAnimator = animator
        animator.startAnimation()
    }

    private func finishOpenVisuals(
        sessionID: Int,
        direction: ReaderCatalogDismissDirection,
        position: UIViewAnimatingPosition
    ) {
        currentAnimator = nil
        reduceMotionPhase2Animator = nil
        animatingKind = .none
        animatingSessionID = nil
        animatingCloseToken = nil
        restoreRestingVisualState(direction: direction)
        onOpenCompleted?(sessionID, Self.endpoint(from: position))
    }

    private func startProgrammaticExit(
        sessionID: Int,
        closeToken: Int,
        direction: ReaderCatalogDismissDirection
    ) {
        dismissKeyboardIfNeeded()
        // 若正在打开或回弹取消途中被立即关闭，先捕捉当前展示层姿态，避免中途跳帧。
        let capturedTransform: CGAffineTransform
        let capturedAlpha: CGFloat
        if animatingKind != .none, let presentation = catalogContainerView.layer.presentation() {
            capturedTransform = presentation.affineTransform()
            capturedAlpha = CGFloat(presentation.opacity)
        } else {
            capturedTransform = catalogContainerView.transform
            capturedAlpha = catalogContainerView.alpha
        }

        stopAllAnimators()
        reportInteractiveDismissActive(false)
        animatingSessionID = sessionID
        animatingCloseToken = closeToken
        animatingKind = .exiting(closeToken: closeToken)
        catalogContainerView.isUserInteractionEnabled = false

        let usesReduceMotion = UIAccessibility.isReduceMotionEnabled
        if usesReduceMotion {
            applyEdgeShadow(active: false, direction: direction)
            scrimView.alpha = 0
            catalogContainerView.transform = .identity
            catalogContainerView.alpha = capturedAlpha
            paperCurtainView.backgroundColor = resolvedOpaquePaperColor()
            paperCurtainView.alpha = 1

            let halfDuration = CatalogSwipeDismissPolicy.reducedMotionFadeDuration * 0.5
            let phase1 = UIViewPropertyAnimator(duration: halfDuration, curve: .linear)
            phase1.addAnimations { [weak self] in
                self?.catalogContainerView.alpha = 0
            }
            phase1.addCompletion { [weak self] position in
                guard let self,
                      self.animatingSessionID == sessionID,
                      self.animatingCloseToken == closeToken else { return }
                guard position == .end else {
                    self.finishExitVisuals(sessionID: sessionID, closeToken: closeToken, direction: direction, position: position)
                    return
                }
                self.startReduceMotionPaperFadeOut(
                    sessionID: sessionID,
                    closeToken: closeToken,
                    direction: direction
                )
            }
            currentAnimator = phase1
            phase1.startAnimation()
            return
        }

        paperCurtainView.alpha = 0
        catalogContainerView.transform = capturedTransform
        catalogContainerView.alpha = 1
        let startProgress = CatalogSwipeDismissPolicy.progress(
            for: CGPoint(x: capturedTransform.tx, y: capturedTransform.ty),
            containerSize: view.bounds.size,
            direction: direction
        )
        scrimView.alpha = CGFloat(CatalogSwipeDismissPolicy.scrimOpacity(forProgress: startProgress))
        applyEdgeShadow(active: true, direction: direction)

        let offscreen = CatalogSwipeDismissPolicy.dismissedTranslation(for: view.bounds.size, direction: direction)
        let timing = UICubicTimingParameters(
            controlPoint1: CatalogSwipeDismissPolicy.exitControlPoint1,
            controlPoint2: CatalogSwipeDismissPolicy.exitControlPoint2
        )
        let remainingFactor = max(0.35, 1.0 - startProgress * 0.65)
        let duration = CatalogSwipeDismissPolicy.exitDuration * TimeInterval(remainingFactor)
        let animator = UIViewPropertyAnimator(duration: duration, timingParameters: timing)
        animator.addAnimations { [weak self] in
            guard let self else { return }
            self.catalogContainerView.transform = CGAffineTransform(translationX: offscreen.x, y: offscreen.y)
            self.scrimView.alpha = 0
        }
        animator.addCompletion { [weak self] position in
            guard let self,
                  self.animatingSessionID == sessionID,
                  self.animatingCloseToken == closeToken else { return }
            self.finishExitVisuals(sessionID: sessionID, closeToken: closeToken, direction: direction, position: position)
        }
        currentAnimator = animator
        animator.startAnimation()
    }

    private func startReduceMotionPaperFadeOut(
        sessionID: Int,
        closeToken: Int,
        direction: ReaderCatalogDismissDirection
    ) {
        let halfDuration = CatalogSwipeDismissPolicy.reducedMotionFadeDuration * 0.5
        let phase2 = UIViewPropertyAnimator(duration: halfDuration, curve: .linear)
        phase2.addAnimations { [weak self] in
            self?.paperCurtainView.alpha = 0
        }
        phase2.addCompletion { [weak self] position in
            guard let self,
                  self.animatingSessionID == sessionID,
                  self.animatingCloseToken == closeToken else { return }
            self.finishExitVisuals(sessionID: sessionID, closeToken: closeToken, direction: direction, position: position)
        }
        reduceMotionPhase2Animator = phase2
        phase2.startAnimation()
    }

    private func finishExitVisuals(
        sessionID: Int,
        closeToken: Int,
        direction: ReaderCatalogDismissDirection,
        position: UIViewAnimatingPosition
    ) {
        currentAnimator = nil
        reduceMotionPhase2Animator = nil
        animatingKind = .none
        animatingSessionID = nil
        animatingCloseToken = nil
        applyEdgeShadow(active: false, direction: direction)
        scrimView.alpha = 0
        paperCurtainView.alpha = 0
        onExitCompleted?(sessionID, closeToken, Self.endpoint(from: position))
    }

    // MARK: - Interactive Gesture Handling (UIPanGestureRecognizer + UIGestureRecognizerDelegate)

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === panGesture,
              session.isOpenOrOpening,
              !effectiveIsGesturePaused else {
            return false
        }
        let origin = resolveGestureOrigin(for: touch)
        let swipeDirection = CatalogSwipeDismissPolicy.interactiveSwipeDirection
        guard CatalogSwipeDismissPolicy.allowsGestureStart(
            direction: swipeDirection,
            origin: origin,
            isGesturePaused: effectiveIsGesturePaused
        ) else {
            return false
        }
        touchStartOrigin = origin
        touchStartLocation = touch.location(in: view)
        touchStartedInHorizontalScroll = Self.hasScrollableHorizontalAncestor(
            from: touch.view,
            upTo: view,
            direction: swipeDirection
        )
        touchStartedInRefreshingScroll = Self.hasActiveRefreshScrollAncestor(from: touch.view, upTo: view)
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
              pan === panGesture,
              session.isOpenOrOpening,
              !effectiveIsGesturePaused else {
            return false
        }
        return CatalogSwipeDismissPolicy.shouldBegin(
            translation: pan.translation(in: view),
            velocity: pan.velocity(in: view),
            direction: CatalogSwipeDismissPolicy.interactiveSwipeDirection,
            origin: touchStartOrigin,
            hasHorizontalScrollConflict: touchStartedInHorizontalScroll,
            hasVerticalRefreshConflict: touchStartedInRefreshingScroll,
            isGesturePaused: effectiveIsGesturePaused
        )
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === panGesture,
              session.isOpenOrOpening,
              !effectiveIsGesturePaused,
              otherGestureRecognizer !== gestureRecognizer,
              otherGestureRecognizer is UIPanGestureRecognizer,
              let otherView = otherGestureRecognizer.view,
              otherView.isDescendant(of: view) else {
            return false
        }
        // 固定从左往右滑返回：章节列表正文区与书签/笔记左边缘热区让列表 scrollView 等待右滑判定，
        // 纵向滚动与向左滑动在 gestureRecognizerShouldBegin 返回 false 时无缝放行。
        let canWaitForRightSwipe = (headerGestureZone.allowsBodySwipeDismiss && touchStartOrigin == .chapterListBody)
            || touchStartOrigin == .leftEdgeReturn
        guard canWaitForRightSwipe else {
            return false
        }
        return otherView is UIScrollView
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            beginInteractivePan(pan)
        case .changed:
            updateInteractivePan(pan)
        case .ended:
            endInteractivePan(pan)
        case .cancelled, .failed:
            if animatingKind == .interactiveDismiss, let sessionID = interactiveSessionID {
                cancelActiveInteractiveDismiss(sessionID: sessionID, direction: interactiveDirection)
            }
        default:
            break
        }
    }

    private func beginInteractivePan(_ pan: UIPanGestureRecognizer) {
        guard session.isOpenOrOpening, !effectiveIsGesturePaused else { return }
        let sessionID = session.sessionID
        let direction = CatalogSwipeDismissPolicy.interactiveSwipeDirection
        guard onInteractiveDismissBegan?(sessionID) ?? false else { return }

        dismissKeyboardIfNeeded()
        stopAllAnimators()

        let usesReduceMotion = UIAccessibility.isReduceMotionEnabled
        interactiveSessionID = sessionID
        interactiveDirection = direction
        interactiveReduceMotion = usesReduceMotion
        if direction == .up {
            let headerBottomInView: CGFloat
            if headerGestureZone.frame != .zero {
                let convertedHeader = view.convert(headerGestureZone.frame, from: nil)
                headerBottomInView = max(convertedHeader.maxY, touchStartLocation.y)
            } else {
                headerBottomInView = max(touchStartLocation.y, view.safeAreaInsets.top + 44)
            }
            interactiveAvailableUpwardTravel = max(1, min(touchStartLocation.y > 1 ? touchStartLocation.y : headerBottomInView, headerBottomInView))
        } else {
            interactiveAvailableUpwardTravel = 84
        }

        animatingSessionID = sessionID
        animatingCloseToken = nil
        animatingKind = .interactiveDismiss
        reportInteractiveDismissActive(true)

        let animator: UIViewPropertyAnimator
        if usesReduceMotion {
            applyEdgeShadow(active: false, direction: direction)
            scrimView.alpha = 0
            catalogContainerView.transform = .identity
            catalogContainerView.alpha = 1
            paperCurtainView.backgroundColor = resolvedOpaquePaperColor()
            paperCurtainView.alpha = 1

            let fadeAnimator = UIViewPropertyAnimator(
                duration: CatalogSwipeDismissPolicy.reducedMotionFadeDuration * 0.5,
                curve: .linear
            )
            fadeAnimator.addAnimations { [weak self] in
                self?.catalogContainerView.alpha = 0
            }
            animator = fadeAnimator
        } else {
            paperCurtainView.alpha = 0
            catalogContainerView.transform = .identity
            catalogContainerView.alpha = 1
            scrimView.alpha = CatalogSwipeDismissPolicy.maxScrimOpacity
            applyEdgeShadow(active: true, direction: direction)

            let offscreen = CatalogSwipeDismissPolicy.dismissedTranslation(for: view.bounds.size, direction: direction)
            let timing = UICubicTimingParameters(
                controlPoint1: CatalogSwipeDismissPolicy.exitControlPoint1,
                controlPoint2: CatalogSwipeDismissPolicy.exitControlPoint2
            )
            let slideAnimator = UIViewPropertyAnimator(
                duration: CatalogSwipeDismissPolicy.exitDuration,
                timingParameters: timing
            )
            slideAnimator.addAnimations { [weak self] in
                guard let self else { return }
                self.catalogContainerView.transform = CGAffineTransform(translationX: offscreen.x, y: offscreen.y)
                self.scrimView.alpha = 0
            }
            animator = slideAnimator
        }

        animator.pauseAnimation()
        currentAnimator = animator
        updateInteractivePan(pan)
    }

    private func updateInteractivePan(_ pan: UIPanGestureRecognizer) {
        guard animatingKind == .interactiveDismiss, let animator = currentAnimator else { return }
        let translation = pan.translation(in: view)
        let fraction = CatalogSwipeDismissPolicy.progress(
            for: translation,
            containerSize: view.bounds.size,
            direction: interactiveDirection
        )
        animator.fractionComplete = fraction
    }

    private func endInteractivePan(_ pan: UIPanGestureRecognizer) {
        guard animatingKind == .interactiveDismiss,
              let animator = currentAnimator,
              let sessionID = interactiveSessionID else {
            return
        }
        let direction = interactiveDirection
        let translation = pan.translation(in: view)
        let velocity = pan.velocity(in: view)

        let shouldComplete = CatalogSwipeDismissPolicy.shouldCompleteDismiss(
            translation: translation,
            velocity: velocity,
            containerSize: view.bounds.size,
            direction: direction,
            availableUpwardTravel: direction == .up ? interactiveAvailableUpwardTravel : nil
        )

        guard shouldComplete, let closeToken = onInteractiveDismissCommit?(sessionID) else {
            cancelActiveInteractiveDismiss(sessionID: sessionID, direction: direction)
            return
        }

        animatingKind = .exiting(closeToken: closeToken)
        animatingCloseToken = closeToken
        catalogContainerView.isUserInteractionEnabled = false
        reportInteractiveDismissActive(false)

        let currentFraction = animator.fractionComplete
        if currentFraction >= 0.995 {
            animator.stopAnimation(true)
            currentAnimator = nil
            if interactiveReduceMotion {
                catalogContainerView.alpha = 0
                startReduceMotionPaperFadeOut(sessionID: sessionID, closeToken: closeToken, direction: direction)
            } else {
                let offscreen = CatalogSwipeDismissPolicy.dismissedTranslation(for: view.bounds.size, direction: direction)
                catalogContainerView.transform = CGAffineTransform(translationX: offscreen.x, y: offscreen.y)
                finishExitVisuals(sessionID: sessionID, closeToken: closeToken, direction: direction, position: .end)
            }
            return
        }

        if interactiveReduceMotion {
            animator.addCompletion { [weak self] position in
                guard let self,
                      self.animatingSessionID == sessionID,
                      self.animatingCloseToken == closeToken else { return }
                guard position == .end else {
                    self.finishExitVisuals(sessionID: sessionID, closeToken: closeToken, direction: direction, position: position)
                    return
                }
                self.startReduceMotionPaperFadeOut(sessionID: sessionID, closeToken: closeToken, direction: direction)
            }
            let remaining = max(0.25, 1.0 - currentFraction)
            animator.continueAnimation(
                withTimingParameters: UICubicTimingParameters(animationCurve: .linear),
                durationFactor: remaining
            )
            return
        }

        animator.addCompletion { [weak self] position in
            guard let self,
                  self.animatingSessionID == sessionID,
                  self.animatingCloseToken == closeToken else { return }
            self.finishExitVisuals(sessionID: sessionID, closeToken: closeToken, direction: direction, position: position)
        }
        let axialSpeed = max(0, CatalogSwipeDismissPolicy.signedVelocity(for: velocity, direction: direction))
        let durationFactor = CatalogSwipeDismissPolicy.completionDurationFactor(
            currentFraction: currentFraction,
            axialVelocity: axialSpeed
        )
        let timing = UICubicTimingParameters(
            controlPoint1: CatalogSwipeDismissPolicy.exitControlPoint1,
            controlPoint2: CatalogSwipeDismissPolicy.exitControlPoint2
        )
        animator.continueAnimation(withTimingParameters: timing, durationFactor: durationFactor)
    }

    private func cancelActiveInteractiveDismiss(sessionID: Int, direction: ReaderCatalogDismissDirection) {
        guard let animator = currentAnimator else {
            restoreRestingVisualState(direction: direction)
            reportInteractiveDismissActive(false)
            onInteractiveDismissCancelled?(sessionID, .start)
            return
        }

        animatingKind = .interactiveCancel
        let currentFraction = animator.fractionComplete
        if currentFraction <= 0.005 {
            stopAllAnimators()
            restoreRestingVisualState(direction: direction)
            reportInteractiveDismissActive(false)
            onInteractiveDismissCancelled?(sessionID, .start)
            return
        }

        animator.isReversed = true
        animator.addCompletion { [weak self] position in
            guard let self,
                  self.animatingSessionID == sessionID,
                  self.animatingKind == .interactiveCancel else { return }
            self.currentAnimator = nil
            self.reduceMotionPhase2Animator = nil
            self.animatingKind = .none
            self.animatingSessionID = nil
            self.animatingCloseToken = nil
            self.restoreRestingVisualState(direction: direction)
            self.reportInteractiveDismissActive(false)
            self.onInteractiveDismissCancelled?(sessionID, Self.endpoint(from: position))
        }
        let factor = CatalogSwipeDismissPolicy.cancelDurationFactor(currentFraction: currentFraction)
        let timing: UITimingCurveProvider = interactiveReduceMotion
            ? UICubicTimingParameters(animationCurve: .linear)
            : UISpringTimingParameters(dampingRatio: 0.92)
        animator.continueAnimation(withTimingParameters: timing, durationFactor: factor)
    }

    // MARK: - Rotation & Scene Interruption Resolution (C1 / C2.6)

    private func handleBoundsChange(to newSize: CGSize) {
        switch animatingKind {
        case .none:
            break
        case .opening:
            let sid = animatingSessionID ?? session.sessionID
            let dir = session.lockedDirection
            stopAllAnimators()
            restoreRestingVisualState(direction: dir)
            DispatchQueue.main.async { [weak self] in
                self?.onOpenCompleted?(sid, .end)
            }
        case .interactiveDismiss, .interactiveCancel:
            let sid = interactiveSessionID ?? animatingSessionID ?? session.sessionID
            let dir = interactiveDirection
            cancelActivePanGesture()
            stopAllAnimators()
            restoreRestingVisualState(direction: dir)
            reportInteractiveDismissActive(false)
            DispatchQueue.main.async { [weak self] in
                self?.onInteractiveDismissCancelled?(sid, .start)
            }
        case let .exiting(closeToken):
            let sid = animatingSessionID ?? session.sessionID
            let dir = session.lockedDirection
            stopAllAnimators()
            let offscreen = CatalogSwipeDismissPolicy.dismissedTranslation(for: newSize, direction: dir)
            catalogContainerView.transform = CGAffineTransform(translationX: offscreen.x, y: offscreen.y)
            scrimView.alpha = 0
            paperCurtainView.alpha = 0
            applyEdgeShadow(active: false, direction: dir)
            DispatchQueue.main.async { [weak self] in
                self?.onExitCompleted?(sid, closeToken, .end)
            }
        }
    }

    private func handleSceneInterruption() {
        switch animatingKind {
        case .none:
            break
        case .opening:
            let sid = animatingSessionID ?? session.sessionID
            let dir = session.lockedDirection
            stopAllAnimators()
            restoreRestingVisualState(direction: dir)
            onOpenCompleted?(sid, .end)
        case .interactiveDismiss, .interactiveCancel:
            let sid = interactiveSessionID ?? animatingSessionID ?? session.sessionID
            let dir = interactiveDirection
            cancelActivePanGesture()
            stopAllAnimators()
            restoreRestingVisualState(direction: dir)
            reportInteractiveDismissActive(false)
            onInteractiveDismissCancelled?(sid, .start)
        case let .exiting(closeToken):
            let sid = animatingSessionID ?? session.sessionID
            let dir = session.lockedDirection
            stopAllAnimators()
            scrimView.alpha = 0
            paperCurtainView.alpha = 0
            applyEdgeShadow(active: false, direction: dir)
            onExitCompleted?(sid, closeToken, .end)
        }
    }

    // MARK: - Visual & Hit-Test Helpers (Public UIKit APIs Only)

    private func cancelActivePanGesture() {
        guard let pan = panGesture, pan.isEnabled else { return }
        pan.isEnabled = false
        updatePanGestureEnabledState()
    }

    private func stopAllAnimators() {
        if let animator = currentAnimator {
            animator.stopAnimation(true)
            currentAnimator = nil
        }
        if let phase2 = reduceMotionPhase2Animator {
            phase2.stopAnimation(true)
            reduceMotionPhase2Animator = nil
        }
        animatingKind = .none
        animatingSessionID = nil
        animatingCloseToken = nil
    }

    private func restoreRestingVisualState(direction: ReaderCatalogDismissDirection) {
        catalogContainerView.transform = .identity
        catalogContainerView.alpha = 1
        catalogContainerView.isUserInteractionEnabled = true
        scrimView.alpha = 0
        paperCurtainView.alpha = 0
        applyEdgeShadow(active: false, direction: direction)
    }

    private func applyEdgeShadow(active: Bool, direction: ReaderCatalogDismissDirection) {
        let layer = catalogContainerView.layer
        guard active else {
            layer.shadowOpacity = 0
            layer.shadowPath = nil
            return
        }
        layer.shadowColor = UIColor(red: 15.0 / 255.0, green: 35.0 / 255.0, blue: 28.0 / 255.0, alpha: 1.0).cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 14
        layer.shadowOffset = CatalogSwipeDismissPolicy.edgeShadowOffset(for: direction)
        if catalogContainerView.bounds.width >= 1, catalogContainerView.bounds.height >= 1 {
            layer.shadowPath = UIBezierPath(rect: catalogContainerView.bounds).cgPath
        }
    }

    private func resolveGestureOrigin(for touch: UITouch) -> CatalogDismissGestureOrigin {
        if Self.isExcludedUIKitControl(touch.view, upTo: view) {
            return .excludedControl
        }

        let pointInWindow = touch.location(in: nil)
        if headerGestureZone.frame != .zero, headerGestureZone.frame.contains(pointInWindow) {
            for excluded in headerGestureZone.excludedFrames where excluded.contains(pointInWindow) {
                return .excludedControl
            }
            return .headerDragZone
        }

        // 首帧 Preference 尚未回传前的保底判定：仅顶部非滚动条带视作第一行，不误认列表内容区。
        if headerGestureZone.frame == .zero {
            let localPoint = touch.location(in: view)
            let fallbackHeaderBottom = view.safeAreaInsets.top + 52
            if localPoint.y <= fallbackHeaderBottom,
               !Self.hasAncestorScrollView(from: touch.view, upTo: view) {
                return .headerDragZone
            }
        }

        if !headerGestureZone.allowsBodySwipeDismiss {
            if touch.location(in: view).x <= CatalogSwipeDismissPolicy.bookmarkOrNoteLeftEdgeWidth {
                return .leftEdgeReturn
            }
            return .bookmarkOrNoteRow
        }

        return .chapterListBody
    }

    private func dismissKeyboardIfNeeded() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private static func endpoint(from position: UIViewAnimatingPosition) -> ReaderCatalogTransitionEndpoint {
        switch position {
        case .start: return .start
        case .end: return .end
        case .current: return .current
        @unknown default: return .current
        }
    }

    private static func isExcludedUIKitControl(_ view: UIView?, upTo limit: UIView?) -> Bool {
        var current = view
        while let node = current, node !== limit {
            if node is UISlider
                || node is UISegmentedControl
                || node is UITextField
                || node is UITextView
                || node is UISearchBar
                || node is UISwitch
                || node is UIButton {
                return true
            }
            current = node.superview
        }
        return false
    }

    private static func hasAncestorScrollView(from view: UIView?, upTo limit: UIView?) -> Bool {
        var current = view
        while let node = current, node !== limit {
            if node is UIScrollView {
                return true
            }
            current = node.superview
        }
        return false
    }

    private static func hasScrollableHorizontalAncestor(
        from view: UIView?,
        upTo limit: UIView?,
        direction: ReaderCatalogDismissDirection
    ) -> Bool {
        guard direction.isHorizontal else { return false }
        var current = view
        while let node = current, node !== limit {
            if let scrollView = node as? UIScrollView,
               scrollView.isScrollEnabled,
               scrollView.contentSize.width > scrollView.bounds.width + 1 {
                if direction == .right && scrollView.contentOffset.x > 1 {
                    return true
                }
                if direction == .left && scrollView.contentOffset.x < scrollView.contentSize.width - scrollView.bounds.width - 1 {
                    return true
                }
            }
            current = node.superview
        }
        return false
    }

    private static func hasActiveRefreshScrollAncestor(from view: UIView?, upTo limit: UIView?) -> Bool {
        var current = view
        while let node = current, node !== limit {
            if let scrollView = node as? UIScrollView,
               scrollView.refreshControl?.isRefreshing == true {
                return true
            }
            current = node.superview
        }
        return false
    }

    private static func isController(_ controller: UIViewController, descendantOf ancestor: UIViewController) -> Bool {
        var current: UIViewController? = controller
        while let vc = current {
            if vc === ancestor { return true }
            current = vc.parent
        }
        return false
    }
}
#endif
