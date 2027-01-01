//
//  ComicUpscaleColor.swift
//  mtsk
//
//  P5 超分的色彩处理：8 位 RGBA 与三个 0..1 平面之间的互转。模型吃彩色
//  RGB，平面按「R 平面、G 平面、B 平面」依次紧排，与 Core ML 输入的通道优先
//  布局一致；alpha 视为不透明。纯数组运算，便于用合成数据做单测。
//

import Foundation

enum ComicUpscaleColor {
    /// 模型三通道；平面缓冲按 R、G、B 各一整块紧排。
    static let channelCount = 3

    /// 8 位 RGBA（R、G、B、A 顺序）拆成三个平面。
    static func planarRGB(rgba: [UInt8]) -> [Float]? {
        guard !rgba.isEmpty, rgba.count % 4 == 0 else { return nil }
        let pixels = rgba.count / 4
        var planes = [Float](repeating: 0, count: pixels * channelCount)
        for index in 0..<pixels {
            let source = index * 4
            for channel in 0..<channelCount {
                planes[channel * pixels + index] = Float(rgba[source + channel]) / 255
            }
        }
        return planes
    }

    /// 三个平面合回 8 位 RGBA；alpha 固定 255。像素数由平面总长推出。
    static func interleavedRGBA(planes: [Float]) -> [UInt8]? {
        guard !planes.isEmpty, planes.count % channelCount == 0 else { return nil }
        let pixels = planes.count / channelCount
        var rgba = [UInt8](repeating: 255, count: pixels * 4)
        for index in 0..<pixels {
            let destination = index * 4
            for channel in 0..<channelCount {
                rgba[destination + channel] = byte(planes[channel * pixels + index])
            }
        }
        return rgba
    }

    private static func byte(_ value: Float) -> UInt8 {
        UInt8(min(max(value.isFinite ? value : 0, 0), 1) * 255 + 0.5)
    }
}
