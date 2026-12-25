//
//  BackupSyncHubPage.swift
//  mtsk
//
//  「备份与同步」一级页面（保持对外类型名 `CloudBackupPage` 以兼容现有路由与调用点）。
//  严格遵循 3 个分组、默认 5 个主要入口：
//  - 本地备份：导出备份 / 从文件恢复
//  - 云端备份：iCloud 备份 / WebDAV 备份
//  - 多设备同步：iCloud 阅读同步（开启后在同组显示立即同步与状态）
//

import SwiftUI

struct CloudBackupPage: View {
    @EnvironmentObject private var container: DependencyContainer
    @StateObject var viewModel: MeViewModel
    var localLibrary: LocalBookLibrary? = nil

    @AppStorage(ICloudBackupController.automaticKey) private var iCloudAutomatic = false
    @AppStorage(ICloudBackupController.intervalKey) private var iCloudIntervalHours = 24
    @AppStorage("webdav.endpoint") private var webDAVEndpoint = ""
    @AppStorage("webdav.username") private var webDAVUsername = ""
    @AppStorage("webdav.autoSync") private var webDAVAutoSync = false
    @AppStorage("webdav.autoSyncIntervalHours") private var webDAVAutoSyncIntervalHours = 24

    @State private var webDAVCredentialState = WebDAVCredentialFormState()
    @State private var didCheckWebDAVAutoSync = false
    @State private var isExportSheetPresented = false
    @State private var isRestorePickerPresented = false
    @State private var isInspectingRestoreFile = false
    @State private var preparedRestore: PreparedLocalBackupRestore?
    @State private var pendingConfigImportURL: ConfigImportSheetItem?
    @State private var isChildPageActive = false
    @State private var restoreReportAlert: LocalBackupRestoreReport?
    @State private var hubNoticeMessage: String?

    private struct ConfigImportSheetItem: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private var showsExportProBadge: Bool {
        !container.entitlementStore.isUnlocked(.backupExport)
    }

    private var showsICloudProBadge: Bool {
        !container.entitlementStore.isUnlocked(.iCloudBackup)
    }

    private var showsWebDAVProBadge: Bool {
        !container.entitlementStore.isUnlocked(.backupExport)
    }

    private var coordinator: LocalBackupCoordinator {
        container.makeLocalBackupCoordinator(localLibrary: localLibrary)
    }

    var body: some View {
        List {
            localBackupSection
            cloudBackupSection
            CloudReadingSyncSection()
                .disabled(viewModel.isSyncingBackup)
            resetSection
        }
        .appReadableListWidth()
        .inkScrollBackground()
        .tint(XiangseStyle.accent)
        .navigationTitle("备份与同步")
        .navigationBarTitleDisplayMode(.inline)
        .immersiveNavigationBarCompat()
        .onAppear {
            loadCredentialsIfNeeded()
            triggerWebDAVAutoSyncOnceIfNeeded()
        }
        .onChangeCompat(of: webDAVEndpoint) { endpoint in
            handleWebDAVTargetFieldChange(endpoint: endpoint, username: webDAVUsername, isEndpoint: true)
        }
        .onChangeCompat(of: webDAVUsername) { username in
            handleWebDAVTargetFieldChange(endpoint: webDAVEndpoint, username: username, isEndpoint: false)
        }
        .onChangeCompat(of: webDAVAutoSync) { _ in
            webDAVCredentialState.handleAutoSyncToggle()
            WebDAVBackgroundSyncScheduler.shared.scheduleFromCurrentSettings()
        }
        .onChangeCompat(of: webDAVAutoSyncIntervalHours) { _ in
            WebDAVBackgroundSyncScheduler.shared.scheduleFromCurrentSettings()
        }
        .sheet(isPresented: $isExportSheetPresented) {
            LocalBackupExportSheet(
                coordinator: coordinator,
                onExportCompleted: { message in
                    isExportSheetPresented = false
                    viewModel.markBackupExported()
                    hubNoticeMessage = message
                },
                onCancel: {
                    isExportSheetPresented = false
                }
            )
        }
        .sheet(isPresented: $isRestorePickerPresented) {
            LocalDocumentImportPicker(
                allowedContentTypes: [.item],
                allowsMultipleSelection: false,
                onPick: { result in
                    isRestorePickerPresented = false
                    if case .success(let urls) = result, let url = urls.first {
                        Task { await inspectPickedBackup(url) }
                    }
                },
                onCancel: { isRestorePickerPresented = false }
            )
        }
        // 取消与完成回调会显式清理暂存目录；手势下拉关闭由 PreparedLocalBackupRestore.deinit 兜底释放。
        .sheet(item: $preparedRestore) { prepared in
            LocalBackupRestoreSheet(
                coordinator: coordinator,
                prepared: prepared,
                onRestoreCompleted: { report in
                    preparedRestore = nil
                    restoreReportAlert = report
                    Task { await viewModel.loadSummary() }
                },
                onCancel: {
                    preparedRestore = nil
                }
            )
        }
        .sheet(item: $pendingConfigImportURL) { item in
            CompatibleNavigationRoot {
                ConfigTransferView(
                    initialFileURL: item.url,
                    onResetAllData: { try await AppDataReset.perform(using: container) }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { pendingConfigImportURL = nil }
                    }
                }
            }
        }
        .backupBusyOverlay(isInspectingRestoreFile ? String(localized: "正在校验备份文件…") : nil)
        .alert(
            restoreReportAlert?.headline ?? "",
            isPresented: Binding(
                get: { !isChildPageActive && restoreReportAlert != nil },
                set: { if !$0 { restoreReportAlert = nil } }
            ),
            presenting: restoreReportAlert
        ) { _ in
            Button("知道了", role: .cancel) { restoreReportAlert = nil }
        } message: { report in
            Text(report.formattedMessage)
        }
        .alert(
            "提示",
            isPresented: Binding(
                get: { !isChildPageActive && (hubNoticeMessage != nil || viewModel.actionMessage != nil) },
                set: { newValue in
                    if !newValue {
                        hubNoticeMessage = nil
                        viewModel.dismissMessage()
                    }
                }
            )
        ) {
            Button("知道了", role: .cancel) {
                hubNoticeMessage = nil
                viewModel.dismissMessage()
            }
        } message: {
            Text(hubNoticeMessage ?? viewModel.actionMessage ?? "")
        }
        .pageLifecycleLog("BackupSyncHubPage") {
            "iCloudAuto=\(iCloudAutomatic) webdavAuto=\(webDAVAutoSync) childActive=\(isChildPageActive)"
        }
    }

    // MARK: - 三个核心分组

    private var localBackupSection: some View {
        Section {
            Button {
                isExportSheetPresented = true
            } label: {
                BackupHubNavigationRow(
                    systemImage: "square.and.arrow.up",
                    title: String(localized: "导出备份"),
                    showsProBadge: showsExportProBadge
                )
            }
            .buttonStyle(AppRowHighlightButtonStyle())
            .accessibilityIdentifier("backup.hub.export")

            Button {
                isRestorePickerPresented = true
            } label: {
                BackupHubNavigationRow(
                    systemImage: "square.and.arrow.down",
                    title: String(localized: "从文件恢复")
                )
            }
            .buttonStyle(AppRowHighlightButtonStyle())
            .accessibilityIdentifier("backup.hub.restore")
        } header: {
            Text("本地备份")
        }
    }

    private var cloudBackupSection: some View {
        Section {
            NavigationLink {
                ICloudBackupDetailView(controller: container.iCloudBackupController)
                    .onAppear { isChildPageActive = true }
                    .onDisappear { isChildPageActive = false }
            } label: {
                ICloudBackupHubRow(
                    store: container.iCloudBackupController.store,
                    automatic: iCloudAutomatic,
                    intervalHours: iCloudIntervalHours,
                    showsProBadge: showsICloudProBadge
                )
            }
            .accessibilityIdentifier("backup.hub.icloud")

            NavigationLink {
                WebDAVBackupDetailView(
                    viewModel: viewModel,
                    credentialState: $webDAVCredentialState,
                    isActive: $isChildPageActive
                )
            } label: {
                BackupHubNavigationRow(
                    systemImage: "externaldrive",
                    title: String(localized: "WebDAV 备份"),
                    subtitle: webDAVSummaryText,
                    showsProBadge: showsWebDAVProBadge,
                    showsDisclosureIndicator: false,
                    subtitleIsWarning: !viewModel.webDAVRetryQueue.isEmpty
                )
            }
            .accessibilityIdentifier("backup.hub.webdav")
        } header: {
            Text("云端备份")
        }
    }

    private var resetSection: some View {
        Section {
            NavigationLink {
                ConfigTransferView(
                    mode: .resetOnly,
                    onResetAllData: { try await AppDataReset.perform(using: container) }
                )
            } label: {
                BackupHubNavigationRow(
                    systemImage: "arrow.counterclockwise",
                    title: String(localized: "重置设置与数据"),
                    showsDisclosureIndicator: false
                )
            }
            .accessibilityIdentifier("backup.hub.reset")
        } header: {
            Text("重置")
        }
    }

    // MARK: - 摘要计算（无可靠数据时不编造“已上传/已连接”）

    private var webDAVSummaryText: String {
        let trimmed = webDAVEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, WebDAVBackupClient.resolveDirectory(from: trimmed) != nil else {
            return String(localized: "未配置")
        }
        if !viewModel.webDAVRetryQueue.isEmpty {
            return String(localized: "有 \(viewModel.webDAVRetryQueue.count) 项待重试")
        }
        let host = URL(string: trimmed)?.host ?? ""
        let connectionText = viewModel.webDAVHasVerifiedConnection
            ? String(localized: "已连接")
            : String(localized: "待检查")
        if webDAVAutoSync {
            let interval = webDAVAutoSyncIntervalHours == 24
                ? String(localized: "每天")
                : String(localized: "每 \(webDAVAutoSyncIntervalHours) 小时")
            return host.isEmpty ? "\(interval) · \(connectionText)" : "\(host) · \(interval) · \(connectionText)"
        }
        return host.isEmpty
            ? String(localized: "\(connectionText) · 自动备份关闭")
            : String(localized: "\(host) · 自动备份关闭")
    }

    // MARK: - 凭据、自动触发与本地恢复校验

    private func handleWebDAVTargetFieldChange(endpoint: String, username: String, isEndpoint: Bool) {
        let changed = isEndpoint
            ? webDAVCredentialState.handleEndpointChange(endpoint, username: username)
            : webDAVCredentialState.handleUsernameChange(username, endpoint: endpoint)
        if changed, !viewModel.isVerifiedScopeMatching(endpoint: endpoint, username: username) {
            viewModel.clearWebDAVRemoteState()
        }
        WebDAVBackgroundSyncScheduler.shared.scheduleFromCurrentSettings()
    }

    private func loadCredentialsIfNeeded() {
        webDAVCredentialState.loadInitial(
            endpoint: webDAVEndpoint,
            username: webDAVUsername,
            allowLegacyFallback: WebDAVCredentialStore.canMigrateLegacyPassword(
                for: webDAVEndpoint,
                username: webDAVUsername
            )
        )
    }

    private func triggerWebDAVAutoSyncOnceIfNeeded() {
        guard !didCheckWebDAVAutoSync else { return }
        didCheckWebDAVAutoSync = true
        let initialConfiguration = webDAVCredentialState.configuration(
            endpoint: webDAVEndpoint,
            username: webDAVUsername
        )
        Task {
            await viewModel.loadSummary()
            let currentConfiguration = webDAVCredentialState.configuration(
                endpoint: webDAVEndpoint,
                username: webDAVUsername
            )
            guard currentConfiguration == initialConfiguration else { return }
            await viewModel.performWebDAVAutoSyncIfNeeded(
                configuration: currentConfiguration,
                enabled: webDAVAutoSync,
                intervalHours: webDAVAutoSyncIntervalHours
            )
        }
    }

    private func inspectPickedBackup(_ url: URL) async {
        isInspectingRestoreFile = true
        defer { isInspectingRestoreFile = false }
        do {
            let prepared = try await coordinator.inspectRestoreSource(at: url)
            preparedRestore = prepared
        } catch LocalBackupArchiveError.configurationFileDetected {
            pendingConfigImportURL = ConfigImportSheetItem(url: url)
        } catch {
            hubNoticeMessage = String(localized: "读取备份失败：\(error.localizedDescription)")
        }
    }
}

/// 独立观察 `ICloudBackupStore`，让一级页摘要随上传与连接状态实时刷新而不拖累整个页面重绘。
private struct ICloudBackupHubRow: View {
    @ObservedObject var store: ICloudBackupStore
    let automatic: Bool
    let intervalHours: Int
    let showsProBadge: Bool

    private var summaryText: String {
        let modeText: String = automatic
            ? BackupIntervalFormatter.iCloudLabel(forHours: intervalHours)
            : String(localized: "手动")
        if let latest = store.records.first {
            if latest.uploadError != nil {
                return String(localized: "\(modeText) · 上传失败")
            }
            if latest.isUploaded {
                return String(localized: "\(modeText) · \(latest.modifiedAt.formatted(date: .abbreviated, time: .shortened)) 已上传")
            }
            return String(localized: "\(modeText) · 等待上传")
        }
        if store.accountID != nil {
            return String(localized: "\(modeText) · 暂无备份")
        }
        if automatic {
            return String(localized: "自动备份已开启 · 待检查")
        }
        return String(localized: "手动 · 待检查")
    }

    var body: some View {
        BackupHubNavigationRow(
            systemImage: "icloud",
            title: String(localized: "iCloud 备份"),
            subtitle: summaryText,
            showsProBadge: showsProBadge,
            showsDisclosureIndicator: false
        )
    }
}
