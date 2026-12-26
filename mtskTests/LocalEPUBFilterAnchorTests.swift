import Foundation
import UIKit
import XCTest
@testable import mtsk

private final class LocalEPUBFilterSpyHostDelegate: MTSKReaderEngineHostDelegate {
    var completedTotalPages: [Int] = []

    func readerHost(_ host: MTSKReaderEngineHostViewController, didCompletePaginationWithTotalPages totalPages: Int) {
        completedTotalPages.append(totalPages)
    }

    func readerHostRequestPreviousChapter(_ host: MTSKReaderEngineHostViewController) {}
    func readerHostRequestNextChapter(_ host: MTSKReaderEngineHostViewController) {}
    func readerHostDidBeginUserNavigation(_ host: MTSKReaderEngineHostViewController) {}
    func readerHostDidTapCenter(_ host: MTSKReaderEngineHostViewController) {}
    func readerHost(_ host: MTSKReaderEngineHostViewController, didSelectText text: String) {}
    func readerHost(_ host: MTSKReaderEngineHostViewController, configureRole selection: ReaderRoleSelection) {}
    func readerHost(_ host: MTSKReaderEngineHostViewController, didPerformSelectionAction context: ReaderSelectionActionContext) {}
    func readerHostDidRequestSwipeUpExit(_ host: MTSKReaderEngineHostViewController) {}
    func readerHost(_ host: MTSKReaderEngineHostViewController, didTriggerSwipeGesture direction: ReaderSwipeDirection, action: ReaderSwipeGestureAction) {}
}

@MainActor
final class LocalEPUBFilterAnchorTests: XCTestCase {
    func testFilteredEPUBSameFileTwoTOCEntriesDeletesTextBeforeSecondAnchorAndJumpsToSecondHeading() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("epub-filter-anchor-\(UUID().uuidString)", isDirectory: true)
        let contentsDir = dir.appendingPathComponent("contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let part1Body = (1...24).map { idx in
            "<p>第一部分正文第 \(idx) 段：山雨欲来风满楼，长街青石映着檐角孤灯，这一节本身占满前两页正文，确保即便把广告全部清除，下一节标题依然位于后续页而非第 0 页。</p>"
        }.joined(separator: "\n")
        let beforePart2Ads = (1...80).map { idx in
            "<p>ADVERT_ITEM_\(idx)：这是一段在第二个标题之前、将被替换净化规则整段移除的冗余广告内容，确保原正文偏移远远超过过滤后的显示正文长度。</p>"
        }.joined(separator: "\n")
        let part2Body = (1...24).map { idx in
            "<p>第二部分正文第 \(idx) 段：风从青石长街深处吹过，檐下灯笼轻轻晃动，翻过旧卷仍能准确找到这一节标题所在的页面位置。</p>"
        }.joined(separator: "\n")

        let xhtml = """
        <?xml version="1.0" encoding="utf-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <head><title>合集章</title></head>
        <body>
          <h2 id="part1">第一部分标题</h2>
          \(part1Body)
          <p>ADVERT_START</p>
          \(beforePart2Ads)
          <p>ADVERT_END</p>
          <h2 id="part2">第二部分标题</h2>
          \(part2Body)
        </body>
        </html>
        """
        try Data(xhtml.utf8).write(to: contentsDir.appendingPathComponent("ch1.xhtml"))

        let book = LocalBook(
            id: "epub-filter-anchor-book",
            title: "净化锚点测试书",
            author: "Tester",
            format: .epub,
            chapters: [.init(path: "ch1.xhtml", title: "合集章")],
            navigation: [
                .init(path: "ch1.xhtml#part1", title: "第一部分"),
                .init(path: "ch1.xhtml#part2", title: "第二部分")
            ],
            coverPath: nil,
            importedAt: Date()
        )

        let reader = LocalBookPublicationReader(book: book, directoryURL: dir)
        let chapter = try await reader.chapter(at: 0)

        let rawPart1 = try XCTUnwrap(chapter.anchors["part1"])
        let rawPart2 = try XCTUnwrap(chapter.anchors["part2"])
        XCTAssertLessThan(rawPart1, rawPart2)

        let rule = ReaderFilterRule(
            name: "清除广告块",
            pattern: "ADVERT_START.*?ADVERT_END\\s*",
            replacement: "",
            isRegex: true,
            isEnabled: true,
            scopeTitle: false,
            scopeContent: true
        )
        let filter = ReaderContentFilter(config: ReaderFilterConfig(rules: [rule]))
        let resolved = LocalBookFilteredContentResolver.resolve(
            text: chapter.text,
            anchors: chapter.anchors,
            filter: filter,
            allowsFilter: true
        )

        // Confirm raw #part2 offset exceeded filtered length so using raw anchors would overshoot past chapter end.
        XCTAssertGreaterThan(rawPart2, resolved.text.utf16.count)
        XCTAssertFalse(resolved.text.contains("ADVERT_START"))
        XCTAssertFalse(resolved.text.contains("ADVERT_ITEM_"))

        let mappedPart2 = try XCTUnwrap(
            LocalBookFilteredContentResolver.anchorOffset(forFragment: "part2", in: resolved)
        )
        let expectedRange = (resolved.text as NSString).range(of: "第二部分标题")
        XCTAssertNotEqual(expectedRange.location, NSNotFound)
        XCTAssertEqual(mappedPart2, expectedRange.location)

        // Page 0 (first heading) must NOT prematurely clear `targetPath` when target is #part2 on a later page,
        // and paging to `mappedPart2` MUST land on the page containing "第二部分标题" and clear `targetPath`.
        let delegate = LocalEPUBFilterSpyHostDelegate()
        let host = MTSKReaderEngineHostViewController()
        host.delegate = delegate
        host.requiresAttachedWindow = false
        host.isViewportReady = true
        host.turnPageType = 0
        host.fontSize = 20
        host.lineSpacing = 10
        host.paragraphSpacing = 14
        host.horizontalPadding = 20
        host.topMargin = 40
        host.bottomMargin = 40
        host.pageTurnAnimationEnabled = false
        host.loadViewIfNeeded()
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
        host.view.layoutIfNeeded()

        host.updateContent(
            text: resolved.text,
            contentRevision: "filtered-epub-anchor-test",
            chapterTitle: "合集章",
            chapterIndex: 0,
            chapterID: "ch1",
            chapterURL: chapter.path,
            sourceID: "local",
            initialPageIndex: 0,
            initialTextOffset: mappedPart2,
            totalChapterCount: 1,
            adjacentCandidates: []
        )
        try await Task.sleep(nanoseconds: 50_000_000)

        let pageCount = try XCTUnwrap(delegate.completedTotalPages.last)
        XCTAssertGreaterThan(pageCount, 1)
        XCTAssertGreaterThan(host.currentPageIndex, 0)

        let visibleRange = try XCTUnwrap(host.currentVisibleSourceUTF16Range)
        let visiblePageText = (resolved.text as NSString).substring(with: visibleRange)
        XCTAssertTrue(visiblePageText.contains("第二部分标题"))

        XCTAssertFalse(
            LocalBookFilteredContentResolver.shouldClearTargetPath(
                fragment: "part2",
                in: resolved,
                visiblePageOffset: 0,
                visiblePageUTF16Length: max(1, visibleRange.length)
            )
        )
        XCTAssertTrue(
            LocalBookFilteredContentResolver.shouldClearTargetPath(
                fragment: "part2",
                in: resolved,
                visiblePageOffset: visibleRange.location,
                visiblePageUTF16Length: visibleRange.length
            )
        )
    }

    func testProgressUsesSourceCoordinatesWhenFilterRulesChange() {
        let raw = "👋开头广告。保留的句子。尾巴"
        let phrase = "保留的句子"
        let rawRange = (raw as NSString).range(of: phrase)
        let removal = ReaderFilterRule(name: "去广告", pattern: "广告。", replacement: "",
                                      isRegex: false, isEnabled: true, scopeTitle: false, scopeContent: true)
        let shorter = ReaderContentFilter(config: ReaderFilterConfig(rules: [removal]))
            .apply(to: raw, mappingAnchors: [:])
        let inserted = ReaderFilterRule(name: "添加段首", pattern: "^", replacement: "序章：",
                                       isRegex: true, isEnabled: true, scopeTitle: false, scopeContent: true)
        let longer = ReaderContentFilter(config: ReaderFilterConfig(rules: [inserted]))
            .apply(to: raw, mappingAnchors: [:])

        let visibleRange = (shorter.text as NSString).range(of: phrase)
        XCTAssertNotEqual(rawRange.location, visibleRange.location)
        let savedRange = shorter.sourceRange(forDisplayRange: visibleRange)
        XCTAssertEqual(savedRange, rawRange)
        XCTAssertEqual(shorter.displayRange(forSourceRange: savedRange), visibleRange)
        XCTAssertEqual(longer.displayRange(forSourceRange: savedRange), (longer.text as NSString).range(of: phrase))
        XCTAssertEqual(longer.sourceRange(forDisplayRange: NSRange(location: 0, length: 3)).length, 0)
        XCTAssertEqual(shorter.sourceOffset(forDisplayOffset: shorter.displayOffset(forSourceOffset: raw.utf16.count)), raw.utf16.count)
    }

    func testAnchorMappingHandlesMultipleRulesPunctuationAndDeletedAnchorSpan() {
        let rawText = "前缀。AD_ONE[待删]主体内容，这里有#目标点。尾部文字"
        let targetLocation = (rawText as NSString).range(of: "目标点").location
        let deletedLocation = (rawText as NSString).range(of: "待删").location
        let rawAnchors = [
            "target": targetLocation,
            "insideDeleted": deletedLocation + 1,
            "encoded id": targetLocation
        ]

        let rules = [
            ReaderFilterRule(
                name: "删广告",
                pattern: "AD_ONE",
                replacement: "",
                isRegex: false,
                isEnabled: true,
                scopeTitle: false,
                scopeContent: true
            ),
            ReaderFilterRule(
                name: "改标点前插前缀",
                pattern: "\\[待删\\]",
                replacement: "X",
                isRegex: true,
                isEnabled: true,
                scopeTitle: false,
                scopeContent: true
            )
        ]
        let config = ReaderFilterConfig(punctuationEnabled: true, punctuation: "。，", rules: rules)
        let filter = ReaderContentFilter(config: config)
        let resolved = filter.apply(to: rawText, mappingAnchors: rawAnchors)

        XCTAssertEqual(resolved.text, "前缀X主体内容这里有#目标点尾部文字")
        let expectedTarget = (resolved.text as NSString).range(of: "目标点").location
        XCTAssertEqual(
            LocalBookFilteredContentResolver.anchorOffset(forFragment: "target", in: resolved),
            expectedTarget
        )
        XCTAssertEqual(
            LocalBookFilteredContentResolver.anchorOffset(forFragment: "encoded id", in: resolved),
            expectedTarget
        )
        XCTAssertEqual(
            LocalBookFilteredContentResolver.anchorOffset(forFragment: "encoded%20id", in: resolved),
            expectedTarget
        )
        let deletedMapped = LocalBookFilteredContentResolver.anchorOffset(forFragment: "insideDeleted", in: resolved)
        XCTAssertEqual(deletedMapped, (resolved.text as NSString).range(of: "X").location)
    }

    func testDeduplicatingLeadingTitleStripsDuplicateHeadingAndShiftsOffsets() {
        let raw = "  第一章　Dawn  \r\n\r\n广告词。正文第一句。\n第二段目标词。"
        let nsRaw = raw as NSString
        let bodyRange = nsRaw.range(of: "正文第一句")
        let targetRange = nsRaw.range(of: "目标词")
        let anchors = ["body": bodyRange.location, "target": targetRange.location]

        // 无净化规则：去重后仅保留正文，锚点与源/显示偏移双向一致。
        let noFilter = ReaderContentFilter(config: ReaderFilterConfig(rules: []))
        let plain = LocalBookFilteredContentResolver.resolve(
            text: raw,
            anchors: anchors,
            filter: noFilter,
            allowsFilter: true,
            deduplicatingLeadingTitle: "第一章 Dawn"
        )
        XCTAssertEqual(plain.text, "广告词。正文第一句。\n第二段目标词。")
        let plainBody = (plain.text as NSString).range(of: "正文第一句")
        XCTAssertEqual(plain.anchors["body"], plainBody.location)
        XCTAssertEqual(plain.displayOffset(forSourceOffset: bodyRange.location), plainBody.location)
        XCTAssertEqual(plain.sourceOffset(forDisplayOffset: plainBody.location), bodyRange.location)
        XCTAssertEqual(plain.displayRange(forSourceRange: targetRange), (plain.text as NSString).range(of: "目标词"))
        XCTAssertEqual(plain.sourceRange(forDisplayRange: (plain.text as NSString).range(of: "目标词")), targetRange)

        // 有净化规则：净化与去重叠加后偏移映射依然准确。
        let adRule = ReaderFilterRule(
            name: "去广告",
            pattern: "广告词。",
            replacement: "",
            isRegex: false,
            isEnabled: true,
            scopeTitle: false,
            scopeContent: true
        )
        let activeFilter = ReaderContentFilter(config: ReaderFilterConfig(rules: [adRule]))
        let filtered = LocalBookFilteredContentResolver.resolve(
            text: raw,
            anchors: anchors,
            filter: activeFilter,
            allowsFilter: true,
            deduplicatingLeadingTitle: "第一章 dawn"
        )
        XCTAssertEqual(filtered.text, "正文第一句。\n第二段目标词。")
        XCTAssertEqual(filtered.anchors["body"], 0)
        XCTAssertEqual(filtered.sourceRange(forDisplayRange: NSRange(location: 0, length: "正文第一句".utf16.count)), bodyRange)
        XCTAssertEqual(
            filtered.anchors["target"],
            (filtered.text as NSString).range(of: "目标词").location
        )
    }

    func testDeduplicatingLeadingTitlePreservesNonMatchingTitleOnlyAndImageLines() {
        let noFilter = ReaderContentFilter(config: ReaderFilterConfig(rules: []))

        let differentFirstLine = "序言开头\n正文内容。"
        XCTAssertEqual(
            LocalBookFilteredContentResolver.resolve(
                text: differentFirstLine,
                anchors: [:],
                filter: noFilter,
                allowsFilter: true,
                deduplicatingLeadingTitle: "第一章"
            ).text,
            differentFirstLine
        )

        let titleOnly = "第一章\n   \n"
        XCTAssertEqual(
            LocalBookFilteredContentResolver.resolve(
                text: titleOnly,
                anchors: [:],
                filter: noFilter,
                allowsFilter: true,
                deduplicatingLeadingTitle: "第一章"
            ).text,
            titleOnly
        )

        let imageFirstLine = "<img src=\"cover.png\"/>第一章\n正文内容。"
        XCTAssertEqual(
            LocalBookFilteredContentResolver.resolve(
                text: imageFirstLine,
                anchors: [:],
                filter: noFilter,
                allowsFilter: true,
                deduplicatingLeadingTitle: "第一章"
            ).text,
            imageFirstLine
        )

        let inlineAttachmentHeading = "第一章\u{FFFC}\n正文内容\u{FFFC}。"
        XCTAssertEqual(
            LocalBookFilteredContentResolver.resolve(
                text: inlineAttachmentHeading,
                anchors: [:],
                filter: noFilter,
                allowsFilter: true,
                deduplicatingLeadingTitle: "第一章\u{FFFC}"
            ).text,
            inlineAttachmentHeading
        )

        let illustrationWithUnrelatedBody = "\u{FFFC}\n第一段正文\n第二段正文。"
        XCTAssertEqual(
            LocalBookFilteredContentResolver.resolve(
                text: illustrationWithUnrelatedBody,
                anchors: [:],
                filter: noFilter,
                allowsFilter: true,
                deduplicatingLeadingTitle: "第三十一章 敲山"
            ).text,
            illustrationWithUnrelatedBody
        )

        let attachmentBetweenSplitTitle = "\u{FFFC}\n第三十一章\n\u{FFFC}\n敲山\n正文内容。"
        XCTAssertEqual(
            LocalBookFilteredContentResolver.resolve(
                text: attachmentBetweenSplitTitle,
                anchors: [:],
                filter: noFilter,
                allowsFilter: true,
                deduplicatingLeadingTitle: "第三十一章 敲山"
            ).text,
            attachmentBetweenSplitTitle
        )

        let illustrationAndTitleOnly = "\u{FFFC}\n第三十一章\n敲山\n   \n"
        XCTAssertEqual(
            LocalBookFilteredContentResolver.resolve(
                text: illustrationAndTitleOnly,
                anchors: [:],
                filter: noFilter,
                allowsFilter: true,
                deduplicatingLeadingTitle: "第三十一章 敲山"
            ).text,
            illustrationAndTitleOnly
        )
    }

    func testDeduplicatingLeadingTitleHandlesLeadingIllustrationsAndSplitTwoLineHeadings() {
        let noFilter = ReaderContentFilter(config: ReaderFilterConfig(rules: []))

        // 1. 插图 + 单行标题：保留前导插图占位符，仅移除重复标题，前后偏移与锚点同步映射。
        let singleRaw = "\u{FFFC}\n  第三十一章　敲山  \n\n陈平安推开院门\u{FFFC}。"
        let singleNS = singleRaw as NSString
        let singleBodyRange = singleNS.range(of: "陈平安推开院门")
        let singleTrailingAttachment = singleNS.range(of: "\u{FFFC}", options: .backwards).location
        let single = LocalBookFilteredContentResolver.resolve(
            text: singleRaw,
            anchors: [
                "art": 0,
                "heading": singleNS.range(of: "第三十一章").location,
                "body": singleBodyRange.location
            ],
            filter: noFilter,
            allowsFilter: true,
            deduplicatingLeadingTitle: "第三十一章 敲山"
        )
        XCTAssertEqual(single.text, "\u{FFFC}\n陈平安推开院门\u{FFFC}。")
        let singleDisplayBody = (single.text as NSString).range(of: "陈平安推开院门")
        XCTAssertEqual(single.anchors["art"], 0)
        XCTAssertEqual(single.anchors["heading"], singleDisplayBody.location)
        XCTAssertEqual(single.anchors["body"], singleDisplayBody.location)
        XCTAssertEqual(single.displayOffset(forSourceOffset: 0), 0)
        XCTAssertEqual(single.sourceOffset(forDisplayOffset: 0), 0)
        XCTAssertEqual(single.displayRange(forSourceRange: singleBodyRange), singleDisplayBody)
        XCTAssertEqual(single.sourceRange(forDisplayRange: singleDisplayBody), singleBodyRange)
        XCTAssertEqual(
            single.displayOffset(forSourceOffset: singleTrailingAttachment),
            (single.text as NSString).range(of: "\u{FFFC}", options: .backwards).location
        )

        // 2. 插图 + 双行标题（《剑来》第三十一章「敲山」结构），并验证与净化规则叠加。
        let splitRaw = "\u{FFFC}\n\n第三十一章\n敲山\n\n广告词。陈平安推开院门。\n山风吹过青石阶。"
        let splitNS = splitRaw as NSString
        let splitBodyRange = splitNS.range(of: "陈平安推开院门")
        let splitTailRange = splitNS.range(of: "青石阶")
        let splitAnchors = [
            "art": 0,
            "heading": splitNS.range(of: "第三十一章").location,
            "body": splitBodyRange.location,
            "tail": splitTailRange.location
        ]
        let splitPlain = LocalBookFilteredContentResolver.resolve(
            text: splitRaw,
            anchors: splitAnchors,
            filter: noFilter,
            allowsFilter: true,
            deduplicatingLeadingTitle: "第三十一章 敲山"
        )
        XCTAssertEqual(splitPlain.text, "\u{FFFC}\n广告词。陈平安推开院门。\n山风吹过青石阶。")
        XCTAssertEqual(splitPlain.anchors["art"], 0)
        XCTAssertEqual(splitPlain.anchors["body"], (splitPlain.text as NSString).range(of: "陈平安推开院门").location)
        XCTAssertEqual(splitPlain.sourceRange(forDisplayRange: (splitPlain.text as NSString).range(of: "青石阶")), splitTailRange)

        let adRule = ReaderFilterRule(
            name: "去广告",
            pattern: "广告词。",
            replacement: "",
            isRegex: false,
            isEnabled: true,
            scopeTitle: false,
            scopeContent: true
        )
        let splitFiltered = LocalBookFilteredContentResolver.resolve(
            text: splitRaw,
            anchors: splitAnchors,
            filter: ReaderContentFilter(config: ReaderFilterConfig(rules: [adRule])),
            allowsFilter: true,
            deduplicatingLeadingTitle: "第三十一章 敲山"
        )
        XCTAssertEqual(splitFiltered.text, "\u{FFFC}\n陈平安推开院门。\n山风吹过青石阶。")
        let filteredBodyDisplay = (splitFiltered.text as NSString).range(of: "陈平安推开院门")
        let filteredTailDisplay = (splitFiltered.text as NSString).range(of: "青石阶")
        XCTAssertEqual(splitFiltered.anchors["art"], 0)
        XCTAssertEqual(splitFiltered.anchors["body"], filteredBodyDisplay.location)
        XCTAssertEqual(splitFiltered.anchors["tail"], filteredTailDisplay.location)
        XCTAssertEqual(splitFiltered.displayRange(forSourceRange: splitBodyRange), filteredBodyDisplay)
        XCTAssertEqual(splitFiltered.sourceRange(forDisplayRange: filteredBodyDisplay), splitBodyRange)
        XCTAssertEqual(splitFiltered.sourceRange(forDisplayRange: filteredTailDisplay), splitTailRange)

        // 3. 纯双行标题（无前导插图）：移除开头的空行与两行标题，保留真实正文。
        let pureSplitRaw = "\n  第三十一章  \r\n  敲山  \r\n\r\n陈平安推开院门。"
        let pureSplitNS = pureSplitRaw as NSString
        let pureSplitBodyRange = pureSplitNS.range(of: "陈平安推开院门")
        let pureSplit = LocalBookFilteredContentResolver.resolve(
            text: pureSplitRaw,
            anchors: ["body": pureSplitBodyRange.location],
            filter: noFilter,
            allowsFilter: true,
            deduplicatingLeadingTitle: "第三十一章 敲山"
        )
        XCTAssertEqual(pureSplit.text, "陈平安推开院门。")
        XCTAssertEqual(pureSplit.anchors["body"], 0)
        XCTAssertEqual(pureSplit.displayRange(forSourceRange: pureSplitBodyRange), NSRange(location: 0, length: pureSplitBodyRange.length))
        XCTAssertEqual(pureSplit.sourceRange(forDisplayRange: NSRange(location: 0, length: pureSplitBodyRange.length)), pureSplitBodyRange)
    }

    func testClearCacheAndSameFileFragmentAcceptanceGate() {
        let noFilter = ReaderContentFilter(config: ReaderFilterConfig(rules: []))
        let resolvedA = LocalBookFilteredContentResolver.resolveCached(
            cacheKey: "book-scope-a|fj1|ch0",
            text: "原文甲。",
            anchors: [:],
            filter: noFilter,
            allowsFilter: true
        )
        XCTAssertEqual(resolvedA.text, "原文甲。")
        LocalBookFilteredContentResolver.clearCache()
        let resolvedB = LocalBookFilteredContentResolver.resolveCached(
            cacheKey: "book-scope-a|fj1|ch0",
            text: "原文乙。",
            anchors: [:],
            filter: noFilter,
            allowsFilter: true
        )
        XCTAssertEqual(resolvedB.text, "原文乙。")

        // 同文件多目录项：#part1 页与旧 navigationRevision 均不得提前放行 #part2。
        XCTAssertFalse(
            LocalCatalogJumpDecision.shouldAcceptReflowPageSelection(
                expectedChapterIndex: 0,
                usesOriginalEPUB: false,
                selectionChapterIndex: 0,
                expectedAnchorOffset: 1200,
                selectionVisibleStartOffset: 0,
                selectionVisibleLength: 400,
                currentNavigationRevision: 2,
                expectedNavigationRevision: 2
            )
        )
        XCTAssertFalse(
            LocalCatalogJumpDecision.shouldAcceptReflowPageSelection(
                expectedChapterIndex: 0,
                usesOriginalEPUB: false,
                selectionChapterIndex: 0,
                expectedAnchorOffset: 1200,
                selectionVisibleStartOffset: 1100,
                selectionVisibleLength: 400,
                currentNavigationRevision: 1,
                expectedNavigationRevision: 2
            )
        )
        XCTAssertTrue(
            LocalCatalogJumpDecision.shouldAcceptReflowPageSelection(
                expectedChapterIndex: 0,
                usesOriginalEPUB: false,
                selectionChapterIndex: 0,
                expectedAnchorOffset: 1200,
                selectionVisibleStartOffset: 1100,
                selectionVisibleLength: 400,
                currentNavigationRevision: 2,
                expectedNavigationRevision: 2
            )
        )
    }
}
