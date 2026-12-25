import SwiftUI

/// 在线文字、本地文字与漫画阅读器共用的 chrome（顶栏 / 底栏）显隐与返回手势策略。
/// 各阅读器只维护自己的「菜单是否可见」状态；动画曲线、滑出位移与无障碍 / 命中行为统一在这里。
enum ReaderChromePolicy {
    /// 菜单 / 工具栏与卡片面板共用的显隐动效（跟随减弱动态效果）。
    static func animation(reduceMotion: Bool) -> Animation {
        AppMotion.panel(reduceMotion: reduceMotion)
    }

    /// 漫画「阅读时侧滑返回方式」：是否允许系统边缘返回。
    /// - `.disabled`：始终不允许；
    /// - `.guarded`（工具栏显示后返回）：菜单可见时允许，菜单隐藏时不允许；
    /// - `.always`：始终允许。
    /// 面板（目录 / 设置 / 更多）打开期间或正在退出时一律不允许。
    static func allowsComicBackGesture(
        mode: ReaderPopGestureMode,
        isChromeVisible: Bool,
        isBlockedByPanel: Bool,
        isExiting: Bool
    ) -> Bool {
        guard !isBlockedByPanel, !isExiting else { return false }
        switch mode {
        case .disabled: return false
        case .guarded: return isChromeVisible
        case .always: return true
        }
    }
}

extension View {
    /// 阅读器顶 / 底栏随菜单显隐整体滑出滑入：隐藏时沿 `hiddenOffset` 移出并淡出，
    /// 同时停止命中与朗读；减弱动态效果时只淡入淡出，不做位移。
    func readerChromeBarVisibility(
        _ visible: Bool,
        hiddenOffset: CGFloat,
        reduceMotion: Bool,
        animation: Animation
    ) -> some View {
        self
            .offset(y: visible || reduceMotion ? 0 : hiddenOffset)
            .opacity(visible ? 1 : 0)
            .animation(animation, value: visible)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}
