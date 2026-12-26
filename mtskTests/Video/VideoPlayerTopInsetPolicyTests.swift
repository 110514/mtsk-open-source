import CoreGraphics
import Testing
@testable import mtsk

struct VideoPlayerTopInsetPolicyTests {
    @Test func landscapeFullscreenHasNoTopInset() {
        #expect(VideoFullscreenPolicy.topSafeInset(mode: .landscapeFullscreen, reported: 0, rememberedPortrait: 47) == 0)
    }

    @Test func inlineUsesRememberedInsetWhenRotationReportsZero() {
        #expect(VideoFullscreenPolicy.topSafeInset(mode: .inlinePortrait, reported: 0, rememberedPortrait: 47) == 47)
    }

    @Test func inlineUsesReportedInsetWhenLarger() {
        #expect(VideoFullscreenPolicy.topSafeInset(mode: .inlinePortrait, reported: 59, rememberedPortrait: 47) == 59)
    }

    @Test func contentHeightSubtractsTopInsetOnlyOnce() {
        // 正常竖屏上报 47 与旋转返回上报 0（用记住的 47）两种情况，内容高一致、底部边界不变。
        let normal = VideoFullscreenPolicy.topSafeInset(mode: .inlinePortrait, reported: 47, rememberedPortrait: 47)
        let rotated = VideoFullscreenPolicy.topSafeInset(mode: .inlinePortrait, reported: 0, rememberedPortrait: 47)
        #expect(VideoFullscreenPolicy.contentHeight(containerHeight: 800, topInset: normal) == 753)
        #expect(VideoFullscreenPolicy.contentHeight(containerHeight: 800, topInset: rotated) == 753)
        #expect(VideoFullscreenPolicy.contentHeight(containerHeight: 800, topInset: 0) == 800)
    }

    @Test func rememberedInsetKeepsCurrentWhenWindowReportsZero() {
        // 旋转过渡 / 窗口尚未挂载时窗口上报 0：保留旧值兜底，返回按钮不压状态栏。
        #expect(VideoFullscreenPolicy.rememberedPortraitInset(current: 47, reported: 0) == 47)
    }

    @Test func rememberedInsetAdoptsWindowValueAndAllowsFallback() {
        // 非 0 直接采用：被隐形导航栏撑大的旧值能回落，换到更小安全区的环境不再沿用历史最大值。
        #expect(VideoFullscreenPolicy.rememberedPortraitInset(current: 107, reported: 47) == 47)
        #expect(VideoFullscreenPolicy.rememberedPortraitInset(current: 47, reported: 59) == 59)
    }

    @Test func topInsetStaysAtWindowInsetAfterNavigationBarCompensation() {
        // 页面安全区被隐形导航栏撑到 107 时，只按窗口安全区 47 留白，竖屏顶部不再多出空白。
        let windowTop: CGFloat = 47
        let remembered = VideoFullscreenPolicy.rememberedPortraitInset(current: 107, reported: windowTop)
        #expect(VideoFullscreenPolicy.topSafeInset(mode: .inlinePortrait, reported: windowTop, rememberedPortrait: remembered) == 47)
        #expect(VideoFullscreenPolicy.contentHeight(containerHeight: 810, topInset: 47) == 763)
    }

    @Test func portraitFullscreenKeepsTopInset() {
        #expect(VideoFullscreenPolicy.topSafeInset(mode: .portraitFullscreen, reported: 0, rememberedPortrait: 59) == 59)
    }
}
