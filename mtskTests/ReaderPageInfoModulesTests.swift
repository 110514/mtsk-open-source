import UIKit
import XCTest
@testable import mtsk

final class ReaderPageInfoModulesTests: XCTestCase {
    // MARK: - 旧开关迁移

    func testLegacyBarsMigrationMatchesOldDefaults() {
        let bars = ReaderPageInfoBars(
            legacyShowingChapterTitle: true,
            showTime: true,
            showBatteryView: true,
            showBatteryLabel: false,
            showChapterProgress: true,
            showBookProgress: true
        )
        // 默认排版：页眉左侧启用书名与章节标题（首页显示书名，其余页显示章节标题）
        XCTAssertEqual(bars.headerLeading, [.bookTitle, .chapterTitle])
        XCTAssertEqual(bars.headerTrailing, [])
        XCTAssertEqual(bars.footerLeading, [.time, .batteryIcon])
        XCTAssertEqual(bars.footerTrailing, [.chapterPage, .bookProgress])

        let flags = bars.legacyFlags
        XCTAssertTrue(flags.showChapterTitle)
        XCTAssertTrue(flags.showTime)
        XCTAssertTrue(flags.showBattery)
        XCTAssertFalse(flags.showBatteryLevel)
        XCTAssertTrue(flags.showChapterProgress)
        XCTAssertTrue(flags.showBookProgress)
    }

    func testVisibilityLegacyInitDerivesBars() {
        let visibility = ReaderPageInfoVisibility(
            showChapterTitle: false,
            showChapterProgress: true,
            showBookProgress: false,
            showTime: false,
            showBattery: false,
            showBatteryLevel: true
        )
        XCTAssertEqual(visibility.pageInfoBars.headerLeading, [])
        XCTAssertEqual(visibility.pageInfoBars.footerLeading, [.batteryLevel])
        XCTAssertEqual(visibility.pageInfoBars.footerTrailing, [.chapterPage])
        XCTAssertTrue(visibility.showsFooter)
        XCTAssertFalse(visibility.showsHeader)
    }

    // MARK: - 同侧去重 / 跨侧保留

    func testNormalizedDedupesPerSideButAllowsAcrossSides() {
        let bars = ReaderPageInfoBars(
            headerLeading: [.chapterTitle, .chapterTitle, .bookTitle, .chapterTitle],
            headerTrailing: [.time],
            footerLeading: [.chapterPage, .time],
            footerTrailing: [.chapterPage, .bookProgress, .chapterPage]
        ).normalized()
        XCTAssertEqual(bars.headerLeading, [.chapterTitle, .bookTitle])
        XCTAssertEqual(bars.headerTrailing, [.time])
        XCTAssertEqual(bars.footerLeading, [.chapterPage, .time])
        XCTAssertEqual(bars.footerTrailing, [.chapterPage, .bookProgress])
    }

    // MARK: - 首页书名规则

    func testResolverShowsBookTitleOnlyOnFirstPageAndHidesChapterTitleThere() {
        let leading: [ReaderPageInfoModuleKind] = [.chapterTitle, .bookTitle]
        let first = ReaderPageInfoModuleResolver.visibleKinds(
            leading: leading, trailing: [], isChapterFirstPage: true,
            hasBatteryLevel: true, hasBookPage: true
        )
        XCTAssertEqual(first.leading, [.bookTitle])
        XCTAssertEqual(first.trailing, [])

        let other = ReaderPageInfoModuleResolver.visibleKinds(
            leading: leading, trailing: [], isChapterFirstPage: false,
            hasBatteryLevel: true, hasBookPage: true
        )
        XCTAssertEqual(other.leading, [.chapterTitle])
    }

    func testResolverDoesNotHideChapterTitleOnFirstPageWithoutBookTitleInSameBar() {
        let first = ReaderPageInfoModuleResolver.visibleKinds(
            leading: [.chapterTitle], trailing: [], isChapterFirstPage: true,
            hasBatteryLevel: true, hasBookPage: true
        )
        XCTAssertEqual(first.leading, [.chapterTitle])
    }

    func testResolverHidesUnavailableBatteryAndBookPage() {
        let visible = ReaderPageInfoModuleResolver.visibleKinds(
            leading: [.time, .batteryIcon, .batteryLevel],
            trailing: [.bookPage, .bookProgress],
            isChapterFirstPage: true,
            hasBatteryLevel: false,
            hasBookPage: false
        )
        XCTAssertEqual(visible.leading, [.time])
        XCTAssertEqual(visible.trailing, [.bookProgress])
    }

    // MARK: - 左右两侧书名 / 章节标题互相独立

    func testResolverKeepsTrailingChapterTitleWhenLeadingHasBookTitleAndChapterTitle() {
        let bars = ReaderPageInfoBars(
            headerLeading: [.bookTitle, .chapterTitle],
            headerTrailing: [.chapterTitle]
        )
        let first = ReaderPageInfoModuleResolver.visibleKinds(
            leading: bars.headerLeading, trailing: bars.headerTrailing, isChapterFirstPage: true,
            hasBatteryLevel: true, hasBookPage: true
        )
        // 章首页：左侧有书名只替换左侧章节标题，右侧章节标题仍照常显示
        XCTAssertEqual(first.leading, [.bookTitle])
        XCTAssertEqual(first.trailing, [.chapterTitle])

        let other = ReaderPageInfoModuleResolver.visibleKinds(
            leading: bars.headerLeading, trailing: bars.headerTrailing, isChapterFirstPage: false,
            hasBatteryLevel: true, hasBookPage: true
        )
        XCTAssertEqual(other.leading, [.chapterTitle])
        XCTAssertEqual(other.trailing, [.chapterTitle])

        // 书名在右侧时同理只影响右侧
        let mirrored = ReaderPageInfoModuleResolver.visibleKinds(
            leading: [.chapterTitle], trailing: [.bookTitle, .chapterTitle], isChapterFirstPage: true,
            hasBatteryLevel: true, hasBookPage: true
        )
        XCTAssertEqual(mirrored.leading, [.chapterTitle])
        XCTAssertEqual(mirrored.trailing, [.bookTitle])
    }

    func testResolverSuppressesChapterTitleForChapterHeadingOnlyWithoutBookTitle() {
        // 章首页显示章首大标题且整栏没有书名模块 -> 页眉章节标题隐藏，避免与正文大标题重复
        let hidden = ReaderPageInfoModuleResolver.visibleKinds(
            leading: [.chapterTitle], trailing: [.chapterTitle], isChapterFirstPage: true,
            hasBatteryLevel: true, hasBookPage: true, suppressesChapterTitleForHeading: true
        )
        XCTAssertEqual(hidden.leading, [])
        XCTAssertEqual(hidden.trailing, [])

        // 同栏有书名模块时按「书名替换同侧章节标题」处理，另一侧章节标题保留
        let kept = ReaderPageInfoModuleResolver.visibleKinds(
            leading: [.bookTitle, .chapterTitle], trailing: [.chapterTitle], isChapterFirstPage: true,
            hasBatteryLevel: true, hasBookPage: true, suppressesChapterTitleForHeading: true
        )
        XCTAssertEqual(kept.leading, [.bookTitle])
        XCTAssertEqual(kept.trailing, [.chapterTitle])

        // 非章首页不抑制
        let otherPage = ReaderPageInfoModuleResolver.visibleKinds(
            leading: [.chapterTitle], trailing: [], isChapterFirstPage: false,
            hasBatteryLevel: true, hasBookPage: true, suppressesChapterTitleForHeading: true
        )
        XCTAssertEqual(otherPage.leading, [.chapterTitle])
    }

    // MARK: - 单一状态源：pageInfoBars → 旧版开关

    func testLegacyModuleSetterMapsToSlotsAndVisibilityDerivesFlags() {
        var bars = ReaderPageInfoBars(
            headerLeading: [], headerTrailing: [], footerLeading: [], footerTrailing: []
        )
        bars.setLegacyModuleEnabled(.chapterTitle, true)
        bars.setLegacyModuleEnabled(.time, true)
        bars.setLegacyModuleEnabled(.batteryIcon, true)
        bars.setLegacyModuleEnabled(.batteryLevel, true)
        bars.setLegacyModuleEnabled(.chapterPage, true)
        bars.setLegacyModuleEnabled(.bookProgress, true)
        XCTAssertEqual(bars.headerLeading, [.chapterTitle])
        XCTAssertEqual(bars.footerLeading, [.time, .batteryIcon, .batteryLevel])
        XCTAssertEqual(bars.footerTrailing, [.chapterPage, .bookProgress])
        bars.setLegacyModuleEnabled(.chapterTitle, false)
        bars.setLegacyModuleEnabled(.bookProgress, false)
        XCTAssertTrue(bars.headerIsEmpty)
        XCTAssertEqual(bars.footerTrailing, [.chapterPage])

        var visibility = ReaderPageInfoVisibility(
            showChapterTitle: false,
            showChapterProgress: false,
            showBookProgress: false,
            showTime: false,
            showBattery: false,
            showBatteryLevel: false
        )
        XCTAssertFalse(visibility.showsHeader)
        visibility.pageInfoBars.footerLeading = [.bookPage]
        XCTAssertTrue(visibility.showsFooter)
        XCTAssertTrue(visibility.showsFooterLeadingItems)
        XCTAssertFalse(visibility.showTime)
        visibility.pageInfoBars.headerTrailing = [.chapterTitle]
        XCTAssertTrue(visibility.showsHeader)
        XCTAssertTrue(visibility.showChapterTitle)
        let stripped = visibility.hidingHeaderChapterTitle()
        XCTAssertFalse(stripped.showsHeader)
        XCTAssertTrue(visibility.showsHeader)
    }

    func testPreferencesAndSnapshotLegacyFlagsDeriveFromSlots() {
        var prefs = ReaderLayoutPreferences(
            snapshot: ReaderLayoutSnapshot(),
            fontName: "",
            layoutPresetID: "default1"
        )
        XCTAssertEqual(prefs.pageInfoBars.headerLeading, [.bookTitle, .chapterTitle])
        prefs.showTime = true
        XCTAssertEqual(prefs.pageInfoBars.footerLeading, [.time])
        XCTAssertTrue(prefs.showTime)
        prefs.showChapterTitle = false
        XCTAssertFalse(prefs.showChapterTitle)
        XCTAssertEqual(prefs.pageInfoBars.headerLeading, [.bookTitle])
        prefs.addPageInfoModule(.bookPage, to: .footerLeading)
        XCTAssertEqual(prefs.pageInfoBars.footerLeading, [.time, .bookPage])
        XCTAssertTrue(prefs.showTime)
        XCTAssertTrue(prefs.showChapterProgress)
        XCTAssertTrue(prefs.showBookProgress)
        XCTAssertFalse(prefs.showBatteryView)

        let snapshot = prefs.toSnapshot()
        XCTAssertEqual(snapshot.pageInfoBars, prefs.pageInfoBars)
        XCTAssertTrue(snapshot.showTime)
        XCTAssertFalse(snapshot.showChapterTitle)
        var edited = snapshot
        edited.showBookProgress = false
        XCTAssertEqual(edited.pageInfoBars.footerTrailing, [.chapterPage])
        XCTAssertFalse(edited.showBookProgress)
    }

    // MARK: - 全书页码估算

    func testBookPageNumberEstimatesFromKnownChapters() {
        // 样例预览：第 7 章（序号 6）共 24 章，当前章 6 页、首页 → 37/144
        XCTAssertEqual(
            ReaderBookPageNumber.text(
                chapterIndex: 6, pageIndex: 0,
                knownChapterPageCounts: [6: 6], totalChapterCount: 24
            ),
            "37/144"
        )
        // 已知相邻章用真实页数，未知章按已知章平均页数（(4+6+5)/3 = 5）估算
        let mixed = ReaderBookPageNumber.estimate(
            chapterIndex: 1, pageIndex: 2,
            knownChapterPageCounts: [0: 4, 1: 6, 2: 5], totalChapterCount: 4
        )
        XCTAssertEqual(mixed?.ordinal, 7)
        XCTAssertEqual(mixed?.totalPages, 20)
        XCTAssertEqual(
            ReaderBookPageNumber.text(
                chapterIndex: 1, pageIndex: 2,
                knownChapterPageCounts: [0: 4, 1: 6, 2: 5], totalChapterCount: 4
            ),
            "7/20"
        )
        // 当前章尚未分页 → 模块不显示
        XCTAssertNil(
            ReaderBookPageNumber.text(
                chapterIndex: 3, pageIndex: 0,
                knownChapterPageCounts: [0: 4, 1: 6, 2: 5], totalChapterCount: 4
            )
        )
        // 章节序号越界 / 空数据 → nil
        XCTAssertNil(
            ReaderBookPageNumber.text(
                chapterIndex: -1, pageIndex: 0,
                knownChapterPageCounts: [0: 4], totalChapterCount: 4
            )
        )
        XCTAssertNil(
            ReaderBookPageNumber.text(
                chapterIndex: 0, pageIndex: 0,
                knownChapterPageCounts: [:], totalChapterCount: 4
            )
        )
        // 单章书：页序即章内页序，总页数即本章页数
        XCTAssertEqual(
            ReaderBookPageNumber.text(
                chapterIndex: 0, pageIndex: 4,
                knownChapterPageCounts: [0: 5], totalChapterCount: 1
            ),
            "5/5"
        )
    }

    // MARK: - 页眉 / 页脚真实高度

    func testHeaderAndFooterReserveRealBarHeights() {
        // 默认 12pt 页眉：与页脚同口径（行高 + 4pt，最低 18pt）
        let defaultVisibility = ReaderPageInfoVisibility()
        let defaultHeaderStyle = ReaderPageHeaderStyle()
        XCTAssertEqual(defaultHeaderStyle.singleLineHeight, max(18, ceil(defaultHeaderStyle.font.lineHeight) + 4))
        XCTAssertEqual(defaultHeaderStyle.height, defaultHeaderStyle.singleLineHeight)
        let bounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        let safeArea = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let layout = ReaderViewportLayout(
            bounds: bounds, safeAreaInsets: safeArea, horizontalPadding: 20,
            topMargin: 0, bottomMargin: 0,
            widgetInsets: ReaderPageWidgetInsets(left: 0, right: 0, bottom: 0, titleLeft: 0, titleTop: 0, titleRight: 0),
            visibility: defaultVisibility, allowsDoubleColumn: false, fontSize: 20
        )
        XCTAssertEqual(layout.title.height, defaultHeaderStyle.singleLineHeight, accuracy: 0.01)
        XCTAssertEqual(layout.title.minY, layout.title.maxY - layout.title.height, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(
            layout.body.minY,
            layout.title.maxY + ReaderPageLayout.titleToBodySpacing - 0.01
        )

        // 页眉放大字号时页眉高度同步增大
        let largeHeader = ReaderPageInfoVisibility(headerStyle: ReaderPageHeaderStyle(fontSize: 24, fontWeight: 0))
        let largeHeight = ReaderViewportLayout.resolvedHeaderHeight(for: largeHeader, availableWidth: 353)
        XCTAssertEqual(largeHeight, largeHeader.headerStyle.singleLineHeight, accuracy: 0.01)
        XCTAssertGreaterThan(largeHeight, layout.title.height)

        // 页脚只放「全书页码」（旧开关全关）也要按真实栏高占位，不能缩成 0
        var bookPageOnlyFooter = ReaderPageInfoVisibility(
            showChapterTitle: false,
            showChapterProgress: false,
            showBookProgress: false,
            showTime: false,
            showBattery: false,
            showBatteryLevel: false
        )
        bookPageOnlyFooter.pageInfoBars.footerLeading = [.bookPage]
        let footerHeight = ReaderViewportLayout.resolvedFooterHeight(
            for: bookPageOnlyFooter,
            availableWidth: 353
        )
        XCTAssertEqual(footerHeight, bookPageOnlyFooter.footerStyle.singleLineHeight, accuracy: 0.01)
        let footerLayout = ReaderViewportLayout(
            bounds: bounds, safeAreaInsets: safeArea, horizontalPadding: 20,
            topMargin: 0, bottomMargin: 0,
            widgetInsets: ReaderPageWidgetInsets(left: 0, right: 0, bottom: 0, titleLeft: 0, titleTop: 0, titleRight: 0),
            visibility: bookPageOnlyFooter, allowsDoubleColumn: false, fontSize: 20
        )
        XCTAssertEqual(footerLayout.footer.height, footerHeight, accuracy: 0.01)
        XCTAssertLessThanOrEqual(footerLayout.body.maxY, footerLayout.footer.minY + 0.01)
    }

    // MARK: - 文案

    func testChapterProgressAndBookPageTexts() {
        XCTAssertEqual(ReaderPageInfoText.chapterProgress(pageIndex: 1, totalPages: 8), "25.0%")
        XCTAssertEqual(ReaderPageInfoText.bookPage(ordinal: 37, totalPages: 420), "37/420")
        XCTAssertEqual(ReaderPageInfoText.bookPage(ordinal: 37, totalPages: nil), "第 37 页")
        XCTAssertNil(ReaderPageInfoText.bookPage(ordinal: nil, totalPages: nil))
    }

    // MARK: - 栏布局求解器

    func testBarSolverPlacesWidthsWithinAvailableWidthAndHidesOverflow() {
        let leading: [ReaderPageBarResolvedModule] = [
            .init(kind: .time, text: "21:30", hasSeparatorBefore: false),
            .init(kind: .batteryIcon, text: nil, hasSeparatorBefore: false),
            .init(kind: .batteryLevel, text: "86%", hasSeparatorBefore: false),
            .init(kind: .chapterPage, text: "1/6", hasSeparatorBefore: false),
            .init(kind: .bookProgress, text: "36.8%", hasSeparatorBefore: true)
        ]
        let trailing: [ReaderPageBarResolvedModule] = [
            .init(kind: .bookTitle, text: "红笺旧事", hasSeparatorBefore: false)
        ]
        let narrow = ReaderPageBarLayoutSolver.layout(
            leading: leading, trailing: trailing,
            availableWidth: 140, styleFontSize: 11, styleFontWeight: 0
        )
        XCTAssertFalse(narrow.hidden.isEmpty)
        for placed in narrow.leading + narrow.trailing {
            XCTAssertGreaterThanOrEqual(placed.frame.minX, -0.5)
            XCTAssertLessThanOrEqual(placed.frame.maxX, 140.5)
        }
        XCTAssertEqual(narrow.font.pointSize, 11 * 0.85, accuracy: 0.2)

        let wide = ReaderPageBarLayoutSolver.layout(
            leading: leading, trailing: trailing,
            availableWidth: 600, styleFontSize: 11, styleFontWeight: 0
        )
        XCTAssertTrue(wide.hidden.isEmpty)
        XCTAssertEqual(wide.font.pointSize, 11, accuracy: 0.01)
        // 右侧模块贴右对齐
        if let last = wide.trailing.last {
            XCTAssertEqual(last.frame.maxX, 600, accuracy: 1.0)
        }
    }

    // MARK: - 快照 Codable 与迁移

    func testSnapshotRoundTripKeepsPageInfoBars() throws {
        var snapshot = ReaderLayoutSnapshot()
        snapshot.pageInfoBars = ReaderPageInfoBars(
            headerLeading: [.chapterTitle, .bookTitle],
            headerTrailing: [.time],
            footerLeading: [.chapterPage, .batteryIcon],
            footerTrailing: [.bookProgress]
        )
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(ReaderLayoutSnapshot.self, from: data)
        XCTAssertEqual(decoded.pageInfoBars, snapshot.pageInfoBars.normalized())
        // 兼容布尔值由槽位推导：头部含章节标题、页脚含电池图标/章节页码/全书进度
        XCTAssertTrue(decoded.showChapterTitle)
        XCTAssertTrue(decoded.showBatteryView)
        XCTAssertTrue(decoded.showChapterProgress)
        XCTAssertTrue(decoded.showBookProgress)
        XCTAssertFalse(decoded.showTime)
    }

    func testLegacySnapshotWithoutBarsMigratesFromOldBooleans() throws {
        var snapshot = ReaderLayoutSnapshot()
        snapshot.showChapterTitle = true
        snapshot.showTime = true
        snapshot.showBatteryLabel = true
        snapshot.showChapterProgress = true
        snapshot.showBookProgress = false
        let data = try JSONEncoder().encode(snapshot)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "pageInfoBars")
        let legacyData = try JSONSerialization.data(withJSONObject: json)
        let decoded = try JSONDecoder().decode(ReaderLayoutSnapshot.self, from: legacyData)
        XCTAssertEqual(decoded.pageInfoBars.headerLeading, [.bookTitle, .chapterTitle])
        XCTAssertEqual(decoded.pageInfoBars.footerLeading, [.time, .batteryLevel])
        XCTAssertEqual(decoded.pageInfoBars.footerTrailing, [.chapterPage])
    }

    func testDefaultBarsEnableBookTitleAndBookProgress() {
        XCTAssertEqual(
            ReaderPageInfoBars(),
            ReaderPageInfoBars(
                headerLeading: [.bookTitle, .chapterTitle],
                headerTrailing: [],
                footerLeading: [],
                footerTrailing: [.chapterPage, .bookProgress]
            )
        )
        // 首页：同栏有书名 → 只显示书名；其他页：显示章节标题
        let first = ReaderPageInfoModuleResolver.visibleKinds(
            leading: ReaderPageInfoBars().headerLeading, trailing: [], isChapterFirstPage: true,
            hasBatteryLevel: true, hasBookPage: false
        )
        XCTAssertEqual(first.leading, [.bookTitle])
        let other = ReaderPageInfoModuleResolver.visibleKinds(
            leading: ReaderPageInfoBars().headerLeading, trailing: [], isChapterFirstPage: false,
            hasBatteryLevel: true, hasBookPage: false
        )
        XCTAssertEqual(other.leading, [.chapterTitle])
    }
}
