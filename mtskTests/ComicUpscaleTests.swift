import Foundation
import Testing
@testable import mtsk

@Suite("Comic upscale tiling and color")
struct ComicUpscaleTests {
    /// 目录当前为空，分块测试自备一条规格：tile 256，快速档重叠 8、精细档 16。
    private static let spec = ComicUpscaleModelSpec(id: "test", title: "测试", summary: "",
                                                    resourceName: "TestModel",
                                                    tileSize: 256, fastMargin: 8, fineMargin: 16)

    private static func fastPlan(_ width: Int, _ height: Int) -> ComicUpscalePlan? {
        ComicUpscalePlan.plan(sourceWidth: width, sourceHeight: height, tier: .fast, spec: spec)
    }

    @Test func planCoversEverySourcePixelExactlyOnce() throws {
        for (width, height) in [(1, 1), (7, 5), (240, 240), (481, 239), (1000, 1)] {
            let plan = try #require(Self.fastPlan(width, height))
            var covered = Set<Int>()
            for tile in plan.tiles {
                #expect(tile.coreWidth > 0 && tile.coreHeight > 0)
                for y in tile.coreY..<(tile.coreY + tile.coreHeight) {
                    for x in tile.coreX..<(tile.coreX + tile.coreWidth) {
                        #expect(covered.insert(y * width + x).inserted)
                    }
                }
            }
            #expect(covered.count == width * height)
            #expect(plan.outputWidth == width * 2)
            #expect(plan.outputHeight == height * 2)
        }
    }

    @Test func interiorTilesCarryOverlapAndEdgesPad() throws {
        let plan = try #require(ComicUpscalePlan(sourceWidth: 700, sourceHeight: 700,
                                                 tileSize: 256, margin: 8, scale: 2))
        let first = try #require(plan.tiles.first)
        #expect(first.copyX == 0 && first.padX == 8)
        #expect(first.copyWidth == 248)
        let second = plan.tiles[1]
        #expect(second.padX == 0)
        #expect(second.copyX == 232)
        #expect(second.copyWidth == 256)
        for tile in plan.tiles {
            #expect(tile.padX + tile.copyWidth <= plan.tileSize)
            #expect(tile.padY + tile.copyHeight <= plan.tileSize)
        }
    }

    @Test func specDrivesTileSizeAndOverlap() throws {
        // 计划只看规格：tile 边长与两档重叠都来自 spec，不另存一份参数。
        let spec = Self.spec
        let fast = try #require(ComicUpscalePlan.plan(sourceWidth: 1200, sourceHeight: 1600,
                                                      tier: .fast, spec: spec))
        let fine = try #require(ComicUpscalePlan.plan(sourceWidth: 1200, sourceHeight: 1600,
                                                     tier: .fine, spec: spec))
        #expect(fast.tileSize == spec.tileSize)
        #expect(fast.margin == spec.fastMargin)
        #expect(fine.margin == spec.fineMargin)
        #expect(fine.margin > fast.margin)
        #expect(fast.margin * 2 < fast.tileSize)
    }

    @Test func specCatalogStaysSelfConsistent() {
        let ids = ComicUpscaleModelSpec.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(ComicUpscaleModelSpec.identifiers == Set(ids))
        for spec in ComicUpscaleModelSpec.all {
            // 画布倍率 2× 要能整除模型原生 4×；规格里改坏任何一处都该在这里暴露。
            #expect(spec.tileSize > 0 && spec.tileSize % 16 == 0)
            #expect(spec.fastMargin >= 0 && spec.fineMargin >= 0)
            #expect(!spec.resourceName.isEmpty)
            #expect(ComicUpscaleModelSpec.spec(id: spec.id) == spec)
        }
    }

    @Test func planRejectsInvalidOrOversizedInput() {
        #expect(Self.fastPlan(0, 10) == nil)
        #expect(ComicUpscalePlan(sourceWidth: 10, sourceHeight: 10, tileSize: 16, margin: 8, scale: 2) == nil)
        #expect(Self.fastPlan(100_000, 100_000) == nil)
        #expect(Self.fastPlan(1, 1) != nil)
        // 画布倍率必须整除模型原生 4×，否则回填时取均值取不出整数块。
        #expect(ComicUpscalePlan(sourceWidth: 10, sourceHeight: 10, tileSize: 32, margin: 8, scale: 3) == nil)
    }

    @Test func fillTileInputZeroPadsBeyondTheImage() throws {
        let plan = try #require(ComicUpscalePlan(sourceWidth: 4, sourceHeight: 4,
                                                 tileSize: 32, margin: 8, scale: 2))
        let tile = try #require(plan.tiles.first)
        let pixelCount = 16
        var planes = [Float](repeating: 0, count: pixelCount * ComicUpscalePlan.channelCount)
        for channel in 0..<ComicUpscalePlan.channelCount {
            for index in 0..<pixelCount {
                planes[channel * pixelCount + index] = Float(index) + Float(channel) * 100
            }
        }
        let inputPlane = plan.tileSize * plan.tileSize
        var input = [Float](repeating: -1, count: inputPlane * ComicUpscalePlan.channelCount)
        for index in input.indices { input[index] = 0 }
        #expect(plan.fillTileInput(tile, planes: planes, into: &input))
        #expect(input[8 * 32 + 8] == 0)
        #expect(input[11 * 32 + 11] == 15)
        #expect(input[0] == 0)
        #expect(input[7 * 32 + 7] == 0)
        // 三个平面各自拷自己的通道，互不串数据。
        #expect(input[inputPlane + 11 * 32 + 11] == 115)
        #expect(input[2 * inputPlane + 8 * 32 + 8] == 200)
    }

    /// 用 4× 最近邻代替模型输出：画布应等于整图 2× 最近邻放大，
    /// 验证裁切、跨通道回填与降采样都对齐。
    @Test func placementAlignsAcrossSeams() throws {
        let width = 500
        let height = 320
        let channels = ComicUpscalePlan.channelCount
        let plan = try #require(Self.fastPlan(width, height))
        var planes = [Float](repeating: 0, count: width * height * channels)
        for y in 0..<height {
            for x in 0..<width {
                for channel in 0..<channels {
                    planes[channel * width * height + y * width + x] =
                        Float((x * 7 + y * 13 + channel * 31) % 97) / 96
                }
            }
        }
        let side = plan.modelOutputSide
        let inputPlane = plan.tileSize * plan.tileSize
        var canvas = [Float](repeating: -1, count: plan.outputWidth * plan.outputHeight * channels)
        var input = [Float](repeating: 0, count: inputPlane * channels)
        var output = [Float](repeating: 0, count: side * side * channels)
        for tile in plan.tiles {
            for index in input.indices { input[index] = 0 }
            #expect(plan.fillTileInput(tile, planes: planes, into: &input))
            for channel in 0..<channels {
                let planeBase = channel * side * side
                for y in 0..<side {
                    for x in 0..<side {
                        output[planeBase + y * side + x] = input[
                            channel * inputPlane
                                + (y / ComicUpscalePlan.modelScale) * plan.tileSize
                                + (x / ComicUpscalePlan.modelScale)
                        ]
                    }
                }
            }
            #expect(plan.place(tile, modelOutput: output, into: &canvas))
        }
        let canvasPlane = plan.outputWidth * plan.outputHeight
        for channel in 0..<channels {
            for y in 0..<plan.outputHeight {
                for x in 0..<plan.outputWidth {
                    #expect(canvas[channel * canvasPlane + y * plan.outputWidth + x]
                            == planes[channel * width * height + (y / 2) * width + (x / 2)])
                }
            }
        }
    }

    @Test func planarRGBRoundTripsBytes() throws {
        var rgba = [UInt8](repeating: 255, count: 64 * 4)
        var seed: UInt32 = 12345
        for index in 0..<64 {
            for channel in 0..<3 {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                rgba[index * 4 + channel] = UInt8(truncatingIfNeeded: seed >> 16)
            }
        }
        let planes = try #require(ComicUpscaleColor.planarRGB(rgba: rgba))
        #expect(planes.count == 64 * 3)
        let round = try #require(ComicUpscaleColor.interleavedRGBA(planes: planes))
        #expect(round.count == rgba.count)
        for index in 0..<64 {
            for channel in 0..<3 {
                #expect(abs(Int(round[index * 4 + channel]) - Int(rgba[index * 4 + channel])) <= 1)
            }
            #expect(round[index * 4 + 3] == 255)
        }
    }

    @Test func planarRGBKeepsChannelsApart() throws {
        // 纯红、半绿两个像素：平面顺序必须是 R、G、B。
        let planes = try #require(ComicUpscaleColor.planarRGB(rgba: [255, 0, 0, 255, 0, 128, 0, 255]))
        #expect(planes.count == 6)
        #expect(abs(planes[0] - 1) < 1e-6)
        #expect(abs(planes[2]) < 1e-6)
        #expect(abs(planes[4]) < 1e-6)
        #expect(abs(planes[1]) < 1e-6)
        #expect(abs(planes[3] - 128.0 / 255) < 1e-6)
        #expect(abs(planes[5]) < 1e-6)
        #expect(ComicUpscaleColor.planarRGB(rgba: [1, 2, 3]) == nil)
        #expect(ComicUpscaleColor.interleavedRGBA(planes: []) == nil)
    }
}
