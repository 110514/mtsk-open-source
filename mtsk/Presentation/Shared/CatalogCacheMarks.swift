import Combine
import SwiftUI

/// One in-flight integrity scan per catalog request. Completed results are not
/// permanently memoized: reopening the catalog must observe downloads/deletions.
@MainActor
final class ReaderCatalogCacheRefreshCoordinator {
    struct Request: Equatable {
        let bookID: String
        let sourceID: String
        let generation: UUID
        var bookURL: String? = nil
        var offsets: [Int]? = nil
    }

    private var request: Request?
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?

    func refresh(
        _ request: Request,
        load: @escaping () async -> Set<String>,
        receive: @escaping (Set<String>) -> Void
    ) {
        guard self.request != request || task == nil else { return }
        cancel()
        self.request = request
        let generation = self.generation
        task = Task { [weak self] in
            let cached = await load()
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            self.task = nil
            receive(cached)
        }
    }

    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
        request = nil
    }

    deinit { task?.cancel() }
}

private struct CatalogCacheRepositoryKey: EnvironmentKey {
    static let defaultValue: SQLiteCacheRepository? = nil
}

extension EnvironmentValues {
    var catalogCacheRepository: SQLiteCacheRepository? {
        get { self[CatalogCacheRepositoryKey.self] }
        set { self[CatalogCacheRepositoryKey.self] = newValue }
    }
}

/// Observes the persisted content of a visible catalog, including catalogs populated in stages.
struct CatalogCacheMarks: ViewModifier {
    let snapshot: ChapterCatalogSnapshot
    let bookID: String
    let sourceID: String
    let bookURL: String?
    var offsets: [Int]? = nil
    @Binding var cachedIDs: Set<String>
    @Environment(\.catalogCacheRepository) private var cacheRepository
    @State private var coordinator = ReaderCatalogCacheRefreshCoordinator()
    @State private var isVisible = false

    private var request: ReaderCatalogCacheRefreshCoordinator.Request {
        .init(bookID: bookID, sourceID: sourceID, generation: snapshot.generation, bookURL: bookURL, offsets: offsets)
    }

    func body(content: Content) -> some View {
        let repository = cacheRepository
        return content
            .task(id: request) {
                guard !Task.isCancelled else { return }
                isVisible = true
                cachedIDs = []
                refresh()
            }
            .onDisappear {
                isVisible = false
                coordinator.cancel()
            }
            .onReceive(NotificationCenter.default.publisher(for: SQLiteCacheRepository.chapterContentDidChange)
                .filter { note in
                    guard let repository, (note.object as? SQLiteCacheRepository) === repository else { return false }
                    let changedSource = note.userInfo?["sourceID"] as? String
                    return changedSource == nil || changedSource == sourceID
                }
                .debounce(for: .milliseconds(200), scheduler: RunLoop.main)) { _ in
                    guard isVisible else { return }
                    coordinator.cancel()
                    refresh()
                }
    }

    private func refresh() {
        guard let repository = cacheRepository, snapshot.chapterIDsBySource[sourceID] != nil else {
            coordinator.cancel()
            cachedIDs = []
            return
        }
        let chapters = offsets.map { $0.map { snapshot.chapters[$0] } } ?? snapshot.chapters
        coordinator.refresh(request, load: {
            (try? await repository.cachedChapterIDs(
                sourceID: sourceID, chapters: chapters, fallbackBookURL: bookURL
            )) ?? []
        }, receive: { marks in
            if cachedIDs != marks { cachedIDs = marks }
        })
    }
}
