//
//  ReadingSessionTracker.swift
//  mtsk
//
//  阅读统计 PR2：把阅读/听书会话的「启停」换算成秒数写进 ReadingStatsRepositoryProtocol。
//  调用方只管 begin/resume/pause/end 四个动作，不用关心计时细节：
//  - begin：打开一本书开始计时，返回一个 Handle。
//  - resume/pause：翻到前台/切到后台、播放/暂停，反复调用成本很低。
//  - end：彻底结束这次阅读（离开阅读器、换书、播放器 leave）。
//  内部每 `tickInterval` 秒自动给所有「正在跑」的会话补一次心跳并落库，调用方不用自己维护定时器；
//  没有会话在跑时计时器自动停，不会在后台空转耗电。
//

import Foundation

@MainActor
final class ReadingSessionTracker {
    static let shared = ReadingSessionTracker()

    struct Handle: Hashable {
        fileprivate let id = UUID()
    }

    private struct Session {
        let bookID: String
        let bookTitle: String
        let mediaType: ReadingMediaType
        /// 调用方表达的「前台可见 / 播放中」意愿；被朗读或听书压制期间保持不变。
        var isRequestedRunning: Bool
        /// 当前这一段尚未落库计时的起点；暂停或被朗读/听书压制时为 nil。
        var activeSince: Date?
    }

    private var repository: (any ReadingStatsRepositoryProtocol)?
    private var sessions: [UUID: Session] = [:]
    private var timer: Timer?
    private var persistChain: Task<Void, Never>?
    private var persistGeneration: UInt64 = 0

    private let nowProvider: () -> Date
    private let idleThreshold: TimeInterval
    private let tickInterval: TimeInterval
    private let calendar: Calendar

    /// 生产代码用 `.shared` + `configure(repository:)`；测试传自己的参数直接 new 一个，
    /// 不用等真的 Timer——用 `flushAllRunning()` 手动触发一次心跳即可。
    init(
        nowProvider: @escaping () -> Date = Date.init,
        idleThreshold: TimeInterval = ReadingSessionTiming.defaultIdleThreshold,
        tickInterval: TimeInterval = 20,
        calendar: Calendar = .current
    ) {
        self.nowProvider = nowProvider
        self.idleThreshold = idleThreshold
        self.tickInterval = tickInterval
        self.calendar = calendar
    }

    func configure(repository: any ReadingStatsRepositoryProtocol) {
        self.repository = repository
    }

    /// 当前追踪的会话数量（供测试与排障核对同一本书只建一个会话）。
    var sessionCount: Int {
        sessions.count
    }

    /// 某会话当前是否真正在累计时间（未被暂停且未被朗读/听书压制）。
    func isEffectivelyRunning(_ handle: Handle) -> Bool {
        sessions[handle.id]?.activeSince != nil
    }

    /// 某前台阅读会话是否正因朗读/听书活跃而被临时压制。
    func isSuppressed(_ handle: Handle) -> Bool {
        guard let session = sessions[handle.id] else { return false }
        return session.isRequestedRunning && session.activeSince == nil
    }

    @discardableResult
    func begin(
        bookID: String,
        bookTitle: String,
        mediaType: ReadingMediaType,
        initiallyActive: Bool = true
    ) -> Handle {
        let handle = Handle()
        let now = nowProvider()
        sessions[handle.id] = Session(
            bookID: bookID,
            bookTitle: bookTitle,
            mediaType: mediaType,
            isRequestedRunning: initiallyActive,
            activeSince: nil
        )
        reconcileSuppression(at: now)
        return handle
    }

    /// 从暂停/切后台恢复：从这一刻起重新计时，暂停期间的时间不会被追加；
    /// 若此时正有朗读/听书播放，会保持压制直到朗读/听书暂停或结束再自动起表。
    func resume(_ handle: Handle) {
        guard var session = sessions[handle.id], !session.isRequestedRunning else { return }
        let now = nowProvider()
        session.isRequestedRunning = true
        sessions[handle.id] = session
        reconcileSuppression(at: now)
    }

    /// 同步切入暂停并把已攒秒数入队落库（避免 SwiftUI 生命周期 `Task` 晚于随后的 `resume` 执行）。
    func pauseImmediately(_ handle: Handle) {
        guard var session = sessions[handle.id], session.isRequestedRunning else { return }
        let now = nowProvider()
        session.isRequestedRunning = false
        sessions[handle.id] = session
        reconcileSuppression(at: now)
    }

    /// 切后台/暂停：先把已经攒的时间落库，再停止计时，直到下次 resume。
    func pause(_ handle: Handle) async {
        pauseImmediately(handle)
        await flushPendingPersistence()
    }

    /// 同步结束会话并入队落库（同时按真实可见性自动恢复被压制的前台阅读会话）。
    func endImmediately(_ handle: Handle) {
        guard let session = sessions.removeValue(forKey: handle.id) else { return }
        let now = nowProvider()
        if let start = session.activeSince {
            enqueuePersist(session, from: start, to: now)
        }
        reconcileSuppression(at: now)
    }

    /// 彻底结束这次阅读：落库剩余时间并移除会话。
    func end(_ handle: Handle) async {
        endImmediately(handle)
        await flushPendingPersistence()
    }

    /// 定时器回调，以及测试里替代真实定时器手动触发的入口：给所有「正在跑」的会话补一次心跳。
    func flushAllRunning() async {
        let now = nowProvider()
        for id in Array(sessions.keys) {
            guard var session = sessions[id], let start = session.activeSince else { continue }
            session.activeSince = now
            sessions[id] = session
            enqueuePersist(session, from: start, to: now)
        }
        await flushPendingPersistence()
    }

    /// 等待当前所有已入队的落库写入完成。
    func flushPendingPersistence() async {
        while true {
            let generation = persistGeneration
            guard let pending = persistChain else { return }
            await pending.value
            if persistGeneration == generation { return }
        }
    }

    private var hasActiveAudioSession: Bool {
        sessions.values.contains { $0.mediaType.isAudioPlayback && $0.isRequestedRunning }
    }

    /// 统一收敛压制状态：有朗读/听书在播时，前台视觉阅读（文字/本地/漫画）立即结算并暂停累计，
    /// 等朗读/听书暂停或结束后，仍在前台可见的阅读会话自动从 `now` 续记，保证真实投入时长不翻倍。
    private func reconcileSuppression(at now: Date) {
        let audioActive = hasActiveAudioSession
        for id in Array(sessions.keys) {
            guard var session = sessions[id] else { continue }
            let shouldRun = session.isRequestedRunning && (session.mediaType.isAudioPlayback || !audioActive)
            if shouldRun, session.activeSince == nil {
                session.activeSince = now
                sessions[id] = session
            } else if !shouldRun, let start = session.activeSince {
                session.activeSince = nil
                sessions[id] = session
                enqueuePersist(session, from: start, to: now)
            }
        }
        updateTimerState()
    }

    private func enqueuePersist(_ session: Session, from start: Date, to now: Date) {
        let seconds = ReadingSessionTiming.activeSeconds(from: start, to: now, idleThreshold: idleThreshold)
        guard seconds > 0, let repository else { return }
        let dayKey = ReadingSessionTiming.dayKey(for: now, calendar: calendar)
        let bookID = session.bookID
        let bookTitle = session.bookTitle
        let mediaType = session.mediaType
        persistGeneration &+= 1
        let previous = persistChain
        persistChain = Task {
            await previous?.value
            try? await repository.addSeconds(
                seconds, bookID: bookID, bookTitle: bookTitle,
                mediaType: mediaType, dayKey: dayKey
            )
        }
    }

    private func updateTimerState() {
        if sessions.values.contains(where: { $0.activeSince != nil }) {
            startTimerIfNeeded()
        } else {
            stopTimerIfIdle()
        }
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.flushAllRunning() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    private func stopTimerIfIdle() {
        guard sessions.values.allSatisfy({ $0.activeSince == nil }) else { return }
        timer?.invalidate()
        timer = nil
    }
}

private extension ReadingMediaType {
    /// 音频播放类（朗读 / 听书）可在后台持续计时，且在播放期间优先占用真实投入时长，避免与前台看字重复统计。
    var isAudioPlayback: Bool {
        switch self {
        case .readAloud, .audiobook:
            return true
        case .text, .local, .comic:
            return false
        }
    }
}

/// 统一的视觉阅读会话追踪条件（在线文字 / 本地文字 / 在线漫画 / 本地漫画共用）。
enum ReadingSessionPolicy {
    static func canTrack(
        isSceneActive: Bool,
        isViewVisible: Bool,
        isClosing: Bool = false,
        hasBlockingError: Bool = false,
        hasReadableContent: Bool
    ) -> Bool {
        isSceneActive && isViewVisible && !isClosing && !hasBlockingError && hasReadableContent
    }
}

/// 统一的阅读统计会话协调器：负责单一 `Handle` 的换书收尾、空 bookID 守卫、同步启停与暂停。
struct ReadingSessionCoordinator {
    let mediaType: ReadingMediaType
    private(set) var handle: ReadingSessionTracker.Handle?
    private(set) var bookID: String?

    init(mediaType: ReadingMediaType) {
        self.mediaType = mediaType
    }

    @MainActor
    mutating func sync(
        bookID rawBookID: String,
        bookTitle: String,
        canTrack: Bool,
        tracker: ReadingSessionTracker = .shared
    ) {
        let trimmedBookID = rawBookID.trimmingCharacters(in: .whitespacesAndNewlines)
        if handle != nil, self.bookID != trimmedBookID {
            end(tracker: tracker)
        }
        guard !trimmedBookID.isEmpty else {
            return
        }
        if canTrack {
            if let handle {
                tracker.resume(handle)
            } else {
                self.bookID = trimmedBookID
                self.handle = tracker.begin(
                    bookID: trimmedBookID,
                    bookTitle: bookTitle,
                    mediaType: mediaType,
                    initiallyActive: true
                )
            }
        } else if let handle {
            tracker.pauseImmediately(handle)
        }
    }

    @MainActor
    func pause(tracker: ReadingSessionTracker = .shared) {
        if let handle {
            tracker.pauseImmediately(handle)
        }
    }

    @MainActor
    mutating func end(tracker: ReadingSessionTracker = .shared) {
        self.bookID = nil
        guard let handle else { return }
        self.handle = nil
        tracker.endImmediately(handle)
    }

    @MainActor
    mutating func endAndWait(tracker: ReadingSessionTracker = .shared) async {
        guard handle != nil else { return }
        end(tracker: tracker)
        await tracker.flushPendingPersistence()
    }
}
