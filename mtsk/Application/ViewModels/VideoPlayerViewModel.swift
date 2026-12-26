//
//  VideoPlayerViewModel.swift
//  mtsk
//
//  视频源的原生播放：每集取正文得到地址，`AVURLAsset`（请求头 + 本书源 Cookie）→ `AVPlayer`。
//  对齐香色 `VideoReadPlayerCon`：选集即换 item；播完自动下一集；倍速对整段生效。
//  每集记住播放位置（UserDefaults，按书），回到同一集从上次的位置续播；书架进度记到当前集。
//

import AVFoundation
import Combine
import Foundation

@MainActor
final class VideoPlayerViewModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case resolving
        case buffering
        case playing
        case paused
        case ended
        case failed(String)
    }

    static let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    @Published private(set) var chapters: [ChapterItem]
    @Published private(set) var currentChapter: ChapterItem
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var bufferedTime: TimeInterval = 0
    @Published private(set) var videoSize: CGSize = .zero
    @Published var rate: Float = 1.0 {
        didSet {
            guard oldValue != rate else { return }
            defaults.set(rate, forKey: Self.rateKey)
            if player.timeControlStatus != .paused { player.rate = effectiveRate }
        }
    }
    /// 长按临时倍速（松手恢复），不改记忆的倍速。
    @Published private(set) var isBoosting = false

    let player: AVPlayer
    let bookTitle: String
    let sourceName: String?
    /// 网页兜底（站点页面），取不到地址时给用户「网页打开」。
    let webFallback: VideoReaderRoute?

    let bookID: String
    private let bookAuthor: String?
    private let bookCoverURL: String?
    private let bookDetailURL: String?
    private let resolveStream: (ChapterItem, String?, [String: String], Bool) async throws -> VideoStream
    private let chapterListLoader: (() async throws -> [ChapterItem])?
    private let saveReadingProgressUseCase: SaveReadingProgressUseCase?
    @Published private(set) var isPersistedBookshelfEntry: Bool
    @Published private(set) var isAddingToBookshelf = false
    @Published private(set) var accessFailure: SourceAccessFailure?
    /// 进度写入串行链：加入书架那次要等封面，期间的普通保存若先落库（时间戳更新），
    /// 数据库的 updated_at 守卫会把整条加入书架写入拒掉。排队后普通保存只会落在它之后。
    private var progressWriteTail: Task<Void, Never>?
    private let defaults: UserDefaults

    private var loadTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var itemObservations: [NSKeyValueObservation] = []
    private var statusObservation: NSKeyValueObservation?
    private let playbackOwnership: PlaybackOwnership
    private let playbackClaim = PlaybackOwnership.Claim(kind: .video, id: UUID())
    private var ownershipObserver: NSObjectProtocol?
    private var endObserver: NSObjectProtocol?
    private var didRetryWithRefresh = false
    private var pendingSeek: TimeInterval?
    private var lastPositionSave = Date.distantPast
    private var isStopped = false
    private var actualReadingGate = ActualReadingSessionGate()
    private var currentStream: VideoStream?

    init(
        bookID: String,
        bookTitle: String,
        bookAuthor: String? = nil,
        bookCoverURL: String? = nil,
        bookDetailURL: String? = nil,
        sourceName: String? = nil,
        chapter: ChapterItem,
        chapters: [ChapterItem] = [],
        chapterListLoader: (() async throws -> [ChapterItem])? = nil,
        webFallback: VideoReaderRoute? = nil,
        saveReadingProgressUseCase: SaveReadingProgressUseCase? = nil,
        isPersistedBookshelfEntry: Bool = true,
        defaults: UserDefaults = .standard,
        player: AVPlayer = AVPlayer(),
        playbackOwnership: PlaybackOwnership? = nil,
        resolveStream: @escaping (ChapterItem, String?, [String: String], Bool) async throws -> VideoStream
    ) {
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.bookCoverURL = bookCoverURL
        self.bookDetailURL = bookDetailURL
        self.sourceName = sourceName
        self.currentChapter = chapter
        self.chapters = chapters.isEmpty ? [chapter] : chapters
        self.chapterListLoader = chapterListLoader
        self.webFallback = webFallback
        self.saveReadingProgressUseCase = saveReadingProgressUseCase
        self.isPersistedBookshelfEntry = isPersistedBookshelfEntry
        self.defaults = defaults
        self.player = player
        self.playbackOwnership = playbackOwnership ?? .shared
        self.resolveStream = resolveStream
        let stored = defaults.float(forKey: Self.rateKey)
        self.rate = Self.rates.contains(stored) ? stored : 1.0
        // 网络流不等缓冲满再起播，起播更快；卡顿由 timeControlStatus 反映。
        player.automaticallyWaitsToMinimizeStalling = true
        observePlayer()
        // 朗读或有声书开始出声时让路。
        let claim = playbackClaim
        ownershipObserver = self.playbackOwnership.observeOtherClaims(excluding: { claim }) { [weak self] in
            self?.player.pause()
        }
    }

    deinit {
        loadTask?.cancel()
        if let ownershipObserver { NotificationCenter.default.removeObserver(ownershipObserver) }
    }

    // MARK: - 派生状态

    var episodes: [ChapterItem] { chapters.filter { !$0.isVolume } }

    /// 选集格子里的短名：去掉所有集共有的前缀（线路名之类，如「超清2：」），只留区分各集的部分。
    func episodeLabel(_ episode: ChapterItem) -> String {
        let prefix = sharedEpisodePrefix
        guard !prefix.isEmpty, episode.title.hasPrefix(prefix), episode.title.count > prefix.count else { return episode.title }
        return String(episode.title.dropFirst(prefix.count))
    }

    private var sharedEpisodePrefix: String {
        if let cached = cachedPrefix, cached.count == chapters.count { return cached.prefix }
        let prefix = Self.sharedPrefix(episodes.map(\.title))
        cachedPrefix = (chapters.count, prefix)
        return prefix
    }

    private var cachedPrefix: (count: Int, prefix: String)?

    /// 共同前缀只截到分隔符（冒号、空格、横线、竖线）为止，免得把「第1」「第2」里的「第」也截掉。
    static func sharedPrefix(_ titles: [String]) -> String {
        guard titles.count > 1, var common = titles.first else { return "" }
        for title in titles.dropFirst() {
            common = String(common.commonPrefix(with: title))
            if common.isEmpty { return "" }
        }
        let separators: Set<Character> = ["：", ":", " ", "-", "|", "｜", "·", "_"]
        guard let cut = common.lastIndex(where: { separators.contains($0) }) else { return "" }
        return String(common[...cut])
    }
    var hasMultipleEpisodes: Bool { episodes.count > 1 }
    var canGoNext: Bool { neighbor(after: true) != nil }
    var canGoPrevious: Bool { neighbor(after: false) != nil }
    var isPlaying: Bool { phase == .playing || (phase == .buffering && player.rate != 0) }
    var isBusy: Bool { phase == .resolving || phase == .buffering }
    var errorMessage: String? {
        if case .failed(let message) = phase { return message }
        return nil
    }

    var effectiveRate: Float { isBoosting ? max(2.0, rate * 2) : rate }

    // MARK: - 生命周期

    func start() async {
        isStopped = false
        if !actualReadingGate.isActive {
            actualReadingGate.reset(active: true)
        }
        accessFailure = nil
        // 只有一集时目录还没来，先取目录才知道从哪一集播；多集的种子可能只是「当前集 + 下一集」的开头前缀
        //（`readerOpeningPrefix`），先起播，再在后台换成完整目录。
        let catalogFirst = chapters.count <= 1 || !hasPlayableChapter
        let catalogError = catalogFirst ? await refreshCatalog(repositioning: true) : nil
        // 取目录期间离开了播放页（`stop()`），不能再起播。
        guard !isStopped, !Task.isCancelled, player.currentItem == nil, phase == .idle else { return }
        // 选集都取不到时留在播放页说明原因（重试 / 网页播放），不悄悄跳到网页。
        guard hasPlayableChapter else {
            accessFailure = SourceAccessFailure.from(catalogError)
            let reason = catalogError?.localizedDescription ?? "目录为空"
            phase = .failed("选集加载失败：\(reason)")
            return
        }
        load(currentChapter, forceRefresh: false)
        if !isPersistedBookshelfEntry, defaults.bool(forKey: "bs_autoAddOnRead") {
            await saveProgress()
        }
        if !catalogFirst { await refreshCatalog(repositioning: false) }
    }

    private var hasPlayableChapter: Bool {
        !currentChapter.isVolume && !currentChapter.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `repositioning` 为 false 时正在播放：完整目录里找不到当前集就不换，免得选集与正在播的对不上。
    @discardableResult
    private func refreshCatalog(repositioning: Bool) async -> Error? {
        guard let chapterListLoader else { return nil }
        let loaded: [ChapterItem]
        do {
            loaded = try await chapterListLoader()
        } catch {
            return error
        }
        guard !loaded.isEmpty, !isStopped else { return nil }
        if let matched = loaded.first(where: { $0.id == currentChapter.id || $0.url == currentChapter.url }) {
            chapters = loaded
            currentChapter = matched
        } else if repositioning, let first = loaded.first(where: { !$0.isVolume }) {
            chapters = loaded
            currentChapter = first
        }
        return nil
    }

    /// 离开播放页：记住位置、停掉网络与解码。
    func stop(eventTime: Date = Date()) {
        let exitLocator = actualReadingGate.invalidateCapturingProgressSaveSource() == .actualReading
            ? captureProgressLocator(at: eventTime)
            : nil
        isStopped = true
        if exitLocator != nil {
            savePosition(force: true)
        }
        loadTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        playbackOwnership.releaseAndDeactivateSession(playbackClaim)
        if let exitLocator {
            Task { await saveProgress(exitLocator: exitLocator) }
        }
    }

    // MARK: - 控制

    func togglePlay() {
        switch phase {
        case .playing, .buffering:
            player.pause()
        case .ended:
            seek(to: 0)
            player.playImmediately(atRate: effectiveRate)
        case .failed, .idle:
            retry()
        default:
            player.playImmediately(atRate: effectiveRate)
        }
    }

    func play() { player.playImmediately(atRate: effectiveRate) }
    func pause() { player.pause() }

    func seek(to time: TimeInterval) {
        guard time.isFinite else { return }
        let clamped = duration > 0 ? max(0, min(time, duration - 0.5)) : max(0, time)
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func skip(by delta: TimeInterval) { seek(to: currentTime + delta) }

    func setBoosting(_ boosting: Bool) {
        guard boosting != isBoosting else { return }
        isBoosting = boosting
        if player.timeControlStatus != .paused { player.rate = effectiveRate }
    }

    func select(_ chapter: ChapterItem) {
        guard chapter.id != currentChapter.id || errorMessage != nil else { return }
        savePosition(force: true)
        currentChapter = chapter
        didRetryWithRefresh = false
        load(chapter, forceRefresh: false)
        Task { await saveProgress() }
    }

    func playNext() {
        guard let next = neighbor(after: true) else { return }
        select(next)
    }

    func playPrevious() {
        guard let previous = neighbor(after: false) else { return }
        select(previous)
    }

    /// 重新取地址（签名过期的地址缓存着也没用，强制刷新）。
    func retry() {
        accessFailure = nil
        guard hasPlayableChapter else {
            // 还没有选集：重新取目录。
            phase = .idle
            Task { await start() }
            return
        }
        didRetryWithRefresh = true
        load(currentChapter, forceRefresh: true)
    }

    /// 登录后恢复：重载选集或强制刷新当前集地址并等待解析结果。
    @discardableResult
    func retryAfterAuthentication() async -> Bool {
        accessFailure = nil
        if !hasPlayableChapter {
            phase = .idle
            await start()
        } else {
            didRetryWithRefresh = true
            load(currentChapter, forceRefresh: true)
        }
        await loadTask?.value
        return errorMessage == nil && accessFailure == nil
    }

    // MARK: - 加载

    private func load(_ chapter: ChapterItem, forceRefresh: Bool) {
        guard !isStopped else { return }
        loadTask?.cancel()
        accessFailure = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        clearItemObservers()
        currentTime = 0
        duration = 0
        bufferedTime = 0
        videoSize = .zero
        phase = .resolving
        pendingSeek = resumePosition(for: chapter)
        let next = neighbor(of: chapter, after: true)?.url
        let context = bookContext(for: chapter)
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stream = try await resolveStream(chapter, next, context, forceRefresh)
                try Task.checkCancellation()
                guard chapter.id == currentChapter.id else { return }
                play(stream)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, chapter.id == currentChapter.id else { return }
                accessFailure = SourceAccessFailure.from(error)
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func play(_ stream: VideoStream) {
        currentStream = stream
        var options: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": stream.headers]
        if !stream.cookies.isEmpty { options[AVURLAssetHTTPCookiesKey] = stream.cookies }
        let asset = AVURLAsset(url: stream.url, options: options)
        let item = AVPlayerItem(asset: asset)
        // 只预读一小段，省流量也省内存；HLS 自适应码率不受影响。
        item.preferredForwardBufferDuration = 20
        observe(item)
        // 静音键打开时也要有声音；画中画同样依赖 playback 类别。
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
        phase = .buffering
        player.replaceCurrentItem(with: item)
        player.playImmediately(atRate: effectiveRate)
    }

    // MARK: - 观察

    private func observePlayer() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.player.currentItem != nil, time.seconds.isFinite else { return }
                self.currentTime = max(0, time.seconds)
                self.refreshDuration()
                self.savePosition(force: false)
            }
        }
        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in self?.syncPhase() }
        }
    }

    private func observe(_ item: AVPlayerItem) {
        itemObservations = [
            item.observe(\.status, options: [.new]) { [weak self] item, _ in
                Task { @MainActor in self?.itemStatusChanged(item) }
            },
            item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
                let end = item.loadedTimeRanges.map { $0.timeRangeValue }.map { ($0.start + $0.duration).seconds }.max() ?? 0
                Task { @MainActor in self?.bufferedTime = end.isFinite ? end : 0 }
            },
            item.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
                let size = item.presentationSize
                Task { @MainActor in self?.videoSize = size }
            }
        ]
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.didPlayToEnd() }
        }
    }

    private func clearItemObservers() {
        itemObservations.forEach { $0.invalidate() }
        itemObservations = []
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }

    private func itemStatusChanged(_ item: AVPlayerItem) {
        guard item === player.currentItem else { return }
        switch item.status {
        case .readyToPlay:
            refreshDuration()
            if let target = pendingSeek {
                pendingSeek = nil
                seek(to: target)
            }
            syncPhase()
        case .failed:
            // 补的 Referer 被拒：同一个地址去掉它再试。
            if let stream = currentStream, stream.addedReferer {
                clearItemObservers()
                play(stream.withoutAddedReferer())
            // 地址可能是缓存里过期的签名地址：再强制刷新重取一次。
            } else if !didRetryWithRefresh {
                retry()
            } else {
                phase = .failed(Self.describe(item.error))
            }
        default:
            break
        }
    }

    private func syncPhase() {
        guard player.currentItem != nil else { return }
        if case .failed = phase { return }
        if phase == .ended, player.timeControlStatus == .paused { return }
        switch player.timeControlStatus {
        case .playing:
            phase = .playing
            playbackOwnership.claim(playbackClaim)
            confirmActualVideoReadingIfPlaying()
        case .waitingToPlayAtSpecifiedRate: phase = .buffering
        case .paused: phase = player.currentItem?.status == .readyToPlay ? .paused : phase
        @unknown default: break
        }
    }

    func confirmActualVideoReadingIfPlaying(eventTime: Date = Date()) {
        guard !isStopped, player.currentItem != nil, hasPlayableChapter,
              let confirmedTime = actualReadingGate.confirmActualReading(eventTime: eventTime) else { return }
        LastActualReadingStore.shared.record(
            bookID: bookID,
            sourceID: currentChapter.sourceID,
            mediaKind: "video",
            isLocal: false,
            lastReadAt: confirmedTime,
            source: .actualReading
        )
    }

    private func refreshDuration() {
        guard let seconds = player.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 else { return }
        duration = seconds
    }

    private func didPlayToEnd() {
        clearPosition(for: currentChapter)
        if canGoNext {
            playNext()
        } else {
            phase = .ended
        }
    }

    static func describe(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "视频加载失败" }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSURLErrorDomain || underlying.code == -12660 {
            return "视频地址无法访问（\(underlying.code)），可能已失效或需要网页播放"
        }
        return error.localizedDescription
    }

    // MARK: - 选集

    private func neighbor(after: Bool) -> ChapterItem? { neighbor(of: currentChapter, after: after) }

    private func neighbor(of chapter: ChapterItem, after: Bool) -> ChapterItem? {
        let list = episodes
        guard let index = list.firstIndex(where: { $0.id == chapter.id }) ?? list.firstIndex(where: { $0.url == chapter.url }) else {
            return nil
        }
        let target = after ? index + 1 : index - 1
        return list.indices.contains(target) ? list[target] : nil
    }

    // MARK: - 进度

    private static let rateKey = "video.playbackRate"
    private var positionKey: String { "video.position." + bookID }

    private func resumePosition(for chapter: ChapterItem) -> TimeInterval? {
        guard let saved = defaults.dictionary(forKey: positionKey),
              saved["url"] as? String == chapter.url,
              let time = saved["time"] as? Double, time > 5, time < Double(Int.max) else { return nil }
        return time
    }

    private func savePosition(force: Bool) {
        guard force || Date().timeIntervalSince(lastPositionSave) > 5 else { return }
        guard currentTime > 5 else {
            // 拖回开头后离开：旧位置作废。没起播（还在取地址、加载失败、续播的 seek 还没做）时 currentTime 也是 0，不能清。
            if force, pendingSeek == nil, player.currentItem?.status == .readyToPlay { clearPosition(for: currentChapter) }
            return
        }
        lastPositionSave = Date()
        // 快播完的不记，下次从头。
        if duration > 0, currentTime > duration - 10 { return clearPosition(for: currentChapter) }
        defaults.set(["url": currentChapter.url, "time": currentTime], forKey: positionKey)
    }

    private func clearPosition(for chapter: ChapterItem) {
        if defaults.dictionary(forKey: positionKey)?["url"] as? String == chapter.url {
            defaults.removeObject(forKey: positionKey)
        }
    }

    /// 没有进度保存能力（例如预览播放）时不提供加入书架。
    var supportsBookshelf: Bool { saveReadingProgressUseCase != nil }

    private func captureProgressLocator(at eventTime: Date = Date()) -> ReaderLocator? {
        let chapter = currentChapter
        guard !chapter.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // 自动入架可能早于播放器完成续播定位。
        let offset = pendingSeek ?? currentTime
        return ReaderLocator.legacy(
            bookID: bookID,
            sourceID: chapter.sourceID,
            chapterID: chapter.id,
            chapterURL: chapter.url,
            chapterTitle: chapter.title,
            chapterIndex: chapter.index,
            offset: offset,
            updatedAt: eventTime
        )
    }

    func saveProgress(exitLocator: ReaderLocator? = nil) async {
        let locator: ReaderLocator
        if let exitLocator {
            locator = exitLocator
        } else {
            guard !isStopped,
                  actualReadingGate.canRecordProgressSave(source: .actualReading),
                  let captured = captureProgressLocator(at: Date()) else { return }
            locator = captured
        }
        let belongsToShelf = isPersistedBookshelfEntry || defaults.bool(forKey: "bs_autoAddOnRead")
        guard (try? await persistProgress(locator: locator, isInBookshelf: belongsToShelf, shouldCacheCover: false)) == true else { return }
        // 退场保存只落盘旧会话的最终播放位置，不再重新写入实际阅读记录抢占新会话。
        if exitLocator == nil, !isStopped, actualReadingGate.canRecordProgressSave(source: .actualReading) {
            LastActualReadingStore.shared.record(
                bookID: bookID,
                sourceID: locator.sourceID,
                mediaKind: "video",
                isLocal: false,
                lastReadAt: locator.updatedAt,
                source: .actualReading
            )
        }
        // 数据库对书架标记只升不降，这里也只升不降：并发的加入书架不会被旧保存冲掉。
        if belongsToShelf { didJoinBookshelf() }
    }

    /// 试看转入书架：用当前选集与播放位置写一次带书架标记的进度。
    func addToBookshelf() async throws {
        guard !isAddingToBookshelf, !isPersistedBookshelfEntry else { return }
        guard let locator = captureProgressLocator() else {
            throw ReaderError.storageFailure("选集还在加载，请稍后再加入书架。")
        }
        isAddingToBookshelf = true
        defer { isAddingToBookshelf = false }
        guard try await persistProgress(locator: locator, isInBookshelf: true, shouldCacheCover: true) else {
            throw ReaderError.storageFailure("选集还在加载，请稍后再加入书架。")
        }
        didJoinBookshelf()
    }

    private func didJoinBookshelf() {
        guard !isPersistedBookshelfEntry else { return }
        isPersistedBookshelfEntry = true
        BookshelfChangeEvent.post(.bookUpserted(bookID: bookID))
    }

    /// - Returns: 是否真的写了（无保存能力时为 false）。
    private func persistProgress(locator: ReaderLocator, isInBookshelf: Bool, shouldCacheCover: Bool) async throws -> Bool {
        let previous = progressWriteTail
        let write = Task { @MainActor [weak self] () throws -> Bool in
            await previous?.value
            return try await self?.writeProgress(locator: locator, isInBookshelf: isInBookshelf, shouldCacheCover: shouldCacheCover) ?? false
        }
        progressWriteTail = Task { _ = try? await write.value }
        return try await write.value
    }

    private func writeProgress(locator: ReaderLocator, isInBookshelf: Bool, shouldCacheCover: Bool) async throws -> Bool {
        guard let saveReadingProgressUseCase else { return false }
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
        return true
    }

    private func bookContext(for chapter: ChapterItem) -> [String: String] {
        let detailURL = bookDetailURL ?? chapter.detailUrl ?? chapter.bookUrl ?? ""
        var context = [
            "bookUrl": detailURL,
            "url": detailURL,
            "tocUrl": detailURL,
            "bookName": bookTitle,
            "name": bookTitle,
            "title": bookTitle
        ]
        if let author = bookAuthor, !author.isEmpty { context["author"] = author }
        if let cover = bookCoverURL, !cover.isEmpty {
            context["coverUrl"] = cover
            context["cover"] = cover
        }
        return context.filter { !$0.value.isEmpty }
    }

    static func timeText(_ time: TimeInterval) -> String {
        guard time.isFinite, time > 0 else { return "00:00" }
        let total = Int(time.rounded(.down))
        let hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds) : String(format: "%02d:%02d", minutes, seconds)
    }
}
