//
//  AudioPlaybackController.swift
//  mtsk
//
//  Created by Antigravity on 2026/9/18.
//

import AVFoundation
import Foundation
import MediaPlayer
import UIKit

struct QueuedAudioSegment: Equatable, Sendable {
    let segmentID: String
    let fileURL: URL
}

/// TTS 队列被系统意外暂停时的自动续播记账。
///
/// 同一段音频只允许在没有实际推进时自动续播一次，避免系统持续暂停时
/// 形成 play/pause 循环；已经正常播过一段距离后再次意外暂停，或切到
/// 下一段时，重新允许续播。手动恢复与 seek 会重置记账。
struct QueueUnexpectedPauseRecoveryPolicy: Equatable {
    private var lastItemID: ObjectIdentifier?
    private var lastAttemptPlaybackTime: TimeInterval = 0

    mutating func shouldAttemptRecovery(itemID: ObjectIdentifier, playbackTime: TimeInterval) -> Bool {
        let time = max(playbackTime, 0)
        if lastItemID == itemID, time - lastAttemptPlaybackTime < 2 {
            return false
        }
        lastItemID = itemID
        lastAttemptPlaybackTime = time
        return true
    }

    mutating func reset() {
        lastItemID = nil
        lastAttemptPlaybackTime = 0
    }
}

/// 一次起播/续播后的有界确认检查结论。
///
/// `playImmediately` 没有成功改变状态时，队列可能一直停在 `.paused`
/// 且不再发 `timeControlStatus` 通知，耗尽分支也就没有机会执行。
/// 确认检查只认同一世代、同一 queue/item、仍有播放意图的实时状态：
/// 正常等待缓冲（`.waitingToPlayAtSpecifiedRate`）和已经实际推进的都不清理；持续 paused
/// 且无推进的才结算为暂停；播放器声称在播但时间还没动（`.observing`）继续观察，
/// 不当作已经起播成功。期间用户暂停、seek、换章或停止会让旧
/// 检查失效（世代变化或播放意图已取消），不重复通知。
enum QueueRecoveryConfirmationOutcome: Equatable {
    case stale
    case waiting
    /// 播放器既没暂停也没有等待理由，但时间还没推进：继续观察，不提前结束。
    case observing
    case progressed
    case settlePaused
}

enum QueueRecoveryConfirmationPolicy {
    /// 轮询间隔：比原来的固定 1.5 秒更密，真卡死能更早结算。
    static let checkInterval: TimeInterval = 0.4
    /// 观察总预算：等满这么久仍无推进就结算，避免会话一直假装在播。
    static let stallBudget: TimeInterval = 8
    /// 连续多少次「无等待理由 + paused + 无推进」才结算，避免单次采样抖动。
    static let idleChecksToSettle = 2

    /// 观察节奏：生产用上面的默认值，测试可注入更短的间隔与预算。
    struct Timing: Equatable {
        var checkInterval: TimeInterval = QueueRecoveryConfirmationPolicy.checkInterval
        var stallBudget: TimeInterval = QueueRecoveryConfirmationPolicy.stallBudget
    }

    static func shouldSettle(idleChecks: Int) -> Bool {
        idleChecks >= idleChecksToSettle
    }

    static func isBudgetExhausted(waited: TimeInterval, budget: TimeInterval = stallBudget) -> Bool {
        waited >= budget
    }

    static func outcome(
        isCurrentGeneration: Bool,
        isSameQueueItem: Bool,
        wantsPlayback: Bool,
        isPaused: Bool,
        isWaiting: Bool,
        hasWaitReason: Bool = false,
        startPlaybackTime: TimeInterval,
        currentPlaybackTime: TimeInterval
    ) -> QueueRecoveryConfirmationOutcome {
        guard isCurrentGeneration, isSameQueueItem, wantsPlayback else { return .stale }
        // 已经实际推进过：不管此刻是否在缓冲都不再结算（保持「推进即清理」语义）。
        if currentPlaybackTime - startPlaybackTime >= 0.25 { return .progressed }
        // 还有等待理由（条目未就绪 / 缓冲空 / 系统自己在等）：慢起播不是假播放。
        if isWaiting || hasWaitReason { return .waiting }
        // 既没暂停也没有等待理由，但时间没动：播放器声称在播却没推进。
        // 不能当成功提前退出（会丢掉后续的保护），继续观察直到真正推进或预算耗尽。
        return isPaused ? .settlePaused : .observing
    }
}

/// 锁屏/控制中心显示的播放速率。iOS 按这个速率决定显示播放还是暂停按钮：
/// 只要播放意图或播放器实际状态任一表明正在出声，就不能写 0，否则声音在播、
/// 控制中心却停在暂停，点播放又会因会话已是 playing 被当成无操作。
/// 两者都为假时才写 0；意图为真但播放器短暂缓冲/切段时保持原速率，避免按钮闪烁。
enum NowPlayingRatePolicy {
    static func rate(wantsPlayback: Bool, isActuallyPlaying: Bool, currentRate: Float) -> Double {
        (wantsPlayback || isActuallyPlaying) ? Double(currentRate) : 0.0
    }
}

enum AudioPlaybackRemoteCommand: Sendable {
    case play
    case pause
    case togglePlayPause
    case next
    case previous
    case seek(TimeInterval)
}

/// 会话只依赖播放行为；测试可控制回调而不启动系统语音或音频会话。
@MainActor
protocol AudioPlaybackControlling: AnyObject {
    var isPlaying: Bool { get }
    var isSystemSpeech: Bool { get }
    var systemSpeechBaseOffset: Int { get }
    var supportsTimeSeek: Bool { get }
    var hasSeekableAudio: Bool { get }
    var currentTime: TimeInterval { get }
    var duration: TimeInterval { get }
    var onPlaybackStateChanged: ((Bool) -> Void)? { get set }
    var onPlaybackFinished: (() -> Void)? { get set }
    var onPlaybackError: ((Error) -> Void)? { get set }
    var onPlaybackPausedExternally: (() -> Void)? { get set }
    var onPlaybackShouldResumeExternally: (() -> Void)? { get set }
    var onSystemSpeechRange: ((NSRange) -> Void)? { get set }
    var onRemoteCommand: ((AudioPlaybackRemoteCommand) -> Void)? { get set }
    var onQueuedSegmentAdvanced: ((String, TimeInterval) -> Void)? { get set }
    var onDiagnosticEvent: ((String, LogLevel) -> Void)? { get set }
    func prepareSystemVoice() async throws
    func play(source: TTSSynthesisOutput, rate: Float, systemBaseOffset: Int) throws
    func syncQueuedAudioFiles(_ upcoming: [QueuedAudioSegment])
    func resume()
    func pause()
    func stop()
    func resetPlayback()
    func seek(to position: TimeInterval)
    func setRate(_ rate: Float)
    func clearNowPlaying()
    func updateNowPlaying(title: String, author: String, chapterTitle: String, coverImage: UIImage?, elapsedOverride: TimeInterval?, durationOverride: TimeInterval?)
}

extension AudioPlaybackControlling {
    var onDiagnosticEvent: ((String, LogLevel) -> Void)? {
        get { nil }
        set {}
    }
    func prepareSystemVoice() async throws {}
    func syncQueuedAudioFiles(_ upcoming: [QueuedAudioSegment]) {}
}

/// 系统语音回调代际门（PR-B）。
/// `AVSpeechSynthesizerDelegate` 回调发生在非隔离上下文，不能同步读 `@MainActor`
/// 状态；此门用锁保护代际与 base，供 delegate 在回调瞬间做快照，
/// 投递到 MainActor 后再与当前代际比对，丢弃旧 utterance 的延迟回调。
private final class SystemSpeechGate: @unchecked Sendable {
    private let lock = NSLock()
    private var turn: UInt64 = 0
    private var baseOffset: Int = 0

    func snapshot() -> (turn: UInt64, baseOffset: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (turn, baseOffset)
    }

    @discardableResult
    func bump() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        turn &+= 1
        return turn
    }

    func setBase(_ base: Int) {
        lock.lock()
        defer { lock.unlock() }
        baseOffset = max(base, 0)
    }
}

#if DEBUG
/// 可注入的系统语音合成器抽象（仅 Debug）：测试用替身隔离真实发声与自然 delegate 回调时序，
/// 只复用控制器的范围代际处理；Release 构建仍直接使用 AVSpeechSynthesizer。
@MainActor
protocol SystemSpeechSynthesizing: AnyObject {
    var delegate: (any AVSpeechSynthesizerDelegate)? { get set }
    var isSpeaking: Bool { get }
    var isPaused: Bool { get }
    func speak(_ utterance: AVSpeechUtterance)
    @discardableResult func continueSpeaking() -> Bool
    @discardableResult func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool
    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool
}

@MainActor
final class SystemSpeechSynthesizerAdapter: SystemSpeechSynthesizing {
    private let synthesizer = AVSpeechSynthesizer()
    var delegate: (any AVSpeechSynthesizerDelegate)? {
        get { synthesizer.delegate }
        set { synthesizer.delegate = newValue }
    }
    var isSpeaking: Bool { synthesizer.isSpeaking }
    var isPaused: Bool { synthesizer.isPaused }
    func speak(_ utterance: AVSpeechUtterance) { synthesizer.speak(utterance) }
    @discardableResult func continueSpeaking() -> Bool { synthesizer.continueSpeaking() }
    @discardableResult func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool { synthesizer.pauseSpeaking(at: boundary) }
    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool { synthesizer.stopSpeaking(at: boundary) }
}
#endif

@MainActor
final class AudioPlaybackController: NSObject, AudioPlaybackControlling, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {

    // MARK: - State

    private(set) var isPlaying: Bool = false {
        didSet {
            if isPlaying != oldValue {
                onPlaybackStateChanged?(isPlaying)
            }
        }
    }
    private(set) var currentRate: Float = 1.0

    private struct QueuedItemEntry {
        let segmentID: String
        let fileURL: URL
        let item: AVPlayerItem
        let duration: TimeInterval
    }

    private var audioPlayer: AVAudioPlayer?
    private var queuePlayer: AVQueuePlayer?
    private var currentQueueItem: AVPlayerItem?
    private var currentQueueDuration: TimeInterval = 0
    private var upcomingQueueEntries: [QueuedItemEntry] = []
    private var queueCurrentItemObservation: NSKeyValueObservation?
    private var queueTimeControlObservation: NSKeyValueObservation?
    private var queueItemStatusObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var queueUnexpectedPauseRecovery = QueueUnexpectedPauseRecoveryPolicy()
    private var queueRecoveryConfirmationTask: Task<Void, Never>?
    private var queueRecoveryConfirmationGeneration = 0
    /// 观察节奏：生产用策略默认值，测试可注入更短的间隔与预算。
    var queueRecoveryTiming = QueueRecoveryConfirmationPolicy.Timing()
#if DEBUG
    private let speechSynthesizer: any SystemSpeechSynthesizing
#else
    private lazy var speechSynthesizer: AVSpeechSynthesizer = {
        let synth = AVSpeechSynthesizer()
        synth.delegate = self
        return synth
    }()
#endif

    private var isSystemSpeechActive = false
    private var systemSpeechStartTime: Date?
    /// 中断开始前是否真的在播放（审计）：只有“播中被打断”才允许自动恢复，
    /// 用户原本手动暂停时收到 ended+shouldResume 不得自行恢复。
    private var wasPlayingBeforeInterruption = false
    /// pause 前已累积的朗读时长（暂停期间 wall clock 不再推进，修复旧实现暂停后时间轴漂移）。
    private var systemSpeechElapsedBeforePause: TimeInterval = 0
    private var systemSpeechEstimatedDuration: TimeInterval = 0
    /// 当前系统语音 utterance 在整章原文中的 UTF-16 起点（整段播放为 0，Cue 跳转时为 cue 位置）。
    /// `willSpeakRange` 回调据此换算为绝对坐标后转发。
    private(set) var systemSpeechBaseOffset: Int = 0
    /// Delegate 回调代际门：AVSpeech 回调线程与 MainActor 之间的快照通道。
    /// 每次 speak/pause/stop 代际 +1，旧 utterance 延迟到达的回调直接丢弃。
    private let speechGate = SystemSpeechGate()

    /// 系统 TTS 是否处于暂停（区别于「从未开始 / 已结束」）。
    var isSystemSpeechPaused: Bool {
        isSystemSpeechActive && systemSpeechStartTime == nil && speechSynthesizer.isPaused
    }

    /// 是否支持真正的时间 seek。云音频 MP3 支持；系统语音不支持（需按 Cue 重讲，见 Session）。
    var supportsTimeSeek: Bool {
        !isSystemSpeechActive
    }

    /// 是否持有一份可 seek 的云音频（审计：preparing 时 audioPlayer 为 nil，
    /// 此时 supportsTimeSeek 为 true 是误导，调用方必须再看这个）。
    var hasSeekableAudio: Bool {
        audioPlayer != nil || (currentQueueItem != nil && queuePlayer?.currentItem != nil)
    }

    var isSystemSpeech: Bool {
        isSystemSpeechActive
    }

    /// 当前活跃的 utterance 引用（审计 P1：delegate 校验 identity，彻底过滤旧 utterance 回调）。
    private var activeUtterance: AVSpeechUtterance?
    var activeSystemVoiceIdentifier: String? { activeUtterance?.voice?.identifier }

    func prepareSystemVoice() async throws {
        let catalog = await SystemSpeechVoiceCatalog.load()
        try Task.checkCancellation()
        guard !catalog.voices.isEmpty else {
            throw TTSServiceError.synthesisFailed("暂时无法读取系统声音，请在系统设置中检查已下载的声音后重试。")
        }
    }

    // MARK: - Callbacks

    var onPlaybackStateChanged: ((Bool) -> Void)?
    var onPlaybackFinished: (() -> Void)?
    var onPlaybackError: ((Error) -> Void)?
    var onRemoteCommand: ((AudioPlaybackRemoteCommand) -> Void)?
    /// 系统打断/耳机拔出导致的暂停（审计 P1：Session 须同步 phase，不能只停 Controller）。
    /// 用户主动 pause()/stop()/自然播完不触发此回调。
    var onPlaybackPausedExternally: (() -> Void)?
    /// 系统中断结束且允许恢复（审计：Controller 不直接恢复业务状态，由 Session 按 phase 决策）。
    var onPlaybackShouldResumeExternally: (() -> Void)?
    /// 系统语音逐字回调（UTF-16 Range，与 SpeechCue 同一坐标系，PR-B 歌词同步消费）。
    var onSystemSpeechRange: ((NSRange) -> Void)?
    /// AVQueuePlayer 自动切换到下一段本地音频文件时触发（segmentID, duration）。
    var onQueuedSegmentAdvanced: ((String, TimeInterval) -> Void)?
    var onDiagnosticEvent: ((String, LogLevel) -> Void)?

    // MARK: - Init & Observers

    override init() {
#if DEBUG
        self.speechSynthesizer = SystemSpeechSynthesizerAdapter()
#endif
        super.init()
#if DEBUG
        self.speechSynthesizer.delegate = self
#endif
        // 懒激活音频会话（审计 P1）：构造时不再 setActive，避免未开始听书就抢占系统音频
        setupInterruptionAndRouteObservers()
    }

#if DEBUG
    /// 测试专用：注入可控合成器事件源，隔离真实发声与自然 delegate 回调。
    init(speechSynthesizer: any SystemSpeechSynthesizing) {
        self.speechSynthesizer = speechSynthesizer
        super.init()
        self.speechSynthesizer.delegate = self
        setupInterruptionAndRouteObservers()
    }
#endif

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Audio Session Setup

    /// 首次实际播放/恢复时再激活音频会话。
    private func ensureAudioSessionActive() {
        do {
            let session = AVAudioSession.sharedInstance()
            // .allowBluetoothHFP / .allowBluetoothA2DP 只对 playAndRecord 等带录音的类别有效，
            // 配在 .playback 上会让 setCategory 返回 -50；纯播放本身就走 A2DP。
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
        } catch {
            onDiagnosticEvent?("audioSessionActivateFailed reason=\(error.localizedDescription)", .warning)
        }
    }

    private func setupInterruptionAndRouteObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance()
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleQueueItemDidPlayToEnd(_:)),
            name: .AVPlayerItemDidPlayToEndTime,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleQueueItemFailedToPlayToEnd(_:)),
            name: .AVPlayerItemFailedToPlayToEndTime,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleQueueItemPlaybackStalled(_:)),
            name: .AVPlayerItemPlaybackStalled,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMediaServicesWereReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance()
        )
    }

    @objc private func handleQueueItemDidPlayToEnd(_ notification: Notification) {
        guard let finishedItem = notification.object as? AVPlayerItem else { return }
        let finishedID = ObjectIdentifier(finishedItem)
        runOnMainActor {
            self.handleCurrentQueueItemFinished(id: finishedID)
        }
    }

    @objc private func handleQueueItemFailedToPlayToEnd(_ notification: Notification) {
        guard let item = notification.object as? AVPlayerItem else { return }
        let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
        runOnMainActor {
            self.handleQueueItemFailed(itemID: ObjectIdentifier(item), error: error ?? TTSServiceError.synthesisFailed("音频播放中断"))
        }
    }

    @objc private func handleQueueItemPlaybackStalled(_ notification: Notification) {
        guard let stalledItem = notification.object as? AVPlayerItem else { return }
        let stalledID = ObjectIdentifier(stalledItem)
        runOnMainActor {
            guard let current = self.currentQueueItem, ObjectIdentifier(current) == stalledID else { return }
            self.onDiagnosticEvent?("queuePlaybackStalled status=\(current.status.rawValue)", .warning)
            if self.isPlaying, current.status == .readyToPlay {
                self.queuePlayer?.playImmediately(atRate: self.currentRate)
            }
        }
    }

    @objc private func handleMediaServicesWereReset(_ notification: Notification) {
        runOnMainActor {
            let hadActivePlayback = self.isPlaying || self.isSystemSpeechActive || self.audioPlayer != nil || self.queuePlayer != nil
            guard hadActivePlayback else { return }
            self.onDiagnosticEvent?("mediaServicesWereReset", .error)
            self.resetPlayback()
            self.onPlaybackError?(TTSServiceError.synthesisFailed("系统音频服务已重置，请重试"))
        }
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let interruptionType = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }

        switch interruptionType {
        case .began:
            let shouldResume = isPlaying
            if shouldResume { pause() }
            wasPlayingBeforeInterruption = shouldResume
            onDiagnosticEvent?("audioInterruptionBegan wasPlaying=\(wasPlayingBeforeInterruption)", .info)
            onPlaybackPausedExternally?()
        case .ended:
            defer { wasPlayingBeforeInterruption = false }
            let shouldResumeOption = (userInfo[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
            // 中断结束此前不留日志，诊断里只见 began、声音却已恢复时无从区分
            // 是系统允许自动恢复、用户手动恢复，还是播放器自行续播。
            onDiagnosticEvent?(
                "audioInterruptionEnded shouldResume=\(shouldResumeOption) wasPlaying=\(wasPlayingBeforeInterruption)",
                .info
            )
            if shouldResumeOption, wasPlayingBeforeInterruption {
                // 不直接恢复业务状态：由 Session 按 phase 决策（审计 P1）
                onPlaybackShouldResumeExternally?()
            }
        @unknown default:
            break
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }

        // Auto-pause when headphones or Bluetooth device unplugged
        if reason == .oldDeviceUnavailable {
            pause()
            onDiagnosticEvent?("audioRouteOldDeviceUnavailable", .info)
            onPlaybackPausedExternally?()
        }
    }

    // MARK: - Playback Control

    /// 播放失败直接 throw（审计 P0）：调用方必须处理错误后才能置 playing，
    /// 不允许“callback 报 failed + 调用方无条件 playing”两套通道互相覆盖。
    /// 异步解码错误仍走 onPlaybackError（AVAudioPlayerDelegate 回调）。
    func play(source: TTSSynthesisOutput, rate: Float = 1.0, systemBaseOffset: Int = 0) throws {
        self.currentRate = rate
        // 段内重置不清会话：连续听书切段不得反复 deactivate/notifyOthers（审计 hardening-2.1）
        resetPlayback()
        ensureAudioSessionActive()

        switch source {
        case .system(let text, let voiceId, let speed, let pitch):
            try playSystemSpeech(text: text, voiceId: voiceId, speed: speed * Double(rate), pitch: pitch, baseOffset: systemBaseOffset)
        case .audio(let artifact):
            if let fileURL = artifact.fileURL {
                try playQueuedFile(at: fileURL, rate: rate)
            } else {
                try playAudioData(artifact.audioData, rate: rate)
            }
        }
    }

    func playFile(at url: URL, rate: Float = 1.0) {
        self.currentRate = rate
        resetPlayback()
        ensureAudioSessionActive()
        do {
            try playQueuedFile(at: url, rate: rate)
        } catch {
            onPlaybackError?(error)
        }
    }

    /// 队列速率配置统一入口（iOS 16+ `defaultRate` 决定续播/恢复默认速率；旧系统由 playImmediately/rate 决定）。
    private func configureQueueRate(_ rate: Float, on player: AVQueuePlayer) {
        if #available(iOS 16.0, *) {
            player.defaultRate = rate
        }
    }

    /// 以指定速率立即起播队列；`isPlaying` 与恢复确认观察仍由各调用点按原时序处理。
    private func startQueuePlayback(_ player: AVQueuePlayer, rate: Float) {
        configureQueueRate(rate, on: player)
        player.playImmediately(atRate: rate)
    }

    private func playQueuedFile(at url: URL, rate: Float) throws {
        let duration = try readAudioFileDuration(at: url)
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .timeDomain
        observeQueueItemStatus(item)

        let player = AVQueuePlayer(items: [item])
        player.automaticallyWaitsToMinimizeStalling = false
        configureQueueRate(rate, on: player)

        self.queuePlayer = player
        self.currentQueueItem = item
        self.currentQueueDuration = duration
        self.upcomingQueueEntries = []
        self.queueUnexpectedPauseRecovery.reset()
        self.isSystemSpeechActive = false
        observeQueueCurrentItem(player)
        observeQueueTimeControl(player)

        player.playImmediately(atRate: rate)
        self.isPlaying = true
        scheduleQueueRecoveryConfirmation()
    }

    func syncQueuedAudioFiles(_ upcoming: [QueuedAudioSegment]) {
        guard let queuePlayer, let current = currentQueueItem, queuePlayer.currentItem === current else { return }

        var commonPrefixCount = 0
        while commonPrefixCount < upcomingQueueEntries.count && commonPrefixCount < upcoming.count {
            let existing = upcomingQueueEntries[commonPrefixCount]
            let target = upcoming[commonPrefixCount]
            guard existing.segmentID == target.segmentID, existing.fileURL == target.fileURL else {
                break
            }
            commonPrefixCount += 1
        }

        if commonPrefixCount < upcomingQueueEntries.count {
            for stale in upcomingQueueEntries[commonPrefixCount...] {
                queueItemStatusObservations.removeValue(forKey: ObjectIdentifier(stale.item))
                queuePlayer.remove(stale.item)
            }
            upcomingQueueEntries.removeSubrange(commonPrefixCount...)
        }

        for target in upcoming[commonPrefixCount...] {
            guard let entry = try? makeQueuedEntry(segmentID: target.segmentID, fileURL: target.fileURL) else {
                break
            }
            let anchor = queuePlayer.items().last
            guard queuePlayer.canInsert(entry.item, after: anchor) else {
                queueItemStatusObservations.removeValue(forKey: ObjectIdentifier(entry.item))
                break
            }
            queuePlayer.insert(entry.item, after: anchor)
            upcomingQueueEntries.append(entry)
        }
    }

    private func makeQueuedEntry(segmentID: String, fileURL: URL) throws -> QueuedItemEntry {
        let duration = try readAudioFileDuration(at: fileURL)
        let item = AVPlayerItem(url: fileURL)
        item.audioTimePitchAlgorithm = .timeDomain
        observeQueueItemStatus(item)
        return QueuedItemEntry(segmentID: segmentID, fileURL: fileURL, item: item, duration: duration)
    }

    private func readAudioFileDuration(at url: URL) throws -> TimeInterval {
        let audioFile = try AVAudioFile(forReading: url)
        let sampleRate = audioFile.processingFormat.sampleRate
        guard sampleRate > 0 else {
            throw TTSServiceError.synthesisFailed("音频采样率无效")
        }
        let fileDuration = Double(audioFile.length) / sampleRate
        guard fileDuration > 0 else {
            throw TTSServiceError.synthesisFailed("音频时长为空")
        }
        return fileDuration
    }

    private func observeQueueCurrentItem(_ player: AVQueuePlayer) {
        let playerID = ObjectIdentifier(player)
        queueCurrentItemObservation = player.observe(\.currentItem, options: [.old, .new]) { [weak self] _, change in
            guard let previous = change.oldValue ?? nil, previous !== (change.newValue ?? nil) else { return }
            let finishedID = ObjectIdentifier(previous)
            let nextID = (change.newValue ?? nil).map(ObjectIdentifier.init)
            // The queue can advance without the item-end notification being delivered.
            DispatchQueue.main.async { [weak self] in
                guard let self, let queue = self.queuePlayer, ObjectIdentifier(queue) == playerID else { return }
                self.handleCurrentQueueItemFinished(id: finishedID, observedNextID: nextID)
            }
        }
    }

    private func observeQueueTimeControl(_ player: AVQueuePlayer) {
        let playerID = ObjectIdentifier(player)
        queueTimeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            guard observedPlayer.timeControlStatus == .paused else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      let queue = self.queuePlayer,
                      ObjectIdentifier(queue) == playerID,
                      self.isPlaying,
                      queue.timeControlStatus == .paused else { return }
                self.handleUnexpectedQueuePause(queue)
            }
        }
    }

    private func handleUnexpectedQueuePause(_ queue: AVQueuePlayer) {
        guard let current = currentQueueItem else { return }
        guard let queueItem = queue.currentItem else {
            onDiagnosticEvent?("queueTimeControlPausedAtDrain", .warning)
            handleCurrentQueueItemFinished(id: ObjectIdentifier(current), observedNextID: nil)
            return
        }
        if queueItem !== current {
            // 队列已经自动推进到下一段，只是段切换回调还没结算：
            // 走既有推进路径，它会同步当前段并在暂停时重新起播。
            if let next = upcomingQueueEntries.first, next.item === queueItem {
                onDiagnosticEvent?("queueUnexpectedPauseAfterAdvance", .warning)
                handleCurrentQueueItemFinished(
                    id: ObjectIdentifier(current),
                    observedNextID: ObjectIdentifier(queueItem)
                )
            } else {
                // 队列里播的不是会话以为的当前段，继续 play 只会串段；
                // 把状态同步成暂停，交给用户明确恢复。
                onDiagnosticEvent?("queueUnexpectedPauseItemMismatch", .warning)
                isPlaying = false
                onPlaybackPausedExternally?()
            }
            return
        }
        if current.status == .failed {
            let error = current.error ?? TTSServiceError.synthesisFailed("音频队列播放失败")
            handleQueueItemFailed(itemID: ObjectIdentifier(current), error: error)
            return
        }
        let dur = duration
        if dur > 0, currentTime >= max(dur - 0.15, 0) {
            onDiagnosticEvent?(
                "queueTimeControlPausedNearEnd time=\(String(format: "%.2f", currentTime)) dur=\(String(format: "%.2f", dur))",
                .warning
            )
            handleCurrentQueueItemFinished(id: ObjectIdentifier(current), observedNextID: nil)
            return
        }
        if current.status == .unknown {
            // 新段刚入队时 playImmediately 可能在条目就绪前被系统丢弃；
            // 等 status 变为 readyToPlay 时由 handleQueueItemReady 起播，
            // 这里不消耗自动续播机会，也不把状态误报成暂停。
            onDiagnosticEvent?("queueUnexpectedPauseWaitingReady", .warning)
            scheduleQueueRecoveryConfirmation()
            return
        }
        guard queueUnexpectedPauseRecovery.shouldAttemptRecovery(
            itemID: ObjectIdentifier(current),
            playbackTime: currentTime
        ) else {
            // 自动续播后没推进又被暂停：不再循环重试，同步成暂停状态，
            // 锁屏/耳机/界面上的明确播放才能恢复。
            onDiagnosticEvent?(
                "queueUnexpectedPauseRecoveryExhausted status=\(current.status.rawValue) time=\(String(format: "%.2f", currentTime)) dur=\(String(format: "%.2f", dur))",
                .warning
            )
            isPlaying = false
            onPlaybackPausedExternally?()
            return
        }
        onDiagnosticEvent?(
            "queueUnexpectedPauseRecovering status=\(current.status.rawValue) time=\(String(format: "%.2f", currentTime)) dur=\(String(format: "%.2f", dur))",
            .warning
        )
        ensureAudioSessionActive()
        startQueuePlayback(queue, rate: currentRate)
        scheduleQueueRecoveryConfirmation()
    }

    private func handleQueueItemReady(itemID: ObjectIdentifier) {
        guard isPlaying,
              let queue = queuePlayer,
              let current = currentQueueItem,
              ObjectIdentifier(current) == itemID,
              queue.currentItem === current,
              queue.timeControlStatus == .paused else { return }
        onDiagnosticEvent?("queueReadyResume", .warning)
        ensureAudioSessionActive()
        startQueuePlayback(queue, rate: currentRate)
        scheduleQueueRecoveryConfirmation()
    }

    /// 起播/续播后的确认：按 `queueRecoveryTiming.checkInterval` 轮询，
    /// 用「等待理由 + 推进证据」判定，不再靠固定 1.5 秒的一次性采样。
    /// - 有等待理由（条目未就绪 / 缓冲空 / 系统在等）→ 继续观察，不结算；
    /// - 播放器声称在播但时间没动（`.observing`）→ 继续观察，不提前结束；
    /// - 无等待理由、持续 paused 且无推进，连续达到 `idleChecksToSettle` 次 → 结算为暂停；
    /// - 等满 `queueRecoveryTiming.stallBudget` 仍无推进 → 也结算，避免会话一直假装在播；
    /// - 有推进，或世代 / 条目已变 → 立即结束观察。
    private func scheduleQueueRecoveryConfirmation() {
        guard let queue = queuePlayer, let current = currentQueueItem else { return }
        cancelQueueRecoveryConfirmation()
        queueRecoveryConfirmationGeneration += 1
        let generation = queueRecoveryConfirmationGeneration
        let queueID = ObjectIdentifier(queue)
        let itemID = ObjectIdentifier(current)
        let startPlaybackTime = currentTime
        let timing = queueRecoveryTiming
        queueRecoveryConfirmationTask = Task { @MainActor [weak self] in
            var waited: TimeInterval = 0
            var idleChecks = 0
            var loggedWaiting = false
            var loggedObserving = false
            while !QueueRecoveryConfirmationPolicy.isBudgetExhausted(
                waited: waited,
                budget: timing.stallBudget
            ) {
                try? await Task.sleep(nanoseconds: UInt64(timing.checkInterval * 1_000_000_000))
                waited += timing.checkInterval
                guard !Task.isCancelled, let self else { return }
                switch self.evaluateQueueRecovery(
                    generation: generation,
                    queueID: queueID,
                    itemID: itemID,
                    startPlaybackTime: startPlaybackTime
                ) {
                case .stale, .progressed:
                    return
                case .waiting:
                    idleChecks = 0
                    if !loggedWaiting {
                        loggedWaiting = true
                        self.onDiagnosticEvent?("queueRecoveryConfirmationWaiting", .warning)
                    }
                case .observing:
                    // 播放器声称在播但时间没动：既不当成功也不结算，继续观察。
                    idleChecks = 0
                    if !loggedObserving {
                        loggedObserving = true
                        self.onDiagnosticEvent?("queueRecoveryConfirmationObserving", .info)
                    }
                case .settlePaused:
                    idleChecks += 1
                    if QueueRecoveryConfirmationPolicy.shouldSettle(idleChecks: idleChecks) {
                        self.settleQueueRecoveryPaused(
                            reason: "idle",
                            generation: generation,
                            queueID: queueID,
                            itemID: itemID
                        )
                        return
                    }
                }
            }
            guard !Task.isCancelled, let self else { return }
            switch self.evaluateQueueRecovery(
                generation: generation,
                queueID: queueID,
                itemID: itemID,
                startPlaybackTime: startPlaybackTime
            ) {
            case .stale, .progressed:
                return
            case .waiting, .observing, .settlePaused:
                self.settleQueueRecoveryPaused(
                    reason: "budget",
                    generation: generation,
                    queueID: queueID,
                    itemID: itemID
                )
            }
        }
    }

    private func cancelQueueRecoveryConfirmation() {
        queueRecoveryConfirmationGeneration += 1
        queueRecoveryConfirmationTask?.cancel()
        queueRecoveryConfirmationTask = nil
    }

    private func evaluateQueueRecovery(
        generation: Int,
        queueID: ObjectIdentifier,
        itemID: ObjectIdentifier,
        startPlaybackTime: TimeInterval
    ) -> QueueRecoveryConfirmationOutcome {
        let item = currentQueueItem
        let isSameQueueItem = queuePlayer.map(ObjectIdentifier.init) == queueID
            && item.map(ObjectIdentifier.init) == itemID
            && queuePlayer?.currentItem === item
        return QueueRecoveryConfirmationPolicy.outcome(
            isCurrentGeneration: generation == queueRecoveryConfirmationGeneration,
            isSameQueueItem: isSameQueueItem,
            wantsPlayback: isPlaying,
            isPaused: queuePlayer?.timeControlStatus == .paused,
            isWaiting: queuePlayer?.timeControlStatus == .waitingToPlayAtSpecifiedRate,
            hasWaitReason: item.map { hasQueueWaitReason(for: $0) } ?? false,
            startPlaybackTime: startPlaybackTime,
            currentPlaybackTime: currentTime
        )
    }

    /// 条目还在正常准备的信号：没就绪、缓冲空、或系统判断跟不上。
    /// 这些情况下「没有推进」不代表 `playImmediately` 失败，不能结算成暂停。
    private func hasQueueWaitReason(for item: AVPlayerItem) -> Bool {
        if item.status == .unknown { return true }
        if item.isPlaybackBufferEmpty { return true }
        if !item.isPlaybackLikelyToKeepUp { return true }
        return false
    }

    /// 把「假播放」结算成暂停：会话状态先置暂停，再真的停掉播放器。
    ///
    /// 结算可能发生在播放器还在 `.waitingToPlayAtSpecifiedRate` 或仍在播的时候（预算耗尽分支），
    /// 这时播放器仍持有播放意图，缓冲完成后会自己出声；界面与锁屏却已经显示暂停。
    /// 所以必须主动 `pause()`，并且**先**把 `isPlaying` 置 false：`timeControlStatus` 的观察
    /// 回调要求 `isPlaying == true` 才走 `handleUnexpectedQueuePause`，这样主动 pause 不会
    /// 触发第二轮「外部暂停」回调，状态也不会抖动。
    private func settleQueueRecoveryPaused(
        reason: String,
        generation: Int,
        queueID: ObjectIdentifier,
        itemID: ObjectIdentifier
    ) {
        // 只对仍匹配本轮观察的播放器动手：世代或条目已变说明用户 / 队列已经接管，
        // 这时再 pause 会停掉新一轮播放。
        guard generation == queueRecoveryConfirmationGeneration,
              let queue = queuePlayer,
              ObjectIdentifier(queue) == queueID,
              let current = currentQueueItem,
              ObjectIdentifier(current) == itemID,
              queue.currentItem === current else { return }
        // 先失效本检查再通知，保证只结算一次。
        cancelQueueRecoveryConfirmation()
        let wasPlayerPaused = queue.timeControlStatus == .paused
        isPlaying = false
        if !wasPlayerPaused {
            queue.pause()
        }
        onDiagnosticEvent?(
            "queueRecoveryConfirmationSettledPaused reason=\(reason) playerPaused=\(wasPlayerPaused) status=\(current.status.rawValue) time=\(String(format: "%.2f", currentTime)) dur=\(String(format: "%.2f", duration))",
            .warning
        )
        onPlaybackPausedExternally?()
    }

    private func observeQueueItemStatus(_ item: AVPlayerItem) {
        let itemID = ObjectIdentifier(item)
        let observation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            switch observedItem.status {
            case .failed:
                let error = observedItem.error ?? TTSServiceError.synthesisFailed("音频队列播放失败")
                Task { @MainActor [weak self] in
                    self?.handleQueueItemFailed(itemID: itemID, error: error)
                }
            case .readyToPlay:
                Task { @MainActor [weak self] in
                    self?.handleQueueItemReady(itemID: itemID)
                }
            default:
                break
            }
        }
        queueItemStatusObservations[itemID] = observation
    }

    private func handleQueueItemFailed(itemID: ObjectIdentifier, error: Error) {
        if let current = currentQueueItem, ObjectIdentifier(current) == itemID {
            resetPlayback()
            onPlaybackError?(error)
            return
        }

        if let failedIdx = upcomingQueueEntries.firstIndex(where: { ObjectIdentifier($0.item) == itemID }) {
            for entry in upcomingQueueEntries[failedIdx...] {
                queueItemStatusObservations.removeValue(forKey: ObjectIdentifier(entry.item))
                queuePlayer?.remove(entry.item)
            }
            upcomingQueueEntries.removeSubrange(failedIdx...)
        }
    }

    private func handleCurrentQueueItemFinished(id: ObjectIdentifier, observedNextID: ObjectIdentifier? = nil) {
        guard let finished = currentQueueItem, ObjectIdentifier(finished) == id else { return }
        if finished.status == .failed {
            let error = finished.error ?? TTSServiceError.synthesisFailed("音频队列播放失败")
            handleQueueItemFailed(itemID: id, error: error)
            return
        }
        queueItemStatusObservations.removeValue(forKey: id)

        if let next = upcomingQueueEntries.first,
           let player = queuePlayer,
           observedNextID == ObjectIdentifier(next.item)
               || player.currentItem === next.item
               || player.items().contains(next.item) {
            cancelQueueRecoveryConfirmation()
            upcomingQueueEntries.removeFirst()
            currentQueueItem = next.item
            currentQueueDuration = next.duration
            configureQueueRate(currentRate, on: player)
            if isPlaying, player.currentItem != nil {
                if player.timeControlStatus == .paused {
                    startQueuePlayback(player, rate: currentRate)
                    scheduleQueueRecoveryConfirmation()
                } else {
                    player.rate = currentRate
                }
            }
            onQueuedSegmentAdvanced?(next.segmentID, next.duration)
            return
        }

        upcomingQueueEntries.removeAll()
        queueItemStatusObservations.removeAll()
        currentQueueItem = nil
        currentQueueDuration = 0
        queuePlayer?.pause()
        isPlaying = false
        onPlaybackFinished?()
    }

    private func playAudioData(_ data: Data, rate: Float) throws {
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        player.enableRate = true
        player.rate = rate
        player.prepareToPlay()
        if player.play() {
            self.audioPlayer = player
            self.isSystemSpeechActive = false
            self.isPlaying = true
        } else {
            throw TTSServiceError.synthesisFailed("音频数据播放失败")
        }
    }

    static func resolveSystemVoice(_ identifier: String) throws -> AVSpeechSynthesisVoice {
        let value = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if let catalog = SystemSpeechVoiceCatalog.current {
            if let voice = catalog.resolve(value) { return voice }
        } else if value.isEmpty || value == "zh-CN" {
            if let voice = AVSpeechSynthesisVoice(language: "zh-CN") { return voice }
        } else if let voice = AVSpeechSynthesisVoice(identifier: value) {
            return voice
        } else if AVSpeechSynthesisVoice.speechVoices().contains(where: { $0.language == value }),
                  let voice = AVSpeechSynthesisVoice(language: value) {
            return voice
        }
        throw TTSServiceError.synthesisFailed("所选系统声音当前不可用，请在系统设置中下载该声音，或重新选择已安装的声音。")
    }

    private func playSystemSpeech(text: String, voiceId: String, speed: Double, pitch: Double, baseOffset: Int = 0) throws {
        let utterance = AVSpeechUtterance(string: text)
        let baseRate = AVSpeechUtteranceDefaultSpeechRate
        let mappedRate = Float(baseRate * Float(speed))
        utterance.rate = min(max(mappedRate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        utterance.pitchMultiplier = Float(pitch)

        utterance.voice = try Self.resolveSystemVoice(voiceId)

        self.isSystemSpeechActive = true
        self.systemSpeechStartTime = Date()
        self.systemSpeechElapsedBeforePause = 0
        self.systemSpeechBaseOffset = max(baseOffset, 0)
        self.speechGate.setBase(baseOffset)
        self.speechGate.bump()
        self.systemSpeechEstimatedDuration = max(Double(text.count) / (4.2 * speed), 1.0)
        self.isPlaying = true

        self.activeUtterance = utterance
        speechSynthesizer.speak(utterance)
    }

    func resume() {
        cancelQueueRecoveryConfirmation()
        queueUnexpectedPauseRecovery.reset()
        ensureAudioSessionActive()
        if isSystemSpeechActive {
            if speechSynthesizer.isPaused {
                // Drop word ranges queued while playback was paused.
                speechGate.bump()
                speechSynthesizer.continueSpeaking()
                // 暂停期间未推进的时钟从此刻继续
                systemSpeechStartTime = Date()
                isPlaying = true
            } else if !speechSynthesizer.isSpeaking {
                // 系统语音无可恢复的 utterance（如切换音色后已废弃），由 Session 重新合成
                isPlaying = false
            }
        } else if let player = queuePlayer {
            guard hasSeekableAudio else {
                isPlaying = false
                return
            }
            startQueuePlayback(player, rate: currentRate)
            isPlaying = true
            scheduleQueueRecoveryConfirmation()
        } else if let player = audioPlayer, !player.isPlaying {
            player.play()
            isPlaying = true
        }
    }

    func pause() {
        cancelQueueRecoveryConfirmation()
        wasPlayingBeforeInterruption = false
        if isSystemSpeechActive {
            // 无论 synthesizer 是否已起音，只要时钟在走就冻结（pause 幂等，不重复累积）
            if let start = systemSpeechStartTime {
                systemSpeechElapsedBeforePause += Date().timeIntervalSince(start)
                systemSpeechStartTime = nil
            }
            // 代际 +1：pause 后排队中的 willSpeakRange 回调一律作废，避免测试/切句时的旧回调污染
            speechGate.bump()
            if speechSynthesizer.isSpeaking {
                speechSynthesizer.pauseSpeaking(at: .immediate)
            }
        } else {
            queuePlayer?.pause()
            audioPlayer?.pause()
        }
        isPlaying = false
    }

    func stop() {
        resetPlayback()
        // 只有真正结束整个听书 Session 才交出会话并通知他人（pause/切段不清会话）
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 段内重置：停掉当前声音但不碰 AudioSession（play/切段/切句内部用）。
    /// 与 stop() 的区别：stop() 面向“用户结束整个听书 Session”，会 deactivate 会话。
    func resetPlayback() {
        wasPlayingBeforeInterruption = false
        if isSystemSpeechActive {
            activeUtterance = nil
            speechSynthesizer.stopSpeaking(at: .immediate)
            isSystemSpeechActive = false
            systemSpeechStartTime = nil
            systemSpeechElapsedBeforePause = 0
            systemSpeechBaseOffset = 0
            speechGate.setBase(0)
            speechGate.bump()
        }
        queueCurrentItemObservation = nil
        queueTimeControlObservation = nil
        queueItemStatusObservations.removeAll()
        cancelQueueRecoveryConfirmation()
        queueUnexpectedPauseRecovery.reset()
        upcomingQueueEntries.removeAll()
        currentQueueItem = nil
        currentQueueDuration = 0
        queuePlayer?.pause()
        queuePlayer?.removeAllItems()
        queuePlayer = nil

        audioPlayer?.stop()
        audioPlayer = nil
        isPlaying = false
    }

    /// 时间 seek：仅对云音频有效；系统语音无真正的时间轴，此处为 no-op，
    /// 调用方应按 Cue 重新 speak（见 `ReadAloudSessionStore.seekToCue`，PR-B）。
    func seek(to position: TimeInterval) {
        cancelQueueRecoveryConfirmation()
        queueUnexpectedPauseRecovery.reset()
        if let player = queuePlayer, currentQueueItem != nil {
            let clamped = min(max(position, 0), max(duration, 0))
            let target = CMTime(seconds: clamped, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        } else if let player = audioPlayer {
            player.currentTime = min(max(position, 0), player.duration)
        }
    }

    func setRate(_ rate: Float) {
        self.currentRate = rate
        audioPlayer?.rate = rate
        if let player = queuePlayer {
            configureQueueRate(rate, on: player)
            if isPlaying {
                player.rate = rate
            }
        }
    }

    // MARK: - Timing & Duration Inspection

    var currentTime: TimeInterval {
        if isSystemSpeechActive {
            let elapsed = systemSpeechElapsedBeforePause
            if let start = systemSpeechStartTime {
                return min(elapsed + Date().timeIntervalSince(start), systemSpeechEstimatedDuration)
            }
            return min(elapsed, systemSpeechEstimatedDuration)
        } else if let player = queuePlayer, currentQueueItem != nil {
            let seconds = CMTimeGetSeconds(player.currentTime())
            return seconds.isFinite ? max(seconds, 0) : 0
        } else {
            return audioPlayer?.currentTime ?? 0
        }
    }

    var duration: TimeInterval {
        if isSystemSpeechActive {
            return systemSpeechEstimatedDuration
        } else if let item = currentQueueItem {
            let itemSeconds = CMTimeGetSeconds(item.duration)
            if itemSeconds.isFinite, itemSeconds > 0 {
                return itemSeconds
            }
            return currentQueueDuration
        } else {
            return audioPlayer?.duration ?? 0
        }
    }

    // MARK: - Delegates

    /// 在主线程回调时同步执行，避免段尾再跳一次 run loop 才触发保活与切段。
    nonisolated private func runOnMainActor(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            Task { @MainActor in
                work()
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        runOnMainActor {
            guard player === self.audioPlayer else { return }
            self.isPlaying = false
            if flag { self.onPlaybackFinished?() }
            else { self.onPlaybackError?(TTSServiceError.synthesisFailed("音频未能播放至结尾")) }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        runOnMainActor {
            guard player === self.audioPlayer else { return }
            self.isPlaying = false
            self.onPlaybackError?(error ?? TTSServiceError.synthesisFailed("音频解码失败"))
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        runOnMainActor {
            guard utterance === self.activeUtterance else { return }
            self.activeUtterance = nil
            self.isSystemSpeechActive = false
            self.isPlaying = false
            self.onPlaybackError?(TTSServiceError.synthesisFailed("系统朗读被中断"))
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        runOnMainActor {
            // 旧 utterance 的完成回调直接丢弃（审计 P1：utterance identity）
            guard utterance === self.activeUtterance else { return }
            self.activeUtterance = nil
            self.isSystemSpeechActive = false
            self.systemSpeechStartTime = nil
            self.systemSpeechElapsedBeforePause = 0
            self.isPlaying = false
            self.onPlaybackFinished?()
        }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        let snap = self.speechGate.snapshot()
        Task { @MainActor in
            // 双重过滤：utterance identity（阻断旧 utterance 晚到） + 代际门（阻断 MainActor 排队期间状态变化）
            guard utterance === self.activeUtterance else { return }
            let current = self.speechGate.snapshot()
            guard snap.turn == current.turn, self.isSystemSpeechActive else { return }
            self.onSystemSpeechRange?(NSRange(location: snap.baseOffset + characterRange.location, length: characterRange.length))
        }
    }

#if DEBUG
    /// 测试专用：用当前活跃 utterance 走真实的 `willSpeakRange` delegate 入口。
    /// CI 的 iOS 模拟器可能没有系统语音输出信号，测试可借此确定性验证
    /// 基址换算、暂停/恢复代际门与停止后迟到回调过滤，不依赖真实音频回调时序。
    func simulateSystemSpeechRangeForTesting(_ characterRange: NSRange) {
        guard let utterance = activeUtterance else { return }
        speechSynthesizer(
            AVSpeechSynthesizer(),
            willSpeakRangeOfSpeechString: characterRange,
            utterance: utterance
        )
    }
#endif

    // MARK: - Remote Lockscreen Commands & Now Playing

    /// 播放器实际是否在出声（区别于 `isPlaying` 播放意图标志）。
    /// 中断/续播竞态下两者可能短暂不一致，锁屏状态以任一为真为准（见 NowPlayingRatePolicy）。
    private var isActuallyPlaying: Bool {
        if isSystemSpeechActive {
            return speechSynthesizer.isSpeaking && !speechSynthesizer.isPaused
        }
        if let queuePlayer {
            return queuePlayer.timeControlStatus == .playing
                || queuePlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
        }
        return audioPlayer?.isPlaying ?? false
    }

    func updateNowPlaying(
        title: String,
        author: String,
        chapterTitle: String,
        coverImage: UIImage? = nil,
        elapsedOverride: TimeInterval? = nil,
        durationOverride: TimeInterval? = nil
    ) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: author,
            MPMediaItemPropertyAlbumTitle: chapterTitle,
            MPNowPlayingInfoPropertyPlaybackRate: NowPlayingRatePolicy.rate(
                wantsPlayback: isPlaying,
                isActuallyPlaying: isActuallyPlaying,
                currentRate: currentRate
            ),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedOverride ?? currentTime,
            MPMediaItemPropertyPlaybackDuration: max(durationOverride ?? duration, 1.0)
        ]

        if let coverImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: coverImage.size) { _ in
                coverImage
            }
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func clearNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}
