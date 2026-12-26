//
//  SiteManagerComponents.swift
//  mtsk
//
//  Split from SiteManagerReplicaView.swift.
//

import SwiftUI

struct SiteListBatchActionBar: View {
    let selectedCount: Int
    let totalCount: Int
    /// 已选中但未启用的书源数：可批量启用。
    let enableCount: Int
    /// 已选中且已启用的书源数：可批量禁用。
    let disableCount: Int
    let isChecking: Bool
    let checkProgress: SourceCheckProgress?
    let onDone: () -> Void
    let onSelectAll: () -> Void
    let onClearSelection: () -> Void
    let onEnable: () -> Void
    let onDisable: () -> Void
    let onGroups: () -> Void
    let onDelete: () -> Void
    let onExport: () -> Void
    let onFlip: () -> Void
    let onCheck: () -> Void
    let onInvert: () -> Void

    var body: some View {
        VStack(spacing: AppSpacing.small) {
            HStack {
                HStack(spacing: 10) {
                    Text("编辑状态")
                        .appFont(size: 12, weight: .semibold)
                        .foregroundStyle(InkPaper.secondaryText)

                    Text("已选 \(selectedCount) 项")
                        .appFont(size: 12, weight: .semibold)
                        .foregroundStyle(selectedCount > 0 ? XiangseStyle.readerAccent : InkPaper.secondaryText)
                }

                Spacer(minLength: 8)

                // 全选/清空/完成改为大号描边胶囊：原小字按钮点击区不足 44pt。
                HStack(spacing: AppSpacing.compact) {
                    topPill(title: String(localized: "全选"), isOn: canSelectAll, id: "source.batch.selectAll.button", action: onSelectAll)
                    topPill(title: String(localized: "清空"), isOn: selectedCount > 0, id: "source.batch.clear.button", action: onClearSelection)
                    topPill(title: String(localized: "完成"), isOn: true, id: "source.batch.done.button", action: onDone)
                }
            }

            HStack(spacing: AppSpacing.small) {
                batchButton(title: "启用", role: .primary, enabled: enableCount > 0, action: onEnable)
                batchButton(title: "禁用", role: .neutral, enabled: disableCount > 0, action: onDisable)
                batchButton(title: "分组", role: .neutral, enabled: selectedCount > 0, action: onGroups)
                batchButton(title: "删除", role: .destructive, enabled: selectedCount > 0, action: onDelete)
                batchMoreMenu
            }

            if let checkProgress {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: AppSpacing.small) {
                        Text(checkProgress.message)
                            .appFont(size: 11, weight: .medium)
                            .foregroundStyle(InkPaper.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer(minLength: 8)

                        Text("\(checkProgress.completedCount)/\(checkProgress.totalCount)")
                            .appFont(size: 11, weight: .semibold)
                            .foregroundStyle(checkProgress.isFinished ? InkPaper.secondaryText : SiteCheckTint.active)
                    }

                    ProgressView(value: checkProgress.fraction)
                        .tint(checkProgress.isFinished ? InkPaper.secondaryText : SiteCheckTint.active)
                        .progressViewStyle(.linear)
                }
                .padding(.top, 2)
            }

            if selectedCount == 0 {
                Text("请先选择书源（长按可进入编辑态）")
                    .appFont(size: 11)
                    .foregroundStyle(InkPaper.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, AppSpacing.compact)
        .padding(.vertical, 10)
        .background(InkPaper.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(InkPaper.separator, lineWidth: 0.5)
        }
        .appFloatingShadow()
    }

    private var canSelectAll: Bool {
        totalCount > 0 && selectedCount < totalCount
    }

    /// 按角色取色：新版下「反选」是纸色填充 + 墨字，「删除」用更深的砖红，
    /// 不会和同样是朱砂的「导出 / 检测」撞色；经典沿用原来的三种颜色。
    private enum BatchRole {
        case primary, neutral, destructive
    }

    private func batchFill(_ role: BatchRole) -> Color {
        switch role {
        case .primary: return XiangseStyle.accent
        case .neutral: return Color.skin(.siteBatchNeutral)
        // 删除在新版是淡底 + 砖红字：实心砖红在深色下会比朱砂还亮，反而比「导出」更抢眼。
        case .destructive: return Color.skin(.siteBatchDestructive)
        }
    }

    private func batchLabelColor(_ role: BatchRole) -> Color {
        guard AppSkinLayout.active.siteManager.isInk else { return .white }
        switch role {
        case .primary: return .white
        case .neutral: return InkPaper.ink
        case .destructive: return InkPaper.danger
        }
    }

    @ViewBuilder
    private func batchButton(title: String, role: BatchRole, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .appFont(size: 13, weight: .semibold)
                .foregroundStyle(enabled ? batchLabelColor(role) : InkPaper.secondaryText)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(
                    RoundedRectangle(cornerRadius: AppSkinLayout.active.siteManager.isInk ? 11 : 9, style: .continuous)
                        .fill(enabled ? batchFill(role) : (Color.skin(.tertiaryFill)))
                )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    /// 顶行大号描边胶囊（全选/清空/完成）：点击区不小于 44pt。
    private func topPill(title: String, isOn: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .appFont(size: 12.5, weight: .semibold)
                .foregroundStyle(isOn ? InkPaper.primaryText : InkPaper.secondaryText)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(
                    Capsule().stroke(Color.skin(.siteChipOutline), lineWidth: 0.7)
                )
                .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(AppPressableButtonStyle())
        .disabled(!isOn)
        .accessibilityIdentifier(id)
    }

    /// 低频批量操作收进「更多」菜单：导出已选、反选、检测已选、反转可用性。
    private var batchMoreMenu: some View {
        Menu {
            Button {
                onExport()
            } label: {
                Label("导出已选", systemImage: "square.and.arrow.up")
            }
            .disabled(selectedCount == 0)

            Button {
                onFlip()
            } label: {
                Label("反选", systemImage: "checkmark.square")
            }
            .disabled(totalCount == 0)

            Button {
                onCheck()
            } label: {
                Label(isChecking ? "检测中" : "检测已选", systemImage: "checkmark.shield")
            }
            .disabled(selectedCount == 0 || isChecking)

            Button {
                onInvert()
            } label: {
                Label("反转可用性", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(selectedCount == 0)
        } label: {
            Image(systemName: "ellipsis")
                .appFont(size: 13, weight: .semibold)
                .foregroundStyle(InkPaper.primaryText)
                .frame(width: 44, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: AppSkinLayout.active.siteManager.isInk ? 11 : 9, style: .continuous)
                        .fill(Color.skin(.siteBatchNeutral))
                )
        }
        .accessibilityLabel("更多批量操作")
        .accessibilityIdentifier("source.batch.more.button")
    }
}

/// 检测进度的强调色：经典仍是 teal，新版跟随纸墨的单一强调色。
enum SiteCheckTint {
    static var active: Color { Color.skin(.siteCheckActive) }
}

struct SiteCheckProgressBanner: View {
    let progress: SourceCheckProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: AppSpacing.small) {
                Text(progress.message)
                    .appFont(size: 12, weight: .semibold)
                    .foregroundStyle(InkPaper.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 8)

                Text("\(progress.completedCount)/\(progress.totalCount)")
                    .appFont(size: 12, weight: .semibold)
                    .foregroundStyle(progress.isFinished ? InkPaper.secondaryText : SiteCheckTint.active)
            }

            ProgressView(value: progress.fraction)
                .tint(progress.isFinished ? InkPaper.secondaryText : SiteCheckTint.active)
                .progressViewStyle(.linear)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(InkPaper.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(InkPaper.separator, lineWidth: 0.5)
        }
        .appFloatingShadow()
    }
}

struct SiteManagerSectionModel: Identifiable {
    var id: String { title }

    let title: String
    let sources: SiteManagerSourceCollection
}

struct SiteCheckSheet: View {
    @ObservedObject var viewModel: SourceLibraryViewModel
    let targets: [SourceSummary]
    @Environment(\.dismiss) private var dismiss
    @State private var failureReview: SourceCheckFailureReview?

    private var failedSources: [SourceCheckFailureReview.Item] {
        SourceCheckFailureReview.eligibleItems(
            sources: viewModel.sources,
            results: viewModel.resultsForFinishedCheck(jobID: viewModel.checkDisplay.jobID)
        )
    }

    var body: some View {
        CompatibleNavigationRoot {
            Form {
                Section(header: Text("检测配置")) {
                    AppSegmentedControl(
                        options: SourceCheckMode.allCases.map { ($0, $0.title) },
                        selection: $viewModel.checkMode,
                        style: .surface,
                        height: 34
                    )
                    Text("快速检测适合先筛选可用站点；阅读和完整检测还会请求详情、目录和正文，耗时更长。单站等待上限分别为 25、45、60 秒，超时不代表书源失效。低电量、设备发热或需要网页处理时会降低并发；可随时暂停或取消。")
                        .appFont(size: 12)
                        .foregroundStyle(.secondary)

                    Toggle("确认失效后自动禁用", isOn: $viewModel.autoDisableOnFail)
                    Text("仅在规则解析失败或明确返回404等情况下自动禁用；网络异常、超时、登录受限和手动取消不计入。")
                        .appFont(size: 12)
                        .foregroundStyle(Color.secondary)
                }

                Section(header: Text("待检测站点")) {
                    HStack {
                        Text("目标站点数")
                        Spacer()
                        Text("\(targets.count) 个")
                            .foregroundStyle(Color.secondary)
                    }
                }

                if let progress = viewModel.sourceCheckProgress {
                    Section(header: Text("检测进度")) {
                        SiteCheckProgressBanner(progress: progress)

                        HStack {
                            if viewModel.isCheckPaused {
                                Button("继续检测") { viewModel.resumeCheck() }
                                    .buttonStyle(AppPressableButtonStyle())
                                    .foregroundStyle(XiangseStyle.readerAccent)
                                Spacer()
                                Button("取消检测", role: .cancel) { viewModel.cancelCheck() }
                                    .buttonStyle(AppPressableButtonStyle())
                                    .foregroundStyle(Color.red)
                            } else if !progress.isFinished {
                                Button("暂停检测") { viewModel.pauseCheck() }
                                    .buttonStyle(AppPressableButtonStyle())
                                    .foregroundStyle(Color.orange)
                                Spacer()
                                Button("取消检测", role: .cancel) { viewModel.cancelCheck() }
                                    .buttonStyle(AppPressableButtonStyle())
                                    .foregroundStyle(Color.red)
                            }
                        }
                    }
                }

                if !viewModel.isCheckingSources, !failedSources.isEmpty {
                    Section {
                        Button("预览禁用失败项（\(failedSources.count) 个）") {
                            failureReview = .init(jobID: viewModel.checkDisplay.jobID, items: failedSources)
                        }
                        Text("包含超时与受限站点，确认后才会禁用。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    if viewModel.isCheckingSources {
                        HStack {
                            Spacer()
                            ProgressView()
                                .padding(.trailing, AppSpacing.small)
                            Text("正在后台检测中...")
                                .foregroundStyle(Color.secondary)
                            Spacer()
                        }
                    } else if let previousCheck = viewModel.resumableCheckLine {
                        Text(previousCheck).foregroundStyle(.secondary)
                        Button("继续上次检测") {
                            Task { await viewModel.resumePendingCheck() }
                        }
                        .accessibilityIdentifier("site.check.resumePrevious")
                        Button("开始新的检测") {
                            Task { await viewModel.checkSources(targets, autoDisableInvalid: viewModel.autoDisableOnFail) }
                        }
                        .disabled(targets.isEmpty)
                    } else {
                        Button {
                            Task {
                                await viewModel.checkSources(targets, autoDisableInvalid: viewModel.autoDisableOnFail)
                            }
                        } label: {
                            HStack {
                                Spacer()
                                Text("开始检测")
                                    .appFont(size: 16, weight: .semibold)
                                    .foregroundStyle(XiangseStyle.readerAccent)
                                Spacer()
                            }
                        }
                        .buttonStyle(AppPressableButtonStyle())
                        .disabled(targets.isEmpty)
                    }
                }
            }
            .appSettingsSurface()
            .navigationTitle("检测站点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
        }
        .sheet(item: $failureReview) { review in
            SourceCheckFailureReviewSheet(review: review) { selected in
                guard !viewModel.isCheckingSources, viewModel.checkDisplay.jobID == review.jobID else {
                    viewModel.presentError("检测结果已更新，请重新预览。")
                    return
                }
                let current = Dictionary(uniqueKeysWithValues: failedSources.map { ($0.id, $0) })
                let unchanged = review.items.filter {
                    selected.contains($0.id) && current[$0.id] == $0
                }
                guard unchanged.count == selected.count else {
                    viewModel.presentError("部分站点或检测结果已变更，请重新预览。")
                    return
                }
                await viewModel.setSourcesEnabled(unchanged.map(\.source), enabled: false)
            }
        }
    }
}

enum SiteManagerFormatter {
    static func formatSiteTitle(for source: SourceSummary, relativeTo now: Date = Date()) -> String {
        var prefix = ""
        if !source.isEnabled {
            prefix = "(禁用中) "
        }

        let name = source.name.trimmingCharacters(in: .whitespacesAndNewlines)

        var descTag = ""
        if source.hasCopyrightNotice { descTag = " (©)" }

        let timeStr = formatRelativeTime(for: source, relativeTo: now)
        let timeTag = timeStr.isEmpty ? "" : "(\(timeStr))"

        return "\(prefix)\(name)\(descTag)\(timeTag)"
    }

    static func formatRelativeTime(for source: SourceSummary, relativeTo now: Date = Date()) -> String {
        let targetDate: Date
        if let lastModify = source.lastModifyTime?.trimmingCharacters(in: .whitespacesAndNewlines),
           let timestamp = Double(lastModify), timestamp > 0 {
            if timestamp > 100_000_000_000 {
                targetDate = Date(timeIntervalSince1970: timestamp / 1000.0)
            } else {
                targetDate = Date(timeIntervalSince1970: timestamp)
            }
        } else {
            targetDate = source.updatedAt
        }

        let interval = now.timeIntervalSince(targetDate)
        if interval < 60 {
            return "刚刚"
        } else if interval < 3600 {
            return "\(max(1, Int(interval / 60)))分钟前"
        } else if interval < 86400 {
            return "\(max(1, Int(interval / 3600)))小时前"
        } else if interval < 30 * 86400 {
            return "\(max(1, Int(interval / 86400)))天前"
        } else if interval < 365 * 86400 {
            return "\(max(1, Int(interval / (30 * 86400))))个月前"
        } else {
            return "\(max(1, Int(interval / (365 * 86400))))年前"
        }
    }
}

