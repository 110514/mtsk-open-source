import Foundation
import UIKit
import WidgetKit

struct ReadingWidgetCandidate {
    let book: ReadingWidgetLink
    let title: String
    let chapter: String
    let fraction: Double?
    let sourceID: String
    let coverURL: String?
    let localPath: String?

    var snapshot: ReadingWidgetSnapshot {
        let percent = fraction.flatMap { $0.isFinite ? Int((min(max($0, 0), 1) * 100).rounded()) : nil }
        // A custom cover can be replaced at the same path.
        let modified = localPath.flatMap { try? URL(fileURLWithPath: $0).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        let key = ReadingWidgetLink.digest([book.token, coverURL ?? "", localPath ?? "", modified?.description ?? ""].joined(separator: "|"))
        return ReadingWidgetSnapshot(book: book, title: title, chapter: chapter, percent: percent, coverKey: key, thumbnail: nil)
    }
}

private actor ReadingWidgetFile {
    let url: URL
    init(_ url: URL) { self.url = url }

    func publish(_ value: ReadingWidgetSnapshot?) throws -> Bool {
        var next = value
        let old = try? ReadingWidgetSnapshot.read(from: url)
        if next?.coverKey == old?.coverKey { next?.thumbnail = old?.thumbnail }
        if try ReadingWidgetSnapshot.write(next, to: url) { WidgetCenter.shared.reloadAllTimelines() }
        return next != nil && next?.thumbnail == nil
    }

    func attach(_ image: UIImage, coverKey: String) throws {
        guard var current = try ReadingWidgetSnapshot.read(from: url), current.coverKey == coverKey,
              let data = image.jpegData(compressionQuality: 0.75) else { return }
        current.thumbnail = data
        if try ReadingWidgetSnapshot.write(current, to: url) { WidgetCenter.shared.reloadAllTimelines() }
    }
}

private final class WidgetLifecycleObserverBag: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    func replace(with newTokens: [NSObjectProtocol]) {
        let old: [NSObjectProtocol]
        lock.lock()
        old = tokens
        tokens = newTokens
        lock.unlock()
        for token in old {
            NotificationCenter.default.removeObserver(token)
        }
    }

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

@MainActor
final class AppBackgroundTaskLease {
    private let name: String
    private var taskID: UIBackgroundTaskIdentifier = .invalid

    init(name: String) {
        self.name = name
    }

    func begin() {
        guard taskID == .invalid else { return }
        taskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                self?.end()
            }
        }
    }

    func end() {
        guard taskID != .invalid else { return }
        let id = taskID
        taskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    /// 同步申请短时后台任务保护并执行异步落盘，完成或系统超时时幂等释放句柄。
    static func run(name: String, operation: @escaping @MainActor () async -> Void) {
        let lease = AppBackgroundTaskLease(name: name)
        lease.begin()
        Task { @MainActor in
            defer { lease.end() }
            await operation()
        }
    }
}

@MainActor
final class ReadingWidgetPublisher {
    private weak var container: DependencyContainer?
    private var file: ReadingWidgetFile?
    private var refreshing = false
    private var requested = false
    private var immediateRequested = false
    private var sleepTask: Task<Void, Never>?
    private var coverTask: Task<Void, Never>?
    private let lifecycleObservers = WidgetLifecycleObserverBag()
    private let backgroundTaskGuard = AppBackgroundTaskLease(name: "ReadingWidgetRefresh")
    private var currentCover = ""
    private var attemptedAt = Date.distantPast
    /// 合并短时间内的连续进度落盘与书架通知，避免单次退阅读器重复查询与写快照。
    static let refreshCoalescingNanoseconds: UInt64 = 150_000_000
    var coalescingNanoseconds: UInt64 = ReadingWidgetPublisher.refreshCoalescingNanoseconds
    /// 可注入的前台活跃判定：退后台或切出时跳过合并休眠并申请短时后台保护，避免系统挂起前漏刷小组件。
    var isForegroundActive: @MainActor () -> Bool = {
        UIApplication.shared.applicationState == .active
    }
    /// 诊断与测试用：实际执行查询并写快照的次数。
    private(set) var publishPassCount = 0

    func configure(_ container: DependencyContainer, fileURL: URL?) {
        self.container = container
        file = fileURL.map(ReadingWidgetFile.init)
        installLifecycleObservers()
        refresh()
    }

    func refresh(immediately: Bool = false) {
        guard let container, let file else { return }
        let inBackground = !isForegroundActive()
        let shouldRunImmediately = immediately || inBackground
        requested = true
        if shouldRunImmediately {
            immediateRequested = true
            sleepTask?.cancel()
            if inBackground { backgroundTaskGuard.begin() }
        }
        guard !refreshing else { return }
        refreshing = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.refreshing = false
                self.sleepTask = nil
                self.backgroundTaskGuard.end()
            }
            if !self.immediateRequested, self.coalescingNanoseconds > 0 {
                let delay = self.coalescingNanoseconds
                let sleeper = Task<Void, Never> {
                    _ = try? await Task.sleep(nanoseconds: delay)
                }
                self.sleepTask = sleeper
                await sleeper.value
                self.sleepTask = nil
            }
            repeat {
                if !self.isForegroundActive() {
                    self.backgroundTaskGuard.begin()
                }
                self.requested = false
                self.immediateRequested = false
                do {
                    self.publishPassCount += 1
                    let candidate = try await Self.latest(in: container)
                    if self.requested { continue }
                    let snapshot = candidate?.snapshot
                    let needsCover = try await file.publish(snapshot)
                    if self.currentCover != snapshot?.coverKey {
                        self.coverTask?.cancel()
                        self.currentCover = snapshot?.coverKey ?? ""
                        self.attemptedAt = .distantPast
                    }
                    guard needsCover, let candidate, let snapshot, candidate.localPath != nil || candidate.coverURL != nil,
                          Date().timeIntervalSince(self.attemptedAt) > 60 else { continue }
                    self.attemptedAt = Date()
                    self.coverTask = Task {
                        guard let image = await Self.thumbnail(for: candidate, container: container), !Task.isCancelled else { return }
                        try? await file.attach(image, coverKey: snapshot.coverKey)
                    }
                } catch { container.logger.log("无法更新继续阅读小组件", category: "widget") }
            } while self.requested
        }
    }

    /// 收到失活/退后台通知时，同步申请后台任务保护并立刻唤醒正在合并等待中的刷新任务，不等满 150ms。
    func flushPendingRefreshImmediately() {
        guard requested || refreshing else { return }
        backgroundTaskGuard.begin()
        immediateRequested = true
        sleepTask?.cancel()
    }

    private func installLifecycleObservers() {
        let center = NotificationCenter.default
        let willResign = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushPendingRefreshImmediately()
            }
        }
        let didEnterBackground = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushPendingRefreshImmediately()
            }
        }
        lifecycleObservers.replace(with: [willResign, didEnterBackground])
    }

    private static func thumbnail(for candidate: ReadingWidgetCandidate, container: DependencyContainer) async -> UIImage? {
        // User-selected and imported covers may deliberately be a single flat color.
        if let path = candidate.localPath,
           let image = await DisplayImageDecoder.shared.image(contentsOfFile: path, identity: candidate.book.token,
                  size: CGSize(width: 192, height: 256), scale: 1, sizing: .fit) {
            return image
        }
        guard !Task.isCancelled else { return nil }
        return await container.playbackArtworkLoader(candidate.sourceID, candidate.coverURL, nil)
    }

    static func latest(in container: DependencyContainer) async throws -> ReadingWidgetCandidate? {
        let online = try await container.progressRepository.latestResumable()
        let library = container.localBookLibrary
        let local = try await library.lastReadBook()
        if let local, let date = local.lastReadAt, date >= (online?.updatedAt ?? .distantPast) {
            let path = local.effectiveCoverPath.flatMap {
                try? LocalBookFiles.resource($0, in: library.rootURL.appendingPathComponent(local.id)).path
            }
            let chapter: String
            if local.format == .pdf { chapter = String(localized: "第 \(min(max(0, local.chapterIndex), Int.max - 1) + 1) 页") }
            else if local.chapters.indices.contains(local.chapterIndex) { chapter = local.chapters[local.chapterIndex].title }
            else { chapter = String(localized: "正文") }
            return ReadingWidgetCandidate(book: .init(library: .local, bookID: local.id), title: local.title,
                chapter: chapter, fraction: local.format == .pdf ? nil : local.storedWholeBookProgress,
                sourceID: "", coverURL: nil, localPath: path)
        }
        guard let online else { return nil }
        let extra = try await container.bookExtraRepository.fetch(bookID: online.bookID)
        let custom = extra?.customCover.flatMap { BookCustomCoverFiles.url(for: $0) }?.path
        let title = extra?.customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? online.bookTitle
        return ReadingWidgetCandidate(book: .init(library: .online, bookID: online.bookID), title: title,
            chapter: online.chapterTitle.isEmpty ? String(localized: "正文") : online.chapterTitle,
            fraction: online.locator?.progressPercent, sourceID: ReadingDataHealth.sourceID(from: online.bookID),
            coverURL: online.coverURL.isEmpty ? nil : online.coverURL,
            localPath: custom ?? (online.coverLocalPath.isEmpty ? nil : online.coverLocalPath))
    }
}
