import SwiftUI

// 发现页书源操作栏的纯外观布局与标签组件。
// 所有 Button、触感反馈、无障碍标签与测试标识由 DiscoverView 的共享触发器维护。

// MARK: - 标准（classic / ink / yelan）

struct DiscoverStandardSourceActionBar<Controls: View, Settings: View>: View {
    let accent: Color
    var showsDivider: Bool = true
    private let controls: Controls
    private let settings: Settings

    init(
        accent: Color,
        showsDivider: Bool = true,
        @ViewBuilder controls: () -> Controls,
        @ViewBuilder settings: () -> Settings
    ) {
        self.accent = accent
        self.showsDivider = showsDivider
        self.controls = controls()
        self.settings = settings()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: AppSpacing.small) {
                controls
                Spacer(minLength: 0)
                settings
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

struct DiscoverStandardSettingsLabel: View {
    var body: some View {
        Image(systemName: "gearshape")
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

// MARK: - 灯下（dengxia）

struct DiscoverDengxiaSourceRow<SourceTitle: View, Login: View, Settings: View, Controls: View>: View {
    private let sourceTitle: SourceTitle
    private let login: Login
    private let settings: Settings
    private let controls: Controls

    init(
        @ViewBuilder sourceTitle: () -> SourceTitle,
        @ViewBuilder login: () -> Login,
        @ViewBuilder settings: () -> Settings,
        @ViewBuilder controls: () -> Controls
    ) {
        self.sourceTitle = sourceTitle()
        self.login = login()
        self.settings = settings()
        self.controls = controls()
    }

    var body: some View {
        HStack(spacing: 8) {
            sourceTitle
            Spacer(minLength: 0)
            login
            settings
            controls
        }
        .foregroundStyle(InkPaper.ink)
        .padding(.leading, 24)
        .padding(.trailing, 14)
        .padding(.top, 2)
    }
}

struct DiscoverDengxiaSourceTitleLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .dengxiaTitle(size: 22, bold: true)
                .foregroundStyle(InkPaper.ink)
                .lineLimit(1)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

struct DiscoverDengxiaLoginCapsule<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .appFont(size: 14, weight: .medium)
            .foregroundStyle(InkPaper.ink)
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(Capsule().fill(InkPaper.surface.opacity(0.75)))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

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

struct DiscoverDengxiaSettingsLabel: View {
    var body: some View {
        Image(systemName: "gearshape")
            .font(.system(size: 15, weight: .regular))
            .foregroundStyle(InkPaper.ink)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

/// 新界面（悬浮导航栏）里的灯下操作行：书源名、登录与书源设置（齿轮）已经在滚动顶栏的同一行里，
/// 这里只摆筛选入口，避免书源名 / 登录 / 设置出现两次。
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

struct DiscoverCollectionTrailingActions<Settings: View, Controls: View>: View {
    private let settings: Settings
    private let controls: Controls

    init(
        @ViewBuilder settings: () -> Settings,
        @ViewBuilder controls: () -> Controls
    ) {
        self.settings = settings()
        self.controls = controls()
    }

    var body: some View {
        HStack(spacing: 4) {
            settings
            controls
        }
    }
}
