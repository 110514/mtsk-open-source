import Foundation
import Testing
@testable import mtsk

@Suite("Comic spread layout")
struct ComicSpreadLayoutTests {
    private func index(chapters: [Int], enabled: Bool = true, solo: Set<Int> = []) -> ComicSpreadIndex {
        ComicSpreadIndex(chapters: chapters, solo: { solo.contains($0) }, enabled: enabled)
    }

    @Test func disabledModeKeepsOneSourcePagePerScreen() {
        let layout = index(chapters: [0, 0, 0, 0], enabled: false)
        #expect(layout.groups == [0..<1, 1..<2, 2..<3, 3..<4])
        #expect(layout.screensBySource == [0, 1, 2, 3])
    }

    @Test func pairsStayInsideOneChapter() {
        let layout = index(chapters: [0, 0, 0, 1, 1])
        #expect(layout.groups == [0..<2, 2..<3, 3..<5])
        #expect(layout.screensBySource == [0, 0, 1, 2, 2])
    }

    @Test func soloCoverAndWidePagesBreakThePair() {
        let layout = index(chapters: [0, 0, 0, 0, 0], solo: [0, 2])
        #expect(layout.groups == [0..<1, 1..<2, 2..<3, 3..<5])
        #expect(layout.screensBySource == [0, 1, 2, 3, 3])
    }

    @Test func bothPagesOfAScreenPointAtTheSameScreen() {
        let layout = index(chapters: [0, 0, 0, 0])
        let screen = layout.screensBySource[3]
        #expect(layout.groups[screen] == 2..<4)
        // 锚点可以是同屏第二页：10、11 同屏时停在 11 仍属同一屏。
        #expect(layout.screensBySource[2] == screen)
    }

    @Test func emptyManifestHasNoScreens() {
        let layout = index(chapters: [])
        #expect(layout.groups.isEmpty)
        #expect(layout.screensBySource.isEmpty)
    }

    @Test func spreadModeNeedsLandscapeAndEnoughWidth() {
        let landscapePad = CGSize(width: 1024, height: 768)
        #expect(!ComicSpreadMode.single.usesSpreads(viewport: landscapePad))
        #expect(ComicSpreadMode.dual.usesSpreads(viewport: landscapePad))
        #expect(!ComicSpreadMode.dual.usesSpreads(viewport: CGSize(width: 768, height: 1024)))
        #expect(ComicSpreadMode.auto.usesSpreads(viewport: CGSize(width: 760, height: 500)))
        #expect(!ComicSpreadMode.auto.usesSpreads(viewport: CGSize(width: 759, height: 500)))
        // 竖屏再宽也单页：并排两页后每页反而更小。
        #expect(!ComicSpreadMode.dual.usesSpreads(viewport: CGSize(width: 600, height: 1000)))
    }

    /// 横屏并页不再要求 iPad：iPhone 横屏按窗口宽度进门槛。
    @Test func spreadModeWorksOnPhoneLandscape() {
        let phoneLandscape = CGSize(width: 844, height: 390)
        #expect(ComicSpreadMode.dual.usesSpreads(viewport: phoneLandscape))
        #expect(ComicSpreadMode.auto.usesSpreads(viewport: phoneLandscape))
        // 窄横屏（旧款小屏）仍不到双页门槛，显式选双页才并页。
        let compactLandscape = CGSize(width: 568, height: 320)
        #expect(!ComicSpreadMode.auto.usesSpreads(viewport: compactLandscape))
        #expect(!ComicSpreadMode.dual.usesSpreads(viewport: compactLandscape))
    }

    @Test func aspectFitUsesTheShorterConstraint() throws {
        let fitted = try #require(ComicReadingGeometry.aspectFit(
            CGSize(width: 200, height: 300), in: CGSize(width: 100, height: 50)
        ))
        #expect(abs(fitted.width - 100.0 / 3) < 0.001)
        #expect(abs(fitted.height - 50) < 0.001)
    }

    @Test func decodeDimensionRoundsUpTo64AndCapsTheLongestEdge() throws {
        let rounded = try #require(ComicReadingGeometry.decodeDimension(
            viewport: CGSize(width: 100, height: 50), scale: 2, source: CGSize(width: 200, height: 300)
        ))
        #expect(rounded == 128)
        let capped = try #require(ComicReadingGeometry.decodeDimension(
            viewport: CGSize(width: 2000, height: 2000), scale: 3, source: CGSize(width: 2000, height: 2000)
        ))
        #expect(capped == 4096)
    }

    @Test func longStripKeepsTheDecoderWidthSemantics() throws {
        let dimension = try #require(ComicReadingGeometry.decodeDimension(
            viewport: CGSize(width: 100, height: 50), scale: 2, source: CGSize(width: 100, height: 1000)
        ))
        #expect(dimension == 64)
    }

    @Test func unknownSourceFallsBackToViewportDemand() throws {
        let dimension = try #require(ComicReadingGeometry.decodeDimension(
            viewport: CGSize(width: 320, height: 480), scale: 2, source: nil
        ))
        #expect(dimension == 960)
        #expect(ComicReadingGeometry.decodeDimension(viewport: .zero, scale: 2, source: nil) == nil)
    }

    // MARK: - 双页合成

    /// 双页合成之后两页同高、边缘相接：中缝不再是固定宽度的背景缝，缩放时也不会裂开。
    @Test func spreadPagesShareOneHeightAndMeetAtTheSpine() throws {
        let layout = try #require(ComicSpreadLayout.layout(
            pageSizes: [CGSize(width: 700, height: 1000), CGSize(width: 700, height: 1000)],
            in: CGSize(width: 800, height: 400)
        ))
        let left = layout.pageFrames[0], right = layout.pageFrames[1]
        #expect(abs(left.height - 400) < 0.001)
        #expect(abs(left.height - right.height) < 0.001)
        #expect(abs(left.minY - right.minY) < 0.001)
        #expect(abs(left.maxX - right.minX) < 0.001)
        #expect(abs(layout.groupFrame.width - 560) < 0.001)
        #expect(layout.seam == 0)
    }

    /// 比例不同的两页也共用一个高度：窄的那页只是更窄，不缩矮，接缝因此是一条直线。
    @Test func spreadKeepsUnequalPageWidthsOnACommonHeight() throws {
        let layout = try #require(ComicSpreadLayout.layout(
            pageSizes: [CGSize(width: 700, height: 1000), CGSize(width: 500, height: 1000)],
            in: CGSize(width: 800, height: 400)
        ))
        #expect(abs(layout.pageFrames[0].width - 280) < 0.001)
        #expect(abs(layout.pageFrames[1].width - 200) < 0.001)
        #expect(abs(layout.pageFrames[0].height - layout.pageFrames[1].height) < 0.001)
        #expect(abs(layout.pageFrames[0].maxX - layout.pageFrames[1].minX) < 0.001)
        #expect(abs(layout.groupFrame.midX - 400) < 0.001)
    }

    /// 窗口不够宽时按高度让步：整块始终落在可用区域里。
    @Test func spreadShrinksToFitANarrowBox() throws {
        let box = CGSize(width: 400, height: 400)
        let layout = try #require(ComicSpreadLayout.layout(
            pageSizes: [CGSize(width: 700, height: 1000), CGSize(width: 700, height: 1000)], in: box
        ))
        #expect(abs(layout.groupFrame.width - 400) <= 0.001)
        #expect(layout.groupFrame.height <= box.height + 0.001)
        #expect(layout.groupFrame.minX >= -0.001)
        #expect(layout.groupFrame.maxX <= box.width + 0.001)
    }

    /// 留中缝时两页之间恰好隔那么宽，不再额外叠加背景。
    @Test func spreadSeamKeepsTheRequestedGap() throws {
        let layout = try #require(ComicSpreadLayout.layout(
            pageSizes: [CGSize(width: 700, height: 1000), CGSize(width: 700, height: 1000)],
            in: CGSize(width: 800, height: 400), seam: 12
        ))
        #expect(layout.seam == 12)
        #expect(abs(layout.pageFrames[1].minX - layout.pageFrames[0].maxX - 12) < 0.001)
    }

    /// 小数宽度按设备像素取整：相邻边缘来自同一个数，一起取整后仍然相等，缩放后不露底色。
    @Test func spreadAlignsAdjacentEdgesToDevicePixels() throws {
        let scale: CGFloat = 3
        let layout = try #require(ComicSpreadLayout.layout(
            pageSizes: [CGSize(width: 701, height: 1000), CGSize(width: 699, height: 1000)],
            in: CGSize(width: 800, height: 400), scale: scale
        ))
        let left = layout.pageFrames[0], right = layout.pageFrames[1]
        #expect(abs(right.minX - left.maxX) < 1e-6)
        for frame in layout.pageFrames {
            #expect(abs(frame.minX * scale - (frame.minX * scale).rounded()) < 1e-6)
            #expect(abs(frame.maxX * scale - (frame.maxX * scale).rounded()) < 1e-6)
        }
    }

    /// 尺寸还没拿到（占位、加载失败）时返回 nil，调用方退回等宽半格，不按 0 尺寸合成。
    @Test func spreadNeedsEveryPageSize() {
        let box = CGSize(width: 800, height: 400)
        let page = CGSize(width: 700, height: 1000)
        #expect(ComicSpreadLayout.layout(pageSizes: [], in: box) == nil)
        #expect(ComicSpreadLayout.layout(pageSizes: [page, .zero], in: box) == nil)
        #expect(ComicSpreadLayout.layout(pageSizes: [page], in: .zero) == nil)
    }

    /// 单页退回同一套几何：与 aspectFit 的结果一致。
    @Test func singlePageMatchesAspectFit() throws {
        let box = CGSize(width: 800, height: 400)
        let page = CGSize(width: 700, height: 1000)
        let layout = try #require(ComicSpreadLayout.layout(pageSizes: [page], in: box))
        let fitted = try #require(ComicReadingGeometry.aspectFit(page, in: box))
        #expect(abs(layout.pageFrames[0].width - fitted.width) < 0.001)
        #expect(abs(layout.pageFrames[0].height - fitted.height) < 0.001)
        #expect(abs(layout.groupFrame.midX - box.width / 2) < 0.001)
    }
}
