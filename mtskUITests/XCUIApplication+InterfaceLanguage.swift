import XCTest

extension XCUIApplication {
    // SwiftUI 的原生 Tab 可能只透传本地化标题，限定在系统标签栏内，避免误命中顶栏。
    @MainActor
    func dockItem(_ identifier: String) -> XCUIElement {
        let names = ["home.dock.bookshelf": "书架", "home.dock.discover": "发现",
                     "home.dock.stats": "统计", "home.dock.settings": "设置",
                     "home.dock.search": "搜索", "home.dock.add": "添加书籍"]
        return tabBars.firstMatch.buttons
            .matching(NSPredicate(format: "identifier == %@ OR label == %@", identifier, names[identifier] ?? identifier))
            .firstMatch
    }

    /// UI tests find controls by their Simplified Chinese labels. The app now follows the
    /// system language (en / zh-Hans / zh-Hant), so pin it to zh-Hans regardless of how the
    /// simulator is set up. Arguments a test already passes for these keys win.
    func launchInSimplifiedChinese() {
        if !launchArguments.contains("-AppleLanguages") {
            launchArguments += ["-AppleLanguages", "(zh-Hans)"]
        }
        if !launchArguments.contains("-AppleLocale") {
            launchArguments += ["-AppleLocale", "zh_CN"]
        }
        launch()
    }
}
