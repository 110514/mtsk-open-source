import SwiftUI
import UIKit
import XCTest
@testable import mtsk

final class BookshelfNativeSwipeTests: XCTestCase {
    @available(iOS 26.0, *)
    @MainActor
    func testRemoteCoverLoadsOnMountAndRefresh() async throws {
        let id = UUID().uuidString
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(id)
        let database = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mtsk").appendingPathComponent(id + ".sqlite")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ShelfCoverProtocol.self]
        let network = URLSession(configuration: config)
        defer {
            network.invalidateAndCancel()
            try? files.removeItem(at: directory)
            for suffix in ["", "-wal", "-shm"] { try? files.removeItem(atPath: database.path + suffix) }
        }
        let store = CoverStore(directoryURL: directory, session: network)
        let container = DependencyContainer(databaseFilename: database.lastPathComponent, coverStore: store)
        let session = BookshelfSwipeSession()
        func shelf(_ url: String) -> some View {
            BookshelfSwipeRow(session: session, rowHeight: 108, isPinned: false,
                              onPin: {}, onDetail: {}, onDelete: {}, onTap: {}, onTapCover: nil) { _ in
                HStack {
                    AppBookCoverView(sourceID: id, coverURL: url, title: "远程封面", preset: .shelfRow)
                    Text("远程封面")
                }
            }
            .environmentObject(container)
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let first = "https://covers.invalid/\(id)/first.png"
        let second = "https://covers.invalid/\(id)/second.png"
        let host = UIHostingController(rootView: shelf(first))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        for url in [first, second] {
            if url == second { host.rootView = shelf(second) }
            window.layoutIfNeeded()
            // 只有 DecodedCoverImageView 完成异步加载、解码和提交后才会写入此键。
            let size = AppBookCoverPreset.shelfRow.size
            let key = RecentCoverImages.key(sourceID: id, coverURL: url, localPath: nil,
                                            width: size.width, height: size.height) as NSString
            defer { RecentCoverImages.cache.removeObject(forKey: key) }
            for _ in 0..<200 {
                if RecentCoverImages.cache.object(forKey: key) != nil { break }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            let path = await store.cachedPath(forRemoteURL: url)
            XCTAssertNotNil(path, "未使用外层容器的 CoverStore 加载 \(url)")
            XCTAssertNotNil(RecentCoverImages.cache.object(forKey: key), "未完成封面解码 \(url)")
        }
    }

    @MainActor
    func testCompactActionsKeepFullBookHeightAndHitArea() throws {
        let content = Text("书名").frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle()).onTapGesture {}
        let row = NativeShelfRow(session: BookshelfSwipeSession(), rowHeight: 108, isPinned: true,
                                 onPin: {}, onDetail: {}, onDelete: {}, row: AnyView(content))
        let controller = NativeShelfRow.Controller(row)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        parent.addChild(controller)
        let table = try XCTUnwrap(controller.view as? UITableView)
        table.frame = CGRect(x: 0, y: 0, width: 390, height: 108)
        parent.view.addSubview(table)
        controller.didMove(toParent: parent)
        table.layoutIfNeeded()
        let index = IndexPath(row: 0, section: 0)
        let cell = try XCTUnwrap(table.cellForRow(at: index))
        cell.layoutIfNeeded()
        if #available(iOS 26.0, *) {
            XCTAssertEqual(table.rowHeight, AppRowSwipeActions.rowHeight)
        } else {
            XCTAssertEqual(table.rowHeight, 108)
        }
        XCTAssertEqual(cell.frame.midY, table.bounds.midY, accuracy: 0.5)
        for y in [table.bounds.minY + 4, table.bounds.midY, table.bounds.maxY - 4] {
            let point = CGPoint(x: 32, y: y)
            XCTAssertEqual(table.indexPathForRow(at: point), index)
            let target = try XCTUnwrap(table.hitTest(point, with: nil))
            if #available(iOS 26.0, *), !cell.frame.contains(point) {
                let book = try XCTUnwrap(controller.children.first?.view)
                XCTAssertTrue(target === book || target.isDescendant(of: book), "页边点击应交给书籍内容，y=\(y)")
            }
        }
        let config = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: index))
        XCTAssertNil(config.actions.last?.title)
        XCTAssertNotNil(config.actions.last?.image)
        XCTAssertEqual(config.actions.last?.accessibilityLabel, String(localized: "取消置顶"))
    }

    @available(iOS 26.0, *)
    @MainActor
    func testBookStaysFullHeightDuringEditingAndRefresh() throws {
        let session = BookshelfSwipeSession()
        func makeRow(_ title: String) -> NativeShelfRow {
            NativeShelfRow(session: session, rowHeight: 108, isPinned: false,
                           onPin: {}, onDetail: {}, onDelete: {}, row: AnyView(Text(title)))
        }
        let controller = NativeShelfRow.Controller(makeRow("书名"))
        let table = try XCTUnwrap(controller.view as? UITableView)
        table.frame = CGRect(x: 0, y: 0, width: 390, height: 108)
        table.layoutIfNeeded()
        let cell = try XCTUnwrap(table.cellForRow(at: IndexPath(row: 0, section: 0)))
        let book = try XCTUnwrap(controller.children.first?.view)
        for editing in [true, false, true, false] {
            cell.setEditing(editing, animated: false)
            cell.clipsToBounds = true
            cell.contentView.clipsToBounds = true
            controller.update(makeRow("刷新后的书名"))
            cell.setNeedsLayout()
            cell.layoutIfNeeded()
            XCTAssertTrue(controller.children.first?.view === book)
            XCTAssertFalse(cell.clipsToBounds)
            XCTAssertFalse(cell.contentView.clipsToBounds)
            XCTAssertEqual(cell.contentView.bounds.height, AppRowSwipeActions.rowHeight, accuracy: 0.5)
            let frame = book.convert(book.bounds, to: table)
            XCTAssertEqual(frame.minY, table.bounds.minY, accuracy: 0.5)
            XCTAssertEqual(frame.maxY, table.bounds.maxY, accuracy: 0.5)
        }
    }

    @MainActor
    func testNativeSwipeActionsAndDrawer() throws {
        let session = BookshelfSwipeSession()
        let row = NativeShelfRow(session: session, rowHeight: 108, isPinned: false,
                                 onPin: {}, onDetail: {}, onDelete: {}, row: AnyView(Text("书名")))
        let controller = NativeShelfRow.Controller(row)
        let table = try XCTUnwrap(controller.view as? UITableView)
        let index = IndexPath(row: 0, section: 0)
        let config = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: index))
        XCTAssertFalse(config.performsFirstActionWithFullSwipe)
        XCTAssertEqual(config.actions.map(\.style), [.destructive, .normal, .normal])
        XCTAssertTrue(config.actions.allSatisfy { $0.title == nil && $0.image != nil })
        XCTAssertEqual(config.actions.compactMap(\.accessibilityLabel), [String(localized: "删除"), String(localized: "详情"), String(localized: "置顶")])
        BookshelfSwipeGate.isDrawerDragging = true
        defer { BookshelfSwipeGate.isDrawerDragging = false }
        XCTAssertNil(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: index))
    }

    @MainActor
    func testDelayedEndOfPreviousRowDoesNotReleaseDrawerOrOpenBook() {
        let session = BookshelfSwipeSession()
        let first = UITableView()
        let second = UITableView()
        session.begin(first)
        session.begin(second)
        session.end(first)
        XCTAssertTrue(BookshelfSwipeGate.isBlockingDrawer)
        session.tap { XCTFail("展开时点击应只收起操作按钮") }
        XCTAssertFalse(BookshelfSwipeGate.isBlockingDrawer)
    }

    @MainActor
    func testOnlyVerticalOuterPanClosesOpenRow() {
        XCTAssertFalse(BookshelfSwipeSession.shouldCloseForOuterPan(velocity: CGPoint(x: 260, y: 18)))
        XCTAssertFalse(BookshelfSwipeSession.shouldCloseForOuterPan(velocity: CGPoint(x: -240, y: 12)))
        XCTAssertFalse(BookshelfSwipeSession.shouldCloseForOuterPan(velocity: .zero))
        XCTAssertTrue(BookshelfSwipeSession.shouldCloseForOuterPan(velocity: CGPoint(x: 16, y: 180)))
        XCTAssertTrue(BookshelfSwipeSession.shouldCloseForOuterPan(velocity: CGPoint(x: -20, y: -160)))
    }

    @MainActor
    func testOutsideTapDismissOnlyForNonRowArea() {
        let scroll = UIScrollView()
        let table = UITableView()
        let host = UIView()
        let blank = UIView()
        scroll.addSubview(table)
        scroll.addSubview(blank)
        table.addSubview(host)
        XCTAssertFalse(BookshelfSwipeSession.canDismissOnTap(host))
        XCTAssertFalse(BookshelfSwipeSession.canDismissOnTap(table))
        XCTAssertTrue(BookshelfSwipeSession.canDismissOnTap(blank))
        XCTAssertTrue(BookshelfSwipeSession.canDismissOnTap(scroll))
        XCTAssertTrue(BookshelfSwipeSession.canDismissOnTap(nil))
    }

    @MainActor
    func testOutsideTapRecognizerIsRemovedWhenSwipeEnds() {
        let scroll = UIScrollView()
        let wrapper = UIView()
        let table = UITableView()
        scroll.addSubview(wrapper)
        wrapper.addSubview(table)
        let session = BookshelfSwipeSession()
        let initialCount = scroll.gestureRecognizers?.count ?? 0
        session.begin(table)
        defer { session.end(table) }
        XCTAssertEqual(scroll.gestureRecognizers?.count ?? 0, initialCount + 1)
        session.end(table)
        XCTAssertEqual(scroll.gestureRecognizers?.count ?? 0, initialCount)
    }
}

/// 只替换测试会话的网络响应，保留书源解析、缓存和解码逻辑。
private final class ShelfCoverProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "covers.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        // 60 × 84 黑白双色 PNG，避免被当成纯色占位图。
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAADwAAABUCAAAAAD7MAuZAAAALElEQVR4nO3LoQEAAAwCIP9/2n1gXYFOMnXaV5ZlWZZlWZZlWZZlWZbl/ucD45nOsHai4toAAAAASUVORK5CYII=")!
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "image/png"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: png)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
