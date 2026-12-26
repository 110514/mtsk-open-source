import XCTest

final class AboutContributorUITests: XCTestCase {
    @MainActor
    private func exercise(theme: String, appearance: String, full: Bool = false, largeText: Bool = false) throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("Uses the native Settings tab") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing", "-ui-test-home-dock", "-ui-test-reset-navigation",
                               "-app.skin", theme == "classic" ? "classic" : "refined",
                               "-app.theme", "builtin.\(theme)", "-app.appearance", appearance]
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        }
        app.launchEnvironment["MTSK_UI_TEST_DATABASE"] = "about-\(UUID().uuidString).sqlite"
        app.launchInSimplifiedChinese()
        defer { app.terminate() }

        func capture(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = "\(theme)-\(appearance)-\(name)"
            image.lifetime = .keepAlways
            add(image)
        }
        func item(_ id: String) -> XCUIElement {
            app.descendants(matching: .any)[id].firstMatch
        }
        func tap(_ id: String) {
            let element = item(id)
            XCTAssertTrue(element.waitForExistence(timeout: 8), id)
            element.tap()
        }
        let settings = app.dockItem("home.dock.settings")
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        let about = item("settings.about")
        for _ in 0..<12 {
            if about.exists && about.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(about.isHittable)
        about.tap()
        XCTAssertTrue(item("about.contributors").waitForExistence(timeout: 10))
        XCTAssertTrue(item("about.sourceRepository").exists)
        XCTAssertTrue(item("about.announcement").exists)
        capture("about")
        tap("about.contributors")
        if largeText {
            let daily = item("contributions.days")
            XCTAssertTrue(daily.waitForExistence(timeout: 8))
            for _ in 0..<3 {
                if daily.isHittable { break }
                app.swipeUp()
            }
            XCTAssertTrue(daily.isHittable)
            XCTAssertGreaterThanOrEqual(daily.frame.height, 44)
            XCTAssertGreaterThanOrEqual(daily.frame.minX, app.frame.minX)
            XCTAssertLessThanOrEqual(daily.frame.maxX, app.frame.maxX)
            capture("large-text")
            daily.tap()
            XCTAssertTrue(app.navigationBars["每日提交"].waitForExistence(timeout: 6))
            return
        }
        XCTAssertTrue(item("contributor.110514").waitForExistence(timeout: 6))
        capture("list")
        if full {
            tap("about.sort")
            app.buttons["代码改动"].firstMatch.tap()
            tap("about.info")
            XCTAssertTrue(app.navigationBars["统计说明"].waitForExistence(timeout: 6))
            app.buttons["完成"].firstMatch.tap()
        }
        tap("contributor.110514")
        XCTAssertTrue(item("contributor.profile.110514").waitForExistence(timeout: 6))
        capture("person")
        if full {
            tap("contributions.pulls")
            XCTAssertTrue(app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier MATCHES 'contribution[.]record[.][0-9]{1,16}'")).firstMatch.waitForExistence(timeout: 6))
            app.segmentedControls.buttons["提交"].firstMatch.tap()
            XCTAssertTrue(app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier MATCHES 'contribution[.]record[.][0-9a-f]{40}'")).firstMatch.waitForExistence(timeout: 6))
            for _ in 0..<3 { app.navigationBars.buttons.firstMatch.tap() }
            XCTAssertTrue(item("about.contributors").waitForExistence(timeout: 8))
            tap("about.avatar.entyr233")
            XCTAssertTrue(item("contributor.profile.entyr233").waitForExistence(timeout: 6))
            app.navigationBars.buttons.firstMatch.tap()
            tap("about.announcement")
            XCTAssertTrue(app.buttons["完成"].firstMatch.waitForExistence(timeout: 6))
            app.buttons["完成"].firstMatch.tap()
            for _ in 0..<4 {
                if item("about.resetRuntimeLogs").isHittable { break }
                app.swipeUp()
            }
            tap("about.resetRuntimeLogs")
            XCTAssertTrue(app.alerts.buttons["取消"].waitForExistence(timeout: 6))
            app.alerts.buttons["取消"].tap()
        }
    }

    @MainActor func testPaper() throws { try exercise(theme: "refined", appearance: "day", full: true) }
    @MainActor func testDailyHistoryWithLargeText() throws {
        try exercise(theme: "refined", appearance: "day", largeText: true)
    }
    @MainActor func testClassic() throws { try exercise(theme: "classic", appearance: "day") }
    @MainActor func testDengxia() throws { try exercise(theme: "dengxia", appearance: "night") }
    @MainActor func testYelan() throws { try exercise(theme: "yelan", appearance: "night") }
}
