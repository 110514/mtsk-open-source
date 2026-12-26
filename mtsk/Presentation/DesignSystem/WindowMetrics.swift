//
//  WindowMetrics.swift
//  mtsk
//
//  窗口尺寸的统一来源。屏幕尺寸不等于窗口尺寸：iPad 分屏 / 台前调度 / 折叠屏展开时
//  应用拿到的窗口可以是任意宽高比，所以布局只看窗口，不再读 `UIScreen.main`。
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct WindowMetrics: Equatable {
    /// 宽度档位。阈值取自常见设备：iPhone 竖屏 ≤ 440；iPad 1/3 分屏 ≈ 320–390；
    /// iPad 1/2 分屏 ≈ 500–680；折叠屏展开 / iPad 全屏 ≥ 700。
    enum WidthClass: Int, Comparable {
        case compact   // < 600
        case regular   // 600 ..< 900
        case wide      // ≥ 900

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    var size: CGSize

    var width: CGFloat { size.width }
    var height: CGFloat { size.height }
    var shortSide: CGFloat { min(size.width, size.height) }
    var longSide: CGFloat { max(size.width, size.height) }
    var isLandscape: Bool { size.width > size.height }

    var widthClass: WidthClass {
        switch size.width {
        case ..<600: return .compact
        case ..<900: return .regular
        default: return .wide
        }
    }

    /// 窗口的短边也有平板量级：可以放双栏 / 侧栏。iPhone 横屏短边 ≤ 440，不会命中。
    var isTabletLike: Bool { shortSide >= 600 }

    /// 阅读器横屏双栏：窗口必须是平板量级，且横向足够宽。
    var allowsReaderDoubleColumn: Bool {
        Self.allowsReaderDoubleColumn(in: size)
    }

    static func allowsReaderDoubleColumn(in size: CGSize) -> Bool {
        size.width > size.height && size.width >= 700 && min(size.width, size.height) >= 600
    }

    /// 阅读版式预设的设备分类：按窗口而不是设备型号，窗口缩小 / 折叠后随之变化。
    var readerDeviceClass: ReaderLayoutPreset.DeviceClass {
        if isTabletLike { return .pad }
        return longSide >= 812 ? .notch : .phone
    }

    static let fallback = WindowMetrics(size: CGSize(width: 390, height: 844))

    /// 当前前台场景的窗口（没有视图上下文时用，例如 ViewModel / 静态默认值）。
    @MainActor
    static var current: WindowMetrics {
        #if canImport(UIKit)
        let scene = currentScene
        if let window = currentWindow(in: scene),
           window.bounds.width > 0, window.bounds.height > 0 {
            return WindowMetrics(size: window.bounds.size)
        }
        if let bounds = scene?.coordinateSpace.bounds, bounds.width > 0, bounds.height > 0 {
            return WindowMetrics(size: bounds.size)
        }
        if UIDevice.current.userInterfaceIdiom == .pad {
            return WindowMetrics(size: CGSize(width: 834, height: 1194))
        }
        #endif
        return .fallback
    }

    /// 当前前台场景主窗口的安全区（状态栏、Home Indicator 等）；窗口尚未挂载或 bounds 为空时返回 nil。
    @MainActor
    static var currentSafeAreaInsetsIfAvailable: UIEdgeInsets? {
        #if canImport(UIKit)
        guard let window = currentWindow(in: currentScene),
              window.bounds.width > 0, window.bounds.height > 0 else { return nil }
        return window.safeAreaInsets
        #else
        return nil
        #endif
    }

    /// 当前前台场景主窗口的安全区；窗口尚未挂载时为 `.zero`。
    @MainActor
    static var currentSafeAreaInsets: UIEdgeInsets {
        currentSafeAreaInsetsIfAvailable ?? .zero
    }

    #if canImport(UIKit)
    /// 当前前台场景：优先前台活跃，其次非活跃，最后取任意场景。
    @MainActor
    private static var currentScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
    }

    @MainActor
    private static func currentWindow(in scene: UIWindowScene?) -> UIWindow? {
        scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
    }
    #endif
}

private struct WindowMetricsKey: EnvironmentKey {
    static let defaultValue = WindowMetrics.fallback
}

extension EnvironmentValues {
    var windowMetrics: WindowMetrics {
        get { self[WindowMetricsKey.self] }
        set { self[WindowMetricsKey.self] = newValue }
    }
}

private struct WindowMetricsReader: ViewModifier {
    @State private var metrics: WindowMetrics?

    func body(content: Content) -> some View {
        content
            .environment(\.windowMetrics, metrics ?? .fallback)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: WindowMetricsPreferenceKey.self, value: proxy.size)
                }
            )
            .onPreferenceChange(WindowMetricsPreferenceKey.self) { size in
                guard size.width > 0, size.height > 0 else { return }
                let next = WindowMetrics(size: size)
                if metrics != next { metrics = next }
            }
    }
}

private struct WindowMetricsPreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

extension View {
    /// 在窗口根部调用一次：下游视图通过 `@Environment(\.windowMetrics)` 读到随窗口变化的尺寸。
    func providesWindowMetrics() -> some View { modifier(WindowMetricsReader()) }
}

enum AppWideLayout {
    /// 搜索和发现共用列宽。实际排几列交给网格按容器尺寸决定。
    static func feedColumnWidth(for typeSize: DynamicTypeSize, standard: CGFloat = 380) -> CGFloat {
        if typeSize.isAccessibilitySize { return readableWidth }
        if typeSize >= .xxLarge { return 460 }
        return standard
    }

    static let feedWidth: CGFloat = 1_280
    /// 单栏正文页（详情、目录）的最大内容宽度。
    static let readableWidth: CGFloat = 720
    /// 设置类列表 / 表单页的最大宽度（iPad 设置 App 同款：窄栏居中，两侧留灰底）。
    static let listWidth: CGFloat = 760
}

extension View {
    /// 宽屏上把内容限制在可读宽度并居中；窄屏（手机）下不起作用。
    func appReadableWidth(_ maxWidth: CGFloat = AppWideLayout.readableWidth) -> some View {
        frame(maxWidth: maxWidth).frame(maxWidth: .infinity)
    }
}

extension View {
    /// 分组页统一在外层约束可读宽度。每个主题只铺一次底色，不侵入表单的滚动区域与安全区。
    @ViewBuilder
    func appSettingsSurface() -> some View {
        if AppSkinLayout.active.listSurface.isInk {
            appReadableWidth(AppWideLayout.listWidth).inkScrollBackground()
        } else {
            appReadableListWidth()
        }
    }

    /// 分组列表 / 表单页：宽屏上限制宽度并居中，两侧补上分组底色，手机上无变化。
    /// iOS 16 不叠 ignoresSafeArea 底色（见 `appCanvasBackgroundCompat`），宽度约束照旧生效。
    func appReadableListWidth(_ maxWidth: CGFloat = AppWideLayout.listWidth) -> some View {
        appReadableWidth(maxWidth)
            .appCanvasBackgroundCompat(InkPaper.groupedCanvas, legacyOnIOS15: false)
    }
}
