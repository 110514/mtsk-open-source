//
//  LocalBackupSelectionSheets.swift
//  mtsk
//
//  本地导出、iCloud 备份内容选择与统一恢复共用的原生 Sheet。
//  共用 `LocalBackupSelectionContainer` 外壳、`LocalBackupInventoryList` 清单与全选/底栏/提示逻辑。
//

import SwiftUI

private struct LocalBackupSelectionContainer<ListContent: View>: View {
    let title: String
    let confirmTitle: String
    let confirmID: String
    let confirmDisabled: Bool
    let selectedCount: Int
    let totalCount: Int
    let isBusy: Bool
    let busyMessage: String
    let footerText: String
    let alertTitle: String
    @Binding var errorMessage: String?
    let onCancel: () -> Void
    let onConfirm: () -> Void
    let onToggleAll: () -> Void
    @ViewBuilder let content: () -> ListContent

    var body: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                BackupSelectionUtilityBar(
                    selectedCount: selectedCount,
                    totalCount: totalCount,
                    isDisabled: isBusy,
                    onToggleAll: onToggleAll
                )
                content()
                BackupSelectionBottomBar(text: footerText)
            }
            .tint(XiangseStyle.accent)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel).disabled(isBusy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: onConfirm) {
                        Text(confirmTitle).fontWeight(.semibold)
                    }
                    .disabled(confirmDisabled)
                    .accessibilityIdentifier(confirmID)
                }
            }
            .backupBusyOverlay(isBusy ? busyMessage : nil)
            .backupNoticeAlert(alertTitle, message: $errorMessage)
        }
    }
}

private func toggleBackupSelection(_ selected: inout Set<LocalBackupItemID>, available: Set<LocalBackupItemID>) {
    guard !available.isEmpty else { return }
    if selected.intersection(available).count == available.count {
        selected.removeAll()
    } else {
        selected = available
    }
}

/// 本地导出与 iCloud 备份内容共用的 5 组 22 项清单视图。
private struct LocalBackupInventoryList: View {
    let inventory: LocalBackupExportInventory?
    let isLoading: Bool
    let isDisabled: Bool
    let accessibilityPrefix: String
    let failureHeader: String
    let warningReasons: [String]
    let footnote: String
    @Binding var selectedItems: Set<LocalBackupItemID>
    let descriptorForItem: (LocalBackupItemID, LocalBackupExportInventory?) -> LocalBackupItemDescriptor?
    let onReload: () -> Void

    var body: some View {
        if isLoading {
            VStack(spacing: AppSpacing.compact) {
                ProgressView()
                Text("正在统计可备份内容…").font(.footnote).foregroundStyle(Color.skin(.secondaryText))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.skin(.groupedCanvas))
        } else {
            List {
                if !warningReasons.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                            Text(failureHeader)
                                .font(.footnote.weight(.semibold)).foregroundStyle(AppPalette.warning)
                            Text(warningReasons.joined(separator: "\n"))
                                .font(.caption).foregroundStyle(Color.skin(.secondaryText))
                            Button("重新加载", action: onReload)
                                .font(.footnote.weight(.semibold)).foregroundStyle(XiangseStyle.accent)
                        }
                        .padding(.vertical, 2)
                    }
                }
                ForEach(LocalBackupGroup.allCases) { group in
                    Section {
                        ForEach(group.items) { itemID in
                            if let descriptor = descriptorForItem(itemID, inventory) {
                                BackupSelectableItemRow(
                                    descriptor: descriptor,
                                    selectedItems: $selectedItems,
                                    isDisabled: isDisabled,
                                    accessibilityPrefix: accessibilityPrefix
                                )
                            }
                        }
                    } header: { Text(group.title) }
                }
                Section {
                    Text(footnote)
                        .font(.footnote).foregroundStyle(Color.skin(.secondaryText))
                }
            }
            .appReadableListWidth()
            .inkScrollBackground()
        }
    }
}

// MARK: - 导出选择弹窗

struct LocalBackupExportSheet: View {
    let coordinator: LocalBackupCoordinator
    let onExportCompleted: (String) -> Void
    let onCancel: () -> Void

    @State private var inventory: LocalBackupExportInventory?
    @State private var selectedItems: Set<LocalBackupItemID> = []
    @State private var isLoading = true
    @State private var isExporting = false
    @State private var errorMessage: String?
    @State private var paywallFeature: PremiumFeature?
    @State private var exportedFile: ExportedArchiveFile?
    @State private var pendingExportStagingDirectory: URL?

    private struct ExportedArchiveFile: Identifiable {
        let url: URL
        let stagingDirectory: URL
        var id: String { url.path }
    }

    private var selectableIDs: Set<LocalBackupItemID> { inventory?.selectableIDs ?? [] }
    private var effectiveSelectedIDs: Set<LocalBackupItemID> { selectedItems.intersection(selectableIDs) }
    private var estimatedBytes: Int64 {
        guard let inventory else { return 0 }
        return effectiveSelectedIDs.reduce(0) { $0 + inventory.descriptor(for: $1).estimatedBytes }
    }

    private var footerText: String {
        if effectiveSelectedIDs.isEmpty { return String(localized: "请至少选择一项") }
        let exactCount = effectiveSelectedIDs.filter { inventory?.descriptor(for: $0).hasExactByteSize == true }.count
        let structuredCount = effectiveSelectedIDs.count - exactCount
        let originSuffix = effectiveSelectedIDs.contains(.localBookOriginals)
            ? String(localized: " · 包含本地书原件") : String(localized: " · 不含本地书原件")
        if exactCount == 0 {
            return String(localized: "已选 \(structuredCount) 项结构化数据\(originSuffix)（导出时生成实际大小）")
        }
        let sizeText = LocalBackupCoordinator.formatBytes(estimatedBytes)
        let largeNote = estimatedBytes > 100 * 1024 * 1024 ? String(localized: "（体积较大，导出需稍候）") : ""
        if structuredCount == 0 {
            return String(localized: "文件大小约 \(sizeText)\(originSuffix)\(largeNote)")
        }
        return String(localized: "已知文件约 \(sizeText)，另含 \(structuredCount) 项结构化数据\(originSuffix)\(largeNote)")
    }

    var body: some View {
        LocalBackupSelectionContainer(
            title: String(localized: "备份内容"),
            confirmTitle: String(localized: "导出"),
            confirmID: "backup.export.confirm",
            confirmDisabled: isLoading || isExporting || effectiveSelectedIDs.isEmpty,
            selectedCount: effectiveSelectedIDs.count,
            totalCount: selectableIDs.count,
            isBusy: isExporting,
            busyMessage: String(localized: "正在生成备份文件…"),
            footerText: footerText,
            alertTitle: String(localized: "无法导出"),
            errorMessage: $errorMessage,
            onCancel: {
                cleanupStagingDirectory(pendingExportStagingDirectory)
                pendingExportStagingDirectory = nil
                exportedFile = nil
                onCancel()
            },
            onConfirm: { Task { await startExport() } },
            onToggleAll: { toggleBackupSelection(&selectedItems, available: selectableIDs) }
        ) {
            LocalBackupInventoryList(
                inventory: inventory,
                isLoading: isLoading,
                isDisabled: isExporting,
                accessibilityPrefix: "backup.export.item",
                failureHeader: String(localized: "部分数据读取失败，对应项已暂时禁用："),
                warningReasons: inventory?.failedReasons ?? [],
                footnote: String(localized: "不含系统字体、密码、登录状态、Cookie 或购买权益。导出文件可能包含账号标识（如 WebDAV 用户名）与阅读记录，请妥善保管。"),
                selectedItems: $selectedItems,
                descriptorForItem: { itemID, loaded in loaded?.descriptor(for: itemID) },
                onReload: { Task { await loadInventory() } }
            )
        }
        .task { await loadInventory() }
        .sheet(item: $exportedFile, onDismiss: {
            cleanupStagingDirectory(pendingExportStagingDirectory)
            pendingExportStagingDirectory = nil
        }) { file in
            BackupDocumentExporter(url: file.url) { saved in
                let count = effectiveSelectedIDs.count
                let stagingToClean = file.stagingDirectory
                exportedFile = nil
                cleanupStagingDirectory(stagingToClean)
                if pendingExportStagingDirectory == stagingToClean { pendingExportStagingDirectory = nil }
                if saved { onExportCompleted(String(localized: "备份已保存，共包含 \(count) 项内容。")) }
            }
        }
        .premiumPaywallSheet(feature: $paywallFeature)
    }

    private func loadInventory() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let loaded = try await coordinator.loadExportInventory()
            inventory = loaded
            selectedItems = LocalBackupItemID.defaultExportSelection.intersection(loaded.selectableIDs)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func startExport() async {
        let items = effectiveSelectedIDs
        guard !items.isEmpty else { return }
        isExporting = true
        defer { isExporting = false }
        cleanupStagingDirectory(pendingExportStagingDirectory)
        pendingExportStagingDirectory = nil
        do {
            let archiveURL = try await coordinator.exportBackup(selectedItems: items)
            let stagingDir = archiveURL.deletingLastPathComponent()
            pendingExportStagingDirectory = stagingDir
            exportedFile = ExportedArchiveFile(url: archiveURL, stagingDirectory: stagingDir)
        } catch let required as PremiumRequiredError {
            paywallFeature = required.feature
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func cleanupStagingDirectory(_ directory: URL?) {
        guard let directory, directory.lastPathComponent.hasPrefix("mtsk-export-") else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

// MARK: - iCloud 备份内容选择弹窗

struct ICloudBackupSelectionSheet: View {
    let coordinator: LocalBackupCoordinator
    let initialSelection: Set<LocalBackupItemID>
    let onSave: (Set<LocalBackupItemID>) -> Void
    let onCancel: () -> Void

    @State private var inventory: LocalBackupExportInventory?
    @State private var selectedItems: Set<LocalBackupItemID>
    @State private var isLoading = true
    @State private var errorMessage: String?

    init(
        coordinator: LocalBackupCoordinator,
        initialSelection: Set<LocalBackupItemID>,
        onSave: @escaping (Set<LocalBackupItemID>) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.coordinator = coordinator
        self.initialSelection = initialSelection
        self.onSave = onSave
        self.onCancel = onCancel
        _selectedItems = State(initialValue: initialSelection)
    }

    private var allItemIDs: Set<LocalBackupItemID> { Set(LocalBackupItemID.allCases) }

    private var footerText: String {
        if selectedItems.isEmpty { return String(localized: "请至少选择一项") }
        let originSuffix = selectedItems.contains(.localBookOriginals)
            ? String(localized: " · 含本地书原件") : String(localized: " · 不含本地书原件")
        guard let inventory else {
            return String(localized: "已选 \(selectedItems.count) 项\(originSuffix)")
        }
        let activeSelected = selectedItems.intersection(inventory.selectableIDs)
        let bytes = activeSelected.reduce(Int64(0)) { $0 + inventory.descriptor(for: $1).estimatedBytes }
        if bytes > 0 {
            let sizeText = LocalBackupCoordinator.formatBytes(bytes)
            return String(localized: "已选 \(selectedItems.count) 项（当前有数据 \(activeSelected.count) 项，已知文件约 \(sizeText)）\(originSuffix)")
        }
        return String(localized: "已选 \(selectedItems.count) 项（当前有数据 \(activeSelected.count) 项）\(originSuffix)")
    }

    private var warningReasons: [String] {
        guard let inventory else { return [] }
        var reasons = inventory.failedReasons
        for descriptor in inventory.descriptors where descriptor.isErrorUnavailable {
            if let reason = descriptor.unavailableReason, !reason.isEmpty {
                let line = "\(descriptor.id.title)：\(reason)"
                if !reasons.contains(line) && !reasons.contains(reason) {
                    reasons.append(line)
                }
            }
        }
        return reasons
    }

    var body: some View {
        LocalBackupSelectionContainer(
            title: String(localized: "备份内容"),
            confirmTitle: String(localized: "保存"),
            confirmID: "icloud.backup.selection.confirm",
            confirmDisabled: selectedItems.isEmpty,
            selectedCount: selectedItems.count,
            totalCount: allItemIDs.count,
            isBusy: false,
            busyMessage: "",
            footerText: footerText,
            alertTitle: String(localized: "读取失败"),
            errorMessage: $errorMessage,
            onCancel: onCancel,
            onConfirm: { onSave(selectedItems) },
            onToggleAll: { toggleBackupSelection(&selectedItems, available: allItemIDs) }
        ) {
            LocalBackupInventoryList(
                inventory: inventory,
                isLoading: isLoading,
                isDisabled: false,
                accessibilityPrefix: "icloud.backup.item",
                failureHeader: String(localized: "以下项目存在读取失败或资产缺失，勾选后执行备份会失败："),
                warningReasons: warningReasons,
                footnote: String(localized: "手动与自动 iCloud 备份均使用这里的勾选项；当前无数据的勾选项会在备份时自动跳过，后续新增数据后自动纳入。不含系统字体、密码、登录状态、Cookie 或购买权益。"),
                selectedItems: $selectedItems,
                descriptorForItem: { itemID, loaded in Self.preferenceDescriptor(for: itemID, inventory: loaded) },
                onReload: { Task { await loadInventory() } }
            )
        }
        .task { await loadInventory() }
    }

    private func loadInventory() async {
        isLoading = true
        defer { isLoading = false }
        do {
            inventory = try await coordinator.loadExportInventory()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// iCloud 备份偏好允许预先勾选当前暂无数据的模块，因此展示真实统计/说明但保持所有开关可切换。
    private static func preferenceDescriptor(
        for itemID: LocalBackupItemID,
        inventory: LocalBackupExportInventory?
    ) -> LocalBackupItemDescriptor {
        guard let loaded = inventory?.descriptor(for: itemID) else {
            return LocalBackupItemDescriptor(id: itemID, isSelectable: true)
        }
        return LocalBackupItemDescriptor(
            id: itemID,
            countText: loaded.countText,
            detailText: loaded.effectiveDetail,
            estimatedBytes: loaded.estimatedBytes,
            hasExactByteSize: loaded.hasExactByteSize,
            isSelectable: true,
            isErrorUnavailable: loaded.isErrorUnavailable
        )
    }
}

// MARK: - 恢复选择与确认弹窗

struct LocalBackupRestoreSheet: View {
    let coordinator: LocalBackupCoordinator
    let prepared: PreparedLocalBackupRestore
    let onRestoreCompleted: (LocalBackupRestoreReport) -> Void
    let onCancel: () -> Void
    var performRestoreAction: (@MainActor (PreparedLocalBackupRestore, Set<LocalBackupItemID>) async throws -> LocalBackupRestoreReport)? = nil

    @State private var selectedItems: Set<LocalBackupItemID>
    @State private var isReviewPresented = false
    @State private var isRestoring = false
    @State private var errorMessage: String?

    init(
        coordinator: LocalBackupCoordinator,
        prepared: PreparedLocalBackupRestore,
        onRestoreCompleted: @escaping (LocalBackupRestoreReport) -> Void,
        onCancel: @escaping () -> Void,
        performRestoreAction: (@MainActor (PreparedLocalBackupRestore, Set<LocalBackupItemID>) async throws -> LocalBackupRestoreReport)? = nil
    ) {
        self.coordinator = coordinator
        self.prepared = prepared
        self.onRestoreCompleted = onRestoreCompleted
        self.onCancel = onCancel
        self.performRestoreAction = performRestoreAction
        _selectedItems = State(initialValue: prepared.availableIDs)
    }

    private var availableIDs: Set<LocalBackupItemID> { prepared.availableIDs }
    private var effectiveSelectedIDs: Set<LocalBackupItemID> { selectedItems.intersection(availableIDs) }

    var body: some View {
        LocalBackupSelectionContainer(
            title: String(localized: "恢复内容"),
            confirmTitle: String(localized: "继续"),
            confirmID: "backup.restore.continue",
            confirmDisabled: isRestoring || effectiveSelectedIDs.isEmpty,
            selectedCount: effectiveSelectedIDs.count,
            totalCount: availableIDs.count,
            isBusy: isRestoring,
            busyMessage: String(localized: "正在恢复所选内容…"),
            footerText: effectiveSelectedIDs.isEmpty
                ? String(localized: "请至少选择一项") : String(localized: "未选中的内容将保留本机现状"),
            alertTitle: String(localized: "恢复失败"),
            errorMessage: $errorMessage,
            onCancel: { prepared.cleanup(); onCancel() },
            onConfirm: { isReviewPresented = true },
            onToggleAll: { toggleBackupSelection(&selectedItems, available: availableIDs) }
        ) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(prepared.fileName).font(.subheadline.weight(.semibold)).foregroundStyle(Color.skin(.primaryText))
                        Text("\(prepared.sourceFormat.displayName) · \(prepared.exportedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(Color.skin(.secondaryText))
                        Text("仅显示这份文件中可恢复的内容。").font(.caption).foregroundStyle(Color.skin(.secondaryText))
                    }
                    .padding(.vertical, 2)
                }
                ForEach(LocalBackupGroup.allCases) { group in
                    let matching = group.items.compactMap { id in prepared.descriptors.first(where: { $0.id == id }) }
                    if !matching.isEmpty {
                        Section {
                            ForEach(matching) { descriptor in
                                BackupSelectableItemRow(
                                    descriptor: descriptor,
                                    selectedItems: $selectedItems,
                                    isDisabled: isRestoring,
                                    accessibilityPrefix: "backup.restore.item"
                                )
                            }
                        } header: { Text(group.title) }
                    }
                }
                Section {
                    Text("不含系统字体、密码、登录状态或购买权益。")
                        .font(.footnote).foregroundStyle(Color.skin(.secondaryText))
                }
            }
            .appReadableListWidth()
            .inkScrollBackground()
            .background(
                NavigationLink(
                    isActive: $isReviewPresented,
                    destination: {
                        LocalBackupRestoreReviewView(
                            preview: coordinator.makeImpactPreview(for: prepared, selectedItems: effectiveSelectedIDs),
                            isRestoring: isRestoring,
                            onConfirm: { Task { await performRestore() } }
                        )
                    },
                    label: { EmptyView() }
                )
                .hidden()
            )
        }
        .onChangeCompat(of: prepared.id) { _ in
            selectedItems = prepared.availableIDs
            isReviewPresented = false
        }
    }

    private func performRestore() async {
        guard !isRestoring else { return }
        isRestoring = true
        defer { isRestoring = false }
        do {
            let report: LocalBackupRestoreReport
            if let performRestoreAction {
                report = try await performRestoreAction(prepared, effectiveSelectedIDs)
            } else {
                report = try await coordinator.executeRestore(prepared: prepared, selectedItems: effectiveSelectedIDs)
            }
            prepared.cleanup()
            onRestoreCompleted(report)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct LocalBackupRestoreReviewView: View {
    let preview: LocalBackupRestoreImpactPreview
    let isRestoring: Bool
    let onConfirm: () -> Void

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(preview.selectedNames.joined(separator: "、"))
                        .font(.body).foregroundStyle(Color.skin(.primaryText)).fixedSize(horizontal: false, vertical: true)
                    Text("未选择的内容保持不变。").font(.footnote).foregroundStyle(Color.skin(.secondaryText))
                }
                .padding(.vertical, 2)
            } header: { Text("已选 \(preview.selectedNames.count) 项") }

            if !preview.impacts.isEmpty {
                Section {
                    ForEach(preview.impacts) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.subheadline.weight(.medium))
                                .foregroundStyle(item.isWarning ? AppPalette.warning : Color.skin(.primaryText))
                            Text(item.detail).font(.footnote).foregroundStyle(Color.skin(.secondaryText))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 2)
                    }
                } header: { Text("恢复时的变化") }
                footer: { Text("此处是预览，点击右上角「恢复」后才会写入本机数据。") }
            }
        }
        .appReadableListWidth()
        .inkScrollBackground()
        .tint(XiangseStyle.accent)
        .navigationTitle("确认恢复")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(action: onConfirm) { Text("恢复").fontWeight(.semibold) }
                    .disabled(isRestoring)
                    .accessibilityIdentifier("backup.restore.confirm")
            }
        }
    }
}
