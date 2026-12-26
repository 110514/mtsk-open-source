import SwiftUI
import UIKit

/// One canvas contract for slicing, drawing and adjacent-chapter caches.
/// Vertical widget offsets (`titleTop`, `bottom`) are relative to the safe-area
/// baseline (0 = default safe position; positive moves inward, negative enters
/// safe area down to physical edge 0). Body margins add space beyond protected insets.
struct ReaderViewportLayout: Equatable {
    static let columnSpacing: CGFloat = 20
    static let footerHeight: CGFloat = 18
    static let titleTopSafeSpacing: CGFloat = 8
    static let footerBottomSafeSpacing: CGFloat = 4
    let body: CGRect
    let title: CGRect
    let footer: CGRect
    let isDoubleColumn: Bool
    let maxTitleUpwardShift: CGFloat
    let chapterHeadingBaselineY: CGFloat
    let titleSpacingReferenceHeight: CGFloat

    var chapterHeadingAnchorOffset: CGFloat {
        chapterHeadingBaselineY - body.minY
    }

    /// Layout equality that ignores floating-point noise. The safe-area insets are derived by
    /// converting window coordinates, which yields values like 39.99999999999994 vs 40.0 and
    /// 348.0000000000001 vs 348.0 for the very same layout. An exact `!=` treated that as a new
    /// viewport and repaginated the whole chapter, flipping back and forth on every page turn.
    func isApproximatelyEqual(to other: ReaderViewportLayout, tolerance: CGFloat = 0.01) -> Bool {
        func close(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
                && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
        }
        return isDoubleColumn == other.isDoubleColumn
            && abs(maxTitleUpwardShift - other.maxTitleUpwardShift) <= tolerance
            && abs(chapterHeadingBaselineY - other.chapterHeadingBaselineY) <= tolerance
            && abs(titleSpacingReferenceHeight - other.titleSpacingReferenceHeight) <= tolerance
            && close(body, other.body) && close(title, other.title) && close(footer, other.footer)
    }

    var columnSize: CGSize {
        CGSize(width: isDoubleColumn ? (body.width - Self.columnSpacing) / 2 : body.width, height: body.height)
    }

    /// 默认安全基准位置（安全区 > 0 时留出基础间距，安全区为 0 时基准为 0）。
    private static func verticalWidgetBaseline(safeArea: CGFloat, spacing: CGFloat) -> CGFloat {
        let safe = safeArea.isFinite ? max(0, safeArea) : 0
        return safe > 0 ? safe + spacing : 0
    }

    static func titleTopBaseline(safeAreaTop: CGFloat) -> CGFloat {
        verticalWidgetBaseline(safeArea: safeAreaTop, spacing: titleTopSafeSpacing)
    }

    static func chapterHeadingTopBaseline(safeAreaTop: CGFloat) -> CGFloat {
        let safe = safeAreaTop.isFinite ? max(0, safeAreaTop) : 0
        return safe + titleTopSafeSpacing
    }

    static func footerBottomBaseline(safeAreaBottom: CGFloat) -> CGFloat {
        verticalWidgetBaseline(safeArea: safeAreaBottom, spacing: footerBottomSafeSpacing)
    }

    /// 相对安全基准位置的纵向偏移 -> 实际距屏幕边缘的物理距离（最小贴齐屏幕边缘 0）。
    private static func resolvedVerticalWidgetInset(_ offset: CGFloat, safeArea: CGFloat, spacing: CGFloat) -> CGFloat {
        let baseline = verticalWidgetBaseline(safeArea: safeArea, spacing: spacing)
        guard offset.isFinite else { return baseline }
        return max(0, baseline + offset)
    }

    static func resolvedTitleTop(_ value: CGFloat, safeAreaTop: CGFloat) -> CGFloat {
        resolvedVerticalWidgetInset(value, safeArea: safeAreaTop, spacing: titleTopSafeSpacing)
    }

    static func resolvedFooterBottom(_ value: CGFloat, safeAreaBottom: CGFloat) -> CGFloat {
        resolvedVerticalWidgetInset(value, safeArea: safeAreaBottom, spacing: footerBottomSafeSpacing)
    }

    /// 根据当前实际安全区动态计算页眉上边距的有效调节区间（消除负数超出物理边缘 0 的无效区间）。
    static func effectiveTitleTopRange(safeAreaTop: CGFloat) -> ClosedRange<Double> {
        let baseline = titleTopBaseline(safeAreaTop: safeAreaTop)
        let lower = max(ReaderTypographyLimits.widgetTitleTop.lowerBound, -Double(baseline.rounded()))
        let upper = max(lower, ReaderTypographyLimits.widgetTitleTop.upperBound)
        return lower...upper
    }

    /// 根据当前实际安全区动态计算页脚下边距的有效调节区间（消除负数超出物理边缘 0 的无效区间）。
    static func effectiveFooterBottomRange(safeAreaBottom: CGFloat) -> ClosedRange<Double> {
        let baseline = footerBottomBaseline(safeAreaBottom: safeAreaBottom)
        let lower = max(ReaderTypographyLimits.widgetBottom.lowerBound, -Double(baseline.rounded()))
        let upper = max(lower, ReaderTypographyLimits.widgetBottom.upperBound)
        return lower...upper
    }

    /// 根据当前安全区与可见页眉/页脚保护高度，动态计算正文上/下边距的有效调节区间
    /// （允许负值向页眉/页脚或屏幕边缘收紧，下限不超过物理边缘 0，消除无效负值区间）。
    static func effectiveBodyMarginRanges(
        for layout: ReaderLayoutPreferences,
        viewportSize: CGSize,
        safeAreaInsets: UIEdgeInsets,
        allowsDoubleColumn: Bool = false,
        isScroll: Bool = false
    ) -> (top: ClosedRange<Double>, bottom: ClosedRange<Double>) {
        let resolvedSize = CGSize(
            width: viewportSize.width.isFinite && viewportSize.width > 0 ? viewportSize.width : 390,
            height: viewportSize.height.isFinite && viewportSize.height > 0 ? viewportSize.height : 844
        )
        let reference = make(
            for: layout,
            bounds: CGRect(origin: .zero, size: resolvedSize),
            safeAreaInsets: safeAreaInsets,
            allowsDoubleColumn: allowsDoubleColumn,
            isScroll: isScroll
        )
        let protected = protectedInsets(
            safeAreaInsets: safeAreaInsets,
            widgetInsets: layout.widgetInsets,
            visibility: layout.pageInfoVisibility,
            isScroll: isScroll,
            availableFooterWidth: reference.footer.width
        )
        let topLower = max(ReaderTypographyLimits.topMargin.lowerBound, -Double(protected.top.rounded()))
        let bottomLower = max(ReaderTypographyLimits.bottomMargin.lowerBound, -Double(protected.bottom.rounded()))
        return (
            top: topLower...max(topLower, ReaderTypographyLimits.topMargin.upperBound),
            bottom: bottomLower...max(bottomLower, ReaderTypographyLimits.bottomMargin.upperBound)
        )
    }

    static func effectiveTitleTopSpacingRanges(
        for reference: ReaderViewportLayout,
        isScroll: Bool = false
    ) -> (step: ClosedRange<Double>, input: ClosedRange<Double>) {
        let rawLower = isScroll
            ? 0.0
            : max(ReaderTypographyLimits.titleTopSpacingInput.lowerBound, -Double(reference.maxTitleUpwardShift.rounded(.down)))
        let lower = abs(rawLower) < 1e-6 ? 0.0 : rawLower
        let stepUpper = max(lower, ReaderTypographyLimits.titleSpacingSlider.upperBound)
        let inputUpper = max(lower, ReaderTypographyLimits.titleTopSpacingInput.upperBound)
        return (step: lower...stepUpper, input: lower...inputUpper)
    }

    static func effectiveTitleTopSpacingRanges(
        for layout: ReaderLayoutPreferences,
        viewportSize: CGSize,
        safeAreaInsets: UIEdgeInsets,
        allowsDoubleColumn: Bool = false,
        isScroll: Bool = false
    ) -> (step: ClosedRange<Double>, input: ClosedRange<Double>) {
        let resolvedSize = CGSize(
            width: viewportSize.width.isFinite && viewportSize.width > 0 ? viewportSize.width : 390,
            height: viewportSize.height.isFinite && viewportSize.height > 0 ? viewportSize.height : 844
        )
        let reference = make(
            for: layout,
            bounds: CGRect(origin: .zero, size: resolvedSize),
            safeAreaInsets: safeAreaInsets,
            allowsDoubleColumn: allowsDoubleColumn,
            isScroll: isScroll
        )
        return effectiveTitleTopSpacingRanges(for: reference, isScroll: isScroll)
    }

    /// 旧版绝对坐标换算为新版相对安全基准偏移：
    /// 负数保持原值，非负数按旧版实际显示位置换算 `max(0, oldValue - baseline)`。
    static func migratedLegacyVerticalOffset(_ oldValue: Double, baseline: CGFloat) -> Double {
        guard oldValue.isFinite else { return 0 }
        if oldValue < 0 {
            return oldValue.rounded()
        }
        return max(0, oldValue - Double(baseline)).rounded()
    }

    static func migratedLegacyWidgetTitleTop(_ oldValue: Double, safeAreaTop: CGFloat) -> Double {
        ReaderTypographyLimits.clampedWidgetOffsetInteger(
            migratedLegacyVerticalOffset(oldValue, baseline: titleTopBaseline(safeAreaTop: safeAreaTop)),
            to: ReaderTypographyLimits.widgetTitleTop
        )
    }

    static func migratedLegacyWidgetBottom(_ oldValue: Double, safeAreaBottom: CGFloat) -> Double {
        ReaderTypographyLimits.clampedWidgetOffsetInteger(
            migratedLegacyVerticalOffset(oldValue, baseline: footerBottomBaseline(safeAreaBottom: safeAreaBottom)),
            to: ReaderTypographyLimits.widgetBottom
        )
    }

    /// 读取当前活跃窗口的实际安全区（不硬编码任何机型）；若窗口尚未挂载则返回 nil。
    static func currentWindowSafeAreaInsetsIfAvailable() -> UIEdgeInsets? {
        @MainActor
        func resolveOnMain() -> UIEdgeInsets? {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let activeScene = scenes.first(where: { $0.activationState == .foregroundActive })
                ?? scenes.first(where: { $0.activationState == .foregroundInactive })
                ?? scenes.first
            let keyWindow = activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first
            guard let keyWindow, keyWindow.bounds.width > 0, keyWindow.bounds.height > 0 else {
                return nil
            }
            return keyWindow.safeAreaInsets
        }
        if Thread.isMainThread {
            return MainActor.assumeIsolated(resolveOnMain)
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated(resolveOnMain)
        }
    }

    static func currentWindowSafeAreaInsets() -> UIEdgeInsets {
        currentWindowSafeAreaInsetsIfAvailable() ?? .zero
    }

    static func mergedSafeAreaInsets(
        _ viewportInsets: EdgeInsets,
        windowInsets: UIEdgeInsets = currentWindowSafeAreaInsets()
    ) -> UIEdgeInsets {
        UIEdgeInsets(
            top: max(viewportInsets.top, windowInsets.top),
            left: max(viewportInsets.leading, windowInsets.left),
            bottom: max(viewportInsets.bottom, windowInsets.bottom),
            right: max(viewportInsets.trailing, windowInsets.right)
        )
    }

    static func currentWindowVerticalSafeAreaIfAvailable() -> BackupVerticalSafeArea? {
        currentWindowSafeAreaInsetsIfAvailable().map {
            BackupVerticalSafeArea(top: $0.top, bottom: $0.bottom)
        }
    }

    static func currentWindowVerticalSafeArea() -> BackupVerticalSafeArea {
        let insets = currentWindowSafeAreaInsets()
        return BackupVerticalSafeArea(top: insets.top, bottom: insets.bottom)
    }

    /// SwiftUI footers sit inside the safe area; UIKit uses absolute positions.
    static func footerSafeAreaPadding(_ value: CGFloat, safeAreaBottom: CGFloat) -> CGFloat {
        resolvedFooterBottom(value, safeAreaBottom: safeAreaBottom) - safeAreaBottom
    }

    /// 页脚真实高度：与页眉共用 `ReaderPageBarMetrics`（按槽位实际模块与样式求解），
    /// 预留高度与 `ReaderPageBarLayoutSolver` 实际绘制行高一致；页脚全空时返回 0（不占位）。
    static func resolvedFooterHeight(
        for visibility: ReaderPageInfoVisibility,
        availableWidth: CGFloat
    ) -> CGFloat {
        let bars = visibility.pageInfoBars
        guard !bars.footerIsEmpty else { return 0 }
        return ReaderPageBarMetrics.height(
            leading: bars.footerLeading,
            trailing: bars.footerTrailing,
            availableWidth: availableWidth,
            fontSize: CGFloat(visibility.footerStyle.fontSize),
            fontWeight: visibility.footerStyle.fontWeight
        )
    }

    /// 页眉真实高度：与页脚一样按槽位里的实际模块与样式求解，不再只按字号行高估算。
    /// 与旧版 `headerStyle.height` 一致始终返回可用的栏高（即使页眉为空也保留矩形高度，
    /// 是否占用正文空间由 `protectedInsets` 的 `showsHeader` 决定）。
    static func resolvedHeaderHeight(
        for visibility: ReaderPageInfoVisibility,
        availableWidth: CGFloat = .greatestFiniteMagnitude
    ) -> CGFloat {
        let bars = visibility.pageInfoBars
        let barHeight = ReaderPageBarMetrics.height(
            leading: bars.headerLeading,
            trailing: bars.headerTrailing,
            availableWidth: availableWidth,
            fontSize: CGFloat(visibility.headerStyle.fontSize),
            fontWeight: visibility.headerStyle.fontWeight
        )
        return barHeight > 0 ? barHeight : visibility.headerStyle.singleLineHeight
    }

    /// Space the body always keeps clear of the status bar, home indicator and
    /// the page title/footer widgets. 上边距/下边距 are added on top of this.
    static func protectedInsets(safeAreaInsets: UIEdgeInsets, widgetInsets: ReaderPageWidgetInsets,
                                visibility: ReaderPageInfoVisibility, isScroll: Bool,
                                availableFooterWidth: CGFloat? = nil,
                                availableHeaderWidth: CGFloat? = nil) -> (top: CGFloat, bottom: CGFloat) {
        let titleTop = resolvedTitleTop(widgetInsets.titleTop, safeAreaTop: safeAreaInsets.top)
        let footerBottom = resolvedFooterBottom(widgetInsets.bottom, safeAreaBottom: safeAreaInsets.bottom)
        var top = safeAreaInsets.top + 8
        var bottom = safeAreaInsets.bottom + 8
        // 模块化页眉：任意页眉模块（含仅书名）都按真实页眉高度预留顶部空间。
        if visibility.showsHeader {
            let headerHeight = availableHeaderWidth.map {
                resolvedHeaderHeight(for: visibility, availableWidth: $0)
            } ?? resolvedHeaderHeight(for: visibility)
            top = max(top, titleTop + headerHeight + ReaderPageLayout.titleToBodySpacing + widgetInsets.titleBottom)
        }
        // Scroll mode has SwiftUI-owned widgets in the same absolute positions.
        if visibility.showsFooter {
            let dynamicFooterHeight = availableFooterWidth.map {
                resolvedFooterHeight(for: visibility, availableWidth: $0)
            } ?? resolvedFooterHeight(for: visibility, availableWidth: .greatestFiniteMagnitude)
            if dynamicFooterHeight > 0 {
                bottom = max(bottom, footerBottom + dynamicFooterHeight + 8 + widgetInsets.top)
            }
        }
        return (top, bottom)
    }

    /// Shared factory from `ReaderLayoutPreferences` so readers, live preview,
    /// and the unified typography editor (e.g. `titleTopSpacing`/`titleBottomSpacing` guard)
    /// all read the exact same `body.height` and widget rects.
    static func make(
        for layout: ReaderLayoutPreferences,
        bounds: CGRect,
        safeAreaInsets: UIEdgeInsets,
        allowsDoubleColumn: Bool = false,
        isScroll: Bool = false
    ) -> ReaderViewportLayout {
        ReaderViewportLayout(
            bounds: bounds,
            safeAreaInsets: safeAreaInsets,
            horizontalPadding: CGFloat(layout.horizontalPadding),
            topMargin: CGFloat(layout.topMargin),
            bottomMargin: CGFloat(layout.bottomMargin),
            widgetInsets: layout.widgetInsets,
            visibility: layout.pageInfoVisibility,
            allowsDoubleColumn: allowsDoubleColumn,
            fontSize: CGFloat(layout.fontSize),
            isScroll: isScroll
        )
    }

    static func availableBodyHeight(
        for layout: ReaderLayoutPreferences,
        viewportSize: CGSize,
        safeAreaInsets: UIEdgeInsets,
        allowsDoubleColumn: Bool = false,
        isScroll: Bool = false
    ) -> CGFloat {
        make(
            for: layout,
            bounds: CGRect(origin: .zero, size: viewportSize),
            safeAreaInsets: safeAreaInsets,
            allowsDoubleColumn: allowsDoubleColumn,
            isScroll: isScroll
        ).body.height
    }

    /// 相对水平安全区域的页眉/页脚左右边距：正值向内收，负值向外延伸，并在总宽不足时按比例压缩正向边距。
    static func resolvedHorizontalWidgetInsets(
        containerWidth: CGFloat,
        leading: CGFloat,
        trailing: CGFloat
    ) -> (leading: CGFloat, trailing: CGFloat) {
        let minimumWidgetWidth = min(max(0, containerWidth), max(80, min(120, containerWidth * 0.5)))
        var l = leading.isFinite ? leading : 0
        var r = trailing.isFinite ? trailing : 0
        let width = containerWidth - l - r
        if width < minimumWidgetWidth {
            let overflow = minimumWidgetWidth - width
            let positiveSum = max(0, l) + max(0, r)
            if positiveSum > 0 {
                let scale = max(0, positiveSum - overflow) / positiveSum
                if l > 0 { l *= scale }
                if r > 0 { r *= scale }
            }
        }
        return (l, r)
    }

    static func resolvedFooterWidth(containerWidth: CGFloat, widgetInsets: ReaderPageWidgetInsets) -> CGFloat {
        let (widgetLeft, widgetRight) = resolvedHorizontalWidgetInsets(
            containerWidth: containerWidth,
            leading: widgetInsets.left,
            trailing: widgetInsets.right
        )
        return max(0, containerWidth - widgetLeft - widgetRight)
    }

    init(bounds: CGRect, safeAreaInsets: UIEdgeInsets, horizontalPadding: CGFloat,
         topMargin: CGFloat, bottomMargin: CGFloat, widgetInsets: ReaderPageWidgetInsets,
         visibility: ReaderPageInfoVisibility, allowsDoubleColumn: Bool, fontSize: CGFloat,
         isScroll: Bool = false) {
        let safe = bounds.inset(by: safeAreaInsets)
        // Narrow windows retain a usable canvas even with a wide-screen preset.
        // 大字号（最高 52）加大边距时，正文列至少容纳 3 个字，避免一行放不下一个字导致分页空转。
        let minimumBodyWidth = max(60, fontSize * 3)
        let horizontal = min(max(horizontalPadding, 0), max(0, (safe.width - minimumBodyWidth) / 2))
        let titleTop = Self.resolvedTitleTop(widgetInsets.titleTop, safeAreaTop: safeAreaInsets.top)
        let footerBottom = Self.resolvedFooterBottom(widgetInsets.bottom, safeAreaBottom: safeAreaInsets.bottom)

        let (widgetLeft, widgetRight) = Self.resolvedHorizontalWidgetInsets(
            containerWidth: bounds.width,
            leading: widgetInsets.left,
            trailing: widgetInsets.right
        )
        let footerWidth = max(0, bounds.width - widgetLeft - widgetRight)

        let (titleLeft, titleRight) = Self.resolvedHorizontalWidgetInsets(
            containerWidth: bounds.width,
            leading: widgetInsets.titleLeft,
            trailing: widgetInsets.titleRight
        )
        let titleWidth = max(0, bounds.width - titleLeft - titleRight)

        let dynamicFooterHeight = Self.resolvedFooterHeight(for: visibility, availableWidth: footerWidth)
        let dynamicHeaderHeight = Self.resolvedHeaderHeight(for: visibility, availableWidth: titleWidth)
        title = CGRect(x: bounds.minX + titleLeft, y: bounds.minY + titleTop,
                       width: titleWidth, height: dynamicHeaderHeight)
        footer = CGRect(x: bounds.minX + widgetLeft, y: bounds.maxY - footerBottom - dynamicFooterHeight,
                        width: footerWidth, height: dynamicFooterHeight)
        // Margins are extra body whitespace after protecting the safe area and
        // visible widgets. Taking max(margin, protectedInset) made ordinary
        // values inert on notched devices until they exceeded the whole inset.
        let protected = Self.protectedInsets(safeAreaInsets: safeAreaInsets, widgetInsets: widgetInsets,
                                             visibility: visibility, isScroll: isScroll,
                                             availableFooterWidth: footerWidth,
                                             availableHeaderWidth: titleWidth)
        let protectedTop = protected.top
        let protectedBottom = protected.bottom
        let safeTopMargin = topMargin.isFinite ? topMargin : 0
        let safeBottomMargin = bottomMargin.isFinite ? bottomMargin : 0
        let baseTop = max(0, protectedTop + min(0, safeTopMargin))
        let baseBottom = max(0, protectedBottom + min(0, safeBottomMargin))
        let requestedTop = max(0, safeTopMargin)
        let requestedBottom = max(0, safeBottomMargin)
        let requestedTotal = requestedTop + requestedBottom
        // Extreme positive margins in a short landscape/split window must not erase the
        // text canvas. Keep the base top/bottom and scale the optional positive space.
        let available = max(0, bounds.height - baseTop - baseBottom - max(40, fontSize * 2))
        let marginScale = requestedTotal > 0 ? min(1, available / requestedTotal) : 1
        var top = baseTop + requestedTop * marginScale
        var bottom = baseBottom + requestedBottom * marginScale
        // Clamp both distances within the bounds; never grow the canvas past it.
        top = min(top, max(0, bounds.height))
        bottom = min(bottom, max(0, bounds.height - top))
        body = CGRect(x: safe.minX + horizontal, y: bounds.minY + top,
                      width: max(0, safe.width - horizontal * 2), height: max(0, bounds.height - top - bottom))
        let rawHeadingBaseline = bounds.minY + min(
            max(0, bounds.height),
            Self.chapterHeadingTopBaseline(safeAreaTop: safeAreaInsets.top)
        )
        // 章首页大标题原先与页眉同高；页眉可见时（如首页显示书名）改为从页眉下方开始，避免相互遮挡。
        let hasHeaderArea = visibility.showsHeader
        let resolvedHeadingBaseline = hasHeaderArea
            ? min(bounds.maxY, max(rawHeadingBaseline, title.maxY + ReaderPageLayout.titleToBodySpacing))
            : rawHeadingBaseline
        if isScroll {
            chapterHeadingBaselineY = body.minY
            maxTitleUpwardShift = 0
            titleSpacingReferenceHeight = body.height
        } else {
            chapterHeadingBaselineY = resolvedHeadingBaseline
            let upwardFloor = hasHeaderArea ? title.maxY + 4 : bounds.minY
            maxTitleUpwardShift = max(0, resolvedHeadingBaseline - upwardFloor)
            titleSpacingReferenceHeight = max(
                0,
                bounds.height - (resolvedHeadingBaseline - bounds.minY) - max(0, safeAreaInsets.bottom)
            )
        }
        // A user-enabled wide layout applies to the current window, regardless of idiom/orientation.
        let minimumColumnWidth = max(280, fontSize * 14)
        isDoubleColumn = !isScroll && allowsDoubleColumn && body.width >= minimumColumnWidth * 2 + Self.columnSpacing
    }

    /// Resolve against the view's own window, including full-bleed SwiftUI hosts.
    @MainActor static func safeAreaInsets(in view: UIView) -> UIEdgeInsets {
        let physical = windowSafeAreaInsets(in: view)
        return UIEdgeInsets(top: max(view.safeAreaInsets.top, physical.top),
                            left: max(view.safeAreaInsets.left, physical.left),
                            bottom: max(view.safeAreaInsets.bottom, physical.bottom),
                            right: max(view.safeAreaInsets.right, physical.right))
    }

    /// Full-bleed reader content protects the window's cutout/home indicator,
    /// independently of the navigation host's temporary bar compensation.
    @MainActor static func windowSafeAreaInsets(in view: UIView) -> UIEdgeInsets {
        guard let window = view.window else { return view.safeAreaInsets }
        if view.bounds.width > 0, view.bounds.height > 0,
           abs(view.bounds.width - window.bounds.width) <= 1,
           abs(view.bounds.height - window.bounds.height) <= 1 {
            return window.safeAreaInsets
        }
        let safe = view.convert(window.safeAreaLayoutGuide.layoutFrame, from: window).intersection(view.bounds)
        guard !safe.isNull else { return view.safeAreaInsets }
        return UIEdgeInsets(top: max(0, safe.minY - view.bounds.minY),
                            left: max(0, safe.minX - view.bounds.minX),
                            bottom: max(0, view.bounds.maxY - safe.maxY),
                            right: max(0, view.bounds.maxX - safe.maxX))
    }
}

/// Read geometry at the reader boundary, before its full-bleed content expands.
struct ReaderSafeAreaObserver: ViewModifier {
    @Binding var insets: EdgeInsets
    @Binding var hasMeasured: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    func body(content: Content) -> some View {
        content.background(GeometryReader { geometry in
            Color.clear
                .onAppear { update(geometry.safeAreaInsets) }
                .onChangeCompat(of: geometry.safeAreaInsets, perform: update)
                .onChangeCompat(of: scenePhase) { if $0 == .active { update(geometry.safeAreaInsets) } }
        })
    }

    private func update(_ proposed: EdgeInsets) {
        // System panels temporarily change geometry while the scene is inactive.
        // Reconcile the latest value on activation, including a legitimate zero.
        guard scenePhase == .active else { return }
        if !hasMeasured { hasMeasured = true }
        if let changed = ReaderSafeAreaInsetsPolicy.changedValue(from: insets, to: proposed, displayScale: displayScale) {
            insets = changed
        }
    }
}

extension View {
    @ViewBuilder
    func readerSafeAreaObservation(insets: Binding<EdgeInsets>, hasMeasured: Binding<Bool>, stabilizesChanges: Bool) -> some View {
        if stabilizesChanges {
            modifier(ReaderStabilizedSafeAreaObserver(insets: insets, hasMeasured: hasMeasured))
        } else {
            modifier(ReaderSafeAreaObserver(insets: insets, hasMeasured: hasMeasured))
        }
    }
}

private struct ReaderStabilizedSafeAreaObserver: ViewModifier {
    @Binding var insets: EdgeInsets
    @Binding var hasMeasured: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        content.background(GeometryReader { geometry in
            Color.clear
                .onAppear { update(geometry.safeAreaInsets) }
                .onChangeCompat(of: geometry.safeAreaInsets, perform: update)
                .onChangeCompat(of: scenePhase) { if $0 == .active { update(geometry.safeAreaInsets) } }
        })
    }

    private func update(_ proposed: EdgeInsets) {
        // System panels temporarily change geometry while the scene is inactive.
        // Reconcile the latest value on activation, including a legitimate zero.
        guard scenePhase == .active else { return }
        if !hasMeasured { hasMeasured = true }
        guard let changed = ReaderSafeAreaInsetsPolicy.changedValue(
            from: insets, to: proposed, displayScale: displayScale
        ) else { return }
        insets = changed
    }
}

enum ReaderSafeAreaInsetsPolicy {
    static func changedValue(from current: EdgeInsets, to proposed: EdgeInsets, displayScale: CGFloat) -> EdgeInsets? {
        guard normalized(current, displayScale: displayScale) != normalized(proposed, displayScale: displayScale) else {
            return nil
        }
        // Preserve measured precision for the native renderer (including page curl).
        // Pixel alignment is only the equality policy, not a geometry transform.
        return proposed
    }

    /// Layout can report tiny negative or positive residues around zero. Feeding
    /// those back into layout can oscillate forever; safe areas use physical pixels.
    static func normalized(_ insets: EdgeInsets, displayScale: CGFloat) -> EdgeInsets {
        let scale = max(displayScale, 1)
        func pixelAligned(_ value: CGFloat) -> CGFloat {
            (max(value, 0) * scale).rounded() / scale
        }
        return EdgeInsets(top: pixelAligned(insets.top), leading: pixelAligned(insets.leading),
                          bottom: pixelAligned(insets.bottom), trailing: pixelAligned(insets.trailing))
    }
}
