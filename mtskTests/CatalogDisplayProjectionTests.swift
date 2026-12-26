import CoreGraphics
import Foundation
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass
@testable import mtsk

@Suite("目录展示投影、连续编号、滚动收放与笔记排序")
struct CatalogDisplayProjectionTests {
    private func makeChapter(
        index: Int,
        title: String,
        url: String,
        isVolume: Bool = false,
        sourceID: String = "src-1"
    ) -> ChapterItem {
        ChapterItem(
            sourceID: sourceID,
            title: title,
            url: url,
            bookUrl: "https://example.org/book",
            index: index,
            isVolume: isVolume
        )
    }

    @Test func volumeHeadersAreUnnumberedAndExcludedFromTotal() {
        let chapters = [
            makeChapter(index: 0, title: "第一卷 江南", url: "", isVolume: true),
            makeChapter(index: 1, title: "第一章 风从江上来", url: "/c1"),
            makeChapter(index: 2, title: "第二章 石桥与旧信", url: "/c2"),
            makeChapter(index: 3, title: "第二卷 山南", url: "", isVolume: true),
            makeChapter(index: 4, title: "第三章 茶馆听雨", url: "/c3")
        ]

        let numbering = CatalogContinuousNumbering(chapters: chapters)
        #expect(numbering.readableChapterCount == 3)
        #expect(numbering.numbersByOffset == [nil, 1, 2, nil, 3])
        #expect(numbering.numberSearchText(atOffset: 0).isEmpty)
        #expect(numbering.numberSearchText(atOffset: 1) == "1")
        #expect(numbering.numberSearchText(atOffset: 2) == "2")
        #expect(numbering.numberSearchText(atOffset: 3).isEmpty)
        #expect(numbering.numberSearchText(atOffset: 4) == "3")

        // Verify original ChapterItem.index, id, and url are never mutated.
        #expect(chapters.map(\.index) == [0, 1, 2, 3, 4])
        #expect(chapters[1].url == "/c1")
        #expect(chapters[4].url == "/c3")
    }

    @Test func epubImagePageIsCountedAndSparseIndicesStayContinuous() {
        let chapters = [
            makeChapter(index: 0, title: "卷首 · 山河图", url: "cover.xhtml", isVolume: false, sourceID: ""),
            makeChapter(index: 5, title: "序言", url: "preface.xhtml", isVolume: false, sourceID: ""),
            makeChapter(index: 12, title: "番外 · 旧信", url: "extra.xhtml", isVolume: false, sourceID: "")
        ]

        let numbering = CatalogContinuousNumbering(chapters: chapters)
        #expect(numbering.readableChapterCount == 3)
        #expect(numbering.numbersByOffset == [1, 2, 3])
        #expect(ChapterCatalogSnapshot.displayTitle(chapters[0].title) == "卷首 · 山河图")
        #expect(ChapterCatalogSnapshot.displayTitle("12. 第一章 风起") == "第一章 风起")
    }

    @Test func onlineSnapshotAndLocalLegacyProjectionAreConsistentAcrossReverseAndSearch() {
        let chapters = [
            makeChapter(index: 0, title: "卷一 起", url: "", isVolume: true),
            makeChapter(index: 1, title: "第一章 风起", url: "/c1"),
            makeChapter(index: 2, title: "第二章 听雨", url: "/c2"),
            makeChapter(index: 3, title: "卷二 承", url: "", isVolume: true),
            makeChapter(index: 4, title: "第三章 归途", url: "/c3")
        ]
        let snapshot = ChapterCatalogSnapshot(chapters: chapters)
        let onlineProjection = CatalogDisplayProjection()
        let localProjection = CatalogDisplayProjection()

        let onlineNumbering = onlineProjection.continuousNumbering(snapshot: snapshot, chapters: chapters)
        let localNumbering = localProjection.continuousNumbering(snapshot: nil, chapters: chapters)
        #expect(onlineNumbering == localNumbering)
        #expect(onlineNumbering.readableChapterCount == 3)

        // Forward order
        let onlineForward = onlineProjection.rows(in: snapshot, keyword: "", reversed: false)
        let localForward = localProjection.legacyRows(in: chapters, keyword: "", reversed: false)
        #expect(onlineForward.map(\.offset) == [0, 1, 2, 3, 4])
        #expect(localForward.map(\.offset) == onlineForward.map(\.offset))
        #expect(onlineForward.compactMap { onlineNumbering.displayNumber(atOffset: $0.offset) } == [1, 2, 3])

        // Reversed order keeps original continuous numbers (3, 2, 1) and resolves original chapter via row.offset
        let onlineReversed = onlineProjection.rows(in: snapshot, keyword: "", reversed: true)
        let localReversed = localProjection.legacyRows(in: chapters, keyword: "", reversed: true)
        #expect(onlineReversed.map(\.offset) == [4, 3, 2, 1, 0])
        #expect(localReversed.map(\.offset) == onlineReversed.map(\.offset))
        #expect(onlineReversed.compactMap { onlineNumbering.displayNumber(atOffset: $0.offset) } == [3, 2, 1])
        #expect(chapters[onlineReversed[0].offset].id == chapters[4].id)

        // Search by continuous number "2" matches ONLY chapter 2 (offset 2), never a volume header
        let onlineNumSearch = onlineProjection.rows(in: snapshot, keyword: "2", reversed: false)
        let localNumSearch = localProjection.legacyRows(in: chapters, keyword: "2", reversed: false)
        #expect(onlineNumSearch.map(\.offset) == [2])
        #expect(localNumSearch.map(\.offset) == [2])
        #expect(onlineNumbering.displayNumber(atOffset: onlineNumSearch[0].offset) == 2)

        // Search by number "3" matches chapter 3 (offset 4, where raw chapter.index + 1 was 5)
        let onlineNumThree = onlineProjection.rows(in: snapshot, keyword: "3", reversed: false)
        let localNumThree = localProjection.legacyRows(in: chapters, keyword: "3", reversed: false)
        #expect(onlineNumThree.map(\.offset) == [4])
        #expect(localNumThree.map(\.offset) == [4])
        #expect(onlineNumbering.displayNumber(atOffset: onlineNumThree[0].offset) == 3)

        // Search by title in reversed mode still retains original continuous number
        let onlineTitleSearch = onlineProjection.rows(in: snapshot, keyword: "听雨", reversed: true)
        let localTitleSearch = localProjection.legacyRows(in: chapters, keyword: "听雨", reversed: true)
        #expect(onlineTitleSearch.map(\.offset) == [2])
        #expect(localTitleSearch.map(\.offset) == [2])
        #expect(onlineNumbering.displayNumber(atOffset: onlineTitleSearch[0].offset) == 2)
        #expect(onlineNumbering.readableChapterCount == 3)
    }

    @Test func unifiedSnapshotSearchUsesContinuousNumberingAndSkipsVolumes() {
        let chapters = [
            makeChapter(index: 0, title: "卷一", url: "", isVolume: true),
            makeChapter(index: 1, title: "第一章", url: "/c1"),
            makeChapter(index: 2, title: "第二章", url: "/c2")
        ]
        let snapshot = ChapterCatalogSnapshot(chapters: chapters)
        let projection = CatalogDisplayProjection()

        // Continuous numbering excludes volume headers: "2" hits offset 2, "3" hits nothing.
        let matchingTwo = projection.rows(in: snapshot, keyword: "2", reversed: false)
        #expect(matchingTwo.map(\.offset) == [2])
        let matchingThree = projection.rows(in: snapshot, keyword: "3", reversed: false)
        #expect(matchingThree.isEmpty)

        // Raw chapter metadata stays untouched.
        #expect(chapters.map(\.index) == [0, 1, 2])
        #expect(chapters[2].url == "/c2")
    }

    @Test func classicRowTextToneUsesPrimaryWhenUnstartedAndPreservesCacheAndProgressStates() {
        // Without reading progress, ordinary chapters use primary text while cached stays cached.
        #expect(CatalogClassicRowTextTone.resolve(isCurrent: false, isVolume: false, isRead: false, isCached: false, hasProgress: false) == .primary)
        #expect(CatalogClassicRowTextTone.resolve(isCurrent: false, isVolume: false, isRead: false, isCached: true, hasProgress: false) == .cached)
        #expect(CatalogClassicRowTextTone.resolve(isCurrent: false, isVolume: true, isRead: false, isCached: false, hasProgress: false) == .primary)

        // With reading progress, current/read/cached/unread distinctions remain unchanged.
        #expect(CatalogClassicRowTextTone.resolve(isCurrent: true, isVolume: false, isRead: false, isCached: false, hasProgress: true) == .current)
        #expect(CatalogClassicRowTextTone.resolve(isCurrent: false, isVolume: false, isRead: true, isCached: false, hasProgress: true) == .primary)
        #expect(CatalogClassicRowTextTone.resolve(isCurrent: false, isVolume: false, isRead: false, isCached: true, hasProgress: true) == .cached)
        #expect(CatalogClassicRowTextTone.resolve(isCurrent: false, isVolume: false, isRead: false, isCached: false, hasProgress: true) == .unread)
    }

    @Test func quickBarScrollTrackerThresholdsReversalBoundariesAndPause() {
        var tracker = CatalogQuickBarScrollTracker(
            rowActivationOffset: 50,
            collapseThreshold: 22,
            expandThreshold: 12
        )
        let topInset: CGFloat = 42
        let viewportHeight: CGFloat = 600
        let contentHeight: CGFloat = 2400

        // Start at top (contentOffset.y == -topInset)
        _ = tracker.update(
            contentOffsetY: -topInset, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(!tracker.isCollapsed)
        #expect(tracker.canScroll)

        // Top overscroll bounce stays expanded
        _ = tracker.update(
            contentOffsetY: -topInset - 40, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(!tracker.isCollapsed)

        // Within first row (< 50pt): stays expanded
        _ = tracker.update(
            contentOffsetY: -topInset + 48, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(!tracker.isCollapsed)

        // Cross row activation offset (effectiveY = 55, +7pt from 48) then scroll +13pt (total +20pt < 22pt): still expanded
        _ = tracker.update(
            contentOffsetY: -topInset + 55, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        _ = tracker.update(
            contentOffsetY: -topInset + 68, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(!tracker.isCollapsed)

        // Reversal resets accumulated downward delta
        _ = tracker.update(
            contentOffsetY: -topInset + 65, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        _ = tracker.update(
            contentOffsetY: -topInset + 80, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(!tracker.isCollapsed)

        // Accumulate >= 22pt downward from reversal point -> collapses
        let didCollapse = tracker.update(
            contentOffsetY: -topInset + 90, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(didCollapse)
        #expect(tracker.isCollapsed)

        // Interactive dismiss pause preserves collapsed state
        let changedWhilePaused = tracker.update(
            contentOffsetY: -topInset + 60, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: true, forceExpand: false
        )
        #expect(!changedWhilePaused)
        #expect(tracker.isCollapsed)

        // Scroll upward 10pt (< 12pt): stays collapsed
        _ = tracker.update(
            contentOffsetY: -topInset + 50, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(tracker.isCollapsed)

        // Scroll upward >= 12pt total -> expands
        _ = tracker.update(
            contentOffsetY: -topInset + 55, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        let didExpand = tracker.update(
            contentOffsetY: -topInset + 40, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(didExpand)
        #expect(!tracker.isCollapsed)
        // Re-collapse deep in list and verify upward scroll >= 12pt expands while still deep in list
        _ = tracker.update(
            contentOffsetY: -topInset + 200, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        _ = tracker.update(
            contentOffsetY: -topInset + 230, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(tracker.isCollapsed)

        let expandedDeepUpward = tracker.update(
            contentOffsetY: -topInset + 215, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(expandedDeepUpward)
        #expect(!tracker.isCollapsed)

        // Collapse again and verify bottom boundary auto-expands
        _ = tracker.update(
            contentOffsetY: -topInset + 245, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(tracker.isCollapsed)

        let maxOffset = contentHeight - viewportHeight
        let expandedAtBottom = tracker.update(
            contentOffsetY: maxOffset, topInset: topInset, bottomInset: 0,
            contentHeight: contentHeight, viewportHeight: viewportHeight,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(expandedAtBottom)
        #expect(!tracker.isCollapsed)

        // Short list never hides and disables top/bottom scroll when fitting one screen
        var shortTracker = CatalogQuickBarScrollTracker()
        _ = shortTracker.update(
            contentOffsetY: -topInset, topInset: topInset, bottomInset: 0,
            contentHeight: 300, viewportHeight: 600,
            isUserScroll: true, isPaused: false, forceExpand: false
        )
        #expect(!shortTracker.canScroll)
        #expect(!shortTracker.isCollapsed)
    }

    @Test func readerAnnotationDisplayOrderUsesCreatedAtAscendingWithStableIDTieBreak() {
        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_999)

        let laterChapterEarlierTime = BookAnnotationEntry(
            id: "b-early", bookID: "book", chapterTitle: "第十章", chapterIndex: 9,
            utf16Location: 10, utf16Length: 4, quoteText: "早记在后章",
            noteText: "初版", createdAt: t1, updatedAt: t3
        )
        let tieB = BookAnnotationEntry(
            id: "id-b", bookID: "book", chapterTitle: "第一章", chapterIndex: 0,
            utf16Location: 0, utf16Length: 4, quoteText: "同时间 B",
            createdAt: t2, updatedAt: t2
        )
        let tieA = BookAnnotationEntry(
            id: "id-a", bookID: "book", chapterTitle: "第二章", chapterIndex: 1,
            utf16Location: 0, utf16Length: 4, quoteText: "同时间 A",
            createdAt: t2, updatedAt: t2
        )

        let original = [tieB, tieA, laterChapterEarlierTime]
        let ordered = CatalogAnnotationOrder.readerDisplayEntries(original)
        #expect(ordered.map(\.id) == ["b-early", "id-a", "id-b"])
        // Original array untouched
        #expect(original.map(\.id) == ["id-b", "id-a", "b-early"])
    }

    @Test @MainActor func generationTokenExcludesReverseAndPreservesAnchorOnlyWhenSortingChanges() {
        let chapters = [
            makeChapter(index: 0, title: "第一章", url: "/c1"),
            makeChapter(index: 1, title: "第二章", url: "/c2")
        ]
        let snapshot = ChapterCatalogSnapshot(chapters: chapters)
        let projection = CatalogDisplayProjection()

        let snapForward = projection.generationToken(
            snapshot: snapshot, chapters: chapters, keyword: "",
            conversionMode: 0
        )
        let snapReversed = projection.generationToken(
            snapshot: snapshot, chapters: chapters, keyword: "",
            conversionMode: 0
        )
        #expect(snapForward == snapReversed)

        let snapKeywordChanged = projection.generationToken(
            snapshot: snapshot, chapters: chapters, keyword: "二",
            conversionMode: 0
        )
        #expect(snapForward != snapKeywordChanged)

        let snapConversionChanged = projection.generationToken(
            snapshot: snapshot, chapters: chapters, keyword: "",
            conversionMode: 1
        )
        #expect(snapForward != snapConversionChanged)

        let legacyForward = projection.generationToken(
            snapshot: nil, chapters: chapters, keyword: "",
            conversionMode: 0
        )
        let legacyReversed = projection.generationToken(
            snapshot: nil, chapters: chapters, keyword: "",
            conversionMode: 0
        )
        #expect(legacyForward == legacyReversed)

        let previous = CatalogChapterTableView.Coordinator.TriggerState(
            generationKey: snapForward,
            isReversed: false,
            resolvedCurrentChapterID: chapters[0].id,
            isSearchActive: false,
            isVisible: true
        )
        let reversedOnly = CatalogChapterTableView.Coordinator.TriggerState(
            generationKey: snapReversed,
            isReversed: true,
            resolvedCurrentChapterID: chapters[0].id,
            isSearchActive: false,
            isVisible: true
        )
        #expect(CatalogChapterTableView.Coordinator.shouldPreserveVisibleAnchorOnReverse(
            previous: previous,
            next: reversedOnly,
            isInitial: false
        ))
        #expect(!CatalogChapterTableView.Coordinator.shouldPreserveVisibleAnchorOnReverse(
            previous: previous,
            next: reversedOnly,
            isInitial: true
        ))
        let keywordTrigger = CatalogChapterTableView.Coordinator.TriggerState(
            generationKey: snapKeywordChanged,
            isReversed: true,
            resolvedCurrentChapterID: chapters[0].id,
            isSearchActive: false,
            isVisible: true
        )
        #expect(!CatalogChapterTableView.Coordinator.shouldPreserveVisibleAnchorOnReverse(
            previous: previous,
            next: keywordTrigger,
            isInitial: false
        ))
    }

    @Test func catalogTransitionPolicyAllowsNormalAndIncomingSelection() {
        #expect(!CatalogTransitionExitPolicy.isExiting(
            isDisappearing: false,
            isReversingAppear: false,
            direction: .none,
            isInteractive: false,
            isCancelled: false
        ))
        #expect(!CatalogTransitionExitPolicy.isExiting(
            isDisappearing: false,
            isReversingAppear: false,
            direction: .incoming,
            isInteractive: false,
            isCancelled: false
        ))
        #expect(!CatalogTransitionExitPolicy.isExiting(
            isDisappearing: false,
            isReversingAppear: false,
            direction: .outgoing,
            isInteractive: false,
            isCancelled: true
        ))
    }

    @Test func catalogTransitionPolicyBlocksIncomingReverseAndOutgoingExit() {
        #expect(CatalogTransitionExitPolicy.isExiting(
            isDisappearing: false,
            isReversingAppear: false,
            direction: .incoming,
            isInteractive: true,
            isCancelled: false
        ))
        #expect(CatalogTransitionExitPolicy.isExiting(
            isDisappearing: false,
            isReversingAppear: false,
            direction: .incoming,
            isInteractive: false,
            isCancelled: true
        ))
        #expect(CatalogTransitionExitPolicy.isExiting(
            isDisappearing: false,
            isReversingAppear: false,
            direction: .outgoing,
            isInteractive: true,
            isCancelled: false
        ))
        #expect(CatalogTransitionExitPolicy.isExiting(
            isDisappearing: false,
            isReversingAppear: false,
            direction: .outgoing,
            isInteractive: false,
            isCancelled: false
        ))
        #expect(CatalogTransitionExitPolicy.isExiting(
            isDisappearing: true,
            isReversingAppear: false,
            direction: .none,
            isInteractive: false,
            isCancelled: false
        ))
    }

    @Test @MainActor func catalogTransitionObserverStateTransitionsAndCancelRecovery() {
        let guardState = CatalogTransitionGuard()
        let observer = CatalogTransitionObserver.Controller()
        guardState.attach(observer)
        #expect(!guardState.isExiting)
        #expect(!guardState.isExitingTransition)

        // Incoming swipe-back begins -> blocks immediately
        observer.handleAppearInteractionChanged(isInteractive: true, isCancelled: false)
        #expect(guardState.isExiting)
        #expect(guardState.isExitingTransition)

        // Incoming swipe-back cancelled/rebounded -> recovers immediately
        observer.handleAppearInteractionChanged(isInteractive: false, isCancelled: false)
        #expect(!guardState.isExiting)
        #expect(!guardState.isExitingTransition)

        // Incoming swipe-back released to exit -> stays blocked through tail
        observer.handleAppearInteractionChanged(isInteractive: true, isCancelled: false)
        observer.handleAppearInteractionChanged(isInteractive: false, isCancelled: true)
        #expect(guardState.isExiting)
        #expect(guardState.isExitingTransition)

        // Normal appear completion resets reversal flag
        observer.handleAppearTransitionEnd(isCancelled: false)
        #expect(!guardState.isExiting)
        #expect(!guardState.isExitingTransition)

        // Normal disappear -> blocks; cancelled disappear -> recovers
        observer.handleDisappearStart(isInteractive: true)
        #expect(guardState.isExiting)
        observer.handleDisappearInteractionChanged(isInteractive: false, isCancelled: true)
        #expect(!guardState.isExiting)

        observer.handleDisappearStart(isInteractive: true)
        #expect(guardState.isExiting)
        observer.handleDisappearTransitionEnd(isCancelled: true)
        #expect(!guardState.isExiting)

        CatalogTransitionObserver.dismantleUIViewController(observer, coordinator: ())
        observer.handleDisappearStart(isInteractive: false)
        #expect(!guardState.isExiting)
    }

    @Test func explicitVolumeRowsDefaultExpandCurrentVolumeReverseAndSearch() {
        var chapters: [ChapterItem] = [
            makeChapter(index: 0, title: "第一卷 江南", url: "", isVolume: true)
        ]
        for i in 1...50 {
            chapters.append(makeChapter(index: chapters.count, title: "第\(i)章 江南篇", url: "/v1/c\(i)"))
        }
        chapters.append(makeChapter(index: chapters.count, title: "第二卷 山南", url: "", isVolume: true))
        for i in 51...150 {
            chapters.append(makeChapter(index: chapters.count, title: "第\(i)章 山南篇", url: "/v2/c\(i)"))
        }

        let snapshot = ChapterCatalogSnapshot(chapters: chapters)
        let projection = CatalogDisplayProjection()
        let structure = projection.volumeStructure(snapshot: snapshot, chapters: chapters)
        #expect(structure.hasCollapsibleVolumes)
        #expect(structure.volumeIDs.count == 2)

        // With no progress: default expands volume 1 only.
        let defaultNoProgress = structure.defaultExpandedVolumeIDs(currentChapterID: nil)
        #expect(defaultNoProgress == [structure.volumeIDs[0]])

        // Reading chapter 65 (in volume 2): default expands volume 2 only, volume 1 collapsed.
        let currentChapter = chapters.first { $0.url == "/v2/c65" }!
        let defaultWithProgress = structure.defaultExpandedVolumeIDs(currentChapterID: currentChapter.id)
        #expect(defaultWithProgress == [structure.volumeIDs[1]])

        let forwardSections = projection.sections(
            snapshot: snapshot,
            chapters: chapters,
            keyword: "",
            reversed: false,
            expandedVolumeIDs: defaultWithProgress,
            currentChapterID: currentChapter.id
        )
        #expect(forwardSections.count == 2)
        #expect(forwardSections[0].header?.title == "第一卷 江南")
        #expect(forwardSections[0].header?.totalChapterCount == 50)
        #expect(forwardSections[0].header?.containsCurrentChapter == false)
        #expect(!forwardSections[0].isExpanded)
        #expect(forwardSections[0].visibleItemCount == 0)

        #expect(forwardSections[1].header?.title == "第二卷 山南")
        #expect(forwardSections[1].header?.totalChapterCount == 100)
        #expect(forwardSections[1].header?.containsCurrentChapter == true)
        #expect(forwardSections[1].isExpanded)
        #expect(forwardSections[1].visibleItemCount == 100)

        // Reverse keeps each volume header at the top of its section while reversing volume and chapter order.
        let reversedSections = projection.sections(
            snapshot: snapshot,
            chapters: chapters,
            keyword: "",
            reversed: true,
            expandedVolumeIDs: Set(structure.volumeIDs),
            currentChapterID: currentChapter.id
        )
        #expect(reversedSections.map { $0.header?.title } == ["第二卷 山南", "第一卷 江南"])
        #expect(chapters[reversedSections[0].items.first!.row.offset].title == "第150章 山南篇")
        #expect(chapters[reversedSections[0].items.last!.row.offset].title == "第51章 山南篇")
        #expect(chapters[reversedSections[1].items.first!.row.offset].title == "第50章 江南篇")

        // Search auto-expands collapsed volume 1 and reports matched count.
        let searchByChapter = projection.sections(
            snapshot: snapshot,
            chapters: chapters,
            keyword: "第12章",
            reversed: false,
            expandedVolumeIDs: [],
            currentChapterID: currentChapter.id
        )
        #expect(searchByChapter.count == 1)
        #expect(searchByChapter[0].header?.title == "第一卷 江南")
        #expect(searchByChapter[0].header?.matchedChapterCount == 1)
        #expect(searchByChapter[0].isExpanded)
        #expect(searchByChapter[0].visibleItemCount == 1)

        // Search by volume title expands all chapters of that volume.
        let searchByVolume = projection.sections(
            snapshot: snapshot,
            chapters: chapters,
            keyword: "第一卷",
            reversed: false,
            expandedVolumeIDs: [],
            currentChapterID: currentChapter.id
        )
        #expect(searchByVolume.count == 1)
        #expect(searchByVolume[0].header?.matchedChapterCount == 50)
        #expect(searchByVolume[0].visibleItemCount == 50)
    }

    @Test func inferredAndExplicitVolumeTitleGroupingHandlesLegacyTXTOnlineAndGuardsFalsePositives() {
        // 1. Legacy TXT chapters without volumeTitle metadata (volume carried forward from "卷 · 章").
        let legacyTXT = [
            makeChapter(index: 0, title: "序章 引子", url: "c0.html", sourceID: "local"),
            makeChapter(index: 1, title: "第一卷 崛起 · 第一章 初遇", url: "c1.html", sourceID: "local"),
            makeChapter(index: 2, title: "第二章 启程", url: "c2.html", sourceID: "local"),
            makeChapter(index: 3, title: "第二卷 破局 · 第三章 新篇", url: "c3.html", sourceID: "local"),
            makeChapter(index: 4, title: "第四章 归途", url: "c4.html", sourceID: "local")
        ]
        let txtProjection = CatalogDisplayProjection()
        let txtStructure = txtProjection.volumeStructure(snapshot: nil, chapters: legacyTXT)
        #expect(txtStructure.hasCollapsibleVolumes)
        #expect(txtStructure.groups.count == 3)
        #expect(txtStructure.groups[0].header == nil)
        #expect(txtStructure.groups[0].items.count == 1)
        #expect(txtStructure.groups[1].header?.title == "第一卷 崛起")
        #expect(txtStructure.groups[1].items.count == 2)
        #expect(txtStructure.groups[1].items[0].strippedTitle == "第一章 初遇")
        #expect(txtStructure.groups[2].header?.title == "第二卷 破局")
        #expect(txtStructure.groups[2].items.count == 2)
        #expect(txtStructure.groups[2].items[0].strippedTitle == "第三章 新篇")

        // 2. Flat online chapters without `isVolume` stay flat (structure-first, no heuristic prefix splitting).
        let onlinePrefixed = [
            makeChapter(index: 0, title: "第一卷 苍穹 第一章 问剑", url: "/1"),
            makeChapter(index: 1, title: "第一卷 苍穹 第二章 惊雷", url: "/2"),
            makeChapter(index: 2, title: "第二卷 归墟 第三章 沧海", url: "/3"),
            makeChapter(index: 3, title: "第二卷 归墟 第四章 破晓", url: "/4")
        ]
        let onlineStructure = CatalogDisplayProjection().volumeStructure(
            snapshot: ChapterCatalogSnapshot(chapters: onlinePrefixed),
            chapters: onlinePrefixed
        )
        #expect(!onlineStructure.hasCollapsibleVolumes)
        #expect(onlineStructure.groups.count == 1)
        #expect(onlineStructure.groups[0].header == nil)
        #expect(onlineStructure.groups[0].items.allSatisfy { $0.strippedTitle == nil })

        // 3. Explicit volumeTitle metadata (EPUB / newly imported TXT).
        let explicitMeta = [
            ChapterItem(sourceID: "local", title: "第一卷 起源 · 第一章 序幕", url: "p1", bookUrl: "b", index: 0, volumeTitle: "第一卷 起源"),
            ChapterItem(sourceID: "local", title: "第二章 远行", url: "p2", bookUrl: "b", index: 1, volumeTitle: "第一卷 起源")
        ]
        let metaStructure = CatalogDisplayProjection().volumeStructure(snapshot: nil, chapters: explicitMeta)
        #expect(metaStructure.hasCollapsibleVolumes)
        #expect(metaStructure.groups.count == 1)
        #expect(metaStructure.groups[0].header?.title == "第一卷 起源")
        #expect(metaStructure.groups[0].items[0].strippedTitle == "第一章 序幕")

        // 4. False-positive guards: clickable manga volumes without sub-chapters and ordinary titles stay flat.
        let mangaTankobon = [
            makeChapter(index: 0, title: "第一卷", url: "/vol1"),
            makeChapter(index: 1, title: "第二卷", url: "/vol2"),
            makeChapter(index: 2, title: "第三卷", url: "/vol3")
        ]
        #expect(!CatalogDisplayProjection().volumeStructure(snapshot: nil, chapters: mangaTankobon).hasCollapsibleVolumes)

        let ordinary = [
            makeChapter(index: 0, title: "卷首 · 山河图", url: "cover.xhtml", sourceID: "local"),
            makeChapter(index: 1, title: "第一部手机", url: "c1.xhtml", sourceID: "local"),
            makeChapter(index: 2, title: "第一章 第一卷的秘密", url: "c2.xhtml", sourceID: "local")
        ]
        #expect(!CatalogDisplayProjection().volumeStructure(snapshot: nil, chapters: ordinary).hasCollapsibleVolumes)
    }

    @Test func inferredPlaceholderVolumeHeadersShareContinuousNumberingWithNumericSearch() {
        let chapters = [
            makeChapter(index: 0, title: "第一卷", url: "#"),
            makeChapter(index: 1, title: "第一章 风起", url: "/c1"),
            makeChapter(index: 2, title: "第二章 听雨", url: "/c2"),
            makeChapter(index: 3, title: "第二卷", url: ""),
            makeChapter(index: 4, title: "第三章 归途", url: "/c3")
        ]
        let snapshot = ChapterCatalogSnapshot(chapters: chapters)
        let onlineProjection = CatalogDisplayProjection()
        let onlineStructure = onlineProjection.volumeStructure(snapshot: snapshot, chapters: chapters)
        let onlineNumbering = onlineProjection.continuousNumbering(snapshot: snapshot, chapters: chapters)

        let legacyProjection = CatalogDisplayProjection()
        let legacyStructure = legacyProjection.volumeStructure(snapshot: nil, chapters: chapters)
        let legacyNumbering = legacyProjection.continuousNumbering(snapshot: nil, chapters: chapters)

        #expect(onlineNumbering.readableChapterCount == 3)
        #expect(onlineNumbering.numbersByOffset == [nil, 1, 2, nil, 3])
        #expect(onlineProjection.displayNumbersByOffset(
            snapshot: snapshot, chapters: chapters, numbering: onlineNumbering, structure: onlineStructure
        ) == [nil, 1, 2, nil, 3])
        #expect(onlineNumbering == legacyNumbering)
        #expect(legacyProjection.displayNumbersByOffset(
            snapshot: nil, chapters: chapters, numbering: legacyNumbering, structure: legacyStructure
        ) == [nil, 1, 2, nil, 3])

        #expect(onlineProjection.rows(in: snapshot, keyword: "1", reversed: false).map(\.offset) == [1])
        #expect(onlineProjection.rows(in: snapshot, keyword: "2", reversed: false).map(\.offset) == [2])
        #expect(onlineProjection.rows(in: snapshot, keyword: "3", reversed: false).map(\.offset) == [4])
        #expect(onlineProjection.rows(in: snapshot, keyword: "4", reversed: false).isEmpty)

        #expect(legacyProjection.legacyRows(in: chapters, keyword: "1", reversed: false).map(\.offset) == [1])
        #expect(legacyProjection.legacyRows(in: chapters, keyword: "2", reversed: false).map(\.offset) == [2])
        #expect(legacyProjection.legacyRows(in: chapters, keyword: "3", reversed: false).map(\.offset) == [4])
        #expect(legacyProjection.legacyRows(in: chapters, keyword: "4", reversed: false).isEmpty)
    }

    @Test func qidianFlatOnlineChaptersStayFlatWithoutHeuristicVolumeSplitting() {
        let chapters = [
            makeChapter(index: 0, title: "新篇 第707章 18岁那一年", url: "https://m.qidian.com/chapter/1027339371/707/"),
            makeChapter(index: 1, title: "新篇 第712章 破晓", url: "https://m.qidian.com/chapter/1027339371/712/"),
            makeChapter(index: 2, title: "终篇 第72章 星海深处", url: "https://m.qidian.com/chapter/1027339371/772/"),
            makeChapter(index: 3, title: "终篇 73章 无尽长夜中远行", url: "https://m.qidian.com/chapter/1027339371/773/"),
            makeChapter(index: 4, title: "终篇 第74章 归来", url: "https://m.qidian.com/chapter/1027339371/774/")
        ]
        let snapshot = ChapterCatalogSnapshot(chapters: chapters)
        let structure = CatalogDisplayProjection().volumeStructure(snapshot: snapshot, chapters: chapters)

        #expect(!structure.hasCollapsibleVolumes)
        #expect(structure.groups.count == 1)
        #expect(structure.groups[0].header == nil)
        #expect(structure.groups[0].items.count == 5)
        #expect(structure.groups[0].items.allSatisfy { $0.strippedTitle == nil })
        #expect(!CatalogVolumeTitleParser.isStandaloneVolumeTitle("终篇 73章 无尽长夜中远行"))
        #expect(!CatalogVolumeTitleParser.isStandaloneVolumeTitle("新篇章"))
        #expect(!CatalogVolumeTitleParser.isStandaloneVolumeTitle("新篇的秘密"))
    }

    @Test func flatEPUBVolumePagesKeepReadableItemsAndRefreshProjectionOnSameCountUpdate() {
        let initial = [
            ChapterItem(sourceID: "local", title: "第1卷", url: "v1.xhtml", bookUrl: "b", index: 0),
            ChapterItem(sourceID: "local", title: "第1章", url: "c1.xhtml", bookUrl: "b", index: 1),
            ChapterItem(sourceID: "local", title: "第2章", url: "c2.xhtml", bookUrl: "b", index: 2)
        ]
        let projection = CatalogDisplayProjection()
        let beforeToken = projection.generationToken(snapshot: nil, chapters: initial, keyword: "", conversionMode: 0)
        let beforeStructure = projection.volumeStructure(snapshot: nil, chapters: initial)
        #expect(!beforeStructure.hasCollapsibleVolumes)

        let upgraded = [
            ChapterItem(sourceID: "local", title: "第1卷", url: "v1.xhtml", bookUrl: "b", index: 0, volumeTitle: "第1卷"),
            ChapterItem(sourceID: "local", title: "第1章", url: "c1.xhtml", bookUrl: "b", index: 1, volumeTitle: "第1卷"),
            ChapterItem(sourceID: "local", title: "第2章", url: "c2.xhtml", bookUrl: "b", index: 2, volumeTitle: "第1卷")
        ]
        let afterToken = projection.generationToken(snapshot: nil, chapters: upgraded, keyword: "", conversionMode: 0)
        let afterStructure = projection.volumeStructure(snapshot: nil, chapters: upgraded)
        let numbering = projection.continuousNumbering(snapshot: nil, chapters: upgraded)
        #expect(afterToken != beforeToken)
        #expect(afterStructure.hasCollapsibleVolumes)
        #expect(afterStructure.groups.count == 1)
        #expect(afterStructure.groups[0].header?.title == "第1卷")
        #expect(afterStructure.groups[0].items.count == 3)
        #expect(numbering.numbersByOffset == [1, 2, 3])
        #expect(projection.legacyRows(in: upgraded, keyword: "2", reversed: false).map(\.offset) == [1])
    }
}
