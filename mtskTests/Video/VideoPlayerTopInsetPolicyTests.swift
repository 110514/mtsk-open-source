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

    @Test func portraitFullscreenKeepsTopInset() {
        #expect(VideoFullscreenPolicy.topSafeInset(mode: .portraitFullscreen, reported: 0, rememberedPortrait: 59) == 59)
    }
}
