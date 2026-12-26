import Foundation
import XCTest
@testable import mtsk

private enum StubLocalChapterError: LocalizedError {
    case readFailed(String)

    var errorDescription: String? {
        switch self {
        case let .readFailed(message):
            return message
        }
    }
}

private actor StubLocalChapterReader: LocalBookChapterReading {
    typealias Handler = @Sendable (Int, ReadAloudTextTransform, LocalPDFDisplayMode) async throws -> LocalBookPublicationChapter

    private let handler: Handler
    private(set) var callCount = 0

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func chapter(
        at index: Int,
        transform: ReadAloudTextTransform,
        pdfDisplayMode: LocalPDFDisplayMode
    ) async throws -> LocalBookPublicationChapter {
        callCount += 1
        return try await handler(index, transform, pdfDisplayMode)
    }

    func resolveFootnote(
        _ note: LocalBookPublicationChapter.FootnoteData
    ) async throws -> LocalBookPublicationChapter.FootnoteData? {
        nil
    }
}

private func makeStubChapter(
    index: Int,
    text: String? = nil,
    pdfDisplayMode: LocalPDFDisplayMode = .original
) -> LocalBookPublicationChapter {
    LocalBookPublicationChapter(
        index: index,
        path: "ch-\(index).xhtml",
        text: text ?? "第 \(index) 章正文",
        mediaHTML: "",
        anchors: [:],
        pdfDisplayMode: pdfDisplayMode
    )
}

@MainActor
final class LocalBookPagingStoreTests: XCTestCase {
    func testAdjacentEdgeFailureIsNonBlockingAndRetryRecoversToReady() async {
        actor Gate {
            var remainingFailures = 1

            func shouldFail(index: Int) -> Bool {
                guard index == 1, remainingFailures > 0 else { return false }
                remainingFailures -= 1
                return true
            }
        }
        let gate = Gate()
        let reader = StubLocalChapterReader { index, _, mode in
            if await gate.shouldFail(index: index) {
                throw StubLocalChapterError.readFailed("邻章读取失败")
            }
            return makeStubChapter(index: index, pdfDisplayMode: mode)
        }
        let store = LocalBookPagingStore(reader: reader)
        await store.load(index: 0, count: 3, transform: .original, pdfDisplayMode: .original)
        XCTAssertNil(store.error)
        XCTAssertNotNil(store.chapters[0])
        XCTAssertNil(store.chapters[1])

        let first = await store.prepareAdjacentEdge(
            direction: .next,
            targetIndex: 1,
            count: 3,
            transform: .original,
            pdfDisplayMode: .original
        )
        XCTAssertEqual(first, .failed("邻章读取失败"))
        XCTAssertNil(store.error)
        XCTAssertEqual(
            store.adjacentLoadStatus,
            .failed(direction: .next, targetIndex: 1, message: "邻章读取失败")
        )

        store.dismissAdjacentLoadError()
        XCTAssertNil(store.adjacentLoadStatus)

        let second = await store.prepareAdjacentEdge(
            direction: .next,
            targetIndex: 1,
            count: 3,
            transform: .original,
            pdfDisplayMode: .original
        )
        guard case let .ready(content) = second else {
            return XCTFail("Expected .ready on retry, got \(second)")
        }
        XCTAssertEqual(content.index, 1)
        XCTAssertNotNil(store.chapters[1])
        XCTAssertNil(store.adjacentLoadStatus)
        XCTAssertNil(store.error)
    }

    func testPrepareChapterBeforeLoadAndConfigMismatchReturnStaleConfiguration() async {
        let reader = StubLocalChapterReader { index, _, mode in
            makeStubChapter(index: index, pdfDisplayMode: mode)
        }
        let store = LocalBookPagingStore(reader: reader)

        let beforeLoad = await store.prepareChapter(
            0,
            count: 3,
            transform: .original,
            pdfDisplayMode: .original
        )
        XCTAssertEqual(beforeLoad, .staleConfiguration)

        await store.load(index: 0, count: 3, transform: .original, pdfDisplayMode: .original)

        let wrongTransform = await store.prepareChapter(
            1,
            count: 3,
            transform: .traditional,
            pdfDisplayMode: .original
        )
        XCTAssertEqual(wrongTransform, .staleConfiguration)

        let wrongMode = await store.prepareAdjacentEdge(
            direction: .next,
            targetIndex: 1,
            count: 3,
            transform: .original,
            pdfDisplayMode: .reflow
        )
        XCTAssertEqual(wrongMode, .staleConfiguration)
        XCTAssertNil(store.adjacentLoadStatus)
        XCTAssertNil(store.error)
    }

    func testOutOfBoundsAndCancellationDoNotSurfaceBlockingOrAdjacentErrors() async {
        let reader = StubLocalChapterReader { index, _, mode in
            makeStubChapter(index: index, pdfDisplayMode: mode)
        }
        let store = LocalBookPagingStore(reader: reader)
        await store.load(index: 0, count: 1, transform: .original, pdfDisplayMode: .original)

        let oob = await store.prepareAdjacentEdge(
            direction: .next,
            targetIndex: 1,
            count: 1,
            transform: .original,
            pdfDisplayMode: .original
        )
        XCTAssertEqual(oob, .outOfBounds)
        XCTAssertNil(store.adjacentLoadStatus)
        XCTAssertNil(store.error)

        let started = expectation(description: "adjacent read started")
        let slowReader = StubLocalChapterReader { index, _, mode in
            if index == 0 {
                return makeStubChapter(index: 0, pdfDisplayMode: mode)
            }
            if index == 1 {
                started.fulfill()
                try await Task.sleep(nanoseconds: 5_000_000_000)
            }
            throw StubLocalChapterError.readFailed("should be cancelled")
        }
        let slowStore = LocalBookPagingStore(reader: slowReader)
        await slowStore.load(index: 0, count: 2, transform: .original, pdfDisplayMode: .original)

        let task = Task {
            await slowStore.prepareAdjacentEdge(
                direction: .next,
                targetIndex: 1,
                count: 2,
                transform: .original,
                pdfDisplayMode: .original
            )
        }
        await fulfillment(of: [started], timeout: 1.0)
        slowStore.cancelAdjacentLoad()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertNil(slowStore.adjacentLoadStatus)
        XCTAssertNil(slowStore.error)
    }

    func testCurrentChapterLoadFailureStillWritesBlockingError() async {
        let reader = StubLocalChapterReader { _, _, _ in
            throw StubLocalChapterError.readFailed("当前章损坏")
        }
        let store = LocalBookPagingStore(reader: reader)

        await store.load(index: 0, count: 2, transform: .original, pdfDisplayMode: .original)
        XCTAssertEqual(store.error, "当前章损坏")
        XCTAssertNil(store.adjacentLoadStatus)
    }
}
