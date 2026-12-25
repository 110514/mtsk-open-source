import SwiftUI

// 发现页书源操作栏的纯外观布局与标签组件。
// 所有 Button、触感反馈、无障碍标签与测试标识由 DiscoverView 的共享触发器维护。

// MARK: - 标准（classic / ink / yelan）

struct DiscoverStandardSourceActionBar<Controls: View>: View {
    let accent: Color
    var showsDivider: Bool = true
    private let controls: Controls

    init(
        accent: Color,
        showsDivider: Bool = true,
        @ViewBuilder controls: () -> Controls
    ) {
        self.accent = accent
        self.showsDivider = showsDivider
        self.controls = controls()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: AppSpacing.small) {
                controls
                Spacer(minLength: 0)
            }
            .appFont(size: 14, weight: .medium)
            .foregroundStyle(accent)
            .padding(.horizontal, AppSpacing.standard)
            if showsDivider {
                Divider().inkHairlineIfRefined()
            }
        }
    }
}

struct DiscoverStandardControlsLabel: View {
    let summary: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "slider.horizontal.3")
            Text(summary).lineLimit(1)
        }
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
}

// MARK: - 灯下（dengxia）

struct DiscoverDengxiaControlsLabel: View {
    let activeSummary: String?

    var body: some View {
        HStack(spacing: 6) {
            if let activeSummary {
                Text(activeSummary)
                    .appFont(size: 12.5, weight: .medium)
                    .foregroundStyle(InkPaper.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(InkPaper.ink)
                .frame(width: 34, height: 34)
                .background(Circle().fill(InkPaper.surface.opacity(0.6)))
                .frame(width: activeSummary == nil ? 44 : 34, height: 44)
        }
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// 书源筛选行（灯下主题，未并入精选/分类标签行时展示）。
struct DiscoverDengxiaTrailingActions<Controls: View>: View {
    private let controls: Controls

    init(@ViewBuilder controls: () -> Controls) {
        self.controls = controls()
    }

    var body: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            controls
        }
        .foregroundStyle(InkPaper.ink)
        .padding(.leading, 24)
        .padding(.trailing, 14)
        .padding(.top, 2)
    }
}

struct DiscoverCollectionTrailingActions<Controls: View>: View {
    private let controls: Controls

    init(@ViewBuilder controls: () -> Controls) {
        self.controls = controls()
    }

    var body: some View {
        HStack(spacing: 4) {
            controls
        }
    }
}
