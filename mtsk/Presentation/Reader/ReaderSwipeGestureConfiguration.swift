import CoreGraphics
import Foundation
import SwiftUI

/// 小说正文四向拉动手势方向（上拉 / 下拉 / 左拉 / 右拉）。
public enum ReaderSwipeDirection: String, CaseIterable, Identifiable, Sendable {
    case up
    case down
    case left
    case right

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .up: return "上拉"
        case .down: return "下拉"
        case .left: return "左拉"
        case .right: return "右拉"
        }
    }

    public var dragVerb: String {
        switch self {
        case .up: return "上滑"
        case .down: return "下滑"
        case .left: return "左滑"
        case .right: return "右滑"
        }
    }

    public var arrowSystemImage: String {
        switch self {
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        case .left: return "arrow.left"
        case .right: return "arrow.right"
        }
    }

    public var storageKey: String {
        "reader.swipeGesture.\(rawValue)"
    }
}

/// 小说正文四向拉动手势可绑定的功能动作。
public enum ReaderSwipeGestureAction: String, CaseIterable, Identifiable, Sendable {
    case none
    case exitReader
    case toggleBookmark
    case openCatalog
    case openSourceSwitch
    case toggleNightMode
    case toggleReadAloud
    case toggleMenu

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: return "无须处理"
        case .exitReader: return "退出阅读"
        case .toggleBookmark: return "加入/去除书签"
        case .openCatalog: return "打开目录"
        case .openSourceSwitch: return "换源"
        case .toggleNightMode: return "切换日/夜间模式"
        case .toggleReadAloud: return "朗读/听书"
        case .toggleMenu: return "呼出菜单"
        }
    }

    /// 四格直选按钮与紧凑菜单中的精简名称（未绑定时显示「默认」）。
    public var shortTitle: String {
        switch self {
        case .none: return "默认"
        case .exitReader: return "退出阅读"
        case .toggleBookmark: return "切换书签"
        case .openCatalog: return "打开目录"
        case .openSourceSwitch: return "换源"
        case .toggleNightMode: return "切换日夜"
        case .toggleReadAloud: return "朗读/听书"
        case .toggleMenu: return "呼出菜单"
        }
    }

    /// 冲突提示句子里的动作短语（如「左滑将打开目录，点击仍可翻页。」）。
    public var conflictVerbPhrase: String {
        switch self {
        case .none: return ""
        case .exitReader: return "退出阅读"
        case .toggleBookmark: return "切换书签"
        case .openCatalog: return "打开目录"
        case .openSourceSwitch: return "换源"
        case .toggleNightMode: return "切换日夜间模式"
        case .toggleReadAloud: return "朗读/听书"
        case .toggleMenu: return "呼出菜单"
        }
    }

    /// 按当前阅读器真实状态解析执行动作文案，保证悬浮提示与松手实际执行完全一致。
    public func dynamicTitle(in context: ReaderSwipeActionContext) -> String {
        switch self {
        case .none:
            return ""
        case .exitReader:
            return "退出阅读"
        case .toggleBookmark:
            return context.isBookmarked ? "删除书签" : "添加书签"
        case .openCatalog:
            return "打开目录"
        case .openSourceSwitch:
            return "换源"
        case .toggleNightMode:
            return context.isDarkMode ? "切换日间模式" : "切换夜间模式"
        case .toggleReadAloud:
            if context.willPauseReadAloud {
                return "暂停朗读"
            }
            return context.isReadAloudActive ? "打开听书" : "开始朗读"
        case .toggleMenu:
            return context.isMenuVisible ? "收起菜单" : "展开菜单"
        }
    }
}

/// 当前阅读器的实时状态快照，用于把动态手势动作渲染为与实际执行一致的提示文案。
public struct ReaderSwipeActionContext: Equatable, Sendable {
    public var isBookmarked: Bool
    public var isDarkMode: Bool
    public var isMenuVisible: Bool
    /// 松手执行「朗读/听书」会直接暂停当前朗读时为 true。
    public var willPauseReadAloud: Bool
    /// 当前本书处于朗读会话中（如在线阅读器松手将打开听书面板）。
    public var isReadAloudActive: Bool

    public init(
        isBookmarked: Bool = false,
        isDarkMode: Bool = false,
        isMenuVisible: Bool = false,
        willPauseReadAloud: Bool = false,
        isReadAloudActive: Bool = false
    ) {
        self.isBookmarked = isBookmarked
        self.isDarkMode = isDarkMode
        self.isMenuVisible = isMenuVisible
        self.willPauseReadAloud = willPauseReadAloud
        self.isReadAloudActive = isReadAloudActive
    }
}

/// 顶部悬浮提示胶囊的实时拖动状态。
public struct ReaderSwipeGestureHintState: Equatable, Sendable {
    public let direction: ReaderSwipeDirection
    public let action: ReaderSwipeGestureAction
    /// 0...1 的拖行进度，用于控制胶囊渐入不透明度。
    public let progress: CGFloat
    /// 是否已达到松手生效阈值。
    public let isArmed: Bool

    public init(
        direction: ReaderSwipeDirection,
        action: ReaderSwipeGestureAction,
        progress: CGFloat,
        isArmed: Bool
    ) {
        self.direction = direction
        self.action = action
        self.progress = min(max(progress, 0), 1)
        self.isArmed = isArmed
    }

    public func displayText(in context: ReaderSwipeActionContext) -> String {
        let actionText = action.dynamicTitle(in: context)
        guard !actionText.isEmpty else { return "" }
        let prefix = isArmed ? "松手" : direction.dragVerb
        return "\(prefix)『\(actionText)』"
    }

    public var pillOpacity: Double {
        if isArmed { return 1.0 }
        let clamped = min(max(Double(progress), 0), 1)
        return 0.18 + clamped * 0.68
    }
}

public struct ReaderSwipeGestureConfiguration: Equatable, Sendable {
    /// 滑动手势顶部悬浮提示胶囊开关（默认开启）。
    public static let hintEnabledStorageKey = "reader.swipeGesture.showHint"

    public static func isSwipeHintEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: hintEnabledStorageKey) != nil else { return true }
        return defaults.bool(forKey: hintEnabledStorageKey)
    }

    public let up: ReaderSwipeGestureAction
    public let down: ReaderSwipeGestureAction
    public let left: ReaderSwipeGestureAction
    public let right: ReaderSwipeGestureAction

    public init(
        up: ReaderSwipeGestureAction = .none,
        down: ReaderSwipeGestureAction = .none,
        left: ReaderSwipeGestureAction = .none,
        right: ReaderSwipeGestureAction = .none
    ) {
        self.up = up
        self.down = down
        self.left = left
        self.right = right
    }

    /// 兼容旧版持久化值（addBookmark / removeBookmark 统一合并为 toggleBookmark）。
    public static func resolvedAction(from rawValue: String?) -> ReaderSwipeGestureAction {
        guard let rawValue else { return .none }
        if rawValue == "addBookmark" || rawValue == "removeBookmark" {
            return .toggleBookmark
        }
        return ReaderSwipeGestureAction(rawValue: rawValue) ?? .none
    }

    public static func current(defaults: UserDefaults = .standard) -> Self {
        return Self(
            up: resolvedAction(from: defaults.string(forKey: ReaderSwipeDirection.up.storageKey)),
            down: resolvedAction(from: defaults.string(forKey: ReaderSwipeDirection.down.storageKey)),
            left: resolvedAction(from: defaults.string(forKey: ReaderSwipeDirection.left.storageKey)),
            right: resolvedAction(from: defaults.string(forKey: ReaderSwipeDirection.right.storageKey))
        )
    }

    /// 在线阅读器正文支持的全部自定义手势动作集合。
    public static let onlineSupportedActions: Set<ReaderSwipeGestureAction> = [
        .exitReader, .toggleBookmark, .openCatalog, .openSourceSwitch,
        .toggleNightMode, .toggleReadAloud, .toggleMenu
    ]

    /// 本地阅读器正文支持的自定义手势动作集合（不含换源，按 `supportsBookmarks` 决定书签手势）。
    public static func localSupportedActions(supportsBookmarks: Bool) -> Set<ReaderSwipeGestureAction> {
        var actions: Set<ReaderSwipeGestureAction> = [
            .exitReader, .openCatalog, .toggleNightMode, .toggleReadAloud, .toggleMenu
        ]
        if supportsBookmarks {
            actions.insert(.toggleBookmark)
        }
        return actions
    }

    public func filtering(supportedActions: Set<ReaderSwipeGestureAction>) -> Self {
        func keep(_ action: ReaderSwipeGestureAction) -> ReaderSwipeGestureAction {
            action != .none && supportedActions.contains(action) ? action : .none
        }
        return Self(
            up: keep(up),
            down: keep(down),
            left: keep(left),
            right: keep(right)
        )
    }

    /// 工具栏展开态下的有效手势配置：禁用所有用户自定义四向滑动，仅在允许退出时启用默认右滑退出阅读。
    public static func visibleChrome(allowsRightSwipeExit: Bool = true) -> Self {
        Self(
            up: .none,
            down: .none,
            left: .none,
            right: allowsRightSwipeExit ? .exitReader : .none
        )
    }

    /// 工具栏展开态下的有效手势配置：忽略用户自定义四向动作，仅在支持退出阅读时启用默认右滑退出阅读。
    public func resolvedForVisibleChrome(
        supportedActions: Set<ReaderSwipeGestureAction> = Set(ReaderSwipeGestureAction.allCases)
    ) -> Self {
        Self.visibleChrome(allowsRightSwipeExit: supportedActions.contains(.exitReader))
    }

    public func action(for direction: ReaderSwipeDirection) -> ReaderSwipeGestureAction {
        switch direction {
        case .up: return up
        case .down: return down
        case .left: return left
        case .right: return right
        }
    }

    public var hasAnyAction: Bool {
        up != .none || down != .none || left != .none || right != .none
    }

    public var hasVerticalAction: Bool {
        up != .none || down != .none
    }

    public var hasHorizontalAction: Bool {
        left != .none || right != .none
    }

    public var activeSummaryText: String {
        let pairs: [(ReaderSwipeDirection, ReaderSwipeGestureAction)] = [
            (.up, up), (.down, down), (.left, left), (.right, right)
        ].filter { $0.1 != .none }
        guard !pairs.isEmpty else { return "均保持默认翻页" }
        return pairs.map { "\($0.0.title)：\($0.1.title)" }.joined(separator: " · ")
    }
}

public enum ReaderSwipeGesturePolicy {
    /// 抬手生效所需最小位移。
    static let triggerDistance: CGFloat = 56
    /// 快速轻拂时的最小位移与速度。
    static let flickDistance: CGFloat = 36
    static let flickVelocity: CGFloat = 750
    /// 主方向必须显著大于副方向，避免斜向翻页误触。
    static let directionRatio: CGFloat = 1.35

    public static func conflictsWithTurnPageType(_ direction: ReaderSwipeDirection, turnPageType: Int) -> Bool {
        let isVerticalPaging = (turnPageType == 2 || turnPageType == 3)
        switch direction {
        case .up, .down:
            return isVerticalPaging
        case .left, .right:
            return !isVerticalPaging
        }
    }

    /// 仅在当前翻页模式下有方向会覆盖翻页手势时，返回一句具体说明。
    public static func pagingConflictNotice(
        configuration: ReaderSwipeGestureConfiguration,
        supportedActions: Set<ReaderSwipeGestureAction> = Set(ReaderSwipeGestureAction.allCases),
        turnPageType: Int
    ) -> String? {
        let filtered = configuration.filtering(supportedActions: supportedActions)
        let conflicts: [String] = ReaderSwipeDirection.allCases.compactMap { direction in
            let action = filtered.action(for: direction)
            guard action != .none,
                  conflictsWithTurnPageType(direction, turnPageType: turnPageType) else {
                return nil
            }
            return "\(direction.dragVerb)将\(action.conflictVerbPhrase)"
        }
        guard !conflicts.isEmpty else { return nil }
        return "\(conflicts.joined(separator: "、"))，点击仍可翻页。"
    }

    /// 手势开始判定方向：translation 为零时回退用 velocity。
    public static func detectedDirection(translation: CGPoint, velocity: CGPoint) -> ReaderSwipeDirection? {
        let vector = (abs(translation.x) > 1 || abs(translation.y) > 1) ? translation : velocity
        let ax = abs(vector.x)
        let ay = abs(vector.y)
        guard ax > 0 || ay > 0 else { return nil }
        if ay >= ax * directionRatio {
            return vector.y < 0 ? .up : .down
        }
        if ax >= ay * directionRatio {
            return vector.x < 0 ? .left : .right
        }
        return nil
    }

    /// 手势结束时核对位移/速度阈值，返回生效方向与动作。
    /// 若已传入拖动阶段锁定的方向 `lockedDirection`，一旦最终位移判定为其它方向则视为改向取消，不触发未提示动作。
    public static func resolvedAction(
        translation: CGPoint,
        velocity: CGPoint,
        configuration: ReaderSwipeGestureConfiguration,
        lockedDirection: ReaderSwipeDirection? = nil
    ) -> (ReaderSwipeDirection, ReaderSwipeGestureAction)? {
        guard let direction = detectedDirection(translation: translation, velocity: .zero) else {
            return nil
        }
        if let lockedDirection, direction != lockedDirection {
            return nil
        }
        let action = configuration.action(for: direction)
        guard action != .none else { return nil }

        let primaryTravel: CGFloat
        let primaryVelocity: CGFloat
        switch direction {
        case .up:
            primaryTravel = -translation.y
            primaryVelocity = -velocity.y
        case .down:
            primaryTravel = translation.y
            primaryVelocity = velocity.y
        case .left:
            primaryTravel = -translation.x
            primaryVelocity = -velocity.x
        case .right:
            primaryTravel = translation.x
            primaryVelocity = velocity.x
        }

        // 若抬手时用户已明显反向回拉，视为取消本次手势。
        guard primaryVelocity >= -120 else { return nil }
        if primaryTravel >= triggerDistance {
            return (direction, action)
        }
        if primaryTravel >= flickDistance && primaryVelocity >= flickVelocity {
            return (direction, action)
        }
        return nil
    }

    /// 拖动过程中的实时悬浮提示状态，直接复用本策略的阈值与方向锁定规则。
    public static func liveHintState(
        lockedDirection: ReaderSwipeDirection,
        translation: CGPoint,
        configuration: ReaderSwipeGestureConfiguration
    ) -> ReaderSwipeGestureHintState? {
        let action = configuration.action(for: lockedDirection)
        guard action != .none else { return nil }
        if let detected = detectedDirection(translation: translation, velocity: .zero),
           detected != lockedDirection {
            return nil
        }

        let primaryTravel: CGFloat
        switch lockedDirection {
        case .up:
            primaryTravel = -translation.y
        case .down:
            primaryTravel = translation.y
        case .left:
            primaryTravel = -translation.x
        case .right:
            primaryTravel = translation.x
        }

        // 手指明显回拉至起点附近或反方向时隐藏提示，反馈已取消。
        guard primaryTravel > 2 else { return nil }
        let progress = min(max(primaryTravel / triggerDistance, 0), 1)
        let isArmed = resolvedAction(
            translation: translation,
            velocity: .zero,
            configuration: configuration,
            lockedDirection: lockedDirection
        )?.0 == lockedDirection
        return ReaderSwipeGestureHintState(
            direction: lockedDirection,
            action: action,
            progress: progress,
            isArmed: isArmed
        )
    }
}

/// 单次滑动手势的方向锁定状态机：确保拖动期提示与松手结算共用同一方向，锁定后改向即取消。
public struct ReaderSwipeGestureTracker: Equatable, Sendable {
    public private(set) var lockedDirection: ReaderSwipeDirection?
    public private(set) var isCancelled = false

    public init() {}

    public mutating func reset() {
        lockedDirection = nil
        isCancelled = false
    }

    public mutating func update(
        translation: CGPoint,
        velocity: CGPoint,
        configuration: ReaderSwipeGestureConfiguration
    ) -> ReaderSwipeGestureHintState? {
        guard configuration.hasAnyAction else {
            reset()
            return nil
        }
        if isCancelled {
            return nil
        }
        if lockedDirection == nil {
            lockedDirection = ReaderSwipeGesturePolicy.detectedDirection(
                translation: translation,
                velocity: velocity
            )
        }
        guard let direction = lockedDirection else {
            return nil
        }
        if let detected = ReaderSwipeGesturePolicy.detectedDirection(
            translation: translation,
            velocity: .zero
        ), detected != direction {
            isCancelled = true
            return nil
        }
        return ReaderSwipeGesturePolicy.liveHintState(
            lockedDirection: direction,
            translation: translation,
            configuration: configuration
        )
    }

    public mutating func finish(
        translation: CGPoint,
        velocity: CGPoint,
        configuration: ReaderSwipeGestureConfiguration
    ) -> (ReaderSwipeDirection, ReaderSwipeGestureAction)? {
        let locked = lockedDirection
        let wasCancelled = isCancelled
        reset()
        guard !wasCancelled else { return nil }
        return ReaderSwipeGesturePolicy.resolvedAction(
            translation: translation,
            velocity: velocity,
            configuration: configuration,
            lockedDirection: locked
        )
    }
}

/// 正文自定义手势与工具栏右滑退出共用的可执行性判定结果。
public struct ReaderSwipeExecutionDecision: Equatable, Sendable {
    public let action: ReaderSwipeGestureAction
    /// 阈值跨越阶段未触发过震动时，需要由执行入口补一次轻触反馈。
    public let shouldEmitHaptic: Bool

    public init(action: ReaderSwipeGestureAction, shouldEmitHaptic: Bool) {
        self.action = action
        self.shouldEmitHaptic = shouldEmitHaptic
    }
}

/// 单页持有的滑动提示胶囊与阈值触觉去重状态（值类型，每个阅读页独立一份 `@State`）。
public struct ReaderSwipeGestureFeedbackState: Equatable, Sendable {
    public private(set) var hint: ReaderSwipeGestureHintState?
    public private(set) var didFireThresholdHaptic = false

    public init(
        hint: ReaderSwipeGestureHintState? = nil,
        didFireThresholdHaptic: Bool = false
    ) {
        self.hint = hint
        self.didFireThresholdHaptic = didFireThresholdHaptic
    }

    /// 更新顶部提示状态：新手势开始（nil -> non-nil）时重置触觉标记；
    /// 收到 nil 时保留 `didFireThresholdHaptic`，等待异步动作分发结算时消费。
    public mutating func updateHint(_ state: ReaderSwipeGestureHintState?) {
        if hint == nil && state != nil {
            didFireThresholdHaptic = false
        }
        if hint != state {
            hint = state
        }
    }

    public mutating func recordThresholdHaptic() {
        didFireThresholdHaptic = true
    }

    /// 结算一次已识别动作：校验当前页面允许条件与支持集合并消费触觉标记。
    /// 拒绝 `.none`、不允许或不支持的动作（仍清理已过期的触觉标记，返回 nil）。
    public mutating func resolveExecution(
        action: ReaderSwipeGestureAction,
        isAllowed: Bool,
        supportedActions: Set<ReaderSwipeGestureAction>
    ) -> ReaderSwipeExecutionDecision? {
        let alreadyBuzzed = didFireThresholdHaptic
        didFireThresholdHaptic = false
        guard isAllowed, action != .none, supportedActions.contains(action) else {
            return nil
        }
        return ReaderSwipeExecutionDecision(
            action: action,
            shouldEmitHaptic: !alreadyBuzzed
        )
    }

    /// 工具栏展开态右滑退出的结算入口，复用同一可执行性判断与触觉消费逻辑。
    public mutating func resolveChromeRightSwipeExit(
        isAllowed: Bool,
        supportedActions: Set<ReaderSwipeGestureAction> = [.exitReader]
    ) -> ReaderSwipeExecutionDecision? {
        resolveExecution(
            action: .exitReader,
            isAllowed: isAllowed,
            supportedActions: supportedActions
        )
    }
}

/// 正文手势顶部悬浮提示胶囊（统一服务四向自定义手势、工具栏展开正文手势及默认底部上滑退出）。
struct ReaderSwipeGestureHintOverlay: View {
    let hint: ReaderSwipeGestureHintState?
    let context: ReaderSwipeActionContext
    let topInset: CGFloat
    var isDarkTheme: Bool = false
    var onThresholdHaptic: (() -> Void)? = nil

    @AppStorage(ReaderSwipeGestureConfiguration.hintEnabledStorageKey) private var isHintEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var wasArmed = false

    var body: some View {
        let activeHint = isHintEnabled ? hint : nil
        let isArmedNow = activeHint?.isArmed ?? false

        ZStack(alignment: .top) {
            if let activeHint {
                let text = activeHint.displayText(in: context)
                if !text.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: activeHint.direction.arrowSystemImage)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .rotationEffect(.degrees(activeHint.isArmed ? 180 : 0))
                            .animation(
                                reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.78),
                                value: activeHint.isArmed
                            )

                        Text(text)
                            .appChromeFont(size: 14, weight: .medium)
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 11)
                    .frame(minWidth: 184)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(isDarkTheme ? Color(white: 0.22, opacity: 0.94) : Color(white: 0.16, opacity: 0.92))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.white.opacity(isDarkTheme ? 0.14 : 0.08), lineWidth: 0.5)
                    )
                    .shadow(color: Color.black.opacity(0.22), radius: 12, x: 0, y: 4)
                    .opacity(activeHint.pillOpacity)
                    .scaleEffect(reduceMotion ? 1.0 : (0.95 + 0.05 * activeHint.progress))
                    .padding(.top, max(topInset, 12) + 10)
                    .transition(.opacity)
                    .accessibilityIdentifier("reader.swipeGesture.hintPill")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: activeHint == nil)
        .onChangeCompat(of: isArmedNow) { armed in
            if armed && !wasArmed {
                AppHaptics.light()
                onThresholdHaptic?()
            }
            wasArmed = armed
        }
    }
}

/// 工具栏展开时正文被遮罩覆盖：仅保留轻点收起与默认右滑退出阅读，不触发用户自定义四向手势。
struct TextReaderChromeSurface: View {
    var allowsRightSwipeExit: Bool = true
    let onHideChrome: () -> Void
    var onSwipeHintChange: (ReaderSwipeGestureHintState?) -> Void = { _ in }
    let onExitReader: () -> Void

    @State private var swipeTracker = ReaderSwipeGestureTracker()

    var body: some View {
        let config = ReaderSwipeGestureConfiguration.visibleChrome(allowsRightSwipeExit: allowsRightSwipeExit)

        Color.black.opacity(0.001)
            .contentShape(Rectangle())
            .onTapGesture(perform: onHideChrome)
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        let translation = CGPoint(x: value.translation.width, y: value.translation.height)
                        onSwipeHintChange(
                            swipeTracker.update(
                                translation: translation,
                                velocity: .zero,
                                configuration: config
                            )
                        )
                    }
                    .onEnded { value in
                        onSwipeHintChange(nil)
                        let translation = CGPoint(x: value.translation.width, y: value.translation.height)
                        let velocity: CGPoint
                        if #available(iOS 17.0, *) {
                            velocity = CGPoint(x: value.velocity.width, y: value.velocity.height)
                        } else {
                            velocity = .zero
                        }
                        if let (direction, action) = swipeTracker.finish(
                            translation: translation,
                            velocity: velocity,
                            configuration: config
                        ), direction == .right, action == .exitReader {
                            onExitReader()
                        }
                    }
            )
            .onChangeCompat(of: allowsRightSwipeExit) { allowed in
                if !allowed {
                    swipeTracker.reset()
                    onSwipeHintChange(nil)
                }
            }
            .onDisappear {
                swipeTracker.reset()
                onSwipeHintChange(nil)
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}
