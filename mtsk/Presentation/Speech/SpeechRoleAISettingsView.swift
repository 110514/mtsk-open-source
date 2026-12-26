import SwiftUI

struct SpeechRoleAISettingsView: View {
    let customOnly: Bool
    @State private var settings: SpeechRoleAISettings
    init(customOnly: Bool = false) {
        self.customOnly = customOnly
        var value = SpeechRoleAISettings.load()
        value.useOfficialGateway = false
        _settings = State(initialValue: value)
    }

    @State private var apiKey = ""
    @State private var allowed = false
    @State private var message: String?

    var body: some View {
        Form {
            if !settings.usesOfficialGateway {
                Section {
                    TextField("完整 HTTPS chat/completions 地址", text: $settings.endpoint)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .accessibilityIdentifier("speech.roles.ai.endpoint")
                    TextField("模型名称", text: $settings.model)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("API Key（无鉴权服务可留空）", text: $apiKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: {
                    Text("OpenAI 兼容接口")
                } footer: {
                    Text("使用你自己的文本分析服务。请填写服务商提供的完整接口地址，例如 https://你的服务/v1/chat/completions。密钥保存在本机钥匙串，与听书语音服务分开。")
                }
            }
            Section {
                Toggle("允许发送本章进行角色分析", isOn: $allowed)
                    .accessibilityIdentifier("speech.roles.ai.consent")
                if settings.usesOfficialGateway {
                    if !OfficialReaderSpeechWebsite.isConfigured() {
                        Text(OfficialReaderSpeechWebsite.unavailableInSelfBuiltMessage)
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("主动获取说话人或角色音色建议时，当前章节正文会发送给小米 MiMo。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Text("点击“获取 AI 建议”后，当前章节正文和待确认对白会发送至上方服务，用于建议候选角色。服务可能收费，其数据处理规则由服务商决定。更改接口或模型后需重新允许。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Button("保存 AI 配置") { save() }
                .disabled(!settings.isConfigured)
                .accessibilityIdentifier("speech.roles.ai.save")
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .appSettingsSurface()
        .navigationTitle("AI 角色分析")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            allowed = settings.isConsented
            apiKey = KeychainCredentialStore.shared.string(for: settings.credentialAccount) ?? ""
        }
        .onChange(of: settings.endpoint) { _ in
            allowed = false
            apiKey = ""
            // Revocation is immediate, even if the form is subsequently dismissed without saving.
            revokeConsent()
        }
        .onChange(of: settings.model) { _ in allowed = false; revokeConsent() }
        .onChange(of: settings.useOfficialGateway) { _ in allowed = false; revokeConsent() }
        .onChange(of: allowed) { value in if !value { revokeConsent() } }
    }

    private func revokeConsent() {
        var stored = SpeechRoleAISettings.load()
        stored.consentFingerprint = nil
        try? stored.save()
    }

    private func save() {
        // Normalize a copy: mutating the fields here would trigger onChange and revoke the just-saved consent.
        var draft = settings
        if !OfficialReaderSpeechWebsite.isConfigured() {
            draft.useOfficialGateway = false
        }
        draft.endpoint = draft.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.model = draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard draft.isConfigured else { return }
        if !draft.usesOfficialGateway {
            let saved: Bool
            if apiKey.isEmpty { saved = KeychainCredentialStore.shared.remove(account: draft.credentialAccount) }
            else { saved = KeychainCredentialStore.shared.save(apiKey, for: draft.credentialAccount, accessibility: .whenUnlockedThisDeviceOnly) }
            guard saved else { message = String(localized: "密钥保存失败，请重试。"); return }
        }
        draft.consentFingerprint = allowed ? draft.fingerprint : nil
        do { try draft.save(); message = String(localized: "已保存。可在待确认对白中获取 AI 建议。") }
        catch { message = String(localized: "配置保存失败：\(error.localizedDescription)") }
    }
}
