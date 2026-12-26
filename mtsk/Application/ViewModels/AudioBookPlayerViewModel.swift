//
//  AudioBookPlayerViewModel.swift
//  mtsk
//
//  Created by Codex on 2026/8/15.
//

import AVFoundation
import Combine
import Foundation
import MediaPlayer

enum AudioPlaybackMode: String, CaseIterable, Identifiable {
    case listEndStop = "顺序播放"
    case listLoop = "列表循环"
    case singleLoop = "单曲循环"
    case random = "随机播放"

    var id: String { rawValue }

    var next: AudioPlaybackMode {
        switch self {
        case .listEndStop:
            return .listLoop
        case .listLoop:
            return .singleLoop
        case .singleLoop:
            return .random
        case .random:
            return .listEndStop
        }
    }

    var icon: String {
        switch self {
        case .listEndStop:
            return "arrow.right"
        case .listLoop:
            return "repeat"
        case .singleLoop:
            return "repeat.1"
        case .random:
            return "shuffle"
        }
    }
}

@MainActor
final class AudioBookPlayerViewModel: ObservableObject {
    @Published private(set) var chapters: [ChapterItem]
    @Published private(set) var currentChapter: ChapterItem
    @Published private(set) var isPlaying = false {
        didSet {
            guard isPlaying != oldValue else { return }
            if isPlaying {
                statsSession = ReadingSessionTracker.shared.begin(bookID: bookID, bookTitle: bookTitle, mediaType: .audiobook)
            } else if let session = statsSession {
                statsSession = nil
                Task { await ReadingSessionTracker.shared.end(session) }
            }
        }
    }
    private var statsSession: ReadingSessionTracker.Handle?
    @Published private(set) var isLoadingURL = false
    @Published private(set) var isLoadingChapters = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var errorMessage: String?
    @Published private(set) var accessFailure: SourceAccessFailure?
    @Published var playbackRate: Float = 1.0 {
        didSet {
            guard isPlaying else { return }
            player?.rate = playbackRate
        }
    }
    @Published private(set) var playbackMode: AudioPlaybackMode = .listEndStop
    /// 定时停止（与朗读共用选项；有声书没有「当前句」，界面只提供分钟和「播完本章」）。
    @Published private(set) var sleepTimerOption: ReadAloudSleepTimerOption = .off
    @Published private(set) var sleepTimerRemainingSeconds: Int?
    private var sleepTimer: Timer?

    let bookID: String
    let bookTitle: String
    let bookAuthor: String?
    let bookCoverURL: String?
    /// 书架页当前使用的本地封面（自定义封面或缓存文件）：播放页和悬浮胶囊与书架页同一张图。
    let bookCoverLocalPath: String?
    var artworkLoader: PlaybackArtworkLoader?
    private var artworkTask: Task<Void, Never>?
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private let bookDetailURL: String?
    private let fetchChapterContentUseCase: FetchChapterContentUseCase
    private let saveReadingProgressUseCase: SaveReadingProgressUseCase
    private let progressRepository: ProgressRepositoryProtocol?
    private let chapterListLoader: (() async throws -> [ChapterItem])?
    @Published private(set) var isPersistedBookshelfEntry: Bool
    @Published private(set) var isAddingToBookshelf = false
    /// 进度写入串行链：加入书架那次要等封面，期间的普通保存若先落库（时间戳更新），
    /// 数据库的 updated_at 守卫会把整条加入书架写入拒掉。排队后普通保存只会落在它之后。
    private var progressWriteTail: Task<Void, Never>?

    @Published private(set) var skipIntroSeconds: Double
    @Published private(set) var skipOutroSeconds: Double
    private let defaults: UserDefaults
    private var hasAppliedIntro = false
    private var didSkipTail = false
    private var player: AVPlayer?
    private let playerFactory: (AVPlayerItem) -> AVPlayer
    private let playerItemFactory: (AVURLAsset) -> AVPlayerItem
    private var playerItem: AVPlayerItem?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var failedEndObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private weak var diagnosticLogger: AppLogger?
    private nonisolated(unsafe) var backgroundObserver: NSObjectProtocol?
    private nonisolated(unsafe) var foregroundObserver: NSObjectProtocol?
    private let backgroundKeepAlive: BackgroundPlaybackKeepAlive
    /// 换章加载代际：旧请求失败不得释放新请求刚申请的后台保活。
    private var loadGeneration: UInt64 = 0
    private let playbackOwnership: PlaybackOwnership
    private let playbackClaim = PlaybackOwnership.Claim(kind: .audioBook, id: UUID())
    private nonisolated(unsafe) var ownershipObserver: NSObjectProtocol?
    private var playbackState = AudioBookPlaybackStateMachine()
    private var actualReadingGate = ActualReadingSessionGate()
    private var hasLeftPlayer: Bool { playbackState.hasLeftPlayer }
    private var isStarting = false
    private var hasReadResumeProgress = false
    private var pendingResumeTime: TimeInterval?
    private var isRestoringPosition = false
    private var hasConfiguredAudioSession = false
    private var loadTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?

    init(
        bookID: String,
        bookTitle: String,
        bookAuthor: String? = nil,
        bookCoverURL: String? = nil,
        bookCoverLocalPath: String? = nil,
        bookDetailURL: String? = nil,
        chapter: ChapterItem,
        chapters: [ChapterItem] = [],
        chapterListLoader: (() async throws -> [ChapterItem])? = nil,
        fetchChapterContentUseCase: FetchChapterContentUseCase,
        saveReadingProgressUseCase: SaveReadingProgressUseCase,
        progressRepository: ProgressRepositoryProtocol? = nil,
        isPersistedBookshelfEntry: Bool = true,
        playerFactory: ((AVPlayerItem) -> AVPlayer)? = nil,
        playerItemFactory: ((AVURLAsset) -> AVPlayerItem)? = nil,
        defaults: UserDefaults = .standard,
        playbackOwnership: PlaybackOwnership? = nil,
        backgroundKeepAlive: BackgroundPlaybackKeepAlive = BackgroundPlaybackKeepAlive(),
        diagnosticLogger: AppLogger? = nil
    ) {
        // 注入了播放器的（测试）用独立实例，避免并行用例互相让路。
        self.backgroundKeepAlive = backgroundKeepAlive
        self.diagnosticLogger = diagnosticLogger
        self.playbackOwnership = playbackOwnership
            ?? (playerFactory == nil ? .shared : PlaybackOwnership(notificationCenter: NotificationCenter()))
        self.bookID = bookID
        self.defaults = defaults
        self.skipIntroSeconds = AudioChapterSkipPolicy.seconds(defaults.double(forKey: "audio.skipIntro." + bookID))
        self.skipOutroSeconds = AudioChapterSkipPolicy.seconds(defaults.double(forKey: "audio.skipOutro." + bookID))
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.bookCoverURL = bookCoverURL
        self.bookCoverLocalPath = bookCoverLocalPath
        self.bookDetailURL = bookDetailURL
        let initialChapters = chapters.isEmpty ? [chapter] : chapters
        self.chapters = initialChapters
        self.currentChapter = Self.matchingChapter(for: chapter, in: initialChapters) ?? chapter
        self.chapterListLoader = chapterListLoader
        self.fetchChapterContentUseCase = fetchChapterContentUseCase
        self.saveReadingProgressUseCase = saveReadingProgressUseCase
        self.progressRepository = progressRepository
        self.isPersistedBookshelfEntry = isPersistedBookshelfEntry
        self.playerFactory = playerFactory ?? { AVPlayer(playerItem: $0) }
        self.playerItemFactory = playerItemFactory ?? { AVPlayerItem(asset: $0) }
        // 朗读或视频开始出声时让路。
        let claim = playbackClaim
        ownershipObserver = self.playbackOwnership.observeOtherClaims(excluding: { claim }) { [weak self] in
            guard let self else { return }
            // 缓冲中被接管也要同步收回播放意图，避免 readyToPlay 抢回出声权、
            // togglePlayPause 首次点击误判为暂停，或退后台误持保活任务。
            self.playbackState.yieldToOtherPlayback()
            if self.isPlaying {
                self.pausePlayback(preservingIntent: true)
            } else {
                self.releaseBackgroundGapSustain()
            }
        }
        if let backgroundName = AppLifecycleNotification.didEnterBackground {
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: backgroundName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.noteEnteredBackgroundForPlayback()
                }
            }
        }
        if let foregroundName = AppLifecycleNotification.willEnterForeground {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: foregroundName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.releaseBackgroundGapSustain()
                }
            }
        }
    }

    deinit {
        if let session = statsSession {
            Task { @MainActor in await ReadingSessionTracker.shared.end(session) }
        }
        artworkTask?.cancel()
        loadTask?.cancel()
        saveTask?.cancel()
        sleepTimer?.invalidate()
        if let ownershipObserver { NotificationCenter.default.removeObserver(ownershipObserver) }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        backgroundKeepAlive.end()
    }

    /// 结束播放会话并交还锁屏按键与音频会话。
    func leave() {
        actualReadingGate.invalidate()
        playbackState.leave()
        artworkTask?.cancel()
        artworkTask = nil
        nowPlayingArtwork = nil
        invalidateSleepTimer()
        loadTask?.cancel()
        loadTask = nil
        isLoadingURL = false
        removePlayerObservers()
        player?.pause()
        isPlaying = false
        playbackOwnership.removeRemoteCommands(for: playbackClaim)
        if playbackOwnership.current == playbackClaim || playbackOwnership.current == nil {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
            self.routeChangeObserver = nil
        }
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
            self.backgroundObserver = nil
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
            self.foregroundObserver = nil
        }
        hasConfiguredAudioSession = false
        playbackOwnership.releaseAndDeactivateSession(playbackClaim)
        releaseBackgroundGapSustain()
        AudioBookSessionStore.shared.clearIfMatching(self)
    }

    var hasLeftSession: Bool {
        hasLeftPlayer
    }

    var hasChapterListLoader: Bool {
        chapterListLoader != nil
    }

    var resolvedCurrentChapterID: String {
        Self.matchingChapter(for: currentChapter, in: chapters)?.id ?? currentChapter.id
    }

    func isCurrentChapter(_ chapter: ChapterItem) -> Bool {
        chapter.id == resolvedCurrentChapterID
    }

    var currentChapterOrdinal: Int {
        max(1, chapterIndex(for: currentChapter) + 1)
    }

    var chapterProgressFraction: Double {
        guard duration.isFinite, duration > 0, currentTime.isFinite else { return 0 }
        return min(1, max(0, currentTime / duration))
    }

    var canGoPrevious: Bool {
        previousChapter() != nil
    }

    var canGoNext: Bool {
        nextChapter() != nil
    }

    var currentChapterTitle: String {
        currentChapter.title
    }

    var currentTimeText: String {
        Self.timeText(currentTime)
    }

    var durationText: String {
        Self.timeText(duration)
    }

    private func activateAudioSessionIfNeeded() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        try? session.setActive(true)
        guard !hasConfiguredAudioSession else { return }
        hasConfiguredAudioSession = true

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let userInfo = notification.userInfo,
                  let rawType = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                return
            }
            Task { @MainActor in
                switch type {
                case .began:
                    self.playbackState.interruptionBegan(
                        isEffectivelyPlaying: self.isPlaying || self.pendingResumeTime != nil || self.isRestoringPosition
                    )
                    self.logDiagnostic("audioInterruptionBegan")
                    self.pausePlayback(preservingIntent: true)
                case .ended:
                    let shouldResumeOption = (userInfo[AVAudioSessionInterruptionOptionKey] as? UInt)
                        .map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
                    let action = self.playbackState.interruptionEnded(shouldResumeOption: shouldResumeOption)
                    self.logDiagnostic("audioInterruptionEnded")
                    switch action {
                    case .resume:
                        self.startPlayerPlaybackAutomatically()
                    case .stop:
                        break
                    case .ignore:
                        // 迟到结算已显式处理的中断：不改新播放意图。
                        break
                    }
                @unknown default:
                    break
                }
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason),
                  reason == .oldDeviceUnavailable else {
                return
            }
            Task { @MainActor in
                // 耳机摘下/断连：暂停且不自动外放。路由消失常伴随中断开始，
                // 但系统未必补发中断结束，清掉标志免得之后耳机续播被挡住。
                self.playbackState.routeUnavailable()
                self.logDiagnostic("audioRouteOldDeviceUnavailable")
                self.pausePlayback(preservingIntent: true)
            }
        }
    }

    private func logDiagnostic(_ event: String) {
        diagnosticLogger?.logRuntime(
            "[audioBook.\(event)] playing=\(isPlaying) wants=\(playbackState.wantsPlayback) interrupted=\(playbackState.interruption.isInterrupted)",
            category: "reader",
            level: .info
        )
    }

    private func setupRemoteCommands() {
        // Keep accepting Pause while the selected stream is buffering.
        if playbackState.shouldClaimOwnershipForRemoteCommands {
            playbackOwnership.claim(playbackClaim)
        }
        playbackOwnership.registerRemoteCommands(for: playbackClaim) { [weak self] command in
            guard let self else { return }
            self.logDiagnostic("remoteCommand.\(command)")
            switch command {
            case .play: self.resumePlayback()
            case .pause: self.pausePlayback()
            case .togglePlayPause: self.togglePlayPause()
            case .next: self.playNext()
            case .previous: self.playPrevious()
            case .seek(let position): self.seek(to: position)
            }
        }
    }

    private func updateNowPlayingInfo() {
        guard !hasLeftPlayer, playbackOwnership.current == playbackClaim else { return }
        if #available(iOS 16.1, *), playbackOwnership === PlaybackOwnership.shared {
            ListeningActivityController.shared.update(owner: playbackClaim, bookID: bookID, title: bookTitle,
                state: .init(chapter: currentChapter.title, playing: isPlaying, elapsed: currentTime,
                             duration: duration, rate: Double(playbackRate)))
        }
        loadNowPlayingArtworkIfNeeded()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentChapter.title,
            MPMediaItemPropertyAlbumTitle: bookTitle,
            MPMediaItemPropertyArtist: bookAuthor ?? bookTitle,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? playbackRate : 0
        ]
        info[MPMediaItemPropertyArtwork] = nowPlayingArtwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func loadNowPlayingArtworkIfNeeded() {
        guard artworkTask == nil, let artworkLoader,
              bookCoverURL?.isEmpty == false || bookCoverLocalPath?.isEmpty == false else { return }
        let sourceID = currentChapter.sourceID
        let coverURL = bookCoverURL
        let localPath = bookCoverLocalPath
        artworkTask = Task { [weak self] in
            let image = await artworkLoader(sourceID, coverURL, localPath)
            guard let self, !Task.isCancelled, !self.hasLeftPlayer, let image else { return }
            self.nowPlayingArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.updateNowPlayingInfo()
        }
    }

    private func resumePlayback() {
        // 用户明确续播（耳机/锁屏/界面）优先于残留中断标志：路由消失触发的
        // 中断可能没有结束通知，标志卡住会让续播被 startPlayerPlaybackAutomatically 挡掉。
        let outcome = playbackState.requestResume(
            hasPlayer: player != nil,
            playerOrItemFailed: playerItem?.status == .failed || player?.status == .failed,
            isLoadingURL: isLoadingURL
        )
        if outcome.clearedInterruption {
            logDiagnostic("resumeClearedInterruption")
        }
        switch outcome.action {
        case .ignore:
            return
        case .advanceToNextChapter:
            activateAudioSessionIfNeeded()
            playNext()
        case .waitForInFlightLoad:
            activateAudioSessionIfNeeded()
        case .loadChapter(let forceRefresh):
            activateAudioSessionIfNeeded()
            // 锁屏 Play 会先把 App 叫醒再进这个 Task；不先保活，取地址的请求会被挂起。
            sustainBackgroundGapIfNeeded()
            let generation = loadGeneration
            Task { [weak self] in
                guard let self, self.playbackState.canAutoPlay, !self.isLoadingURL,
                      self.loadGeneration == generation else { return }
                await self.loadCurrentChapter(forceRefresh: forceRefresh)
            }
        case .startPlayback:
            activateAudioSessionIfNeeded()
            startPlayerPlaybackAutomatically()
        }
    }

    func noteEnteredBackgroundForPlayback() {
        if playbackState.shouldSustainBackgroundGap(
            isLoadingURL: isLoadingURL,
            isWaitingToPlay: player?.timeControlStatus == .waitingToPlayAtSpecifiedRate,
            isPlaying: isPlaying,
            currentTime: currentTime,
            duration: duration
        ) {
            sustainBackgroundGapIfNeeded()
        } else if !playbackState.canAutoPlay {
            releaseBackgroundGapSustain()
        }
    }

    private func sustainBackgroundGapIfNeeded() {
        backgroundKeepAlive.beginIfNeeded(name: "mtsk.audiobook.gap")
    }

    private func releaseBackgroundGapSustain() {
        backgroundKeepAlive.end()
    }

    /// 首播、恢复、换章与循环都使用用户选择的倍速。
    private func startPlayerPlayback() {
        guard let player else { return }
        playbackOwnership.claim(playbackClaim)
        AudioBookSessionStore.shared.notePlaybackActivated(ifMatching: self)
        player.playImmediately(atRate: playbackRate)
        isPlaying = true
        updateNowPlayingInfo()
    }

    func start() async {
        guard !Task.isCancelled, !hasLeftPlayer, !isStarting, player == nil, !isLoadingURL else { return }
        isStarting = true
        defer { isStarting = false }
        errorMessage = nil
        accessFailure = nil
        let requestedChapterID = currentChapter.id
        var didMatchRequestedChapter = true
        if chapters.count <= 1, let chapterListLoader {
            isLoadingChapters = true
            defer { isLoadingChapters = false }
            do {
                let loaded = try await chapterListLoader()
                guard !Task.isCancelled, !hasLeftPlayer, currentChapter.id == requestedChapterID else { return }
                if !loaded.isEmpty {
                    chapters = loaded
                    if let matched = Self.matchingChapter(for: currentChapter, in: loaded) {
                        currentChapter = matched
                    } else if let firstReadable = loaded.first(where: { !$0.isVolume }) {
                        didMatchRequestedChapter = false
                        currentChapter = firstReadable
                    }
                }
            } catch {
                guard !Task.isCancelled, !hasLeftPlayer else { return }
                accessFailure = SourceAccessFailure.from(error)
                errorMessage = error.localizedDescription
                if !hasPlayableChapter { return }
            }
        }
        if !hasReadResumeProgress {
            let chapterID = currentChapter.id
            let progress = try? await progressRepository?.fetch(bookID: bookID)
            guard !Task.isCancelled, !hasLeftPlayer else { return }
            hasReadResumeProgress = true
            guard currentChapter.id == chapterID else { return }
            if let progress, progress.bookID == bookID, progress.offset.isFinite, progress.offset > 0 {
                let normalizedProgressURL = normalizedChapterURLMatchText(progress.chapterURL)
                let normalizedCurrentURL = normalizedChapterURLMatchText(currentChapter.url)
                let matchesURL = !progress.chapterURL.isEmpty && (
                    progress.chapterURL == currentChapter.url ||
                    (!normalizedProgressURL.isEmpty && normalizedProgressURL == normalizedCurrentURL)
                )
                let matchesChapterID = progress.locator?.chapterID == chapterID ||
                    (didMatchRequestedChapter && progress.locator?.chapterID == requestedChapterID)
                if matchesURL || matchesChapterID {
                    pendingResumeTime = progress.offset
                    currentTime = progress.offset
                }
            }
        }
        guard !Task.isCancelled, !hasLeftPlayer, player == nil, !isLoadingURL else { return }
        await loadCurrentChapter()
    }

    func reloadChapterList() async {
        guard !hasLeftPlayer, !isLoadingChapters, let chapterListLoader else { return }
        isLoadingChapters = true
        defer { isLoadingChapters = false }
        do {
            let loaded = try await chapterListLoader()
            guard !hasLeftPlayer, !loaded.isEmpty else { return }
            chapters = loaded
            if let matched = Self.matchingChapter(for: currentChapter, in: loaded) {
                currentChapter = matched
            }
        } catch {
            if chapters.count <= 1 {
                accessFailure = SourceAccessFailure.from(error)
                errorMessage = error.localizedDescription
            }
        }
    }

    func adoptChaptersIfNeeded(_ candidateChapters: [ChapterItem]) {
        guard chapters.count <= 1, candidateChapters.count > 1 else { return }
        chapters = candidateChapters
        if let matched = Self.matchingChapter(for: currentChapter, in: candidateChapters) {
            currentChapter = matched
        }
    }

    func selectChapter(_ chapter: ChapterItem, restartingCurrent: Bool = false) {
        guard !hasLeftPlayer else { return }
        playbackState.clearNextChapterResume()
        if (chapter.id == currentChapter.id || chapter.id == resolvedCurrentChapterID), player != nil {
            if restartingCurrent {
                playbackState.resetStreamAutoRefresh()
                seek(to: AudioChapterSkipPolicy.interval(duration: duration, intro: skipIntroSeconds, outro: skipOutroSeconds)?.lowerBound ?? 0)
                resumePlayback()
            }
            return
        }
        guard playbackState.beginChapterSwitch() else { return }
        pausePlayback(preservingIntent: true)
        removePlayerObservers()
        player = nil
        playerItem = nil
        pendingResumeTime = nil
        isRestoringPosition = false
        currentChapter = chapter
        currentTime = 0
        duration = 0
        errorMessage = nil
        accessFailure = nil
        // pausePlayback 会交还保活；换章取流期间没有声音，必须重新申请。
        sustainBackgroundGapIfNeeded()
        Task { [weak self] in
            await self?.loadCurrentChapter()
        }
    }

    /// 明确暂停（悬浮胶囊「关闭」先暂停、可撤销）。与 togglePlayPause 不同：取流中也只会暂停，不会反向起播。
    func pause() {
        pausePlayback()
    }

    /// 撤销关闭后接着播。
    func resume() {
        resumePlayback()
    }

    func togglePlayPause() {
        switch playbackState.resolveTogglePlayPause(
            hasError: errorMessage != nil,
            isPlaying: isPlaying,
            isLoadingURL: isLoadingURL,
            hasPendingResumeTime: pendingResumeTime != nil,
            isRestoringPosition: isRestoringPosition
        ) {
        case .pause:
            pausePlayback()
        case .resume:
            resumePlayback()
        }
    }

    func playNext() {
        switch playbackMode {
        case .singleLoop:
            seek(to: AudioChapterSkipPolicy.interval(duration: duration, intro: skipIntroSeconds, outro: skipOutroSeconds)?.lowerBound ?? 0)
            resumePlayback()
        case .random:
            guard let next = randomNextChapter() else {
                pausePlayback()
                return
            }
            selectChapter(next, restartingCurrent: true)
        case .listLoop:
            if let next = nextChapter() {
                selectChapter(next)
            } else if let first = chapters.first(where: { !$0.isVolume }) {
                selectChapter(first, restartingCurrent: true)
            } else {
                pausePlayback()
            }
        case .listEndStop:
            guard let next = nextChapter() else {
                pausePlayback()
                if #available(iOS 16.1, *), playbackOwnership === PlaybackOwnership.shared {
                    ListeningActivityController.shared.finish(owner: playbackClaim)
                }
                return
            }
            selectChapter(next)
        }
    }

    func playPrevious() {
        guard let previous = previousChapter() else { return }
        selectChapter(previous)
    }

    func cyclePlaybackMode() {
        playbackMode = playbackMode.next
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        guard time.isFinite else { return }
        playbackState.clearNextChapterResume()
        pendingResumeTime = nil
        hasAppliedIntro = true
        let clamped = max(0, min(time, duration > 0 ? duration : time))
        didSkipTail = AudioChapterSkipPolicy.tailHandledAfterSeek(
            to: clamped, duration: duration, intro: skipIntroSeconds, outro: skipOutroSeconds)
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        currentTime = clamped
        updateNowPlayingInfo()
    }

    func setSkipTimes(intro: Double, outro: Double) {
        skipIntroSeconds = AudioChapterSkipPolicy.seconds(intro)
        skipOutroSeconds = AudioChapterSkipPolicy.seconds(outro)
        defaults.set(skipIntroSeconds, forKey: "audio.skipIntro." + bookID)
        defaults.set(skipOutroSeconds, forKey: "audio.skipOutro." + bookID)
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        updateNowPlayingInfo()
    }

    /// 快退 / 快进：以当前位置为准，由 `seek(to:)` 夹在 0…时长之间。
    func skip(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    // MARK: - 定时停止

    func setSleepTimer(_ option: ReadAloudSleepTimerOption) {
        invalidateSleepTimer()
        // 有声书没有「当前句」：这一项按关闭处理。
        let option: ReadAloudSleepTimerOption = option == .endOfSegment ? .off : option
        sleepTimerOption = option
        switch option {
        case .off, .endOfSegment, .endOfChapter:
            sleepTimerRemainingSeconds = nil
        case .minutes15, .minutes30, .minutes60:
            sleepTimerRemainingSeconds = option.rawValue * 60
            sleepTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tickSleepTimer() }
            }
        }
    }

    /// 计时器每秒调用一次；到点暂停（不结束会话，迷你播放条上可以接着听）。
    func tickSleepTimer() {
        guard let remaining = sleepTimerRemainingSeconds else { return }
        if remaining <= 1 {
            clearSleepTimer()
            pausePlayback()
        } else {
            sleepTimerRemainingSeconds = remaining - 1
        }
    }

    /// 章末或到达片尾跳过点时调用：设了「播完本章」就停在这里，返回 true 表示不再自动切章。
    private func stopAtChapterEndIfRequested() -> Bool {
        guard sleepTimerOption == .endOfChapter else { return false }
        clearSleepTimer()
        playbackState.markStopAtChapterEnd()
        pausePlayback(preservingIntent: true)
        return true
    }

    private func clearSleepTimer() {
        invalidateSleepTimer()
        sleepTimerOption = .off
        sleepTimerRemainingSeconds = nil
    }

    private func invalidateSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = nil
    }

    private var hasPlayableChapter: Bool {
        !currentChapter.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func captureProgressLocator(at eventTime: Date = Date()) -> ReaderLocator? {
        guard hasPlayableChapter else { return nil }
        let chapter = currentChapter
        return ReaderLocator.legacy(
            bookID: bookID,
            sourceID: chapter.sourceID,
            chapterID: chapter.id,
            chapterURL: chapter.url,
            chapterTitle: chapter.title,
            chapterIndex: chapter.index,
            offset: currentTime,
            updatedAt: eventTime
        )
    }

    func captureExitProgressLocator(at eventTime: Date = Date()) -> ReaderLocator? {
        guard actualReadingGate.invalidateCapturingProgressSaveSource() == .actualReading else { return nil }
        return captureProgressLocator(at: eventTime)
    }

    func saveProgress(
        notifyBookshelf: Bool = false,
        readingUpdateSource: LastActualReadingUpdateSource = .actualReading,
        exitLocator: ReaderLocator? = nil
    ) async {
        let locator: ReaderLocator
        if let exitLocator {
            locator = exitLocator
        } else {
            guard hasPlayableChapter,
                  !hasLeftPlayer,
                  actualReadingGate.canRecordProgressSave(source: readingUpdateSource) else { return }
            // 开书后马上退出时，目录/进度仍可能在读取，不能用初始的零秒覆盖旧记录。
            if progressRepository != nil, !hasReadResumeProgress || (isStarting && player == nil) { return }
            guard let captured = captureProgressLocator(at: Date()) else { return }
            locator = captured
        }
        let wasInBookshelf = isPersistedBookshelfEntry
        let belongsToShelf = wasInBookshelf || defaults.bool(forKey: "bs_autoAddOnRead")
        do {
            try await persistProgress(locator: locator, isInBookshelf: belongsToShelf, shouldCacheCover: false)
            // 退场保存只落盘旧会话的最终播放位置，不再重新写入实际阅读记录抢占新会话。
            if exitLocator == nil, !hasLeftPlayer, actualReadingGate.canRecordProgressSave(source: readingUpdateSource) {
                LastActualReadingStore.shared.record(
                    bookID: bookID,
                    sourceID: locator.sourceID,
                    mediaKind: "audio",
                    isLocal: false,
                    lastReadAt: locator.updatedAt,
                    source: readingUpdateSource
                )
            }
            // 数据库对书架标记只升不降，这里也只升不降：并发的加入书架不会被旧保存冲掉。
            if belongsToShelf {
                isPersistedBookshelfEntry = true
                if !wasInBookshelf || notifyBookshelf {
                    BookshelfChangeEvent.post(
                        !wasInBookshelf ? .bookUpserted(bookID: bookID) : .progressUpdated(bookID: bookID)
                    )
                }
            }
        } catch {
            errorMessage = "播放进度保存失败：\(error.localizedDescription)"
        }
    }

    /// 试看转入书架：用当前章节与播放位置写一次带书架标记的进度。
    func addToBookshelf() async throws {
        guard !isAddingToBookshelf, !isPersistedBookshelfEntry else { return }
        guard let locator = captureProgressLocator() else {
            throw ReaderError.storageFailure("章节还在加载，请稍后再加入书架。")
        }
        isAddingToBookshelf = true
        defer { isAddingToBookshelf = false }
        try await persistProgress(locator: locator, isInBookshelf: true, shouldCacheCover: true)
        isPersistedBookshelfEntry = true
        BookshelfChangeEvent.post(.bookUpserted(bookID: bookID))
    }

    private func persistProgress(locator: ReaderLocator, isInBookshelf: Bool, shouldCacheCover: Bool) async throws {
        let previous = progressWriteTail
        let write = Task { @MainActor [weak self] in
            await previous?.value
            try await self?.writeProgress(locator: locator, isInBookshelf: isInBookshelf, shouldCacheCover: shouldCacheCover)
        }
        progressWriteTail = Task { _ = try? await write.value }
        try await write.value
    }

    private func writeProgress(locator: ReaderLocator, isInBookshelf: Bool, shouldCacheCover: Bool) async throws {
        try await saveReadingProgressUseCase.execute(
            bookID: bookID,
            bookTitle: bookTitle,
            bookAuthor: bookAuthor,
            coverURL: bookCoverURL,
            chapterURL: locator.chapterURL,
            chapterTitle: locator.chapterTitle,
            offset: locator.scrollOffset,
            locator: locator,
            isInBookshelf: isInBookshelf,
            updatedAt: locator.updatedAt,
            shouldCacheCover: shouldCacheCover
        )
    }

    func makeAuthRecoveryTicket() -> AudioBookPlaybackStateMachine.AuthRecoveryTicket {
        playbackState.makeAuthRecoveryTicket(chapterID: currentChapter.id)
    }

    func retry() {
        guard playbackState.beginExplicitRetry() else { return }
        let expectedGeneration = playbackState.intentGeneration
        Task { [weak self] in
            guard let self,
                  self.playbackState.intentGeneration == expectedGeneration,
                  self.playbackState.canAutoPlay else { return }
            _ = await self.performRetryLoad()
        }
    }

    @discardableResult
    func retryAfterAuthentication(
        ticket: AudioBookPlaybackStateMachine.AuthRecoveryTicket
    ) async -> AuthResumeOutcome {
        guard playbackState.beginAuthRecovery(ticket: ticket, currentChapterID: currentChapter.id) else {
            return .skipped
        }
        return await performRetryLoad() ? .resumed : .failed
    }

    private func performRetryLoad() async -> Bool {
        errorMessage = nil
        accessFailure = nil
        if !hasPlayableChapter {
            isStarting = false
            await start()
        } else {
            await loadCurrentChapter(forceRefresh: true)
        }
        return errorMessage == nil && accessFailure == nil
    }

    private func loadCurrentChapter(forceRefresh: Bool = false) async {
        loadTask?.cancel()
        if forceRefresh {
            playbackState.markFreshStreamRequired()
            if player != nil {
                pendingResumeTime = pendingResumeTime ?? currentTime
                pausePlayback(preservingIntent: true)
                removePlayerObservers()
                player = nil
                playerItem = nil
                isRestoringPosition = false
            }
        }
        loadGeneration &+= 1
        let generation = loadGeneration
        sustainBackgroundGapIfNeeded()
        isLoadingURL = true
        errorMessage = nil
        accessFailure = nil
        let chapter = currentChapter
        let context = bookContext(for: chapter)
        let nextURL = nextChapter()?.url

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let output = try await fetchChapterContentUseCase.execute(
                    sourceID: chapter.sourceID,
                    chapterURL: chapter.url,
                    nextChapterURL: nextURL,
                    forceRefresh: forceRefresh,
                    chapterTitle: chapter.title,
                    bookContext: context,
                    chapterVariables: chapter.ruleVariables,
                    validateReadability: false
                )
                try Task.checkCancellation()
                guard self.loadGeneration == generation else { return }
                let stream = try Self.audioStream(from: output.0, chapterURL: chapter.url)
                self.playAudio(url: stream.url, headers: stream.headers)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.loadGeneration == generation else { return }
                self.isLoadingURL = false
                self.accessFailure = SourceAccessFailure.from(error)
                self.errorMessage = error.localizedDescription
                self.releaseBackgroundGapSustain()
            }
        }
        loadTask = task
        await task.value
    }

    /// 正文就是音频地址，与视频同一套写法（香色 `{url, httpHeaders}`、Legado `url,{"headers":…}`、纯地址）。
    /// 先认原文（JSON 里的请求头没被净化掉），认不出再用净化后的正文。不补 Referer：这里没有去掉它重试的兜底。
    nonisolated static func audioStream(from content: ChapterContentModel, chapterURL: String) throws -> VideoStream {
        let base = content.finalURL ?? chapterURL
        let candidates = [content.rawContent, content.cleanContent].filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        for candidate in candidates {
            if let stream = try? ResolveVideoStreamUseCase.stream(
                content: candidate, baseURL: base, sourceHeaders: [:], cookies: { _ in [] }
            ) {
                return stream
            }
        }
        throw ReaderError.parserFailure("未获取到有效的音频地址")
    }

    private func playAudio(url: URL, headers: [String: String], retryAsMP3: Bool = false) {
        guard !hasLeftPlayer else {
            releaseBackgroundGapSustain()
            return
        }
        pausePlayback(preservingIntent: true)
        // 新条目还在缓冲，pause 刚刚交还的保活要立刻拿回来。
        sustainBackgroundGapIfNeeded()
        removePlayerObservers()
        activateAudioSessionIfNeeded()
        setupRemoteCommands()

        var options: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": headers]
        if retryAsMP3, #available(iOS 17.0, *) {
            options[AVURLAssetOverrideMIMETypeKey] = "audio/mpeg"
        }
        let item = playerItemFactory(AVURLAsset(url: url, options: options))
        let newPlayer = playerFactory(item)
        playerItem = item
        player = newPlayer
        playbackState.markStreamLoaded()
        hasAppliedIntro = false
        didSkipTail = false
        isLoadingURL = false

        statusObservation = item.observe(\.status, options: [.new]) { [weak self, weak newPlayer] item, _ in
            Task { @MainActor in
                guard let self, let newPlayer, self.playerItem == item, self.player === newPlayer else { return }
                switch item.status {
                case .readyToPlay:
                    let seconds = item.duration.seconds
                    if seconds.isFinite, seconds > 0 {
                        self.duration = seconds
                    }
                    self.applyInitialPositionIfReady()
                    self.isLoadingURL = false
                    self.startPlayerPlaybackAutomatically()
                case .failed:
                    // 部分有声源把 MP3 标为 video/mp4。仅在首次解析格式失败时重试一次，
                    // 仍使用原地址和请求头，并尊重切章、暂停和离开播放器的操作。
                    if #available(iOS 17.0, *), !retryAsMP3, self.playbackState.canAutoPlay,
                       let failure = item.error as NSError?, failure.domain == AVFoundationErrorDomain,
                       [AVError.Code.fileFailedToParse.rawValue, AVError.Code.fileFormatNotRecognized.rawValue].contains(failure.code) {
                        self.playAudio(url: url, headers: headers, retryAsMP3: true)
                        return
                    }
                    self.handlePlaybackFailure(item.error?.localizedDescription ?? "音频加载失败", item: item, failedPlayer: newPlayer)
                default:
                    break
                }
            }
        }

        timeObserver = newPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self, weak item] time in
            Task { @MainActor in
                guard let self, let item, self.playerItem === item, time.seconds.isFinite else { return }
                if self.pendingResumeTime == nil, !self.isRestoringPosition {
                    self.currentTime = max(0, time.seconds)
                }
                let duration = item.duration.seconds
                if duration.isFinite, duration > 0 { self.duration = duration }
                self.refreshAudiobookGapSustain()
                self.applyInitialPositionIfReady()
                self.updateNowPlayingInfo()
                if self.isPlaying, !self.didSkipTail,
                   AudioChapterSkipPolicy.shouldSkipTail(time: self.currentTime, duration: self.duration,
                       intro: self.skipIntroSeconds, outro: self.skipOutroSeconds) {
                    self.didSkipTail = true
                    if self.stopAtChapterEndIfRequested() { return }
                    self.sustainBackgroundGapIfNeeded()
                    self.playNext()
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            let handleEnd: @MainActor () -> Void = {
                guard let self, let item, self.playerItem === item,
                      self.playbackState.canAutoPlay else { return }
                // 不能再 hop 到 Task：回到 run loop 之前进程可能已被挂起，下一章永远不会加载。
                if self.stopAtChapterEndIfRequested() { return }
                self.sustainBackgroundGapIfNeeded()
                self.isPlaying = false
                self.playNext()
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(handleEnd)
            } else {
                Task { @MainActor in
                    handleEnd()
                }
            }
        }

        failedEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item, weak newPlayer] notification in
            let handleFailedEnd: @MainActor () -> Void = {
                guard let self, let item, let newPlayer, self.playerItem === item, self.player === newPlayer, !self.hasLeftPlayer else { return }
                let failure = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error) ?? item.error
                self.handlePlaybackFailure(failure?.localizedDescription ?? "音频播放中断", item: item, failedPlayer: newPlayer)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(handleFailedEnd)
            } else {
                Task { @MainActor in
                    handleFailedEnd()
                }
            }
        }

        timeControlObservation = newPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, self.player === player else { return }
                if status == .waitingToPlayAtSpecifiedRate, self.playbackState.canAutoPlay {
                    self.sustainBackgroundGapIfNeeded()
                } else if status == .playing {
                    self.refreshAudiobookGapSustain()
                    self.confirmActualAudioReadingIfPlaying()
                }
            }
        }

        startPlayerPlaybackAutomatically()
    }

    func confirmActualAudioReadingIfPlaying(eventTime: Date = Date()) {
        guard !hasLeftPlayer, hasPlayableChapter,
              let confirmedTime = actualReadingGate.confirmActualReading(eventTime: eventTime) else { return }
        LastActualReadingStore.shared.record(
            bookID: bookID,
            sourceID: currentChapter.sourceID,
            mediaKind: "audio",
            isLocal: false,
            lastReadAt: confirmedTime,
            source: .actualReading
        )
    }

    /// 缓冲完成、换章加载完成这类自动起播：页面已离开或刚给别的播放方让路时不起播。
    private func startPlayerPlaybackAutomatically() {
        guard playbackState.canAutoPlay else {
            releaseBackgroundGapSustain()
            return
        }
        guard pendingResumeTime == nil, !isRestoringPosition, !isPlaying else { return }
        startPlayerPlayback()
    }

    private func applyInitialPositionIfReady() {
        guard !hasAppliedIntro, let player, let item = playerItem, item.status == .readyToPlay,
              pendingResumeTime != nil || duration > 0 else { return }
        hasAppliedIntro = true
        let intro = AudioChapterSkipPolicy.interval(duration: duration,
            intro: skipIntroSeconds, outro: skipOutroSeconds)?.lowerBound ?? 0
        let requested = max(pendingResumeTime ?? currentTime, intro)
        let position = duration > 0 ? min(duration, requested) : requested
        let needsSeek = pendingResumeTime != nil || currentTime < intro
        pendingResumeTime = nil
        guard needsSeek, position > 0 else { return }
        currentTime = position
        didSkipTail = AudioChapterSkipPolicy.tailHandledAfterSeek(
            to: position, duration: duration, intro: skipIntroSeconds, outro: skipOutroSeconds)
        isRestoringPosition = true
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item, self.playerItem === item else { return }
                self.isRestoringPosition = false
                self.updateNowPlayingInfo()
                self.startPlayerPlaybackAutomatically()
            }
        }
    }

    /// 播放条目失败：先自动 forceRefresh 重取一次新地址（缓存的签名地址可能已过期），
    /// 同一章新条目第二次失败、或用户已暂停/离开/让路/被中断时才报错等手动重试。
    /// 同一旧条目的重复失败通知合并忽略；刷新任务执行前复验失败的播放器/条目、
    /// 章节世代与当前意图，排队后切章/暂停/离开的过期任务不执行。
    private func handlePlaybackFailure(_ message: String, item: AVPlayerItem, failedPlayer: AVPlayer) {
        let chapterKey = currentChapter.sourceID + "|" + currentChapter.url
        switch playbackState.handlePlaybackFailure(
            chapterKey: chapterKey,
            playerID: ObjectIdentifier(failedPlayer).hashValue,
            itemID: ObjectIdentifier(item).hashValue,
            generation: loadGeneration
        ) {
        case .ignoreDuplicate:
            return
        case .fail:
            markPlaybackFailed(message)
        case .refresh:
            guard let pending = playbackState.pendingAutoRefresh else {
                markPlaybackFailed(message)
                return
            }
            sustainBackgroundGapIfNeeded()
            Task { [weak self] in
                guard let self else { return }
                let chapterKey = self.currentChapter.sourceID + "|" + self.currentChapter.url
                guard self.playbackState.validatePendingRefresh(
                    pending,
                    chapterKey: chapterKey,
                    playerID: self.player.map { ObjectIdentifier($0).hashValue },
                    itemID: self.playerItem.map { ObjectIdentifier($0).hashValue },
                    generation: self.loadGeneration
                ) else { return }
                await self.loadCurrentChapter(forceRefresh: true)
            }
        }
    }

    private func markPlaybackFailed(_ message: String) {
        playbackState.markPlaybackFailed()
        pausePlayback(preservingIntent: true)
        isLoadingURL = false
        errorMessage = message
    }

    private func pausePlayback(preservingIntent: Bool = false) {
        playbackState.pause(preservingIntent: preservingIntent)
        player?.pause()
        isPlaying = false
        updateNowPlayingInfo()
        scheduleProgressSave()
        releaseBackgroundGapSustain()
    }

    /// 出声后续命交给 audio 后台模式；只在章尾或缓冲空隙持有后台任务。
    private func refreshAudiobookGapSustain() {
        guard isPlaying, playbackState.canAutoPlay else { return }
        if BackgroundPlaybackKeepAlive.shouldSustainDuringPlayback(currentTime: currentTime, duration: duration) {
            sustainBackgroundGapIfNeeded()
        } else if currentTime > 0 {
            releaseBackgroundGapSustain()
        }
    }

    private func removePlayerObservers() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        if let failedEndObserver {
            NotificationCenter.default.removeObserver(failedEndObserver)
        }
        failedEndObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
    }

    private func scheduleProgressSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            await self?.saveProgress()
        }
    }

    private func randomNextChapter() -> ChapterItem? {
        let readable = chapters.filter { !$0.isVolume }
        guard readable.count > 1 else { return readable.first }
        let currentID = currentChapter.id
        let candidates = readable.filter { $0.id != currentID }
        guard !candidates.isEmpty else { return nil }
        return candidates.randomElement()
    }

    private func nextChapter() -> ChapterItem? {
        let index = chapterIndex(for: currentChapter)
        var cursor = index + 1
        while cursor < chapters.count {
            if !chapters[cursor].isVolume {
                return chapters[cursor]
            }
            cursor += 1
        }
        return nil
    }

    private func previousChapter() -> ChapterItem? {
        let index = chapterIndex(for: currentChapter)
        var cursor = index - 1
        while cursor >= 0 {
            if !chapters[cursor].isVolume {
                return chapters[cursor]
            }
            cursor -= 1
        }
        return nil
    }

    private func chapterIndex(for chapter: ChapterItem) -> Int {
        if let matched = Self.matchingChapter(for: chapter, in: chapters),
           let index = chapters.firstIndex(where: { $0.id == matched.id }) {
            return index
        }
        return 0
    }

    nonisolated static func matchingChapter(for target: ChapterItem, in chapters: [ChapterItem]) -> ChapterItem? {
        guard !chapters.isEmpty else { return nil }
        if let exact = chapters.first(where: { !$0.isVolume && $0.id == target.id }) {
            return exact
        }

        let targetNormalizedURL = normalizedChapterURLMatchText(target.url)
        if !targetNormalizedURL.isEmpty {
            if let exactRawURL = chapters.first(where: { !$0.isVolume && $0.url == target.url }) {
                return exactRawURL
            }
            if let normalizedURLMatch = chapters.first(where: {
                !$0.isVolume && normalizedChapterURLMatchText($0.url) == targetNormalizedURL
            }) {
                return normalizedURLMatch
            }
        }

        let trimmedTitle = target.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            if let sameIndexAndTitle = chapters.first(where: {
                !$0.isVolume && $0.index == target.index && $0.title.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedTitle
            }) {
                return sameIndexAndTitle
            }
            if let exactTitle = chapters.first(where: {
                !$0.isVolume && $0.title.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedTitle
            }) {
                return exactTitle
            }
            let displayTargetTitle = ChapterCatalogSnapshot.displayTitle(trimmedTitle)
            if !displayTargetTitle.isEmpty,
               let displayMatch = chapters.first(where: {
                   !$0.isVolume && ChapterCatalogSnapshot.displayTitle($0.title) == displayTargetTitle
               }) {
                return displayMatch
            }
        }

        if let byIndex = chapters.first(where: { !$0.isVolume && $0.index == target.index }) {
            return byIndex
        }
        return chapters.first(where: { $0.id == target.id })
    }

    private func bookContext(for chapter: ChapterItem) -> [String: String] {
        let detailURL = bookDetailURL
            ?? chapter.detailUrl
            ?? ReadingDataHealth.detailURL(from: bookID)
            ?? ""
        let title = bookTitle
        var context = [
            "bookUrl": detailURL,
            "url": detailURL,
            "tocUrl": detailURL,
            "bookName": title,
            "name": title,
            "title": title
        ]
        if let author = bookAuthor?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            context["author"] = author
        }
        if let cover = bookCoverURL?.trimmingCharacters(in: .whitespacesAndNewlines), !cover.isEmpty {
            context["coverUrl"] = cover
            context["cover"] = cover
        }
        return context.filter { !$0.value.isEmpty }
    }

    var sourceActionBookContext: [String: String] {
        var context = bookContext(for: currentChapter)
        if let baseURL = currentChapter.baseUrl, !baseURL.isEmpty {
            context["chapterBaseUrl"] = baseURL
            if baseURL.hasPrefix("data:catalogUrl;") { context["tocUrl"] = baseURL }
        }
        context["type"] = "1"
        return context
    }

    private static func timeText(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else { return "00:00" }
        let totalSeconds = Int(time.rounded())
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}
