import Combine
import Foundation

enum LocalAdjacentDirection: Equatable, Sendable {
    case previous
    case next
}

enum LocalChapterPreparationResult: Equatable, Sendable {
    case ready(LocalBookPublicationChapter)
    case cancelled
    case staleConfiguration
    case outOfBounds
    case failed(String)
}

enum LocalAdjacentLoadStatus: Equatable, Sendable {
    case loading(direction: LocalAdjacentDirection, targetIndex: Int)
    case failed(direction: LocalAdjacentDirection, targetIndex: Int, message: String)
}

@MainActor
final class LocalBookPagingStore: ObservableObject {
    @Published private(set) var chapters: [Int: LocalBookPublicationChapter] = [:]
    @Published private(set) var error: String?
    @Published private(set) var adjacentLoadStatus: LocalAdjacentLoadStatus? = nil
    private let worker: any LocalBookChapterReading
    private var ticket = 0
    private var adjacentTicket = UUID()
    private var adjacentTask: Task<LocalChapterPreparationResult, Never>?
    private(set) var loadedTransform: ReadAloudTextTransform?
    private(set) var loadedPDFDisplayMode: LocalPDFDisplayMode?

    init(book: LocalBook) {
        worker = LocalBookPublicationReader(book: book)
    }

    init(reader: any LocalBookChapterReading) {
        worker = reader
    }

    private func isLoadedConfiguration(
        transform: ReadAloudTextTransform,
        pdfDisplayMode: LocalPDFDisplayMode
    ) -> Bool {
        loadedTransform != nil && loadedTransform == transform && loadedPDFDisplayMode == pdfDisplayMode
    }

    private func isCurrentRequest(
        _ requestTicket: Int,
        transform: ReadAloudTextTransform,
        pdfDisplayMode: LocalPDFDisplayMode
    ) -> Bool {
        ticket == requestTicket && isLoadedConfiguration(transform: transform, pdfDisplayMode: pdfDisplayMode)
    }

    private func clearAdjacentStateIfCurrent(_ token: UUID) {
        guard adjacentTicket == token else { return }
        adjacentLoadStatus = nil
        adjacentTask = nil
    }

    func resolveFootnote(_ note: LocalBookPublicationChapter.FootnoteData) async -> LocalBookPublicationChapter.FootnoteData? {
        try? await worker.resolveFootnote(note)
    }

    func prepareChapter(
        _ index: Int,
        count: Int,
        transform: ReadAloudTextTransform,
        pdfDisplayMode: LocalPDFDisplayMode = .original
    ) async -> LocalChapterPreparationResult {
        guard count > 0, (0..<count).contains(index) else { return .outOfBounds }
        guard isLoadedConfiguration(transform: transform, pdfDisplayMode: pdfDisplayMode) else {
            return .staleConfiguration
        }
        if let existing = chapters[index], existing.pdfDisplayMode == pdfDisplayMode {
            return .ready(existing)
        }
        let requestTicket = ticket
        do {
            let content = try await worker.chapter(
                at: index,
                transform: transform,
                pdfDisplayMode: pdfDisplayMode
            )
            if Task.isCancelled { return .cancelled }
            guard isCurrentRequest(requestTicket, transform: transform, pdfDisplayMode: pdfDisplayMode) else {
                return .staleConfiguration
            }
            chapters[index] = content
            return .ready(content)
        } catch is CancellationError {
            return .cancelled
        } catch {
            if Task.isCancelled { return .cancelled }
            guard isCurrentRequest(requestTicket, transform: transform, pdfDisplayMode: pdfDisplayMode) else {
                return .staleConfiguration
            }
            return .failed(error.localizedDescription)
        }
    }

    func prepareAdjacentEdge(
        direction: LocalAdjacentDirection,
        targetIndex: Int,
        count: Int,
        transform: ReadAloudTextTransform,
        pdfDisplayMode: LocalPDFDisplayMode = .original
    ) async -> LocalChapterPreparationResult {
        guard count > 0, (0..<count).contains(targetIndex) else {
            cancelAdjacentLoad()
            return .outOfBounds
        }
        guard isLoadedConfiguration(transform: transform, pdfDisplayMode: pdfDisplayMode) else {
            cancelAdjacentLoad()
            return .staleConfiguration
        }
        if let existing = chapters[targetIndex], existing.pdfDisplayMode == pdfDisplayMode {
            cancelAdjacentLoad()
            return .ready(existing)
        }

        adjacentTask?.cancel()
        let token = UUID()
        adjacentTicket = token
        adjacentLoadStatus = .loading(direction: direction, targetIndex: targetIndex)
        let requestTicket = ticket

        let task = Task<LocalChapterPreparationResult, Never> { [weak self] in
            guard let self else { return .cancelled }
            do {
                let content = try await self.worker.chapter(
                    at: targetIndex,
                    transform: transform,
                    pdfDisplayMode: pdfDisplayMode
                )
                guard !Task.isCancelled else {
                    self.clearAdjacentStateIfCurrent(token)
                    return .cancelled
                }
                guard self.adjacentTicket == token else { return .cancelled }
                guard self.isCurrentRequest(requestTicket, transform: transform, pdfDisplayMode: pdfDisplayMode) else {
                    self.clearAdjacentStateIfCurrent(token)
                    return .staleConfiguration
                }
                self.chapters[targetIndex] = content
                self.clearAdjacentStateIfCurrent(token)
                return .ready(content)
            } catch is CancellationError {
                self.clearAdjacentStateIfCurrent(token)
                return .cancelled
            } catch {
                guard !Task.isCancelled else {
                    self.clearAdjacentStateIfCurrent(token)
                    return .cancelled
                }
                guard self.adjacentTicket == token else { return .cancelled }
                guard self.isCurrentRequest(requestTicket, transform: transform, pdfDisplayMode: pdfDisplayMode) else {
                    self.clearAdjacentStateIfCurrent(token)
                    return .staleConfiguration
                }
                let message = error.localizedDescription
                self.adjacentLoadStatus = .failed(
                    direction: direction,
                    targetIndex: targetIndex,
                    message: message
                )
                self.adjacentTask = nil
                return .failed(message)
            }
        }
        adjacentTask = task
        return await task.value
    }

    func cancelAdjacentLoad() {
        adjacentTicket = UUID()
        adjacentTask?.cancel()
        adjacentTask = nil
        adjacentLoadStatus = nil
    }

    func dismissAdjacentLoadError() {
        if case .failed = adjacentLoadStatus {
            adjacentLoadStatus = nil
        }
    }

    func cancelPendingLoad() {
        ticket += 1
        cancelAdjacentLoad()
        error = nil
    }

    func load(
        index: Int,
        count: Int,
        transform: ReadAloudTextTransform,
        pdfDisplayMode: LocalPDFDisplayMode = .original
    ) async {
        ticket += 1
        let request = ticket
        cancelAdjacentLoad()
        error = nil
        do {
            if loadedTransform != transform || loadedPDFDisplayMode != pdfDisplayMode {
                chapters.removeAll()
                loadedTransform = transform
                loadedPDFDisplayMode = pdfDisplayMode
            }
            if chapters[index] == nil {
                let current = try await worker.chapter(at: index, transform: transform, pdfDisplayMode: pdfDisplayMode)
                try Task.checkCancellation()
                guard isCurrentRequest(request, transform: transform, pdfDisplayMode: pdfDisplayMode) else { return }
                chapters[index] = current
            }
            var prefetchedNeighbors: [Int: LocalBookPublicationChapter] = [:]
            for adjacent in [index + 1, index - 1] where (0..<count).contains(adjacent) {
                guard chapters[adjacent] == nil else { continue }
                do {
                    let value = try await worker.chapter(at: adjacent, transform: transform, pdfDisplayMode: pdfDisplayMode)
                    try Task.checkCancellation()
                    guard isCurrentRequest(request, transform: transform, pdfDisplayMode: pdfDisplayMode) else { return }
                    prefetchedNeighbors[adjacent] = value
                } catch is CancellationError {
                    return
                } catch {
                    try Task.checkCancellation()
                    guard isCurrentRequest(request, transform: transform, pdfDisplayMode: pdfDisplayMode) else { return }
                }
            }
            try Task.checkCancellation()
            guard isCurrentRequest(request, transform: transform, pdfDisplayMode: pdfDisplayMode) else { return }
            var merged = chapters
            for (chapterIndex, content) in prefetchedNeighbors where merged[chapterIndex] == nil {
                merged[chapterIndex] = content
            }
            let trimmed = merged.filter { abs($0.key - index) <= 1 }
            if trimmed != chapters {
                chapters = trimmed
            }
        } catch is CancellationError {
        } catch {
            guard isCurrentRequest(request, transform: transform, pdfDisplayMode: pdfDisplayMode) else { return }
            self.error = error.localizedDescription
        }
    }
}
