//
//  VoicePackManagerView.swift
//  mtsk
//
//  Manages imported TTS voice packs (Legado HttpTTS, custom mtsk-voicepack, and future offline packs):
//  import from URL / deep link / JSON / file, create/edit rules, login config, test connection,
//  select voices, secret-free JSON export, and delete protection.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct VoicePackManagerView: View {
    @EnvironmentObject private var container: DependencyContainer
    @ObservedObject var store: TTSProfileStore
    @ObservedObject var importCoordinator: VoicePackImportCoordinator
    @ObservedObject var sessionStore: ReadAloudSessionStore
    let consentStore: CloudTTSConsentStore

    @State private var showsTextURLImportSheet = false
    @State private var importLink = ""
    @State private var pendingOnlineImport: String?
    @State private var showsFilePicker = false
    @State private var loginSheetProfile: TTSProviderProfile?
    @State private var consentPromptProfile: TTSProviderProfile?
    @State private var pendingAfterConsentAction: ((TTSProviderProfile) -> Void)?
    @State private var consentApprovedProfile: TTSProviderProfile?
    @State private var testStatusByID: [UUID: TestStatus] = [:]
    @State private var deleteBlockedProfile: TTSProviderProfile?
    @State private var deleteConfirmProfile: TTSProviderProfile?
    @State private var exportItem: ShareFileItem?
    @State private var statusBanner: String?
    @State private var allowsCustomThirdParty = SpeechAccessPolicy.allowsCustomThirdPartyTTS()
    @State private var paywallFeature: PremiumFeature?
    @State private var pendingUnlockAction: (() -> Void)?

    private enum TestStatus {
        case running
        case success(String)
        case failure(String)
    }

    @MainActor
    init(
        store: TTSProfileStore = .shared,
        importCoordinator: VoicePackImportCoordinator = .shared,
        sessionStore: ReadAloudSessionStore = .shared,
        consentStore: CloudTTSConsentStore = .shared
    ) {
        self.store = store
        self.importCoordinator = importCoordinator
        self.sessionStore = sessionStore
        self.consentStore = consentStore
    }

    private var packs: [TTSProviderProfile] {
        store.importedVoicePacks
    }

    var body: some View {
        applyActionPresentation(to: applyImportPresentation(to: baseList))
            .onAppear {
                allowsCustomThirdParty = SpeechAccessPolicy.allowsCustomThirdPartyTTS()
                importCoordinator.beginManagerPresentation()
            }
            .onDisappear {
                importCoordinator.endManagerPresentation()
            }
            .onReceive(PremiumGate.observedAccess(for: .customThirdPartyTTS)) { allowsCustomThirdParty = $0 }
            .onChangeCompat(of: importCoordinator.paywallFeature) { feature in
                guard let feature else { return }
                paywallFeature = feature
                importCoordinator.paywallFeature = nil
            }
            .premiumPaywallSheet(feature: $paywallFeature) { _ in
                allowsCustomThirdParty = true
                let action = pendingUnlockAction
                pendingUnlockAction = nil
                action?()
            }
    }

    private func requireCustomThirdPartyAccess(_ onGranted: @escaping () -> Void) {
        if allowsCustomThirdParty {
            onGranted()
            return
        }
        pendingUnlockAction = onGranted
        Task {
            do {
                try await SpeechAccessPolicy.requireResolvedCustomThirdPartyTTS()
                allowsCustomThirdParty = true
                let action = pendingUnlockAction
                pendingUnlockAction = nil
                action?()
            } catch is CancellationError {
                pendingUnlockAction = nil
            } catch let required as PremiumRequiredError {
                paywallFeature = required.feature
            } catch {
                pendingUnlockAction = nil
                statusBanner = error.localizedDescription
            }
        }
    }

    private var baseList: some View {
        List {
            importEntrySection

            if packs.isEmpty {
                emptyStateSection
            } else {
                importedPacksSection
            }
        }
        .appSettingsSurface()
        .navigationTitle("朗读语音包")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                let exportable = packs.filter { !$0.isOfficial && $0.kind != .system && $0.kind != .localModel }
                if !exportable.isEmpty {
                    Menu {
                        Button("导出全部为红笺语音包 (.json)") {
                            exportProfiles(exportable, format: .mtskVoicePack)
                        }
                        if exportable.contains(where: { $0.voicePackConfig?.httpRule != nil }) {
                            Button("导出阅读 HttpTTS (.json)") {
                                exportProfiles(exportable, format: .legadoHTTPTTS)
                            }
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("导出语音包")
                }
            }
        }
    }

    private func applyImportPresentation<Content: View>(to content: Content) -> some View {
        content
            .sheet(isPresented: $showsTextURLImportSheet, onDismiss: finishOnlineImport) {
                urlOrTextImportSheet
            }
            .sheet(isPresented: $showsFilePicker) {
                LocalDocumentImportPicker(
                    allowedContentTypes: Self.importableFileContentTypes,
                    allowsMultipleSelection: false,
                    onPick: { result in
                        showsFilePicker = false
                        switch result {
                        case .success(let urls):
                            if let url = urls.first {
                                Task { await importCoordinator.importFromFileURL(url) }
                            }
                        case .failure(let error):
                            statusBanner = String(localized: "选择文件失败：\(error.localizedDescription)")
                        }
                    },
                    onCancel: { showsFilePicker = false }
                )
            }
            .sheet(item: $importCoordinator.pendingImport) { pending in
                VoicePackImportPreviewSheet(coordinator: importCoordinator, pending: pending)
            }
            .alert("语音包导入", isPresented: Binding(
                get: { importCoordinator.errorMessage != nil },
                set: { if !$0 { importCoordinator.clearError() } }
            )) {
                Button("确定", role: .cancel) { importCoordinator.clearError() }
            } message: {
                Text(importCoordinator.errorMessage ?? "")
            }
            .onReceive(importCoordinator.$toastMessage.compactMap { $0 }) { msg in
                statusBanner = msg
                importCoordinator.clearToast()
            }
    }

    private func applyActionPresentation<Content: View>(to content: Content) -> some View {
        content
            .sheet(item: $loginSheetProfile) { target in
                VoicePackLoginSheet(profile: target, service: container.legadoAccessActionService)
            }
            .sheet(item: $consentPromptProfile, onDismiss: {
                let action = pendingAfterConsentAction
                pendingAfterConsentAction = nil
                let consented = consentApprovedProfile
                consentApprovedProfile = nil
                if let consented {
                    action?(consented)
                }
            }) { target in
                CloudTTSConsentView(profile: target) {
                    consentStore.grant(for: target)
                    consentApprovedProfile = target
                }
            }
            .sheet(item: $exportItem) { share in
                VoicePackShareSheet(activityItems: [share.fileURL])
            }
            .alert("停止朗读后删除？", isPresented: Binding(
                get: { deleteBlockedProfile != nil },
                set: { if !$0 { deleteBlockedProfile = nil } }
            )) {
                Button("停止朗读并删除", role: .destructive) {
                    if let target = deleteBlockedProfile {
                        deleteBlockedProfile = nil
                        sessionStore.stop()
                        performDelete(target)
                    }
                }
                Button("取消", role: .cancel) { deleteBlockedProfile = nil }
            } message: {
                Text("「\(deleteBlockedProfile?.name ?? "")」正在用于当前有声朗读。")
            }
            .alert("删除语音包？", isPresented: Binding(
                get: { deleteConfirmProfile != nil },
                set: { if !$0 { deleteConfirmProfile = nil } }
            )) {
                Button("删除", role: .destructive) {
                    if let target = deleteConfirmProfile {
                        deleteConfirmProfile = nil
                        performDelete(target)
                    }
                }
                Button("取消", role: .cancel) { deleteConfirmProfile = nil }
            } message: {
                Text("删除「\(deleteConfirmProfile?.name ?? "")」后，其本地保存的登录凭据和规则也会一并清除。")
            }
    }

    // MARK: - Sections

    private var importEntrySection: some View {
        Section {
            Button {
                requireCustomThirdPartyAccess {
                    importLink = ""
                    showsTextURLImportSheet = true
                }
            } label: {
                HStack {
                    Label("链接 / 粘贴 JSON / legado 协议导入", systemImage: "link.badge.plus")
                    if !allowsCustomThirdParty {
                        Spacer()
                        PremiumFeatureBadge()
                    }
                }
            }
            .accessibilityIdentifier("voicepack.import.link.button")

            Button {
                requireCustomThirdPartyAccess {
                    showsFilePicker = true
                }
            } label: {
                HStack {
                    Label("从本地文件导入 (.json / .zip / .mtskvoice)", systemImage: "doc.badge.plus")
                    if !allowsCustomThirdParty {
                        Spacer()
                        PremiumFeatureBadge()
                    }
                }
            }
            .accessibilityIdentifier("voicepack.import.file.button")

            if importCoordinator.isLoading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在解析或解压语音包…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if let statusBanner {
                Text(statusBanner)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("导入语音包")
        } footer: {
            Text("支持阅读（Legado）httpTTS JSON、legado://import/httpTTS?src=… 链接，以及离线 Piper / VITS / Matcha / Kokoro (.zip / .tar.bz2 / .mtskvoice) 模型包。")
        }
    }

    private var emptyStateSection: some View {
        Section("已导入语音包") {
            VStack(alignment: .leading, spacing: 6) {
                Text("暂无已导入的语音包")
                    .font(.subheadline.weight(.medium))
                Text("可通过阅读 TTS 订阅链接、GitHub 公开规则 JSON 或自定义请求模板一键导入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
        }
    }

    private var importedPacksSection: some View {
        Section("已导入语音包 (\(packs.count))") {
            ForEach(packs) { pack in
                packRow(pack)
            }
        }
    }

    private func packRow(_ pack: TTSProviderProfile) -> some View {
        let isActive = store.activeProfileID == pack.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Button {
                    activatePack(pack)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(pack.name)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                if isActive {
                                    Text("使用中")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Text(packSubtitle(pack))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)

                Menu {
                    Button {
                        activatePack(pack)
                    } label: {
                        Label("设为当前朗读引擎", systemImage: "checkmark.circle")
                    }

                    Button {
                        runTestWithConsentGuard(pack)
                    } label: {
                        Label("测试连通性 / 试合成", systemImage: "waveform.badge.magnifyingglass")
                    }

                    if pack.kind == .httpTTS, let httpRule = pack.voicePackConfig?.httpRule,
                       (!httpRule.parseLoginUIFields().isEmpty || !(httpRule.loginUrl ?? "").isEmpty) {
                        Button {
                            withConsent(pack) { loginSheetProfile = $0 }
                        } label: {
                            Label("账号 / 登录凭据", systemImage: "person.badge.key")
                        }
                    }

                    if pack.voicePackConfig?.httpRule != nil {
                        Button {
                            exportProfiles([pack], format: .legadoHTTPTTS)
                        } label: {
                            Label("导出为阅读 HttpTTS JSON", systemImage: "square.and.arrow.up")
                        }
                    }

                    if pack.kind != .localModel {
                        Button {
                            exportProfiles([pack], format: .mtskVoicePack)
                        } label: {
                            Label("导出为红笺语音包 JSON", systemImage: "doc.text")
                        }
                    }

                    Divider()

                    Button(role: .destructive) {
                        requestDelete(pack)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("语音包操作 \(pack.name)")
            }

            if let config = pack.voicePackConfig, config.supportsVoiceSelection {
                Picker("音色", selection: Binding(
                    get: { pack.voice.isEmpty ? (config.availableVoices.first?.id ?? "") : pack.voice },
                    set: { newVoice in
                        var updated = pack
                        updated.voice = newVoice
                        store.updateVoicePackProfile(updated)
                    }
                )) {
                    ForEach(config.availableVoices) { option in
                        Text(option.name).tag(option.id)
                    }
                }
                .pickerStyle(.menu)
                .font(.caption)
            } else if let config = pack.voicePackConfig, !config.availableVoices.isEmpty {
                Text("当前规则音色固定，不支持切换音色")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let status = testStatusByID[pack.id] {
                testStatusView(status)
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                requestDelete(pack)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func testStatusView(_ status: TestStatus) -> some View {
        switch status {
        case .running:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在测试合成…").font(.caption).foregroundStyle(.secondary)
            }
        case .success(let message):
            Label(message, systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .failure(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    // MARK: - Sub-sheets

    private var urlOrTextImportSheet: some View {
        CompatibleNavigationRoot {
            VStack(alignment: .leading, spacing: 14) {
                Text("输入语音包链接，或直接从剪贴板导入阅读（Legado）HttpTTS JSON。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                TextField("语音包链接", text: $importLink)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)

                HStack {
                    Button {
                        importOnlineInput(UIPasteboard.general.string ?? "")
                    } label: {
                        Label("从剪贴板导入", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(AppSecondaryButtonStyle())

                    Button {
                        importOnlineInput(importLink)
                    } label: {
                        Text("解析并预览")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AppPrimaryButtonStyle())
                    .disabled(VoicePackImportParser.extractRemoteSourceURL(from: importLink) == nil)
                }

                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("导入在线语音包")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showsTextURLImportSheet = false }
                }
            }
        }
    }

    private func importOnlineInput(_ text: String) {
        pendingOnlineImport = text
        showsTextURLImportSheet = false
    }

    private func finishOnlineImport() {
        guard let text = pendingOnlineImport else { return }
        pendingOnlineImport = nil
        Task { await importCoordinator.importFromInput(text) }
    }

    // MARK: - Actions

    private func packSubtitle(_ pack: TTSProviderProfile) -> String {
        var parts = [pack.kind.displayName]
        if let offline = pack.voicePackConfig?.offlinePack {
            parts.append(offline.engine.displayName)
            if offline.installedBytes > 0 {
                parts.append(ByteCountFormatter.string(fromByteCount: offline.installedBytes, countStyle: .file))
            }
        } else if let host = URL(string: pack.endpoint)?.host, !host.isEmpty {
            parts.append(host)
        }
        if !pack.voice.isEmpty {
            parts.append(String(localized: "音色: \(pack.voice)"))
        }
        return parts.joined(separator: " · ")
    }

    private static var importableFileContentTypes: [UTType] {
        var types: [UTType] = [.json, .zip, .bz2, .gzip, .archive]
        if let mtskVoice = UTType(filenameExtension: VoicePackArchiveInstaller.fileExtension) {
            types.append(mtskVoice)
        }
        if let tar = UTType("public.tar-archive") {
            types.append(tar)
        }
        return types
    }

    private func withConsent(_ pack: TTSProviderProfile, perform: @escaping (TTSProviderProfile) -> Void) {
        requireCustomThirdPartyAccess {
            if pack.kind.isCloudProvider && !consentStore.isGranted(for: pack) {
                pendingAfterConsentAction = perform
                consentPromptProfile = pack
            } else {
                perform(pack)
            }
        }
    }

    private func activatePack(_ pack: TTSProviderProfile) {
        withConsent(pack) { selected in
            store.selectProfile(selected)
            statusBanner = String(localized: "已切换到「\(selected.name)」")
        }
    }

    private func runTestWithConsentGuard(_ pack: TTSProviderProfile) {
        withConsent(pack, perform: runConnectionTest)
    }

    private func runConnectionTest(_ pack: TTSProviderProfile) {
        testStatusByID[pack.id] = .running
        Task {
            do {
                let provider = TTSProviderFactory.makeProvider(for: pack, consent: consentStore)
                let output = try await provider.synthesize(
                    TTSSynthesisRequest(
                        text: "你好，朗读语音包连通性测试。",
                        voice: pack.voice.isEmpty ? nil : pack.voice,
                        speed: pack.synthesisOptions.speed,
                        format: pack.synthesisOptions.format,
                        profileID: pack.id
                    )
                )
                switch output {
                case .audio(let artifact):
                    let kb = Double(artifact.audioData.count) / 1024.0
                    let formatName = artifact.format.rawValue.uppercased()
                    let formattedKB = String(format: "%.1f", kb)
                    testStatusByID[pack.id] = .success(
                        String(localized: "合成成功（\(formatName), \(formattedKB) KB）")
                    )
                case .system:
                    testStatusByID[pack.id] = .success(String(localized: "系统引擎就绪"))
                }
            } catch {
                testStatusByID[pack.id] = .failure(error.localizedDescription)
            }
        }
    }

    private func requestDelete(_ pack: TTSProviderProfile) {
        if sessionStore.activeProfile.id == pack.id && sessionStore.phase != .idle {
            deleteBlockedProfile = pack
        } else {
            deleteConfirmProfile = pack
        }
    }

    private func performDelete(_ pack: TTSProviderProfile) {
        store.deleteProfile(pack)
        statusBanner = String(localized: "已删除「\(pack.name)」")
    }

    private func exportProfiles(_ targetPacks: [TTSProviderProfile], format: VoicePackImportFormat) {
        do {
            let data: Data
            let fileBaseName: String
            switch format {
            case .legadoHTTPTTS:
                data = try VoicePackExportSerializer.exportLegadoJSON(profiles: targetPacks)
                fileBaseName = targetPacks.count == 1 ? "\(targetPacks[0].name)-httpTTS" : "legado-httpTTS"
            case .mtskVoicePack:
                data = try VoicePackExportSerializer.exportMTSKPackageJSON(
                    profiles: targetPacks,
                    packageName: targetPacks.count == 1 ? targetPacks[0].name : String(localized: "红笺语音包合集")
                )
                fileBaseName = targetPacks.count == 1 ? "\(targetPacks[0].name)-voicepack" : "mtsk-voicepacks"
            case .offlineArchive:
                throw VoicePackExportError.noExportableProfiles
            }

            let sanitizedName = fileBaseName
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(sanitizedName).json")
            try data.write(to: tempURL, options: .atomic)
            exportItem = ShareFileItem(fileURL: tempURL)
        } catch {
            statusBanner = error.localizedDescription
        }
    }
}

private struct ShareFileItem: Identifiable {
    let id = UUID()
    let fileURL: URL
}

private struct VoicePackShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
