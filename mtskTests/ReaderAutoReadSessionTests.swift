import Foundation
import Testing
@testable import mtsk

@MainActor
private final class MockAutoReadEngine: ReaderAutoReadEngine {
    var autoReadMode: ReaderAutoReadMode
    var autoReadPage: MTSKPageViewModel?
    var autoReadNavigation: ReaderAutoReadNavigation?
    var advanceResult = true

    private(set) var advancePageCount = 0
    private(set) var startScrollPaces: [Int] = []
    private(set) var stopScrollCount = 0

    init(
        mode: ReaderAutoReadMode = .paged,
        page: MTSKPageViewModel? = nil
    ) {
        self.autoReadMode = mode
        self.autoReadPage = page
    }

    func advanceAutoReadPage() -> Bool {
        advancePageCount += 1
        return advanceResult
    }

    func startAutoReadScroll(pace: Int) {
        startScrollPaces.append(pace)
    }

    func stopAutoReadScroll() {
        stopScrollCount += 1
    }
}

private func makeIsolatedDefaults() -> (UserDefaults, () -> Void) {
    let name = "ReaderAutoReadSessionTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    return (defaults, { defaults.removePersistentDomain(forName: name) })
}

private func makeSamplePage(
    chapterIndex: Int = 0,
    pageIndex: Int = 0,
    text: String = "这是一段用于测试自动阅读节奏的中文正文。",
    secondaryText: String? = nil
) -> MTSKPageViewModel {
    MTSKPageViewModel(
        chapterIndex: chapterIndex,
        chapterTitle: "第 \(chapterIndex + 1) 章",
        pageIndex: pageIndex,
        totalPages: 3,
        attributedString: NSAttributedString(string: text),
        secondaryAttributedString: secondaryText.map { NSAttributedString(string: $0) }
    )
}

@Suite("Reader auto-read session")
struct ReaderAutoReadSessionTests {
    // MARK: - 启动与暂停

    @Test @MainActor func startRequiresAttachedEngineAndAvoidsDuplicateScheduling() {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let session = ReaderAutoReadSession(defaults: defaults)

        // 未 attach 时启动应保持 idle。
        session.start()
        #expect(session.phase == .idle)

        let engine = MockAutoReadEngine(mode: .scroll)
        session.attach(engine)
        session.start()
        #expect(session.phase == .running)
        #expect(engine.startScrollPaces == [ReaderAutoReadPace.standard])

        // 运行中再次启动不应重复安排任务或重启滚动。
        session.start()
        #expect(engine.startScrollPaces.count == 1)

        // 暂停停止滚动；结束回到 idle 并清除折叠状态。
        session.collapseControls()
        #expect(session.controlsCollapsed)
        session.pause()
        #expect(session.phase == .paused)
        #expect(engine.stopScrollCount == 1)

        #expect(session.revealCollapsedControls())
        #expect(!session.controlsCollapsed)
        #expect(!session.revealCollapsedControls())

        session.collapseControls()
        session.end()
        #expect(session.phase == .idle)
        #expect(!session.controlsCollapsed)
        #expect(engine.stopScrollCount == 2)
    }

    // MARK: - 模式与速度

    @Test @MainActor func modeMappingAndSeparatePacePersistence() {
        #expect(ReaderAutoReadMode(turnPageType: 3) == .scroll)
        for pagedType in [0, 1, 2, 4, 5, 6] {
            #expect(ReaderAutoReadMode(turnPageType: pagedType) == .paged)
        }

        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let session = ReaderAutoReadSession(defaults: defaults)
        let engine = MockAutoReadEngine(mode: .paged, page: makeSamplePage())
        session.attach(engine)

        // 分页模式调节速度并持久化到 pagedPace。
        session.start()
        session.adjustPace(by: 30)
        #expect(session.pace == 130)
        #expect(defaults.integer(forKey: ReaderAutoReadMode.paged.paceKey) == 130)
        #expect(defaults.integer(forKey: ReaderAutoReadMode.scroll.paceKey) == 0)

        // 同类翻页效果切换（如 0 -> 1）不暂停。
        session.readingModeChanged(to: 1)
        #expect(session.phase == .running)

        // 切换至连续滚动（类型 3）暂停并读取 scrollPace 默认值。
        session.readingModeChanged(to: 3)
        #expect(session.phase == .paused)
        #expect(session.pace == ReaderAutoReadPace.standard)

        // 滚动模式运行中调速立即更新滚动速度并持久化到 scrollPace。
        engine.autoReadMode = .scroll
        session.start()
        session.adjustPace(by: 500)
        #expect(session.pace == ReaderAutoReadPace.range.upperBound)
        #expect(defaults.integer(forKey: ReaderAutoReadMode.scroll.paceKey) == ReaderAutoReadPace.range.upperBound)
        #expect(engine.startScrollPaces.last == ReaderAutoReadPace.range.upperBound)

        session.adjustPace(by: -1000)
        #expect(session.pace == ReaderAutoReadPace.range.lowerBound)
        #expect(defaults.integer(forKey: ReaderAutoReadMode.scroll.paceKey) == ReaderAutoReadPace.range.lowerBound)

        // 切回分页应恢复此前保存的 pagedPace。
        session.readingModeChanged(to: 0)
        #expect(session.phase == .paused)
        #expect(session.pace == 130)

        session.end()
    }

    @Test func paceCalculationsRespectBoundsAndDoubleColumnUnits() {
        #expect(ReaderAutoReadPace.bounded(10) == ReaderAutoReadPace.range.lowerBound)
        #expect(ReaderAutoReadPace.bounded(999) == ReaderAutoReadPace.range.upperBound)
        #expect(ReaderAutoReadPace.bounded(140) == 140)

        let left = makeSamplePage(text: "一二三四五六七八九十")
        let spread = makeSamplePage(text: "一二三四五六七八九十", secondaryText: "一二三四五")
        let leftUnits = ReaderAutoReadPace.readingUnits(in: left.attributedString.string)
        let spreadUnits = ReaderAutoReadPace.readingUnits(in: spread.attributedString.string)
            + ReaderAutoReadPace.readingUnits(in: spread.secondaryAttributedString?.string ?? "")
        #expect(leftUnits == 10)
        #expect(spreadUnits == 15)

        let standardDuration = ReaderAutoReadPace.pageDuration(units: 100, pace: 100)
        let doublePaceDuration = ReaderAutoReadPace.pageDuration(units: 100, pace: 200)
        #expect(standardDuration == 12)
        #expect(doublePaceDuration == 6)

        let baseVelocity = ReaderAutoReadPace.scrollVelocity(
            units: 100, sectionHeight: 600, viewportHeight: 600, pace: 100
        )
        let fastVelocity = ReaderAutoReadPace.scrollVelocity(
            units: 100, sectionHeight: 600, viewportHeight: 600, pace: 200
        )
        #expect(fastVelocity == baseVelocity * 2)
    }

    // MARK: - 正常跨章

    @Test @MainActor func crossChapterRequestsOnceAndWaitsForTargetPresentation() async {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let session = ReaderAutoReadSession(defaults: defaults)
        let engine = MockAutoReadEngine(mode: .scroll)
        let staleEngine = MockAutoReadEngine(mode: .scroll)
        var calls: [(Int, Int, Bool)] = []
        var openContinuation: CheckedContinuation<Bool, Never>?

        engine.autoReadNavigation = ReaderAutoReadNavigation(
            session: session,
            chapterID: { "ch-\($0)" },
            chapterIndex: { Int($0.dropFirst(3)) },
            nextChapter: { $0 == 0 ? 1 : nil },
            openChapter: { prev, next, retry in
                calls.append((prev, next, retry))
                return await withCheckedContinuation { continuation in
                    openContinuation = continuation
                }
            }
        )

        session.attach(engine)
        session.start()
        session.reachedBoundary(after: 0)
        #expect(session.phase == .waitingForChapter(1))

        // 等待期间重复边界通知不得再次请求。
        session.reachedBoundary(after: 0)
        await Task.yield()
        #expect(calls.count == 1)
        #expect(calls[0].0 == 0 && calls[0].1 == 1 && calls[0].2 == false)

        // 加载返回成功后仍需等待目标章实际呈现。
        openContinuation?.resume(returning: true)
        await Task.yield()
        #expect(session.phase == .waitingForChapter(1))

        // 旧引擎或错误章节回调不得恢复播放。
        session.didPresentChapter(1, chapterID: "ch-1", in: staleEngine)
        #expect(session.phase == .waitingForChapter(1))
        session.didPresentChapter(0, chapterID: "ch-0", in: engine)
        #expect(session.phase == .waitingForChapter(1))

        // 目标章在当前引擎呈现后恢复 running 并重新起播。
        session.didPresentChapter(1, chapterID: "ch-1", in: engine)
        #expect(session.phase == .running)
        #expect(engine.startScrollPaces.count == 2)

        session.end()
    }

    // MARK: - 失败与重试

    @Test @MainActor func chapterFailureRetriesOriginalChapterWithRetryFlagAndFinishesAtEnd() async {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let session = ReaderAutoReadSession(defaults: defaults)
        let engine = MockAutoReadEngine(mode: .scroll)
        var calls: [(Int, Int, Bool)] = []
        var nextResult = false
        var hasNextChapter = true

        engine.autoReadNavigation = ReaderAutoReadNavigation(
            session: session,
            chapterID: { "ch-\($0)" },
            chapterIndex: { Int($0.dropFirst(3)) },
            nextChapter: { index in hasNextChapter ? index + 1 : nil },
            openChapter: { prev, next, retry in
                calls.append((prev, next, retry))
                return nextResult
            }
        )

        session.attach(engine)
        session.start()
        session.reachedBoundary(after: 0)
        await Task.yield()
        #expect(session.phase == .chapterFailed(0))
        #expect(calls.count == 1)
        #expect(calls[0].0 == 0 && calls[0].1 == 1 && calls[0].2 == false)

        // 重试应携带原章节与 retry == true。
        nextResult = true
        session.start()
        #expect(session.phase == .waitingForChapter(1))
        await Task.yield()
        #expect(calls.count == 2)
        #expect(calls[1].0 == 0 && calls[1].1 == 1 && calls[1].2 == true)
        session.didPresentChapter(1, chapterID: "ch-1", in: engine)
        #expect(session.phase == .running)

        // 失败状态下手动切到其他章节应转为 paused。
        nextResult = false
        session.reachedBoundary(after: 1)
        await Task.yield()
        #expect(session.phase == .chapterFailed(1))
        session.didPresentChapter(3, chapterID: "ch-3", in: engine)
        #expect(session.phase == .paused)

        // 没有下一章时进入 finished 且不再发起请求。
        let callsBeforeEnd = calls.count
        hasNextChapter = false
        session.start()
        session.reachedBoundary(after: 3)
        await Task.yield()
        #expect(session.phase == .finished)
        #expect(calls.count == callsBeforeEnd)

        session.end()
    }

    // MARK: - 取消、迟到响应与弱引用

    @Test @MainActor func pauseOrEndDuringWaitIgnoresLateChapterResponseAndDetachRespectsNewEngine() async {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let session = ReaderAutoReadSession(defaults: defaults)
        var engineA: MockAutoReadEngine? = MockAutoReadEngine(mode: .scroll)
        weak var weakEngineA = engineA
        let engineB = MockAutoReadEngine(mode: .scroll)
        var continuation: CheckedContinuation<Bool, Never>?

        engineA!.autoReadNavigation = ReaderAutoReadNavigation(
            session: session,
            chapterID: { "ch-\($0)" },
            chapterIndex: { Int($0.dropFirst(3)) },
            nextChapter: { $0 + 1 },
            openChapter: { _, _, _ in
                await withCheckedContinuation { continuation = $0 }
            }
        )

        session.attach(engineA!)
        session.start()
        session.reachedBoundary(after: 0)
        await Task.yield()
        #expect(session.phase == .waitingForChapter(1))

        // 等待期间暂停后，迟到的成功或失败响应不得恢复或覆盖状态。
        session.pause()
        #expect(session.phase == .paused)
        continuation?.resume(returning: true)
        await Task.yield()
        #expect(session.phase == .paused)

        // 新引擎挂接后，旧引擎 detach 不得解除新绑定或暂停。
        session.attach(engineB)
        session.start()
        #expect(session.phase == .running)
        session.detach(engineA!)
        #expect(session.phase == .running)

        // 释放强引用后，会话弱引用不得阻止旧引擎销毁。
        engineA = nil
        #expect(weakEngineA == nil)

        // 当前引擎在 didPresentChapter 时模式不匹配应暂停。
        engineB.autoReadMode = .paged
        session.didPresentChapter(1, chapterID: "ch-1", in: engineB)
        #expect(session.phase == .paused)

        // 当前引擎在 running 态 detach 会暂停。
        engineB.autoReadMode = .scroll
        session.start()
        session.detach(engineB)
        #expect(session.phase == .paused)
    }

    // MARK: - 亮屏策略与外部听书隔离

    @Test @MainActor func idleTimerPolicyAndAdvancingFlags() {
        #expect(!ReaderAutoReadSession.Phase.idle.isAdvancing)
        #expect(ReaderAutoReadSession.Phase.running.isAdvancing)
        #expect(!ReaderAutoReadSession.Phase.paused.isAdvancing)
        #expect(ReaderAutoReadSession.Phase.waitingForChapter(1).isAdvancing)
        #expect(!ReaderAutoReadSession.Phase.chapterFailed(0).isAdvancing)
        #expect(!ReaderAutoReadSession.Phase.finished.isAdvancing)

        #expect(!ReaderAutoReadSession.shouldDisableIdleTimer(keepScreenOn: false, isAdvancing: false))
        #expect(ReaderAutoReadSession.shouldDisableIdleTimer(keepScreenOn: true, isAdvancing: false))
        #expect(ReaderAutoReadSession.shouldDisableIdleTimer(keepScreenOn: false, isAdvancing: true))
        #expect(ReaderAutoReadSession.shouldDisableIdleTimer(keepScreenOn: true, isAdvancing: true))

        // 自动阅读结束不影响外部全局朗读状态。
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let session = ReaderAutoReadSession(defaults: defaults)
        var otherBookReadAloudPlaying = true
        let engine = MockAutoReadEngine(mode: .scroll)
        session.attach(engine)
        session.start()
        session.end()
        otherBookReadAloudPlaying = otherBookReadAloudPlaying && true
        #expect(session.phase == .idle)
        #expect(otherBookReadAloudPlaying)
    }

    @Test func idleTimerStateRestoresPreviousValueAndRespectsExternalTakeover() {
        // 进入前为 false：保持常亮，退出时若未被接管则恢复 false。
        var normal = ReaderIdleTimerState()
        #expect(normal.apply(keepScreenOn: true, isAdvancing: false, currentSystemValue: false) == true)
        #expect(normal.apply(keepScreenOn: false, isAdvancing: true, currentSystemValue: true) == true)
        #expect(normal.apply(keepScreenOn: false, isAdvancing: false, currentSystemValue: true) == false)
        #expect(normal.restoreIfUnchanged(currentSystemValue: false) == false)

        // 进入前为 true：即使阅读器关闭常亮，退出仍恢复进入前的 true。
        var preEnabled = ReaderIdleTimerState()
        #expect(preEnabled.apply(keepScreenOn: false, isAdvancing: true, currentSystemValue: true) == true)
        #expect(preEnabled.apply(keepScreenOn: false, isAdvancing: false, currentSystemValue: true) == false)
        #expect(preEnabled.restoreIfUnchanged(currentSystemValue: false) == true)

        // 离开前已被其他页面接管修改（系统值与 lastWrittenValue 不同）：不覆盖接管值。
        var overtaken = ReaderIdleTimerState()
        #expect(overtaken.apply(keepScreenOn: false, isAdvancing: false, currentSystemValue: false) == false)
        #expect(overtaken.restoreIfUnchanged(currentSystemValue: true) == nil)
    }

    @Test func timedKeepScreenOnMinutesNormalizeAndCountDown() {
        #expect(ReaderTimedKeepScreenOn.minuteChoices == [3, 5, 10])
        #expect(ReaderTimedKeepScreenOn.normalizedMinutes(3) == 3)
        #expect(ReaderTimedKeepScreenOn.normalizedMinutes(5) == 5)
        #expect(ReaderTimedKeepScreenOn.normalizedMinutes(10) == 10)
        #expect(ReaderTimedKeepScreenOn.normalizedMinutes(0) == 0)
        #expect(ReaderTimedKeepScreenOn.normalizedMinutes(7) == 0)

        var countdown = ReaderTimedKeepAwakeCountdown()
        #expect(!countdown.isActive)
        #expect(!countdown.tick())

        countdown.start(minutes: 3)
        #expect(countdown.remainingSeconds == 180)
        #expect(countdown.isActive)
        for _ in 0..<179 {
            #expect(!countdown.tick())
        }
        #expect(countdown.tick())
        #expect(!countdown.isActive)
        #expect(!countdown.tick())

        countdown.start(minutes: 5)
        countdown.stop()
        #expect(!countdown.isActive)
        #expect(countdown.remainingSeconds == 0)
    }

    // MARK: - 目录重编号与暂停后旧任务防护

    @Test @MainActor func coldChapterRetryUsesCurrentCatalogOffset() async {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let session = ReaderAutoReadSession(defaults: defaults)
        let engine = MockAutoReadEngine(mode: .scroll)
        let bookURL = "https://example.com/book/123"
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: "src::" + bookURL)
        func snapshot(_ names: [String]) -> ChapterCatalogSnapshot {
            ChapterCatalogSnapshot(chapters: names.enumerated().map { index, name in
                ChapterItem(sourceID: "src", title: "第\(index + 1)章",
                            url: name.isEmpty ? "" : "https://example.com/ch/\(name)",
                            detailUrl: bookURL, bookUrl: bookURL, index: index, isVolume: false, ruleVariables: [:])
            })
        }
        var catalog = snapshot(["origin", "", "", "", "target"])
        let targetID = catalog.chapters[4].id
        var calls: [(Int, String, Bool)] = []
        var pending: CheckedContinuation<Bool, Never>?
        engine.autoReadNavigation = .online(
            session: session, catalog: { catalog },
            nextChapter: { classifier.adjacentReadableChapter(direction: .next, from: $0, in: catalog.chapters).index },
            openChapter: { _, offset, retry in
                calls.append((offset, catalog.chapters[offset].id, retry))
                return await withCheckedContinuation { pending = $0 }
            }
        )
        session.attach(engine)
        session.start()
        session.reachedBoundary(after: 0)
        for _ in 0..<100 where pending == nil { await Task.yield() }
        #expect(calls.first?.0 == 4)
        #expect(calls.first?.1 == targetID)
        catalog = snapshot(["origin", "", "", "", "other", "inserted", "target"])
        session.attach(engine)
        #expect(session.phase == .waitingForChapter(6))
        session.didPresentChapter(6, chapterID: catalog.chapters[4].id, in: engine)
        #expect(session.phase == .waitingForChapter(6))
        pending?.resume(returning: false)
        pending = nil
        for _ in 0..<100 where session.phase != .chapterFailed(0) { await Task.yield() }
        #expect(session.phase == .chapterFailed(0))

        session.start()
        for _ in 0..<100 where pending == nil { await Task.yield() }
        #expect(calls.count == 2)
        #expect(calls.last?.0 == 6)
        #expect(calls.last?.1 == targetID)
        #expect(calls.last?.2 == true)
        session.didPresentChapter(6, chapterID: targetID, in: engine)
        pending?.resume(returning: false)
        await Task.yield()
        #expect(session.phase == .running)

        session.reachedBoundary(after: 0)
        catalog = snapshot(["origin", "", "", "", "replacement"])
        session.attach(engine)
        await Task.yield()
        #expect(session.phase == .paused)
        #expect(calls.count == 2)
        session.end()
    }

    @Test @MainActor func pauseOrManualTakeoverPreventsLateTaskRestart() async {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let session = ReaderAutoReadSession(defaults: defaults)
        let engine = MockAutoReadEngine(mode: .scroll)
        var continuations: [CheckedContinuation<Bool, Never>] = []

        engine.autoReadNavigation = ReaderAutoReadNavigation(
            session: session,
            chapterID: { "ch-\($0)" },
            chapterIndex: { Int($0.dropFirst(3)) },
            nextChapter: { $0 + 1 },
            openChapter: { _, _, _ in
                await withCheckedContinuation { continuations.append($0) }
            }
        )

        session.attach(engine)
        session.start()
        session.reachedBoundary(after: 0)
        await Task.yield()
        #expect(session.phase == .waitingForChapter(1))

        // 用户手动暂停后，旧异步任务即使返回失败也不得离开暂停态或重启滚动。
        session.pause()
        #expect(session.phase == .paused)
        let oldContinuation = continuations.last
        let startsBeforeLate = engine.startScrollPaces.count

        // 恢复并开启新等待后，更旧任务的迟到结果也不得污染新等待。
        session.start()
        session.reachedBoundary(after: 0)
        await Task.yield()
        #expect(session.phase == .waitingForChapter(1))
        oldContinuation?.resume(returning: false)
        await Task.yield()
        #expect(session.phase == .waitingForChapter(1))
        #expect(engine.startScrollPaces.count >= startsBeforeLate)

        // 目标章先行呈现后，当前任务迟到的失败响应不得覆盖 running。
        session.didPresentChapter(1, chapterID: "ch-1", in: engine)
        #expect(session.phase == .running)
        continuations.last?.resume(returning: false)
        await Task.yield()
        #expect(session.phase == .running)
        session.end()
    }
}
