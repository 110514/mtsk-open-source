//
//  TTSProfileStore.swift
//  mtsk
//
//  Created by Antigravity on 2026/9/18.
//

import Combine
import Foundation

@MainActor
final class TTSProfileStore: ObservableObject {
    static let shared = TTSProfileStore()

    private enum Key {
        static let profiles = "com.mtsk.tts.profiles.v2"
        static let activeProfileID = "com.mtsk.tts.active_profile_id.v2"
        static let maxCacheSize = "com.mtsk.tts.max_cache_size.v1"
        static let enablePrefetch = "com.mtsk.tts.enable_prefetch.v1"
        static let legacySystemVoice = "tr_speechVoiceIdentifier"
        static let systemVoiceMigrated = "com.mtsk.tts.system_voice_migrated.v1"
        static let legacySpeechMigrated = "com.mtsk.tts.legacy_speech_migrated.v1"
        static let readAloudPlaybackRate = "com.mtsk.readaloud.playback_rate"
        static let legacySpeechRate = "tr_speechRate"
        static let legacySpeechPitch = "tr_speechPitch"
        static let legacySpeechEngine = "tr_speechEngine"
        static let legacySpeechHTTPEndpoint = "tr_speechHTTPEndpoint"
        static let legacySpeechHTTPMethod = "tr_speechHTTPMethod"
        static let legacySpeechHTTPContentType = "tr_speechHTTPContentType"
        static let legacySpeechHTTPAuthTemplate = "tr_speechHTTPAuthTemplate"
        static let legacySpeechHTTPVoice = "tr_speechHTTPVoice"
        static let legacySpeechHTTPVoiceListCache = "tr_speechHTTPVoiceListCache"
        static let legacySpeechHTTPBodyTemplate = "tr_speechHTTPBodyTemplate"
        /// 整份已存配置不可读时，首次覆盖写盘前把原始字节备份到这里。
        static let profilesUnreadableBackup = "com.mtsk.tts.profiles.v2.unreadable_backup"
    }

    private static let legacyCustomHTTPProfileID = UUID(uuidString: "10000000-0000-0000-0000-000000000099")!
    private static let legacyCustomHTTPExternalID = "legacy-custom-http-tts"

    /// 单条配置的解码容器：未知 kind / 字段不兼容只让这一条解码失败，不拖垮整份数组。
    private struct LossyDecodedProfile: Decodable {
        let profile: TTSProviderProfile?

        init(from decoder: Decoder) throws {
            profile = try? TTSProviderProfile(from: decoder)
        }
    }

    /// 逐条解码已存配置。
    /// - Returns: nil 表示整份数据不可读（损坏 / 不是数组）；否则返回成功解码的条目与
    ///   未能识别的原始 JSON 条目。未识别条目必须原样保留，后续写盘时合并写回。
    private static func decodeStoredProfilesLossy(
        _ data: Data
    ) -> (profiles: [TTSProviderProfile], unknownEntries: [Any])? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let rawArray = object as? [Any] else {
            return nil
        }
        let decoder = JSONDecoder()
        var profiles: [TTSProviderProfile] = []
        var unknownEntries: [Any] = []
        for entry in rawArray {
            guard let entryData = try? JSONSerialization.data(
                withJSONObject: entry,
                options: [.fragmentsAllowed]
            ), let decoded = try? decoder.decode(LossyDecodedProfile.self, from: entryData),
               let profile = decoded.profile else {
                unknownEntries.append(entry)
                continue
            }
            profiles.append(profile)
        }
        return (profiles, unknownEntries)
    }

    /// 新装 / 存储不可读时的内置预设（系统语音排第一，开箱即用）。
    private static let builtInSeedProfiles: [TTSProviderProfile] = [
        .defaultSystem,
        .defaultMiMo,
        .defaultMiniMax,
        .defaultDoubao,
        .defaultOpenAI
    ]

    private let defaults: UserDefaults
    /// 装配层注入的一次提交完成回调（弱捕获会话，配置层不再持有会话实例，也不回退 `.shared`）。
    private var sessionSyncHandler: (@MainActor (SessionSyncSnapshot) -> Void)?
    /// 启动/恢复迁移待随下一次提交快照转交会话的可选倍速（只交付一次）。
    private var pendingMigratedPlaybackRate: Float?
    private var pendingMigratedPlaybackRateOverridesExisting = false
    private let archiveInstaller: VoicePackArchiveInstaller
    private let premiumGateProvider: @MainActor () -> PremiumGate?
    private let secureStore: any SecureCredentialStoring
    private let consentStore: CloudTTSConsentStore
    private let officialServiceConfiguredProvider: @Sendable () -> Bool
    /// 快捷朗读在官方服务不可用时的运行时覆盖配置（不覆盖持久化 activeProfileID）。
    private var quickStartRuntimeProfile: TTSProviderProfile?
    /// 磁盘里存在但当前版本不认识的原始条目（未知 kind / 字段不兼容）。
    /// 之后任何一次写盘都要把它们原样合并写回，不能因为修改已知配置而丢失。
    private var unrecognizedProfileEntries: [Any] = []
    /// 启动时整份已存配置不可读（损坏 / 非数组）的原始字节；首次覆盖写盘前备份。
    private var unreadableStoredProfilesData: Data?
    private var didBackupUnreadableStoredProfiles = false
    /// 初始化期间抑制 @Published didSet 的自动写盘，统一由 init 末尾显式持久化。
    private var isInitializing = true
    /// 本次启动的旧版语音迁移是否完成；成功写盘后据此置位迁移标记。
    private var pendingLegacySpeechMigrationCompleted = false

    @Published var profiles: [TTSProviderProfile] {
        didSet {
            saveProfilesToDisk()
        }
    }

    @Published var activeProfileID: UUID {
        didSet {
            quickStartRuntimeProfile = nil
            defaults.set(activeProfileID.uuidString, forKey: Key.activeProfileID)
            if !suppressSessionSync {
                syncActiveProfileToSession()
            }
        }
    }

    @Published var maxCacheSizeBytes: Int64 {
        didSet {
            defaults.set(maxCacheSizeBytes, forKey: Key.maxCacheSize)
            TTSAudioCache.shared.maxCacheSizeBytes = maxCacheSizeBytes
            TTSAudioCache.shared.enforceQuota(maxSizeBytes: maxCacheSizeBytes)
        }
    }

    @Published var enablePrefetch: Bool {
        didSet {
            defaults.set(enablePrefetch, forKey: Key.enablePrefetch)
        }
    }

    /// 持久化保存的原始激活配置（即便官方服务不可用，也保留原官方配置不被删除或覆盖）。
    var persistedActiveProfile: TTSProviderProfile {
        profiles.first(where: { $0.id == activeProfileID }) ?? profiles.first ?? .defaultSystem
    }

    var isOfficialServiceConfigured: Bool {
        officialServiceConfiguredProvider()
    }

    /// 运行时有效激活配置：当官方听书服务不可用且当前指向官方模型时，
    /// 自动按「可用的已启用自定义模型 > 系统语音」回退，且不修改持久化配置。
    var activeProfile: TTSProviderProfile {
        if let override = quickStartRuntimeProfile {
            return resolvedRuntimeProfile(for: override)
        }
        return resolvedRuntimeProfile(for: persistedActiveProfile)
    }

    func resolvedRuntimeProfile(
        for candidate: TTSProviderProfile,
        isConsentGranted: ((TTSProviderProfile) -> Bool)? = nil
    ) -> TTSProviderProfile {
        Self.resolveRuntimeProfile(
            candidate,
            in: profiles,
            officialServiceConfigured: officialServiceConfiguredProvider(),
            allowsCustomThirdParty: SpeechAccessPolicy.allowsCustomThirdPartyTTS(gate: premiumGateProvider()),
            secureStore: secureStore,
            isConsentGranted: isConsentGranted ?? { [consentStore] in consentStore.isGranted(for: $0) }
        )
    }

    /// 判断某条自定义模型是否满足运行时可用条件（已启用、非官方/非系统、有权限、必填凭据与端点齐全）。
    nonisolated static func isUsableCustomProfile(
        _ profile: TTSProviderProfile,
        allowsCustomThirdParty: Bool,
        secureStore: any SecureCredentialStoring = KeychainCredentialStore.shared
    ) -> Bool {
        guard allowsCustomThirdParty,
              profile.isEnabled,
              !profile.isOfficial,
              profile.kind != .system else {
            return false
        }
        guard profile.missingRequiredCredentials(from: secureStore).isEmpty else {
            return false
        }
        switch profile.kind {
        case .httpTTS:
            let ruleURL = profile.voicePackConfig?.httpRule?.url.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !ruleURL.isEmpty || !profile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .localModel:
            return profile.voicePackConfig?.offlinePack != nil
        case .openAICompatible:
            return !profile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return true
        }
    }

    /// 官方听书服务不可用时的统一回退解析：可用的已启用自定义模型 > 系统语音。
    static func fallbackProfileWhenOfficialUnavailable(
        in profiles: [TTSProviderProfile],
        allowsCustomThirdParty: Bool,
        secureStore: any SecureCredentialStoring = KeychainCredentialStore.shared,
        isConsentGranted: (TTSProviderProfile) -> Bool = { _ in true }
    ) -> TTSProviderProfile {
        if let custom = profiles.first(where: { candidate in
            guard isUsableCustomProfile(
                candidate,
                allowsCustomThirdParty: allowsCustomThirdParty,
                secureStore: secureStore
            ) else {
                return false
            }
            return isConsentGranted(candidate)
        }) {
            return custom
        }
        return SpeechAccessPolicy.systemFallbackProfile(in: profiles)
    }

    /// 统一运行时配置解析：
    /// - 官方服务已配置时保持原行为不变；
    /// - 官方服务未配置且候选为官方模型时，自动回退到「可用的已启用自定义模型 > 系统语音」。
    static func resolveRuntimeProfile(
        _ candidate: TTSProviderProfile,
        in profiles: [TTSProviderProfile],
        officialServiceConfigured: Bool = OfficialReaderSpeechWebsite.isConfigured(),
        allowsCustomThirdParty: Bool = true,
        secureStore: any SecureCredentialStoring = KeychainCredentialStore.shared,
        isConsentGranted: (TTSProviderProfile) -> Bool = { _ in true }
    ) -> TTSProviderProfile {
        guard candidate.isOfficial, !officialServiceConfigured else {
            return candidate
        }
        return fallbackProfileWhenOfficialUnavailable(
            in: profiles,
            allowsCustomThirdParty: allowsCustomThirdParty,
            secureStore: secureStore,
            isConsentGranted: isConsentGranted
        )
    }

    /// 单书设置页默认/初始引擎解析：未配置官方服务时不默认选中官方模型，也不沿用不可用的官方持久化 ID。
    static func resolveBookProfileID(
        savedID: UUID?,
        mode: SpeechListeningMode,
        profiles: [TTSProviderProfile],
        officialServiceConfigured: Bool = OfficialReaderSpeechWebsite.isConfigured(),
        allowsCustomThirdParty: Bool = true,
        secureStore: any SecureCredentialStoring = KeychainCredentialStore.shared
    ) -> UUID {
        if let savedID,
           let savedProfile = profiles.first(where: { $0.id == savedID && $0.isEnabled }) {
            if savedProfile.accessTier == .customThirdParty && !allowsCustomThirdParty {
                // 无自定义第三方权限时不沿用锁定项
            } else if savedProfile.isOfficial && !officialServiceConfigured {
                return fallbackProfileWhenOfficialUnavailable(
                    in: profiles,
                    allowsCustomThirdParty: allowsCustomThirdParty,
                    secureStore: secureStore
                ).id
            } else {
                return savedProfile.id
            }
        }
        if officialServiceConfigured {
            return (allowsCustomThirdParty && mode != .multiple)
                ? OfficialTTSConfig.profileID
                : SpeechAccessPolicy.systemFallbackProfile(in: profiles).id
        }
        return fallbackProfileWhenOfficialUnavailable(
            in: profiles,
            allowsCustomThirdParty: allowsCustomThirdParty,
            secureStore: secureStore
        ).id
    }

    init(
        defaults: UserDefaults = .standard,
        archiveInstaller: VoicePackArchiveInstaller = .shared,
        premiumGateProvider: @escaping @MainActor () -> PremiumGate? = { PremiumGate.current },
        secureStore: any SecureCredentialStoring = KeychainCredentialStore.shared,
        consentStore: CloudTTSConsentStore = .shared,
        officialServiceConfiguredProvider: @escaping @Sendable () -> Bool = { OfficialReaderSpeechWebsite.isConfigured() }
    ) {
        self.defaults = defaults
        self.archiveInstaller = archiveInstaller
        self.premiumGateProvider = premiumGateProvider
        self.secureStore = secureStore
        self.consentStore = consentStore
        self.officialServiceConfiguredProvider = officialServiceConfiguredProvider

        var loaded: [TTSProviderProfile] = []
        // 已存配置有条目没能解码（未知 kind / 字段损坏）或整份不可读时，
        // 本次启动保留磁盘原文不覆写；未识别条目留在内存，后续写盘时合并写回。
        var preserveStoredProfilesOnInit = false
        if let data = defaults.data(forKey: Key.profiles) {
            if let decoded = Self.decodeStoredProfilesLossy(data) {
                unrecognizedProfileEntries = decoded.unknownEntries
                if !decoded.profiles.isEmpty {
                    loaded = decoded.profiles
                    // 有未知条目：启动先不写盘，保持原文；后续写盘会合并这些条目。
                    preserveStoredProfilesOnInit = !decoded.unknownEntries.isEmpty
                    for i in 0..<loaded.count {
                        if loaded[i].kind == .mimo && (loaded[i].endpoint.contains("api.mimo.mi.com") || loaded[i].endpoint.isEmpty) {
                            loaded[i].endpoint = "https://api.xiaomimimo.com/v1/chat/completions"
                        }
                    }
                } else if decoded.unknownEntries.isEmpty {
                    // 存的是空数组：按旧行为回落到内置预设并落盘。
                    loaded = Self.builtInSeedProfiles
                } else {
                    // 全部条目都是未知 kind：内存用内置预设兜底，原文保留；后续写盘合并。
                    preserveStoredProfilesOnInit = true
                    loaded = Self.builtInSeedProfiles
                }
            } else {
                // 整份数据读不出来（损坏 / 不是数组）：内存用内置预设兜底，原文保留并留作备份。
                unreadableStoredProfilesData = data
                preserveStoredProfilesOnInit = true
                loaded = Self.builtInSeedProfiles
            }
        } else {
            // Built-in presets (System default first for out-of-the-box operation)
            loaded = Self.builtInSeedProfiles
        }
        if !defaults.bool(forKey: Key.systemVoiceMigrated),
           let voice = defaults.string(forKey: Key.legacySystemVoice), !voice.isEmpty,
           let index = loaded.firstIndex(where: { $0.kind == .system }),
           loaded[index].voice.isEmpty || loaded[index].voice == "zh-CN" {
            loaded[index].voice = voice
        }
        let legacyMigration = Self.migrateLegacySpeechSettingsIfNeeded(
            into: &loaded,
            defaults: defaults,
            secureStore: secureStore
        )
        pendingLegacySpeechMigrationCompleted = legacyMigration.completed
        Self.upgradeLegacyMigratedHTTPTTSProfilesIfNeeded(in: &loaded)
        Self.installOfficialProfile(into: &loaded)
        self.profiles = loaded

        if let savedIDString = defaults.string(forKey: Key.activeProfileID),
           let uuid = UUID(uuidString: savedIDString),
           loaded.contains(where: { $0.id == uuid }) {
            self.activeProfileID = uuid
        } else if let migratedHTTPID = legacyMigration.migratedHTTPProfileID,
                  defaults.integer(forKey: Key.legacySpeechEngine) == 1,
                  SpeechAccessPolicy.allowsCustomThirdPartyTTS(gate: premiumGateProvider()),
                  loaded.contains(where: { $0.id == migratedHTTPID }) {
            self.activeProfileID = migratedHTTPID
        } else {
            // 默认不选中官方模型；未配置官方服务时按「可用的已启用自定义模型 > 系统语音」回退。
            let fallback = Self.fallbackProfileWhenOfficialUnavailable(
                in: loaded,
                allowsCustomThirdParty: SpeechAccessPolicy.allowsCustomThirdPartyTTS(gate: premiumGateProvider()),
                secureStore: secureStore,
                isConsentGranted: { consentStore.isGranted(for: $0) }
            )
            self.activeProfileID = fallback.id
        }

        let savedQuota = defaults.object(forKey: Key.maxCacheSize) as? Int64
        let initialQuota = savedQuota ?? (1024 * 1024 * 1024) // 1 GB default
        self.maxCacheSizeBytes = initialQuota
        TTSAudioCache.shared.maxCacheSizeBytes = initialQuota

        if defaults.object(forKey: Key.enablePrefetch) != nil {
            self.enablePrefetch = defaults.bool(forKey: Key.enablePrefetch)
        } else {
            self.enablePrefetch = true
        }

        isInitializing = false
        // 迁移标记只在真实成功写盘后由 saveProfilesToDisk 置位；
        // 有未知条目/损坏原文时启动不写盘，标记也保持未置位。
        if !preserveStoredProfilesOnInit {
            _ = saveProfilesToDisk()
        }
        if let migratedRate = legacyMigration.migratedPlaybackRate,
           defaults === UserDefaults.standard {
            pendingMigratedPlaybackRate = migratedRate
            pendingMigratedPlaybackRateOverridesExisting = false
        }
        syncActiveProfileToSession()
    }

    func restoreLegacySpeechSettings(keys: Set<String>) {
        guard keys.contains(Key.legacySpeechRate) || keys.contains(Key.legacySpeechPitch)
            || keys.contains(Key.legacySystemVoice) || keys.contains(Key.legacySpeechHTTPEndpoint)
            || keys.contains(Key.legacySpeechEngine) else { return }

        var updated = profiles
        if keys.contains(Key.legacySystemVoice),
           let index = updated.firstIndex(where: { $0.kind == .system }) {
            let voice = defaults.string(forKey: Key.legacySystemVoice) ?? ""
            updated[index].voice = voice.isEmpty ? TTSProviderProfile.defaultSystem.voice : voice
        }
        let restored = Self.migrateLegacySpeechSettingsIfNeeded(
            into: &updated,
            defaults: defaults,
            secureStore: self.secureStore,
            restoredKeys: keys
        )
        Self.upgradeLegacyMigratedHTTPTTSProfilesIfNeeded(in: &updated)
        suppressSessionSync = true
        profiles = updated
        if keys.contains(Key.legacySpeechEngine) {
            if defaults.integer(forKey: Key.legacySpeechEngine) == 1,
               SpeechAccessPolicy.allowsCustomThirdPartyTTS(gate: premiumGateProvider()),
               let id = restored.migratedHTTPProfileID {
                activeProfileID = id
            } else if defaults.integer(forKey: Key.legacySpeechEngine) == 0,
                      let system = updated.first(where: { $0.kind == .system }) {
                activeProfileID = system.id
            }
        }
        suppressSessionSync = false
        if let rate = restored.migratedPlaybackRate, defaults === UserDefaults.standard {
            pendingMigratedPlaybackRate = rate
            pendingMigratedPlaybackRateOverridesExisting = true
        }
        syncActiveProfileToSession(forceReconfigure: true)
    }

    private struct LegacySpeechMigrationOutcome {
        var migratedHTTPProfileID: UUID?
        var migratedPlaybackRate: Float?
        var completed: Bool
    }

    /// 一次性迁移旧版 `tr_speech*` 语速、音调与自定义 HTTP TTS 配置（含 Keychain 鉴权凭据），
    /// 保留原有 Keychain / UserDefaults 键值不做破坏性删除，防止老用户配置或凭据丢失。
    private static func migrateLegacySpeechSettingsIfNeeded(
        into profiles: inout [TTSProviderProfile],
        defaults: UserDefaults,
        secureStore: any SecureCredentialStoring,
        restoredKeys: Set<String>? = nil
    ) -> LegacySpeechMigrationOutcome {
        guard restoredKeys != nil || !defaults.bool(forKey: Key.legacySpeechMigrated) else {
            return LegacySpeechMigrationOutcome(migratedHTTPProfileID: nil, migratedPlaybackRate: nil, completed: false)
        }

        // 恢复的备份可以更换服务地址，不能把本机旧凭据附加到恢复的服务。
        let legacyAuthToken = restoredKeys == nil
            ? SensitiveCredentialMigration.loadSpeechHTTPAuthToken(defaults: defaults, secureStore: secureStore)
            : ""

        // 2. 迁移旧版系统音调 tr_speechPitch (0.5...2.0) -> 系统语音 profile.synthesisOptions.pitch。
        var migratedPitch: Double = 1.0
        if restoredKeys?.contains(Key.legacySpeechPitch) != false,
           let rawPitch = defaults.object(forKey: Key.legacySpeechPitch) as? Double, rawPitch.isFinite {
            let clampedPitch = min(max(rawPitch, 0.5), 2.0)
            migratedPitch = clampedPitch
            if let systemIndex = profiles.firstIndex(where: { $0.kind == .system }),
               restoredKeys != nil || (abs(clampedPitch - 1.0) > 0.005 &&
                   profiles[systemIndex].synthesisOptions.pitch == nil) {
                profiles[systemIndex].synthesisOptions.pitch = clampedPitch
            }
        }

        // 3. 迁移旧版系统语速 tr_speechRate (0.25...0.65，默认 0.45) -> 新版听书播放倍速档位。
        var migratedPlaybackRate: Float?
        if restoredKeys?.contains(Key.legacySpeechRate) ?? (defaults.object(forKey: Key.readAloudPlaybackRate) == nil),
           let rawRate = defaults.object(forKey: Key.legacySpeechRate) as? Double,
           rawRate.isFinite,
           restoredKeys != nil || abs(rawRate - 0.45) > 0.005 {
            let multiplier = min(max(rawRate / 0.45, 0.5), 2.0)
            let presetRate = Float(ListeningSpeed.nearestPreset(to: multiplier))
            defaults.set(presetRate, forKey: Key.readAloudPlaybackRate)
            migratedPlaybackRate = presetRate
        }

        // 4. 迁移旧版自定义 HTTP TTS（endpoint / method / contentType / bodyTemplate / authTemplate + Keychain Token）。
        let endpoint = (defaults.string(forKey: Key.legacySpeechHTTPEndpoint) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty, restoredKeys?.contains(Key.legacySpeechHTTPEndpoint) != false else {
            return LegacySpeechMigrationOutcome(
                migratedHTTPProfileID: nil,
                migratedPlaybackRate: migratedPlaybackRate,
                completed: true
            )
        }

        let existing = profiles.firstIndex {
            ($0.id == legacyCustomHTTPProfileID || $0.voicePackConfig?.externalID == legacyCustomHTTPExternalID)
                && (restoredKeys == nil || $0.endpoint == endpoint)
        }
        if restoredKeys == nil, let existing {
            return LegacySpeechMigrationOutcome(
                migratedHTTPProfileID: profiles[existing].id,
                migratedPlaybackRate: migratedPlaybackRate,
                completed: true
            )
        }

        let methodRaw = (defaults.string(forKey: Key.legacySpeechHTTPMethod) ?? CustomTTSHTTPMethod.post.rawValue)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        let isGet = (methodRaw == CustomTTSHTTPMethod.get.rawValue)
        let contentType = (defaults.string(forKey: Key.legacySpeechHTTPContentType) ?? CustomTTSEnginePreset.genericJSON.contentType)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let authTemplate = defaults.string(forKey: Key.legacySpeechHTTPAuthTemplate) ?? ""
        let voice = (defaults.string(forKey: Key.legacySpeechHTTPVoice) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawBodyTemplate = defaults.string(forKey: Key.legacySpeechHTTPBodyTemplate) ?? ""
        let bodyTemplate = rawBodyTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? CustomTTSEnginePreset.genericJSON.bodyTemplate
            : rawBodyTemplate

        let cachedVoices: [TTSVoiceOption] = {
            guard let cache = defaults.string(forKey: Key.legacySpeechHTTPVoiceListCache),
                  let data = cache.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([CustomTTSVoice].self, from: data) else {
                return []
            }
            return decoded.map { TTSVoiceOption(id: $0.id, name: $0.name) }
        }()

        let secretHeaders = restoredKeys == nil
            ? buildLegacyAuthHeaders(template: authTemplate, token: legacyAuthToken)
            : [:]
        let ruleHeaderJSON: String? = {
            guard !isGet, !contentType.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: ["Content-Type": contentType], options: [.sortedKeys]) else {
                return nil
            }
            return String(data: data, encoding: .utf8)
        }()

        let ruleURL = buildMigratedLegadoHTTPURL(
            endpoint: endpoint,
            isGet: isGet,
            contentType: contentType,
            voice: voice,
            bodyTemplate: bodyTemplate,
            pitch: migratedPitch
        )
        let httpRule = LegadoHTTPTTSRule(
            id: 1000000099,
            name: String(localized: "旧版自定义 HTTP 语音"),
            url: ruleURL,
            header: ruleHeaderJSON
        )
        let voicePackConfig = TTSVoicePackConfig(
            origin: .legadoHTTPTTS,
            externalID: legacyCustomHTTPExternalID,
            packageName: String(localized: "旧版配置迁移"),
            httpRule: httpRule,
            availableVoices: cachedVoices
        )
        let migratedProfile = TTSProviderProfile(
            id: existing.map { profiles[$0].id } ?? (restoredKeys == nil ? legacyCustomHTTPProfileID : UUID()),
            name: String(localized: "旧版自定义 HTTP 语音"),
            kind: .httpTTS,
            endpoint: endpoint,
            voice: voice,
            synthesisOptions: TTSSynthesisOptions(speed: 1.0, pitch: migratedPitch, format: .mp3),
            voicePackConfig: voicePackConfig
        )

        // 鉴权头仅写入新 profile 的 Keychain（loginHeader），绝不落盘到 UserDefaults JSON。
        // 若 Keychain 写入失败，不标记迁移完成，待下次启动重试，避免丢凭据。
        if !secretHeaders.isEmpty {
            guard let data = try? JSONSerialization.data(withJSONObject: secretHeaders, options: [.sortedKeys]),
                  let json = String(data: data, encoding: .utf8),
                  migratedProfile.saveCredential(json, for: "loginHeader", to: secureStore) else {
                return LegacySpeechMigrationOutcome(
                    migratedHTTPProfileID: nil,
                    migratedPlaybackRate: migratedPlaybackRate,
                    completed: false
                )
            }
        }

        if let existing {
            profiles[existing] = migratedProfile
        } else {
            profiles.append(migratedProfile)
        }
        return LegacySpeechMigrationOutcome(
            migratedHTTPProfileID: migratedProfile.id,
            migratedPlaybackRate: migratedPlaybackRate,
            completed: true
        )
    }

    private static func buildLegacyAuthHeaders(template: String, token: String) -> [String: String] {
        var headers: [String: String] = [:]
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        for line in template.components(separatedBy: .newlines) {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty else { continue }
            if trimmedLine.contains("{{token}}"), trimmedToken.isEmpty {
                continue
            }
            let resolved = trimmedLine.replacingOccurrences(of: "{{token}}", with: trimmedToken)
            guard let separator = resolved.firstIndex(of: ":") else { continue }
            let name = String(resolved[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(resolved[resolved.index(after: separator)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !value.isEmpty else { continue }
            headers[name] = value
        }
        if headers.isEmpty, !trimmedToken.isEmpty {
            headers["Authorization"] = "Bearer \(trimmedToken)"
        }
        return headers
    }

    static func buildMigratedLegadoHTTPURL(
        endpoint: String,
        isGet: Bool,
        contentType: String,
        voice: String,
        bodyTemplate: String,
        pitch: Double,
        legacyTemplate: Bool = false
    ) -> String {
        let endpointLiteral = jsonStringLiteral(endpoint)
        let voiceLiteral = jsonStringLiteral(voice)
        let pitchLiteral = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), pitch)
        // 旧模板仅用于逐字比对，避免升级时覆盖用户编辑过的脚本。
        let voiceName = legacyTemplate ? "voice" : "resolvedVoice"
        let voiceDeclaration = legacyTemplate ? "var voice = \(voiceLiteral);" : """
        var defaultVoice = \(voiceLiteral);
        var resolvedVoice = (typeof voice === "string" && voice.trim().length > 0) ? voice : defaultVoice;
        """
        let commonHeader = """
        @js:
        var endpoint = \(endpointLiteral);
        \(voiceDeclaration)
        var rate = Math.min(0.65, Math.max(0.25, 0.45 * (speakSpeed / 10)));
        var pitch = \(pitchLiteral);
        var ratePercent = Math.trunc((rate - 0.45) * 200);
        var pitchPercent = Math.trunc((pitch - 1.0) * 100);
        function fill(tpl, textVal, voiceVal) {
          return tpl.split("{{text}}").join(textVal)
            .split("{{rate}}").join(String(rate))
            .split("{{pitch}}").join(String(pitch))
            .split("{{ratePercent}}").join(String(ratePercent))
            .split("{{pitchPercent}}").join(String(pitchPercent))
            .split("{{voice}}").join(voiceVal);
        }
        var url = fill(endpoint, encodeURIComponent(String(speakText)), encodeURIComponent(\(voiceName)));
        """

        if isGet {
            if endpoint.contains("{{text}}") {
                return "\(commonHeader)\nurl;"
            }
            return """
            \(commonHeader)
            var sep = url.indexOf("?") >= 0 ? "&" : "?";
            url = url + sep + "text=" + encodeURIComponent(String(speakText)) + "&rate=" + encodeURIComponent(String(rate)) + "&pitch=" + encodeURIComponent(String(pitch)) + (\(voiceName) ? "&voice=" + encodeURIComponent(\(voiceName)) : "");
            url;
            """
        }

        let bodyLiteral = jsonStringLiteral(bodyTemplate)
        let useXML = contentType.lowercased().contains("xml")
        return """
        \(commonHeader)
        function escXml(s) {
          return String(s).replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;").replace(/"/g,"&quot;").replace(/'/g,"&apos;");
        }
        function escJson(s) {
          var j = JSON.stringify(String(s));
          return j.slice(1, j.length - 1);
        }
        var rawBody = \(bodyLiteral);
        var useXml = \(useXML ? "true" : "false");
        var body = fill(rawBody, useXml ? escXml(speakText) : escJson(speakText), useXml ? escXml(\(voiceName)) : escJson(\(voiceName)));
        url + "," + JSON.stringify({ method: "POST", body: body });
        """
    }

    private static func jsonStringLiteral(_ value: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let encoded = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return encoded
    }

    /// 精确匹配历史版本生成的 `var voice = ...;` 固定音色脚本模板（无任何用户改动），
    /// 并原地幂等升级为读取运行时 `voice` 的新版脚本。
    static func upgradedLegacyHTTPURLIfUnmodified(_ rawURL: String) -> String? {
        let lines = rawURL.split(separator: "\n")
        func assignment(_ variable: String) -> String? {
            let prefix = "var \(variable) = "
            guard let line = lines.first(where: { $0.hasPrefix(prefix) }), line.hasSuffix(";") else { return nil }
            return String(line.dropFirst(prefix.count).dropLast())
        }
        func literal(_ variable: String) -> String? {
            guard let value = assignment(variable) else { return nil }
            return try? JSONDecoder().decode(String.self, from: Data(value.utf8))
        }

        guard rawURL.hasPrefix("@js:\n"),
              let endpoint = literal("endpoint"), let voice = literal("voice"),
              let pitchText = assignment("pitch"),
              let pitch = Double(pitchText), pitch.isFinite else { return nil }
        let body = literal("rawBody")
        let useXML = assignment("useXml") == "true"

        func script(legacy: Bool) -> String {
            buildMigratedLegadoHTTPURL(
                endpoint: endpoint,
                isGet: body == nil,
                contentType: useXML ? "application/xml" : "application/json",
                voice: voice,
                bodyTemplate: body ?? "",
                pitch: pitch,
                legacyTemplate: legacy
            )
        }
        guard script(legacy: true) == rawURL else { return nil }
        return script(legacy: false)
    }

    /// 仅原地升级应用自动生成且未被用户修改的旧版 HTTP 语音模板，保留 ID、音色列表、选中状态和 Keychain 凭据绑定。
    private static func upgradeLegacyMigratedHTTPTTSProfilesIfNeeded(in profiles: inout [TTSProviderProfile]) {
        for index in profiles.indices {
            let profile = profiles[index]
            guard profile.kind == .httpTTS,
                  profile.voicePackConfig?.origin == .legadoHTTPTTS,
                  profile.id == legacyCustomHTTPProfileID
                    || profile.voicePackConfig?.externalID == legacyCustomHTTPExternalID,
                  let ruleURL = profile.voicePackConfig?.httpRule?.url,
                  let upgraded = upgradedLegacyHTTPURLIfUnmodified(ruleURL) else {
                continue
            }
            profiles[index].voicePackConfig?.httpRule?.url = upgraded
        }
    }

    private static func installOfficialProfile(into profiles: inout [TTSProviderProfile]) {
        var official = OfficialTTSConfig.profile
        if let existing = profiles.first(where: { $0.isOfficial }) {
            official.voice = existing.voice
            official.synthesisOptions.speed = existing.synthesisOptions.speed
        }
        profiles.removeAll { $0.isOfficial }
        profiles.insert(official, at: min(1, profiles.count))
    }

    /// 选择活动配置。`publishSessionSync == false` 时只写回活动配置持久化、不发布会话同步，
    /// 由持有目标会话的调用方自行执行一次切换（避免经 `activeProfileID.didSet` 先同步一次造成重复切换）。
    func selectProfile(_ profile: TTSProviderProfile, publishSessionSync: Bool = true) {
        if profile.isOfficial, !officialServiceConfiguredProvider() {
            return
        }
        if profile.accessTier == .customThirdParty,
           !SpeechAccessPolicy.allowsCustomThirdPartyTTS(gate: premiumGateProvider()) {
            return
        }
        quickStartRuntimeProfile = nil
        if publishSessionSync {
            activeProfileID = profile.id
        } else {
            withoutSessionSync { activeProfileID = profile.id }
        }
    }

    /// 快捷朗读专用：当官方服务不可用且用户此前持久化选择了官方模型时，
    /// 仅切换运行时播放配置而不覆盖 UserDefaults 中保留的官方 `activeProfileID`。
    func selectQuickStartProfile(_ profile: TTSProviderProfile) {
        let resolved = resolvedRuntimeProfile(for: profile)
        if !officialServiceConfiguredProvider(), persistedActiveProfile.isOfficial {
            quickStartRuntimeProfile = resolved
            syncActiveProfileToSession()
            return
        }
        selectProfile(resolved)
    }

    func selectProfileValidated(_ profile: TTSProviderProfile) throws {
        if profile.isOfficial, !officialServiceConfiguredProvider() {
            throw OfficialReaderSpeechError.configurationUnavailable
        }
        if profile.accessTier == .customThirdParty {
            try SpeechAccessPolicy.requireCustomThirdPartyTTS(gate: premiumGateProvider())
        }
        quickStartRuntimeProfile = nil
        activeProfileID = profile.id
    }

    /// 失去 Pro 权益后若当前使用的是第三方语音或语音包，自动回退到 iOS 系统语音（不删除已保存的配置与凭据）。
    @discardableResult
    func revertLockedProfileAfterDowngrade() -> Bool {
        guard activeProfile.accessTier == .customThirdParty,
              !SpeechAccessPolicy.allowsCustomThirdPartyTTS(gate: premiumGateProvider()) else {
            return false
        }
        let fallback = SpeechAccessPolicy.systemFallbackProfile(in: profiles)
        activeProfileID = fallback.id
        return true
    }

    func selectKind(_ kind: TTSProviderKind) {
        if kind != .system,
           !SpeechAccessPolicy.allowsCustomThirdPartyTTS(gate: premiumGateProvider()) {
            return
        }
        if let existing = profiles.first(where: { $0.kind == kind && $0.isBuiltInPreset }) {
            selectProfile(existing)
        } else {
            let newProfile: TTSProviderProfile
            switch kind {
            case .mimo:
                newProfile = .defaultMiMo
            case .system:
                newProfile = .defaultSystem
            case .minimax:
                newProfile = .defaultMiniMax
            case .doubao:
                newProfile = .defaultDoubao
            case .openAICompatible, _:
                newProfile = .defaultOpenAI
            }
            saveProfile(newProfile)
            selectProfile(newProfile)
        }
    }

    var importedVoicePacks: [TTSProviderProfile] {
        profiles.filter(\.isImportedVoicePack)
    }

    struct VoicePackImportApplyResult: Equatable, Sendable {
        let added: Int
        let updated: Int
        let activeUpdated: Bool
        let firstImportedProfile: TTSProviderProfile?
    }

    func previewVoicePackImport(_ candidates: [VoicePackImportCandidate]) -> [VoicePackImportPreviewItem] {
        VoicePackImportParser.makePreview(candidates: candidates, existingProfiles: profiles)
    }

    @discardableResult
    func applyVoicePackImport(
        _ items: [VoicePackImportPreviewItem],
        selectedIDs: Set<String>
    ) -> VoicePackImportApplyResult {
        guard SpeechAccessPolicy.allowsCustomThirdPartyTTS(gate: premiumGateProvider()) else {
            return VoicePackImportApplyResult(added: 0, updated: 0, activeUpdated: false, firstImportedProfile: nil)
        }
        let chosen = items.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty else {
            return VoicePackImportApplyResult(added: 0, updated: 0, activeUpdated: false, firstImportedProfile: nil)
        }

        suppressSessionSync = true
        var added = 0
        var updated = 0
        var activeUpdated = false
        var firstImported: TTSProviderProfile?

        for item in chosen {
            var incoming = item.candidate.profile
            if let existingID = item.matchedLocalProfileID,
               let idx = profiles.firstIndex(where: { $0.id == existingID }) {
                let existing = profiles[idx]
                incoming.id = existing.id
                // Preserve user-picked voice when incoming package has empty default voice.
                if incoming.voice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !existing.voice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    incoming.voice = existing.voice
                }
                profiles[idx] = incoming
                updated += 1
                if existing.id == activeProfileID {
                    activeUpdated = true
                }
                if firstImported == nil { firstImported = incoming }
            } else {
                profiles.append(incoming)
                added += 1
                if firstImported == nil { firstImported = incoming }
            }
        }

        suppressSessionSync = false
        if activeUpdated {
            syncActiveProfileToSession(forceReconfigure: true)
        }

        return VoicePackImportApplyResult(
            added: added,
            updated: updated,
            activeUpdated: activeUpdated,
            firstImportedProfile: firstImported
        )
    }

    func updateVoicePackProfile(_ profile: TTSProviderProfile) {
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx] = profile
        } else {
            profiles.append(profile)
        }
        if profile.id == activeProfileID {
            syncActiveProfileToSession(forceReconfigure: true)
        }
    }

    func updateActiveVoice(_ voice: String) {
        var profile = activeProfile
        profile.voice = voice
        saveProfile(profile)
    }

    var systemVoiceIdentifier: String {
        let voice = profiles.first(where: { $0.kind == .system })?.voice ?? ""
        return voice == "zh-CN" ? "" : voice
    }

    /// The reader settings and player edit the same profile. Editing a system
    /// voice must not switch an active cloud provider behind the user's back.
    func updateSystemVoice(_ identifier: String) {
        var profile = profiles.first(where: { $0.kind == .system }) ?? .defaultSystem
        profile.voice = identifier.isEmpty ? "zh-CN" : identifier
        saveProfile(profile)
    }

    func saveProfile(_ profile: TTSProviderProfile) {
        if profile.kind == .system {
            defaults.set(profile.voice == "zh-CN" ? "" : profile.voice, forKey: Key.legacySystemVoice)
        }
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx] = profile
        } else {
            profiles.append(profile)
        }
        if profile.id == activeProfileID, !suppressSessionSync {
            syncActiveProfileToSession()
        }
    }

    func deleteProfile(_ profile: TTSProviderProfile) {
        // 官方听书模型随包提供，不能删除，否则下次启动又会被装回去。
        guard !profile.isOfficial else { return }
        profile.deleteCredentials()
        if let offlinePack = profile.voicePackConfig?.offlinePack {
            NotificationCenter.default.post(
                name: Self.didDeleteOfflineVoicePackNotification,
                object: self,
                userInfo: ["directoryName": offlinePack.directoryName]
            )
            archiveInstaller.removeInstalledPack(directoryName: offlinePack.directoryName)
        }
        profiles.removeAll(where: { $0.id == profile.id })
        if activeProfileID == profile.id {
            let fallback = Self.fallbackProfileWhenOfficialUnavailable(
                in: profiles,
                allowsCustomThirdParty: SpeechAccessPolicy.allowsCustomThirdPartyTTS(gate: premiumGateProvider()),
                secureStore: secureStore,
                isConsentGranted: { consentStore.isGranted(for: $0) }
            )
            activeProfileID = fallback.id
        }
    }

    nonisolated static let didDeleteOfflineVoicePackNotification = Notification.Name("com.mantou.mtsk.didDeleteOfflineVoicePack")

    /// 一次完整设置提交结束后的同步载荷：最终有效快照、可用列表、强制刷新标记与可选迁移倍速。
    struct SessionSyncSnapshot: Equatable {
        var profile: TTSProviderProfile
        var availableProfiles: [TTSProviderProfile]
        var forceReconfigure: Bool
        var migratedPlaybackRate: Float? = nil
        var migratedPlaybackRateOverridesExisting: Bool = false
    }

    /// 由应用装配层绑定一次提交完成回调；绑定后立即在主线程应用当前完整快照（含待交付的迁移倍速）。
    func bindSessionSync(_ handler: @escaping @MainActor (SessionSyncSnapshot) -> Void) {
        sessionSyncHandler = handler
        applySessionSyncSnapshot(sessionSyncSnapshot(forceReconfigure: false))
    }

    /// 批量更新（如保存设置涉及多个字段/配置项）期间暂缓逐字段发布，提交结束后统一发布一次。
    func withoutSessionSync<T>(_ body: () throws -> T) rethrows -> T {
        let previous = suppressSessionSync
        suppressSessionSync = true
        defer { suppressSessionSync = previous }
        return try body()
    }

    func sessionSyncSnapshot(forceReconfigure: Bool) -> SessionSyncSnapshot {
        SessionSyncSnapshot(
            profile: activeProfile,
            availableProfiles: profiles,
            forceReconfigure: forceReconfigure,
            migratedPlaybackRate: pendingMigratedPlaybackRate,
            migratedPlaybackRateOverridesExisting: pendingMigratedPlaybackRateOverridesExisting
        )
    }

    /// 配置层唯一的提交发布出口：把最终有效快照、可用列表与强制刷新标记一次性交给装配层绑定的会话回调。
    /// 未绑定时不发布（不再隐式回落到 `.shared` 单例）。
    func applySessionSyncSnapshot(_ snapshot: SessionSyncSnapshot) {
        guard let sessionSyncHandler else { return }
        sessionSyncHandler(snapshot)
        pendingMigratedPlaybackRate = nil
        pendingMigratedPlaybackRateOverridesExisting = false
    }

    func syncActiveProfileToSession(forceReconfigure: Bool = false) {
        applySessionSyncSnapshot(sessionSyncSnapshot(forceReconfigure: forceReconfigure))
    }

    // MARK: - Atomic Settings Commit (Hardening-4)

    /// 批量更新期间抑制 didSet 的逐次 session 同步，提交结束只同步一次。
    private var suppressSessionSync = false

    /// 设置页草稿（按 Provider 隔离凭据，见 TTSConfigSettingsView）。
    struct SettingsDraft: Sendable {
        var kind: TTSProviderKind
        var endpoint: String
        var model: String
        var voice: String
        /// key: credential id（见 kind.defaultCredentialSchema），value: 明文（仅内存，保存时写 Keychain）
        var credentials: [String: String]
    }

    /// 设置提交失败（硬化-5）：凭据持久化失败必须可见，不得静默切换配置。
    enum SettingsCommitError: Error, LocalizedError {
        case credentialWriteFailed(kind: TTSProviderKind, credentialID: String)

        var errorDescription: String? {
            switch self {
            case .credentialWriteFailed(let kind, let credentialID):
                return "“\(credentialID)”保存失败（\(kind.displayName)），配置未切换，请重试"
            }
        }
    }

    /// 原子提交设置草稿：先写全部凭据（任一失败即抛错、不动任何配置），
    /// 再更新 profile 并切换 active，返回最终有效快照 + 可用列表 + 强制刷新标记。
    /// `publishSessionSync == false` 时由调用方（设置页装配层）在完整提交（含播放偏好/导演策略）
    /// 结束后用 `applySessionSyncSnapshot` 只发布一次，避免中间配置被提前应用。
    /// force 语义：设置页保存即“配置版本变化”，同 id 同 voice 也废弃旧请求重播。
    @discardableResult
    func commitSettingsDraft(
        _ draft: SettingsDraft,
        secureStore: any SecureCredentialStoring = KeychainCredentialStore.shared,
        publishSessionSync: Bool = true
    ) throws -> SessionSyncSnapshot {
        if draft.kind != .system {
            try SpeechAccessPolicy.requireCustomThirdPartyTTS(gate: premiumGateProvider())
        }
        // 1. 解析目标 profile（只读，不落盘不建项）
        let targetID: UUID
        let isNewKind: Bool
        if let existing = profiles.first(where: { $0.kind == draft.kind && $0.isBuiltInPreset }) {
            targetID = existing.id
            isNewKind = false
        } else {
            targetID = UUID()
            isNewKind = true
        }

        // 2. 先写凭据：只写本 kind schema 声明的 id；空值表示删除本 kind 自己的 Key，
        // 绝不触碰其它 kind 的 Keychain 项（审计 P0：防串用/误删）。
        // 任一失败直接抛：profile/actice 都还没动，旧配置完整保留。
        let schemaIDs = Set(draft.kind.defaultCredentialSchema.map(\.id))
        for (credID, value) in draft.credentials where schemaIDs.contains(credID) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let account = "tts.profile.\(targetID.uuidString).\(credID)"
            let ok: Bool
            if trimmed.isEmpty {
                ok = secureStore.remove(account: account)
            } else {
                ok = secureStore.save(
                    trimmed,
                    for: account,
                    accessibility: .afterFirstUnlockThisDeviceOnly
                )
            }
            guard ok else {
                throw SettingsCommitError.credentialWriteFailed(kind: draft.kind, credentialID: credID)
            }
        }

        // 3. 凭据全部落盘成功后，再改 profile 并切换（抑制中间同步；提交结束按需只发布一次）
        suppressSessionSync = true
        defer { suppressSessionSync = false }
        if isNewKind {
            let preset: TTSProviderProfile
            switch draft.kind {
            case .mimo: preset = .defaultMiMo
            case .system: preset = .defaultSystem
            case .minimax: preset = .defaultMiniMax
            case .doubao: preset = .defaultDoubao
            case .openAICompatible, _: preset = .defaultOpenAI
            }
            var fresh = preset
            fresh.id = targetID
            fresh.endpoint = draft.endpoint
            fresh.model = draft.model
            fresh.voice = draft.voice
            profiles.append(fresh)
        } else if let idx = profiles.firstIndex(where: { $0.id == targetID }) {
            profiles[idx].endpoint = draft.endpoint
            profiles[idx].model = draft.model
            profiles[idx].voice = draft.voice
        }
        if draft.kind == .system {
            defaults.set(draft.voice == "zh-CN" ? "" : draft.voice, forKey: Key.legacySystemVoice)
        }
        activeProfileID = targetID
        let snapshot = sessionSyncSnapshot(forceReconfigure: true)
        if publishSessionSync {
            applySessionSyncSnapshot(snapshot)
        }
        return snapshot
    }

    @discardableResult
    private func saveProfilesToDisk() -> Bool {
        guard !isInitializing else { return false }
        // 整份原文不可读时，第一次覆盖前先备份原始字节，保证损坏数据可恢复。
        if let raw = unreadableStoredProfilesData, !didBackupUnreadableStoredProfiles {
            defaults.set(raw, forKey: Key.profilesUnreadableBackup)
            didBackupUnreadableStoredProfiles = true
        }
        guard let knownData = try? JSONEncoder().encode(profiles),
              let knownArray = try? JSONSerialization.jsonObject(with: knownData) as? [Any] else {
            return false
        }
        let merged = knownArray + unrecognizedProfileEntries
        guard let data = try? JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys]) else {
            return false
        }
        defaults.set(data, forKey: Key.profiles)
        defaults.set(true, forKey: Key.systemVoiceMigrated)
        if pendingLegacySpeechMigrationCompleted {
            defaults.set(true, forKey: Key.legacySpeechMigrated)
        }
        return true
    }
}
