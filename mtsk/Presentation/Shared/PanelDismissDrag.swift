import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 覆盖层面板（目录等）的原生感下拉关闭。
///
/// 为什么不用 `.sheet`：阅读页的目录由 `activePanel` / `renderedPanel` 双状态机驱动的覆盖层，
/// 换成 sheet 会与这套状态机抢生命周期（关闭时内容先淡出，导致一块空白往下滑；延迟卸载的
/// `panelTransitionID` 清理会把随后打开的其他面板置空），且 sheet 是独立呈现层级，
/// 拿不到阅读器注入的 `container` 与主题色。
///
/// 这里只在「关闭」这一层模拟系统 sheet 的下拉手势：
/// - 手指跟随移动，越过位移阈值或向下快速甩动即关闭，否则回弹；
/// - 手势被系统取消／失败（来电、通知中心下拉、多任务切换）一律回弹，不按松手判定；
/// - 内容未滚到顶部时不下手，纵向手势仍归列表；
/// - 横向优先的拖动直接放弃，交给段切换与系统返回手势。
struct PanelDismissDrag: ViewModifier {
    /// 覆盖层当前是否可见；不可见时不参与手势仲裁。
    let isActive: Bool
    let onDismiss: () -> Void

    @State private var dragOffset: CGFloat = 0
    @State private var isDragging = false

    /// 超过该位移松手即关闭。
    private static let dismissDistance: CGFloat = 96
    /// 按松手时的预测位置判断，快速掠过也能关掉。
    private static let dismissPredictedDistance: CGFloat = 180
    /// 向下位移超过该值才接管手势，避免顶部轻微抖动吃掉点击。
    private static let startSlop: CGFloat = 12

    /// 松手后是否关闭：位移、预测位置或下甩速度任一越过阈值即关闭。
    ///
    /// 手势被系统取消／失败时 `completed` 为 false，位移停在取消前的位置，
    /// 这种情况必须直接回弹，不能走这里的判定。
    static func shouldDismiss(translation: CGSize,
                              predicted: CGSize,
                              velocity: CGPoint,
                              completed: Bool) -> Bool {
        guard completed else { return false }
        return translation.height > dismissDistance
            || predicted.height > dismissPredictedDistance
            || velocity.y > 900
    }

    func body(content: Content) -> some View {
        content
            .offset(y: dragOffset)
            .background {
                PanelDismissProbe(
                    isActive: isActive,
                    onChanged: handleChanged,
                    onEnded: handleEnded
                )
                .allowsHitTesting(false)
            }
            .onDisappear { dragOffset = 0 }
    }

    private func handleChanged(translation: CGSize, velocity: CGPoint) {
        guard isActive else { return }
        let dy = translation.height
        let dx = translation.width
        // 横向优先：这是段切换或系统返回手势，不下手。
        guard dy > 0, dy > abs(dx) * 1.2 else {
            if isDragging {
                isDragging = false
                withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.9)) { dragOffset = 0 }
            }
            return
        }
        guard isDragging || dy > Self.startSlop else { return }
        if !isDragging {
            isDragging = true
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        }
        // 越往下拖越沉，避免无限拉长。
        dragOffset = dy > Self.dismissDistance
            ? Self.dismissDistance + (dy - Self.dismissDistance) * 0.35
            : dy
    }

    private func handleEnded(translation: CGSize, predicted: CGSize, velocity: CGPoint, completed: Bool) {
        guard isActive, isDragging else { return }
        isDragging = false
        // 只有用户真正松手（.ended）才判定关闭。手势被系统取消／失败（来电、通知中心下拉、
        // 多任务切换）时位移停在取消前的位置，若一并走阈值判定会把面板误收起。
        let shouldDismiss = Self.shouldDismiss(
            translation: translation, predicted: predicted, velocity: velocity, completed: completed)
        if shouldDismiss {
            withAnimation(.easeIn(duration: 0.18)) { dragOffset = 0 }
            onDismiss()
        } else {
            withAnimation(.interactiveSpring(response: 0.3, dampingFraction: 0.86)) { dragOffset = 0 }
        }
    }
}

extension View {
    /// 给覆盖层加上下拉关闭。`isActive` 为 false 时手势完全让出。
    func panelDismissDrag(isActive: Bool, onDismiss: @escaping () -> Void) -> some View {
        modifier(PanelDismissDrag(isActive: isActive, onDismiss: onDismiss))
    }
}

#if canImport(UIKit)
/// 用 UIKit 手势而非 SwiftUI `DragGesture`：需要与内容的 `UIScrollView` 同时识别并读实时速度。
/// 探针本身零尺寸、不接触摸；识别器挂在最近的祖先视图上。
private struct PanelDismissProbe: UIViewRepresentable {
    let isActive: Bool
    let onChanged: (CGSize, CGPoint) -> Void
    let onEnded: (CGSize, CGSize, CGPoint, Bool) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.backgroundColor = .clear
        view.isActive = isActive
        view.onChanged = onChanged
        view.onEnded = onEnded
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.isActive = isActive
        view.onChanged = onChanged
        view.onEnded = onEnded
        view.attachIfNeeded()
    }

    static func dismantleUIView(_ view: ProbeView, coordinator: ()) {
        view.detach()
    }

    final class ProbeView: UIView, UIGestureRecognizerDelegate {
        var isActive = true
        var onChanged: ((CGSize, CGPoint) -> Void)?
        var onEnded: ((CGSize, CGSize, CGPoint, Bool) -> Void)?
        private var pan: UIPanGestureRecognizer?
        private weak var attachedTo: UIView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { detach() } else { attachIfNeeded() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attachIfNeeded()
        }

        /// 找承载视图下最「高」的 UIScrollView（目录的章节/书签/笔记列表）。
        /// 取高度最大的那个即可：目录列表铺满剩余高度，而段切换的横向容器高度更小或同高但排在更外层，
        /// 且我们只关心它的 `contentOffset.y`，取错到外层滚动容器也不会误判（外层通常没有纵向滚动）。
        private func contentScrollView(under host: UIView) -> UIScrollView? {
            var stack: [UIView] = [host]
            var best: (scroll: UIScrollView, height: CGFloat)?
            while let node = stack.popLast() {
                if let scroll = node as? UIScrollView {
                    let height = scroll.bounds.height
                    if height > 0, best == nil || height > best!.height {
                        best = (scroll, height)
                    }
                }
                stack.append(contentsOf: node.subviews)
            }
            return best?.scroll
        }

        private func isContentAtTop(_ host: UIView) -> Bool {
            guard let scroll = contentScrollView(under: host) else { return true }
            return scroll.contentOffset.y <= -scroll.adjustedContentInset.top + 2
        }

        /// 识别器必须挂在能覆盖整块面板的视图上。`.background` 的承载层可能被 SwiftUI 压成零尺寸，
        /// 所以向上找到第一个有实际尺寸且宽度接近窗口的宿主（即面板根视图）。
        private func gestureHost(from probe: UIView) -> UIView? {
            let windowWidth = probe.window?.bounds.width ?? 0
            var current: UIView? = probe.superview
            var fallback: UIView?
            while let node = current {
                let bounds = node.bounds
                if bounds.width > 1, bounds.height > 1 {
                    if fallback == nil { fallback = node }
                    if windowWidth > 1 {
                        if bounds.width >= windowWidth - 1, bounds.height >= windowWidth * 0.5 {
                            return node
                        }
                    } else {
                        return node
                    }
                }
                current = node.superview
            }
            return fallback
        }

        func attachIfNeeded() {
            guard let host = gestureHost(from: self) else { return }
            if let attachedTo, attachedTo === host, pan != nil {
                pan?.isEnabled = isActive
                return
            }
            detach()
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            pan.cancelsTouchesInView = false
            pan.isEnabled = isActive
            host.addGestureRecognizer(pan)
            self.pan = pan
            self.attachedTo = host
        }

        func detach() {
            if let pan { pan.view?.removeGestureRecognizer(pan) }
            pan = nil
            attachedTo = nil
        }

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let host = gesture.view else { return }
            switch gesture.state {
            case .began, .changed:
                let translation = gesture.translation(in: host)
                onChanged?(CGSize(width: translation.x, height: translation.y), gesture.velocity(in: host))
            case .ended, .cancelled, .failed:
                let translation = gesture.translation(in: host)
                let velocity = gesture.velocity(in: host)
                let projected = translation.y + velocity.y * 0.2
                onEnded?(
                    CGSize(width: translation.x, height: translation.y),
                    CGSize(width: 0, height: projected),
                    velocity,
                    gesture.state == .ended
                )
            default:
                break
            }
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isActive,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let host = pan.view else { return false }
            let velocity = pan.velocity(in: host)
            let translation = pan.translation(in: host)
            // 只认「内容在顶部 + 纵向优先的向下拖动」；其余让给内容滚动或段切换。
            guard isContentAtTop(host) else { return false }
            return velocity.y > 0
                && translation.y >= 0
                && abs(velocity.y) > abs(velocity.x) * 1.2
        }

        /// 与内容滚动识别器同时识别：内容在顶部时下拉归关闭手势，滚动交给列表自身处理。
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other.view is UIScrollView
        }
    }
}
#endif
