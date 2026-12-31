//
//  TTSConfigSettingsView.swift
//  mtsk
//
//  Created by Antigravity on 2026/9/18.
//

import AVFoundation
import SwiftUI

/// 听书设置（硬化-4 凭据隔离）：草稿按 Provider 隔离存放，
/// 切换 Provider 自动读写各自草稿，保存时只写选中 kind 的 profile 与凭据。
/// 终结旧“OpenAI Key 写进 MiniMax / 切 MiMo 删 Key”串扰；豆包按 schema 出完整字段。
struct TTSConfigSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    /// iOS 16.x path 根栈上「语音包管理」经根路由推入；其余系统沿用页面内 NavigationLink。
    var onOpenVoicePackManager: (() -> Void)? = nil
    private var usesRootRouteNavigation: Bool {
        RootNavigationMechanism.usesPathDrivenStack && onOpenVoicePackManager != nil
    }

    init(onOpenVoicePackManager: (() -> Void)? = nil) {
        self.onOpenVoicePackManager = onOpenVoicePackManager
    }
    @ObservedObject private var store = TTSProfileStore.shared
    @ObservedObject private var session = ReadAloudSessionStore.shared
    /// 语音包登录 / 选音色入口（导入的 HTTP TTS 包）复用 VoicePackManagerView 的登录表单。
    @EnvironmentObject private var container: DependencyContainer
    @State private var loginSheetProfile: TTSProviderProfile?
    @AppStorage(ReadAloudPositionPreference.defaultsKey) private var positionPreference = ReadAloudPositionPreference.ask
    @AppStorage(SpeechListeningQuickStart.defaultsKey) private var defaultsForNewBooks: Data?

    @State private var diskCacheBytes: Int64 = 0
    @State private var showClearCacheAlert: Bool = false
    @State private var allowsCustomThirdParty = SpeechAccessPolicy.allowsCustomThirdPartyTTS()
    @State private var paywallFeature: PremiumFeature?
    @State private var pendingUnlockAction: (() -> Void)?

    // MARK: - Draft State（按 kind 隔离，未保存前不碰 store/Keychain/Session）

    private struct ProviderDraft {
        var endpoint: String = ""
        var model: String = ""
        var voice: String = ""
        var credentials: [String: String] = [:]
    }

    private static let draftKinds: [TTSProviderKind] = [.mimo, .system, .openAICompatible, .minimax, .doubao]

    @State private var draftOfficial = false
    @State private var officialVoice = ""
    @State private var draftKind: TTSProviderKind = .system
    @State private var draftCustomKind: TTSProviderKind = .openAICompatible
    @State private var providerDrafts: [TTSProviderKind: ProviderDraft] = [:]
    @State private var draftPlaybackRate: Float = 1.0
    @State private var draftEnablePrefetch: Bool = true
    @State private var draftEnableContinuousSynthesis: Bool = true
    @State private var draftEnableAdaptiveDirector: Bool = false

    /// Identity of the draft configuration a fetched model list belongs to.
    /// A response is only applied while the draft still matches this source,
    /// so switching endpoint/provider/credential mid-flight cannot leak the
    /// previous configuration's models into the current draft.
    private struct RemoteModelsSource: Equatable {
        var kind: TTSProviderKind
        var endpoint: String
        var apiKey: String
    }

    @State private var remoteModels: [String] = []
    @State private var remoteModelsSource: RemoteModelsSource?
    @State private var modelFetchGeneration = 0
    @State private var isFetchingModels = false
    @State private var modelFetchMessage: String?
    @State private var isTestingConnection = false
    @State private var testResultMessage: String = ""
    @State private var showTestResult = false
    @State private var pendingCloudConsent: TTSProviderProfile?
    @State private var consentAction: ConsentAction = .save
    @State private var closeAfterConsent = false
    @State private var consentStatus = ""

    private enum ConsentAction { case save, test }

    private var draftProfile: TTSProviderProfile {
        if draftOfficial {
            var profile = store.profiles.first(where: { $0.isOfficial }) ?? OfficialTTSConfig.profile
            profile.voice = officialVoice
            return profile
        }
        if (draftKind == .httpTTS || draftKind == .localModel), store.activeProfile.isImportedVoicePack {
            return store.activeProfile
        }
        let preset: TTSProviderProfile
        switch draftKind {
        case .mimo: preset = .defaultMiMo
        case .minimax: preset = .defaultMiniMax
        case .doubao: preset = .defaultDoubao
        case .system: preset = .defaultSystem
        default: preset = .defaultOpenAI
        }
        return TTSProviderProfile(
            name: draftKind.displayName, kind: draftKind,
            endpoint: draft.endpoint.isEmpty ? preset.endpoint : draft.endpoint,
            model: draft.model.isEmpty ? preset.model : draft.model, voice: draft.voice
        )
    }

    // MiMo 音色读取 Provider 唯一目录（PR-A：消除 Settings 与 Provider 两套定义漂移）
    private var mimoVoices: [MiMoVoiceDescriptor] { MiMoTTSProvider.catalogVoices }

    private var draft: ProviderDraft {
        providerDrafts[draftKind] ?? ProviderDraft()
    }

    var body: some View {
        // 纸色主题下换掉系统灰底和白色行底（与听书设置页的卡片同色）；经典保持系统表单原样。
        Form {
            modelSelectionSection.inkListRowSurface()
            voicePackSection.inkListRowSurface()
            if draftOfficial {
                Section { OfficialSpeechVoicePicker(selection: $officialVoice) }.inkListRowSurface()
            } else {
                modelConfigurationSection.inkListRowSurface()
            }
            playbackSection.inkListRowSurface()
            cacheSection.inkListRowSurface()
            cloudPrivacySection.inkListRowSurface()
        }
        .appSettingsSurface()
        .onChangeCompat(of: store.activeProfileID) { _ in
            if store.activeProfile.isImportedVoicePack {
                draftOfficial = false
                draftKind = store.activeProfile.kind
            } else if draftKind == .httpTTS || draftKind == .localModel {
                draftKind = store.activeProfile.kind
            }
        }
        .onChangeCompat(of: draftKind) { _ in invalidateRemoteModels() }
        .onChangeCompat(of: draft.endpoint) { _ in invalidateRemoteModels() }
        .onChangeCompat(of: providerDrafts[.openAICompatible]?.credentials["apiKey"] ?? "") { _ in
            invalidateRemoteModels()
        }
        .navigationTitle("听书设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") {
                    dismiss()
                }
                .appChromeFont(size: 16)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    if !draftOfficial && draftKind != .system && !allowsCustomThirdParty {
                        paywallFeature = .customThirdPartyTTS
                        return
                    }
                    if !CloudTTSConsentStore.shared.isGranted(for: draftProfile) {
                        consentAction = .save
                        pendingCloudConsent = draftProfile
                    } else if saveDraft() {
                        dismiss()
                    }
                }
                .appChromeFont(size: 16, weight: .semibold)
            }
        }
        .onAppear {
            loadDraftsFromStore()
            refreshCacheSize()
        }
        .alert("确认清空缓存", isPresented: $showClearCacheAlert) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                TTSAudioCache.shared.clearAll()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    refreshCacheSize()
                }
            }
        } message: {
            Text("将删除本地已缓存的听书音频文件，不影响配置与书籍。")
        }
        .alert("连接测试", isPresented: $showTestResult) {
            Button("好", role: .cancel) {}
        } message: {
            Text(testResultMessage)
        }
        .sheet(item: $loginSheetProfile) { target in
            VoicePackLoginSheet(
                profile: target,
                service: container.legadoAccessActionService,
                store: store
            )
        }
        .sheet(item: $pendingCloudConsent, onDismiss: {
            if closeAfterConsent { dismiss() }
        }) { profile in
            CloudTTSConsentView(profile: profile) {
                switch consentAction {
                case .save: closeAfterConsent = saveDraft()
                case .test: performDraftConnectionTest()
                }
            }
        }
        .onReceive(PremiumGate.observedAccess(for: .customThirdPartyTTS)) { allowed in
            allowsCustomThirdParty = allowed
            if !allowed && !draftOfficial && draftKind != .system {
                draftKind = .system
            }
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
                testResultMessage = error.localizedDescription
                showTestResult = true
            }
        }
    }

    private var cloudPrivacySection: some View {
        Section(header: Text("隐私")) {
            Text("云端听书会向所选服务发送朗读文字。首次使用或更换服务配置时需要确认；系统语音由 iOS 处理，不使用这些云端服务。")
            Link("隐私政策", destination: AppAnnouncements.privacyPolicyURL)
            Button("撤回全部云端授权并使用系统语音", role: .destructive) {
                CloudTTSConsentStore.shared.revokeAll()
                session.stop()
                store.selectKind(.system)
                draftOfficial = false
                draftKind = .system
                consentStatus = "已撤回授权并停止云端听书。此前发送的数据需联系服务商处理。"
            }
            .accessibilityIdentifier("tts.consent.revoke")
            if !consentStatus.isEmpty { Text(consentStatus) }
        }
    }

    // MARK: - 1. Model Selection Section

    @ViewBuilder
    private var modelSelectionSection: some View {
        Section(header: Text("语音模型"), footer: Text("修改语音模型和播放设置后，点右上角「保存」生效。")) {
            modelRow(
                title: "自定义小米 MiMo",
                subtitle: "拟真 AI 语音 · 支持官方音色 (BYOK)",
                icon: "sparkles",
                isSelected: !draftOfficial && draftKind == .mimo,
                locked: !allowsCustomThirdParty
            ) {
                requireCustomThirdPartyAccess {
                    draftOfficial = false
                    draftKind = .mimo
                }
            }

            modelRow(
                title: "系统语音",
                subtitle: "由 iOS 系统语音处理（免费）",
                icon: "iphone",
                isSelected: !draftOfficial && draftKind == .system,
                locked: false
            ) {
                draftOfficial = false
                draftKind = .system
            }

            modelRow(
                title: "自定义 AI 模型 (BYOK)",
                subtitle: "支持 OpenAI 兼容 / MiniMax / 豆包",
                icon: "slider.horizontal.3",
                isSelected: !draftOfficial && [.openAICompatible, .minimax, .doubao].contains(draftKind),
                locked: !allowsCustomThirdParty
            ) {
                requireCustomThirdPartyAccess {
                    draftOfficial = false
                    draftKind = draftCustomKind
                }
            }
        }
    }

    private var voicePackSection: some View {
        Section(header: Text("语音包")) {
            if usesRootRouteNavigation {
                Button { onOpenVoicePackManager?() } label: { voicePackRowLabel }
                    .buttonStyle(AppRowHighlightButtonStyle())
            } else {
                NavigationLink { VoicePackManagerView() } label: { voicePackRowLabel }
            }
        }
    }

    @ViewBuilder
    private func voicePackLink(_ title: String) -> some View {
        if usesRootRouteNavigation {
            Button(title) { onOpenVoicePackManager?() }
        } else {
            NavigationLink(title) { VoicePackManagerView() }
        }
    }

    private var voicePackRowLabel: some View {
        HStack(spacing: AppSpacing.compact) {
            settingsIcon("waveform.and.mic", isSelected: store.activeProfile.isImportedVoicePack)

            VStack(alignment: .leading, spacing: 2) {
                Text("语音包管理").appChromeFont(size: 15, weight: .medium).foregroundStyle(InkPaper.primaryText)
                if store.activeProfile.isImportedVoicePack {
                    Text("当前使用：\(store.activeProfile.name)").appChromeFont(size: 12).foregroundStyle(XiangseStyle.readerAccent)
                } else {
                    Text("已导入 \(store.importedVoicePacks.count) 个 · 支持 Legado httpTTS、链接、剪贴板")
                        .appChromeFont(size: 12).foregroundStyle(InkPaper.secondaryText)
                }
            }

            Spacer()

            if !allowsCustomThirdParty {
                PremiumFeatureBadge()
            } else if store.activeProfile.isImportedVoicePack {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(XiangseStyle.readerAccent).appChromeFont(size: 18)
            }
        }
    }

    /// 设置行左侧的图标：统一一个颜色放在浅色圆角底上（以前蓝、橙、紫、青各一种）；选中项用强调色。
    private func settingsIcon(_ name: String, isSelected: Bool) -> some View {
        Image(systemName: name)
            .appChromeFont(size: 15, weight: .medium)
            .foregroundStyle(isSelected ? XiangseStyle.readerAccent : InkPaper.secondaryText)
            .frame(width: 32, height: 32)
            .background(RoundedRectangle(cornerRadius: AppRadius.small, style: .continuous)
                .fill(InkPaper.primaryText.opacity(0.06)))
    }

    private func modelRow(
        title: String,
        subtitle: String,
        icon: String,
        isSelected: Bool,
        locked: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: AppSpacing.compact) {
                settingsIcon(icon, isSelected: isSelected)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .appChromeFont(size: 15, weight: .medium)
                        .foregroundStyle(InkPaper.primaryText)
                    Text(subtitle)
                        .appChromeFont(size: 12)
                        .foregroundStyle(InkPaper.secondaryText)
                }

                Spacer()

                if locked {
                    PremiumFeatureBadge()
                } else {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .appChromeFont(size: 18)
                        .foregroundStyle(isSelected ? XiangseStyle.readerAccent : InkPaper.tertiaryText)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
    }

    // MARK: - 2. Model Configuration Section

    @ViewBuilder
    private var modelConfigurationSection: some View {
        if !allowsCustomThirdParty && draftKind != .system {
            Section(header: Text("第三方语音配置")) {
                Button {
                    paywallFeature = .customThirdPartyTTS
                } label: {
                    HStack {
                        Text("配置自定义第三方听书语音需要 Pro")
                            .foregroundStyle(InkPaper.secondaryText)
                        Spacer()
                        PremiumFeatureBadge()
                    }
                }
            }
        } else if draftKind == .mimo {
            Section(header: Text("MiMo 语音设置")) {
                Picker("选择音色", selection: draftVoiceBinding()) {
                    ForEach(mimoVoices, id: \.apiValue) { v in
                        Text(v.displayName).tag(v.apiValue)
                    }
                }

                credentialFields(for: .mimo)

                Button {
                    testDraftConnection()
                } label: {
                    HStack {
                        Spacer()
                        if isTestingConnection {
                            ProgressView().scaleEffect(0.85)
                            Text("测试中…")
                        } else {
                            Text("测试连接（会消耗一次合成额度）")
                        }
                        Spacer()
                    }
                }
                .disabled(isTestingConnection || currentDraftCredential("apiKey", kind: .mimo).isEmpty)
            }
        } else if draftKind == .system {
            Section(header: Text("系统语音设置")) {
                SystemSpeechVoicePicker(identifier: draftVoiceBinding())

                Button {
                    testDraftConnection()
                } label: {
                    HStack {
                        Spacer()
                        if isTestingConnection {
                            ProgressView().scaleEffect(0.85)
                            Text("测试中…")
                        } else {
                            Text("测试系统语音库")
                        }
                        Spacer()
                    }
                }
                .disabled(isTestingConnection)
            }
        } else if draftKind == .httpTTS || draftKind == .localModel {
            Section(header: Text("当前语音包")) {
                if store.activeProfile.isImportedVoicePack {
                    HStack {
                        Text("名称")
                        Spacer()
                        Text(store.activeProfile.name)
                            .foregroundStyle(.secondary)
                    }
                    if !store.activeProfile.endpoint.isEmpty {
                        HStack {
                            Text("服务地址")
                            Spacer()
                            Text(store.activeProfile.endpoint)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    if let options = store.activeProfile.voicePackConfig?.httpRule?.loginUIVoiceOptions,
                       !options.isEmpty {
                        // loginUi 预设音色（type=button、action 形如 p1()）：下拉直接选，
                        // 选中项打勾，选中后执行对应 action 并落盘 sourceVariables。
                        Picker("音色", selection: Binding(
                            get: {
                                HTTPTTSProvider(
                                    profile: store.activeProfile,
                                    environment: container.environment
                                ).selectedLoginUIVoiceID()
                                    ?? options.first?.id ?? ""
                            },
                            set: { selectLoginUIVoice($0) }
                        )) {
                            ForEach(options) { option in
                                Text(option.name).tag(option.id)
                            }
                        }
                    } else if !store.activeProfile.voice.isEmpty {
                        HStack {
                            Text("音色")
                            Spacer()
                            Text(store.activeProfile.voice)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    // 含 loginUi / 登录脚本的语音包（如 MiMo）：保存 Key 后仍能从这里打开登录页选音色。
                    if let httpRule = store.activeProfile.voicePackConfig?.httpRule,
                       (!httpRule.parseLoginUIFields().isEmpty || !(httpRule.loginUrl ?? "").isEmpty) {
                        Button {
                            loginSheetProfile = store.activeProfile
                        } label: {
                            Label("账号 / 选择音色", systemImage: "person.badge.key")
                        }
                        .accessibilityIdentifier("tts.voicepack.login.entry")
                    }
                    voicePackLink("切换 / 管理语音包")
                } else {
                    voicePackLink("选择或导入语音包")
                }
            }
        } else {
            Section(header: Text("自定义 AI 模型配置")) {
                Picker("服务商协议", selection: $draftCustomKind) {
                    Text("OpenAI 兼容协议").tag(TTSProviderKind.openAICompatible)
                    Text("MiniMax 语音").tag(TTSProviderKind.minimax)
                    Text("豆包 (火山引擎)").tag(TTSProviderKind.doubao)
                }
                .onChangeCompat(of: draftCustomKind) { newKind in
                    draftKind = newKind
                }

                HStack {
                    Text("接口地址")
                        .frame(width: 80, alignment: .leading)
                    TextField("https://...", text: draftFieldBinding(\.endpoint))
                        .appChromeFont(size: 13, design: .monospaced)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .multilineTextAlignment(.trailing)
                }

                credentialFields(for: draftKind)

                HStack {
                    Text("模型名称")
                        .frame(width: 80, alignment: .leading)
                    TextField("如 tts-1", text: draftFieldBinding(\.model))
                        .appChromeFont(size: 13, design: .monospaced)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .multilineTextAlignment(.trailing)
                }

                if draftKind == .openAICompatible {
                    if !remoteModels.isEmpty, remoteModelsSource == currentRemoteModelsSource {
                        Picker("服务端模型", selection: draftFieldBinding(\.model)) {
                            if !draft.model.isEmpty, !remoteModels.contains(draft.model) {
                                Text(draft.model).tag(draft.model)
                            }
                            ForEach(remoteModels, id: \.self) { model in
                                Text(model).tag(model)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    Button {
                        fetchRemoteModels()
                    } label: {
                        if isFetchingModels {
                            HStack {
                                ProgressView()
                                Text("正在获取模型列表…")
                            }
                        } else {
                            Text(remoteModels.isEmpty ? "获取模型列表" : "重新获取模型列表")
                        }
                    }
                    .disabled(isFetchingModels)
                    if let modelFetchMessage {
                        Text(modelFetchMessage)
                            .appChromeFont(size: 11)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Text("音色标识")
                        .frame(width: 80, alignment: .leading)
                    TextField("如 alloy", text: draftFieldBinding(\.voice))
                        .appChromeFont(size: 13, design: .monospaced)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .multilineTextAlignment(.trailing)
                }

                Text("自定义模型保存后生效；首次播放会验证连通性。")
                    .appChromeFont(size: 11)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 按 kind credentialSchema 动态生成凭据表单（豆包自动出现 AppID/Token/ResourceID）。
    @ViewBuilder
    private func credentialFields(for kind: TTSProviderKind) -> some View {
        let schema = kind.defaultCredentialSchema
        if !schema.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(schema, id: \.id) { desc in
                    VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                        HStack {
                            Text(desc.title + (desc.required ? " (必填)" : " (选填)"))
                                .appChromeFont(size: 14)
                            Spacer()
                            Text("BYOK 自带 Key")
                                .appChromeFont(size: 11)
                                .foregroundStyle(.secondary)
                        }
                        if desc.isSecret {
                            SecureField(desc.placeholder ?? "输入", text: draftCredentialBinding(kind: kind, id: desc.id))
                                .appChromeFont(size: 13, design: .monospaced)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                        } else {
                            TextField(desc.placeholder ?? "输入", text: draftCredentialBinding(kind: kind, id: desc.id))
                                .appChromeFont(size: 13, design: .monospaced)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                        }
                    }
                }
            }
            .padding(.vertical, 2)

            Text("凭据仅保存在本机 Keychain（点保存后写入），切换 Provider 不会串用其它 Key。")
                .appChromeFont(size: 11)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
        }
    }

    // MARK: - 3. Playback Section

    private var playbackSection: some View {
        Section(header: Text("听书播放")) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("语速")
                    Spacer()
                    Text(ListeningSpeed.title(Double(draftPlaybackRate)))
                        .appChromeFont(size: 13, weight: .medium, design: .monospaced)
                        .foregroundStyle(.secondary)
                }
                // 与播放器同一套 7 档（ListeningSpeed）。
                Slider(
                    value: Binding(
                        get: { Double(ListeningSpeed.nearestIndex(to: Double(draftPlaybackRate))) },
                        set: { draftPlaybackRate = Float(ListeningSpeed.presets[Int($0.rounded())]) }
                    ),
                    in: 0...Double(ListeningSpeed.presets.count - 1),
                    step: 1
                )
                .accessibilityLabel("语速")
                .accessibilityValue(ListeningSpeed.title(Double(draftPlaybackRate)))
            }

            Toggle("段落无缝连续预取", isOn: $draftEnablePrefetch)
            VStack(alignment: .leading, spacing: 4) {
                Toggle("同角色连续自然合成", isOn: $draftEnableContinuousSynthesis)
                Text("默认开启。多人听书时合并同角色相邻短句，减少句间停顿与云端请求。")
                    .appChromeFont(size: 12)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle("自适应演播导演（实验）", isOn: $draftEnableAdaptiveDirector)
                Text("仅对带明确语气提示或较长对白按需注入克制导演指令，自动过滤异常回退。")
                    .appChromeFont(size: 12)
                    .foregroundStyle(.secondary)
            }
            Picker("听书起点", selection: $positionPreference) {
                ForEach(ReadAloudPositionPreference.allCases, id: \.self) { preference in
                    Text(preference.title).tag(preference)
                }
            }
            if defaultsForNewBooks != nil {
                Button("恢复新书逐本选择声音") { defaultsForNewBooks = nil }
            }
        }
    }

    // MARK: - 4. Cache Section

    private var cacheSection: some View {
        Section(header: Text("本地缓存")) {
            HStack {
                Text("已缓存音频")
                Spacer()
                Text(TTSAudioCache.formatBytes(diskCacheBytes))
                    .foregroundStyle(.secondary)
            }

            Button("清空音频缓存", role: .destructive) {
                showClearCacheAlert = true
            }
        }
    }

    // MARK: - Draft Plumbing

    private func draftFieldBinding(_ keyPath: WritableKeyPath<ProviderDraft, String>) -> Binding<String> {
        Binding(
            get: { providerDrafts[draftKind]?[keyPath: keyPath] ?? "" },
            set: { providerDrafts[draftKind, default: ProviderDraft()][keyPath: keyPath] = $0 }
        )
    }

    private func draftVoiceBinding() -> Binding<String> {
        draftFieldBinding(\.voice)
    }

    /// Source identity for the model list of the current draft.
    private var currentRemoteModelsSource: RemoteModelsSource {
        let endpoint = draft.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return RemoteModelsSource(
            kind: draftKind,
            endpoint: endpoint.isEmpty ? "https://api.openai.com/v1" : endpoint,
            apiKey: currentDraftCredential("apiKey", kind: .openAICompatible)
        )
    }

    /// Drop any fetched/in-flight model list: it belongs to a previous
    /// draft configuration and must not be shown or selected for this one.
    private func invalidateRemoteModels() {
        modelFetchGeneration += 1
        remoteModels = []
        remoteModelsSource = nil
        isFetchingModels = false
        modelFetchMessage = nil
    }

    /// BYOK: pull `GET /v1/models` from the draft endpoint so the model
    /// can be picked instead of typed; failure keeps the text field.
    /// The result is bound to the source configuration captured at fetch
    /// time; if the draft changed meanwhile, the response is discarded.
    private func fetchRemoteModels() {
        let source = currentRemoteModelsSource
        modelFetchGeneration += 1
        let generation = modelFetchGeneration
        isFetchingModels = true
        modelFetchMessage = nil
        Task {
            let provider = OpenAICompatibleTTSProvider(
                baseURL: source.endpoint,
                apiKeyProvider: { source.apiKey }
            )
            var models: [String] = []
            var failureReason: String?
            do {
                models = try await provider.models()
            } catch {
                // 以前是 `(try? await provider.models()) ?? []`：401、404、超时都变成
                // 同一句「未获取到模型列表」，用户无从判断该改地址、换 Key 还是查网络。
                failureReason = (error as? TTSServiceError)?.diagnosticReason ?? error.localizedDescription
            }
            await MainActor.run {
                guard generation == modelFetchGeneration,
                      source == currentRemoteModelsSource else { return }
                isFetchingModels = false
                remoteModels = models
                remoteModelsSource = models.isEmpty ? nil : source
                let emptyHint = String(localized: "未获取到模型列表，可继续手动填写模型名称。")
                if let failureReason {
                    // 复用既有本地化文案，失败原因用诊断口径（不含响应体）附在后面。
                    modelFetchMessage = "\(emptyHint)（\(failureReason)）"
                } else if models.isEmpty {
                    modelFetchMessage = emptyHint
                } else {
                    modelFetchMessage = String(localized: "已获取 \(models.count) 个模型，可在上方选择。")
                }
            }
        }
    }

    private func draftCredentialBinding(kind: TTSProviderKind, id: String) -> Binding<String> {
        Binding(
            get: { providerDrafts[kind]?.credentials[id] ?? "" },
            set: {
                var d = providerDrafts[kind, default: ProviderDraft()]
                d.credentials[id] = $0
                providerDrafts[kind] = d
            }
        )
    }

    private func currentDraftCredential(_ id: String, kind: TTSProviderKind) -> String {
        (providerDrafts[kind]?.credentials[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 从 store 预填全部 kind 的草稿（各读各的凭据，互不串扰）。
    private func loadDraftsFromStore() {
        allowsCustomThirdParty = SpeechAccessPolicy.allowsCustomThirdPartyTTS()
        draftOfficial = store.activeProfile.isOfficial
        officialVoice = store.profiles.first(where: { $0.isOfficial })?.voice ?? ""
        if !allowsCustomThirdParty && store.activeProfile.accessTier == .customThirdParty {
            draftKind = .system
        } else {
            draftKind = store.activeProfile.kind
        }
        let customKinds: [TTSProviderKind] = [.openAICompatible, .minimax, .doubao]
        draftCustomKind = customKinds.contains(store.activeProfile.kind)
            ? store.activeProfile.kind : .openAICompatible
        draftPlaybackRate = session.playbackRate
        draftEnablePrefetch = store.enablePrefetch
        let directorFlag = SpeechDirectorFeatureFlag.current()
        draftEnableContinuousSynthesis = directorFlag.enableContinuousSynthesis
        draftEnableAdaptiveDirector = directorFlag.isEnabled && directorFlag.useAdaptiveDirector

        var seeded: [TTSProviderKind: ProviderDraft] = [:]
        for kind in Self.draftKinds {
            var d = ProviderDraft()
            if let existing = store.profiles.first(where: { $0.kind == kind && $0.isBuiltInPreset }) {
                d.endpoint = existing.endpoint
                d.model = existing.model
                d.voice = existing.voice
            } else {
                switch kind {
                case .mimo:
                    d.endpoint = MiMoTTSProvider.defaultEndpoint
                    d.model = MiMoTTSProvider.defaultModelName
                    d.voice = "冰糖"
                case .system:
                    d.voice = "zh-CN"
                case .minimax:
                    d.endpoint = "https://api.minimax.chat/v1/t2a_v2"
                    d.model = "speech-01-turbo"
                    d.voice = "male-qn-qingse"
                case .doubao:
                    d.endpoint = "https://openspeech.bytedance.com/api/v1/tts"
                    d.model = "volc.tts_v3.default"
                    d.voice = "zh_female_shuangkuai"
                case .openAICompatible, _:
                    d.endpoint = "https://api.openai.com/v1"
                    d.model = "tts-1"
                    d.voice = "alloy"
                }
            }
            if kind == .mimo {
                d.voice = MiMoTTSProvider.apiVoiceName(for: d.voice.isEmpty ? "冰糖" : d.voice)
            }
            if kind == .system, d.voice.isEmpty {
                d.voice = "zh-CN"
            }
            var creds: [String: String] = [:]
            for desc in kind.defaultCredentialSchema {
                // 注意：读各自内置 kind profile 的凭据；无 profile 时留空（不借用其它 kind 或导入包）
                let holder: TTSProviderProfile? = store.profiles.first(where: { $0.kind == kind && $0.isBuiltInPreset })
                creds[desc.id] = holder?.loadCredential(desc.id) ?? ""
            }
            d.credentials = creds
            seeded[kind] = d
        }
        providerDrafts = seeded
    }

    /// 保存：只写选中 kind（单次原子提交视角，见 commitSettingsDraft）。
    /// commit 失败（凭据写 Keychain 失败）则返回 false，调用方不 dismiss 并提示（审计 hardening-4 P2）。
    @discardableResult
    private func saveDraft() -> Bool {
        if draftOfficial {
            let profile = draftProfile
            let before = store.activeProfile
            store.withoutSessionSync {
                store.saveProfile(profile)
                store.selectProfile(profile)
            }
            let policyChanged = commitPlaybackPreferences()
            let profileChanged = store.activeProfile != before
            let snapshot = store.sessionSyncSnapshot(forceReconfigure: profileChanged || policyChanged)
            session.applySettingsCommit(snapshot, playbackRate: draftPlaybackRate)
            return true
        }
        if draftKind != .system, !allowsCustomThirdParty {
            paywallFeature = .customThirdPartyTTS
            return false
        }
        if (draftKind == .httpTTS || draftKind == .localModel), store.activeProfile.isImportedVoicePack {
            let policyChanged = commitPlaybackPreferences()
            if policyChanged, !session.segments.isEmpty, session.phase != .idle {
                session.applySettingsCommit(
                    store.sessionSyncSnapshot(forceReconfigure: true),
                    playbackRate: draftPlaybackRate
                )
            } else {
                session.setPlaybackRate(draftPlaybackRate)
            }
            return true
        }
        let d = draft
        var voice = d.voice
        if draftKind == .mimo {
            voice = MiMoTTSProvider.apiVoiceName(for: voice)
        }
        let snapshot: TTSProfileStore.SessionSyncSnapshot
        do {
            snapshot = try store.commitSettingsDraft(TTSProfileStore.SettingsDraft(
                kind: draftKind,
                endpoint: draftProfile.endpoint,
                model: draftProfile.model,
                voice: voice,
                credentials: d.credentials
            ), publishSessionSync: false)
        } catch let required as PremiumRequiredError {
            paywallFeature = required.feature
            return false
        } catch {
            testResultMessage = error.localizedDescription
            showTestResult = true
            return false
        }
        _ = commitPlaybackPreferences()
        session.applySettingsCommit(snapshot, playbackRate: draftPlaybackRate)
        return true
    }

    /// 提交除倍速外的播放偏好与导演策略；倍速由装配层用 `applySettingsCommit` 与配置快照统一应用，
    /// 返回策略是否变化（是否强制刷新由完整提交结束后统一决定）。
    @discardableResult
    private func commitPlaybackPreferences() -> Bool {
        if store.enablePrefetch != draftEnablePrefetch {
            store.enablePrefetch = draftEnablePrefetch
        }
        let previousFlag = SpeechDirectorFeatureFlag.current()
        let previousAdaptive = previousFlag.isEnabled && previousFlag.useAdaptiveDirector
        let policyChanged = (previousFlag.enableContinuousSynthesis != draftEnableContinuousSynthesis)
            || (previousAdaptive != draftEnableAdaptiveDirector)
        if previousFlag.enableContinuousSynthesis != draftEnableContinuousSynthesis {
            SpeechDirectorFeatureFlag.setContinuousSynthesisEnabled(draftEnableContinuousSynthesis)
        }
        if previousAdaptive != draftEnableAdaptiveDirector {
            SpeechDirectorFeatureFlag.setAdaptiveDirectorEnabled(draftEnableAdaptiveDirector)
        }
        return policyChanged
    }

    /// 草稿连接测试（MiMo/系统语音；自定义模型保存后首次播放验证）。
    /// loginUi 预设音色（如 MiMo 的 p1()/p2()）选中后执行对应 action 并落盘。
    private func selectLoginUIVoice(_ voiceID: String) {
        let profile = store.activeProfile
        let environment = container.environment
        Task { @MainActor in
            do {
                let provider = HTTPTTSProvider(profile: profile, environment: environment)
                let label = try await provider.selectLoginUIVoiceSerialized(voiceID) ?? voiceID
                var updated = store.profiles.first(where: { $0.id == profile.id }) ?? profile
                guard updated.voice != label else { return }
                updated.voice = label
                store.updateVoicePackProfile(updated)
            } catch {
                testResultMessage = error.localizedDescription
                showTestResult = true
            }
        }
    }

    private func testDraftConnection() {
        if !draftOfficial && draftKind != .system && !allowsCustomThirdParty {
            paywallFeature = .customThirdPartyTTS
            return
        }
        guard CloudTTSConsentStore.shared.isGranted(for: draftProfile) else {
            consentAction = .test
            pendingCloudConsent = draftProfile
            return
        }
        performDraftConnectionTest()
    }

    private func performDraftConnectionTest() {
        isTestingConnection = true
        Task {
            defer {
                Task { @MainActor in isTestingConnection = false }
            }
            do {
                if draftKind == .mimo {
                    let key = currentDraftCredential("apiKey", kind: .mimo)
                    let endpoint = draft.endpoint.isEmpty ? MiMoTTSProvider.defaultEndpoint : draft.endpoint
                    let model = draft.model.isEmpty ? MiMoTTSProvider.defaultModelName : draft.model
                    let base = MiMoTTSProvider(
                        endpoint: endpoint,
                        defaultModel: model,
                        apiKeyProvider: { key }
                    )
                    let provider = ConsentCheckingTTSProvider(base: base, profile: draftProfile, consent: .shared)
                    try await provider.testConnection()
                } else {
                    try await SystemTTSProvider().testConnection()
                }
                await MainActor.run {
                    testResultMessage = "连接成功，语音服务可用。"
                    showTestResult = true
                }
            } catch {
                await MainActor.run {
                    testResultMessage = "连接失败：\(error.localizedDescription)"
                    showTestResult = true
                }
            }
        }
    }

    private func refreshCacheSize() {
        diskCacheBytes = TTSAudioCache.shared.currentDiskUsageBytes()
    }
}
