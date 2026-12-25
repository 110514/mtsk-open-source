import SwiftUI

struct ReaderPagingPanel: View {
    @Binding var turnPageType: Int
    @Binding var pageTurnAnimationEnabled: Bool
    @Binding var followsSystemReduceMotion: Bool
    var onBack: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            if let onBack {
                ReaderDrawerHeader(title: "翻页方式", onBack: onBack)
            }

            ReaderSettingsDivider()

            HStack(spacing: 0) {
                pagingModeButton(
                    title: "平移",
                    subtitle: turnPageType == 0 ? "当前" : "左右",
                    isSelected: turnPageType == 0
                ) {
                    turnPageType = 0
                }
                ReaderSettingsVerticalDivider()
                pagingModeButton(
                    title: "仿真",
                    subtitle: turnPageType == 1 ? "当前" : "3D",
                    isSelected: turnPageType == 1
                ) {
                    turnPageType = 1
                }
                ReaderSettingsVerticalDivider()
                pagingModeButton(
                    title: "纸页",
                    subtitle: turnPageType == MTSKReadPageContainer.paperTurnPageType ? "当前" : "覆盖",
                    isSelected: turnPageType == MTSKReadPageContainer.paperTurnPageType
                ) {
                    turnPageType = MTSKReadPageContainer.paperTurnPageType
                }
                .accessibilityIdentifier("reader.turnPage.paper")
                ReaderSettingsVerticalDivider()
                pagingModeButton(
                    title: "微光",
                    subtitle: turnPageType == MTSKReadPageContainer.lightWipeTurnPageType ? "当前" : "渐隐",
                    isSelected: turnPageType == MTSKReadPageContainer.lightWipeTurnPageType
                ) {
                    turnPageType = MTSKReadPageContainer.lightWipeTurnPageType
                }
                .accessibilityIdentifier("reader.turnPage.lightWipe")
            }
            .padding(.horizontal, AppSpacing.compact)
            .padding(.vertical, AppSpacing.compact)

            ReaderSettingsDivider()

            HStack(spacing: 0) {
                pagingModeButton(
                    title: "上下",
                    subtitle: turnPageType == 2 ? "当前" : "平移",
                    isSelected: turnPageType == 2
                ) {
                    turnPageType = 2
                }
                ReaderSettingsVerticalDivider()
                pagingModeButton(
                    title: "滚动",
                    subtitle: turnPageType == 3 ? "当前" : "连续",
                    isSelected: turnPageType == 3
                ) {
                    turnPageType = 3
                }
                ReaderSettingsVerticalDivider()
                pagingModeButton(
                    title: "水波纹",
                    subtitle: turnPageType == MTSKReadPageContainer.waterRippleTurnPageType ? "当前" : "左右",
                    isSelected: turnPageType == MTSKReadPageContainer.waterRippleTurnPageType
                ) {
                    turnPageType = MTSKReadPageContainer.waterRippleTurnPageType
                }
                .accessibilityIdentifier("reader.turnPage.waterRipple")
            }
            .padding(.horizontal, AppSpacing.compact)
            .padding(.vertical, AppSpacing.compact)

            ReaderSettingsDivider()

            HStack {
                Label("轻点翻页动画", systemImage: "sparkles")
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.82))
                Spacer()
                Toggle(
                    "轻点翻页动画",
                    isOn: $pageTurnAnimationEnabled
                )
                .labelsHidden()
                .tint(.orange)
            }
            .padding(.horizontal, AppSpacing.large)
            .padding(.vertical, 10)

            ReaderSettingsDivider()

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label("跟随系统减弱动态效果", systemImage: "figure.walk.motion")
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.82))
                    Spacer()
                    Toggle(
                        "跟随系统减弱动态效果",
                        isOn: $followsSystemReduceMotion
                    )
                    .labelsHidden()
                    .tint(.orange)
                    .accessibilityIdentifier("reader.paging.followSystemReduceMotion")
                }
                Text("关闭后，即使系统开启减弱动态效果，阅读器仍播放所选翻页动画。")
                    .appChromeFont(size: 12, weight: .regular)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.46))
            }
            .padding(.horizontal, AppSpacing.large)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.wellFill)
                .frame(height: 1)
        }
    }

    private func pagingModeButton(
        title: String,
        subtitle: String,
        isSelected: Bool,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: AppSpacing.xSmall) {
                Text(title)
                    .appChromeFont(size: 18, weight: isSelected ? .semibold : .regular)
                Text(subtitle)
                    .appChromeFont(size: 11, weight: .regular)
                    .opacity(0.7)
            }
            .foregroundStyle(isSelected ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.58))
            .frame(maxWidth: .infinity, minHeight: 48)
            .background {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(ReaderSettingsStyle.accent.opacity(isSelected ? 0.10 : 0))
            }
            .opacity(isEnabled ? 1 : 0.35)
        }
        .buttonStyle(ReaderToolbarButtonStyle())
        .disabled(!isEnabled)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
