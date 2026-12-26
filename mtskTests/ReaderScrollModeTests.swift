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

    func testBackgroundFramePrewarmAndFontLayoutInvalidation() async {
        let frameCache = MTSKReaderTextFrameCache()

        let attr20 = NSAttributedString(
            string: "这是一段用于测试非主执行域 CoreText 帧缓存预热、异步光栅化与字体布局失效的正文内容。",
            attributes: [.font: UIFont.systemFont(ofSize: 20)]
        )
        let attr24 = NSAttributedString(
            string: attr20.string,
            attributes: [.font: UIFont.systemFont(ofSize: 24)]
        )
        let sizeA = CGSize(width: 350, height: 120)
        let sizeB = CGSize(width: 280, height: 120)

        let queue = DispatchQueue(label: "com.mantou.mtsk.tests.framePrewarm")
        let prewarmResult: (offMain: Bool, didBuild: Bool) = await withCheckedContinuation { continuation in
            queue.async {
                let didBuild = frameCache.prewarm(for: attr20, size: sizeA)
                continuation.resume(returning: (!Thread.isMainThread, didBuild))
            }
        }
        XCTAssertTrue(prewarmResult.offMain)
        XCTAssertTrue(prewarmResult.didBuild)
        XCTAssertTrue(frameCache.isCached(for: attr20, size: sizeA))

        let cached = frameCache.frame(for: attr20, size: sizeA)
        let textView = MTSKTextReadTV(frame: CGRect(origin: .zero, size: sizeA))
        XCTAssertTrue(textView.layer.drawsAsynchronously)
        textView.attributedString = attr20
        XCTAssertTrue(textView.frameRef === cached.frame)
        XCTAssertNotNil(textView.laidOutLines)
        // Second layout pass with identical bounds must not rebuild frameRef.
        XCTAssertFalse(textView.updateFrameRef())

        // Layout width change must miss cache and build a distinct CTFrame.
        XCTAssertFalse(frameCache.isCached(for: attr20, size: sizeB))
        XCTAssertFalse(frameCache.frame(for: attr20, size: sizeB).frame === cached.frame)

        // Font change must miss cache and build a distinct CTFrame.
        XCTAssertFalse(frameCache.isCached(for: attr24, size: sizeA))
        XCTAssertFalse(frameCache.frame(for: attr24, size: sizeA).frame === cached.frame)

        // Explicit invalidation on typography/layout reset clears cached entries.
        let otherReader = MTSKReaderTextFrameCache()
        otherReader.prewarm(for: attr20, size: sizeA)
        frameCache.removeAll()
        XCTAssertTrue(otherReader.isCached(for: attr20, size: sizeA))
        XCTAssertFalse(frameCache.isCached(for: attr20, size: sizeA))
    }

    func testBackgroundScrollChapterSlicingRunsOffMainThreadAndRespectsCancellation() async throws {
        let body = Array(repeating: "暮色沿着青石长街缓缓漫开，檐下灯笼逐一亮起，暖黄的光晕落在微湿的石板路上。", count: 24)
            .joined(separator: "\n\n")
        let config = MTSKReaderTypesettingConfig(
            turnPageType: 3,
            viewportBounds: CGRect(x: 0, y: 0, width: 390, height: 844)
        )
        let columnSize = CGSize(width: 350, height: 700)

        let outcome = await Task.detached(priority: .userInitiated) {
            let offMain = !Thread.isMainThread
            let sliced = MTSKReaderTypesettingPipeline.sliceScrollChapter(
                text: body,
                chapterTitle: "第一章 后台切片",
                columnSize: columnSize,
                config: config,
                shouldCancel: { false }
            )
            let cancelled = MTSKReaderTypesettingPipeline.sliceScrollChapter(
                text: body,
                chapterTitle: "第一章 后台切片",
                columnSize: columnSize,
                config: config,
                shouldCancel: { true }
            )
            return (offMain: offMain, sliced: sliced, cancelled: cancelled)
        }.value

        XCTAssertTrue(outcome.offMain)
        XCTAssertNil(outcome.cancelled)
        let result = try XCTUnwrap(outcome.sliced)
        XCTAssertFalse(result.slices.isEmpty)
        XCTAssertEqual(result.slices.count, result.heights.count)
    }

    func testSublinePositionSanitizationQuantizationAndSignatureMatching() {
        XCTAssertNil(ReaderScrollSublinePosition.sanitizeLineOffsetFraction(nil))
        XCTAssertNil(ReaderScrollSublinePosition.sanitizeLineOffsetFraction(.nan))
        XCTAssertNil(ReaderScrollSublinePosition.sanitizeLineOffsetFraction(.infinity))
        XCTAssertEqual(ReaderScrollSublinePosition.sanitizeLineOffsetFraction(-0.2), 0)
        XCTAssertEqual(ReaderScrollSublinePosition.sanitizeLineOffsetFraction(1.4), 0.99)
        XCTAssertEqual(ReaderScrollSublinePosition.quantizedLineOffsetFraction(0.456), 46)

        XCTAssertNil(ReaderScrollSublinePosition.sanitizeChapterHeaderOffset(-.infinity))
        XCTAssertEqual(ReaderScrollSublinePosition.sanitizeChapterHeaderOffset(-5), 0)
        XCTAssertEqual(ReaderScrollSublinePosition.quantizedChapterHeaderOffset(22.3), 45)

        let sigA = ReaderScrollSublinePosition.makeLayoutSignature(
            fontName: "",
            fontSize: 20,
            lineSpacing: 10,
            paragraphSpacing: 14,
            wordSpacing: 0,
            fontWeight: 0,
            headIndentCharacters: 2,
            alignmentRaw: 0,
            horizontalPadding: 20,
            titleFontSizeOffset: 1,
            titleFontWeight: 3,
            titleLineSpacing: 10,
            titleTopSpacing: 0,
            titleBottomSpacing: 14,
            screenWidth: 390,
            contentRevision: "rev-1"
        )
        let sigB = ReaderScrollSublinePosition.makeLayoutSignature(
            fontName: "",
            fontSize: 22,
            lineSpacing: 10,
            paragraphSpacing: 14,
            wordSpacing: 0,
            fontWeight: 0,
            headIndentCharacters: 2,
            alignmentRaw: 0,
            horizontalPadding: 20,
            titleFontSizeOffset: 1,
            titleFontWeight: 3,
            titleLineSpacing: 10,
            titleTopSpacing: 0,
            titleBottomSpacing: 14,
            screenWidth: 390,
            contentRevision: "rev-1"
        )

        // Header offset takes precedence over line fraction when both are supplied.
        let headerPos = ReaderScrollSublinePosition.normalized(
            lineOffsetFraction: 0.4,
            chapterHeaderOffset: 18.5,
            layoutSignature: sigA
        )
        XCTAssertNil(headerPos?.lineOffsetFraction)
        XCTAssertEqual(headerPos?.chapterHeaderOffset, 18.5)
        XCTAssertEqual(headerPos?.resolved(matching: sigA).chapterHeaderOffset, 18.5)
        XCTAssertNil(headerPos?.resolved(matching: sigA).lineOffsetFraction)
        XCTAssertNil(headerPos?.resolved(matching: sigB).chapterHeaderOffset)
        XCTAssertNil(headerPos?.resolved(matching: "").chapterHeaderOffset)

        let emptyPos = ReaderScrollSublinePosition.normalized(
            lineOffsetFraction: .nan,
            chapterHeaderOffset: nil,
            layoutSignature: sigA
        )
        XCTAssertNil(emptyPos)

        let location = ReaderPageLocation(
            pageIndex: 0,
            totalPages: 2,
            paragraphIndex: 0,
            textOffset: 0,
            progressPercent: 0,
            screenSize: ReaderScreenSize(width: 390, height: 844),
            pageText: "示例",
            lineOffsetFraction: 1.5,
            chapterHeaderOffset: -3
        )
        XCTAssertEqual(location.lineOffsetFraction, 0.99)
        XCTAssertEqual(location.chapterHeaderOffset, 0)

        let update = ReaderProgressUpdate(
            pageIndex: 0,
            totalPages: 2,
            paragraphIndex: 0,
            textOffset: 0,
            scrollOffset: 0,
            progressPercent: 0,
            fontSize: 20,
            lineHeight: 30,
            screenSize: ReaderScreenSize(width: 390, height: 844),
            readingMode: .verticalScroll,
            lineOffsetFraction: 0.42,
            chapterHeaderOffset: 12,
            layoutSignature: sigA
        )
        XCTAssertEqual(update.chapterHeaderOffset, 12)
        XCTAssertNil(update.lineOffsetFraction)
        XCTAssertEqual(update.layoutSignature, sigA)
    }

    func testChapterTitleBlockStoredAttributedTextAndSlicePrewarm() throws {
        let frameCache = MTSKReaderTextFrameCache()

        let block = try XCTUnwrap(
            MTSKChapterTitleBlock.make(
                title: "第十二章 预热测试",
                bodyFontSize: 20,
                width: 350,
                availableHeight: 700
            )
        )
        XCTAssertTrue(block.attributedText === block.attributedText)
        XCTAssertTrue(block.attributedText(truncatingTail: false) === block.attributedText)
        XCTAssertFalse(block.attributedText(truncatingTail: true) === block.attributedText)

        let body = Array(repeating: "风吹过长街，灯影摇晃，远处的钟声缓缓传来，落在寂静的石阶上。", count: 40)
            .joined(separator: "\n\n")
        let config = MTSKReaderTypesettingConfig(
            turnPageType: 3,
            viewportBounds: CGRect(x: 0, y: 0, width: 390, height: 844)
        )
        let columnSize = CGSize(width: 350, height: 700)
        let leading = try XCTUnwrap(
            MTSKReaderTypesettingPipeline.sliceScrollChapter(
                text: body,
                chapterTitle: "第十二章 预热测试",
                columnSize: columnSize,
                config: config,
                prewarmBoundary: .leading,
                frameCache: frameCache,
                displayScale: 2
            )
        )
        XCTAssertNotNil(leading.titleBlock)
        XCTAssertEqual(leading.titleWidth, columnSize.width, accuracy: 0.01)
        let firstHeight = (max(0, leading.heights[0]) * 2).rounded() / 2
        XCTAssertTrue(
            frameCache.isCached(
                for: leading.slices[0].attributedString,
                size: CGSize(width: 350, height: firstHeight)
            )
        )

        frameCache.removeAll()
        let trailing = try XCTUnwrap(
            MTSKReaderTypesettingPipeline.sliceScrollChapter(
                text: body,
                chapterTitle: "第十二章 预热测试",
                columnSize: columnSize,
                config: config,
                prewarmBoundary: .trailing,
                frameCache: frameCache,
                displayScale: 2
            )
        )
        let lastIndex = trailing.slices.count - 1
        let lastHeight = (max(0, trailing.heights[lastIndex]) * 2).rounded() / 2
        XCTAssertTrue(
            frameCache.isCached(
                for: trailing.slices[lastIndex].attributedString,
                size: CGSize(width: 350, height: lastHeight)
            )
        )
    }

    func testClampedEndOfChapterRestoreUnclampsOnNextChapterAndResolvesAtEndOfBook() {
        let container = MTSKReadScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        container.view.layoutIfNeeded()

        let ch1 = makeChapter(index: 1, title: "第一章 截断恢复", heights: [500, 500, 500])
        let ch2 = makeChapter(index: 2, title: "第二章 追加章节", heights: [500, 500])
        let targetSlice = ch1.slices[2]
        let targetOffset = targetSlice.sourceUTF16Range.location + targetSlice.sourceUTF16Range.length / 2

        container.setChapters(
            [ch1],
            scrollToChapter: 1,
            initialPage: 2,
            initialTextOffset: targetOffset
        )
        XCTAssertTrue(container.isRestoringClampedPosition)
        XCTAssertEqual(container.pendingClampedTargetTextOffset, targetOffset)
        let clampedY = container.tableView.contentOffset.y

        // Appending next chapter expands contentSize and unclamps the saved target offset.
        container.syncChapters([ch1, ch2], anchorChapterIndex: 1)
        XCTAssertFalse(container.isRestoringClampedPosition)
        XCTAssertGreaterThan(container.tableView.contentOffset.y, clampedY)

        // Dragging cancels a pending clamped restore immediately.
        container.setChapters(
            [ch1],
            scrollToChapter: 1,
            initialPage: 2,
            initialTextOffset: targetOffset
        )
        XCTAssertTrue(container.isRestoringClampedPosition)
        container.scrollViewWillBeginDragging(container.tableView)
        XCTAssertFalse(container.isRestoringClampedPosition)

        // At true end-of-book, resolvePendingClampedRestoreAtEndOfBookIfVisible clears protection.
        container.setChapters(
            [ch1],
            scrollToChapter: 1,
            initialPage: 2,
            initialTextOffset: targetOffset
        )
        XCTAssertTrue(container.isRestoringClampedPosition)
        XCTAssertTrue(container.resolvePendingClampedRestoreAtEndOfBookIfVisible())
        XCTAssertFalse(container.isRestoringClampedPosition)
    }

    func testSublineAndChapterHeaderRestoreAccuracy() throws {
        let container = MTSKReadScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        container.view.layoutIfNeeded()

        let longBody = Array(repeating: "山雨欲来风满楼，庭前青竹在暮色中轻轻摇曳，石桌上茶香渐散。", count: 40)
            .joined(separator: "\n\n")
        let config = MTSKReaderTypesettingConfig(
            turnPageType: 3,
            viewportBounds: container.view.bounds
        )
        let sliced = try XCTUnwrap(
            MTSKReaderTypesettingPipeline.sliceScrollChapter(
                text: longBody,
                chapterTitle: "第一章 标题半行测试\n副标题换行测试",
                columnSize: CGSize(width: 350, height: 700),
                config: config
            )
        )
        let chapter = MTSKReadScrollContainer.ChapterSlice(
            chapterIndex: 0,
            chapterID: "ch-0",
            chapterTitle: sliced.displayTitle,
            slices: sliced.slices,
            heights: sliced.heights,
            sourceID: "test",
            chapterURL: "ch-0",
            titleMediaSource: "",
            contentRevision: "rev-0",
            precomputedTitleBlock: sliced.titleBlock,
            precomputedTitleWidth: sliced.titleWidth
        )

        // 1. Chapter header offset restores within the title block region.
        let headerHeight = container.chapterHeaderMetrics(for: chapter.chapterTitle, width: 350).totalHeight
        XCTAssertGreaterThan(headerHeight, 20)
        let targetHeader = min(headerHeight - 2, 18)
        container.setChapters([chapter], scrollToChapter: 0, initialPage: 0, initialTextOffset: 0, initialHeaderOffset: targetHeader)
        let restoredHeader = try XCTUnwrap(container.viewportSample?.headerOffset)
        XCTAssertEqual(restoredHeader, targetHeader, accuracy: 1.5)

        // 2. Line-0 half-line restore with textOffset == 0 must not snap back to 0.
        container.setChapters(
            [chapter],
            scrollToChapter: 0,
            initialPage: 0,
            initialTextOffset: 0,
            initialHeaderOffset: nil,
            initialLineOffsetFraction: 0.45
        )
        XCTAssertNil(container.viewportSample?.headerOffset)
        let lineAnchor = try XCTUnwrap(container.viewportSample)
        XCTAssertEqual(lineAnchor.textOffset, 0)
        XCTAssertEqual(lineAnchor.lineOffsetFraction ?? -1, 0.45, accuracy: 0.12)
    }

    func testAppendOnlySyncFastPathPreservesOffsetWithPrecomputedTitleBlock() throws {
        let container = MTSKReadScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        container.view.layoutIfNeeded()

        let base1 = makeChapter(index: 1, title: "第一章 预计算标题", heights: [520, 480])
        let titleBlock = try XCTUnwrap(
            MTSKChapterTitleBlock.make(
                title: base1.chapterTitle,
                bodyFontSize: container.fontSize,
                fontName: container.fontName,
                fontWeight: container.fontWeight,
                style: container.titleStyle,
                width: 350,
                availableHeight: container.viewportLayout?.columnSize.height
            )
        )
        let ch1 = MTSKReadScrollContainer.ChapterSlice(
            chapterIndex: base1.chapterIndex,
            chapterID: base1.chapterID,
            chapterTitle: base1.chapterTitle,
            slices: base1.slices,
            heights: base1.heights,
            sourceID: base1.sourceID,
            chapterURL: base1.chapterURL,
            titleMediaSource: base1.titleMediaSource,
            contentRevision: base1.contentRevision,
            precomputedTitleBlock: titleBlock,
            precomputedTitleWidth: 350
        )
        let ch2 = makeChapter(index: 2, title: "第二章 尾部追加", heights: [500, 480])
        let expectedHeader = container.chapterHeaderMetrics(for: base1.chapterTitle, width: 350).totalHeight
        XCTAssertEqual(
            container.sectionHeight(for: ch1),
            520 + 480 + expectedHeader + container.chapterEndSpacing,
            accuracy: 0.01
        )

        container.setChapters([ch1], scrollToChapter: 1)
        container.tableView.contentOffset.y = 140
        container.tableView.layoutIfNeeded()
        let beforeY = container.tableView.contentOffset.y

        container.syncChapters([ch1, ch2], anchorChapterIndex: 1)
        XCTAssertEqual(container.chapters.map(\.chapterIndex), [1, 2])
        XCTAssertEqual(container.tableView.contentOffset.y, beforeY, accuracy: 0.5)
    }

    func testOnlineProgressCommitGateProtectsClampedEndOfChapterUntilNextChapterOrDrag() async {
        let container = MTSKReadScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        container.view.layoutIfNeeded()

        let ch1 = makeChapter(index: 1, title: "第一章 章末持久化保护", heights: [500, 500, 500])
        let ch2 = makeChapter(index: 2, title: "第二章 后续章节", heights: [500, 500])
        let targetSlice = ch1.slices[2]
        let savedOffset = targetSlice.sourceUTF16Range.location + targetSlice.sourceUTF16Range.length / 2
        var persistedOffsets: [Int] = []
        var persistedStore = savedOffset
        var gate = ReaderProgressCommitStateMachine()

        func makeSelection(
            chapter: MTSKReadScrollContainer.ChapterSlice,
            pageIndex: Int,
            textOffset: Int,
            isClamped: Bool,
            isScrolling: Bool = false
        ) -> ReaderVisiblePageSelection {
            let total = chapter.slices.count
            let location = ReaderPageLocation(
                pageIndex: pageIndex,
                totalPages: total,
                paragraphIndex: 0,
                textOffset: textOffset,
                progressPercent: ReaderProgressUpdate.progressPercent(pageIndex: pageIndex, totalPages: total),
                screenSize: ReaderScreenSize(width: 390, height: 844),
                pageText: "示例"
            )
            return ReaderVisiblePageSelection(
                id: ReaderPageID(chapterID: chapter.chapterID, pageIndex: pageIndex),
                bookID: "book-1",
                chapterID: chapter.chapterID,
                chapterURL: chapter.chapterURL,
                chapterTitle: chapter.chapterTitle,
                chapterIndex: chapter.chapterIndex,
                sourceID: chapter.sourceID,
                pageIndex: pageIndex,
                totalPages: total,
                location: location,
                isRestoringClampedPosition: isClamped,
                isActivelyScrolling: isScrolling
            )
        }

        // 1. Reopen near end of ch1 without ch2 -> clamped restore suppresses writes even past debounce and flush.
        container.setChapters([ch1], scrollToChapter: 1, initialPage: 2, initialTextOffset: savedOffset)
        XCTAssertTrue(container.isRestoringClampedPosition)
        let clampedSelection = makeSelection(
            chapter: ch1,
            pageIndex: 1,
            textOffset: container.viewportSample?.textOffset ?? 0,
            isClamped: container.isRestoringClampedPosition
        )
        XCTAssertEqual(gate.receive(clampedSelection), .suppress)
        try? await Task.sleep(nanoseconds: 120_000_000)
        if let flushSelection = gate.selectionForFlush() {
            persistedStore = flushSelection.location.textOffset
            persistedOffsets.append(flushSelection.location.textOffset)
        }
        XCTAssertEqual(persistedStore, savedOffset)
        XCTAssertTrue(persistedOffsets.isEmpty)

        // 2. Next chapter arrives -> container unclamps and gate commits the true settled offset.
        container.syncChapters([ch1, ch2], anchorChapterIndex: 1)
        XCTAssertFalse(container.isRestoringClampedPosition)
        let settledOffset = container.viewportSample?.textOffset ?? savedOffset
        let settledSelection = makeSelection(
            chapter: ch1,
            pageIndex: 2,
            textOffset: settledOffset,
            isClamped: container.isRestoringClampedPosition
        )
        if case .commit(let confirmed) = gate.receive(settledSelection) {
            persistedStore = confirmed.location.textOffset
            persistedOffsets.append(confirmed.location.textOffset)
        } else {
            XCTFail("Expected .commit after unclamping")
        }
        XCTAssertEqual(persistedStore, settledOffset)
        XCTAssertEqual(persistedOffsets.count, 1)

        // 3. Re-enter clamped restore and simulate user drag -> protection clears and writes resume.
        gate.resetForChapterSwitch()
        container.setChapters([ch1], scrollToChapter: 1, initialPage: 2, initialTextOffset: savedOffset)
        XCTAssertTrue(container.isRestoringClampedPosition)
        container.scrollViewWillBeginDragging(container.tableView)
        XCTAssertFalse(container.isRestoringClampedPosition)
        let afterDragSelection = makeSelection(
            chapter: ch1,
            pageIndex: 1,
            textOffset: 40,
            isClamped: container.isRestoringClampedPosition
        )
        if case .commit(let confirmed) = gate.receive(afterDragSelection) {
            persistedStore = confirmed.location.textOffset
            persistedOffsets.append(confirmed.location.textOffset)
        } else {
            XCTFail("Expected .commit after user drag clears clamped restore")
        }
        XCTAssertEqual(persistedStore, 40)
        XCTAssertEqual(persistedOffsets.count, 2)
    }

    func testOnlineProgressCommitGateFlushPreservesPreviousConfirmedSnapshotDuringClampedRestore() {
        var gate = ReaderProgressCommitStateMachine()

        let ch1Confirmed = ReaderVisiblePageSelection(
            id: ReaderPageID(chapterID: "ch-1", pageIndex: 2),
            bookID: "book-1",
            chapterID: "ch-1",
            chapterURL: "ch-1",
            chapterTitle: "第一章",
            chapterIndex: 1,
            sourceID: "src-1",
            pageIndex: 2,
            totalPages: 5,
            location: ReaderPageLocation(
                pageIndex: 2,
                totalPages: 5,
                paragraphIndex: 0,
                textOffset: 420,
                progressPercent: 0.5,
                screenSize: ReaderScreenSize(width: 390, height: 844),
                pageText: "第一章已确认位置"
            )
        )
        XCTAssertEqual(gate.receive(ch1Confirmed), .commit(ch1Confirmed))
        XCTAssertEqual(gate.receive(ch1Confirmed), .suppress)
        let sameCoordinates = ReaderVisiblePageSelection(
            id: ReaderPageID(chapterID: "ch-2", pageIndex: 2), bookID: "book-1",
            chapterID: "ch-2", chapterURL: "ch-2", chapterTitle: "第二章", chapterIndex: 2,
            sourceID: ch1Confirmed.sourceID, pageIndex: 2, totalPages: 5, location: ch1Confirmed.location
        )
        XCTAssertEqual(gate.receive(sameCoordinates), .commit(sameCoordinates))
        XCTAssertEqual(gate.receive(ch1Confirmed), .commit(ch1Confirmed))

        let ch2Clamped = ReaderVisiblePageSelection(
            id: ReaderPageID(chapterID: "ch-2", pageIndex: 0),
            bookID: "book-1",
            chapterID: "ch-2",
            chapterURL: "ch-2",
            chapterTitle: "第二章",
            chapterIndex: 2,
            sourceID: "src-1",
            pageIndex: 0,
            totalPages: 4,
            location: ReaderPageLocation(
                pageIndex: 0,
                totalPages: 4,
                paragraphIndex: 0,
                textOffset: 10,
                progressPercent: 0,
                screenSize: ReaderScreenSize(width: 390, height: 844),
                pageText: "第二章临时截断"
            ),
            isRestoringClampedPosition: true
        )
        XCTAssertEqual(gate.receive(ch2Clamped), .suppress)
        XCTAssertTrue(gate.isRestoringClampedPosition)

        // Flush during clamped restore must keep ch1's complete confirmed snapshot intact.
        let flushed = gate.selectionForFlush()
        XCTAssertEqual(flushed, ch1Confirmed)
        XCTAssertEqual(flushed?.chapterID, "ch-1")
        XCTAssertEqual(flushed?.location.textOffset, 420)

        // Active scroll defers immediate debounced commit while updating flush snapshot to live reading state.
        let ch2Scrolling = ReaderVisiblePageSelection(
            id: ReaderPageID(chapterID: "ch-2", pageIndex: 1),
            bookID: "book-1",
            chapterID: "ch-2",
            chapterURL: "ch-2",
            chapterTitle: "第二章",
            chapterIndex: 2,
            sourceID: "src-1",
            pageIndex: 1,
            totalPages: 4,
            location: ReaderPageLocation(
                pageIndex: 1,
                totalPages: 4,
                paragraphIndex: 0,
                textOffset: 120,
                progressPercent: 1.0 / 3.0,
                screenSize: ReaderScreenSize(width: 390, height: 844),
                pageText: "第二章滚动中"
            ),
            isRestoringClampedPosition: false,
            isActivelyScrolling: true
        )
        XCTAssertEqual(gate.receive(ch2Scrolling), .deferWhileScrolling(ch2Scrolling))
        XCTAssertEqual(gate.selectionForFlush(), ch2Scrolling)
    }
}
#endif
