import Combine
import Foundation

enum ReaderAutoReadMode {
    case paged
    case scroll

    init(turnPageType: Int) {
        self = turnPageType == 3 ? .scroll : .paged
    }

    var paceKey: String {
        switch self {
        case .paged: return "reader.autoRead.pagedPace"
        case .scroll: return "reader.autoRead.scrollPace"
        }
    }
}

enum ReaderAutoReadPace {
    static let range = 50...300
    static let step = 10
    static let standard = 100
    private static let readingUnitsPerSecond = 10.0

    static func readingUnits(in text: String) -> Double {
        var units = 0.0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3005, 0x3041...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
                 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x323AF:
                units += 1
            case 0x21, 0x2E, 0x3F, 0x3002, 0xFF01, 0xFF1F:
                units += 1.5
            case 0xFFFC:
                units += 45
            default:
                if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                    units += 0.35
                }
            }
        }
        return units
    }

    static func pageDuration(units: Double, pace: Int) -> TimeInterval {
        let base = min(120, max(6, 2 + units / readingUnitsPerSecond))
        return base / multiplier(pace)
    }

    static func scrollVelocity(units: Double, sectionHeight: CGFloat, viewportHeight: CGFloat, pace: Int) -> CGFloat {
        let reference = max(viewportHeight, 1) / 60
        let natural = sectionHeight / CGFloat(2 + units / readingUnitsPerSecond)
        return min(max(natural, reference * 0.55), reference * 1.8) * CGFloat(multiplier(pace))
    }

    static func bounded(_ pace: Int) -> Int {
        min(max(pace, range.lowerBound), range.upperBound)
    }

    static func multiplier(_ pace: Int) -> Double {
        Double(bounded(pace)) / Double(standard)
    }
}

struct ReaderAutoReadNavigation {
    let session: ReaderAutoReadSession
    let nextChapter: @MainActor (Int) -> Int?
    let openChapter: @MainActor (_ previousIndex: Int, _ nextIndex: Int, _ retry: Bool) async -> Bool
}

@MainActor
protocol ReaderAutoReadEngine: AnyObject {
    var autoReadMode: ReaderAutoReadMode { get }
    var autoReadPage: MTSKPageViewModel? { get }
    var autoReadNavigation: ReaderAutoReadNavigation? { get }
    func advanceAutoReadPage() -> Bool
    func startAutoReadScroll(pace: Int)
    func stopAutoReadScroll()
}

@MainActor
final class ReaderAutoReadSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        case running
        case paused
        case waitingForChapter(Int)
        case chapterFailed(Int)
        case finished

        var isAdvancing: Bool {
            switch self {
            case .running, .waitingForChapter: return true
            default: return false
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var pace = ReaderAutoReadPace.standard
    @Published private(set) var controlsCollapsed = false

    private let defaults: UserDefaults
    private weak var engine: (any ReaderAutoReadEngine)?
    private var mode = ReaderAutoReadMode.paged
    private var pageTask: Task<Void, Never>?
    private var chapterTask: Task<Void, Never>?
    private var waitingChapterID: String?
    private var waitingToken: UUID?
    private var failedTargetChapterID: String?
    private var dwell: PageDwell?

    private struct PageDwell {
        let page: MTSKPageViewModel
        let units: Double
        let duration: TimeInterval
        let startedAt: TimeInterval
        let fractionRead: Double

        func progress(at time: TimeInterval) -> Double {
            min(1, fractionRead + max(0, time - startedAt) / duration)
        }
    }

    nonisolated static func shouldDisableIdleTimer(keepScreenOn: Bool, isAdvancing: Bool) -> Bool {
        keepScreenOn || isAdvancing
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func attach(_ engine: any ReaderAutoReadEngine) {
        self.engine = engine
    }

    func detach(_ engine: any ReaderAutoReadEngine) {
        guard self.engine === engine else { return }
        self.engine = nil
        // A chapter transition can temporarily replace the representable.
        if phase == .running { pause() }
    }

    func start() {
        guard !phase.isAdvancing, let engine else { return }
        let previousPhase = phase
        controlsCollapsed = false
        updateMode(engine.autoReadMode)
        phase = .running
        if case let .chapterFailed(previousIndex) = previousPhase {
            let retryTargetID = failedTargetChapterID
            failedTargetChapterID = nil
            reachedBoundary(after: previousIndex, targetChapterID: retryTargetID, retry: true)
        } else {
            failedTargetChapterID = nil
            updatePlayback(in: engine)
        }
    }

    func pause() {
        guard phase.isAdvancing else { return }
        phase = .paused
        cancelWork()
    }

    func end() {
        guard phase != .idle else { return }
        phase = .idle
        controlsCollapsed = false
        failedTargetChapterID = nil
        cancelWork()
    }

    func collapseControls() {
        if phase != .idle { controlsCollapsed = true }
    }

    @discardableResult
    func revealCollapsedControls() -> Bool {
        guard controlsCollapsed else { return false }
        controlsCollapsed = false
        return true
    }

    func readingModeChanged(to turnPageType: Int) {
        let newMode = ReaderAutoReadMode(turnPageType: turnPageType)
        guard mode != newMode else { return }
        pause()
        updateMode(newMode)
    }

    func adjustPace(by adjustment: Int) {
        let updated = ReaderAutoReadPace.bounded(pace + adjustment)
        guard pace != updated else { return }
        pace = updated
        defaults.set(updated, forKey: mode.paceKey)

        guard phase == .running, let engine else { return }
        if mode == .scroll {
            engine.startAutoReadScroll(pace: updated)
        } else if let dwell {
            schedulePage(dwell.page, units: dwell.units, fractionRead: dwell.progress(at: Self.uptime))
        }
    }

    func didPresentChapter(_ index: Int, chapterID: String? = nil, in engine: any ReaderAutoReadEngine) {
        guard self.engine === engine else { return }
        if case let .chapterFailed(previousIndex) = phase, previousIndex != index {
            failedTargetChapterID = nil
            phase = .paused
        }
        guard phase.isAdvancing else { return }
        guard engine.autoReadMode == mode else {
            pause()
            return
        }
        if case let .waitingForChapter(target) = phase {
            let matched: Bool
            if let waitingID = waitingChapterID, !waitingID.isEmpty,
               let presentedID = chapterID, !presentedID.isEmpty {
                matched = (waitingID == presentedID)
            } else {
                matched = (index == target)
            }
            guard matched else { return }
            chapterTask?.cancel()
            chapterTask = nil
            waitingChapterID = nil
            waitingToken = nil
            phase = .running
        }
        updatePlayback(in: engine)
    }

    func remapWaitingChapterIndex(_ newIndex: Int, forChapterID chapterID: String) {
        guard !chapterID.isEmpty,
              case let .waitingForChapter(currentTarget) = phase,
              waitingChapterID == chapterID else { return }
        if currentTarget != newIndex {
            phase = .waitingForChapter(newIndex)
        }
    }

    func reachedBoundary(after index: Int, targetChapterID: String? = nil, retry: Bool = false) {
        guard phase == .running, let navigation = engine?.autoReadNavigation else { return }
        let target = navigation.nextChapter(index)
        if let target {
            phase = .waitingForChapter(target)
        } else {
            phase = .finished
        }
        cancelWork()
        failedTargetChapterID = nil
        guard let target else { return }
        let waitToken = UUID()
        waitingToken = waitToken
        waitingChapterID = targetChapterID?.isEmpty == false ? targetChapterID : nil
        let openChapter = navigation.openChapter
        chapterTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let opened = await openChapter(index, target, retry)
            guard let self,
                  !Task.isCancelled,
                  self.waitingToken == waitToken,
                  case .waitingForChapter = self.phase else { return }
            self.chapterTask = nil
            if !opened {
                self.failedTargetChapterID = self.waitingChapterID
                self.waitingToken = nil
                self.waitingChapterID = nil
                self.phase = .chapterFailed(index)
            }
        }
    }

    private func updatePlayback(in engine: any ReaderAutoReadEngine) {
        if mode == .scroll {
            engine.startAutoReadScroll(pace: pace)
        } else if let page = engine.autoReadPage, page != dwell?.page {
            let units = ReaderAutoReadPace.readingUnits(in: page.attributedString.string)
                + ReaderAutoReadPace.readingUnits(in: page.secondaryAttributedString?.string ?? "")
            schedulePage(page, units: units, fractionRead: 0)
        }
    }

    private func schedulePage(_ page: MTSKPageViewModel, units: Double, fractionRead: Double) {
        let duration = ReaderAutoReadPace.pageDuration(units: units, pace: pace)
        dwell = PageDwell(page: page, units: units, duration: duration, startedAt: Self.uptime, fractionRead: fractionRead)
        pageTask?.cancel()
        pageTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(duration * (1 - fractionRead) * 1_000_000_000))
                guard let self, !Task.isCancelled, let engine = self.engine, self.phase == .running else { return }
                guard engine.autoReadPage == page, engine.advanceAutoReadPage() else {
                    self.pause()
                    return
                }
                self.dwell = nil
                // The existing page-transition watchdog has time to report the visible page.
                try await Task.sleep(nanoseconds: 4_000_000_000)
                if !Task.isCancelled, self.phase == .running { self.pause() }
            } catch {
                return
            }
        }
    }

    private func cancelWork() {
        pageTask?.cancel()
        pageTask = nil
        chapterTask?.cancel()
        chapterTask = nil
        waitingChapterID = nil
        waitingToken = nil
        dwell = nil
        engine?.stopAutoReadScroll()
    }

    private func updateMode(_ mode: ReaderAutoReadMode) {
        self.mode = mode
        let savedPace = defaults.integer(forKey: mode.paceKey)
        pace = savedPace == 0 ? ReaderAutoReadPace.standard : ReaderAutoReadPace.bounded(savedPace)
    }

    private static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
}
