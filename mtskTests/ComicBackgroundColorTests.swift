import UIKit
import XCTest
@testable import mtsk

/// 漫画背景：选项、颜色、系统风格覆盖与持久化。
final class ComicBackgroundColorTests: XCTestCase {
    func testOptionsTitlesAndRawValues() {
        XCTAssertEqual(ComicBackgroundColor.allCases, [.system, .white, .offWhite, .black])
        XCTAssertEqual(
            ComicBackgroundColor.allCases.map(\.title),
            ["跟随系统", "纯白", "灰白", "黑色"]
        )
        XCTAssertEqual(
            ComicBackgroundColor.allCases.map(\.rawValue),
            ["system", "white", "offWhite", "black"]
        )
        XCTAssertEqual(ComicBackgroundColor.fromStoredValue(nil), .system)
        XCTAssertEqual(ComicBackgroundColor.fromStoredValue("black"), .black)
        XCTAssertEqual(ComicBackgroundColor.fromStoredValue("invalid"), .system)
    }

    func testFixedColorsAndInterfaceStyles() {
        XCTAssertEqual(whiteLevel(of: ComicBackgroundColor.white.color), 1, accuracy: 0.001)
        XCTAssertEqual(whiteLevel(of: ComicBackgroundColor.offWhite.color), 0.95, accuracy: 0.001)
        XCTAssertEqual(whiteLevel(of: ComicBackgroundColor.black.color), 0, accuracy: 0.001)

        XCTAssertEqual(ComicBackgroundColor.system.interfaceStyle, .unspecified)
        XCTAssertEqual(ComicBackgroundColor.white.interfaceStyle, .light)
        XCTAssertEqual(ComicBackgroundColor.offWhite.interfaceStyle, .light)
        XCTAssertEqual(ComicBackgroundColor.black.interfaceStyle, .dark)

        // 跟随系统按真实设备明暗解析，不受阅读器外框强制明暗影响。
        XCTAssertEqual(ComicBackgroundColor.system.resolvedInterfaceStyle(systemIsDark: false), .light)
        XCTAssertEqual(ComicBackgroundColor.system.resolvedInterfaceStyle(systemIsDark: true), .dark)
        XCTAssertEqual(whiteLevel(of: ComicBackgroundColor.system.resolvedColor(systemIsDark: false)), 1, accuracy: 0.001)
        XCTAssertEqual(whiteLevel(of: ComicBackgroundColor.system.resolvedColor(systemIsDark: true)), 0, accuracy: 0.001)
        XCTAssertEqual(ComicBackgroundColor.black.resolvedInterfaceStyle(systemIsDark: false), .dark)
        XCTAssertEqual(whiteLevel(of: ComicBackgroundColor.white.resolvedColor(systemIsDark: true)), 1, accuracy: 0.001)
        // 手动选择的背景与系统明暗解耦，不会被设备夜间模式改写。
        for isDark in [false, true] {
            XCTAssertEqual(whiteLevel(of: ComicBackgroundColor.white.resolvedColor(systemIsDark: isDark)), 1, accuracy: 0.001)
            XCTAssertEqual(whiteLevel(of: ComicBackgroundColor.offWhite.resolvedColor(systemIsDark: isDark)), 0.95, accuracy: 0.001)
            XCTAssertEqual(whiteLevel(of: ComicBackgroundColor.black.resolvedColor(systemIsDark: isDark)), 0, accuracy: 0.001)
        }
        XCTAssertNotEqual(
            ComicBackgroundColor.system.secondaryTextColor(systemIsDark: false),
            ComicBackgroundColor.system.secondaryTextColor(systemIsDark: true)
        )
    }

    @MainActor
    func testComicBackgroundPersistsInComicSettings() {
        let suiteName = "ComicBackgroundColorTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Unable to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = ComicReaderSettings(defaults: defaults)
        XCTAssertEqual(settings.comicBackground, .system)

        settings.comicBackground = .offWhite
        XCTAssertEqual(defaults.string(forKey: ComicReaderSettings.Key.comicBackground), "offWhite")

        let restored = ComicReaderSettings(defaults: defaults)
        XCTAssertEqual(restored.comicBackground, .offWhite)

        defaults.set("invalid", forKey: ComicReaderSettings.Key.comicBackground)
        let fallback = ComicReaderSettings(defaults: defaults)
        XCTAssertEqual(fallback.comicBackground, .system)
        XCTAssertEqual(defaults.string(forKey: ComicReaderSettings.Key.comicBackground), "system")
    }

    private func whiteLevel(of color: UIColor) -> CGFloat {
        var white: CGFloat = -1
        var alpha: CGFloat = -1
        XCTAssertTrue(color.getWhite(&white, alpha: &alpha))
        return white
    }
}
