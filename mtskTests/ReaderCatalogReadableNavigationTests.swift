//
//  ReaderCatalogReadableNavigationTests.swift
//  mtskTests
//
//  覆盖目录可读章节查询与逻辑邻章/距离语义（R03–R04）：
//  - S3 非连续目录：0=甲, 1=分卷, 2=空链, 3=导航, 4=乙, 5=丙；
//  - 0.prev == .boundary（无 index 0 自环）；
//  - 合法“分页当章节”条目（catalogPageChapterKey 或“第1页”标题）保留为可读章节；
//  - 单章、全导航、连续分卷边界条件；
//  - 逻辑可读跳数（logicalReadableDistance）。
//

import Foundation
import XCTest
@testable import mtsk

final class ReaderCatalogReadableNavigationTests: XCTestCase {
    private let bookID = "src-1::https://example.com/book/123"

    private func makeChapter(
        index: Int,
        title: String,
        url: String,
        isVolume: Bool = false,
        ruleVariables: [String: String] = [:]
    ) -> ChapterItem {
        ChapterItem(
            sourceID: "src-1",
            title: title,
            url: url,
            detailUrl: "https://example.com/book/123",
            bookUrl: "https://example.com/book/123",
            index: index,
            isVolume: isVolume,
            ruleVariables: ruleVariables
        )
    }

    private func makeS3Chapters() -> [ChapterItem] {
        [
            makeChapter(index: 0, title: "第一章 甲", url: "https://example.com/ch/0"),
            makeChapter(index: 1, title: "第一卷 正文卷", url: "https://example.com/vol/1", isVolume: true),
            makeChapter(index: 2, title: "第二章 空链", url: "   "),
            makeChapter(index: 3, title: "返回目录", url: "https://example.com/book/123"),
            makeChapter(index: 4, title: "第三章 乙", url: "https://example.com/ch/4"),
            makeChapter(index: 5, title: "第四章 丙", url: "https://example.com/ch/5")
        ]
    }

    func testS3NonContiguousCatalogSkipsVolumeEmptyAndNavigation() {
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: bookID)
        let chapters = makeS3Chapters()

        XCTAssertEqual(
            classifier.adjacentReadableChapter(direction: .previous, from: 0, in: chapters),
            .boundary
        )
        XCTAssertEqual(
            classifier.adjacentReadableChapter(direction: .next, from: 0, in: chapters),
            .chapter(index: 4, chapter: chapters[4])
        )

        let neighborhoodAt4 = classifier.readableNeighborhood(around: 4, in: chapters)
        XCTAssertEqual(neighborhoodAt4.centerIndex, 4)
        XCTAssertEqual(neighborhoodAt4.previous, .chapter(index: 0, chapter: chapters[0]))
        XCTAssertEqual(neighborhoodAt4.next, .chapter(index: 5, chapter: chapters[5]))
        XCTAssertEqual(neighborhoodAt4.previousIndex, 0)
        XCTAssertEqual(neighborhoodAt4.nextIndex, 5)

        let neighborhoodAt5 = classifier.readableNeighborhood(around: 5, in: chapters)
        XCTAssertEqual(neighborhoodAt5.previousIndex, 4)
        XCTAssertEqual(neighborhoodAt5.next, .boundary)
    }

    func testIndexZeroPreviousNeverSelfLoopsAndEmptyCatalogIsBoundary() {
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: bookID)
        let chapters = makeS3Chapters()

        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 0, in: chapters), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: -3, in: chapters), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 5, in: chapters), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 99, in: chapters), .boundary)

        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 0, in: []), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 0, in: []), .boundary)
        XCTAssertEqual(
            classifier.readableNeighborhood(around: 0, in: []),
            ReaderCatalogCoordinator.ReadableNeighborhood(centerIndex: 0, previous: .boundary, next: .boundary)
        )
    }

    func testLegitimatePagedAsChapterEntriesRemainReadable() {
        let rootURL = "https://example.com/"
        let detailBookID = "src-1::https://example.com/"
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: detailBookID)
        let chapters = [
            makeChapter(index: 0, title: "第1页", url: rootURL),
            makeChapter(
                index: 1,
                title: "正文第一部分",
                url: rootURL,
                ruleVariables: [XBSKernelService.catalogPageChapterKey: "1"]
            ),
            makeChapter(index: 2, title: "返回", url: rootURL),
            makeChapter(index: 3, title: "第2页", url: "https://example.com/page/2")
        ]

        XCTAssertTrue(classifier.isReadable(chapters[0]))
        XCTAssertTrue(classifier.isReadable(chapters[1]))
        XCTAssertFalse(classifier.isReadable(chapters[2]))
        XCTAssertTrue(classifier.isReadable(chapters[3]))
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 0, in: chapters).index, 1)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 1, in: chapters).index, 3)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 3, in: chapters).index, 1)
    }

    func testSingleChapterAllNavigationAndConsecutiveVolumes() {
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: bookID)

        let single = [makeChapter(index: 0, title: "第一章 唯一", url: "https://example.com/ch/0")]
        let singleNeighborhood = classifier.readableNeighborhood(around: 0, in: single)
        XCTAssertEqual(singleNeighborhood.previous, .boundary)
        XCTAssertEqual(singleNeighborhood.next, .boundary)

        let allNavigation = [
            makeChapter(index: 0, title: "目录", url: "https://example.com/book/123"),
            makeChapter(index: 1, title: "上一章", url: "https://example.com/prev"),
            makeChapter(index: 2, title: "下一章", url: "https://example.com/next")
        ]
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 0, in: allNavigation), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 2, in: allNavigation), .boundary)

        let consecutiveVolumes = [
            makeChapter(index: 0, title: "第一卷", url: "第一卷0", isVolume: true),
            makeChapter(index: 1, title: "第二卷", url: "第二卷1", isVolume: true),
            makeChapter(index: 2, title: "第一章 启程", url: "https://example.com/ch/start"),
            makeChapter(index: 3, title: "第三卷", url: "第三卷3", isVolume: true),
            makeChapter(index: 4, title: "第四卷", url: "第四卷4", isVolume: true),
            makeChapter(index: 5, title: "第二章 远航", url: "https://example.com/ch/voyage")
        ]
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 0, in: consecutiveVolumes).index, 2)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 2, in: consecutiveVolumes), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 2, in: consecutiveVolumes).index, 5)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 5, in: consecutiveVolumes).index, 2)
    }

    func testLogicalReadableDistanceCountsOnlyReadableSteps() {
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: bookID)
        let chapters = makeS3Chapters()

        XCTAssertEqual(classifier.logicalReadableDistance(from: 0, to: 0, in: chapters), 0)
        XCTAssertEqual(classifier.logicalReadableDistance(from: 0, to: 4, in: chapters), 1)
        XCTAssertEqual(classifier.logicalReadableDistance(from: 4, to: 0, in: chapters), 1)
        XCTAssertEqual(classifier.logicalReadableDistance(from: 0, to: 5, in: chapters), 2)
        XCTAssertEqual(classifier.logicalReadableDistance(from: 5, to: 0, in: chapters), 2)
        XCTAssertEqual(classifier.logicalReadableDistance(from: 4, to: 5, in: chapters), 1)
        XCTAssertEqual(classifier.logicalReadableDistance(from: 1, to: 4, in: chapters), 1)
        XCTAssertEqual(classifier.logicalReadableDistance(from: 1, to: 0, in: chapters), 1)
        XCTAssertEqual(classifier.logicalReadableDistance(from: 0, to: 0, in: []), 0)
    }

    func testUnreadableVolumeHeadersAndPlaceholdersAreSkippedWhileRealVolumeLinksStayReadable() {
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: bookID)
        let chapters = [
            makeChapter(index: 0, title: "第一章 甲", url: "https://example.com/ch/0"),
            makeChapter(index: 1, title: "第一卷", url: "#"),
            makeChapter(index: 2, title: "第二卷", url: "#vol1"),
            makeChapter(index: 3, title: "第三卷", url: "javascript:void(0)"),
            makeChapter(index: 4, title: "第四卷", url: "https://example.com/book/123"),
            makeChapter(index: 5, title: "第五卷", url: "https://example.com/book/123/vol1.html"),
            makeChapter(index: 6, title: "第二章 乙", url: "https://example.com/ch/2")
        ]

        XCTAssertTrue(classifier.isReadable(chapters[0]))
        XCTAssertFalse(classifier.isReadable(chapters[1]))
        XCTAssertFalse(classifier.isReadable(chapters[2]))
        XCTAssertFalse(classifier.isReadable(chapters[3]))
        XCTAssertFalse(classifier.isReadable(chapters[4]))
        XCTAssertTrue(classifier.isReadable(chapters[5]))
        XCTAssertTrue(classifier.isReadable(chapters[6]))
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 0, in: chapters).index, 5)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 5, in: chapters).index, 6)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 5, in: chapters).index, 0)

        XCTAssertFalse(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: "#", chapterTitle: "第一卷", bookID: bookID))
        XCTAssertFalse(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: "#vol1", chapterTitle: "第二卷", bookID: bookID))
        XCTAssertFalse(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: "javascript:void(0)", chapterTitle: "第三卷", bookID: bookID))
        XCTAssertFalse(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: "https://example.com/book/123", chapterTitle: "第四卷", bookID: bookID))
        XCTAssertTrue(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: "https://example.com/book/123/vol1.html", chapterTitle: "第五卷", bookID: bookID))
        XCTAssertTrue(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: nil, chapterTitle: "第一章", bookID: bookID))
    }
}
