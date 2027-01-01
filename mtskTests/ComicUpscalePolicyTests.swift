import Foundation
import Testing
@testable import mtsk

@Suite("Comic upscale policy")
struct ComicUpscalePolicyTests {
    /// 目录当前为空，缓存键测试自备两条规格：id 与 tile 都不同，键必须能分开。
    private static let spec = ComicUpscaleModelSpec(id: "test", title: "测试", summary: "",
                                                    resourceName: "TestModel",
                                                    tileSize: 256, fastMargin: 8, fineMargin: 16)
    private static let otherSpec = ComicUpscaleModelSpec(id: "other", title: "另一条", summary: "",
                                                         resourceName: "OtherModel",
                                                         tileSize: 512, fastMargin: 24, fineMargin: 32)

    @Test func lowResolutionSourceIsEnhanced() {
        // 720 / 1284 ≈ 0.56，低于 0.85。
        #expect(ComicUpscalePolicy.shouldEnhance(source: CGSize(width: 720, height: 1080), demand: 1284,
                                                 isNativeUnavailable: false))
    }

    @Test func sharpEnoughSourceIsLeftAlone() {
        // 长边 1600 已经超过显示需求 1284，竖版与横版都保持原样。
        #expect(!ComicUpscalePolicy.shouldEnhance(source: CGSize(width: 1092, height: 1600), demand: 1284,
                                                  isNativeUnavailable: false))
        #expect(!ComicUpscalePolicy.shouldEnhance(source: CGSize(width: 1600, height: 1092), demand: 1284,
                                                  isNativeUnavailable: false))
    }

    /// 门槛判的是长边：1284 × 0.85 ≈ 1091.4，1080 在它之下要增强，1100 到它之上就保持原样。
    @Test func fastTierThresholdIsMeasuredOnTheLongestSide() {
        #expect(ComicUpscalePolicy.shouldEnhance(source: CGSize(width: 1000, height: 1080), demand: 1284,
                                                 isNativeUnavailable: false))
        #expect(!ComicUpscalePolicy.shouldEnhance(source: CGSize(width: 1000, height: 1100), demand: 1284,
                                                  isNativeUnavailable: false))
    }

    @Test func nativeUnavailablePagesAreSkipped() {
        #expect(!ComicUpscalePolicy.shouldEnhance(source: CGSize(width: 300, height: 400), demand: 1284,
                                                  isNativeUnavailable: true))
    }

    @Test func longStripsAreSkipped() {
        #expect(!ComicUpscalePolicy.shouldEnhance(source: CGSize(width: 400, height: 1200), demand: 2000,
                                                  isNativeUnavailable: false))
    }

    @Test func oversizedPagesAreSkipped() {
        // 4000×4000 是 16 MP，超过 8 MP 上限；其余条件都满足。
        #expect(!ComicUpscalePolicy.shouldEnhance(source: CGSize(width: 4000, height: 4000), demand: 8000,
                                                  isNativeUnavailable: false))
        #expect(ComicUpscalePolicy.shouldEnhance(source: CGSize(width: 2000, height: 3000), demand: 5000,
                                                 isNativeUnavailable: false))
    }

    @Test func invalidInputsAreSkipped() {
        #expect(!ComicUpscalePolicy.shouldEnhance(source: .zero, demand: 1284, isNativeUnavailable: false))
        #expect(!ComicUpscalePolicy.shouldEnhance(source: CGSize(width: 720, height: 1080), demand: 0,
                                                  isNativeUnavailable: false))
        #expect(!ComicUpscalePolicy.shouldEnhance(source: CGSize(width: CGFloat.infinity, height: 10), demand: 1284,
                                                  isNativeUnavailable: false))
    }

    @Test func fineTierCoversPagesTheFastTierSkips() {
        // 源长边是显示需求的 92%：快速档按 85% 门槛跳过，精细档按 100% 门槛增强。
        let slightlySoft = CGSize(width: 1000, height: 1200)
        #expect(!ComicUpscalePolicy.shouldEnhance(source: slightlySoft, demand: 1300,
                                                  isNativeUnavailable: false, tier: .fast))
        #expect(ComicUpscalePolicy.shouldEnhance(source: slightlySoft, demand: 1300,
                                                 isNativeUnavailable: false, tier: .fine))
    }

    @Test func fineTierTakesLongStripsButKeepsSharedBudget() {
        // 3.9:1 的长条：快速档按 2.5 的比例上限跳过，精细档放到 4 倍仍整页增强。
        let strip = CGSize(width: 400, height: 1560)
        #expect(!ComicUpscalePolicy.shouldEnhance(source: strip, demand: 2000,
                                                  isNativeUnavailable: false, tier: .fast))
        #expect(ComicUpscalePolicy.shouldEnhance(source: strip, demand: 2000,
                                                 isNativeUnavailable: false, tier: .fine))
        // 像素上限两档共用：12 MP 的源图在精细档也回退普通图。
        #expect(!ComicUpscalePolicy.shouldEnhance(source: CGSize(width: 3000, height: 4000), demand: 9000,
                                                  isNativeUnavailable: false, tier: .fine))
    }

    @Test func cacheKeySeparatesTiers() {
        let fast = ComicUpscalePolicy.cacheKey(pageID: "p12", width: 720, height: 1080,
                                              tier: .fast, model: Self.spec)
        let fine = ComicUpscalePolicy.cacheKey(pageID: "p12", width: 720, height: 1080,
                                               tier: .fine, model: Self.spec)
        #expect(fast != fine)
        #expect(fine.contains("fine"))
    }

    @Test func cacheKeySeparatesModels() {
        let first = ComicUpscalePolicy.cacheKey(pageID: "p12", width: 720, height: 1080,
                                                tier: .fast, model: Self.spec)
        let second = ComicUpscalePolicy.cacheKey(pageID: "p12", width: 720, height: 1080,
                                                 tier: .fast, model: Self.otherSpec)
        #expect(first != second)
        #expect(first.contains(Self.spec.id))
        #expect(second.contains(Self.otherSpec.id))
        // 换了模型但页与尺寸相同，缓存不得互串。
        #expect(first.hasPrefix(ComicUpscalePolicy.modelVersion(for: Self.spec)))
    }

    @Test func cacheKeyCarriesModelVersionAndPixelSize() {
        let key = ComicUpscalePolicy.cacheKey(pageID: "p12", width: 720, height: 1080, model: Self.spec)
        #expect(key.contains(ComicUpscalePolicy.modelVersion(for: Self.spec)))
        #expect(key.contains("p12"))
        #expect(key.contains("720x1080"))
        #expect(key != ComicUpscalePolicy.cacheKey(pageID: "p12", width: 721, height: 1080,
                                                  model: Self.spec))
        #expect(key != ComicUpscalePolicy.cacheKey(pageID: "p13", width: 720, height: 1080,
                                                  model: Self.spec))
    }
}
