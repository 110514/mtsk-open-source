//
//  ICloudBackupDetailView.swift
//  mtsk
//
//  「备份与同步 → iCloud 备份」二级详情页。
//  复用本地选择性备份的 5 组 22 项配置与 `.mtskarchive` 恢复弹窗，同时完整兼容旧版 `.mtskicloud` 整包恢复。
//

import SwiftUI

struct ICloudBackupDetailView: View {
    @EnvironmentObject private var container: DependencyContainer
    @ObservedObject var controller: ICloudBackupController
    @ObservedObject private var store: ICloudBackupStore
    @AppStorage(ICloudBackupController.automaticKey) private var automatic = false
    @AppStorage(ICloudBackupController.intervalKey) private var intervalHours = 24
    @State private var isLoadingPreview = false
    @State private var isSelectionSheetPresented = false
    @State private var preparedSelectiveRestore: PreparedLocalBackupRestore?
    @State private var preparedLegacyRestore: ICloudBackupPreparedPreview?
    @State private var restoreReportAlert: LocalBackupRestoreReport?
    @State private var deleteCandidate: ICloudBackupRecord?
    @State private var paywall: PremiumFeature?
    @State private var connectionError: String?
    @State private var lastSyncedAccountID: String?
    @State private var isRefreshingStore = false

    init(controller: ICloudBackupController) {
        self.controller = controller
        _store = ObservedObject(wrappedValue: controller.store)
    }

    private var showsProBadge: Bool {
        !container.entitlementStore.isUnlocked(.iCloudBackup)
    }

    private var selectionSummaryText: String {
        let items = controller.selectedItems
        let total = LocalBackupItemID.allCases.count
        let originSuffix = items.contains(.localBookOriginals)
            ? String(localized: "含本地书原件") : String(localized: "不含本地书原件")
        return String(localized: "已选 \(items.count)/\(total) 项 · \(originSuffix)")
    }

    var body: some View {
        List {
            connectionSection
            optionsSection
            recordsSection
        }
        .appReadableListWidth()
        .inkScrollBackground()
        .tint(XiangseStyle.accent)
        .navigationTitle("iCloud 备份")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(controller.isWorking || isLoadingPreview)
        .task {
            await refreshStore()
        }
        .onAppear {
            store.setUploadPollingActive(true)
        }
        .onDisappear {
            store.setUploadPollingActive(false)
        }
        .onChangeCompat(of: store.accountID) { newAccountID in
            guard !isRefreshingStore, newAccountID != lastSyncedAccountID else { return }
            Task { await refreshStore() }
        }
        .onChangeCompat(of: automatic) { enabled in
            ICloudBackupScheduler.shared.schedule()
            if enabled {
                Task { _ = await controller.automaticBackupIfNeeded() }
            }
        }
        .onChangeCompat(of: intervalHours) { _ in
            ICloudBackupScheduler.shared.schedule()
        }
        .premiumPaywallSheet(feature: $paywall)
        .sheet(isPresented: $isSelectionSheetPresented) {
            ICloudBackupSelectionSheet(
                coordinator: container.makeLocalBackupCoordinator(localLibrary: container.localBookLibrary),
                initialSelection: controller.selectedItems,
                onSave: { updated in
                    controller.updateSelectedItems(updated)
                    isSelectionSheetPresented = false
                },
                onCancel: {
                    isSelectionSheetPresented = false
                }
            )
        }
        // 取消与完成回调会显式清理暂存目录；手势下拉关闭由 PreparedLocalBackupRestore.deinit 兜底释放。
        .sheet(item: $preparedSelectiveRestore) { prepared in
            LocalBackupRestoreSheet(
                coordinator: container.makeLocalBackupCoordinator(localLibrary: container.localBookLibrary),
                prepared: prepared,
                onRestoreCompleted: { report in
                    preparedSelectiveRestore = nil
                    restoreReportAlert = report
                },
                onCancel: {
                    preparedSelectiveRestore = nil
                },
                performRestoreAction: { preparedRestore, selected in
                    try await controller.executeSelectiveRestore(
                        prepared: preparedRestore,
                        selectedItems: selected
                    )
                }
            )
        }
        .sheet(item: $preparedLegacyRestore) { preview in
            ICloudBackupRecordPreviewSheet(
                preview: preview,
                onConfirm: {
                    let target = preview.record
                    preparedLegacyRestore = nil
                    Task {
                        do {
                            try await controller.restore(target)
                            controller.reloadSelectedItems()
                        } catch {
                            handle(error)
                        }
                    }
                },
                onCancel: {
                    preparedLegacyRestore = nil
                }
            )
        }
        .alert(
            restoreReportAlert?.headline ?? "",
            isPresented: Binding(
                get: { restoreReportAlert != nil },
                set: { if !$0 { restoreReportAlert = nil } }
            ),
            presenting: restoreReportAlert
        ) { _ in
            Button("知道了", role: .cancel) { restoreReportAlert = nil }
        } message: { report in
            Text(report.formattedMessage)
        }
        .alert(
            "删除这份 iCloud 备份？",
            isPresented: Binding(
                get: { deleteCandidate != nil },
                set: { if !$0 { deleteCandidate = nil } }
            ),
            presenting: deleteCandidate
        ) { record in
            Button("取消", role: .cancel) { deleteCandidate = nil }
            Button("删除", role: .destructive) {
                deleteCandidate = nil
                Task {
                    do {
                        try await controller.delete(record)
                    } catch {
                        handle(error)
                    }
                }
            }
        } message: { record in
            Text("将从同一 Apple 账户的所有设备移除 \(record.modifiedAt.formatted(date: .abbreviated, time: .shortened)) 的备份快照。本机书籍不会被删除。")
        }
        .overlay {
            if controller.isWorking || isLoadingPreview {
                ProgressView(isLoadingPreview ? "正在下载并校验备份…" : "正在处理 iCloud 备份…")
                    .padding(AppSpacing.standard)
                    .appBlurBackground(in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .pageLifecycleLog("ICloudBackupDetailView") {
            "records=\(store.records.count) automatic=\(automatic) selected=\(controller.selectedItems.count)"
        }
    }

    // MARK: - 分组

    private var connectionSection: some View {
        Section {
            HStack {
                Text("iCloud Drive")
                    .foregroundStyle(Color.skin(.primaryText))
                Spacer()
                Text(connectionStatusText)
                    .foregroundStyle(connectionStatusColor)
            }
            if let connectionError {
                Text(connectionError)
                    .font(.footnote)
                    .foregroundStyle(Color.skin(.secondaryText))
            }
            if let message = controller.message, message != connectionError {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(Color.skin(.secondaryText))
                    .accessibilityIdentifier("icloud.backup.message")
            }
            if let lastPreparedAt = controller.lastPreparedAt {
                HStack {
                    Text("最近生成")
                        .foregroundStyle(Color.skin(.primaryText))
                    Spacer()
                    Text(lastPreparedAt.formatted(date: .abbreviated, time: .shortened))
                        .foregroundStyle(Color.skin(.secondaryText))
                        .monospacedDigit()
                }
            }
        } header: {
            Text("连接")
        } footer: {
            Text("最近生成时间仅表示本机已完成打包并交给 iCloud，各份备份的实际上传状态请查看下方「备份记录」。")
        }
    }

    private var optionsSection: some View {
        Section {
            Button {
                Task {
                    do {
                        try await controller.backup()
                        connectionError = nil
                    } catch {
                        handle(error)
                    }
                }
            } label: {
                HStack(spacing: AppSpacing.compact) {
                    Label("立即备份", systemImage: "icloud.and.arrow.up")
                    if showsProBadge {
                        Spacer()
                        PremiumFeatureBadge()
                    }
                }
            }
            .accessibilityIdentifier("icloud.backup.now")

            Toggle(isOn: Binding(
                get: { automatic },
                set: { enabled in
                    if !enabled {
                        automatic = false
                        return
                    }
                    Task {
                        do {
                            try await container.premiumGate.requireResolved(.iCloudBackup)
                            automatic = true
                        } catch {
                            handle(error)
                        }
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("自动备份")
                        if showsProBadge {
                            PremiumFeatureBadge()
                        }
                    }
                    if automatic {
                        Text("\(intervalLabel(for: intervalHours)) · 由系统安排")
                            .font(.footnote)
                            .foregroundStyle(Color.skin(.secondaryText))
                    }
                }
            }
            .accessibilityIdentifier("icloud.backup.automatic")

            if automatic {
                Picker("备份间隔", selection: $intervalHours) {
                    Text("6 小时").tag(6)
                    Text("每天").tag(24)
                    Text("每 3 天").tag(72)
                }
                .pickerStyle(.menu)
            }

            Button {
                isSelectionSheetPresented = true
            } label: {
                HStack(spacing: AppSpacing.small) {
                    Text("备份内容")
                        .foregroundStyle(Color.skin(.primaryText))
                    Spacer(minLength: AppSpacing.small)
                    Text(selectionSummaryText)
                        .font(.subheadline)
                        .foregroundStyle(Color.skin(.secondaryText))
                        .multilineTextAlignment(.trailing)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.skin(.tertiaryText))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(AppRowHighlightButtonStyle())
            .accessibilityIdentifier("icloud.backup.selection")
        } header: {
            Text("备份选项")
        } footer: {
            Text("手动与自动备份均按「备份内容」中的勾选项打包，当前无数据的勾选项会自动跳过。不含系统字体、密码、登录状态、Cookie 或购买权益。")
        }
    }

    private var recordsSection: some View {
        Section {
            Button {
                Task { await refreshStore() }
            } label: {
                HStack {
                    Label("刷新备份列表", systemImage: "arrow.clockwise.icloud")
                    Spacer()
                    if store.isSearching {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .accessibilityIdentifier("icloud.backup.refresh")

            if let connectionError, store.records.isEmpty {
                Text("无法读取 iCloud 备份列表：\(connectionError)")
                    .font(.footnote)
                    .foregroundStyle(Color.skin(.secondaryText))
            } else if store.isSearching && store.records.isEmpty {
                Text("正在读取 iCloud 备份列表…")
                    .font(.footnote)
                    .foregroundStyle(Color.skin(.secondaryText))
            } else if store.records.isEmpty {
                Text("暂无可显示的 iCloud 备份。")
                    .font(.footnote)
                    .foregroundStyle(Color.skin(.secondaryText))
            } else {
                ForEach(store.records) { record in
                    recordRow(record)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteCandidate = record
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
            }
        } header: {
            Text("备份记录")
        } footer: {
            Text("每次备份单独保留快照，不会自动覆盖或删除旧备份，请留意 iCloud 空间。")
        }
    }

    private func recordRow(_ record: ICloudBackupRecord) -> some View {
        let uploadStatus: String = {
            if let error = record.uploadError {
                return String(localized: "上传失败：\(error)")
            }
            return record.isUploaded ? String(localized: "已上传") : String(localized: "等待上传")
        }()
        let scopeText = Self.scopeSummary(for: record)

        return BackupRecordActionRow(
            title: record.modifiedAt.formatted(date: .abbreviated, time: .shortened),
            subtitle: "\(uploadStatus) · \(scopeText)",
            subtitleIsError: record.uploadError != nil,
            previewLabel: String(localized: "预览并恢复"),
            previewIcon: "arrow.down.doc",
            deleteLabel: String(localized: "删除备份"),
            onPreview: { Task { await openPreview(for: record) } },
            onDelete: { deleteCandidate = record }
        )
    }

    private static func scopeSummary(for record: ICloudBackupRecord) -> String {
        switch record.format {
        case .selectiveArchive:
            switch record.includesLocalBooks {
            case true: return String(localized: "选择性备份 · 含本地书原件")
            case false: return String(localized: "选择性备份 · 不含本地书原件")
            case nil: return String(localized: "选择性备份")
            }
        case .legacyPackage:
            return record.includesLocalBooks == true
                ? String(localized: "旧版整包 · 含本地书原件")
                : String(localized: "旧版整包 · 不含本地书原件")
        }
    }

    // MARK: - 状态与动作

    private var connectionStatusText: String {
        if connectionError != nil {
            return String(localized: "不可用")
        }
        if store.accountID != nil {
            return String(localized: "已连接")
        }
        return String(localized: "待检查")
    }

    private var connectionStatusColor: Color {
        if connectionError != nil {
            return AppPalette.warning
        }
        if store.accountID != nil {
            return Color.skin(.secondaryText)
        }
        return Color.skin(.tertiaryText)
    }

    private func intervalLabel(for hours: Int) -> String {
        BackupIntervalFormatter.iCloudLabel(forHours: hours)
    }

    private func refreshStore() async {
        guard !isRefreshingStore else { return }
        isRefreshingStore = true
        defer { isRefreshingStore = false }
        await controller.refresh()
        lastSyncedAccountID = store.accountID
        if store.accountID == nil {
            connectionError = controller.message ?? ICloudBackupError.unavailable.localizedDescription
        } else {
            connectionError = nil
        }
    }

    private func openPreview(for record: ICloudBackupRecord) async {
        guard !isLoadingPreview else { return }
        isLoadingPreview = true
        defer { isLoadingPreview = false }
        switch record.format {
        case .selectiveArchive:
            do {
                preparedSelectiveRestore = try await controller.prepareSelectiveRestore(record)
            } catch {
                handle(error)
            }
        case .legacyPackage:
            preparedLegacyRestore = ICloudBackupPreparedPreview(
                record: record,
                includesLocalBooks: record.includesLocalBooks == true
            )
        }
    }

    private func handle(_ error: Error) {
        if let premium = error as? PremiumRequiredError {
            paywall = premium.feature
        } else {
            let text = error.localizedDescription
            controller.message = text
            if store.accountID == nil {
                connectionError = text
            }
        }
    }
}

private struct ICloudBackupPreparedPreview: Identifiable {
    let record: ICloudBackupRecord
    let includesLocalBooks: Bool
    var id: String { record.id }
}

private struct ICloudBackupRecordPreviewSheet: View {
    let preview: ICloudBackupPreparedPreview
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        CompatibleNavigationRoot {
            List {
                Section {
                    BackupKeyValueRow(title: String(localized: "备份时间"), value: preview.record.modifiedAt.formatted(date: .abbreviated, time: .shortened))
                    BackupKeyValueRow(title: String(localized: "上传状态"), value: preview.record.uploadError ?? (preview.record.isUploaded ? String(localized: "已上传") : String(localized: "等待上传")))
                    BackupKeyValueRow(title: String(localized: "本地书原件"), value: preview.includesLocalBooks ? String(localized: "包含") : String(localized: "未包含"))
                } header: {
                    Text("快照信息")
                }

                Section {
                    Text("将下载并校验备份包，按稳定 ID 合并书源、书架与阅读进度，默认保留本机较新的记录。")
                        .font(.footnote)
                        .foregroundStyle(Color.skin(.secondaryText))
                    Text("划线与笔记按各自更新时间合并；已存在的本地书籍不会被覆盖；阅读设置按备份恢复。")
                        .font(.footnote)
                        .foregroundStyle(Color.skin(.secondaryText))
                    if !preview.includesLocalBooks {
                        Text("此快照不含本地书籍原件，本地书笔记仅恢复到本机已有的对应书籍。")
                            .font(.footnote)
                            .foregroundStyle(Color.skin(.secondaryText))
                    }
                } header: {
                    Text("恢复时的变化")
                }
            }
            .appReadableListWidth()
            .inkScrollBackground()
            .tint(XiangseStyle.accent)
            .navigationTitle("恢复预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: onConfirm) {
                        Text("恢复").fontWeight(.semibold)
                    }
                }
            }
        }
    }
}
