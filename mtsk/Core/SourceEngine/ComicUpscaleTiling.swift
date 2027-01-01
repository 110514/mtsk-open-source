//
//  ComicUpscaleTiling.swift
//  mtsk
//
//  P5 超分的分块规划：把源图切成固定尺寸的整块推理，记录每块的取样范围、
//  补边宽度和回填位置。模型原生 4×，画布只按 2× 落（模型输出的 2×2 块取均值），
//  彩色页的 R、G、B 三个平面一起参与推理。只做整数几何，不依赖 Core ML 或 UIKit，
//  由 ComicUpscaleTests 用合成平面校验覆盖与拼缝。
//

import Foundation

/// 一块固定尺寸推理在源图中的取样范围与回填位置（像素，左上原点）。
struct ComicUpscaleTile: Equatable, Sendable {
    /// 这一块真正负责的源区域；相邻块在源像素上互不重叠。
    let coreX: Int
    let coreY: Int
    let coreWidth: Int
    let coreHeight: Int
    /// 参与推理的源区域（核心加两侧 overlap），已裁到图内。
    let copyX: Int
    let copyY: Int
    let copyWidth: Int
    let copyHeight: Int
    /// 源内容在模型输入中的偏移，即左、上补边宽度。
    let padX: Int
    let padY: Int
}

/// 整页增强的分块计划。同一计划同时服务取样、推理和回填。
struct ComicUpscalePlan: Equatable, Sendable {
    /// 模型的通道数：彩色页三个平面一起推理，不再拆亮度。
    static let channelCount = ComicUpscaleColor.channelCount
    /// 模型原生倍率——realesr-animevideov3 固定输出 4×。
    static let modelScale = 4
    /// 写入画布的倍率：模型 4× 输出按 2×2 均值降到 2×，对上显示需求又不撑爆位图预算。
    static let supportedScale = 2
    /// 超出后回退普通图：按默认参数约 51 MP，大于现有单页解码预算。
    static let maximumTiles = 1024

    let sourceWidth: Int
    let sourceHeight: Int
    let tileSize: Int
    let margin: Int
    let scale: Int
    let tiles: [ComicUpscaleTile]

    var outputWidth: Int { sourceWidth * scale }
    var outputHeight: Int { sourceHeight * scale }
    /// 模型返回的边长（原生倍率）。
    var modelOutputSide: Int { tileSize * ComicUpscalePlan.modelScale }
    /// 模型输出与画布的倍数比：回填时按这个边长取均值。
    var pixelRatio: Int { ComicUpscalePlan.modelScale / scale }
    /// 模型输出中核心区域的起点：每块核心都从补边之后开始。
    var cropOrigin: Int { margin * scale }

    /// 按档位与模型规格生成计划：规格给出 tile 边长与相邻块重叠，档位选重叠档。
    static func plan(sourceWidth: Int, sourceHeight: Int, tier: ComicUpscaleTier,
                     spec: ComicUpscaleModelSpec) -> ComicUpscalePlan? {
        ComicUpscalePlan(sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                         tileSize: spec.tileSize, margin: spec.margin(for: tier),
                         scale: supportedScale)
    }

    init?(sourceWidth: Int, sourceHeight: Int, tileSize: Int, margin: Int, scale: Int) {
        guard sourceWidth > 0, sourceHeight > 0,
              scale > 0, ComicUpscalePlan.modelScale % scale == 0,
              tileSize > margin * 2, margin >= 0 else { return nil }
        let coreSize = tileSize - margin * 2
        let columns = (sourceWidth + coreSize - 1) / coreSize
        let rows = (sourceHeight + coreSize - 1) / coreSize
        guard columns * rows <= ComicUpscalePlan.maximumTiles else { return nil }

        var tiles: [ComicUpscaleTile] = []
        tiles.reserveCapacity(columns * rows)
        var y = 0
        while y < sourceHeight {
            let coreHeight = min(coreSize, sourceHeight - y)
            var x = 0
            while x < sourceWidth {
                let coreWidth = min(coreSize, sourceWidth - x)
                // 模型输入第 0 列对应源图 x - margin；越界部分补零。
                let wantedX = x - margin
                let wantedY = y - margin
                let copyX = max(0, wantedX)
                let copyY = max(0, wantedY)
                let copyMaxX = min(sourceWidth, wantedX + tileSize)
                let copyMaxY = min(sourceHeight, wantedY + tileSize)
                tiles.append(ComicUpscaleTile(
                    coreX: x, coreY: y, coreWidth: coreWidth, coreHeight: coreHeight,
                    copyX: copyX, copyY: copyY,
                    copyWidth: max(0, copyMaxX - copyX),
                    copyHeight: max(0, copyMaxY - copyY),
                    padX: copyX - wantedX, padY: copyY - wantedY
                ))
                x += coreWidth
            }
            y += coreHeight
        }

        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.tileSize = tileSize
        self.margin = margin
        self.scale = scale
        self.tiles = tiles
    }

    /// 把源图三个平面按补边规则拷进模型输入；未覆盖的格子应预先清零。
    func fillTileInput(_ tile: ComicUpscaleTile, planes: [Float], into input: inout [Float]) -> Bool {
        let sourcePlane = sourceWidth * sourceHeight
        let inputPlane = tileSize * tileSize
        guard planes.count == sourcePlane * ComicUpscalePlan.channelCount,
              input.count == inputPlane * ComicUpscalePlan.channelCount,
              tile.padX >= 0, tile.padY >= 0,
              tile.padX + tile.copyWidth <= tileSize,
              tile.padY + tile.copyHeight <= tileSize,
              tile.copyX + tile.copyWidth <= sourceWidth,
              tile.copyY + tile.copyHeight <= sourceHeight else { return false }
        for channel in 0..<ComicUpscalePlan.channelCount {
            let sourceBase = channel * sourcePlane
            let inputBase = channel * inputPlane
            for row in 0..<tile.copyHeight {
                let source = sourceBase + (tile.copyY + row) * sourceWidth + tile.copyX
                let destination = inputBase + (tile.padY + row) * tileSize + tile.padX
                for column in 0..<tile.copyWidth {
                    input[destination + column] = planes[source + column]
                }
            }
        }
        return true
    }

    /// 从一块模型输出中裁出核心区域，按 pixelRatio×pixelRatio 取均值降到画布倍率，
    /// 写到画布的对应位置。
    func place(_ tile: ComicUpscaleTile, modelOutput: [Float], into canvas: inout [Float]) -> Bool {
        let side = modelOutputSide
        let ratio = pixelRatio
        let tilePlane = side * side
        let canvasPlane = outputWidth * outputHeight
        guard ratio > 0,
              modelOutput.count == tilePlane * ComicUpscalePlan.channelCount,
              canvas.count == canvasPlane * ComicUpscalePlan.channelCount,
              (cropOrigin + tile.coreWidth * scale) * ratio <= side,
              (cropOrigin + tile.coreHeight * scale) * ratio <= side else { return false }
        let block = Float(ratio * ratio)
        for row in 0..<tile.coreHeight * scale {
            let modelRow = (cropOrigin + row) * ratio
            let destination = (tile.coreY * scale + row) * outputWidth + tile.coreX * scale
            for column in 0..<tile.coreWidth * scale {
                let modelColumn = (cropOrigin + column) * ratio
                for channel in 0..<ComicUpscalePlan.channelCount {
                    let base = channel * tilePlane + modelRow * side + modelColumn
                    var sum: Float = 0
                    for dy in 0..<ratio {
                        for dx in 0..<ratio {
                            sum += modelOutput[base + dy * side + dx]
                        }
                    }
                    canvas[channel * canvasPlane + destination + column] = sum / block
                }
            }
        }
        return true
    }
}
