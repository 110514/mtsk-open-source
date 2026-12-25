import Foundation

/// Local saves share the first deadline. Remote edits also need a trigger on an idle device.
@MainActor
final class ReadingSyncScheduler {
    private var localTask: Task<Void, Never>?
    private var foregroundTask: Task<Void, Never>?
    private let saveDelay: UInt64
    private let pollInterval: UInt64
    private let sync: @MainActor () async -> Void

    init(saveDelay: UInt64 = 3_000_000_000, pollInterval: UInt64 = 60_000_000_000,
         sync: @escaping @MainActor () async -> Void) {
        self.saveDelay = saveDelay
        self.pollInterval = pollInterval
        self.sync = sync
    }

    deinit {
        localTask?.cancel()
        foregroundTask?.cancel()
    }

    func localChange() {
        guard localTask == nil else { return }
        localTask = Task { [weak self, saveDelay] in
            do { try await Task.sleep(nanoseconds: saveDelay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.localTask = nil
            await self.sync()
        }
    }

    func setForeground(_ active: Bool) {
        guard active else {
            foregroundTask?.cancel()
            foregroundTask = nil
            return
        }
        guard foregroundTask == nil else { return }
        foregroundTask = Task { [weak self, pollInterval] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: pollInterval) } catch { return }
                guard !Task.isCancelled, let self else { return }
                await self.sync()
            }
        }
    }

    var hasPendingSave: Bool { localTask != nil }

    func cancelPendingSave() {
        localTask?.cancel()
        localTask = nil
    }

    func stop() {
        cancelPendingSave()
        setForeground(false)
    }
}
