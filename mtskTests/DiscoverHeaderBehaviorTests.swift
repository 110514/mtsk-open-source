import XCTest
@testable import mtsk

final class DiscoverHeaderBehaviorTests: XCTestCase {
    func testHeaderSearchButtonAvoidsDuplicatingDockSearchAndBackfillsWhenDisabled() {
        XCTAssertFalse(
            DiscoverHeaderPolicy.showsSearchButton(isDockMode: true, dockHasSearch: true),
            "底栏已开启搜索时，发现页顶栏不再重复展示搜索按钮"
        )
        XCTAssertTrue(
            DiscoverHeaderPolicy.showsSearchButton(isDockMode: true, dockHasSearch: false),
            "用户关闭底栏搜索时，发现页顶栏应自动补位搜索按钮"
        )
        XCTAssertTrue(
            DiscoverHeaderPolicy.showsSearchButton(isDockMode: false, dockHasSearch: true),
            "关闭底部悬浮栏后，发现页独立顶栏必须常驻搜索入口"
        )
        XCTAssertTrue(
            DiscoverHeaderPolicy.showsSearchButton(isDockMode: false, dockHasSearch: false),
            "关闭底部悬浮栏且未配置底栏搜索时，发现页顶栏必须展示搜索入口"
        )
    }

    func testNonDockOpaqueTrailingSlideRespectsReduceMotionAndStandaloneMode() {
        XCTAssertTrue(
            DiscoverHeaderPolicy.usesOpaqueTrailingSlide(isStandaloneLegacy: true, reduceMotion: false),
            "无悬浮栏常规状态下应启用不透明右滑推入以消除残影"
        )
        XCTAssertFalse(
            DiscoverHeaderPolicy.usesOpaqueTrailingSlide(isStandaloneLegacy: true, reduceMotion: true),
            "系统开启减弱动态效果时应退化为零重影瞬切"
        )
        XCTAssertFalse(
            DiscoverHeaderPolicy.usesOpaqueTrailingSlide(isStandaloneLegacy: false, reduceMotion: false),
            "原生标签页分支不走独立无悬浮栏推入转场"
        )
        XCTAssertFalse(
            DiscoverHeaderPolicy.usesOpaqueTrailingSlide(isStandaloneLegacy: false, reduceMotion: true)
        )
    }

    func testCompactLoginIconStatusDotMappingCoversAllDisplayStates() {
        XCTAssertNil(SourceLoginStatusLabel.statusDotKind(for: .loggedOut))
        XCTAssertNil(SourceLoginStatusLabel.statusDotKind(for: .checking))
        XCTAssertEqual(SourceLoginStatusLabel.statusDotKind(for: .verified), .connected)
        XCTAssertEqual(SourceLoginStatusLabel.statusDotKind(for: .savedUnverifiable), .connected)
        XCTAssertEqual(SourceLoginStatusLabel.statusDotKind(for: .unverified), .warning)
    }
}
