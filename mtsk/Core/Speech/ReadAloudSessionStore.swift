//
//  ReadAloudSessionStore.swift
//  mtsk
//
//  Created by Antigravity on 2026/9/18.
//

import AVFoundation
import Combine
import Foundation
import os
import UIKit

/// 会话与协调器共用的 Provider 工厂槽：装配层启动时注入环境后，播放与预取分支读取同一份。
/// 未注入时按 fail-closed 处理：直接暴露配置遗漏，不静默回落到默认环境。
final class ReadAloudTTSProviderFactoryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var factory: ((TTSProviderProfile) -> any TTSProvider)?

    init(_ factory: ((TTSProviderProfile) -> any TTSProvider)? = nil) {
        self.factory = factory
    }

    func makeProvider(for profile: TTSProviderProfile) -> any TTSProvider {
        lock.lock()
        let current = factory
        lock.unlock()
        guard let current else {
            preconditionFailure("ReadAloudTTSProviderFactoryBox 尚未注入环境：启动时须调用 configureReadAloudSession(_:)，测试须显式注入 providerFactory")
        }
        return current(profile)
    }

    func replace(with factory: @escaping (TTSProviderProfile) -> any TTSProvider) {
        lock.lock()
        self.factory = factory
        lock.unlock()
    }
}

/// 可注入的重复定时器句柄：默认实现包装 `Timer`，测试可替换为手动触发。
struct ReadAloudTimerHandle {
    private let onCancel: () -> Void

    init(cancel: @escaping () -> Void) {
        self.onCancel = cancel
    }

    func cancel() {
        onCancel()
    }
}

enum ReadAloudSleepTimerOption: Int, CaseIterable, Identifiable, Sendable {
    case off = 0
    case minutes15 = 15
    case minutes30 = 30
    case minutes60 = 60
    case endOfSegment = -2
    case endOfChapter = -1

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .off: return "关闭"
        case .minutes15: return "15 分钟"
        case .minutes30: return "30 分钟"
        case .minutes60: return "60 分钟"
        case .endOfSegment: return "播完当前句"
        case .endOfChapter: return "播完当前章"
        }
    }
}

/// 朗读播放状态机（PR-A）：UI 直接按 phase 渲染，替代散落的 Bool 组合。
enum ReadAloudPhase: Equatable {
    case idle
    case preparing
    case playing
    case paused
    case transitioningChapter
    case failed(String)
    case ended

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    var failureMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

struct ReadAloudSpeechPosition: Equatable {
    let bookID: String
    let sourceID: String
    let chapterID: String
    let chapterIndex: Int
    let range: NSRange

    func relocated(in catalog: ChapterCatalogSnapshot) -> Self? {
        // The player holds its launch catalog. A reader refresh can move the same chapter.
        guard !chapterID.isEmpty else { return self }
        guard let index = catalog.firstOffsetByID[chapterID] else { return nil }
        return Self(bookID: bookID, sourceID: sourceID, chapterID: chapterID, chapterIndex: index, range: range)
    }
}

@MainActor
final class ReadAloudSessionStore: ObservableObject {
    static let shared = ReadAloudSessionStore()

    /// 装配层注入运行环境：主播放与预取都经同一工厂槽按显式环境构造 Provider。
    func configureProviderEnvironment(_ environment: AppEnvironment) {
        providerFactoryBox.replace { profile in
            TTSProviderFactory.makeProvider(for: profile, environment: environment)
        }
    }

    /// 阅读统计 PR2：只在真的出声时计时，暂停/缓冲/结束都不算。
    private var statsSessionHandle: ReadingSessionTracker.Handle?
    private var statsSessionBookID: String?

    // MARK: - Published State

    @Published private(set) var isPlaying: Bool = false
    /// 当前正在朗读的段：唯一事实来源是 `segments[currentSegmentIndex]`，这里只是只读投影，
    /// 随 `segments` / `currentSegmentIndex` 的发布自动刷新，不再单独存副本。
    var currentSegment: SpeechSegment? {
        segments.indices.contains(currentSegmentIndex) ? segments[currentSegmentIndex] : nil
    }
    @Published private(set) var currentSegmentIndex: Int = 0
    @Published private(set) var segments: [SpeechSegment] = []
    @Published private(set) var currentChapterTitle: String = ""
    @Published private(set) var currentChapterIndex: Int = 0
    @Published private(set) var bookTitle: String = ""
    @Published private(set) var author: String = ""
    @Published private(set) var coverImage: UIImage?
    @Published private(set) var coverURL: String = ""
    @Published private(set) var coverSourceID: String?
    @Published private(set) var coverLocalPath: String?
    var artworkLoader: PlaybackArtworkLoader?
    private var artworkTask: Task<Void, Never>?

    private enum StoreKey {
        static let playbackRate = "com.mtsk.readaloud.playback_rate"
    }

    @Published var playbackRate: Float {
        didSet {
            // 值未变不重建：连续保存/同值设置不得触发 utterance 重建（审计 hardening-4 P2）
            guard playbackRate != oldValue else { return }
            UserDefaults.standard.set(playbackRate, forKey: StoreKey.playbackRate)
            playbackController.setRate(playbackRate)
            // 设置页完整提交会紧接着做唯一一次强制切换：此时先只保存/同步速率，不重建旧配置的系统语音。
            guard !suppressPlaybackRateApplyForSettingsCommit else { return }
            applyPlaybackRateToSystemSpeechIfNeeded()
            if phase == .playing, currentSpeechProfile.kind != .system {
                startProgressTicker()
            } else if phase == .playing {
                refreshBackgroundGapSustain()
            }
            if phase == .playing || phase == .paused {
                updateNowPlaying()
            }
        }
    }

    /// 设置页完整提交（倍速 + 配置/策略）协调期间，抑制倍速 didSet 的中间重建/起播。
    private var suppressPlaybackRateApplyForSettingsCommit = false

    /// 倍速唯一设置入口：设置页、阅读页/本地朗读语速面板、听书控制条与 CarPlay 都改调这里。
    /// 同值设置短路，不写盘、不重建系统语音；实际保存与应用仍由上方 `playbackRate.didSet` 单一路径完成。
    func setPlaybackRate(_ rate: Float) {
        guard playbackRate != rate else { return }
        playbackRate = rate
    }

    /// 应用一次配置快照：可选迁移倍速按各自条件交付，再把最终有效配置、可用列表与强制刷新标记
    /// 交给唯一 `switchProfile` 入口。由装配层在绑定 `TTSProfileStore.bindSessionSync` 时调用。
    func applyProfileSnapshot(_ snapshot: TTSProfileStore.SessionSyncSnapshot) {
        if let rate = snapshot.migratedPlaybackRate,
           snapshot.migratedPlaybackRateOverridesExisting || abs(playbackRate - 1.0) < 0.001 {
            setPlaybackRate(rate)
        }
        switchProfile(
            snapshot.profile,
            forceReconfigure: snapshot.forceReconfigure,
            availableProfiles: snapshot.availableProfiles
        )
    }

    /// 一次完整设置提交的会话出口：把可选倍速与最终配置快照协调应用。
    /// - 需要强制重配时：倍速先静默保存/同步到播放器，由随后的唯一一次强制 `switchProfile` 统一重置、
    ///   重建并使用新倍速起播，不先重建旧配置/旧系统语音（避免中间 `.play` 与重复重置）。
    /// - 不需要强制重配时：倍速按独立入口即时生效，快照仍走同一 `applyProfileSnapshot` 发布路径。
    func applySettingsCommit(_ snapshot: TTSProfileStore.SessionSyncSnapshot, playbackRate: Float?) {
        if let playbackRate, playbackRate != self.playbackRate {
            if snapshot.forceReconfigure {
                suppressPlaybackRateApplyForSettingsCommit = true
                defer { suppressPlaybackRateApplyForSettingsCommit = false }
                self.playbackRate = playbackRate
            } else {
                setPlaybackRate(playbackRate)
            }
        }
        applyProfileSnapshot(snapshot)
    }

    /// 系统语音改语速热切换（审计 P1）：AVSpeech 当前 utterance rate 已固定，
    /// 从 currentCue 起按新 rate 重建，play/pause 意图保持不变。
    /// 注意：Reader 面板是连续 slider，拖动中会多次重建，松手后收敛到最终 rate。
    private func applyPlaybackRateToSystemSpeechIfNeeded() {
        guard currentSpeechProfile.kind == .system,
              !segments.isEmpty,
              currentSegmentIndex >= 0, currentSegmentIndex < segments.count,
              phase == .playing || phase == .paused else { return }
        let wasPlaying = (phase == .playing)
        let cue = currentCue ?? segments[currentSegmentIndex].cues.first
        guard let cue else { return }
        playSystemCue(cue, segmentIndex: currentSegmentIndex, autoPlay: wasPlaying)
    }

    @Published private(set) var currentTime: TimeInterval = 0.0
    @Published private(set) var totalDuration: TimeInterval = 0.0

    /// The visible cue samples the actual audio clock between published progress ticks.
    var cueHighlightPlaybackTime: TimeInterval? {
        guard totalDuration > 0, playbackController.hasSeekableAudio else { return nil }
        if phase == .paused { return currentTime }
        return phase == .playing ? playbackController.currentTime : nil
    }
    @Published private(set) var errorMessage: String?

    // MARK: - Playback Phase Machine (PR-A)

    /// 权威播放状态。`isPlaying` 继续保留（UI 兼容），由 `setPhase` 统一同步。
    @Published private(set) var phase: ReadAloudPhase = .idle

    /// 系统语音最近一次 `willSpeakRange` 回调的 utterance 内 UTF-16 Range（PR-B 映射到 Cue）。
    @Published private(set) var systemSpeechRangeInUtterance: NSRange?

    // MARK: - Lyrics Cue Tracking (PR-B)

    /// 当前朗读中的歌词 Cue（系统语音由 delegate 精确驱动，云音频由时间映射驱动）。
    /// PR-C 歌词视图消费此值滚动。
    @Published private(set) var currentCue: SpeechCue?

    /// 云音频跨段/未就绪时的延迟 Cue 跳转（音频就绪后消费）。
    private var pendingCueSeekID: String?

    /// 加载完成后保持暂停（审计 B3）：暂停中切段/跳章时置位，音频就绪后 pause 而非播放。
    /// 云音频 pause() 天然精确；系统语音走 `deferredSystemSpeak` 延迟到 resume 才 speak。
    private var pauseAfterLoad = false
    /// 暂停意图下的系统语音待播句（备好不发声，resume 时才真正 speak，消除入列竞态）。
    private var deferredSystemSpeak: (cue: SpeechCue, segmentIndex: Int)?

    // MARK: - Failure Recovery (Hardening)

    /// 失败恢复上下文（审计）：failed 只记录“什么失败了”，UI 永远调 retryLastFailure，
    /// 由 Session 决定重试对象——合成失败重播当前段，章节失败重取章节，不再重试错对象。
    enum ReadAloudFailureRecovery {
        case segment
        case initialChapter(index: Int)
        case chapterTransition(direction: ChapterTransitionDirection)
        case jumpToChapter(index: Int)
    }

    private var failureRecovery: ReadAloudFailureRecovery = .segment
    weak var diagnosticLogger: AppLogger?
    /// Identity of the one utterance submitted to the system. The UI highlight may move
    /// independently, so it must never decide which sentence has actually completed.
    private var submittedSystemCueID: String?
    private var systemFallbackCueID: String?
    private struct RoleVoice: Equatable {
        let roleID: UUID
        let profile: TTSProviderProfile?
    }
    private var voicesUsingFallbackOnFailure: [RoleVoice] = []
    /// UI 失败分类（审计）：只有 TTS 合成类错误才展示“用系统语音”，
    /// 章节加载类错误换系统语音没有意义，只给重试。
    enum ReadAloudFailureCategory {
        case synthesis
        case chapterLoad
        case quotaExhausted
        case premiumRequired
    }

    private var accessFailureCategoryOverride: ReadAloudFailureCategory?

    var failureCategory: ReadAloudFailureCategory {
        if case .failed = phase, case .segment = failureRecovery, let override = accessFailureCategoryOverride {
            return override
        }
        switch failureRecovery {
        case .segment:
            return .synthesis
        case .initialChapter, .chapterTransition, .jumpToChapter:
            return .chapterLoad
        }
    }
    /// 首章异步加载任务（startFromSource initialText=nil 路径）：stop/新启动时显式取消，
    /// generation guard 只阻止落地，不能替代取消网络 fetch。
    private var chapterLoadTask: Task<Void, Never>?

    /// 章节原文 UTF-16 总长度（章节进度分母，PR-C 主进度条使用）。
    @Published private(set) var chapterUTF16Length: Int = 0

    /// 当前系统语音 utterance 的整章绝对 base（测试断言跳句对齐用）。
    var activeSystemBaseOffset: Int {
        playbackController.systemSpeechBaseOffset
    }

    /// 当前朗读位置的 UTF-16 偏移（章节进度分子，Cue 级精度）。
    /// 优先级：系统语音字级 Range > 当前 Cue > 当前 Segment 起点。
    var currentUTF16Offset: Int? {
        if playbackController.isSystemSpeech, let range = systemSpeechRangeInUtterance {
            return range.location
        }
        if let cue = currentCue {
            return cue.sourceUTF16Range.location
        }
        guard currentSegmentIndex >= 0, currentSegmentIndex < segments.count else { return nil }
        return segments[currentSegmentIndex].sourceUTF16Range.location
    }

    /// 当前展示给 Reader 的绝对章节 UTF-16 Range。
    /// 系统语音使用 willSpeakRange 的精确字词；云音频退化为当前 Cue。
    var activeSpeechUTF16Range: NSRange? {
        guard phase == .playing || phase == .paused else { return nil }
        if playbackController.isSystemSpeech,
           let range = systemSpeechRangeInUtterance {
            return range
        }
        if let cue = currentCue {
            return cue.sourceUTF16Range
        }
        guard currentSegmentIndex >= 0, currentSegmentIndex < segments.count else { return nil }
        return segments[currentSegmentIndex].sourceUTF16Range
    }

    /// The catalog must not wait for a word-range callback or page rendering.
    var activeChapterPosition: ReadAloudChapterPosition? {
        guard phase != .idle, let bookID = readAloudBookID, !bookID.isEmpty, !currentChapterID.isEmpty else { return nil }
        return ReadAloudChapterPosition(bookID: bookID, sourceID: currentChapterSourceID,
            chapterID: currentChapterID, chapterIndex: currentChapterIndex)
    }

    /// 带书籍/来源/章节身份的展示快照，Reader 必须先校验身份再消费 Range。
    var activeSpeechPosition: ReadAloudSpeechPosition? {
        guard let bookID = readAloudBookID,
              !bookID.isEmpty,
              let range = activeSpeechUTF16Range else { return nil }
        return ReadAloudSpeechPosition(
            bookID: bookID,
            sourceID: currentChapterSourceID,
            chapterID: currentChapterID,
            chapterIndex: currentChapterIndex,
            range: range
        )
    }

    /// 当前章节的书源身份，供前台播放器登记脚本提示范围使用。
    var foregroundSourceID: String? {
        let value = currentChapterSourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// 章节文本进度 0...1（逐句推进；播完强制 1.0，避免停在 94%）。
    var chapterProgress: Double {
        if phase == .ended { return 1.0 }
        guard chapterUTF16Length > 0, let offset = currentUTF16Offset else { return 0 }
        return min(max(Double(offset) / Double(chapterUTF16Length), 0), 1)
    }

    // MARK: - Chapter Timeline (Hardening-3)

    /// 各 Segment 在章节时间轴上的起始秒（累计和；当前段用真实时长，其余用估算）。
    /// App 内 ±15s、锁屏 Seek、章节总时长共用同一模型。
    func chapterTimelineStarts() -> [TimeInterval] {
        var starts: [TimeInterval] = []
        var cursor: TimeInterval = 0
        for idx in segments.indices {
            starts.append(cursor)
            cursor += effectiveSegmentDuration(at: idx)
        }
        return starts
    }

    /// 章节总时长（当前段真实时长 + 其余估算）。
    var chapterTotalDuration: TimeInterval {
        var total: TimeInterval = 0
        for idx in segments.indices {
            total += effectiveSegmentDuration(at: idx)
        }
        return total
    }

    /// 当前在章节时间轴上的位置（秒）。
    var chapterTimePosition: TimeInterval {
        if phase == .ended { return chapterTotalDuration }
        let starts = chapterTimelineStarts()
        guard currentSegmentIndex >= 0, currentSegmentIndex < segments.count else { return 0 }
        let segStart = starts[currentSegmentIndex]
        if currentSpeechProfile.kind == .system || !playbackController.hasSeekableAudio {
            // 系统语音/无音频：按当前 Cue 估算时间定位
            if let cue = currentCue, let start = cue.startTime {
                return segStart + start
            }
            return segStart
        }
        return segStart + min(max(currentTime, 0), max(totalDuration, 0))
    }

    /// 各段已解析出的真实时长（审计 P1）：云音频加载完成即按 segment.id 持久保存，
    /// 换段后不再跌回估算值，章节轴/锁屏时长/跨段 seek 全程稳定。
    /// 新章节、切音色时清空（不同 Provider 音频长度可能完全不同）。
    private var resolvedSegmentDurations: [String: TimeInterval] = [:]
    private struct ReadySegmentAudio: Equatable {
        let cacheKey: String
        let fileURL: URL
    }

    /// 已落盘的本地音频文件（按 segment.id 索引，同时绑定合成计划 cacheKey，供 AVQueuePlayer 连续入队前校验）。
    private var readySegmentFiles: [String: ReadySegmentAudio] = [:]
    /// 下一章预取音频的 canonical cache keys，用于跨段/跨章升代保留，避免误杀预取。
    private var nextChapterPinnedCacheKeys: Set<String> = []

    private func effectiveSegmentDuration(at index: Int) -> TimeInterval {
        guard segments.indices.contains(index) else { return 0 }
        if let resolved = resolvedSegmentDurations[segments[index].id], resolved > 0 {
            return resolved
        }
        return max(segments[index].estimatedDuration, 0.5)
    }

    /// 测试用：直接写入某段真实时长（验证持久化逻辑；真实写入只发生在音频加载成功时）。
    func debugSetResolvedDuration(_ duration: TimeInterval, forSegmentID id: String) {
        resolvedSegmentDurations[id] = duration
    }

    /// 预估剩余时长（硬化-4）：基于统一章节轴，并按语速折算成用户实际等待时间，
    /// 与锁屏章节时长保持同一模型。
    var estimatedRemainingTime: TimeInterval? {
        guard !segments.isEmpty, phase != .ended else { return nil }
        let remaining = max(chapterTotalDuration - chapterTimePosition, 0)
        return remaining / max(Double(playbackRate), 0.1)
    }

    // UI presentation states (Tg@TrollstoreKios dual-state)
    @Published var isMiniPillVisible: Bool = false
    @Published var isFullPlayerPresented: Bool = false
    @Published private(set) var miniPillActivationSequence: UInt64 = 0

    /// 会话是否处于“播放活跃”态：正在出声、段间合成间隙或换章间隙。
    /// 展示（悬浮丸）与让路/外部打断判断统一用它，不把 `phase == .playing` 当唯一条件。
    private var isActivelyPlaying: Bool {
        switch phase {
        case .playing, .preparing, .transitioningChapter:
            return true
        case .idle, .paused, .ended, .failed:
            return false
        }
    }

    var isMiniPillActivelyPlaying: Bool { isActivelyPlaying }

    // Sleep Timer
    @Published private(set) var sleepTimerOption: ReadAloudSleepTimerOption = .off
    @Published private(set) var sleepTimerRemainingSeconds: Int?
    /// “播完当前句”定时锚定的 Cue（审计 P1）：设置定时那一刻的 currentCue，
    /// 该 Cue 一旦播完（切换到别的 Cue）即停；nil 时退化为播完当前 Segment。
    private var sleepStopCueID: String?

    // Active TTS Profile
    @Published private(set) var activeProfile: TTSProviderProfile = .defaultSystem

    // MARK: - Callbacks

    var onSegmentChanged: ((SpeechSegment) -> Void)?
    var onRequireNextChapter: (() async -> (chapterIndex: Int, title: String, content: String)?)?
    var onRequirePreviousChapter: (() async -> (chapterIndex: Int, title: String, content: String)?)?
    /// 章节来源（PR-D）：设置后跳章走 source，不再依赖 ReaderView 的 viewModel 回调；
    /// 为 nil 时回退到 onRequire 回调（兼容旧调用与测试）。
    var chapterSource: (any ReadAloudChapterSource)? {
        // 换了来源（换源、测试替换）后，旧来源预取的下一章不能再用。
        didSet { discardNextChapterPrefetch() }
    }
    /// 是否有在途的切章/跳章请求（首章异步加载不算切章）：由 `chapterRequest` 派生的只读视图。
    var isChapterTransitioning: Bool { chapterRequest?.isTransition == true }

    // MARK: - Core Components

    /// 约 3～4 段（每段 ~120 字）。30 秒只够下一段，后台一切段就断。
    private let coordinator: ReadAloudCoordinator
    private let officialGateway: OfficialReaderSpeechGateway
    private let quotaStore: OfficialListeningQuotaStore
    private let premiumGateProvider: @MainActor () -> PremiumGate?
    private let uptimeProvider: () -> TimeInterval
    private let wallClockProvider: () -> Date
    private let timerScheduler: (TimeInterval, @escaping @MainActor () -> Void) -> ReadAloudTimerHandle
    /// 续播保存 debounce 的等待闭包（默认 `Task.sleep`；测试可注入手动放行的等待）。
    private let resumeSaveSleep: @Sendable (TimeInterval) async -> Void
    private let providerFactoryBox: ReadAloudTTSProviderFactoryBox
    private var providerFactory: (TTSProviderProfile) -> any TTSProvider {
        { [providerFactoryBox] profile in providerFactoryBox.makeProvider(for: profile) }
    }
    private let directorFeatureFlagProvider: @Sendable () -> SpeechDirectorFeatureFlag.Configuration
    private let roleStore: SpeechRoleStore
    private let officialServiceConfiguredProvider: @Sendable () -> Bool
    private let profilesProvider: @MainActor () -> [TTSProviderProfile]
    private let secureStore: any SecureCredentialStoring
    private let consentStore: CloudTTSConsentStore
    private var roleSubscription: AnyCancellable?
    private var roleAccessSubscription: AnyCancellable?
    private var customTTSAccessSubscription: AnyCancellable?
    private var officialQuotaBilling = OfficialQuotaBilling()
    private var roleConfiguration = SpeechRoleConfiguration()
    private var officialSpeechConfig: OfficialReaderSpeechConfig?
    private var singleVoiceOnly = false
    private var hasSessionVoiceOverride = false
    private var allowsMultipleRoles: Bool {
        !singleVoiceOnly && SpeechAccessPolicy.allowsMultiRole(gate: premiumGateProvider())
    }

    private func updateOfficialCasting(_ catalog: OfficialReaderSpeechConfig) throws {
        let changed = officialSpeechConfig != catalog
        officialSpeechConfig = catalog
        guard activeProfile.isOfficial, roleConfiguration.listeningMode != .single else { return }
        let needsCast = roleConfiguration.roles.contains { role in
            guard role.followsOfficialCast, role.officialVoiceConfirmed != true else { return false }
            guard let saved = role.officialVoice else { return true }
            return (try? catalog.voiceID(for: saved)) == nil
        }
        guard needsCast else {
            if changed { refreshPinnedCacheKeys() }
            return
        }
        if let bookID = readAloudBookID {
            // A transcript correction can arrive while a request is pending. Write only the latest copy.
            var latest = roleStore.configuration(for: bookID)
            if latest.assignOfficialVoices(catalog, fallback: activeProfile) {
                try roleStore.save(latest, for: bookID, notify: false)
            }
            let saved = Dictionary(uniqueKeysWithValues: latest.roles.map { ($0.id, $0.officialVoice) })
            for i in roleConfiguration.roles.indices {
                if let voice = saved[roleConfiguration.roles[i].id] { roleConfiguration.roles[i].officialVoice = voice }
            }
        } else {
            roleConfiguration.assignOfficialVoices(catalog, fallback: activeProfile)
        }
        refreshPinnedCacheKeys()
    }
    private var currentChapterText = ""
    private var currentChapterDigest = ""
    private var hasPendingTranscriptRoles = false

    struct TranscriptRoleContext {
        let chapter: ReadAloudChapterPosition
        let digest: String
        let roles: [SpeechRole]
    }

    enum TranscriptRoleError: LocalizedError {
        case sentenceChanged
        case roleRemoved

        var errorDescription: String? {
            switch self {
            case .sentenceChanged: String(localized: "章节或句子已更新，请重新选择。")
            case .roleRemoved: String(localized: "这个角色已移除，请重新选择。")
            }
        }
    }

    var transcriptRoleContext: TranscriptRoleContext? {
        guard allowsMultipleRoles, !isChapterTransitioning, chapterLoadTask == nil,
              let chapter = activeChapterPosition, !segments.isEmpty else { return nil }
        return TranscriptRoleContext(chapter: chapter, digest: currentChapterDigest, roles: roleConfiguration.roles)
    }

    func assignTranscriptRole(_ roleID: UUID?, to cue: SpeechCue, in context: TranscriptRoleContext) throws {
        let text = currentChapterText as NSString
        let range = cue.sourceUTF16Range
        guard let current = transcriptRoleContext, current.chapter == context.chapter, current.digest == context.digest,
              range.location >= 0, range.length > 0, range.location <= text.length,
              range.length <= text.length - range.location,
              text.rangeOfComposedCharacterSequences(for: range) == range,
              text.substring(with: range) == cue.text else { throw TranscriptRoleError.sentenceChanged }

        let chapter = context.chapter
        try assignBookSentence(roleID, bookID: chapter.bookID, sourceID: chapter.sourceID,
            chapterID: chapter.chapterID, text: currentChapterText, range: range)
    }

    func assignBookSentence(_ roleID: UUID?, bookID: String, sourceID: String, chapterID: String,
                            text: String, range: NSRange) throws {
        try PremiumGate.current?.require(.multiRoleListening)
        var configuration = roleStore.configuration(for: bookID)
        guard roleID == nil || configuration.roles.contains(where: { $0.id == roleID }) else {
            throw TranscriptRoleError.roleRemoved
        }
        configuration.assign(roleID: roleID, sourceID: sourceID, chapterID: chapterID, text: text, range: range)
        try roleStore.save(configuration, for: bookID, notify: false)
        guard let active = activeChapterPosition, active.bookID == bookID, active.sourceID == sourceID,
              active.chapterID == chapterID, currentChapterDigest == SpeechRoleConfiguration.chapterDigest(text) else { return }
        // Keep the current utterance or file, including its paused position.
        // Queued files still use the old assignments until the next sentence is loaded.
        hasPendingTranscriptRoles = true
        playbackController.syncQueuedAudioFiles([])
    }

    private func applyPendingTranscriptRoles(at cue: SpeechCue, autoPlay: Bool) -> Bool {
        guard hasPendingTranscriptRoles else { return false }
        playbackController.resetPlayback()
        beginChapter(index: currentChapterIndex, title: currentChapterTitle, text: currentChapterText,
            startUTF16Offset: cue.sourceUTF16Range.location, sourceID: currentChapterSourceID,
            chapterID: currentChapterID, chapterURL: currentChapterURL, autoPlay: autoPlay,
            reloadingRoles: true)
        return true
    }

    private func resolvedRuntimeProfile(
        _ profile: TTSProviderProfile,
        availableProfiles: [TTSProviderProfile]? = nil
    ) -> TTSProviderProfile {
        guard profile.isOfficial, !officialServiceConfiguredProvider() else {
            return profile
        }
        return TTSProfileStore.resolveRuntimeProfile(
            profile,
            in: availableProfiles ?? profilesProvider(),
            officialServiceConfigured: false,
            allowsCustomThirdParty: SpeechAccessPolicy.allowsCustomThirdPartyTTS(gate: premiumGateProvider()),
            secureStore: secureStore,
            isConsentGranted: { consentStore.isGranted(for: $0) }
        )
    }

    private func roleProfile(for segment: SpeechSegment, configuration: SpeechRoleConfiguration? = nil) -> TTSProviderProfile? {
        let config = configuration ?? roleConfiguration
        let officialConfigured = officialServiceConfiguredProvider()
        let fallback = resolvedRuntimeProfile(activeProfile)
        guard let resolved = config.profile(
            for: segment.roleID,
            profiles: profilesProvider(),
            fallback: fallback,
            officialServiceConfigured: officialConfigured
        ) else {
            return nil
        }
        return resolvedRuntimeProfile(resolved)
    }

    /// 当前句实际使用的朗读配置：只有本句处于“合成失败后临时替读”范围时临时取系统语音，
    /// 不改全局配置与本书选角；其余情况按角色解析（段缺失时返回 nil，由调用方兜底）。
    private func resolvedSpeechProfile(for segment: SpeechSegment?) -> TTSProviderProfile? {
        if let systemFallbackCueID, systemFallbackCueID == currentCue?.id { return .defaultSystem }
        return segment.flatMap { roleProfile(for: $0) }
    }

    var currentSpeechProfile: TTSProviderProfile {
        let segment = segments.indices.contains(currentSegmentIndex) ? segments[currentSegmentIndex] : nil
        return resolvedSpeechProfile(for: segment) ?? activeProfile
    }

    var currentRoleName: String {
        currentSegment?.roleID.flatMap { id in roleConfiguration.roles.first { $0.id == id }?.name } ?? "旁白"
    }

    private func refreshRoles(for bookID: String) {
        guard readAloudBookID == bookID, !currentChapterText.isEmpty,
              phase != .idle, phase != .ended, !isChapterTransitioning, chapterLoadTask == nil else { return }
        let offset = currentUTF16Offset ?? 0
        let shouldPlay = phase == .playing || phase == .preparing
        playbackController.resetPlayback()
        beginChapter(index: currentChapterIndex, title: currentChapterTitle, text: currentChapterText,
            startUTF16Offset: offset, sourceID: currentChapterSourceID, chapterID: currentChapterID,
            chapterURL: currentChapterURL, autoPlay: shouldPlay)
    }

    private func prefetchProfiles(for segments: [SpeechSegment], configuration: SpeechRoleConfiguration) -> [String: TTSProviderProfile] {
        Dictionary(uniqueKeysWithValues: segments.compactMap { segment in
            roleProfile(for: segment, configuration: configuration).map { (segment.id, $0) }
        })
    }
    private let playbackController: any AudioPlaybackControlling
    private let backgroundKeepAlive: BackgroundPlaybackKeepAlive
    private var activeProvider: any TTSProvider = SystemTTSProvider()

    private var progressTicker: ReadAloudTimerHandle?
    private var sleepTimer: ReadAloudTimerHandle?

    // MARK: - Resume Persistence (speech-resume)

    /// 当前听书 bookID（startFromSource/start 时写入，stop 后保留用于恢复查询）。
    private(set) var readAloudBookID: String?
    private var readAloudContext: ReadAloudBookContext?
    private var currentChapterSourceID: String = ""
    private var currentChapterID: String = ""
    private var currentChapterURL: String = ""
    private var readAloudProgressRepository: (any ReadAloudProgressRepositoryProtocol)?
    /// App 级一次性注入（RootView 启动时绑定 container；只捕获 container，不捕获任何 ViewModel）。
    /// Session 启动时固定本次书籍 bookID/chapterSource，章节 URL 只取本次 ReadAloudChapter，
    /// 跨书切换不可能污染另一本书的回调上下文（P1）。
    private var promoteToBookshelfHandler: ((ReadAloudBookContext, ReadAloudChapter) async -> Void)?
    /// 听书停止/暂停/进后台时把听到的位置写回阅读进度（听书进度与阅读进度原本各存一份）。
    private var syncReadingProgressHandler: ((ReadAloudProgressEntry) async throws -> Void)?
    private var resumeSaveTask: Task<Void, Never>?
    /// 单调时钟记录（systemUptime），避免系统时间跳变影响落盘间隔判断：
    /// 区分最近入队时间与最近成功持久化时间，写入失败时不掩盖下一次检查点重试。
    private var lastReadAloudSaveEnqueuedUptime: TimeInterval?
    private var lastReadAloudSaveSuccessUptime: TimeInterval?
    private var pendingReadAloudSaveWindowStartUptime: TimeInterval?
    var maxReadAloudSaveInterval: TimeInterval = 10.0
    /// 串行写入链：快照→保存按提交顺序执行，不依赖不受控 Task 完成顺序（P1）。
    /// 单调递增、永不重置——旧会话的迟到保存排在新会话保存之前，不可能插队覆盖。
    private var resumeWriteChain: Task<Void, Never>?
    /// 内存墓碑快路径：已删除书籍的新快照不再入队（repo 墓碑表是最终防线）。
    private var retiredResumeBookIDs: Set<String> = []
    /// 位置有效标记：stop/halt 后当前 Cue 已清空，此时不得再从残留 segments 生成快照，
    /// 否则段首 offset 会以更新的 updatedAt 覆盖正确的停止位置（P1 倒退）。
    /// pause/seek/跳章保持有效；新 beginChapter 重新置位。
    private var resumePositionValid = true
    /// 在途入书架任务（按书跟踪）：abandon 等待它们完成后再删，保证删除胜出（P1）。
    /// 任务体内只做书架写入，不再读取 Session 实时状态做听书保存。
    private var inFlightPromoteTasks: [String: [PromoteFlight]] = [:]
    /// 最近一次听书保存失败的诊断（成功写入后不清零，测试与排障可读）。
    private(set) var lastResumeSaveError: String?
    /// 首章待恢复 offset（继续听经 startUTF16Offset 传入）：首章加载失败重试时继续传递（P2）。
    private var initialResumeOffset: Int?
    private var initialResumeAnchor: String?
    private var initialResumeAnchorPrefix: String?
    private var initialResumeChapterLength: Int?
    private nonisolated(unsafe) var backgroundResumeObserver: Any?
    private nonisolated(unsafe) var willTerminateObserver: Any?
    private nonisolated(unsafe) var foregroundResumeObserver: Any?
    /// 与有声书、视频互斥出声（见 PlaybackOwnership）。
    private let playbackOwnership: PlaybackOwnership
    private let playbackClaim = PlaybackOwnership.Claim(kind: .readAloud, id: UUID())
    private nonisolated(unsafe) var ownershipObserver: Any?

    private struct PromoteFlight {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let resumeLogger = Logger(subsystem: "com.mtsk.readaloud", category: "resume")

    /// 注入听书进度持久化依赖（App 启动时调用一次；测试可注入内存仓储）。
    func configureResumePersistence(
        progressRepository: any ReadAloudProgressRepositoryProtocol,
        promoteToBookshelf: ((ReadAloudBookContext, ReadAloudChapter) async -> Void)? = nil,
        syncReadingProgress: ((ReadAloudProgressEntry) async throws -> Void)? = nil
    ) {
        self.readAloudProgressRepository = progressRepository
        self.promoteToBookshelfHandler = promoteToBookshelf
        self.syncReadingProgressHandler = syncReadingProgress
    }

    /// 在串行写入链里排队同步阅读进度，保证排在对应的听书进度保存之后。
    private func enqueueReadingProgressSync(_ entry: ReadAloudProgressEntry) {
        assert(Thread.isMainThread, "ReadAloudSessionStore resume state must be accessed on the main thread")
        guard let handler = syncReadingProgressHandler else { return }
        enqueueResumeWrite { try await handler(entry) }
    }

    /// 测试用：取消在途任务、等待 promote 与写入链结束后重置，避免残留任务污染后续 suite（P2 测试卫生）。
    func debugResetResumePersistence() async {
        resumeSaveTask?.cancel()
        resumeSaveTask = nil
        lastReadAloudSaveEnqueuedUptime = nil
        lastReadAloudSaveSuccessUptime = nil
        pendingReadAloudSaveWindowStartUptime = nil
        maxReadAloudSaveInterval = 10.0
        let flights = inFlightPromoteTasks.values.flatMap { $0 }
        inFlightPromoteTasks.removeAll()
        for flight in flights {
            flight.task.cancel()
        }
        for flight in flights {
            await flight.task.value
        }
        await waitForResumeWrites()
        readAloudProgressRepository = nil
        promoteToBookshelfHandler = nil
        readAloudBookID = nil
        readAloudContext = nil
        currentChapterSourceID = ""
        currentChapterID = ""
        currentChapterURL = ""
        retiredResumeBookIDs.removeAll()
        lastResumeSaveError = nil
        initialResumeOffset = nil
        initialResumeAnchor = nil
        initialResumeAnchorPrefix = nil
        initialResumeChapterLength = nil
        resumePositionValid = true
    }

    func fetchResumeProgress(bookID: String) async -> ReadAloudProgressEntry? {
        try? await readAloudProgressRepository?.fetch(bookID: bookID)
    }

    /// Read-only live position for the reader's start-position choice. No database write or playback change.
    var currentResumeProgress: ReadAloudProgressEntry? { makeResumeEntry() }

    /// 1）快照：位置有效性的唯一判定入口。无书 / 已删（墓碑）/ 位置失效 / 无内容 → nil；
    /// 所有写入路径都只能从本方法产出的有效快照出发，失效位置不会再生成快照。
    private func makeResumeEntry() -> ReadAloudProgressEntry? {
        assert(Thread.isMainThread, "ReadAloudSessionStore resume state must be accessed on the main thread")
        guard let bookID = readAloudBookID, !bookID.isEmpty else { return nil }
        guard !retiredResumeBookIDs.contains(bookID) else { return nil }
        guard resumePositionValid else { return nil }
        guard !segments.isEmpty else { return nil }
        let offset = currentUTF16Offset ?? 0
        return ReadAloudProgressEntry(
            bookID: bookID,
            sourceID: currentChapterSourceID,
            chapterID: currentChapterID,
            chapterURL: currentChapterURL,
            chapterTitle: currentChapterTitle,
            chapterIndex: currentChapterIndex,
            textOffset: max(offset, 0),
            cueID: currentCue?.id,
            anchorText: ReadAloudAnchor.make(offset: max(offset, 0), segments: segments),
            anchorPrefix: ReadAloudAnchor.makePrefix(offset: max(offset, 0), segments: segments),
            chapterLength: chapterUTF16Length > 0 ? chapterUTF16Length : nil,
            updatedAt: wallClockProvider()
        )
    }

    /// 2）排队：串行链入队的唯一入口，按提交顺序执行写入。写入失败记录诊断（不静默吞错）。
    private func enqueueResumeWrite(_ work: @escaping @Sendable () async throws -> Void) {
        resumeWriteChain = chainedResumeWrite(after: resumeWriteChain, work: work)
    }

    private func chainedResumeWrite(
        after previous: Task<Void, Never>?,
        work: @escaping @Sendable () async throws -> Void
    ) -> Task<Void, Never> {
        Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                try await work()
            } catch {
                self?.noteResumeSaveError(error)
            }
        }
    }

    private func noteResumeSaveError(_ error: Error) {
        lastResumeSaveError = error.localizedDescription
        resumeLogger.error("read-aloud progress save failed: \(error.localizedDescription, privacy: .public)")
    }

    /// 排队保存一份已捕获的快照（纯入队：不等待、不回写状态）。
    /// `reviving` 时在同一段写入里先清墓碑再存起点。
    private func enqueueResumeSave(_ entry: ReadAloudProgressEntry, reviving: Bool = false) {
        guard let repository = readAloudProgressRepository else { return }
        let bookID = entry.bookID
        enqueueResumeWrite {
            if reviving {
                // 新一次起听：先清墓碑再存起点；旧会话迟到保存已排在本闭包之前，
                // 先执行（被墓碑丢弃），不可能越过 revive 写回。
                try await repository.revive(bookID: bookID)
            }
            try await repository.save(entry)
        }
    }

    /// 一次事件只捕获一次快照：按事件条件排队听书保存，再按条件排队阅读进度同步
    /// （同一条串行链，保存恒排在同步之前）。返回本次快照，供日志与诊断使用。
    @discardableResult
    private func recordResumeSnapshot(
        syncingReadingProgress: Bool,
        reviving: Bool = false
    ) -> ReadAloudProgressEntry? {
        guard let entry = makeResumeEntry() else { return nil }
        enqueueResumeSave(entry, reviving: reviving)
        if syncingReadingProgress { enqueueReadingProgressSync(entry) }
        return entry
    }

    /// Cue 变化后 debounce 1.5s 落盘，且基于单调时钟最多间隔 `maxReadAloudSaveInterval`
    /// 强制提交一次检查点避免连续短 Cue 饥饿；ticker 每 0.5s 不得直写 SQLite。
    func scheduleReadAloudProgressSave() {
        guard readAloudProgressRepository != nil || syncReadingProgressHandler != nil,
              readAloudBookID != nil else { return }
        let now = uptimeProvider()
        let baseline = lastReadAloudSaveSuccessUptime ?? pendingReadAloudSaveWindowStartUptime
        if let baseline, now - baseline >= maxReadAloudSaveInterval {
            // 避免同一时刻连续短 Cue 重复触发多次无间隔 flush，按入队节流（至少 0.1s）
            let recentlyEnqueued = lastReadAloudSaveEnqueuedUptime.map { now - $0 < 0.1 } ?? false
            if !recentlyEnqueued {
                resumeSaveTask?.cancel()
                resumeSaveTask = nil
                lastReadAloudSaveEnqueuedUptime = now
                Task { @MainActor [weak self] in
                    await self?.flushReadAloudProgress()
                }
                return
            }
        }
        if pendingReadAloudSaveWindowStartUptime == nil {
            pendingReadAloudSaveWindowStartUptime = now
        }
        resumeSaveTask?.cancel()
        resumeSaveTask = Task { [weak self] in
            guard let self else { return }
            await self.resumeSaveSleep(Self.resumeSaveDebounceInterval)
            guard !Task.isCancelled else { return }
            await self.flushReadAloudProgress()
        }
    }

    /// 真 flush：有当前快照则入队，并等待整个 tail 完成才返回（P1 后台 durability）。
    /// stop() 后位置有效标记已清、快照为 nil 时，不新增写入，但仍要等 stop 已排队的
    /// 保存落盘——否则后台 task 会提前结束，排队写入可能永远没执行。
    /// 与 pause/stop 的纯入队语义区分：需要 durability 保证的调用方（后台、测试）用此接口。
    func flushReadAloudProgress() async {
        if let entry = makeResumeEntry() {
            lastReadAloudSaveEnqueuedUptime = uptimeProvider()
            if let repository = readAloudProgressRepository {
                enqueueResumeWrite { [weak self] in
                    try await repository.save(entry)
                    await MainActor.run {
                        self?.lastReadAloudSaveSuccessUptime = self?.uptimeProvider()
                        self?.pendingReadAloudSaveWindowStartUptime = nil
                    }
                }
            }
            if phase == .playing || phase == .transitioningChapter {
                enqueueReadingProgressSync(entry)
            }
        }
        await waitForResumeWrites()
    }

    /// 3）等待完成：等待调用时已入队的整条写入链排空。本身不捕获快照、不新增任何写入。
    private func waitForResumeWrites() async {
        let tail = resumeWriteChain
        await tail?.value
    }

    /// 进后台：先落盘听书位置，再同步阅读进度，并等待写入链排空。
    /// 与计时器、换段和停止操作共享主线程隔离。
    func persistPositionForBackground() async {
        settleOfficialQuotaBilling(persistImmediately: true)
        await flushReadAloudProgress()
    }

    private func didStartReadAloudChapter(_ chapter: ReadAloudChapter) {
        guard let bookID = readAloudBookID, !bookID.isEmpty else { return }
        // 新一次起听 legitimizes：清内存墓碑；repo 墓碑由串行链 revive 清除。
        retiredResumeBookIDs.remove(bookID)
        // 首存快照当下同步捕获并入队，不等待 promote（P1）：
        // 迟到的 promote 完成后不得再从可变 Session 取值覆盖正确位置。
        recordResumeSnapshot(syncingReadingProgress: false, reviving: true)
        guard let context = readAloudContext,
              let handler = promoteToBookshelfHandler else { return }
        // 入书架任务按书跟踪：删除时 abandon 等待在途任务完成后再删，删除恒胜出。
        // 任务体内只写书架（固定 context），不碰听书进度。
        let flightID = UUID()
        let flightTask = Task { [weak self] in
            await handler(context, chapter)
            self?.forgetPromoteFlight(flightID, for: bookID)
        }
        inFlightPromoteTasks[bookID, default: []].append(PromoteFlight(id: flightID, task: flightTask))
    }

    private func forgetPromoteFlight(_ id: UUID, for bookID: String) {
        inFlightPromoteTasks[bookID]?.removeAll(where: { $0.id == id })
        if inFlightPromoteTasks[bookID]?.isEmpty == true {
            inFlightPromoteTasks.removeValue(forKey: bookID)
        }
    }

    private func noteCurrentCueChanged() {
        scheduleReadAloudProgressSave()
    }

    /// 删除书架书的前置隔离（P1-3）：取消 debounce、停播同书、
    /// 等待在途入书架任务完成、排空在途写入。
    /// 调用方随后执行仓储删除（含墓碑）；返回后该书迟到保存一律被丢弃，
    /// 且不会再有该书的书架写入发生（删除恒胜出，无检查—写入竞态）。
    func abandonResume(for bookID: String) async {
        let trimmed = bookID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        resumeSaveTask?.cancel()
        resumeSaveTask = nil
        lastReadAloudSaveEnqueuedUptime = nil
        lastReadAloudSaveSuccessUptime = nil
        pendingReadAloudSaveWindowStartUptime = nil
        retiredResumeBookIDs.insert(trimmed)
        if readAloudBookID == trimmed {
            haltPlayback(clearingContent: true)
            readAloudBookID = nil
            readAloudContext = nil
        }
        // 先等在途 promote（书架写入）完成，再排空听书写入链：
        // 任何顺序下删除事务都排在最后。
        let flights = inFlightPromoteTasks[trimmed] ?? []
        inFlightPromoteTasks[trimmed] = nil
        for flight in flights {
            await flight.task.value
        }
        await waitForResumeWrites()
    }

    // MARK: - Async Generation Guard (PR-A)

    /// 每次切音色 / 切 Provider / 切章节 / Seek / Stop / 重播都 +1。
    /// 异步合成返回时校验 generation + profileID，旧请求即使后返回也被丢弃。
    private var generation: UInt64 = 0
    private var synthesisTask: Task<Void, Never>?
    private var synthesisRequestID: UUID?
    private var chapterTransitionTask: Task<Void, Never>?
    /// 章节请求（首章加载 / 切章 / 跳章）的唯一在途状态：`id` 供异步回调校验，`isTransition`
    /// 区分是否为切章请求；不再另存 `chapterRequestID` 与 `isChapterTransitioning` 两份副本。
    private struct ChapterRequest {
        let id: UUID
        let isTransition: Bool
    }
    private var chapterRequest: ChapterRequest?
    private var chapterRequestID: UUID? { chapterRequest?.id }
    /// 下一章的预取：chapterTask 只负责拉取下一章正文（切章时不被音频预取阻塞），
    /// audioTask 在拿到正文后异步分析角色并预合成前几段音频。
    private var nextChapterPrefetch: (
        afterIndex: Int,
        chapterTask: Task<ReadAloudChapter?, Never>,
        audioTask: Task<Void, Never>?
    )?
    /// 暂停中切换音色后，旧音频已废弃，下次 resume 需重新合成而非恢复旧声音。
    private var needsResynthesisOnResume = false

    init(
        playbackController: (any AudioPlaybackControlling)? = nil,
        playbackOwnership: PlaybackOwnership? = nil,
        backgroundKeepAlive: BackgroundPlaybackKeepAlive = BackgroundPlaybackKeepAlive(),
        roleStore: SpeechRoleStore? = nil,
        officialGateway: OfficialReaderSpeechGateway = .shared,
        audioCache: TTSAudioCache = .shared,
        quotaStore: OfficialListeningQuotaStore? = nil,
        premiumGateProvider: @escaping @MainActor () -> PremiumGate? = { PremiumGate.current },
        uptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        wallClockProvider: @escaping () -> Date = { Date() },
        timerScheduler: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> ReadAloudTimerHandle = ReadAloudSessionStore.liveTimerScheduler,
        resumeSaveSleep: @escaping @Sendable (TimeInterval) async -> Void = ReadAloudSessionStore.liveResumeSaveSleep,
        directorFeatureFlagProvider: @escaping @Sendable () -> SpeechDirectorFeatureFlag.Configuration = {
            SpeechDirectorFeatureFlag.current()
        },
        providerFactory: ((TTSProviderProfile) -> any TTSProvider)? = nil,
        officialServiceConfiguredProvider: (@Sendable () -> Bool)? = nil,
        profilesProvider: @escaping @MainActor () -> [TTSProviderProfile] = { TTSProfileStore.shared.profiles },
        secureStore: any SecureCredentialStoring = KeychainCredentialStore.shared,
        consentStore: CloudTTSConsentStore = .shared
    ) {
        let resolvedOfficialConfigured: @Sendable () -> Bool = officialServiceConfiguredProvider ?? {
            (officialGateway !== OfficialReaderSpeechGateway.shared) || OfficialReaderSpeechWebsite.isConfigured()
        }
        self.officialGateway = officialGateway
        self.quotaStore = quotaStore ?? .shared
        self.premiumGateProvider = premiumGateProvider
        self.uptimeProvider = uptimeProvider
        self.wallClockProvider = wallClockProvider
        self.timerScheduler = timerScheduler
        self.resumeSaveSleep = resumeSaveSleep
        self.officialServiceConfiguredProvider = resolvedOfficialConfigured
        self.profilesProvider = profilesProvider
        self.secureStore = secureStore
        self.consentStore = consentStore
        let providerFactoryBox = ReadAloudTTSProviderFactoryBox(providerFactory)
        self.providerFactoryBox = providerFactoryBox
        self.coordinator = ReadAloudCoordinator(
            cache: audioCache,
            officialGateway: officialGateway,
            targetBufferDuration: 90,
            providerFactory: { profile in providerFactoryBox.makeProvider(for: profile) },
            officialServiceConfiguredProvider: resolvedOfficialConfigured
        )
        self.directorFeatureFlagProvider = directorFeatureFlagProvider
        self.roleStore = roleStore ?? .shared
        // 注入了播放控制器的（测试）用独立实例，避免并行用例互相让路。
        self.backgroundKeepAlive = backgroundKeepAlive
        self.playbackOwnership = playbackOwnership
            ?? (playbackController == nil ? .shared : PlaybackOwnership(notificationCenter: NotificationCenter()))
        self.playbackController = playbackController ?? AudioPlaybackController()
        let savedRate = UserDefaults.standard.float(forKey: StoreKey.playbackRate)
        self.playbackRate = savedRate > 0.1 ? savedRate : 1.0
        setupPlaybackControllerCallbacks()
        self.playbackOwnership.registerRemoteCommands(for: playbackClaim) { [weak self] command in
            self?.playbackController.onRemoteCommand?(command)
        }
        roleSubscription = self.roleStore.changes.sink { [weak self] bookID in
            self?.refreshRoles(for: bookID)
        }
        let claim = playbackClaim
        ownershipObserver = self.playbackOwnership.observeOtherClaims(excluding: { claim }) { [weak self] in
            self?.yieldToOtherPlayback()
        }
        backgroundResumeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.noteEnteredBackgroundForPlayback()
            }
            guard let self else { return }
            // 后台强制保存必须真落盘：申请后台时间并等待 flush 完成，
            // 避免系统在排队任务执行前挂起 App（P1）。
            // endBackgroundTask 统一经 finish 收口，expiration 与正常完成各调一次不重复（P2）。
            var bgTask: UIBackgroundTaskIdentifier = .invalid
            func finishBackgroundTask() {
                guard bgTask != .invalid else { return }
                let finished = bgTask
                bgTask = .invalid
                UIApplication.shared.endBackgroundTask(finished)
            }
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "mtsk.readaloud.flush") {
                finishBackgroundTask()
            }
            Task { @MainActor [weak self] in
                await self?.persistPositionForBackground()
                finishBackgroundTask()
            }
        }
        foregroundResumeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // 回到前台后进程不会被挂起，交还后台任务额度。
                self?.backgroundKeepAlive.end()
            }
        }
        willTerminateObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.persistPositionForBackground()
            }
        }
    }

    deinit {
        artworkTask?.cancel()
        if let ownershipObserver { NotificationCenter.default.removeObserver(ownershipObserver) }
        if let backgroundResumeObserver { NotificationCenter.default.removeObserver(backgroundResumeObserver) }
        if let foregroundResumeObserver { NotificationCenter.default.removeObserver(foregroundResumeObserver) }
        if let willTerminateObserver { NotificationCenter.default.removeObserver(willTerminateObserver) }
        backgroundKeepAlive.end()
    }

    /// 进后台时：正在合成/换章必须立刻保活（此时没有声音撑着）；
    /// 正在播放则只在段尾提前申请，避免把额度耗在长音频上。
    func noteEnteredBackgroundForPlayback() {
        refreshBackgroundGapSustain()
    }

    /// 后台保活决策（同文件私有协作者）：只判断「此刻该申请/保持后台任务，还是交还」，
    /// 不持有后台任务句柄；实际 begin/end 仍由 `BackgroundPlaybackKeepAlive` 执行。
    private enum BackgroundGapSustainPolicy {
        static let taskName = "mtsk.readaloud.gap"

        enum Decision: Equatable {
            case begin
            case end
        }

        /// 唯一判断入口：
        /// - 已不在后台：交还残留任务；
        /// - 段间合成/换章间隙（没有声音撑着）：立即申请，不把 `phase == .playing` 当唯一条件；
        /// - 出声中：只在段尾提前量内申请，其余时间交还，把后台额度留给真正的静音间隙；
        /// - 其余阶段（空闲/暂停/完结/失败）：交还。
        static func decision(
            isInBackground: Bool,
            phase: ReadAloudPhase,
            currentTime: TimeInterval,
            duration: TimeInterval,
            playbackRate: Float
        ) -> Decision {
            guard isInBackground else { return .end }
            switch phase {
            case .preparing, .transitioningChapter:
                return .begin
            case .playing:
                return BackgroundPlaybackKeepAlive.shouldSustainDuringPlayback(
                    currentTime: currentTime,
                    duration: duration,
                    playbackRate: playbackRate
                ) ? .begin : .end
            case .idle, .paused, .ended, .failed:
                return .end
            }
        }
    }

    private func refreshBackgroundGapSustain() {
        switch BackgroundGapSustainPolicy.decision(
            isInBackground: backgroundKeepAlive.isInBackground,
            phase: phase,
            currentTime: playbackController.currentTime,
            duration: playbackController.duration,
            playbackRate: playbackRate
        ) {
        case .begin:
            backgroundKeepAlive.beginIfNeeded(name: BackgroundGapSustainPolicy.taskName)
        case .end:
            backgroundKeepAlive.end()
        }
    }

    // MARK: - Playback Controller Callbacks

    private func setupPlaybackControllerCallbacks() {
        playbackController.onPlaybackFinished = { [weak self] in
            guard let self else { return }
            // 只有当前 generation 的完成回调才推进，避免旧音频结束时误跳下一段
            self.handleSegmentPlaybackFinished()
        }

        playbackController.onPlaybackStateChanged = { [weak self] isPlaying in
            guard let self else { return }
            self.isPlaying = isPlaying
            if isPlaying {
                self.startProgressTicker()
            } else {
                self.stopProgressTicker()
            }
            self.updateNowPlaying()
        }

        playbackController.onPlaybackError = { [weak self] error in
            guard let self else { return }
            self.failCurrentSpeech(error, profile: self.currentSpeechProfile, stage: "playback")
        }

        playbackController.onPlaybackPausedExternally = { [weak self] in
            guard let self else { return }
            // 缓冲/切章期间拔出耳机也必须留下暂停意图，不能在加载完成后自动外放。
            if self.isActivelyPlaying {
                self.pauseAfterLoad = true
                self.setPhase(.paused)
                self.stopProgressTicker()
                self.updateNowPlaying()
            }
        }

        playbackController.onPlaybackShouldResumeExternally = { [weak self] in
            guard let self else { return }
            // 中断结束允许恢复：只有 paused 才 resume，保持 phase 单一事实来源（审计 P1）
            // 期间有声书/视频接管了出声的，不再自己恢复。
            // 若声音已自行恢复（phase 已是 playing），只重新同步锁屏/控制中心状态。
            if self.phase == .paused, self.playbackOwnership.acceptsRemoteCommands(for: .readAloud) {
                self.resume()
            } else if self.phase == .playing {
                self.updateNowPlaying()
            }
        }

        playbackController.onSystemSpeechRange = { [weak self] absoluteRange in
            guard let self, self.phase == .playing else { return }
            self.handleSystemSpeechRange(absoluteRange)
        }

        playbackController.onRemoteCommand = { [weak self] cmd in
            guard let self else { return }
            // 锁屏/耳机按键只交给当前出声的播放器：有声书或视频在用时，暂停中的朗读不能被叫醒。
            guard self.playbackOwnership.acceptsRemoteCommands(for: .readAloud) else { return }
            // 与有声书一致留痕：控制中心按钮无反应时，诊断日志能区分
            // 是系统没把按键送到，还是送到了但被状态机当成无操作。
            self.logDiagnostic("remoteCommand.\(cmd)", detail: "phase=\(self.phase)")
            switch cmd {
            case .play: self.resume()
            case .pause: self.pause()
            case .togglePlayPause: self.togglePlayPause()
            case .next:
                if self.playbackOwnership.isCarPlayConnected { self.nextChapter() } else { self.nextSegment() }
            case .previous:
                if self.playbackOwnership.isCarPlayConnected { self.previousChapter() } else { self.previousSegment() }
            // 锁屏进度条已是章节轴：位置直接走章节时间（审计 P1，旧段内 seek 已删除）
            case .seek(let pos): self.seekToChapterTime(pos)
            }
        }

        playbackController.onQueuedSegmentAdvanced = { [weak self] segmentID, realDuration in
            guard let self else { return }
            self.handleQueuedSegmentAdvanced(segmentID: segmentID, duration: realDuration)
        }

        playbackController.onDiagnosticEvent = { [weak self] event, level in
            guard let self else { return }
            self.logDiagnostic(
                event,
                detail: "chapter=\(self.currentChapterIndex) seg=\(self.currentSegmentIndex)/\(self.segments.count)",
                level: level
            )
        }
    }

    private func logDiagnostic(_ event: String, detail: String, level: LogLevel = .info) {
        diagnosticLogger?.logRuntime("[readAloud.\(event)] \(detail)", category: "reader", level: level)
    }

    /// 仅用于诊断日志的阶段名：不输出 `.failed` 关联的错误文案，避免把任意文本写进日志。
    private func phaseLabel(_ phase: ReadAloudPhase) -> String {
        switch phase {
        case .idle: return "idle"
        case .preparing: return "preparing"
        case .playing: return "playing"
        case .paused: return "paused"
        case .transitioningChapter: return "transitioningChapter"
        case .failed: return "failed"
        case .ended: return "ended"
        }
    }

    // MARK: - Phase & Generation Helpers

    private func failCurrentSpeech(_ error: Error, profile: TTSProviderProfile?, stage: String) {
        let nsError = error as NSError
        let reason = (error as? TTSServiceError)?.diagnosticReason ?? "\(nsError.domain)(\(nsError.code))"
        let role = roleConfiguration.roles.first { $0.id == currentSegment?.roleID } ?? roleConfiguration.narrator
        let source = profile ?? role.profileID.flatMap { id in TTSProfileStore.shared.profiles.first { $0.id == id } }
        func field(_ value: String) -> String {
            if value.contains("://") { return "<URL>" }
            return String(value.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(48))
        }
        let service = source.map { "\($0.kind.rawValue)/\(field($0.name))" } ?? "unavailable"
        let configuredVoice = profile?.voice ?? (role.voice.isEmpty ? source?.voice : role.voice) ?? ""
        let voice = configuredVoice.isEmpty ? (source?.kind == .system ? "zh-CN" : "服务默认") : configuredVoice
        let offset = currentCue?.sourceUTF16Range.location ?? currentSegment?.sourceUTF16Range.location ?? 0
        diagnosticLogger?.logRuntime("[readAloud.failure] chapter=\(currentChapterIndex) offset=\(offset) stage=\(stage) service=\(service) voice=\(field(voice)) reason=\(reason) model=\(field(source?.model ?? ""))",
                                     category: "reader", level: .error)
        if segments.indices.contains(currentSegmentIndex) { segments[currentSegmentIndex].state = .failed(error.localizedDescription) }
        failureRecovery = .segment
        let isAccessRestriction: Bool
        if error is OfficialListeningQuotaExhaustedError {
            accessFailureCategoryOverride = .quotaExhausted
            isAccessRestriction = true
        } else if error is PremiumRequiredError {
            accessFailureCategoryOverride = .premiumRequired
            isAccessRestriction = true
        } else {
            accessFailureCategoryOverride = nil
            isAccessRestriction = false
        }
        setPhase(.failed(error.localizedDescription))
        stopProgressTicker()
        updateNowPlaying()
        if !isAccessRestriction, systemFallbackCueID == nil,
           voicesUsingFallbackOnFailure.contains(RoleVoice(roleID: role.id, profile: profile)) {
            retryFailedCueWithSystemVoice()
        }
    }

    private func setPhase(_ newPhase: ReadAloudPhase) {
        let oldPhase = self.phase
        let wasPlaying = (self.phase == .playing)
        if wasPlaying, newPhase == .paused, playbackController.hasSeekableAudio {
            currentTime = playbackController.currentTime
        }
        if wasPlaying && newPhase != .playing {
            settleOfficialQuotaBilling(persistImmediately: true)
            officialQuotaBilling.reset()
        }
        self.phase = newPhase
        if !newPhase.isFailed {
            accessFailureCategoryOverride = nil
        }
        if newPhase == .playing || newPhase == .preparing {
            self.miniPillActivationSequence = MiniPillActivationClock.next()
        }
        switch newPhase {
        case .playing:
            self.isPlaying = true
            self.errorMessage = nil
            playbackOwnership.claim(playbackClaim)
            if let statsBookID = resolvedStatsBookID {
                if statsSessionHandle != nil && statsSessionBookID != statsBookID {
                    endStatsSessionIfNeeded()
                }
                if statsSessionHandle == nil {
                    statsSessionBookID = statsBookID
                    statsSessionHandle = ReadingSessionTracker.shared.begin(
                        bookID: statsBookID, bookTitle: bookTitle, mediaType: .readAloud
                    )
                }
            }
            if isOfficialQuotaBilled {
                officialQuotaBilling.start(at: uptimeProvider())
            } else {
                officialQuotaBilling.reset()
            }
        case .failed(let message):
            self.isPlaying = false
            self.errorMessage = message
            endStatsSessionIfNeeded()
        case .idle, .ended:
            self.isPlaying = false
            playbackOwnership.release(playbackClaim)
            endStatsSessionIfNeeded()
        case .paused:
            self.isPlaying = false
            endStatsSessionIfNeeded()
        case .preparing, .transitioningChapter:
            break // 段间合成/跳章间隙保持原播放态，避免悬浮丸图标闪烁
        }
        if !newPhase.isFailed, newPhase != .preparing {
            // 保持 errorMessage 直到下一次播放/失败覆盖；idle/ended 时清理
            if newPhase == .idle || newPhase == .ended {
                self.errorMessage = nil
            }
        }
        refreshBackgroundGapSustain()
        if newPhase != oldPhase {
            logDiagnostic(
                "phaseChange",
                detail: "from=\(phaseLabel(oldPhase)) to=\(phaseLabel(newPhase)) gen=\(generation) chapter=\(currentChapterIndex) seg=\(currentSegmentIndex)/\(segments.count)"
            )
        }
    }

    private var resolvedStatsBookID: String? {
        if let bookID = readAloudBookID?.trimmingCharacters(in: .whitespacesAndNewlines), !bookID.isEmpty {
            return bookID
        }
        let trimmedTitle = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle.isEmpty ? nil : "readaloud-title::\(trimmedTitle)"
    }

    /// 阅读统计 PR2。
    private func endStatsSessionIfNeeded() {
        statsSessionBookID = nil
        guard let handle = statsSessionHandle else { return }
        statsSessionHandle = nil
        ReadingSessionTracker.shared.endImmediately(handle)
    }

    // MARK: - Official Quota Billing

    /// 官方模型听书计费节拍（同文件私有协作者）：只保存「上次结算起点」并给出有上限的增量，
    /// 是否计费、落盘与耗尽处理仍由会话按当前配置/权益决定。
    private struct OfficialQuotaBilling {
        /// 单次结算最多计入的秒数：停顿或漏 tick 后不补记大段时长（停顿不计费）。
        static let maximumSettlementInterval: TimeInterval = 5.0

        private var lastUptime: TimeInterval?

        var isRunning: Bool { lastUptime != nil }

        /// 进入计费态：已起算时保持原起点，不抹掉尚未结算的间隔。
        mutating func start(at uptime: TimeInterval) {
            guard lastUptime == nil else { return }
            lastUptime = uptime
        }

        /// 结算自起点以来的可计费增量并推进起点；尚未起算时返回 nil。
        mutating func settle(at uptime: TimeInterval) -> TimeInterval? {
            guard let last = lastUptime else { return nil }
            lastUptime = uptime
            return min(max(uptime - last, 0), Self.maximumSettlementInterval)
        }

        /// 离开计费态：清空起点。
        mutating func reset() {
            lastUptime = nil
        }
    }

    /// 当前朗读是否消耗官方每日试听额度：当前句用官方模型且权益非不限时长。
    private var isOfficialQuotaBilled: Bool {
        currentSpeechProfile.isOfficial
            && !SpeechAccessPolicy.hasUnlimitedOfficialListening(gate: premiumGateProvider())
    }

    /// 结算当前已累计的官方模型听书时长。返回 true 表示今日试听额度已耗尽。
    @discardableResult
    private func settleOfficialQuotaBilling(persistImmediately: Bool = false) -> Bool {
        guard officialQuotaBilling.isRunning else { return false }
        let nowUptime = uptimeProvider()
        guard isOfficialQuotaBilled else {
            officialQuotaBilling.reset()
            return false
        }
        guard let delta = officialQuotaBilling.settle(at: nowUptime) else { return false }
        return quotaStore.recordListening(seconds: delta, persistImmediately: persistImmediately)
    }

    /// 播放中 tick 检查：若官方模型今日 30 分钟试听耗尽，立即停播并提示。
    func tickOfficialQuotaIfNeeded() {
        guard phase == .playing else { return }
        guard isOfficialQuotaBilled else {
            officialQuotaBilling.reset()
            return
        }
        if !officialQuotaBilling.isRunning {
            officialQuotaBilling.start(at: uptimeProvider())
            if quotaStore.isExhausted() {
                handleOfficialQuotaExhausted()
            }
            return
        }
        if settleOfficialQuotaBilling(persistImmediately: false) {
            handleOfficialQuotaExhausted()
        }
    }

    private func handleOfficialQuotaExhausted() {
        officialQuotaBilling.reset()
        quotaStore.flush()
        playbackController.resetPlayback()
        invalidateInFlightWork()
        discardNextChapterPrefetch()
        let error = OfficialListeningQuotaExhaustedError(
            dailyLimitSeconds: quotaStore.dailyLimitSeconds,
            resetsAt: quotaStore.nextResetDate()
        )
        failCurrentSpeech(error, profile: currentSpeechProfile, stage: "quota")
    }

    /// 废弃所有进行中的异步工作（合成 + 预取），调用方须在修改播放状态前调用。
    /// 代际在主线程同步递增（全序），显式传给 coordinator；无论 reset 与新 loadAudio
    /// 的 Actor 执行顺序如何，新任务代际 >= 传入值永不被误杀（硬化 P0-2）。
    /// 章末前（剩 4 段、过半，或本章很短）就开始取下一章。
    /// 下一章正文拉取与音频预取拆分为两个 Task：自动切章只 await 正文拉取，绝不被音频预取阻塞。
    private func scheduleNextChapterPrefetchIfNeeded() {
        guard let source = chapterSource, !segments.isEmpty else { return }
        let remaining = segments.count - currentSegmentIndex - 1
        // 章末前就开始取下一章：后台换章要先拉正文再合成，播到一半才预取经常来不及。
        let nearChapterEnd = remaining <= 4
        let pastHalfway = currentSegmentIndex * 2 >= segments.count
        guard nearChapterEnd || pastHalfway || segments.count <= 3 else { return }
        let baseIndex = currentChapterIndex
        guard nextChapterPrefetch?.afterIndex != baseIndex else { return }
        let expectedBookID = readAloudBookID
        let gate = premiumGateProvider()
        let canPrefetchAudioForProfile: Bool
        switch SpeechAccessPolicy.decision(for: activeProfile, gate: gate, quota: quotaStore) {
        case .allowed:
            if activeProfile.isOfficial && !SpeechAccessPolicy.hasUnlimitedOfficialListening(gate: gate) {
                canPrefetchAudioForProfile = quotaStore.remainingSeconds() >= 180
            } else {
                canPrefetchAudioForProfile = true
            }
        case .requiresPremium, .officialQuotaExhausted:
            canPrefetchAudioForProfile = false
        }
        let prefetchAudio = TTSProfileStore.shared.enablePrefetch && canPrefetchAudioForProfile
        let profile = activeProfile
        let provider = activeProvider
        let config = roleConfiguration
        let officialCatalog = officialSpeechConfig
        let availableProfiles = profilesProvider()
        let allowsMultiRole = allowsMultipleRoles
        let directorFlag = directorFeatureFlagProvider()
        let expectedProfileID = profile.id
        let expectedVoice = profile.voice
        let chapterTask = Task<ReadAloudChapter?, Never> {
            try? await source.nextReadableChapter(after: baseIndex)
        }
        let audioTask = Task<Void, Never> { [weak self, coordinator] in
            guard let chapter = await chapterTask.value, !Task.isCancelled else { return }
            var chapterConfig = config
            let needsOfflineVoices = config.usesOfflineCasting(fallback: profile) && config.isAutomaticEnabled
            if needsOfflineVoices { _ = await SystemSpeechVoiceCatalog.load() }
            guard !Task.isCancelled else { return }
            let castingVoices = needsOfflineVoices
                ? SpeechCastingVoice.installed(narrator: config.narrator, profiles: availableProfiles, fallback: profile) : []
            chapterConfig.analyzeLocally(
                text: chapter.text,
                sourceID: chapter.sourceID,
                chapterID: chapter.chapterID,
                voices: castingVoices
            )
            if let officialCatalog { chapterConfig.assignOfficialVoices(officialCatalog, fallback: profile) }
            let upcoming = Self.playbackSegmentsWithDirectorContext(
                text: chapter.text,
                chapterID: chapter.chapterID,
                sourceID: chapter.sourceID,
                segmentChapterID: "\(chapter.index)",
                configuration: chapterConfig,
                profiles: availableProfiles,
                fallback: profile,
                allowsMultipleRoles: allowsMultiRole,
                directorFlag: directorFlag,
                capabilityResolver: { segProfile in
                    let sameService = segProfile == profile || (segProfile.isOfficial && profile.isOfficial)
                    return sameService ? provider.capabilities : providerFactory(segProfile).capabilities
                }
            )
            let upcomingHead = Array(upcoming.prefix(ReadAloudCoordinator.maximumPrefetchedSegments))
            let resolvedProfiles = Dictionary(uniqueKeysWithValues: upcomingHead.compactMap { segment in
                chapterConfig.profile(for: segment.roleID, profiles: availableProfiles, fallback: profile)
                    .map { (segment.id, $0) }
            })
            let prefetchContext: (generation: UInt64, providers: [String: any TTSProvider])? = await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.readAloudBookID == expectedBookID,
                      self.currentChapterIndex == baseIndex,
                      !self.isChapterTransitioning,
                      self.activeProfile.id == expectedProfileID,
                      self.activeProfile.voice == expectedVoice else {
                    return nil
                }
                let latestCatalog = self.officialSpeechConfig ?? officialCatalog
                var resolvedProviders: [String: any TTSProvider] = [:]
                var pinnedKeys: Set<String> = []
                for seg in upcomingHead {
                    if let segProfile = resolvedProfiles[seg.id], segProfile.kind != .system {
                        let sameService = segProfile == profile || (segProfile.isOfficial && profile.isOfficial)
                        let segProvider = sameService ? provider : self.providerFactory(segProfile)
                        resolvedProviders[seg.id] = segProvider
                        let cacheProfile = segProfile.isOfficial
                            ? (try? latestCatalog?.synthesisProfile(segProfile)) ?? segProfile
                            : segProfile
                        let plan = ReadAloudCoordinator.synthesisPlan(for: seg, profile: cacheProfile, provider: segProvider)
                        pinnedKeys.insert(plan.cacheKey)
                    }
                }
                self.nextChapterPinnedCacheKeys = pinnedKeys
                self.refreshPinnedCacheKeys()
                return (self.generation, resolvedProviders)
            }
            guard let prefetchContext, prefetchAudio, !Task.isCancelled else { return }
            await coordinator.schedulePrefetch(
                segments: upcomingHead,
                from: -1,
                profile: profile,
                provider: provider,
                sessionGeneration: prefetchContext.generation,
                resolvedProfiles: resolvedProfiles,
                resolvedProviders: prefetchContext.providers,
                onSegmentReady: { segmentID, cacheKey, fileURL, readyGeneration in
                    Task { @MainActor [weak self] in
                        self?.handlePrefetchedSegmentReady(
                            segmentID: segmentID,
                            cacheKey: cacheKey,
                            fileURL: fileURL,
                            expectedGeneration: readyGeneration,
                            expectedProfileID: expectedProfileID,
                            expectedVoice: expectedVoice
                        )
                    }
                }
            )
        }
        nextChapterPrefetch = (baseIndex, chapterTask, audioTask)
        logDiagnostic(
            "nextChapterPrefetchScheduled",
            detail: "remaining=\(remaining) prefetchAudio=\(prefetchAudio)"
        )
    }

    private func discardNextChapterPrefetch(refreshingPins: Bool = true) {
        if let prefetch = nextChapterPrefetch {
            logDiagnostic(
                "nextChapterPrefetchDiscarded",
                detail: "afterIndex=\(prefetch.afterIndex) pinnedKeys=\(nextChapterPinnedCacheKeys.count)"
            )
        }
        nextChapterPrefetch?.chapterTask.cancel()
        nextChapterPrefetch?.audioTask?.cancel()
        nextChapterPrefetch = nil
        nextChapterPinnedCacheKeys.removeAll()
        if refreshingPins {
            refreshPinnedCacheKeys()
        }
    }

    private nonisolated static func playbackSegmentsWithDirectorContext(
        text: String,
        chapterID: String,
        sourceID: String,
        segmentChapterID: String,
        configuration: SpeechRoleConfiguration,
        profiles: [TTSProviderProfile],
        fallback: TTSProviderProfile,
        allowsMultipleRoles: Bool,
        directorFlag: SpeechDirectorFeatureFlag.Configuration,
        capabilityResolver: (TTSProviderProfile) -> TTSProviderCapabilities
    ) -> [SpeechSegment] {
        let base = configuration.playbackSegments(
            text: text,
            chapterID: chapterID,
            sourceID: sourceID,
            segmentChapterID: segmentChapterID,
            profiles: profiles,
            fallback: fallback
        )
        let planned = SpeechSynthesisPlanner.planSegments(
            base,
            chapterText: text,
            roleConfiguration: configuration,
            profiles: profiles,
            fallback: fallback,
            allowsMultipleRoles: allowsMultipleRoles,
            featureFlag: directorFlag,
            capabilityResolver: capabilityResolver
        )
        let enriched = SpeechLocalContextBuilder.attachLocalContexts(
            to: planned,
            chapterText: text,
            roleConfiguration: configuration,
            allowsMultipleRoles: allowsMultipleRoles,
            featureFlag: directorFlag
        )
        let isMultiRole = allowsMultipleRoles && configuration.listeningMode != .single
        let shouldSanitizeBrackets = directorFlag.sanitizeMiMoAudioTagBrackets && (isMultiRole || directorFlag.allowSingleVoice)
        guard shouldSanitizeBrackets else { return enriched }
        return enriched.map { seg in
            var copy = seg
            copy.sanitizeAudioTagBrackets = true
            return copy
        }
    }

    private func expectedCacheKey(for segment: SpeechSegment) -> String? {
        guard let profile = roleProfile(for: segment), profile.kind != .system else { return nil }
        let cacheProfile = profile.isOfficial
            ? (try? officialSpeechConfig?.synthesisProfile(profile)) ?? profile
            : profile
        let sameService = profile == activeProfile || (profile.isOfficial && activeProfile.isOfficial)
        let segProvider = sameService ? activeProvider : providerFactory(profile)
        return ReadAloudCoordinator.synthesisPlan(for: segment, profile: cacheProfile, provider: segProvider).cacheKey
    }

    /// 发起异步音频工作时的会话身份快照：回到主线程后核对代际、配置与音色是否仍是同一会话。
    private struct AudioResultExpectation {
        let generation: UInt64
        let profileID: UUID
        let voice: String
    }

    /// 就绪音频被拒绝的原因（与既有 prefetchReadyDropped 诊断日志的 reason 一一对应）。
    private enum ReadyAudioRejection {
        case stale
        case keyMismatch
        case notPinned
    }

    /// 预取与队列共用的唯一有效性判断（代际 + 段标识 + 预期缓存键）。
    /// - 代际：`expectation` 非空时要求 generation / activeProfile.id / activeProfile.voice 都等于发起时快照；
    ///   传 nil 表示状态驱动的同步队列重建（代际失效由 `invalidateInFlightWork` 的取消与保留键清表/过滤保证）。
    /// - 段标识：`segment` 已由调用方给出时直接使用（队列遍历），否则按 `segmentID` 在当前章 `segments` 中查找。
    /// - 预期缓存键：命中当前章分段时要求 `cacheKey == expectedCacheKey(for:)`（按当前配置/音色现算）；
    ///   不在当前章时（下一章预取回调）只接受仍被 `nextChapterPinnedCacheKeys` 钉住的键。
    /// 返回 nil 表示通过；否则返回拒绝原因，由调用方决定日志与丢弃。
    private func readyAudioRejection(
        segmentID: String,
        segment: SpeechSegment? = nil,
        cacheKey: String,
        expectation: AudioResultExpectation? = nil
    ) -> ReadyAudioRejection? {
        if let expectation {
            guard generation == expectation.generation,
                  activeProfile.id == expectation.profileID,
                  activeProfile.voice == expectation.voice else { return .stale }
        }
        if let resolved = segment ?? segments.first(where: { $0.id == segmentID }) {
            guard expectedCacheKey(for: resolved) == cacheKey else { return .keyMismatch }
            return nil
        }
        guard nextChapterPinnedCacheKeys.contains(cacheKey) else { return .notPinned }
        return nil
    }

    private func cacheKeys(for range: Range<Int>) -> Set<String> {
        var keys: Set<String> = []
        for idx in range where segments.indices.contains(idx) {
            if let key = expectedCacheKey(for: segments[idx]) {
                keys.insert(key)
            }
        }
        return keys
    }

    private func invalidateInFlightWork(preservingKeys: Set<String> = []) {
        submittedSystemCueID = nil
        systemFallbackCueID = nil
        generation &+= 1
        synthesisTask?.cancel()
        synthesisTask = nil
        synthesisRequestID = nil
        let currentGeneration = generation
        Task { [coordinator, preservingKeys] in
            await coordinator.resetGeneration(to: currentGeneration, preservingKeys: preservingKeys)
        }
    }

    private func prepareForNewSession(voiceProfile: TTSProviderProfile? = nil, singleVoiceOnly: Bool = false) {
        if roleAccessSubscription == nil, let gate = premiumGateProvider() {
            roleAccessSubscription = gate.accessChanges(for: .multiRoleListening).sink { [weak self] allowed in
                guard let self, !allowed, let bookID = self.readAloudBookID,
                      self.roleConfiguration.listeningMode != .single else { return }
                self.refreshRoles(for: bookID)
            }
        }
        if customTTSAccessSubscription == nil, let gate = premiumGateProvider() {
            customTTSAccessSubscription = gate.accessChanges(for: .customThirdPartyTTS).sink { [weak self] allowed in
                guard let self, !allowed else { return }
                guard self.phase != .idle, self.phase != .ended,
                      self.currentSpeechProfile.accessTier == .customThirdParty else { return }
                self.playbackController.resetPlayback()
                self.invalidateInFlightWork()
                self.discardNextChapterPrefetch()
                self.failCurrentSpeech(
                    PremiumRequiredError(feature: .customThirdPartyTTS),
                    profile: self.currentSpeechProfile,
                    stage: "entitlement"
                )
            }
        }
        voicesUsingFallbackOnFailure.removeAll()
        chapterRequest = nil
        chapterLoadTask?.cancel()
        chapterLoadTask = nil
        chapterTransitionTask?.cancel()
        chapterTransitionTask = nil
        endStatsSessionIfNeeded()
        playbackController.resetPlayback()
        stopProgressTicker()
        invalidateInFlightWork()
        hasPendingTranscriptRoles = false
        readySegmentFiles.removeAll()
        discardNextChapterPrefetch()
        pauseAfterLoad = false
        deferredSystemSpeak = nil
        // resetPlayback can synchronously publish the old book's metadata.
        artworkTask?.cancel()
        artworkTask = nil

        if let profile = voiceProfile ?? (hasSessionVoiceOverride ? TTSProfileStore.shared.activeProfile : nil) {
            let effective = resolvedRuntimeProfile(profile)
            activeProfile = effective
            activeProvider = providerFactory(effective)
        } else if activeProfile.isOfficial && !officialServiceConfiguredProvider() {
            let effective = resolvedRuntimeProfile(activeProfile)
            activeProfile = effective
            activeProvider = providerFactory(effective)
        }
        hasSessionVoiceOverride = voiceProfile != nil
        self.singleVoiceOnly = singleVoiceOnly
    }

    /// 按 UTF-16 偏移定位 Segment（Reader 页位置与 Segment 同一坐标系）。
    func locateSegmentIndex(forUTF16Offset offset: Int) -> Int? {
        // 精确命中优先，其次归属到第一个起点 ≥ offset 的段
        if let exact = segments.firstIndex(where: { NSLocationInRange(offset, $0.sourceUTF16Range) }) {
            return exact
        }
        return segments.firstIndex(where: { $0.sourceUTF16Range.location >= offset })
    }

    // MARK: - Lyrics Cue Engine (PR-B)

    /// 将当前段各 Cue 的起止时间映射到音频时长上（云音频用真实时长，系统语音用估算时长）。
    /// 每个 Segment 边界重新校准，误差不跨段累积。
    private func assignCueTimings(totalDuration: TimeInterval) {
        guard currentSegmentIndex >= 0, currentSegmentIndex < segments.count else { return }
        var cues = segments[currentSegmentIndex].cues
        SpeechCueTiming.assignTimings(cues: &cues, totalDuration: max(totalDuration, 0.5))
        segments[currentSegmentIndex].cues = cues
    }

    /// 系统语音 delegate 位置（整章绝对 UTF-16）→ 当前 Cue，精确到句。
    func handleSystemSpeechRange(_ absoluteRange: NSRange) {
        guard currentSegmentIndex >= 0, currentSegmentIndex < segments.count else { return }
        systemSpeechRangeInUtterance = absoluteRange
        let cues = segments[currentSegmentIndex].cues
        guard !cues.isEmpty else { return }
        if let hit = cues.first(where: { NSLocationInRange(absoluteRange.location, $0.sourceUTF16Range) }) {
            if currentCue?.id != hit.id {
                currentCue = hit
                checkSleepEndOfCurrentCue()
                noteCurrentCueChanged()
            }
        }
    }

    /// “播完当前句”定时：锚定 Cue 一旦离开即停（审计 P1，真句级而非段级）。
    private func checkSleepEndOfCurrentCue() {
        guard sleepTimerPolicy.stopsOnCueChange(to: currentCue?.id) else { return }
        sleepStopCueID = nil
        stop()
    }

    /// 按段内播放时间找到对应 Cue（云音频 ticker 与 ±15s 映射用）。
    func cueForPlaybackTime(_ time: TimeInterval) -> SpeechCue? {
        guard currentSegmentIndex >= 0, currentSegmentIndex < segments.count else { return nil }
        let cues = segments[currentSegmentIndex].cues
        guard !cues.isEmpty else { return nil }
        for cue in cues {
            guard let start = cue.startTime, let end = cue.endTime else { return nil }
            if time >= start && time < end {
                return cue
            }
        }
        guard let last = cues.last, let lastEnd = last.endTime else { return nil }
        return time >= lastEnd ? last : cues.first
    }

    private func refreshCueFromTicker() {
        // 系统语音由 delegate 精确驱动，ticker 只负责云音频的时间映射与延迟跳转消费
        guard phase == .playing, currentSpeechProfile.kind != .system else { return }
        if let pending = pendingCueSeekID,
           let cue = segments[currentSegmentIndex].cues.first(where: { $0.id == pending }),
           let start = cue.startTime, totalDuration > 0 {
            pendingCueSeekID = nil
            playbackController.seek(to: start)
            self.currentTime = start
            self.currentCue = cue
            noteCurrentCueChanged()
            return
        }
        if totalDuration > 0, let cue = cueForPlaybackTime(currentTime), cue.id != currentCue?.id {
            currentCue = cue
            checkSleepEndOfCurrentCue()
            guard phase == .playing else { return }
            if hasPendingTranscriptRoles, applyPendingTranscriptRoles(at: cue, autoPlay: true) {
                return
            }
            noteCurrentCueChanged()
        }
    }

    /// 测试用：同步执行一次播放进度 tick，便于确定性验证 Cue 推进、倍速跟读与待生效角色切换。
    func debugProcessProgressTick() {
        currentTime = playbackController.currentTime
        if playbackController.duration > 0 {
            totalDuration = playbackController.duration
        }
        tickOfficialQuotaIfNeeded()
        guard phase == .playing else { return }
        refreshCueFromTicker()
        refreshBackgroundGapSustain()
        updateNowPlaying()
    }

#if DEBUG
    // MARK: - 测试观测点（仅 Debug 编译，不参与生产逻辑）

    /// 测试用只读观测：当前内存中就绪音频的段标识集合（不暴露缓存键与文件路径）。
    func debugReadySegmentIDs() -> Set<String> {
        Set(readySegmentFiles.keys)
    }

    /// 测试用：当前在途合成任务的完成句柄（会话层任务在主线程隔离域内创建，
    /// 等待其完成即保证迟到结果的处理已全部执行完），无需反射私有存储。
    func debugCurrentSynthesisTask() -> Task<Void, Never>? {
        synthesisTask
    }

    /// 测试用：当前协调器在途预取任务的完成句柄快照（经 actor 隔离访问）。
    func debugPrefetchCompletionHandles() async -> [ReadAloudCoordinator.DebugPrefetchCompletionHandle] {
        await coordinator.debugPrefetchCompletionHandles()
    }
#endif

    /// 点歌词跳句（PR-C 点句播放的基础 API）。
    /// 系统语音：从该句起重讲（同步完成）；云音频：同段有音频直接 seek，否则延迟到就绪后。
    /// 保持调用前的 play/pause 意图（审计 P1：统一语义）。
    func seekToCue(_ cue: SpeechCue) {
        guard let segIndex = segments.firstIndex(where: {
            NSLocationInRange(cue.sourceUTF16Range.location, $0.sourceUTF16Range)
        }) else { return }

        let shouldPlay = (phase == .playing)
        if applyPendingTranscriptRoles(at: cue, autoPlay: shouldPlay) { return }

        if systemFallbackCueID == cue.id || roleProfile(for: segments[segIndex])?.kind == .system {
            playSystemCue(cue, segmentIndex: segIndex, autoPlay: shouldPlay)
            return
        }

        // 云音频直 seek 的前提：确有可 seek 的音频（审计 P1）。
        // preparing 时 audioPlayer 为 nil，此时 supportsTimeSeek 仍为 true 是误导，
        // 必须走 pending 等音频就绪后消费，否则 seek 会静默丢失。
        if segIndex == currentSegmentIndex,
           playbackController.supportsTimeSeek,
           playbackController.hasSeekableAudio,
           totalDuration > 0,
           segments[segIndex].cues.contains(where: { $0.id == cue.id }) {
            pendingCueSeekID = nil
            let target = cue.startTime ?? 0
            playbackController.seek(to: target)
            self.currentTime = target
            self.currentCue = cue
            noteCurrentCueChanged()
            // 云音频暂停 seek：保持暂停（审计 P1）
            if shouldPlay, !playbackController.isPlaying {
                playbackController.resume()
            }
            refreshBackgroundGapSustain()
            updateNowPlaying()
            return
        }
        pendingCueSeekID = cue.id
        if segIndex != currentSegmentIndex {
            moveToSegment(index: segIndex)
        } else if phase != .preparing && phase != .playing {
            retryCurrentSegment()
        }
        // 同段 preparing/playing：in-flight success 或 ticker 会消费 pending
    }

    /// 系统语音从指定 Cue 起重讲（AVSpeech 不支持时间 seek，按文本重讲是标准做法）。
    /// `autoPlay = false` 时只备好待播句、不发声，resume 时才真正 speak——
    /// speak-then-pause 与 AVSpeech 入列存在竞态，直接延迟是最 airtight 的做法。
    private func playSystemCue(_ cue: SpeechCue, segmentIndex: Int, autoPlay: Bool = true, useSystemDefault: Bool = false) {
        guard segmentIndex >= 0, segmentIndex < segments.count else { return }
        let segment = segments[segmentIndex]
        guard segment.cues.contains(where: { $0.id == cue.id }) else { return }
        let useFallback = useSystemDefault || systemFallbackCueID == cue.id

        pauseAfterLoad = false
        deferredSystemSpeak = nil
        playbackController.resetPlayback()
        invalidateInFlightWork()
        systemFallbackCueID = useFallback ? cue.id : nil
        pendingCueSeekID = nil
        needsResynthesisOnResume = false
        currentSegmentIndex = segmentIndex
        errorMessage = nil
        systemSpeechRangeInUtterance = nil
        currentCue = cue

        if !autoPlay {
            // 暂停意图：备好位置但不发声（无音频在播，无需 ticker）
            deferredSystemSpeak = (cue, segmentIndex)
            setPhase(.paused)
            stopProgressTicker()
            updateNowPlaying()
            return
        }

        guard let profile = useFallback ? .defaultSystem : roleProfile(for: segment) else {
            failCurrentSpeech(TTSServiceError.unconfigured("角色的语音配置已删除或停用，请重新配置。"), profile: nil, stage: "configuration")
            return
        }
        do {
            try speak(cue, voice: profile.voice, speed: profile.synthesisOptions.speed, pitch: profile.synthesisOptions.pitch ?? 1.0)
        } catch {
            failCurrentSpeech(error, profile: profile, stage: useFallback ? "systemFallback" : "playback")
        }
    }

    private func speak(_ cue: SpeechCue, voice: String, speed: Double, pitch: Double) throws {
        currentCue = cue
        systemSpeechRangeInUtterance = nil
        submittedSystemCueID = cue.id
        try playbackController.play(source: .system(text: SpeechTextSegmenter.synthesisText(cue.text), voiceIdentifier: voice.isEmpty ? "zh-CN" : voice,
                                                   speed: speed, pitch: pitch),
                                    rate: playbackRate, systemBaseOffset: cue.sourceUTF16Range.location)
        segments[currentSegmentIndex].state = .playing
        setPhase(.playing)
        startProgressTicker()
        updateNowPlaying()
        noteCurrentCueChanged()
    }

    /// 章节级 ±15s（硬化-3）：沿章节时间轴定位，可跨 Segment。
    /// 同段云音频走真时间 seek；其余走 Cue 跳转（系统重讲 / 云 pending）。
    func seek(by seconds: TimeInterval) {
        guard !segments.isEmpty,
              phase == .playing || phase == .paused else { return }
        seekToChapterTime(chapterTimePosition + seconds)
    }

    /// 跳到章节时间轴上的绝对秒位置（锁屏/线控/App 内共用同一模型）。
    func seekToChapterTime(_ chapterTime: TimeInterval) {
        guard !segments.isEmpty,
              phase == .playing || phase == .paused else { return }
        let total = max(chapterTotalDuration, 0.5)
        let target = min(max(chapterTime, 0), total)
        guard let dest = locateCue(atChapterTime: target) else { return }

        // 同段云音频且有真实音频：真时间精确定位
        if dest.segmentIndex == currentSegmentIndex,
           currentSpeechProfile.kind != .system,
           playbackController.hasSeekableAudio,
           totalDuration > 0 {
            let starts = chapterTimelineStarts()
            let segTime = max(target - starts[currentSegmentIndex], 0)
            let clamped = min(segTime, totalDuration)
            playbackController.seek(to: clamped)
            self.currentTime = clamped
            if let cue = cueForPlaybackTime(clamped) {
                currentCue = cue
                noteCurrentCueChanged()
            }
            refreshBackgroundGapSustain()
            updateNowPlaying()
            return
        }
        // 同一句内小幅移动无体感时按方向推一句（仅同段）
        if dest.segmentIndex == currentSegmentIndex,
           let current = currentCue,
           dest.cue.id == current.id {
            let cues = segments[currentSegmentIndex].cues
            if let idx = cues.firstIndex(where: { $0.id == current.id }) {
                let forward = target >= chapterTimePosition
                if forward, idx + 1 < cues.count {
                    seekToCue(cues[idx + 1])
                    return
                } else if !forward, idx > 0 {
                    seekToCue(cues[idx - 1])
                    return
                }
            }
            return
        }
        seekToCue(dest.cue)
    }

    /// 按权重估算把章节时刻映射到 (段, 句)（未来段尚无真实时长时用）。
    private func locateCue(atChapterTime time: TimeInterval) -> (segmentIndex: Int, cue: SpeechCue)? {
        let starts = chapterTimelineStarts()
        guard !segments.isEmpty else { return nil }
        var segIndex = currentSegmentIndex
        for (idx, start) in starts.enumerated() {
            let end = (idx + 1 < starts.count) ? starts[idx + 1] : start + effectiveSegmentDuration(at: idx)
            if time >= start && time < end {
                segIndex = idx
                break
            }
            if time >= end {
                segIndex = idx
            }
        }
        segIndex = min(max(segIndex, 0), segments.count - 1)
        let cues = segments[segIndex].cues
        guard !cues.isEmpty else { return nil }
        let segStart = starts[segIndex]
        let segDuration = max(effectiveSegmentDuration(at: segIndex), 0.5)
        let offset = min(max(time - segStart, 0), segDuration)
        // 已分配真实 timings 的段直接用；否则按权重估算
        if cues.first?.startTime != nil {
            for cue in cues {
                guard let start = cue.startTime, let end = cue.endTime else { continue }
                if offset >= start && offset < end {
                    return (segIndex, cue)
                }
            }
            return (segIndex, cues.last!)
        }
        let weights = cues.map { max(SpeechCueTiming.cueWeight($0.text), 0.5) }
        let totalWeight = max(weights.reduce(0, +), 0.01)
        var cursor: TimeInterval = 0
        for (idx, cue) in cues.enumerated() {
            cursor += segDuration * weights[idx] / totalWeight
            if offset < cursor || idx == cues.count - 1 {
                return (segIndex, cue)
            }
        }
        return (segIndex, cues.last!)
    }

    // MARK: - Profile Management

    func switchProfile(
        _ profile: TTSProviderProfile,
        forceReconfigure: Bool = false,
        availableProfiles: [TTSProviderProfile]? = nil
    ) {
        hasSessionVoiceOverride = false
        let profile = resolvedRuntimeProfile(profile, availableProfiles: availableProfiles)
        // 配置版本判定（审计 hardening-4）：id/voice 相同只代表“画像”相同，
        // endpoint/model/Key 等变化肉眼不可见——设置页保存一律 force，
        // 强制走完整切换（generation+1、清时长、保 Cue、重播）。
        guard forceReconfigure || profile != activeProfile else {
            // 同一 profile 去重，但仍同步 provider（覆盖初始化时的默认构造）
            self.activeProfile = profile
            self.activeProvider = providerFactory(profile)
            logDiagnostic(
                "profileSwitch",
                detail: "forced=\(forceReconfigure) sameProfile=true kind=\(profile.kind.rawValue) phase=\(phaseLabel(phase)) seg=\(currentSegmentIndex) hasContent=\(!segments.isEmpty)"
            )
            return
        }
        let hadContent = !segments.isEmpty
        logDiagnostic(
            "profileSwitch",
            detail: "forced=\(forceReconfigure) sameProfile=false kind=\(profile.kind.rawValue) phase=\(phaseLabel(phase)) seg=\(currentSegmentIndex) hasContent=\(hadContent)"
        )
        // 播放中或合成等待中切音色：保持播放意图，用新音色重播当前段
        let shouldResumePlaying = (phase == .playing || phase == .preparing)
        // 无论播放/暂停都废弃旧音频与旧合成任务（修复暂停切音色恢复旧声音）
        playbackController.resetPlayback()
        invalidateInFlightWork()
        discardNextChapterPrefetch(refreshingPins: false)
        needsResynthesisOnResume = false
        pauseAfterLoad = false
        deferredSystemSpeak = nil
        // 新 Provider 音频长度可能完全不同：旧真实时长与旧 Cue timings 一并失效
        resolvedSegmentDurations.removeAll()
        readySegmentFiles.removeAll()
        let offset = currentCue?.sourceUTF16Range.location ?? currentSegment?.sourceUTF16Range.location
        self.activeProfile = profile
        self.activeProvider = providerFactory(profile)
        voicesUsingFallbackOnFailure.removeAll()
        if hadContent, let offset {
            if !allowsMultipleRoles {
                roleConfiguration = roleConfiguration.singleVoicePlayback
            }
            // System groups retain their UI cues; file-based models have one queue item per sentence.
            // A change of service can therefore change segment IDs. The text offset stays stable.
            segments = Self.playbackSegmentsWithDirectorContext(
                text: currentChapterText,
                chapterID: currentChapterID,
                sourceID: currentChapterSourceID,
                segmentChapterID: String(currentChapterIndex),
                configuration: roleConfiguration,
                profiles: availableProfiles ?? profilesProvider(),
                fallback: profile,
                allowsMultipleRoles: allowsMultipleRoles,
                directorFlag: directorFeatureFlagProvider(),
                capabilityResolver: { segProfile in
                    let sameService = segProfile == profile || (segProfile.isOfficial && profile.isOfficial)
                    return sameService ? self.activeProvider.capabilities : self.providerFactory(segProfile).capabilities
                }
            )
            if let index = locateSegmentIndex(forUTF16Offset: offset) {
                currentSegmentIndex = index
                currentCue = segments[index].cues.first { NSLocationInRange(offset, $0.sourceUTF16Range) } ?? segments[index].cues.first
            }
        }
        refreshPinnedCacheKeys()
        guard hadContent else { return }
        if shouldResumePlaying {
            // 保留当前 Cue 位置，新音色合成后自动 seek 到该句（审计 P1：切音色不丢位置）
            if let cue = currentCue {
                pendingCueSeekID = cue.id
            }
            playCurrentSegment()
        } else if phase == .paused {
            // 保持暂停态与当前位置：云音频下次 resume 重合成并回到该句，
            // 系统语音 resume 时直接从该句 speak（pending 由 success/重试消费）
            if let cue = currentCue {
                pendingCueSeekID = cue.id
            }
            needsResynthesisOnResume = true
            setPhase(.paused)
        } else if (phase.isFailed || phase == .ended) && hadContent {
            // 失败/完结态切音色即隐式重试，走统一恢复（审计：章节失败重取章节）
            retryLastFailure()
        }
    }

    // MARK: - Playback Lifecycle

    func start(
        bookTitle: String,
        author: String = "",
        coverURL: String = "",
        coverImage: UIImage? = nil,
        coverSourceID: String? = nil,
        coverLocalPath: String? = nil,
        chapterIndex: Int,
        chapterTitle: String,
        chapterText: String,
        startParagraphIndex: Int = 0,
        startCharacterOffset: Int? = nil
    ) {
        prepareForNewSession()
        readAloudBookID = nil
        readAloudContext = nil
        self.bookTitle = bookTitle
        self.author = author
        self.coverURL = coverURL
        self.coverImage = coverImage
        self.coverSourceID = coverSourceID
        self.coverLocalPath = coverLocalPath
        self.chapterSource = nil
        self.failureRecovery = .segment
        chapterLoadTask?.cancel()
        chapterLoadTask = nil
        // 旧直起路径无 bookID：保留内存播放，不做续播持久化（新入口一律走 startFromSource）。
        beginChapter(
            index: chapterIndex,
            title: chapterTitle,
            text: chapterText,
            startParagraphIndex: startParagraphIndex,
            startUTF16Offset: startCharacterOffset,
            isNewBook: true
        )
    }

    /// 全局听书入口（PR-D）：Reader 只负责用当前 visible 章节启动，
    /// 之后 Session 自己通过 source 取章节，不再持有 ReaderViewModel。
    /// - Parameters:
    ///   - initialText: 起始章节正文（Reader 传入当前 displayed 文本，保留繁简转换等展示态）；
    ///     为空时自动经 source 加载。
    func startFromSource(
        context: ReadAloudBookContext,
        source: any ReadAloudChapterSource,
        startChapterIndex: Int,
        initialTitle: String? = nil,
        initialText: String? = nil,
        startUTF16Offset: Int? = nil,
        resumeAnchor: String? = nil,
        resumeAnchorPrefix: String? = nil,
        resumeChapterLength: Int? = nil,
        voiceProfile: TTSProviderProfile? = nil,
        singleVoiceOnly: Bool = false
    ) {
        // speech-resume P2：跨书切换先把旧书最终位置快照入队（播放中 A 直接切 B 不丢 A）。
        // 快照必须在下面改写 bookID/内容之前同步捕获。
        if let oldBookID = readAloudBookID,
           oldBookID != context.bookID,
           !segments.isEmpty {
            recordResumeSnapshot(syncingReadingProgress: false)
        }
        prepareForNewSession(voiceProfile: voiceProfile, singleVoiceOnly: singleVoiceOnly)
        self.bookTitle = context.bookTitle
        self.author = context.author
        self.coverURL = context.coverURL
        self.coverSourceID = context.coverSourceID
        self.coverLocalPath = context.coverLocalPath
        self.coverImage = nil
        self.chapterSource = source
        self.errorMessage = nil
        self.failureRecovery = .segment
        self.readAloudBookID = context.bookID
        self.readAloudContext = context
        // 首章待恢复 offset：异步加载失败重试时继续传递，不丢继续听位置（P2）。
        self.initialResumeOffset = startUTF16Offset
        self.initialResumeAnchor = resumeAnchor
        self.initialResumeAnchorPrefix = resumeAnchorPrefix
        self.initialResumeChapterLength = resumeChapterLength
        chapterLoadTask?.cancel()
        chapterLoadTask = nil

        if let initialText, !initialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let identity = (source as? RepositoryReadAloudChapterSource)?.chapters
                .first(where: { $0.index == startChapterIndex })
            beginChapter(
                index: startChapterIndex,
                title: initialTitle ?? "第 \(startChapterIndex + 1) 章",
                text: initialText,
                startParagraphIndex: 0,
                startUTF16Offset: startUTF16Offset,
                resumeAnchor: resumeAnchor,
                resumeAnchorPrefix: resumeAnchorPrefix,
                resumeChapterLength: resumeChapterLength,
                isNewBook: true,
                sourceID: identity?.sourceID ?? "",
                chapterID: identity?.chapterID ?? "",
                chapterURL: identity?.chapterURL ?? ""
            )
            return
        }

        // 起始正文缺失：经 source 异步加载，先呈 preparing。
        // 先复位旧书内容（审计）：否则加载失败时重试可能播出上一本书。
        invalidateInFlightWork()
        chapterLoadTask?.cancel()
        chapterLoadTask = nil
        needsResynthesisOnResume = false
        pendingCueSeekID = nil
        currentCue = nil
        resetContentState()
        currentChapterIndex = startChapterIndex
        loadInitialChapterFromSource(
            index: startChapterIndex, startUTF16Offset: startUTF16Offset,
            resumeAnchor: resumeAnchor, resumeAnchorPrefix: resumeAnchorPrefix, resumeChapterLength: resumeChapterLength
        )
    }

    /// 章节装配统一入口：切分 + 定位 + 起播。
    private func beginChapter(
        index: Int,
        title: String,
        text: String,
        startParagraphIndex: Int = 0,
        startUTF16Offset: Int? = nil,
        resumeAnchor: String? = nil,
        resumeAnchorPrefix: String? = nil,
        resumeChapterLength: Int? = nil,
        isNewBook: Bool = false,
        sourceID: String = "",
        chapterID: String = "",
        chapterURL: String = "",
        autoPlay: Bool = true,
        reloadingRoles: Bool = false,
        preservingPrefetchKeys: Set<String> = []
    ) {
        if !reloadingRoles { discardNextChapterPrefetch(refreshingPins: false) }
        self.currentChapterIndex = index
        self.currentChapterTitle = title
        self.currentChapterSourceID = sourceID
        self.currentChapterID = chapterID
        self.currentChapterURL = chapterURL
        self.errorMessage = nil
        self.chapterUTF16Length = (text as NSString).length
        self.systemSpeechRangeInUtterance = nil

        // 新章节开始：废弃上一章的一切异步工作（自动切章可保留预取的下一章音频）
        invalidateInFlightWork(preservingKeys: preservingPrefetchKeys)
        needsResynthesisOnResume = false
        hasPendingTranscriptRoles = false
        pendingCueSeekID = nil
        pauseAfterLoad = !autoPlay
        deferredSystemSpeak = nil
        currentCue = nil
        // 真实段时长按章节隔离：旧章节的 resolved 不得污染新章节时间轴；
        // 仅保留本次自动翻章显式透传的下一章预取文件句柄，便于新章起播即刻入队。
        resolvedSegmentDurations.removeAll()
        if preservingPrefetchKeys.isEmpty {
            readySegmentFiles.removeAll()
        } else {
            readySegmentFiles = readySegmentFiles.filter { preservingPrefetchKeys.contains($0.value.cacheKey) }
        }

        currentChapterText = text
        if !reloadingRoles { currentChapterDigest = SpeechRoleConfiguration.chapterDigest(text) }
        let availableProfiles = profilesProvider()
        if let bookID = readAloudBookID {
            let saved = roleStore.configuration(for: bookID)
            if !allowsMultipleRoles {
                roleConfiguration = saved.singleVoicePlayback
            } else if !reloadingRoles, saved.isAutomaticEnabled, saved.usesOfflineCasting(fallback: activeProfile),
               SystemSpeechVoiceCatalog.current == nil, text.rangeOfCharacter(from: CharacterSet(charactersIn: "“「『\"")) != nil {
                let waitingGeneration = generation
                setPhase(.preparing)
                chapterLoadTask = Task { [weak self] in
                    _ = await SystemSpeechVoiceCatalog.load()
                    guard let self, !Task.isCancelled, self.generation == waitingGeneration else { return }
                    self.chapterLoadTask = nil
                    self.beginChapter(index: index, title: title, text: text, startParagraphIndex: startParagraphIndex,
                        startUTF16Offset: startUTF16Offset, resumeAnchor: resumeAnchor, resumeAnchorPrefix: resumeAnchorPrefix,
                        resumeChapterLength: resumeChapterLength, isNewBook: isNewBook, sourceID: sourceID,
                        chapterID: chapterID, chapterURL: chapterURL, autoPlay: !self.pauseAfterLoad)
                }
                return
            } else {
                roleConfiguration = reloadingRoles
                    ? saved
                    : roleStore.prepare(bookID: bookID, text: text, sourceID: sourceID, chapterID: chapterID,
                        profiles: availableProfiles, fallback: activeProfile)
            }
        } else {
            roleConfiguration = SpeechRoleConfiguration()
        }
        let newSegments = Self.playbackSegmentsWithDirectorContext(
            text: text,
            chapterID: chapterID,
            sourceID: sourceID,
            segmentChapterID: "\(index)",
            configuration: roleConfiguration,
            profiles: availableProfiles,
            fallback: activeProfile,
            allowsMultipleRoles: allowsMultipleRoles,
            directorFlag: directorFeatureFlagProvider(),
            capabilityResolver: { segProfile in
                let sameService = segProfile == self.activeProfile || (segProfile.isOfficial && self.activeProfile.isOfficial)
                return sameService ? self.activeProvider.capabilities : self.providerFactory(segProfile).capabilities
            }
        )

        guard !newSegments.isEmpty else {
            failureRecovery = .segment
            setPhase(.failed("本章暂无可朗读的正文内容"))
            return
        }

        self.segments = newSegments
        refreshPinnedCacheKeys()
        // 偏移处的文字与保存时的锚点对不上（期间改了繁简/过滤规则或正文变了）→ 按锚点在新文本里重新定位。
        var resumeIsPrecise = true
        let startUTF16Offset: Int? = startUTF16Offset.map { stored in
            let resolution = ReadAloudAnchor.locate(
                offset: stored, anchor: resumeAnchor, prefix: resumeAnchorPrefix,
                savedLength: resumeChapterLength, in: text
            )
            if resolution.confidence != .exact {
                resumeLogger.info("resume anchor stored=\(stored, privacy: .public) resolved=\(resolution.offset, privacy: .public) confidence=\(resolution.confidence.rawValue, privacy: .public)")
            }
            // 低可信度（只靠放宽前缀或百分比估算）：只定位到所在段，不再精确跳到句内某个 Cue，
            // 宁可从段首多重读一点，也不假装精确。
            resumeIsPrecise = resolution.confidence == .exact || resolution.confidence == .relocated
            return resolution.offset
        }
        // 新章装配成功即恢复位置有效性（stop 后的残留快照不得再生成）。
        self.resumePositionValid = true
        if let offset = startUTF16Offset, offset > 0 {
            // startUTF16Offset 为 UTF-16 偏移（Reader 页位置），与 sourceUTF16Range 同坐标系
            if let matchedIndex = locateSegmentIndex(forUTF16Offset: offset) {
                self.currentSegmentIndex = matchedIndex
                // 精确定位到段内 Cue（审计 P1：从阅读位置开始，不从段首重念几十字）
                let cues = newSegments[matchedIndex].cues
                if resumeIsPrecise,
                   let cue = cues.first(where: { NSLocationInRange(offset, $0.sourceUTF16Range) })
                    ?? cues.first(where: { $0.sourceUTF16Range.location >= offset }) {
                    self.pendingCueSeekID = cue.id
                }
            } else {
                self.currentSegmentIndex = min(max(startParagraphIndex, 0), newSegments.count - 1)
            }
        } else {
            self.currentSegmentIndex = min(max(startParagraphIndex, 0), newSegments.count - 1)
        }
        self.isMiniPillVisible = true
        logDiagnostic(
            "beginChapter",
            detail: "chapter=\(index) segments=\(newSegments.count) mode=\(roleConfiguration.listeningMode?.rawValue ?? "default") service=\(activeProfile.kind.rawValue) official=\(activeProfile.isOfficial)"
        )

        playCurrentSegment()

        // speech-resume：新章起播即提升书架身份 + 预约首次落盘。
        // 身份来自 loaded/descriptor，不取 Reader 当前位置，避免污染阅读进度。
        if readAloudBookID != nil, !reloadingRoles {
            let started = ReadAloudChapter(
                index: index,
                title: title,
                text: text,
                sourceID: sourceID,
                chapterID: chapterID,
                chapterURL: chapterURL
            )
            didStartReadAloudChapter(started)
        }
    }

    func resume() {
        logDiagnostic(
            "resume",
            detail: "phase=\(phaseLabel(phase)) seg=\(currentSegmentIndex) offset=\(currentCue?.sourceUTF16Range.location ?? 0)"
        )
        guard phase != .playing else {
            // 已在播时收到锁屏/控制中心 Play，说明系统那边可能还停在暂停态：
            // 重新发布 Now Playing 自愈，而不是直接返回让按钮成为死键。
            updateNowPlaying()
            return
        }
        pauseAfterLoad = false
        // 加载尚未结束时只更新意图，完成回调负责真正起播。
        if chapterLoadTask != nil || isChapterTransitioning || synthesisTask != nil {
            setPhase(isChapterTransitioning ? .transitioningChapter : .preparing)
            return
        }
        // 失败优先于一切（含 segments 为空的首章失败）：锁屏 Play 也能重试（审计 hardening-4 P1）
        if phase.isFailed {
            needsResynthesisOnResume = false
            retryLastFailure()
            return
        }
        guard !segments.isEmpty else { return }
        // 暂停意图下的待播句：直接 speak（位置与音色均为最新，审计 B3）
        if currentSpeechProfile.kind == .system, let deferred = deferredSystemSpeak {
            if applyPendingTranscriptRoles(at: deferred.cue, autoPlay: true) { return }
            deferredSystemSpeak = nil
            needsResynthesisOnResume = false
            playSystemCue(deferred.cue, segmentIndex: deferred.segmentIndex, autoPlay: true)
            return
        }
        // 播完全书后点播放：从本章第一句重新开始，而不是重念最后一句后再次结束
        if phase == .ended {
            replayCurrentChapter()
            return
        }
        // 暂停切音色后重新合成新声音
        if needsResynthesisOnResume {
            needsResynthesisOnResume = false
            retryCurrentSegment()
            return
        }
        playbackController.resume()
        self.isPlaying = playbackController.isPlaying
        guard isPlaying else {
            if playbackController.isSystemSpeech {
                retryCurrentSegment()
            } else if phase == .paused {
                // The native queue may have drained before the pause was recorded.
                playCurrentSegment(continuingAt: currentCue)
            }
            return
        }
        setPhase(.playing)
        startProgressTicker()
        syncPlaybackQueue()
        updateNowPlaying()
    }

    /// 有声书或视频开始出声：正在读（或正在准备起读）就暂停，保留会话以便用户回来继续。
    private func yieldToOtherPlayback() {
        if isActivelyPlaying {
            pause()
        }
    }

    func pause() {
        let wasPlaying = phase == .playing
        let pausedPhase = phaseLabel(phase)
        let pausedSegment = currentSegmentIndex
        let pausedOffset = currentCue?.sourceUTF16Range.location ?? 0
        pauseAfterLoad = true
        playbackController.pause()
        setPhase(.paused)
        stopProgressTicker()
        updateNowPlaying()
        // 暂停是同步用户动作：当下捕获一次快照入队（完成顺序由串行链保证）。
        // 需要 durability 的后台路径用 flushReadAloudProgress（真等待）。
        let entry = recordResumeSnapshot(syncingReadingProgress: true)
        logDiagnostic(
            "pause",
            detail: "phase=\(pausedPhase) wasPlaying=\(wasPlaying) seg=\(pausedSegment) offset=\(pausedOffset) sync=\(entry != nil)"
        )
    }

    func togglePlayPause() {
        if phase == .playing {
            pause()
        } else if phase.isFailed {
            retryLastFailure()
        } else {
            resume()
        }
    }

    /// 失败重试统一入口（审计）：按 failureRecovery 决定重试对象，
    /// TTS 失败重播当前段，章节失败重取章节，首章失败重载首章。
    func retryLastFailure() {
        switch failureRecovery {
        case .segment:
            retryCurrentSegment()
        case .initialChapter(let index):
            retryInitialChapter(index: index)
        case .chapterTransition(let direction):
            performChapterTransition(direction: direction, triggeredByPlaybackEnd: false)
        case .jumpToChapter(let index):
            jumpToChapter(index: index)
        }
    }

    func retryFailedCueWithSystemVoice() {
        let supportsFallback: Bool
        switch failureCategory {
        case .synthesis, .quotaExhausted, .premiumRequired:
            supportsFallback = true
        case .chapterLoad:
            supportsFallback = false
        }
        guard phase.isFailed, supportsFallback, segments.indices.contains(currentSegmentIndex),
              let cue = currentCue ?? segments[currentSegmentIndex].cues.first else { return }
        let segment = segments[currentSegmentIndex]
        let roleID = segment.roleID ?? roleConfiguration.narrator.id
        let voice = RoleVoice(roleID: roleID, profile: roleProfile(for: segment))
        if !voicesUsingFallbackOnFailure.contains(voice) { voicesUsingFallbackOnFailure.append(voice) }
        playSystemCue(cue, segmentIndex: currentSegmentIndex, useSystemDefault: true)
        logDiagnostic(
            "fallback.systemVoiceTemporary",
            detail: "chapter=\(currentChapterIndex) seg=\(currentSegmentIndex) offset=\(cue.sourceUTF16Range.location) phase=\(phaseLabel(phase))"
        )
        if phase == .playing {
            diagnosticLogger?.logRuntime("[readAloud.recovery] service=system voice=zh-CN chapter=\(currentChapterIndex) offset=\(cue.sourceUTF16Range.location)", category: "reader", level: .info)
        }
    }

    /// 官方试听额度用完或 Pro 权益受限时，一键改用 iOS 系统语音并从当前句继续播。
    func switchToSystemVoiceAndContinue() {
        logDiagnostic(
            "fallback.systemVoicePersistent",
            detail: "phase=\(phaseLabel(phase)) seg=\(currentSegmentIndex) offset=\(currentCue?.sourceUTF16Range.location ?? 0)"
        )
        let fallback = SpeechAccessPolicy.systemFallbackProfile(in: TTSProfileStore.shared.profiles)
        if let bookID = readAloudBookID {
            try? roleStore.selectSingleVoice(fallback, for: bookID)
        }
        // 全局配置只静默写回（不发布到别的会话），强制切换由目标会话实例自己执行一次。
        TTSProfileStore.shared.selectProfile(fallback, publishSessionSync: false)
        switchProfile(fallback, forceReconfigure: true)
        if phase != .playing {
            resume()
        }
    }

    /// 首章异步加载失败后的重试（startFromSource initialText=nil 路径）。
    /// 重试继续传递首章待恢复 offset：继续听中途失败再重试，不从章首重念（P2）。
    private func retryInitialChapter(index: Int) {
        guard chapterSource != nil else {
            setPhase(.failed("章节源已释放，无法重试"))
            return
        }
        loadInitialChapterFromSource(
            index: index, startUTF16Offset: initialResumeOffset,
            resumeAnchor: initialResumeAnchor, resumeAnchorPrefix: initialResumeAnchorPrefix, resumeChapterLength: initialResumeChapterLength
        )
    }

    /// 首章异步加载统一通道（startFromSource/retry 共用，可取消、可重试）。
    private func loadInitialChapterFromSource(
        index: Int, startUTF16Offset: Int?,
        resumeAnchor: String? = nil, resumeAnchorPrefix: String? = nil, resumeChapterLength: Int? = nil
    ) {
        guard let source = chapterSource else {
            setPhase(.failed("章节源已释放"))
            return
        }
        // 记录本次首章待恢复 offset，供失败重试继续传递。
        self.initialResumeOffset = startUTF16Offset
        self.initialResumeAnchor = resumeAnchor
        self.initialResumeAnchorPrefix = resumeAnchorPrefix
        self.initialResumeChapterLength = resumeChapterLength
        chapterLoadTask?.cancel()
        isMiniPillVisible = true
        setPhase(.preparing)
        let requestID = UUID()
        chapterRequest = ChapterRequest(id: requestID, isTransition: false)
        chapterLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishChapterRequest(requestID) }
            let loaded: ReadAloudChapter?
            do {
                loaded = try await source.chapter(at: index)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.chapterRequestID == requestID else { return }
                self.failureRecovery = .initialChapter(index: index)
                self.setPhase(.failed("章节加载失败：\(error.localizedDescription)"))
                return
            }
            guard !Task.isCancelled, self.chapterRequestID == requestID else { return }
            guard let loaded, !loaded.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.failureRecovery = .initialChapter(index: index)
                self.setPhase(.failed("未能加载章节正文"))
                return
            }
            self.finishChapterRequest(requestID)
            self.beginChapter(
                index: loaded.index,
                title: loaded.title,
                text: loaded.text,
                startParagraphIndex: 0,
                startUTF16Offset: startUTF16Offset,
                resumeAnchor: resumeAnchor,
                resumeAnchorPrefix: resumeAnchorPrefix,
                resumeChapterLength: resumeChapterLength,
                isNewBook: true,
                sourceID: loaded.sourceID,
                chapterID: loaded.chapterID,
                chapterURL: loaded.chapterURL,
                autoPlay: !self.pauseAfterLoad
            )
        }
    }

    /// 新书开始前的内容状态复位（审计）：旧书 segments 必须立即清空，
    /// 否则新书加载失败时 UI 的“重试”可能播出上一本书。
    private func resetContentState() {
        currentChapterText = ""
        currentChapterDigest = ""
        roleConfiguration = SpeechRoleConfiguration()
        segments = []
        currentSegmentIndex = 0
        currentCue = nil
        currentTime = 0
        totalDuration = 0
        chapterUTF16Length = 0
    }

    /// 失败态的明确重试入口（修复旧实现 failure 后 toggle 只是 resume 空转）。
    func retryCurrentSegment() {
        guard !segments.isEmpty else {
            setPhase(.failed("暂无可朗读的内容"))
            return
        }
        if phase.isFailed { pendingCueSeekID = currentCue?.id }
        playCurrentSegment()
    }

    func stop() {
        // speech-resume：清状态前先同步快照并送入串行链，否则 currentCue 置 nil 后位置丢失。
        // stop 保留 segments（历史契约：stop 后仍可断言映射/重试），
        // 停止/暂停的区分走 phase（idle vs paused），见 Reader 启动决策。
        // 只有刚播放过才同步阅读进度：对已暂停的会话再点停止，位置没变，
        // 同步会把读到更后面的进度倒退回旧听书位置。
        let wasPlaying = phase == .playing || phase == .transitioningChapter
        let stoppedPhase = phaseLabel(phase)
        let stoppedSegment = currentSegmentIndex
        let stoppedOffset = currentCue?.sourceUTF16Range.location ?? 0
        let entry = recordResumeSnapshot(syncingReadingProgress: wasPlaying)
        logDiagnostic(
            "stop",
            detail: "phase=\(stoppedPhase) wasPlaying=\(wasPlaying) seg=\(stoppedSegment) offset=\(stoppedOffset) saved=\(entry != nil) sync=\(wasPlaying && entry != nil)"
        )
        haltPlayback()
    }

    /// 全量重置前直接丢弃当前会话，不排队保存或同步进度。
    func discardForAppReset() {
        haltPlayback(clearingContent: true)
    }

    /// 释放朗读播放器时按当前播放方校验：只有朗读仍是当前持有者（或无人占用）才关闭共享音频会话；
    /// 已被有声书/视频/内嵌媒体接管时只重置自己的播放器，不撤销新持有者的音频会话与展示。
    private func teardownPlaybackControllerRespectingOwnership() {
        if playbackOwnership.current == playbackClaim || playbackOwnership.current == nil {
            playbackController.stop()
        } else {
            playbackController.resetPlayback()
        }
    }

    /// 播放 halt：停播放器、取消异步工作、回到 idle。
    /// stop() 与 abandonResume() 共用；halt 本身不产生任何保存（快照由调用方先行入队）。
    /// 仅删除已删书籍时清空内容（clearingContent），stop 保留 segments 历史契约。
    private func haltPlayback(clearingContent: Bool = false) {
        voicesUsingFallbackOnFailure.removeAll()
        chapterRequest = nil
        resumeSaveTask?.cancel()
        resumeSaveTask = nil
        lastReadAloudSaveEnqueuedUptime = nil
        lastReadAloudSaveSuccessUptime = nil
        pendingReadAloudSaveWindowStartUptime = nil
        initialResumeOffset = nil
        initialResumeAnchor = nil
        initialResumeAnchorPrefix = nil
        initialResumeChapterLength = nil
        // 位置失效：Cue 即将清空，残留 segments 不得再生成快照（P1 倒退）。
        resumePositionValid = false
        teardownPlaybackControllerRespectingOwnership()
        invalidateInFlightWork()
        hasPendingTranscriptRoles = false
        readySegmentFiles.removeAll()
        // 停止播放后没有人会消费下一章预取：一并取消，不让网络请求在后台空跑。
        // （自动翻章也走 invalidateInFlightWork，但随后要用预取结果，所以不能放进那里。）
        discardNextChapterPrefetch()
        refreshPinnedCacheKeys(cleared: true)
        chapterTransitionTask?.cancel()
        chapterTransitionTask = nil
        chapterLoadTask?.cancel()
        chapterLoadTask = nil
        needsResynthesisOnResume = false
        pendingCueSeekID = nil
        pauseAfterLoad = false
        deferredSystemSpeak = nil
        sleepStopCueID = nil
        currentCue = nil
        setPhase(.idle)
        self.isMiniPillVisible = false
        self.isFullPlayerPresented = false
        stopProgressTicker()
        invalidateSleepTimer()
        if playbackOwnership.current == playbackClaim || playbackOwnership.current == nil {
            playbackController.clearNowPlaying()
        }
        artworkTask?.cancel()
        artworkTask = nil
        if clearingContent {
            resetContentState()
        }
    }

    func replayCurrentChapter() {
        guard !segments.isEmpty else { return }
        pauseAfterLoad = false
        needsResynthesisOnResume = false
        deferredSystemSpeak = nil
        pendingCueSeekID = nil
        playbackController.resetPlayback()
        invalidateInFlightWork()
        currentSegmentIndex = 0
        logDiagnostic("replayChapter", detail: "chapter=\(currentChapterIndex) segments=\(segments.count)")
        playCurrentSegment()
    }

    func nextSegment() {
        nextSegment(preservingPrefetch: false)
    }

    private func nextSegment(preservingPrefetch: Bool) {
        guard currentSegmentIndex + 1 < segments.count else {
            performChapterTransition(direction: .next, triggeredByPlaybackEnd: true)
            return
        }
        moveToSegment(index: currentSegmentIndex + 1, preserveUpcomingPrefetch: preservingPrefetch)
    }

    func previousSegment() {
        guard currentSegmentIndex > 0 else { return }
        moveToSegment(index: currentSegmentIndex - 1)
    }

    /// 段内跳转统一入口：废弃旧合成后重播；顺序切段时保留后续在途预取，避免误杀并发下载。
    /// 暂停中跳转保持暂停意图，音频就绪后定住（审计 B3）。
    func moveToSegment(index: Int, preserveUpcomingPrefetch: Bool = false) {
        guard index >= 0 && index < segments.count else { return }
        pauseAfterLoad = (phase == .paused)
        deferredSystemSpeak = nil
        playbackController.resetPlayback()
        let preservedKeys: Set<String>
        if preserveUpcomingPrefetch {
            let upper = min(segments.count, index + ReadAloudCoordinator.maximumPrefetchedSegments + 1)
            preservedKeys = cacheKeys(for: index..<upper).union(nextChapterPinnedCacheKeys)
        } else {
            preservedKeys = []
        }
        invalidateInFlightWork(preservingKeys: preservedKeys)
        needsResynthesisOnResume = false
        currentSegmentIndex = index
        playCurrentSegment()
    }

    enum ChapterTransitionDirection {
        case next
        case previous
    }

    func nextChapter() {
        performChapterTransition(direction: .next, triggeredByPlaybackEnd: false)
    }

    func previousChapter() {
        performChapterTransition(direction: .previous, triggeredByPlaybackEnd: false)
    }

    /// 播放器“目录”用的整书章节（Repository 源提供；旧回调路径为空）。
    var availableChapterList: [(index: Int, title: String)] {
        chapterSource?.chapterList ?? []
    }

    var canGoNextChapter: Bool {
        let list = availableChapterList
        if !list.isEmpty {
            return list.contains { $0.index > currentChapterIndex }
        }
        return chapterSource != nil || onRequireNextChapter != nil
    }

    var canGoPreviousChapter: Bool {
        let list = availableChapterList
        if !list.isEmpty {
            return list.contains { $0.index < currentChapterIndex }
        }
        return chapterSource != nil || onRequirePreviousChapter != nil
    }

    /// 展示用的“第 N 章”序号：与播放器目录列表同一口径（可读章节中的位置，从 1 开始）。
    /// 目录前面有卷/简介等不可读条目时，原始下标 + 1 会比目录里的序号大（例如目录写“01”而页头写“第 2 章”）。
    /// 目录不可用（旧回调路径）时退回下标 + 1。
    var displayChapterOrdinal: Int {
        Self.displayOrdinal(forChapterIndex: currentChapterIndex, in: availableChapterList.map(\.index))
    }

    nonisolated static func displayOrdinal(forChapterIndex index: Int, in readableIndexes: [Int]) -> Int {
        if let position = readableIndexes.firstIndex(of: index) { return position + 1 }
        return index + 1
    }

    /// 请求完成只能释放自己的占用；取消的旧请求不得清除新请求的切章标记。
    private func finishChapterRequest(_ requestID: UUID) {
        guard chapterRequestID == requestID else { return }
        chapterRequest = nil
        chapterLoadTask = nil
        chapterTransitionTask = nil
    }

    /// 跳到指定章节（目录点选）：经 source 独立加载，不碰阅读器状态。
    func jumpToChapter(index: Int) {
        guard let source = chapterSource, !isChapterTransitioning else { return }
        recordResumeSnapshot(syncingReadingProgress: false)
        let requestID = beginChapterTransitionRequest()
        chapterTransitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishChapterRequest(requestID) }
            do {
                let loaded = try await source.chapter(at: index)
                guard !Task.isCancelled, self.chapterRequestID == requestID else { return }
                guard let loaded, !loaded.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.failureRecovery = .jumpToChapter(index: index)
                    self.setPhase(.failed("该章节暂无可朗读的正文"))
                    return
                }
                self.finishChapterRequest(requestID)
                self.beginChapter(
                    index: loaded.index, title: loaded.title, text: loaded.text,
                    sourceID: loaded.sourceID, chapterID: loaded.chapterID,
                    chapterURL: loaded.chapterURL, autoPlay: !self.pauseAfterLoad
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.chapterRequestID == requestID else { return }
                self.failureRecovery = .jumpToChapter(index: index)
                self.setPhase(.failed("章节加载失败：\(error.localizedDescription)"))
                self.stopProgressTicker()
            }
        }
        discardNextChapterPrefetch()
    }

    private func beginChapterTransitionRequest(preservingKeys: Set<String> = []) -> UUID {
        pauseAfterLoad = (phase == .paused) || pauseAfterLoad
        setPhase(.transitioningChapter)
        playbackController.resetPlayback()
        invalidateInFlightWork(preservingKeys: preservingKeys)
        deferredSystemSpeak = nil
        chapterLoadTask?.cancel()
        chapterLoadTask = nil
        chapterTransitionTask?.cancel()
        let requestID = UUID()
        chapterRequest = ChapterRequest(id: requestID, isTransition: true)
        return requestID
    }

    /// 自动和手动切章共用请求身份，返回时同时校验取消状态与当前会话。
    private func performChapterTransition(direction: ChapterTransitionDirection, triggeredByPlaybackEnd: Bool) {
        if direction == .next, sleepTimerPolicy.stopsBeforeAutoAdvance(triggeredByPlaybackEnd: triggeredByPlaybackEnd) {
            stop()
            return
        }
        if direction == .next, !triggeredByPlaybackEnd, !availableChapterList.isEmpty, !canGoNextChapter {
            logDiagnostic("chapterTransitionSkippedAtEnd", detail: "chapter=\(currentChapterIndex)")
            return
        }
        if chapterSource == nil {
            switch direction {
            case .next where onRequireNextChapter == nil:
                if triggeredByPlaybackEnd {
                    finishBookIfNeeded(triggeredByPlaybackEnd: true)
                }
                return
            case .previous where onRequirePreviousChapter == nil: return
            default: break
            }
        }
        guard !isChapterTransitioning else { return }
        recordResumeSnapshot(syncingReadingProgress: false)
        let source = chapterSource
        let baseIndex = currentChapterIndex
        let hasPrefetch = (direction == .next && nextChapterPrefetch?.afterIndex == baseIndex)
        let prefetchTask = hasPrefetch ? nextChapterPrefetch?.chapterTask : nil
        let preservedNextChapterKeys = hasPrefetch ? nextChapterPinnedCacheKeys : []
        let requestID = beginChapterTransitionRequest(preservingKeys: preservedNextChapterKeys)
        logDiagnostic(
            "chapterTransitionStart",
            detail: "from=\(baseIndex) dir=\(direction == .next ? "next" : "prev") byEnd=\(triggeredByPlaybackEnd) hasPrefetch=\(prefetchTask != nil) preservedKeys=\(preservedNextChapterKeys.count)"
        )

        chapterTransitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishChapterRequest(requestID) }
            do {
                let loaded: ReadAloudChapter?
                if let source {
                    switch direction {
                    case .next:
                        let prefetched = await prefetchTask?.value
                        guard !Task.isCancelled, self.chapterRequestID == requestID else { return }
                        if let prefetched {
                            loaded = prefetched
                        } else {
                            loaded = try await source.nextReadableChapter(after: baseIndex)
                        }
                    case .previous:
                        loaded = try await source.previousReadableChapter(before: baseIndex)
                    }
                } else {
                    let result: (chapterIndex: Int, title: String, content: String)?
                    switch direction {
                    case .next: result = await self.onRequireNextChapter?()
                    case .previous: result = await self.onRequirePreviousChapter?()
                    }
                    loaded = result.map { ReadAloudChapter(index: $0.chapterIndex, title: $0.title, text: $0.content) }
                }
                guard !Task.isCancelled, self.chapterRequestID == requestID else { return }
                if let loaded {
                    self.logDiagnostic(
                        "chapterTransitionLoaded",
                        detail: "from=\(baseIndex) to=\(loaded.index) dir=\(direction == .next ? "next" : "prev") byEnd=\(triggeredByPlaybackEnd)"
                    )
                    self.finishChapterRequest(requestID)
                    self.beginChapter(
                        index: loaded.index, title: loaded.title, text: loaded.text,
                        sourceID: loaded.sourceID, chapterID: loaded.chapterID,
                        chapterURL: loaded.chapterURL, autoPlay: !self.pauseAfterLoad,
                        preservingPrefetchKeys: preservedNextChapterKeys
                    )
                } else if direction == .next {
                    if triggeredByPlaybackEnd {
                        self.finishBookIfNeeded(triggeredByPlaybackEnd: true)
                    } else if !self.segments.isEmpty {
                        self.logDiagnostic("chapterTransitionNoNextManual", detail: "chapter=\(baseIndex)")
                        let autoPlay = !self.pauseAfterLoad
                        self.setPhase(autoPlay ? .playing : .paused)
                        self.moveToSegment(index: self.currentSegmentIndex)
                    } else {
                        self.setPhase(.idle)
                    }
                } else if !self.segments.isEmpty {
                    // 没有上一章时仍保持最新的暂停意图。
                    let autoPlay = !self.pauseAfterLoad
                    self.setPhase(autoPlay ? .playing : .paused)
                    self.moveToSegment(index: self.currentSegmentIndex)
                } else {
                    self.setPhase(.idle)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.chapterRequestID == requestID else { return }
                self.logDiagnostic(
                    "chapterTransitionFailed",
                    detail: "from=\(baseIndex) dir=\(direction == .next ? "next" : "prev") reason=\(error.localizedDescription)",
                    level: .error
                )
                self.failureRecovery = .chapterTransition(direction: direction)
                self.setPhase(.failed("章节加载失败：\(error.localizedDescription)，可点上一章/下一章重试"))
                self.stopProgressTicker()
            }
        }
    }

    private func finishBookIfNeeded(triggeredByPlaybackEnd: Bool) {
        _ = triggeredByPlaybackEnd
        if sleepTimerPolicy.stopsAtBookEnd(phase: phase) {
            stop()
            return
        }
        logDiagnostic("bookEnded", detail: "chapter=\(currentChapterIndex) seg=\(currentSegmentIndex)/\(segments.count)")
        let resumeEntry = makeResumeEntry()
        // 整本书播完：释放 AVAudioSession 避免 8 分钟后被系统强杀，同时保留 `.ended` 展示态与末尾进度。
        teardownPlaybackControllerRespectingOwnership()
        if playbackOwnership.current == playbackClaim || playbackOwnership.current == nil {
            playbackController.clearNowPlaying()
        }
        if totalDuration > 0 {
            currentTime = totalDuration
        }
        setPhase(.ended)
        stopProgressTicker()
        if let resumeEntry { enqueueReadingProgressSync(resumeEntry) }
        Task { [weak self] in await self?.flushReadAloudProgress() }
    }

    func seekToSegment(index: Int) {
        guard index >= 0 && index < segments.count else { return }
        currentSegmentIndex = index
        playCurrentSegment()
    }

    // MARK: - Core Segment Playback

    private func playCurrentSegment(continuingAt nextCue: SpeechCue? = nil) {
        guard currentSegmentIndex >= 0 && currentSegmentIndex < segments.count else { return }
        let segment = segments[currentSegmentIndex]
        if let nextCue { pendingCueSeekID = nextCue.id }
        let cue = segment.cues.first(where: { $0.id == pendingCueSeekID }) ?? segment.cues.first
        if let cue, applyPendingTranscriptRoles(at: cue, autoPlay: !pauseAfterLoad) { return }
        submittedSystemCueID = nil
        self.errorMessage = nil
        self.systemSpeechRangeInUtterance = nil
        // Keep the requested position while synthesis is pending. The first
        // durable snapshot (including an immediate exit) must not save the
        // segment start over a restored sentence offset.
        self.currentCue = cue
        // 新段开始即清零段时长：旧 totalDuration 残留会让 preparing 期误判可 seek（审计 P1）
        self.totalDuration = 0
        setPhase(.preparing)
        if nextCue == nil {
            onSegmentChanged?(segment)
            if !activeProfile.isOfficial {
                scheduleNextChapterPrefetchIfNeeded()
                schedulePrefetchForCurrentSegment(from: currentSegmentIndex)
            }
        }

        // 2. Synthesize/Load audio for current segment
        segments[currentSegmentIndex].state = .synthesizing

        // generation + profile 双校验：旧音色/旧章节的异步结果即使后返回也被丢弃
        let requestGeneration = generation
        let requestProfileID = activeProfile.id
        let requestVoice = activeProfile.voice
        logDiagnostic(
            "segmentPrepare",
            detail: "gen=\(requestGeneration) kind=\(activeProfile.kind.rawValue) seg=\(currentSegmentIndex)/\(segments.count) offset=\(cue?.sourceUTF16Range.location ?? 0)"
        )
        synthesisTask?.cancel()
        let synthesisID = UUID()
        synthesisRequestID = synthesisID
        synthesisTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.synthesisRequestID == synthesisID {
                    self.synthesisRequestID = nil
                    self.synthesisTask = nil
                }
            }
            var effectiveProfile = self.resolvedSpeechProfile(for: segment)
            var stage = effectiveProfile == nil ? "configuration" : "synthesis"
            do {
                if let candidate = effectiveProfile {
                    try SpeechAccessPolicy.requireAccess(
                        for: candidate,
                        gate: self.premiumGateProvider(),
                        quota: self.quotaStore
                    )
                }
                if self.activeProfile.isOfficial && self.officialServiceConfiguredProvider() {
                    if effectiveProfile?.isOfficial == true {
                        let catalog = try await self.officialGateway.configuration()
                        try Task.checkCancellation()
                        guard self.generation == requestGeneration else { return }
                        try self.updateOfficialCasting(catalog)
                        effectiveProfile = self.roleProfile(for: segment)
                    } else if self.officialSpeechConfig == nil,
                              let catalog = try? await self.officialGateway.configuration() {
                        try Task.checkCancellation()
                        guard self.generation == requestGeneration else { return }
                        try? self.updateOfficialCasting(catalog)
                    }
                }
                if self.activeProfile.isOfficial && self.officialServiceConfiguredProvider(), nextCue == nil {
                    self.scheduleNextChapterPrefetchIfNeeded()
                    if self.officialSpeechConfig != nil {
                        self.schedulePrefetchForCurrentSegment(from: self.currentSegmentIndex)
                    }
                }
                guard let profile = effectiveProfile else {
                    throw TTSServiceError.unconfigured("角色的语音配置已删除或停用，请在角色配置中重新选择。")
                }
                try SpeechAccessPolicy.requireAccess(
                    for: profile,
                    gate: self.premiumGateProvider(),
                    quota: self.quotaStore
                )
                if profile.kind == .system { try await self.playbackController.prepareSystemVoice() }
                var output = try await self.coordinator.loadPlayableAudio(
                    for: segment,
                    profile: profile,
                    provider: self.providerFactory(profile),
                    sessionGeneration: requestGeneration
                )

                // 异步返回后三重校验：取消 / 代际 / 画像（同段不同音色也视为过期）
                guard !Task.isCancelled,
                      self.generation == requestGeneration,
                      self.activeProfile.id == requestProfileID,
                      self.activeProfile.voice == requestVoice,
                      self.currentSegmentIndex < self.segments.count,
                      self.segments[self.currentSegmentIndex].id == segment.id else { return }

                stage = "playback"
                self.segments[self.currentSegmentIndex].state = .playing
                if case .audio(let artifact) = output {
                    if let fileURL = artifact.fileURL, let cacheKey = self.expectedCacheKey(for: segment) {
                        self.readySegmentFiles[segment.id] = ReadySegmentAudio(cacheKey: cacheKey, fileURL: fileURL)
                    }
                    do {
                        // 播放启动失败直接抛给下层 catch → failed，不再无条件覆盖 playing
                        try self.playbackController.play(source: output, rate: self.playbackRate, systemBaseOffset: 0)
                    } catch is CancellationError {
                        return
                    } catch {
                        // 磁盘缓存文件损坏且本次未带内存音频数据时：删除坏缓存并重新合成一次
                        if artifact.audioData.isEmpty, let badURL = artifact.fileURL {
                            self.readySegmentFiles.removeValue(forKey: segment.id)
                            await self.coordinator.invalidateCachedFile(at: badURL)
                            stage = "synthesis"
                            output = try await self.coordinator.loadPlayableAudio(
                                for: segment,
                                profile: profile,
                                provider: self.providerFactory(profile),
                                sessionGeneration: requestGeneration
                            )
                            guard !Task.isCancelled,
                                  self.generation == requestGeneration,
                                  self.activeProfile.id == requestProfileID,
                                  self.activeProfile.voice == requestVoice,
                                  self.currentSegmentIndex < self.segments.count,
                                  self.segments[self.currentSegmentIndex].id == segment.id else { return }
                            if case .audio(let retriedArtifact) = output,
                               let retriedURL = retriedArtifact.fileURL,
                               let cacheKey = self.expectedCacheKey(for: segment) {
                                self.readySegmentFiles[segment.id] = ReadySegmentAudio(cacheKey: cacheKey, fileURL: retriedURL)
                            }
                            stage = "playback"
                            try self.playbackController.play(source: output, rate: self.playbackRate, systemBaseOffset: 0)
                        } else {
                            throw error
                        }
                    }
                    // 云音频：用真实时长分配 Cue 时间，并消费延迟的跳句请求
                    let realDuration = max(self.playbackController.duration, 0.5)
                    self.resolvedSegmentDurations[segment.id] = realDuration
                    self.totalDuration = realDuration
                    self.assignCueTimings(totalDuration: realDuration)
                    if let pending = self.pendingCueSeekID,
                       let cue = self.segments[self.currentSegmentIndex].cues.first(where: { $0.id == pending }) {
                        self.pendingCueSeekID = nil
                        self.playbackController.seek(to: cue.startTime ?? 0)
                        self.currentTime = cue.startTime ?? 0
                        self.currentCue = cue
                    } else {
                        self.currentTime = self.playbackController.currentTime
                        self.currentCue = self.segments[self.currentSegmentIndex].cues.first
                    }
                    if self.pauseAfterLoad {
                        // 暂停中切段/跳章：音频已就绪，直接定住（player 同步精确）
                        self.pauseAfterLoad = false
                        self.pause()
                    } else {
                        self.setPhase(.playing)
                        self.startProgressTicker()
                        self.noteCurrentCueChanged()
                        self.syncPlaybackQueue()
                    }
                    self.updateNowPlaying()
                } else if case .system(_, let voice, let speed, let pitch) = output {
                    self.assignCueTimings(totalDuration: segment.estimatedDuration)
                    let cues = self.segments[self.currentSegmentIndex].cues
                    guard let cue = cues.first(where: { $0.id == self.pendingCueSeekID }) ?? cues.first else {
                        throw TTSServiceError.synthesisFailed("本段暂无可朗读的句子")
                    }
                    self.pendingCueSeekID = nil
                    self.currentCue = cue
                    if self.pauseAfterLoad {
                        self.pauseAfterLoad = false
                        self.deferredSystemSpeak = (cue, self.currentSegmentIndex)
                        self.setPhase(.paused)
                        self.stopProgressTicker()
                        self.updateNowPlaying()
                        return
                    }
                    try self.speak(cue, voice: voice, speed: speed, pitch: pitch)
                }
            } catch is CancellationError {
                // 被新请求取代：静默丢弃，不污染错误态
                return
            } catch {
                guard !Task.isCancelled,
                      self.generation == requestGeneration,
                      self.activeProfile.id == requestProfileID,
                      self.currentSegmentIndex < self.segments.count,
                      self.segments[self.currentSegmentIndex].id == segment.id else { return }
                self.failCurrentSpeech(error, profile: effectiveProfile, stage: stage)
            }
        }
    }

    private func handleSegmentPlaybackFinished() {
        guard phase == .playing, segments.indices.contains(currentSegmentIndex) else { return }
        if sleepTimerPolicy.stopsAtSegmentEnd {
            stop()
            return
        }
        let segment = segments[currentSegmentIndex]
        let cues = segment.cues
        let finished = submittedSystemCueID
        let wasSystemFallback = (finished != nil && systemFallbackCueID == finished)
        submittedSystemCueID = nil
        systemFallbackCueID = nil
        if let finished, let index = cues.firstIndex(where: { $0.id == finished }), index + 1 < cues.count {
            if wasSystemFallback, roleProfile(for: segment)?.kind != .system {
                playSystemCue(cues[index + 1], segmentIndex: currentSegmentIndex, useSystemDefault: true)
            } else {
                playCurrentSegment(continuingAt: cues[index + 1])
            }
            return
        }
        if currentSegmentIndex + 1 < segments.count {
            logDiagnostic(
                "queueDrainedAdvance",
                detail: "chapter=\(currentChapterIndex) fromSeg=\(currentSegmentIndex) toSeg=\(currentSegmentIndex + 1)/\(segments.count)"
            )
        }
        nextSegment(preservingPrefetch: true)
    }

    private func handleQueuedSegmentAdvanced(segmentID: String, duration realDuration: TimeInterval) {
        guard phase == .playing else {
            playbackController.pause()
            logDiagnostic("queuedAdvanceIgnored", detail: "phase=\(phase) segID=\(segmentID)", level: .warning)
            return
        }
        let nextIndex = currentSegmentIndex + 1
        guard currentSpeechProfile.kind != .system, segments.indices.contains(nextIndex) else { return }
        if segments[currentSegmentIndex].id == segmentID { return }
        guard !hasPendingTranscriptRoles, segments[nextIndex].id == segmentID,
              roleProfile(for: segments[nextIndex])?.kind != .system else {
            // An obsolete or out-of-order file cannot acknowledge the next sentence.
            logDiagnostic(
                "queuedAdvanceFallback",
                detail: "chapter=\(currentChapterIndex) next=\(nextIndex) got=\(segmentID) pendingRoles=\(hasPendingTranscriptRoles)"
            )
            moveToSegment(index: nextIndex, preserveUpcomingPrefetch: !hasPendingTranscriptRoles)
            return
        }

        if settleOfficialQuotaBilling(persistImmediately: false) {
            handleOfficialQuotaExhausted()
            return
        }
        if let nextProfile = roleProfile(for: segments[nextIndex]) {
            do {
                try SpeechAccessPolicy.requireAccess(
                    for: nextProfile,
                    gate: premiumGateProvider(),
                    quota: quotaStore
                )
            } catch {
                playbackController.resetPlayback()
                invalidateInFlightWork()
                discardNextChapterPrefetch()
                failCurrentSpeech(error, profile: nextProfile, stage: "entitlement")
                return
            }
        }

        if currentSegmentIndex >= 0 && currentSegmentIndex < segments.count {
            segments[currentSegmentIndex].state = .idle
        }

        let previousIndex = currentSegmentIndex
        currentSegmentIndex = nextIndex
        let segment = segments[nextIndex]
        segments[nextIndex].state = .playing
        currentTime = 0

        let normalizedDuration = max(realDuration, 0.5)
        resolvedSegmentDurations[segment.id] = normalizedDuration
        totalDuration = normalizedDuration
        assignCueTimings(totalDuration: normalizedDuration)
        currentCue = segments[nextIndex].cues.first

        setPhase(.playing)
        logDiagnostic(
            "queuedAdvance",
            detail: "from=\(previousIndex) to=\(nextIndex) chapter=\(currentChapterIndex) total=\(segments.count)"
        )
        noteCurrentCueChanged()
        onSegmentChanged?(segment)
        updateNowPlaying()
        scheduleNextChapterPrefetchIfNeeded()
        schedulePrefetchForCurrentSegment(from: nextIndex)
        syncPlaybackQueue()
    }

    private func schedulePrefetchForCurrentSegment(from index: Int) {
        guard TTSProfileStore.shared.enablePrefetch else { return }
        let gate = premiumGateProvider()
        let unlimitedOfficial = SpeechAccessPolicy.hasUnlimitedOfficialListening(gate: gate)
        let maxSegments: Int
        if activeProfile.isOfficial {
            maxSegments = quotaStore.recommendedPrefetchSegmentLimit(
                unlimited: unlimitedOfficial,
                defaultLimit: ReadAloudCoordinator.maximumPrefetchedSegments
            )
        } else {
            maxSegments = ReadAloudCoordinator.maximumPrefetchedSegments
        }
        guard maxSegments > 0 else { return }
        let expectedGeneration = generation
        let expectedProfileID = activeProfile.id
        let expectedVoice = activeProfile.voice
        let upcoming = Array(segments.dropFirst(index + 1).prefix(maxSegments))
        let profile = activeProfile
        let provider = providerFactory(profile)
        let profiles = prefetchProfiles(for: upcoming, configuration: roleConfiguration).filter { _, segProfile in
            SpeechAccessPolicy.decision(for: segProfile, gate: gate, quota: quotaStore).isAllowed
        }
        guard !profiles.isEmpty else { return }
        let providers = Dictionary(uniqueKeysWithValues: profiles.map { segID, segProfile in
            let sameService = segProfile == profile || (segProfile.isOfficial && profile.isOfficial)
            return (segID, sameService ? provider : providerFactory(segProfile))
        })
        Task { [weak self, coordinator] in
            await coordinator.schedulePrefetch(
                segments: upcoming,
                from: -1,
                profile: profile,
                provider: provider,
                sessionGeneration: expectedGeneration,
                resolvedProfiles: profiles,
                resolvedProviders: providers,
                onSegmentReady: { segmentID, cacheKey, fileURL, readyGeneration in
                    Task { @MainActor [weak self] in
                        self?.handlePrefetchedSegmentReady(
                            segmentID: segmentID,
                            cacheKey: cacheKey,
                            fileURL: fileURL,
                            expectedGeneration: readyGeneration,
                            expectedProfileID: expectedProfileID,
                            expectedVoice: expectedVoice
                        )
                    }
                }
            )
        }
    }

    private func handlePrefetchedSegmentReady(
        segmentID: String,
        cacheKey: String,
        fileURL: URL,
        expectedGeneration: UInt64,
        expectedProfileID: UUID,
        expectedVoice: String
    ) {
        let expectation = AudioResultExpectation(
            generation: expectedGeneration,
            profileID: expectedProfileID,
            voice: expectedVoice
        )
        if let rejection = readyAudioRejection(segmentID: segmentID, cacheKey: cacheKey, expectation: expectation) {
            let segmentIndex = segments.firstIndex(where: { $0.id == segmentID }) ?? -1
            let detail: String
            switch rejection {
            case .stale:
                detail = "reason=stale expectedGen=\(expectedGeneration) gen=\(generation) seg=\(segmentIndex)"
            case .keyMismatch:
                detail = "reason=keyMismatch seg=\(segmentIndex)"
            case .notPinned:
                detail = "reason=notPinned seg=\(segmentIndex)"
            }
            logDiagnostic("prefetchReadyDropped", detail: detail)
            return
        }
        readySegmentFiles[segmentID] = ReadySegmentAudio(cacheKey: cacheKey, fileURL: fileURL)
        syncPlaybackQueue()
    }

    private func syncPlaybackQueue() {
        guard !hasPendingTranscriptRoles,
              currentSpeechProfile.kind != .system,
              phase == .playing,
              sleepTimerPolicy.allowsQueueAhead,
              currentSegmentIndex >= 0,
              currentSegmentIndex + 1 < segments.count else {
            playbackController.syncQueuedAudioFiles([])
            return
        }
        var upcoming: [QueuedAudioSegment] = []
        for idx in (currentSegmentIndex + 1)..<segments.count {
            let seg = segments[idx]
            guard let ready = readySegmentFiles[seg.id],
                  readyAudioRejection(segmentID: seg.id, segment: seg, cacheKey: ready.cacheKey) == nil else {
                break
            }
            upcoming.append(QueuedAudioSegment(segmentID: seg.id, fileURL: ready.fileURL))
        }
        playbackController.syncQueuedAudioFiles(upcoming)
    }

    private func refreshPinnedCacheKeys(cleared: Bool = false) {
        if cleared {
            Task { [coordinator] in
                await coordinator.setPinnedKeys([])
            }
            return
        }
        var keys = cacheKeys(for: segments.indices)
        keys.formUnion(nextChapterPinnedCacheKeys)
        Task { [coordinator, keys] in
            await coordinator.setPinnedKeys(keys)
        }
    }

    // MARK: - Progress Ticker & Now Playing Sync

    nonisolated static func progressTickerInterval(forPlaybackRate rate: Float) -> TimeInterval {
        min(0.5, max(0.15, 0.45 / Double(max(rate, 1.0))))
    }

    /// 续播保存 debounce 间隔：Cue 变化后最多等这么久落盘一次。
    nonisolated static let resumeSaveDebounceInterval: TimeInterval = 1.5

    /// 默认 debounce 等待：与既有 `Task.sleep` 语义逐字等价（可取消；取消后由调用方检查 `Task.isCancelled`）。
    nonisolated static func liveResumeSaveSleep(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// 默认定时器实现：与既有 `Timer.scheduledTimer` 语义逐字等价（主 run loop、重复、主线程回调）。
    nonisolated static func liveTimerScheduler(
        interval: TimeInterval,
        handler: @escaping @MainActor () -> Void
    ) -> ReadAloudTimerHandle {
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated {
                handler()
            }
        }
        return ReadAloudTimerHandle { timer.invalidate() }
    }

    private func startProgressTicker() {
        stopProgressTicker()
        let interval = Self.progressTickerInterval(forPlaybackRate: playbackRate)
        progressTicker = timerScheduler(interval) { [weak self] in
            guard let self else { return }
            self.currentTime = self.playbackController.currentTime
            self.totalDuration = self.playbackController.duration
            self.tickOfficialQuotaIfNeeded()
            guard self.phase == .playing else { return }
            self.refreshCueFromTicker()
            // 段尾提前申请后台任务，避免播完回调回到 run loop 时进程已被挂起。
            self.refreshBackgroundGapSustain()
            // 锁屏 elapsed 跟随章节轴刷新（与 updateNowPlaying 同一模型）
            self.updateNowPlaying()
        }
        refreshBackgroundGapSustain()
    }

    private func stopProgressTicker() {
        progressTicker?.cancel()
        progressTicker = nil
    }

    /// 锁屏展示章节轴（硬化-3）：标题=书名/章节，时长/位置=章节累计，
    /// 与 App 内进度、±15s、线控 Seek 共用 `chapterTimelineStarts` 同一模型。
    private func updateNowPlaying() {
        guard playbackOwnership.current == playbackClaim || playbackOwnership.current == nil else { return }
        let elapsed = chapterTimePosition
        let duration = chapterTotalDuration
        if playbackOwnership.current == playbackClaim {
            loadNowPlayingArtworkIfNeeded()
        }
        playbackController.updateNowPlaying(
            title: bookTitle.isEmpty ? currentChapterTitle : bookTitle,
            author: author.isEmpty ? currentChapterTitle : author,
            chapterTitle: currentChapterTitle,
            coverImage: coverImage,
            elapsedOverride: elapsed,
            durationOverride: max(duration, 1.0)
        )
    }

    private func loadNowPlayingArtworkIfNeeded() {
        guard coverImage == nil, artworkTask == nil, let artworkLoader,
              !coverURL.isEmpty || coverLocalPath?.isEmpty == false else { return }
        let sourceID = coverSourceID ?? ""
        let coverURL = coverURL
        let localPath = coverLocalPath
        artworkTask = Task { [weak self] in
            let image = await artworkLoader(sourceID, coverURL, localPath)
            guard let self, !Task.isCancelled, let image else { return }
            self.coverImage = image
            if self.playbackOwnership.current == self.playbackClaim {
                self.updateNowPlaying()
            }
        }
    }

    // MARK: - Sleep Timer

    /// 睡眠定时规则（同文件私有协作者）：只回答「此刻是否该停播」「固定时长如何倒数」；
    /// 不持有定时器句柄与倒计时发布值（仍以会话的 @Published 属性为唯一来源）。
    private struct SleepTimerPolicy {
        let option: ReadAloudSleepTimerOption
        /// “播完当前句”锚定 Cue：只来自设置定时当下保存的 `sleepStopCueID`，
        /// 不能每刻从实时 `currentCue` 重新推导（否则比较的两端永远相同、切句不再停播）。
        let stopCueID: String?

        init(option: ReadAloudSleepTimerOption, stopCueID: String?) {
            self.option = option
            self.stopCueID = stopCueID
        }

        /// 固定时长选项（15/30/60 分钟）的倒计时总秒数；其余选项不倒数。
        var countdownSeconds: Int? {
            switch option {
            case .minutes15, .minutes30, .minutes60:
                return option.rawValue * 60
            case .off, .endOfSegment, .endOfChapter:
                return nil
            }
        }

        /// 倒计时每跳一秒后的剩余秒数；返回 nil 表示到点应停播。
        static func nextRemaining(after remaining: Int) -> Int? {
            remaining <= 1 ? nil : remaining - 1
        }

        /// “播完当前句”：锚定 Cue 一旦离开（系统语音字级回调 / 云音频 ticker）即停。
        func stopsOnCueChange(to currentCueID: String?) -> Bool {
            guard option == .endOfSegment, let stopCueID, let currentCueID else { return false }
            return currentCueID != stopCueID
        }

        /// 当前段播完时停播（“播完当前句”在段尾的兜底）。
        var stopsAtSegmentEnd: Bool { option == .endOfSegment }

        /// 章末由播放结束触发自动续章前停播（“播完当前章”）；手动切章不受影响。
        func stopsBeforeAutoAdvance(triggeredByPlaybackEnd: Bool) -> Bool {
            option == .endOfChapter && triggeredByPlaybackEnd
        }

        /// 全书播完/仍在播或换章时转停播而不是展示“已播完”（“播完当前章”）。
        func stopsAtBookEnd(phase: ReadAloudPhase) -> Bool {
            option == .endOfChapter && (phase == .playing || phase == .transitioningChapter)
        }

        /// 按句停播时暂不启用原生队列直通（队列推进无法在句边界停下）。
        var allowsQueueAhead: Bool { option != .endOfSegment }
    }

    private var sleepTimerPolicy: SleepTimerPolicy {
        SleepTimerPolicy(option: sleepTimerOption, stopCueID: sleepStopCueID)
    }

    func setSleepTimer(_ option: ReadAloudSleepTimerOption) {
        self.sleepTimerOption = option
        invalidateSleepTimer()
        // “播完当前句”锚定设置时刻正在读的 Cue；其它选项清空锚点。
        let policy = SleepTimerPolicy(option: option, stopCueID: option == .endOfSegment ? currentCue?.id : nil)
        self.sleepStopCueID = policy.stopCueID

        if let totalSeconds = policy.countdownSeconds {
            sleepTimerRemainingSeconds = totalSeconds
            sleepTimer = timerScheduler(1.0) { [weak self] in
                guard let self, let remaining = self.sleepTimerRemainingSeconds else { return }
                if let next = SleepTimerPolicy.nextRemaining(after: remaining) {
                    self.sleepTimerRemainingSeconds = next
                } else {
                    self.stop()
                }
            }
        } else {
            sleepTimerRemainingSeconds = nil
        }
        syncPlaybackQueue()
    }

    private func invalidateSleepTimer() {
        sleepTimer?.cancel()
        sleepTimer = nil
    }
}
