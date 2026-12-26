//
//  WebDAVBackupDetailView.swift
//  mtsk
//
//  「备份与同步 → WebDAV 备份」二级详情页。
//  - 首次设置与编辑均使用独立草稿，验证通过后才提交，失败保留草稿，取消不改原配置；
//  - 已配置后仅展示主机名与「编辑」；列表读取成功才显示「已连接」；
//  - 切换服务器或账号实质变更时暂停自动备份，避免向新目标静默上传；
//  - 恢复均走只读预览，确认时复核会话与远端摘要；写入提交期间禁用取消与下拉关闭；
//  - 删除使用 allowsFullSwipe: false + 二次确认；预览/历史恢复重试均只重新预览。
//

import SwiftUI

struct WebDAVBackupDetailView: View {
    @EnvironmentObject private var container: DependencyContainer
    @ObservedObject var viewModel: MeViewModel
    @Binding var credentialState: WebDAVCredentialFormState
    @Binding var isActive: Bool

    @AppStorage("webdav.endpoint") private var endpoint = ""
    @AppStorage("webdav.username") private var username = ""
    @AppStorage("webdav.autoSync") private var autoSync = false
    @AppStorage("webdav.autoSyncIntervalHours") private var intervalHours = 24
    @AppStorage("webdav.restoreStrategy") private var restoreStrategyRaw = BackupRestoreMergeStrategy.keepNewer.rawValue

    @State private var setupDraft = WebDAVServerDraftState(endpoint: "", username: "")
    @State private var didSeedSetupDraft = false
    @State private var isVerifyingDraft = false
    @State private var setupVerificationGeneration = 0
    @State private var isDetailVisible = false
    @State private var showsAccountEditor = false
    @State private var showsPreviewSheet = false
    @State private var deleteCandidate: WebDAVBackupRemoteFile?
    @State private var retryDeleteCandidate: WebDAVRetryItem?
    @State private var paywallFeature: PremiumFeature?
    @State private var localMessage: String?

    private var configuration: WebDAVBackupConfiguration {
        credentialState.configuration(endpoint: endpoint, username: username)
    }

    private var isConfigured: Bool {
        configuration.isUsable
    }

    private var serverHostDisplay: String {
        URL(string: endpoint)?.host ?? String(localized: "已配置服务器")
    }

    private var restoreStrategy: BackupRestoreMergeStrategy {
        BackupRestoreMergeStrategy(rawValue: restoreStrategyRaw) ?? .keepNewer
    }

    private var showsProBadge: Bool {
        !container.entitlementStore.isUnlocked(.backupExport)
    }

    var body: some View {
        List {
            if !isConfigured {
                inlineSetupSection
            } else {
                connectionSection
                optionsSection
                recordsSection
                managementSection
            }
        }
        .appSettingsSurface()
        .tint(XiangseStyle.accent)
        .navigationTitle("WebDAV 备份")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            isActive = true
            isDetailVisible = true
            if !didSeedSetupDraft {
                didSeedSetupDraft = true
                setupDraft = WebDAVServerDraftState(
                    endpoint: endpoint,
                    username: username,
                    allowLegacyFallback: WebDAVCredentialStore.canMigrateLegacyPassword(
                        for: endpoint,
                        username: username
                    )
                )
            }
        }
        .onDisappear {
            isActive = false
            isDetailVisible = false
            setupVerificationGeneration &+= 1
        }
        .sheet(isPresented: $showsAccountEditor) {
            WebDAVServerEditorSheet(
                initialEndpoint: endpoint,
                initialUsername: username,
                viewModel: viewModel,
                onCommit: { verified in
                    commitVerifiedDraft(verified)
                }
            )
        }
        .sheet(isPresented: $showsPreviewSheet, onDismiss: {
            if !viewModel.isCommittingWebDAVRestore {
                viewModel.cancelWebDAVRestorePreview()
            }
        }) {
            if let session = viewModel.webDAVRestoreSession {
                WebDAVRestorePreviewSheet(
                    viewModel: viewModel,
                    session: session,
                    onConfirm: {
                        Task {
                            let succeeded = await viewModel.confirmWebDAVRestore(
                                configuration: configuration,
                                verifyRemoteUnchanged: true
                            )
                            if succeeded {
                                showsPreviewSheet = false
                            }
                        }
                    },
                    onCancel: {
                        guard !viewModel.isCommittingWebDAVRestore else { return }
                        viewModel.cancelWebDAVRestorePreview()
                        showsPreviewSheet = false
                    }
                )
                .interactiveDismissDisabled(viewModel.isCommittingWebDAVRestore)
            }
        }
        .premiumPaywallSheet(feature: $paywallFeature)
        .alert(
            "删除这份远端备份？",
            isPresented: Binding(
                get: { deleteCandidate != nil },
                set: { if !$0 { deleteCandidate = nil } }
            ),
            presenting: deleteCandidate
        ) { file in
            Button("取消", role: .cancel) { deleteCandidate = nil }
            Button("删除", role: .destructive) {
                deleteCandidate = nil
                Task {
                    await viewModel.deleteWebDAVBackup(file, configuration: configuration)
                }
            }
        } message: { file in
            Text("将从 WebDAV 服务器永久删除「\(file.name)」。本机数据不受影响。")
        }
        .alert(
            "重试删除远端备份？",
            isPresented: Binding(
                get: { retryDeleteCandidate != nil },
                set: { if !$0 { retryDeleteCandidate = nil } }
            ),
            presenting: retryDeleteCandidate
        ) { item in
            Button("取消", role: .cancel) { retryDeleteCandidate = nil }
            Button("确认删除", role: .destructive) {
                retryDeleteCandidate = nil
                Task {
                    await viewModel.confirmRetryWebDAVDelete(item, configuration: configuration)
                }
            }
        } message: { item in
            Text("将从 WebDAV 服务器删除「\(item.file?.name ?? String(localized: "所选文件"))」。本机数据不受影响。")
        }
        .alert(
            "提示",
            isPresented: Binding(
                get: { isActive && !showsPreviewSheet && !showsAccountEditor && (localMessage != nil || viewModel.actionMessage != nil) },
                set: { newValue in
                    if !newValue {
                        localMessage = nil
                        viewModel.dismissMessage()
                    }
                }
            )
        ) {
            Button("知道了", role: .cancel) {
                localMessage = nil
                viewModel.dismissMessage()
            }
        } message: {
            Text(localMessage ?? viewModel.actionMessage ?? "")
        }
        .overlay {
            if viewModel.isSyncingBackup && !showsPreviewSheet {
                ProgressView("处理中…")
                    .padding(AppSpacing.standard)
                    .appBlurBackground(in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .pageLifecycleLog("WebDAVBackupDetailView") {
            "configured=\(isConfigured) verified=\(viewModel.webDAVHasVerifiedConnection) files=\(viewModel.webDAVRemoteFiles.count)"
        }
    }

    // MARK: - 未配置时的独立草稿表单

    private var inlineSetupSection: some View {
        Section {
            WebDAVServerFieldsSection(draft: $setupDraft)
            Button {
                Task { await verifyAndCommitSetupDraft() }
            } label: {
                HStack {
                    if isVerifyingDraft {
                        ProgressView().controlSize(.small)
                        Text("正在验证连接…")
                    } else {
                        Label("验证并保存", systemImage: "checkmark.shield")
                    }
                }
            }
            .disabled(isVerifyingDraft || !setupDraft.isUsable)
            .accessibilityIdentifier("webdav.setup.verify")
        } header: {
            Text("连接服务器")
        } footer: {
            Text("地址填写到目录即可（坚果云填写 https://dav.jianguoyun.com/dav/ 会自动使用 mtsk 子目录，请使用第三方应用密码）。验证通过后才会保存，密码仅存入系统钥匙串。")
        }
    }

    // MARK: - 已配置页面

    private var connectionSection: some View {
        Section {
            HStack(spacing: AppSpacing.compact) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(serverHostDisplay)
                        .font(.body)
                        .foregroundStyle(Color.skin(.primaryText))
                    Text(viewModel.isVerifiedScopeMatching(endpoint: endpoint, username: username)
                         ? String(localized: "已连接")
                         : String(localized: "待验证"))
                        .font(.footnote)
                        .foregroundStyle(Color.skin(.secondaryText))
                }
                Spacer()
                Button("编辑") {
                    showsAccountEditor = true
                }
                .foregroundStyle(XiangseStyle.accent)
            }
            .padding(.vertical, 2)
        } header: {
            Text("连接")
        }
    }

    private var optionsSection: some View {
        Section {
            Button {
                Task {
                    do {
                        try await PremiumBackupAccess.requireExport(using: container.premiumGate)
                        let current = configuration
                        let succeeded = await viewModel.uploadBackupToWebDAV(configuration: current)
                        if succeeded {
                            credentialState.commitConfirmedPassword(for: current)
                        }
                    } catch let required as PremiumRequiredError {
                        paywallFeature = required.feature
                    } catch {
                        localMessage = String(localized: "WebDAV 备份未执行：\(error.localizedDescription)")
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
            .disabled(viewModel.isSyncingBackup || !isConfigured)
            .accessibilityIdentifier("webdav.backup.now")

            Toggle(isOn: $autoSync) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动备份")
                    if autoSync {
                        Text("每 \(intervalHours) 小时 · 由系统安排")
                            .font(.footnote)
                            .foregroundStyle(Color.skin(.secondaryText))
                    }
                }
            }
            .accessibilityIdentifier("webdav.backup.autoSync")

            if autoSync {
                Stepper("备份间隔 \(intervalHours) 小时", value: $intervalHours, in: 1...168)
            }
        } header: {
            Text("备份选项")
        } footer: {
            Text("自动备份只按间隔上传文件，恢复需手动预览并确认。上传后按现有规则保留最新备份（默认 10 份，手动上传同样参与清理）。")
        }
    }

    private var recordsSection: some View {
        Section {
            Button {
                Task { await verifyAndRefresh() }
            } label: {
                HStack {
                    if viewModel.isRefreshingWebDAV {
                        ProgressView().controlSize(.small)
                        Text("正在读取云端列表…")
                    } else {
                        Label("刷新备份列表", systemImage: "arrow.clockwise")
                    }
                }
            }
            .disabled(viewModel.isRefreshingWebDAV || !isConfigured)
            .accessibilityIdentifier("webdav.backup.refresh")

            if viewModel.webDAVRemoteFiles.isEmpty {
                Text(viewModel.isVerifiedScopeMatching(endpoint: endpoint, username: username)
                     ? String(localized: "WebDAV 目录里暂无备份文件。")
                     : String(localized: "尚未读取云端备份列表。"))
                    .font(.footnote)
                    .foregroundStyle(Color.skin(.secondaryText))
            } else {
                ForEach(viewModel.webDAVRemoteFiles) { file in
                    remoteFileRow(file)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteCandidate = file
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
            }
        } header: {
            Text("备份记录")
        }
    }

    private func remoteFileRow(_ file: WebDAVBackupRemoteFile) -> some View {
        let metaParts = [
            file.modifiedAt.map { $0.formatted(date: .abbreviated, time: .shortened) },
            file.size.map(LocalBackupCoordinator.formatBytes)
        ].compactMap { $0 }
        return BackupRecordActionRow(
            title: file.name,
            subtitle: metaParts.joined(separator: " · "),
            isDisabled: viewModel.isRefreshingWebDAV || viewModel.isSyncingBackup,
            previewLabel: String(localized: "预览并恢复"),
            previewIcon: "doc.text.magnifyingglass",
            deleteLabel: String(localized: "删除远端"),
            onPreview: { Task { await startPreview(for: file) } },
            onDelete: { deleteCandidate = file }
        )
    }

    private var managementSection: some View {
        Section {
            NavigationLink {
                WebDAVActivityHistoryView(
                    viewModel: viewModel,
                    configuration: configuration,
                    onRetryPreview: { item in
                        Task { await retryPreview(for: item) }
                    },
                    onRequestDeleteRetry: { item in
                        retryDeleteCandidate = item
                    }
                )
            } label: {
                HStack {
                    Text("操作记录与重试")
                        .foregroundStyle(Color.skin(.primaryText))
                    Spacer()
                    if !viewModel.webDAVRetryQueue.isEmpty {
                        Text("\(viewModel.webDAVRetryQueue.count) 项待重试")
                            .font(.footnote)
                            .foregroundStyle(AppPalette.warning)
                    } else if !viewModel.webDAVSyncHistory.isEmpty {
                        Text("\(viewModel.webDAVSyncHistory.count) 条")
                            .font(.footnote)
                            .foregroundStyle(Color.skin(.secondaryText))
                    }
                }
            }
            .accessibilityIdentifier("webdav.backup.history")
        } header: {
            Text("管理")
        }
    }

    // MARK: - 动作

    private func verifyAndCommitSetupDraft() async {
        let submitted = setupDraft
        guard submitted.isUsable else { return }
        setupVerificationGeneration &+= 1
        let generation = setupVerificationGeneration
        isVerifyingDraft = true
        defer {
            if generation == setupVerificationGeneration {
                isVerifyingDraft = false
            }
        }
        let outcome = await viewModel.verifyWebDAVDraft(configuration: submitted.configuration())
        guard generation == setupVerificationGeneration,
              setupDraft == submitted,
              isDetailVisible else {
            return
        }
        switch outcome {
        case .success(let verified):
            commitVerifiedDraft(verified)
        case .failure(let error):
            localMessage = String(localized: "WebDAV 连接验证失败：\(error.localizedDescription)")
        }
    }

    private func commitVerifiedDraft(_ verified: MeViewModel.WebDAVVerifiedDraftResult) {
        let targetConfig = verified.configuration
        let change = WebDAVConnectionChangeGuard.applyConnectionChange(
            endpoint: targetConfig.endpoint,
            username: targetConfig.username,
            in: .standard,
            scheduleWhenStandard: false
        )
        if change.targetChanged {
            viewModel.clearWebDAVRemoteState()
        }
        endpoint = targetConfig.endpoint
        username = targetConfig.username
        credentialState.updatePassword(
            targetConfig.password,
            endpoint: targetConfig.endpoint,
            username: targetConfig.username
        )
        if !targetConfig.password.isEmpty {
            credentialState.commitConfirmedPassword(for: targetConfig)
        }
        viewModel.publishVerifiedWebDAVConnection(verified)
        WebDAVBackgroundSyncScheduler.shared.scheduleFromCurrentSettings()
        if change.didPauseAutoSync {
            localMessage = String(localized: "服务器或账号已变更，已暂停自动备份，请确认后重新开启。")
        }
    }

    private func verifyAndRefresh() async {
        let current = configuration
        let succeeded = await viewModel.refreshWebDAVBackups(configuration: current)
        if succeeded, configuration == current {
            credentialState.commitConfirmedPassword(for: current)
        }
    }

    private func startPreview(for file: WebDAVBackupRemoteFile) async {
        await viewModel.previewWebDAVBackup(
            file,
            configuration: configuration,
            initialStrategy: restoreStrategy
        )
        if viewModel.webDAVRestoreSession != nil {
            showsPreviewSheet = true
        }
    }

    private func retryPreview(for item: WebDAVRetryItem) async {
        let ok = await viewModel.retryWebDAVOperation(
            item,
            configuration: configuration,
            initialStrategy: restoreStrategy
        )
        if ok, viewModel.webDAVRestoreSession != nil {
            showsPreviewSheet = true
        }
    }
}

// MARK: - 服务器编辑弹窗（独立草稿）

private struct WebDAVServerFieldsSection: View {
    @Binding var draft: WebDAVServerDraftState

    var body: some View {
        TextField("WebDAV 地址", text: Binding(get: { draft.endpoint }, set: { draft.updateEndpoint($0) }))
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
            .keyboardType(.URL)
        TextField("用户名（匿名可留空）", text: Binding(get: { draft.username }, set: { draft.updateUsername($0) }))
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
        SecureField("密码（匿名可留空）", text: Binding(get: { draft.password }, set: { draft.updatePassword($0) }))
            .textContentType(.password)
    }
}

private struct WebDAVServerEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: MeViewModel
    let onCommit: (MeViewModel.WebDAVVerifiedDraftResult) -> Void

    @State private var draft: WebDAVServerDraftState
    @State private var isVerifying = false
    @State private var verificationGeneration = 0
    @State private var isSheetVisible = false
    @State private var editorError: String?

    init(
        initialEndpoint: String,
        initialUsername: String,
        viewModel: MeViewModel,
        onCommit: @escaping (MeViewModel.WebDAVVerifiedDraftResult) -> Void
    ) {
        self.viewModel = viewModel
        self.onCommit = onCommit
        _draft = State(initialValue: WebDAVServerDraftState(
            endpoint: initialEndpoint,
            username: initialUsername,
            allowLegacyFallback: WebDAVCredentialStore.canMigrateLegacyPassword(
                for: initialEndpoint,
                username: initialUsername
            )
        ))
    }

    var body: some View {
        CompatibleNavigationRoot {
            Form {
                Section {
                    WebDAVServerFieldsSection(draft: $draft)
                } footer: {
                    Text("密码存入系统钥匙串，不进入备份文件。修改地址或账号会清空旧密码草稿、旧列表与预览，并暂停自动备份。")
                }

                if let editorError {
                    Section {
                        Text(editorError)
                            .font(.footnote)
                            .foregroundStyle(AppPalette.warning)
                    }
                }

                Section {
                    Button {
                        Task { await verifyAndSave() }
                    } label: {
                        HStack {
                            if isVerifying {
                                ProgressView().controlSize(.small)
                                Text("正在验证连接…")
                            } else {
                                Text("验证并保存")
                            }
                        }
                    }
                    .disabled(isVerifying || !draft.isUsable)
                }
            }
            .appSettingsSurface()
            .tint(XiangseStyle.accent)
            .navigationTitle("服务器设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        verificationGeneration &+= 1
                        isSheetVisible = false
                        dismiss()
                    }
                }
            }
            .onAppear {
                isSheetVisible = true
            }
            .onDisappear {
                isSheetVisible = false
                verificationGeneration &+= 1
            }
        }
    }

    private func verifyAndSave() async {
        let submitted = draft
        guard submitted.isUsable else { return }
        verificationGeneration &+= 1
        let generation = verificationGeneration
        editorError = nil
        isVerifying = true
        defer {
            if generation == verificationGeneration {
                isVerifying = false
            }
        }
        let outcome = await viewModel.verifyWebDAVDraft(configuration: submitted.configuration())
        guard generation == verificationGeneration,
              draft == submitted,
              isSheetVisible else {
            return
        }
        switch outcome {
        case .success(let verified):
            onCommit(verified)
            dismiss()
        case .failure(let error):
            editorError = String(localized: "连接验证失败，已保留当前草稿：\(error.localizedDescription)")
        }
    }
}

// MARK: - 恢复预览与冲突弹窗

private struct WebDAVRestorePreviewSheet: View {
    @ObservedObject var viewModel: MeViewModel
    let session: WebDAVRestorePreviewSession
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        CompatibleNavigationRoot {
            List {
                if let notice = viewModel.actionMessage,
                   !notice.isEmpty,
                   notice != session.preview.conflictSummary {
                    Section {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(AppPalette.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Section {
                    Text(session.file.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.skin(.primaryText))
                    Text(session.preview.conflictSummary)
                        .font(.footnote)
                        .foregroundStyle(Color.skin(.secondaryText))
                    BackupKeyValueRow(title: String(localized: "云端较新"), value: "\(session.preview.remoteNewerCount)")
                    BackupKeyValueRow(title: String(localized: "本地较新"), value: "\(session.preview.localNewerCount)")
                    BackupKeyValueRow(title: String(localized: "云端新增"), value: "\(session.preview.onlyRemoteCount)")
                } header: {
                    Text("备份信息")
                }

                Section {
                    Picker(
                        "合并策略",
                        selection: Binding(
                            get: { session.strategy },
                            set: { viewModel.updateWebDAVRestoreStrategy($0) }
                        )
                    ) {
                        ForEach(BackupRestoreMergeStrategy.allCases) { strategy in
                            Text(strategy.title).tag(strategy)
                        }
                    }
                    .pickerStyle(.menu)

                    NavigationLink {
                        WebDAVConflictListView(viewModel: viewModel, session: session)
                    } label: {
                        HStack {
                            Text("查看冲突")
                            Spacer()
                            Text("\(session.preview.conflictDetails.count) 条")
                                .foregroundStyle(Color.skin(.secondaryText))
                                .monospacedDigit()
                        }
                    }
                    .disabled(session.preview.conflictDetails.isEmpty)
                } header: {
                    Text("冲突处理")
                } footer: {
                    Text("策略仅对存在冲突的记录生效。点击右上角「恢复」前不会修改任何本机数据。")
                }
            }
            .appSettingsSurface()
            .tint(XiangseStyle.accent)
            .navigationTitle("恢复预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                        .disabled(viewModel.isCommittingWebDAVRestore)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: onConfirm) {
                        Text("恢复").fontWeight(.semibold)
                    }
                    .disabled(viewModel.isSyncingBackup || viewModel.isCommittingWebDAVRestore)
                    .accessibilityIdentifier("webdav.restore.confirm")
                }
            }
            .backupBusyOverlay(
                viewModel.isCommittingWebDAVRestore
                    ? String(localized: "正在写入备份数据…")
                    : (viewModel.isSyncingBackup ? String(localized: "正在校验远端文件…") : nil)
            )
        }
    }
}

private struct WebDAVConflictListView: View {
    @ObservedObject var viewModel: MeViewModel
    let session: WebDAVRestorePreviewSession

    var body: some View {
        List {
            Section {
                ForEach(session.preview.conflictDetails.prefix(80)) { detail in
                    VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                        HStack {
                            Text(detail.title.isEmpty ? detail.id : detail.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.skin(.primaryText))
                            Spacer()
                            Text(detail.recordKind.title)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.skin(.fieldFill), in: Capsule())
                            Text(detail.kind.title)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(XiangseStyle.accent.opacity(0.12), in: Capsule())
                        }
                        if !detail.author.isEmpty {
                            Text(detail.author)
                                .font(.caption)
                                .foregroundStyle(Color.skin(.secondaryText))
                        }
                        Text("云端：\(detail.remoteUpdatedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2)
                            .foregroundStyle(Color.skin(.secondaryText))
                        Text(detail.localUpdatedAt.map { String(localized: "本地：\($0.formatted(date: .abbreviated, time: .shortened))") } ?? String(localized: "本地：不存在"))
                            .font(.caption2)
                            .foregroundStyle(Color.skin(.secondaryText))

                        AppSegmentedControl(
                            options: WebDAVRestoreRecordDecision.allCases.map { ($0, $0.title) },
                            selection: Binding(
                                get: { viewModel.webDAVRestoreSession?.recordDecisions[detail.id] ?? .useGlobal },
                                set: { viewModel.setWebDAVRestoreDecision(recordKey: detail.id, decision: $0) }
                            ),
                            style: .surface,
                            height: 32
                        )
                    }
                    .padding(.vertical, AppSpacing.xSmall)
                }
            } footer: {
                if session.preview.conflictDetails.count > 80 {
                    Text("仅显示前 80 条冲突，其余 \(session.preview.conflictDetails.count - 80) 条会按全局合并策略自动处理。")
                }
            }
        }
        .appSettingsSurface()
        .tint(XiangseStyle.accent)
        .navigationTitle("查看冲突")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 操作记录与安全重试

private struct WebDAVActivityHistoryView: View {
    @ObservedObject var viewModel: MeViewModel
    let configuration: WebDAVBackupConfiguration
    let onRetryPreview: (WebDAVRetryItem) -> Void
    let onRequestDeleteRetry: (WebDAVRetryItem) -> Void

    var body: some View {
        List {
            if !viewModel.webDAVRetryQueue.isEmpty {
                Section {
                    ForEach(viewModel.webDAVRetryQueue) { item in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                                Text(item.kind == .restore ? String(localized: "预览备份") : item.kind.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.skin(.primaryText))
                                if let file = item.file {
                                    Text(file.name)
                                        .font(.caption)
                                        .foregroundStyle(Color.skin(.secondaryText))
                                }
                                Text(item.message)
                                    .font(.caption2)
                                    .foregroundStyle(Color.skin(.secondaryText))
                                    .lineLimit(3)
                            }
                            Spacer()
                            Button(retryButtonTitle(for: item.kind)) {
                                handleRetry(item)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(XiangseStyle.accent)
                            .disabled(viewModel.isSyncingBackup || viewModel.isRefreshingWebDAV || !configuration.isUsable)
                        }
                    }
                } header: {
                    Text("失败重试")
                } footer: {
                    Text("恢复与预览类失败重试时仅重新执行只读预览，确认后才会写入本机数据；删除类重试会再次确认。")
                }
            }

            Section {
                if viewModel.webDAVSyncHistory.isEmpty {
                    Text("暂无操作记录。")
                        .font(.footnote)
                        .foregroundStyle(Color.skin(.secondaryText))
                } else {
                    ForEach(viewModel.webDAVSyncHistory) { entry in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: entry.success ? "checkmark.circle" : "exclamationmark.triangle")
                                .foregroundStyle(entry.success ? AppPalette.success : AppPalette.warning)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.operation.title)
                                    .foregroundStyle(Color.skin(.primaryText))
                                Text(entry.message)
                                    .font(.caption)
                                    .foregroundStyle(Color.skin(.secondaryText))
                                    .lineLimit(2)
                                Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2)
                                    .foregroundStyle(Color.skin(.tertiaryText))
                            }
                        }
                    }
                }
            } header: {
                Text("操作记录")
            }
        }
        .appSettingsSurface()
        .tint(XiangseStyle.accent)
        .navigationTitle("操作记录")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func retryButtonTitle(for kind: WebDAVRetryKind) -> String {
        switch kind {
        case .preview, .restore:
            return String(localized: "重新预览")
        case .delete:
            return String(localized: "确认重试")
        case .upload, .list:
            return String(localized: "重试")
        }
    }

    private func handleRetry(_ item: WebDAVRetryItem) {
        switch item.kind {
        case .preview, .restore:
            onRetryPreview(item)
        case .delete:
            onRequestDeleteRetry(item)
        case .upload, .list:
            Task {
                await viewModel.retryWebDAVOperation(item, configuration: configuration)
            }
        }
    }
}
