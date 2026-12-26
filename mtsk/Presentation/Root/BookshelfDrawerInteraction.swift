import CoreGraphics
import Foundation

/// 首页水平手势（书架 / 发现 / 统计 / 设置页共用的根容器手势）的交互状态机。
///
/// 原先抽屉的偏移、拖拽起点 / 锚点、方向锁定与松手结算散落在 `RootView` 里。
/// 这里收敛「一次触摸从按下到松手」的过程状态与去向：
/// - 方向判定、左缘起手限制、提交阈值与落点仍由纯策略 `BookshelfDrawerPolicy` 决定；
/// - 手势识别（`BookshelfHorizontalDrag`）、动画（`AppMotion`）、页面切换与书籍行门禁
///   （`BookshelfSwipeGate`）仍由 `RootView` 驱动。
///
/// 纯值类型，不依赖 SwiftUI / UIKit，可在单元测试中直接按「按下 → 移动 → 松手」驱动。
struct BookshelfDrawerInteraction: Equatable {
    /// 一次首页水平右滑的去向：最左可见页拉出抽屉，其余页退回左侧相邻可见页；
    /// 经典无悬浮栏布局的发现页退回书架沿用原有的随手滑动收起。
    enum SwipeMode: Equatable {
        /// 拉出 / 收回书架抽屉（偏移随手势 1:1 跟随）。
        case drawer
        /// 经典无悬浮栏布局：发现页随手势右滑收起，提交后回到书架。
        case legacyDiscoverDismiss
        /// 原生悬浮底栏：非最左页右滑提交后退回左侧相邻可见页。
        case dockStepBack(HomeMode)
    }

    /// 一次拖拽结束后的处理结果。
    enum DragOutcome: Equatable {
        /// 未形成横向拖拽（纵向滑动、方向不允许或被门禁拦下），保持现状即可。
        case none
        /// 抽屉横向拖拽松手：抽屉应收敛到 `target`（0 或 `menuWidth`）。
        /// 拖拽标志已复位，调用方用 `AppMotion.drawer` 动画执行 `settle(at:)`。
        case settle(target: CGFloat)
        /// 经典布局发现页右滑收起未达提交阈值（或手势被取消）：调用方把 `discoverDismissOffset` 动画复位为 0。
        case cancelDiscoverDismiss
        /// 非最左页右滑未达提交阈值（或手势被取消）：没有随手指的视觉位移，调用方只需收束门禁。
        case cancelStepBack
        /// 右滑达到退回阈值：调用方切换到 `target` 页（经典发现页收起即 `.bookshelf`）。
        case stepBack(to: HomeMode)
    }

    /// 当前抽屉偏移：0 = 完全收起，`menuWidth` = 完全打开。
    private(set) var offset: CGFloat = 0
    /// 当前菜单宽度，由布局（`GeometryReader` 宽度 / 旋转）通过 `sync(menuWidth:)` 同步。
    private(set) var menuWidth: CGFloat = 0
    /// 横向手势进行中的去向；非 nil 表示本次触摸已被首页水平手势接管。
    private(set) var activeMode: SwipeMode?
    /// 横向拖拽相对锚点的水平位移（扣除方向确认前的锚点位移），供经典发现页随手位移使用。
    private(set) var horizontalTranslation: CGFloat = 0

    /// 横向拖拽进行中：书籍行门禁（`BookshelfSwipeGate.isDrawerDragging`）据此打开。
    var isDragging: Bool { activeMode != nil }
    /// 抽屉本身正在跟手拖拽（不含退回上一页 / 发现页收起）：标签栏透明度、页面推挤、遮罩与页面点击放行据此判断。
    var isDraggingDrawer: Bool { activeMode == .drawer }

    private var dragStartOffset: CGFloat = 0
    private var dragAnchorX: CGFloat = 0
    private var axisDecision: BookshelfDrawerPolicy.AxisDecision = .undecided

    init(offset: CGFloat = 0, menuWidth: CGFloat = 0) {
        let width = max(menuWidth, 0)
        self.menuWidth = width
        self.offset = min(max(offset, 0), width)
    }

    // MARK: - 布局

    /// 同步菜单宽度（首次布局与窗口尺寸变化）：只把偏移收敛回新边界，不打断进行中的拖拽标志。
    mutating func sync(menuWidth: CGFloat) {
        let width = max(menuWidth, 0)
        self.menuWidth = width
        if offset > width { offset = width }
        if dragStartOffset > width { dragStartOffset = width }
    }

    // MARK: - 手势

    /// 识别器询问能否开始横向拖拽；方向主导性、左缘起手限制与门禁都交给 `BookshelfDrawerPolicy`。
    ///
    /// - Parameters:
    ///   - startX: 触摸起点横坐标；抽屉关闭时只有屏幕左缘起手才允许拉出抽屉或退回上一页。
    ///   - velocity: 识别器给出的速度，方向与主导性按它判定。
    ///   - isEditing: 书架编辑态下手势整体停用。
    ///   - isBlockedByRow: 书籍行正在左滑或已展开，本次触摸让给行操作。
    func canBegin(startX: CGFloat, velocity: CGSize, isEditing: Bool, isBlockedByRow: Bool) -> Bool {
        guard !isEditing else { return false }
        return BookshelfDrawerPolicy.classifyDrawerDrag(
            drawerOffset: offset,
            translation: velocity,
            isBlockingDrawer: isBlockedByRow,
            startX: startX
        ) == .horizontal
    }

    /// 拖拽更新：首次明确方向后锁定轴向并记录起点 / 锚点与去向；抽屉模式下按相对锚点的位移 1:1
    /// 更新偏移（夹在 `0...menuWidth`），其余模式只记录 `horizontalTranslation` 供调用方驱动随手位移。
    /// 纵向触摸、方向不允许或去向被拦下（`resolvedMode == nil`）时返回 `false`，偏移不变。
    ///
    /// - Parameters:
    ///   - value: 识别器给出的本次触摸的起点 / 位移 / 预测位移。
    ///   - isBlockedByRow: 书籍行正在左滑或已展开，本次触摸让给行操作。
    ///   - resolvedMode: 调用方按当前页 / 可见底栏顺序解析出的右滑去向；`nil` 表示本次右滑不生效。
    @discardableResult
    mutating func dragChanged(
        _ value: BookshelfDragValue,
        isBlockedByRow: Bool,
        resolvedMode: SwipeMode? = .drawer
    ) -> Bool {
        if axisDecision == .undecided {
            let decision = BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: offset,
                translation: value.translation,
                isBlockingDrawer: isBlockedByRow,
                startX: value.startLocation.x
            )
            if decision == .horizontal, let mode = resolvedMode {
                axisDecision = .horizontal
                activeMode = mode
                dragAnchorX = value.translation.width
                horizontalTranslation = 0
                if mode == .drawer { dragStartOffset = offset }
            } else {
                axisDecision = decision == .horizontal ? .vertical : decision
            }
        }
        guard axisDecision == .horizontal, let mode = activeMode else { return false }
        let deltaX = value.translation.width - dragAnchorX
        horizontalTranslation = deltaX
        if mode == .drawer {
            offset = min(max(dragStartOffset + deltaX, 0), menuWidth)
        }
        return true
    }

    /// 拖拽结束（松手或识别器取消）：清掉本次触摸的锁定与去向，按去向给出收束结果。
    ///
    /// 极快的甩动可能在方向判定前就松手（仍为 `.undecided`）：未取消且此刻方向 / 起点 / 门禁满足时补判一次，
    /// 避免短促甩动被吞掉。
    ///
    /// - Parameters:
    ///   - value: 识别器给出的最终位移与预测位移。
    ///   - screenWidth: 当前页宽度，用于退回上一页的提交阈值（`BookshelfDrawerPolicy.shouldCommitStepBack`）。
    ///   - isBlockedByRow: 书籍行门禁，仅用于补判。
    ///   - resolvedMode: 右滑去向；仅用于补判，拖拽过程中已确定去向时以已确定的为准。
    mutating func dragEnded(
        _ value: BookshelfDragValue,
        screenWidth: CGFloat = 0,
        isBlockedByRow: Bool = false,
        resolvedMode: SwipeMode? = .drawer
    ) -> DragOutcome {
        let previousDecision = axisDecision
        let anchorX = dragAnchorX
        var mode = activeMode
        axisDecision = .undecided
        dragAnchorX = 0
        activeMode = nil
        horizontalTranslation = 0

        if mode == nil,
           !value.isCancelled,
           previousDecision == .undecided,
           BookshelfDrawerPolicy.classifyDrawerDrag(
               drawerOffset: offset,
               translation: value.translation,
               isBlockingDrawer: isBlockedByRow,
               startX: value.startLocation.x
           ) == .horizontal {
            mode = resolvedMode
            if mode == .drawer { dragStartOffset = offset }
        }
        guard let mode else { return .none }
        let usedAnchor = previousDecision == .horizontal ? anchorX : 0
        switch mode {
        case .drawer:
            return settleOutcome(
                translation: value.translation.width - usedAnchor,
                predicted: value.predictedEndTranslation.width - usedAnchor
            )
        case .legacyDiscoverDismiss:
            guard !value.isCancelled,
                  BookshelfDrawerPolicy.shouldCommitStepBack(
                      pageWidth: screenWidth,
                      translation: value.translation.width,
                      predicted: value.predictedEndTranslation.width
                  ) else { return .cancelDiscoverDismiss }
            return .stepBack(to: .bookshelf)
        case .dockStepBack(let target):
            guard !value.isCancelled,
                  BookshelfDrawerPolicy.shouldCommitStepBack(
                      pageWidth: screenWidth,
                      translation: value.translation.width,
                      predicted: value.predictedEndTranslation.width
                  ) else { return .cancelStepBack }
            return .stepBack(to: target)
        }
    }

    /// iOS 18 以下 SwiftUI `DragGesture` 被滚动视图接管、`onEnded` 不回调时的兜底：
    /// 清掉方向锁定与去向；抽屉拖拽按当前偏移直接松手结算，发现页收起复位，退回上一页不提交。
    mutating func dragCancelled() -> DragOutcome {
        let mode = activeMode
        axisDecision = .undecided
        dragAnchorX = 0
        horizontalTranslation = 0
        activeMode = nil
        switch mode {
        case .drawer:
            let deltaX = offset - dragStartOffset
            return settleOutcome(translation: deltaX, predicted: deltaX)
        case .legacyDiscoverDismiss:
            return .cancelDiscoverDismiss
        case .dockStepBack, nil:
            return .none
        }
    }

    /// 把松手落点写入偏移（在 `withAnimation(AppMotion.drawer(...))` 内调用）。
    mutating func settle(at target: CGFloat) {
        offset = min(max(target, 0), menuWidth)
        dragStartOffset = offset
    }

    /// 收起抽屉（点击遮罩、选择菜单项、切换标签页 / 进入子路由等）；调用方决定是否包动画。
    mutating func close() {
        offset = 0
        dragStartOffset = 0
        dragAnchorX = 0
        horizontalTranslation = 0
        activeMode = nil
        axisDecision = .undecided
    }

    private mutating func settleOutcome(translation: CGFloat, predicted: CGFloat) -> DragOutcome {
        let target = BookshelfDrawerPolicy.target(
            width: menuWidth,
            start: dragStartOffset,
            translation: translation,
            predicted: predicted
        )
        axisDecision = .undecided
        dragAnchorX = 0
        horizontalTranslation = 0
        activeMode = nil
        return .settle(target: target)
    }
}
