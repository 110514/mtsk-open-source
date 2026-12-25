import XCTest

/// 启动冒烟测试：App 冷启动后必须能渲染出根界面，不得白屏 / 启动即崩。
///
/// 背景：改动书架首页（沉浸顶栏 + 底部 Dock）后，真机安装出现白屏、启动不了。
/// 这个测试在模拟器上冷启动 App，断言首页关键元素存在，并在失败时保留截图，
/// 让「白屏」能被 CI 立刻抓到，而不是等人工装包才发现。
final class AppLaunchHomeSmokeTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        // -ui-test-home-dock 让 App 以全新书架界面启动，确定性地覆盖 Dock 渲染路径。
        app.launchArguments = ["-ui-testing", "-ui-test-local-reading-fixture", "-ui-test-home-dock"]
        app.launchEnvironment["MTSK_UI_TEST_DATABASE"] = "mtsk-launch-\(UUID().uuidString).sqlite"
        app.launchInSimplifiedChinese()
    }

    override func tearDownWithError() throws {
        if testRun?.failureCount ?? 0 > 0 {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "Launch white screen failure"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        app.terminate()
    }

    /// 冷启动后 App 必须还在前台（启动即崩会直接失败），且根界面已渲染。
    @MainActor
    func testColdLaunchRendersHomeRootWithoutWhiteScreen() throws {
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 40),
            "App did not reach runningForeground after cold launch"
        )

        // 新首页（Dock）只在 iOS 26+ 渲染（对应 App 侧 HomeDockSettings.systemSupportsNewUI）。
        // 支持的模拟器上必须出现 Dock：缺失就是新首页回归（白屏或 Dock 未渲染），
        // 不能再拿旧抽屉/模式切换控件兜底，否则回归会被当成通过。
        if systemSupportsHomeDock {
            guard waitForHomeDock() else {
                attachScreenshot(named: "Home dock missing")
                XCTFail("Home dock did not render on iOS 26+ (white screen or new home UI regression)")
                return
            }
            // 底栏单独出现时首页仍可能是空白页。验证可交互的顶栏导入按钮、书架及夹具书籍。
            let shelf = app.scrollViews["bookshelf.scroll"].firstMatch
            XCTAssertTrue(shelf.waitForExistence(timeout: 10))
            let importButton = app.buttons["root.siteManager.button"].firstMatch
            XCTAssertTrue(importButton.waitForExistence(timeout: 10))
            XCTAssertTrue(importButton.isHittable, "书架顶栏导入按钮不可点击")
            let book = shelf.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'bookshelf.local.'")).firstMatch
            XCTAssertTrue(book.waitForExistence(timeout: 15), "首屏没有显示本地测试书")
            importButton.tap()
            XCTAssertTrue(app.buttons["导入书籍或书源"].firstMatch.waitForExistence(timeout: 5))
            return
        }

        // 系统本身不支持 Dock（iOS < 26）时，才回退到旧首页控件判断根界面已渲染。
        let rootAppeared = app.descendants(matching: .any)["root.siteManager.button"].firstMatch.waitForExistence(timeout: 25)
            || app.descendants(matching: .any)["home.mode.picker"].firstMatch.waitForExistence(timeout: 10)

        XCTAssertTrue(
            rootAppeared,
            "Home root did not render: no drawer button, no mode picker (white screen?)"
        )
    }

    /// 全新书架界面打开时，底部 Dock 必须渲染出默认入口且不崩溃（「添加书籍」是候选功能，默认关闭）。
    @MainActor
    func testHomeDockRendersAllTabsWithoutCrash() throws {
        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 40),
            "App did not reach runningForeground after cold launch"
        )

        // 只有系统确实不支持 Dock 时才跳过；支持的模拟器上 Dock 缺失就是回归，必须断言失败。
        guard systemSupportsHomeDock else {
            throw XCTSkip("Home dock requires iOS 26+; current system does not support the new home UI")
        }

        guard waitForHomeDock() else {
            attachScreenshot(named: "Home dock missing")
            XCTFail("Home dock not present on iOS 26+ (new home UI regression)")
            return
        }

        for identifier in ["home.dock.bookshelf", "home.dock.discover", "home.dock.stats", "home.dock.settings", "home.dock.search"] {
            XCTAssertTrue(
                app.dockItem(identifier).waitForExistence(timeout: 5),
                "Missing dock item: \(identifier)"
            )
        }
        XCTAssertFalse(app.dockItem("home.dock.add").exists, "添加书籍默认应关闭")
    }

    @MainActor
    func testNativeDockDragAndSearchReturnToSelectedPage() throws {
        guard systemSupportsHomeDock else { throw XCTSkip("需要 iOS 26+ 的系统标签栏") }
        XCTAssertTrue(waitForHomeDock())
        let shelf = app.dockItem("home.dock.bookshelf")
        let discover = app.dockItem("home.dock.discover")
        let search = app.dockItem("home.dock.search")
        XCTAssertTrue(shelf.waitForExistence(timeout: 5))
        XCTAssertTrue(discover.waitForExistence(timeout: 5))
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        shelf.press(forDuration: 0.3, thenDragTo: discover)
        let discoverPage = app.scrollViews["discover.scroll"].firstMatch
        XCTAssertTrue(discoverPage.waitForExistence(timeout: 8))
        XCTAssertTrue(discover.isSelected)
        search.tap()
        let back = app.buttons["search.back.button"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 8))
        back.tap()
        XCTAssertTrue(discoverPage.waitForExistence(timeout: 8))
        XCTAssertTrue(discover.isSelected, "搜索返回应保留原标签")
        shelf.tap()
        XCTAssertTrue(app.buttons["root.siteManager.button"].firstMatch.waitForExistence(timeout: 8))
    }

    @MainActor
    func testNativeDockCustomOrderAndImportKeepBookshelfSelected() throws {
        guard systemSupportsHomeDock else { throw XCTSkip("需要 iOS 26+ 的系统标签栏") }
        app.terminate()
        let items = #"[{"id":"discover","isEnabled":true},{"id":"shelf","isEnabled":true},{"id":"importBooks","isEnabled":true},{"id":"stats","isEnabled":false},{"id":"settings","isEnabled":false}]"#
        // UserDefaults 按属性列表解析启动参数，JSON 数组必须作为字符串传入。
        let itemsArgument = String(decoding: try JSONEncoder().encode(items), as: UTF8.self)
        app.launchArguments += ["-ui.homeDock.items.v2", itemsArgument,
                                "-ui.homeDock.searchIndependent.v1", "0", "-ui.homeDock.showsText.v1", "0"]
        app.launchInSimplifiedChinese()
        XCTAssertTrue(waitForHomeDock())
        let shelf = app.dockItem("home.dock.bookshelf")
        let discover = app.dockItem("home.dock.discover")
        let add = app.dockItem("home.dock.add")
        let search = app.dockItem("home.dock.search")
        XCTAssertTrue(discover.waitForExistence(timeout: 5))
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertFalse(app.dockItem("home.dock.stats").exists)
        XCTAssertLessThan(discover.frame.midX, shelf.frame.midX)
        XCTAssertLessThan(shelf.frame.midX, add.frame.midX)
        XCTAssertLessThan(add.frame.midX, search.frame.midX)
        XCTAssertTrue(shelf.isSelected)
        add.tap()
        XCTAssertTrue(app.buttons["导入书籍或书源"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["局域网阅读"].firstMatch.exists)
        // 点菜单外部关闭，检查没有切到空的动作页，也没有自动触发导入。
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        let importButton = app.buttons["root.siteManager.button"].firstMatch
        XCTAssertTrue(importButton.waitForExistence(timeout: 5))
        XCTAssertTrue(importButton.isHittable)
        XCTAssertTrue(shelf.isSelected)
    }

    /// 直接检查系统栏和书架按钮，避免把容器标识当作底栏已渲染的证据。
    @MainActor
    private func waitForHomeDock(timeout: TimeInterval = 25) -> Bool {
        let bar = app.tabBars.firstMatch
        guard bar.waitForExistence(timeout: timeout) else { return false }
        let found = app.dockItem("home.dock.bookshelf").waitForExistence(timeout: 5)
        if !found { print(bar.debugDescription) }
        return found
    }

    /// 当前系统是否支持新首页（底部 Dock）：与 App 侧 `HomeDockSettings.systemSupportsNewUI` 一致。
    private var systemSupportsHomeDock: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// 显式保留截图：断言失败时 tearDown 也会补一张，这里确保缺失现场一定留档。
    @MainActor
    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
