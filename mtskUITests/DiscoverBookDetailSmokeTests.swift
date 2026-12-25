import XCTest

/// 发现页点书 → 详情页 的崩溃复现测试。
/// 背景：iOS 16 真机上从发现页/搜索页点书进详情页会闪退。此测试在 iOS 模拟器上
/// 走同一条导航链路：App 一旦崩溃，XCUITest 会直接失败并在日志里留下崩溃堆栈。
final class DiscoverBookDetailSmokeTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing", "-ui.homeDock.mode.v2", "2", "-ui-test-reading-fixture", "-ui-test-collection-fixture",
                               "-app.skin", "refined", "-app.theme", "builtin.refined",
                               "-discover.displayMode", "curated"]
        app.launchEnvironment["MTSK_UI_TEST_DATABASE"] = "mtsk-reading-flow-\(UUID().uuidString).sqlite"
        app.launchInSimplifiedChinese()
    }

    override func tearDownWithError() throws {
        if testRun?.failureCount ?? 0 > 0 {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "Book detail crash reproduction"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        app.terminate()
    }

    @MainActor
    func testDiscoverTapBookOpensDetailWithoutCrash() throws {
        let rootModePicker = app.descendants(matching: .any)["home.mode.picker"].firstMatch
        XCTAssertTrue(rootModePicker.waitForExistence(timeout: 10), "首页未加载")
        let discoverButton = rootModePicker.buttons["发现"]
        XCTAssertTrue(discoverButton.waitForExistence(timeout: 5), "首页模式切换里没有发现按钮")
        discoverButton.tap()

        let sourceButton = app.buttons["discover.source.c15-reading-flow"]
        XCTAssertTrue(sourceButton.waitForExistence(timeout: 10), "发现页 fixture 书源未加载")

        let hero = app.descendants(matching: .any)["dengxia.discover.hero.0"].firstMatch
        XCTAssertTrue(hero.waitForExistence(timeout: 10), "发现页没有可点击的书")
        hero.tap()

        let appeared = Self.waitForAnyDetailElement(in: app, timeout: 15)
        XCTAssertEqual(
            app.state, .runningForeground,
            "点击书籍后 App 已不在前台：疑似闪退（详见崩溃日志附件）"
        )
        XCTAssertTrue(appeared, "详情页元素未出现：push 失败或崩溃")

        // 二次进入：闪退有时在第二次 push 时才触发，返回后重进一次。
        let back = app.descendants(matching: .any)["detail.back.button"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(hero.waitForExistence(timeout: 10), "返回发现页失败")
        hero.tap()
        XCTAssertTrue(Self.waitForAnyDetailElement(in: app, timeout: 15), "第二次进入详情页失败")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// 详情页标识随外观主题不同而不同，任一出现即视为进入成功。
    private static func waitForAnyDetailElement(in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let identifiers = [
            "detail.yelan.title",
            "detail.startReading.button",
            "detail.catalog.button",
            "detail.back.button",
            "detail.switchSource.button",
        ]
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            for id in identifiers where app.descendants(matching: .any)[id].firstMatch.exists {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        return false
    }
}

final class DiscoverThemeDefaultsSmokeTests: XCTestCase {
    private var app: XCUIApplication!

    override func tearDownWithError() throws {
        if testRun?.failureCount ?? 0 > 0, let app {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "Discover theme defaults failure"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        app?.terminate()
    }

    @MainActor
    func testRefinedFollowThemeDefaultsToListWithoutModePicker() throws {
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing", "-ui.homeDock.mode.v2", "2", "-ui-test-reading-fixture", "-ui-test-collection-fixture",
                               "-app.skin", "refined", "-app.theme", "builtin.refined"]
        app.launchEnvironment["MTSK_UI_TEST_DATABASE"] = "mtsk-refined-defaults-\(UUID().uuidString).sqlite"
        app.launchInSimplifiedChinese()

        let rootModePicker = app.descendants(matching: .any)["home.mode.picker"].firstMatch
        XCTAssertTrue(rootModePicker.waitForExistence(timeout: 10), "首页未加载")
        rootModePicker.buttons["发现"].tap()

        XCTAssertTrue(app.buttons["discover.source.c15-reading-flow"].waitForExistence(timeout: 10), "发现页书源未加载")
        XCTAssertFalse(app.segmentedControls["discover.mode"].exists, "首屏不应出现列表/精选分段器")
        XCTAssertFalse(app.descendants(matching: .any)["dengxia.discover.hero.0"].firstMatch.exists, "纸墨跟随主题默认应为列表模式")
    }

    @MainActor
    func testDengxiaFollowThemeDefaultsToCuratedWithDiscoverHeader() throws {
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing", "-ui.homeDock.mode.v2", "2", "-ui-test-reading-fixture", "-ui-test-collection-fixture",
                               "-premium.entryVisible", "NO",
                               "-app.skin", "refined", "-app.theme", "builtin.dengxia"]
        app.launchEnvironment["MTSK_UI_TEST_DATABASE"] = "mtsk-dengxia-defaults-\(UUID().uuidString).sqlite"
        app.launchInSimplifiedChinese()

        let rootModePicker = app.descendants(matching: .any)["home.mode.picker"].firstMatch
        XCTAssertTrue(rootModePicker.waitForExistence(timeout: 10), "首页未加载")
        XCTAssertTrue(app.buttons["root.siteManager.button"].waitForExistence(timeout: 5), "灯下书架页应显示导入按钮")
        rootModePicker.buttons["发现"].tap()

        let backButton = app.buttons["root.discover.back.button"]
        XCTAssertTrue(backButton.waitForExistence(timeout: 5), "灯下发现页应显示返回书架按钮")
        XCTAssertFalse(rootModePicker.exists, "灯下发现页应切换为发现顶栏，不保留首页分段切换")
        XCTAssertFalse(app.segmentedControls["discover.mode"].exists, "首屏不应出现列表/精选分段器")
        let sourceButton = app.buttons["discover.source.c15-reading-flow"].firstMatch
        XCTAssertTrue(sourceButton.waitForExistence(timeout: 10), "灯下发现页应显示书源入口")
        let hero = app.descendants(matching: .any)["dengxia.discover.hero.0"].firstMatch
        XCTAssertTrue(hero.waitForExistence(timeout: 10), "灯下跟随主题默认应进入精选模式")

        backButton.tap()
        XCTAssertTrue(rootModePicker.waitForExistence(timeout: 5), "点击返回后应恢复灯下书架顶栏")
    }

    @MainActor
    func testDengxiaDiscoverHeaderRendersSourceSwitchAndLoginButton() throws {
        app = XCUIApplication()
        continueAfterFailure = false
        app.launchArguments = ["-ui-testing", "-ui.homeDock.mode.v2", "2", "-ui-test-reading-fixture", "-ui-test-discover-login-fixture",
                               "-discover.preferredSourceAlias", "c15-reading-flow",
                               "-premium.entryVisible", "NO",
                               "-app.skin", "refined", "-app.theme", "builtin.dengxia"]
        app.launchEnvironment["MTSK_UI_TEST_DATABASE"] = "mtsk-dengxia-discover-header-\(UUID().uuidString).sqlite"
        app.launchInSimplifiedChinese()

        let rootModePicker = app.descendants(matching: .any)["home.mode.picker"].firstMatch
        XCTAssertTrue(rootModePicker.waitForExistence(timeout: 10), "首页未加载")
        rootModePicker.buttons["发现"].tap()

        XCTAssertTrue(app.buttons["root.discover.back.button"].waitForExistence(timeout: 5), "灯下发现页应显示返回书架按钮")
        XCTAssertFalse(rootModePicker.exists, "灯下发现页应切换为发现顶栏，不保留首页分段切换")
        let sourceButton = app.buttons["discover.source.c15-reading-flow"].firstMatch
        XCTAssertTrue(sourceButton.waitForExistence(timeout: 10), "灯下发现页顶栏应显示书源切换入口")
        sourceButton.tap()

        let loginSourceRow = app.staticTexts["发现登录测试书源"].firstMatch
        XCTAssertTrue(loginSourceRow.waitForExistence(timeout: 10), "书源切换列表应包含登录测试书源")
        loginSourceRow.tap()

        XCTAssertTrue(app.buttons["discover.source.c15-reading-flow-login"].firstMatch.waitForExistence(timeout: 10), "切换后顶栏应更新为登录测试书源")
        XCTAssertTrue(app.buttons["root.discover.login.button"].firstMatch.waitForExistence(timeout: 10), "灯下发现页顶栏应显示当前书源登录入口")
    }
}
