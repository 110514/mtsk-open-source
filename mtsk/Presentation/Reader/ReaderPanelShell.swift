import SwiftUI

/// 在线与本地阅读器共用的底部面板外壳：标题栏 + 滚动内容区 + 高度预算 + 进出场滑移。
///
/// 高度走 `ReaderPanelLayoutPolicy`：内容区按理想高度截断，装不下时内部滚动，
/// 标题栏（44pt）永远留位且不被内容盖住。面板打开期间整块外壳留在视图树里，
/// 靠偏移滑出而不是直接摘除，保证退出过渡有对象可演。
struct ReaderPanelShell<Content: View>: View {
    let title: String
    var backTitle: String? = nil
    var onBack: (() -> Void)? = nil
    let onClose: () -> Void
    var trailingAccessory: AnyView? = nil
    /// 内容区理想高度（不含 44pt 标题栏）。
    let idealContentHeight: CGFloat
    /// 为 true 时按实际内容高度分配面板高度（阅读设置用），刚好露出底部最后一项，不留大片空白。
    var fitsContentHeight: Bool = false
    let isVisible: Bool
    let reduceMotion: Bool
    var horizontalInsets: EdgeInsets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
    var safeBottomInset: CGFloat = 0
    /// 底部主工具栏高度：面板需要停在工具栏上方时传它，贴屏幕底部时传 0。
    var toolbarHeight: CGFloat = 0
    /// 卡片底边再上抬的距离。
    var bottomOffset: CGFloat = 0
    var cardAccessibilityIdentifier: String? = nil
    var contentAccessibilityIdentifier: String? = "reader.panel.content"
    @ViewBuilder let content: () -> Content

    @State private var dragOffset: CGFloat = 0
    @State private var measuredContentHeight: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            let resolvedIdeal = fitsContentHeight && measuredContentHeight > 0
                ? measuredContentHeight
                : idealContentHeight
            let allocation = ReaderPanelLayoutPolicy.allocate(
                idealContentHeight: resolvedIdeal,
                containerHeight: proxy.size.height,
                safeBottom: safeBottomInset,
                toolbarHeight: toolbarHeight,
                chromeReserve: AppControlMetrics.minimumTouchTarget
            )
            movingPanel(height: allocation.outerHeight) {
                VStack(spacing: 0) {
                    ReaderToolbarPanelHeader(
                        title: title,
                        backTitle: backTitle,
                        onBack: onBack,
                        trailingAccessory: trailingAccessory,
                        onClose: onClose
                    )
                    .appReadableWidth()
                    .contentShape(Rectangle())
                    .simultaneousGesture(panelDismissGesture)
                    ScrollView(.vertical, showsIndicators: true) {
                        content()
                            .appReadableWidth()
                            .background(
                                GeometryReader { contentProxy in
                                    Color.clear.preference(
                                        key: ReaderPanelContentHeightKey.self,
                                        value: contentProxy.size.height
                                    )
                                }
                            )
                    }
                    .frame(height: allocation.contentHeight, alignment: .top)
                    .clipped()
                    .optionalAccessibilityIdentifier(contentAccessibilityIdentifier)
                }
                .padding(.bottom, ReaderPanelMotion.seamOverlap)
                .modifier(InkPanelCardShell())
                .offset(y: dragOffset)
                .optionalAccessibilityIdentifier(cardAccessibilityIdentifier)
                .padding(.leading, horizontalInsets.leading)
                .padding(.trailing, horizontalInsets.trailing)
                .padding(.bottom, bottomOffset)
            }
            .clipped()
        }
        .ignoresSafeArea(edges: .bottom)
        .onPreferenceChange(ReaderPanelContentHeightKey.self) { height in
            guard fitsContentHeight, height > 0, abs(height - measuredContentHeight) > 0.5 else { return }
            measuredContentHeight = height
        }
        .transition(reduceMotion ? .opacity : .offset(y: idealContentHeight + AppControlMetrics.minimumTouchTarget + bottomOffset + safeBottomInset + 32))
    }

    private var panelDismissGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                guard isVisible else { return }
                let downward = max(0, value.translation.height)
                dragOffset = downward
            }
            .onEnded { value in
                guard isVisible else {
                    dragOffset = 0
                    return
                }
                let shouldDismiss = value.translation.height > 72
                    || value.predictedEndTranslation.height > 160
                if shouldDismiss {
                    AppHaptics.light()
                    dragOffset = 0
                    onClose()
                } else {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82)) {
                        dragOffset = 0
                    }
                }
            }
    }

    private func movingPanel<PanelContent: View>(height: CGFloat, @ViewBuilder content: () -> PanelContent) -> some View {
        content()
            .frame(height: height, alignment: .top)
            .offset(y: isVisible || reduceMotion ? 0 : height + safeBottomInset)
            .opacity(reduceMotion && !isVisible ? 0 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(isVisible)
            .accessibilityHidden(!isVisible)
    }
}

private struct ReaderPanelContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
