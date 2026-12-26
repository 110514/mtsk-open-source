//
//  ReadingStatsPage.swift
//  mtsk
//
//  个人阅读报告：支持近 7 天 / 近 30 天切换、大数字累计时长概览、
//  可交互每日时长趋势图（点按/滑动查看任意日期）以及按「方式 / 书籍」时间分配。
//

import SwiftUI

struct ReadingStatsPage: View {
    @StateObject var viewModel: ReadingStatsViewModel
    var embedsInHome: Bool = false
    var bottomSafeAreaInset: CGFloat = 0
    /// 沉浸式顶部内边距：内容顶到屏幕最上沿后，初始内容靠它让开状态栏 + 透明顶栏。0 = 旧布局。
    var topContentInset: CGFloat = 0
    /// 沉浸式标题栏：放在滚动内容最上方，随内容一起滚走（玻璃开启时由根视图传入）。
    var scrollHeader: AnyView? = nil

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var selectedDayID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var periodBinding: Binding<ReadingStatsViewModel.Period> {
        Binding(
            get: { viewModel.selectedPeriod },
            set: { newPeriod in
                guard newPeriod != viewModel.selectedPeriod else { return }
                AppHaptics.light()
                selectedDayID = nil
                Task { await viewModel.selectPeriod(newPeriod) }
            }
        )
    }

    private var distributionBinding: Binding<ReadingStatsViewModel.DistributionMode> {
        Binding(
            get: { viewModel.selectedDistribution },
            set: { newMode in
                guard newMode != viewModel.selectedDistribution else { return }
                AppHaptics.light()
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    viewModel.selectedDistribution = newMode
                }
            }
        )
    }

    /// 原生标签页铺到屏幕底，滚动内容从悬浮标签栏玻璃后面穿过；旧布局仍只忽略底部。
    private var statsIgnoredEdges: Edge.Set {
        if scrollHeader != nil { return Edge.Set([.top, .bottom]) }
        return embedsInHome ? Edge.Set.bottom : Edge.Set()
    }

    /// 灯下等透明页面透出首页山水底；其余主题沿用纸色列表底。
    private var statsSurfaceTransparent: Bool {
        scrollHeader != nil && HomeHeaderAppearanceKind.active.hasTransparentPageBackground
    }

    var body: some View {
        ScrollView {
            if let scrollHeader {
                scrollHeader
                    .padding(.top, topContentInset)
            }
            VStack(alignment: .leading, spacing: 14) {
                headerControls
                if let errorMessage = viewModel.errorMessage {
                    errorBanner(message: errorMessage)
                }
                heroOverviewSection
                dailyTrendCard
                timeDistributionCard
            }
            .padding(.horizontal, 18)
            .padding(.top, (embedsInHome ? 14 : 12) + (scrollHeader == nil ? topContentInset : 0))
            .padding(.bottom, max(24, bottomSafeAreaInset + 20))
        }
        .ignoresSafeArea(.container, edges: statsIgnoredEdges)
        .hideTopScrollEdgeWhenImmersive(topContentInset > 0)
        .modifier(ReadingStatsSurfaceModifier(transparent: statsSurfaceTransparent))
        .refreshable {
            await viewModel.load()
        }
        .modifier(ReadingStatsNavigationChrome(embedsInHome: embedsInHome))
        .task {
            await viewModel.load()
            syncDefaultSelectedDay()
        }
        .onChangeCompat(of: viewModel.dailyBars) { _ in
            syncDefaultSelectedDay()
        }
        .pageLifecycleLog("ReadingStatsPage") {
            "period=\(viewModel.displayedPeriod.dayCount) total=\(viewModel.periodTotalSeconds)"
        }
    }

    // MARK: - Top Header & Period Switcher

    @ViewBuilder
    private var headerControls: some View {
        if embedsInHome {
            // 嵌入新界面时，标题由统一的沉浸式顶栏提供，这里只留周期切换，避免重复标题/按键。
            HStack(alignment: .center, spacing: 12) {
                Spacer(minLength: 8)
                InkSegmentedControl(
                    options: ReadingStatsViewModel.Period.allCases.map { ($0, $0.title) },
                    selection: periodBinding,
                    accessibilityIdentifier: "readingStats.periodPicker"
                )
                .frame(width: 152)
            }
            .padding(.bottom, 4)
        } else {
            InkSegmentedControl(
                options: ReadingStatsViewModel.Period.allCases.map { ($0, $0.title) },
                selection: periodBinding,
                accessibilityIdentifier: "readingStats.periodPicker"
            )
            .padding(.bottom, 2)
        }
    }

    private func errorBanner(message: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(InkPaper.accent)

            Text(message)
                .appFont(size: 12.5)
                .foregroundStyle(InkPaper.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                AppHaptics.light()
                Task { await viewModel.retryLastLoad() }
            } label: {
                Text("重试")
                    .appFont(size: 12.5, weight: .semibold)
                    .foregroundStyle(InkPaper.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(InkPaper.accent.opacity(0.12))
                    )
                    .appControlTarget()
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isLoading)
            .accessibilityIdentifier("readingStats.errorRetry")

            Button {
                viewModel.dismissError()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(InkPaper.inkTertiary)
                    .appControlTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
            .accessibilityIdentifier("readingStats.errorDismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(InkPaper.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(InkPaper.accent.opacity(0.28), lineWidth: 0.75)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("readingStats.errorBanner")
    }

    // MARK: - 1. Hero Overview (Large Figure + 3 Auxiliary Metrics)

    private var heroOverviewSection: some View {
        let parts = ReadingStatsViewModel.heroDurationParts(viewModel.periodTotalSeconds)
        return VStack(alignment: .leading, spacing: 0) {
            AppAdaptivePair {
                Text(viewModel.displayedPeriod.cumulativeLabel)
                    .appFont(size: 13)
                    .foregroundStyle(InkPaper.inkSecondary)
            } second: {
                if !viewModel.dateRangeText.isEmpty {
                    Text(viewModel.dateRangeText)
                        .appFont(size: 12)
                        .monospacedDigit()
                        .foregroundStyle(InkPaper.inkSecondary)
                }
            }

            heroDurationText(parts: parts)
                .padding(.top, 4)
                .accessibilityIdentifier("readingStats.heroTotal")

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 0, alignment: .topLeading), count: typeSize >= .xxLarge ? 1 : 3),
                spacing: AppSpacing.small
            ) {
                auxiliaryMetric(
                    label: String(localized: "今日阅读"),
                    value: ReadingStatsViewModel.formattedCompactDuration(viewModel.todaySeconds),
                    showsLeadingDivider: false
                )
                auxiliaryMetric(
                    label: String(localized: "日均阅读"),
                    value: ReadingStatsViewModel.formattedCompactDuration(viewModel.dailyAverageSeconds),
                    showsLeadingDivider: true
                )
                auxiliaryMetric(
                    label: String(localized: "连续阅读"),
                    value: viewModel.streakDays > 0
                        ? String(localized: "\(viewModel.streakDays) 天")
                        : String(localized: "未开始"),
                    showsLeadingDivider: true
                )
            }
            .padding(.top, 14)
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private func heroDurationText(parts: ReadingStatsViewModel.HeroDurationParts) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if parts.hours > 0 {
                Text("\(parts.hours)")
                    .font(.system(size: 44, weight: .medium, design: .serif))
                    .monospacedDigit()
                    .foregroundStyle(InkPaper.ink)
                Text("小时")
                    .appFont(size: 14, weight: .medium)
                    .foregroundStyle(InkPaper.inkSecondary)
                    .padding(.trailing, 4)
                Text("\(parts.minutes)")
                    .font(.system(size: 44, weight: .medium, design: .serif))
                    .monospacedDigit()
                    .foregroundStyle(InkPaper.ink)
                Text("分钟")
                    .appFont(size: 14, weight: .medium)
                    .foregroundStyle(InkPaper.inkSecondary)
            } else {
                Text("\(parts.minutes)")
                    .font(.system(size: 44, weight: .medium, design: .serif))
                    .monospacedDigit()
                    .foregroundStyle(InkPaper.ink)
                Text("分钟")
                    .appFont(size: 14, weight: .medium)
                    .foregroundStyle(InkPaper.inkSecondary)
            }
        }
        .modifier(NumericTextTransitionModifier())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: viewModel.periodTotalSeconds)
    }

    private func auxiliaryMetric(label: String, value: String, showsLeadingDivider: Bool) -> some View {
        HStack(spacing: 0) {
            if showsLeadingDivider, typeSize < .xxLarge {
                Rectangle()
                    .fill(InkPaper.hairline)
                    .frame(width: 1, height: 34)
                    .padding(.trailing, AppSpacing.small)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .appFont(size: 12)
                    .foregroundStyle(InkPaper.inkSecondary)
                Text(value)
                    .appFont(size: 15, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(InkPaper.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(NumericTextTransitionModifier())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: - 2. Interactive Daily Trend Chart Card

    private var selectedBar: ReadingStatsViewModel.DayBar? {
        if let selectedDayID, let match = viewModel.dailyBars.first(where: { $0.id == selectedDayID }) {
            return match
        }
        return viewModel.dailyBars.last
    }

    private var selectedDayHeadline: String {
        guard let bar = selectedBar else { return "" }
        let dayLabel = bar.isToday
            ? String(localized: "今天")
            : ReadingStatsViewModel.shortMonthDay(bar.date)
        return "\(dayLabel) · \(ReadingStatsViewModel.formattedCompactDuration(bar.seconds))"
    }

    private var dailyTrendCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("每日时长")
                    .appFont(size: 16, weight: .semibold)
                    .foregroundStyle(InkPaper.ink)
                Spacer(minLength: 8)
                if !selectedDayHeadline.isEmpty {
                    Text(selectedDayHeadline)
                        .appFont(size: 12.5, weight: .semibold)
                        .monospacedDigit()
                        .foregroundStyle(InkPaper.accent)
                        .accessibilityIdentifier("readingStats.selectedDaySummary")
                }
            }

            if !viewModel.dailyBars.isEmpty {
                ReadingTrendBarChart(
                    bars: viewModel.dailyBars,
                    period: viewModel.displayedPeriod,
                    selectedDayID: selectedBar?.id,
                    onSelectDay: { bar in
                        guard selectedDayID != bar.id else { return }
                        AppHaptics.light()
                        selectedDayID = bar.id
                    }
                )
            }

            if !viewModel.trendSummaryText.isEmpty {
                Text(viewModel.trendSummaryText)
                    .appFont(size: 12)
                    .foregroundStyle(InkPaper.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("readingStats.trendInsight")
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(InkPaper.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(InkPaper.hairline.opacity(0.6), lineWidth: 0.5)
        )
    }

    // MARK: - 3. Time Distribution Card (Method / Book)

    private var timeDistributionCard: some View {
        let slices = viewModel.activeDistribution
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                Text("时间分配")
                    .appFont(size: 16, weight: .semibold)
                    .foregroundStyle(InkPaper.ink)
                Spacer(minLength: 8)
                InkSegmentedControl(
                    options: ReadingStatsViewModel.DistributionMode.allCases.map { ($0, $0.title) },
                    selection: distributionBinding,
                    accessibilityIdentifier: "readingStats.distributionPicker"
                )
                .frame(width: 112)
            }

            if slices.isEmpty {
                if !viewModel.isLoading {
                    Text("这段时间还没有可统计的阅读记录。")
                        .appFont(size: 13)
                        .foregroundStyle(InkPaper.inkSecondary)
                        .padding(.vertical, 8)
                }
            } else {
                DistributionStackedBar(slices: slices)
                    .frame(height: 12)

                VStack(spacing: 0) {
                    ForEach(Array(slices.enumerated()), id: \.element.id) { index, slice in
                        HStack(spacing: 9) {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(ReadingStatsPalette.color(at: slice.colorIndex))
                                .frame(width: 9, height: 9)

                            AppAdaptivePair {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(slice.title)
                                        .appFont(size: 14)
                                        .foregroundStyle(InkPaper.ink)
                                        .lineLimit(2)
                                    if let subtitle = slice.subtitle, !subtitle.isEmpty {
                                        Text(subtitle)
                                            .appFont(size: 11)
                                            .foregroundStyle(InkPaper.inkTertiary)
                                            .lineLimit(2)
                                    }
                                }
                            } second: {
                                HStack(spacing: AppSpacing.small) {
                                    Text(ReadingStatsViewModel.formattedCompactDuration(slice.seconds))
                                        .appFont(size: 13, weight: .medium)
                                        .foregroundStyle(InkPaper.ink)
                                    Text("\(slice.percentage)%")
                                        .appFont(size: 12)
                                        .foregroundStyle(InkPaper.inkSecondary)
                                        .frame(minWidth: 38, alignment: .trailing)
                                }
                                .monospacedDigit()
                            }
                        }
                        .padding(.vertical, AppSpacing.xSmall)
                        .accessibilityElement(children: .combine)
                        .frame(minHeight: 36)

                        if index + 1 < slices.count {
                            Rectangle()
                                .fill(InkPaper.hairline.opacity(0.65))
                                .frame(height: 0.5)
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(InkPaper.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(InkPaper.hairline.opacity(0.6), lineWidth: 0.5)
        )
    }

    private func syncDefaultSelectedDay() {
        if let selectedDayID, viewModel.dailyBars.contains(where: { $0.id == selectedDayID }) {
            return
        }
        selectedDayID = viewModel.dailyBars.last?.id
    }
}

private struct ReadingStatsSurfaceModifier: ViewModifier {
    let transparent: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if transparent {
            content.appReadableWidth(AppWideLayout.listWidth)
        } else {
            content
                .appSettingsSurface()
        }
    }
}

private struct ReadingStatsNavigationChrome: ViewModifier {
    let embedsInHome: Bool

    func body(content: Content) -> some View {
        if embedsInHome {
            content
        } else {
            content
                .navigationTitle("阅读统计")
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct NumericTextTransitionModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.contentTransition(.numericText())
        } else {
            content
        }
    }
}

/// 图表取色：全部由当前主题色板派生，随主题与系统深浅一起变化，
/// 不再混入与主题无关的固定色值。
private enum ReadingStatsPalette {
    /// 趋势图未选中柱：主题三级墨色。
    static var mutedBarColor: Color { InkPaper.inkTertiary }

    /// 时间分配类别色：主题强调色领头，其余由主题墨色按透明度形成明度阶，
    /// 各主题下都融进同一色系，不出现突兀色块。
    static func color(at index: Int) -> Color {
        switch index {
        case 0: return InkPaper.accent
        case 1: return InkPaper.ink.opacity(0.72)
        case 2: return InkPaper.ink.opacity(0.52)
        case 3: return InkPaper.ink.opacity(0.34)
        default: return InkPaper.ink.opacity(0.2)
        }
    }
}

/// 可交互圆角柱状图（高度 152pt）：支持点按与横向拖动查看指定日期时长。
private struct ReadingTrendBarChart: View {
    let bars: [ReadingStatsViewModel.DayBar]
    let period: ReadingStatsViewModel.Period
    let selectedDayID: String?
    let onSelectDay: (ReadingStatsViewModel.DayBar) -> Void

    private static let weekdaySymbols = ["一", "二", "三", "四", "五", "六", "日"]
    private static let barAreaHeight: CGFloat = 128

    private var maxSeconds: Int {
        max(bars.map(\.seconds).max() ?? 0, 1)
    }

    private var isLongPeriod: Bool {
        period == .thirtyDays
    }

    var body: some View {
        GeometryReader { proxy in
            let totalWidth = max(proxy.size.width, 1)
            let spacing: CGFloat = isLongPeriod ? 2 : 6
            let cornerRadius: CGFloat = isLongPeriod ? 3 : 6

            ZStack(alignment: .top) {
                // 3 条轻量水平参考线，落在柱状图绘图区内。
                VStack(spacing: 0) {
                    referenceLine
                    Spacer()
                    referenceLine
                    Spacer()
                    referenceLine
                }
                .frame(height: Self.barAreaHeight)

                HStack(alignment: .bottom, spacing: spacing) {
                    ForEach(Array(bars.enumerated()), id: \.element.id) { index, bar in
                        let isSelected = bar.id == selectedDayID
                        let fraction = min(max(Double(bar.seconds) / Double(maxSeconds), 0), 1)
                        let barHeight: CGFloat = bar.seconds > 0
                            ? max(6, Self.barAreaHeight * CGFloat(fraction) * 0.92)
                            : 3

                        Button {
                            onSelectDay(bar)
                        } label: {
                            VStack(spacing: 6) {
                                Spacer(minLength: 0)
                                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                    .fill(isSelected ? InkPaper.accent : ReadingStatsPalette.mutedBarColor)
                                    .frame(
                                        maxWidth: isLongPeriod ? .infinity : 26,
                                        minHeight: barHeight,
                                        maxHeight: barHeight
                                    )

                                Text(axisLabel(for: bar, at: index))
                                    .appFont(size: isLongPeriod ? 10 : 11, weight: isSelected ? .semibold : .regular)
                                    .foregroundStyle(isSelected ? InkPaper.accent : InkPaper.inkSecondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .frame(height: 18)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        guard !bars.isEmpty,
                              totalWidth.isFinite,
                              value.location.x.isFinite,
                              abs(value.translation.width) > abs(value.translation.height) else {
                            return
                        }
                        // 标签页切换/布局过渡期间坐标偶尔会变成 NaN 或极大值，先在浮点域夹紧再转 Int。
                        let clampedRatio = min(max((value.location.x / totalWidth) * CGFloat(bars.count), 0), CGFloat(bars.count - 1))
                        let index = Int(clampedRatio)
                        onSelectDay(bars[index])
                    }
            )
        }
        .frame(height: Self.barAreaHeight + 24)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityIdentifier("readingStats.trendChart")
    }

    private var referenceLine: some View {
        Rectangle()
            .fill(InkPaper.hairline.opacity(0.85))
            .frame(height: 0.75)
    }

    private func axisLabel(for bar: ReadingStatsViewModel.DayBar, at index: Int) -> String {
        if bar.isToday {
            return String(localized: "今")
        }
        if isLongPeriod {
            if index % 7 == 0 && index < bars.count - 2 {
                return ReadingStatsViewModel.shortMonthDay(bar.date)
            }
            return ""
        }
        let weekday = Calendar.current.component(.weekday, from: bar.date)
        return Self.weekdaySymbols[((weekday + 5) % 7 + 7) % 7]
    }

    private var accessibilitySummary: String {
        bars.map {
            let label = $0.isToday ? "今天" : ReadingStatsViewModel.shortMonthDay($0.date)
            return "\(label) \(ReadingStatsViewModel.formattedCompactDuration($0.seconds))"
        }.joined(separator: "，")
    }
}

private struct DistributionStackedBar: View {
    let slices: [ReadingStatsViewModel.DistributionSlice]

    var body: some View {
        GeometryReader { proxy in
            let totalWidth = max(proxy.size.width, 1)
            let gap: CGFloat = slices.count > 1 ? 3 : 0
            let availableWidth = max(0, totalWidth - gap * CGFloat(max(slices.count - 1, 0)))
            let totalPct = max(slices.reduce(0) { $0 + $1.percentage }, 1)

            HStack(spacing: gap) {
                ForEach(slices) { slice in
                    let width = availableWidth * CGFloat(slice.percentage) / CGFloat(totalPct)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(ReadingStatsPalette.color(at: slice.colorIndex))
                        .frame(width: max(width, 3))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }
}
