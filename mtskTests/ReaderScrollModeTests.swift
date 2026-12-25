import XCTest
#if canImport(UIKit)
import UIKit
@testable import mtsk

@MainActor
final class ReaderScrollModeTests: XCTestCase {
    private func makeSlice(text: String, location: Int = 0) -> MTSKTextSlice {
        let attr = NSAttributedString(
            string: text,
            attributes: [.font: UIFont.systemFont(ofSize: 20)]
        )
        return MTSKTextSlice(
            attributedString: attr,
            sourceUTF16Range: NSRange(location: location, length: attr.length)
        )
    }

    private func makeChapter(index: Int, title: String, heights: [CGFloat]) -> MTSKReadScrollContainer.ChapterSlice {
        var offset = 0
        let slices = heights.enumerated().map { row, _ -> MTSKTextSlice in
            let text = "第\(index)章第\(row + 1)段正文内容，用于验证连续滚动章间留白与偏移补偿。"
            let slice = makeSlice(text: text, location: offset)
            offset += slice.sourceUTF16Range.length
            return slice
        }
        return MTSKReadScrollContainer.ChapterSlice(
            chapterIndex: index,
            chapterID: "ch-\(index)",
            chapterTitle: title,
            slices: slices,
            heights: heights,
            sourceID: "test",
            chapterURL: "ch-\(index)",
            titleMediaSource: "",
            contentRevision: "rev-\(index)"
        )
    }

    func testChapterEndSpacingAndSectionHeightContract() {
        let container = MTSKReadScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        container.view.layoutIfNeeded()

        // Default header metrics contract must remain unchanged.
        let defaultHeader = container.chapterHeaderMetrics(for: "第一章 山雨欲来", width: 350)
        XCTAssertEqual(defaultHeader.topSpacing, 0)
        XCTAssertEqual(defaultHeader.bottomSpacing, 14)

        // chapterEndSpacing scales with fontSize (~34pt at 20pt body), deducts positive titleStyle.topSpacing,
        // and keeps a 16pt minimum floor so user-configured spacing is never doubled.
        container.titleStyle = .standard
        container.fontSize = 14
        XCTAssertEqual(container.chapterEndSpacing, 32)
        container.fontSize = 20
        XCTAssertEqual(container.chapterEndSpacing, 34)
        container.fontSize = 24
        XCTAssertEqual(container.chapterEndSpacing, round(24 * 1.7))

        container.fontSize = 20
        container.titleStyle = MTSKChapterTitleStyle(topSpacing: 14)
        XCTAssertEqual(container.chapterEndSpacing, 20)
        container.titleStyle = MTSKChapterTitleStyle(topSpacing: 40)
        XCTAssertEqual(container.chapterEndSpacing, 16)

        container.titleStyle = .standard
        container.fontSize = 20

        let singleSlice = makeChapter(index: 0, title: "第一章 单片", heights: [220])
        let multiSlice = makeChapter(index: 1, title: "第二章 多片", heights: [300, 260, 180])
        container.setChapters([singleSlice, multiSlice], scrollToChapter: 0)

        let gap = container.chapterEndSpacing
        let singleHeader = container.chapterHeaderMetrics(for: singleSlice.chapterTitle, width: 350)
        let singleRow0 = container.tableView(container.tableView, heightForRowAt: IndexPath(row: 0, section: 0))
        XCTAssertEqual(singleRow0, 220 + singleHeader.totalHeight + gap, accuracy: 0.01)
        XCTAssertEqual(container.sectionHeight(for: singleSlice), singleRow0, accuracy: 0.01)

        let multiHeader = container.chapterHeaderMetrics(for: multiSlice.chapterTitle, width: 350)
        let multiRow0 = container.tableView(container.tableView, heightForRowAt: IndexPath(row: 0, section: 1))
        let multiRow1 = container.tableView(container.tableView, heightForRowAt: IndexPath(row: 1, section: 1))
        let multiRow2 = container.tableView(container.tableView, heightForRowAt: IndexPath(row: 2, section: 1))
        XCTAssertEqual(multiRow0, 300 + multiHeader.totalHeight, accuracy: 0.01)
        XCTAssertEqual(multiRow1, 260, accuracy: 0.01)
        XCTAssertEqual(multiRow2, 180 + gap, accuracy: 0.01)
        XCTAssertEqual(
            container.sectionHeight(for: multiSlice),
            multiRow0 + multiRow1 + multiRow2,
            accuracy: 0.01
        )

        // Cell textView height must exclude trailingSpacing so text frame matches baseHeight.
        let cell = MTSKReadScrollCell(style: .default, reuseIdentifier: MTSKReadScrollCell.reuseID)
        cell.frame = CGRect(x: 0, y: 0, width: 390, height: 180 + gap)
        cell.contentView.frame = cell.bounds
        cell.bodyLeft = 20
        cell.bodyRight = 20
        cell.chapterHeaderLabel.isHidden = true
        cell.trailingSpacing = gap
        cell.layoutSubviews()
        XCTAssertEqual(cell.textView.frame.height, 180, accuracy: 0.01)
    }

    func testDragPrependPreservesOffsetWhileTapEdgeAdvancesOnePage() {
        let container = MTSKReadScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        container.view.layoutIfNeeded()

        let ch1 = makeChapter(index: 1, title: "第一章", heights: [500, 480, 420])
        let ch2 = makeChapter(index: 2, title: "第二章", heights: [520, 480, 460])
        let ch3 = makeChapter(index: 3, title: "第三章", heights: [500, 480])

        // 1. Drag/overscroll prepend: Ch 2 stays pinned at exact offset (no jump to Ch 1 last page).
        container.setChapters([ch2], scrollToChapter: 2)
        container.tableView.contentOffset.y = 120
        container.tableView.layoutIfNeeded()
        let initialOffset = container.tableView.contentOffset.y

        container.syncChapters([ch1, ch2], anchorChapterIndex: 2)
        XCTAssertEqual(container.chapters.map(\.chapterIndex), [1, 2])
        XCTAssertEqual(
            container.tableView.contentOffset.y,
            initialOffset + container.sectionHeight(for: ch1),
            accuracy: 1.0
        )

        // 2. Bottom append: ΔY == 0, contentOffset.y unchanged.
        let offsetBeforeAppend = container.tableView.contentOffset.y
        container.syncChapters([ch1, ch2, ch3], anchorChapterIndex: 2)
        XCTAssertEqual(container.chapters.map(\.chapterIndex), [1, 2, 3])
        XCTAssertEqual(container.tableView.contentOffset.y, offsetBeforeAppend, accuracy: 0.5)

        // 3. Tap-zone at top edge of uncached chapter: advances one page upward once Ch 1 attaches.
        container.setChapters([ch2], scrollToChapter: 2)
        XCTAssertEqual(container.tableView.contentOffset.y, 0, accuracy: 0.5)
        container.performTapAction(.previous)
        container.syncChapters([ch1, ch2], anchorChapterIndex: 2)
        let expectedStep = max(44, container.tableView.bounds.height - 44)
        XCTAssertEqual(
            container.tableView.contentOffset.y,
            max(0, container.sectionHeight(for: ch1) - expectedStep),
            accuracy: 1.0
        )

        // 4. Tap-zone at top edge is cancelled if user starts dragging before load finishes.
        container.setChapters([ch2], scrollToChapter: 2)
        container.performTapAction(.previous)
        container.scrollViewWillBeginDragging(container.tableView)
        container.syncChapters([ch1, ch2], anchorChapterIndex: 2)
        XCTAssertEqual(
            container.tableView.contentOffset.y,
            container.sectionHeight(for: ch1),
            accuracy: 1.0
        )
    }

    func testTextViewFrameCachePrewarmAndAsyncDrawing() {
        let attr = NSAttributedString(
            string: "这是一段用于测试 CoreText 帧缓存预热与异步图层光栅化的连续滚动正文内容。",
            attributes: [.font: UIFont.systemFont(ofSize: 20)]
        )
        let size = CGSize(width: 350, height: 120)

        MTSKTextReadTV.prewarmFrame(for: attr, size: size)
        XCTAssertTrue(MTSKTextReadTV.isFrameCached(for: attr, size: size))

        let textView = MTSKTextReadTV(frame: CGRect(origin: .zero, size: size))
        XCTAssertTrue(textView.layer.drawsAsynchronously)
        textView.attributedString = attr
        XCTAssertNotNil(textView.frameRef)
        XCTAssertNotNil(textView.laidOutLines)
        // Second layout pass with identical bounds must not rebuild frameRef.
        XCTAssertFalse(textView.updateFrameRef())
    }
}
#endif
