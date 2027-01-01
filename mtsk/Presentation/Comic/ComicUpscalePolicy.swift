//
//  ComicUpscalePolicy.swift
//  mtsk
//
//  超分的开关与判定：档位决定「哪些页值得增强」，模型规格决定分块重叠与缓存指纹；
//  模型本身是 4× 三通道增强，画布按 2× 落。
//  纯函数，供分页引擎、滚动引擎和单测共用。
//

import CoreGraphics
import Foundation

/// 超分开关与档位；默认关闭，独立于翻页方式。档位本身在 Core 的 `ComicUpscaleTier`。
enum ComicUpscaleMode: String, CaseIterable, Identifiable {
    case off
    case fast
    case fine

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "关闭"
        case .fast: return "快速"
        case .fine: return "精细"
        }
    }

    /// 关闭时没有档位；引擎只看 `tier`，不必再比较具体取值。
    var tier: ComicUpscaleTier? {
        switch self {
        case .off: return nil
        case .fast: return .fast
        case .fine: return .fine
        }
    }

    /// 面板里的一行说明：讲清这一档什么时候真的会增强，别让人以为打开就一定变清晰。
    var explanation: String {
        switch self {
        case .off: return "显示原图，不占用额外算力。"
        case .fast: return "源图明显不够清晰时才用 Core ML 补细节；接近原生尺寸、长条和超面积页保持原样。"
        case .fine: return "只要会被放大就补细节，长条页也整页增强，分块重叠加倍以减少接缝。耗时与耗电更高。"
        }
    }
}

enum ComicUpscalePolicy {
    /// 整页增强的源像素上限，两档共用：增强画布是源的 4 倍像素，再高会挤占可见位图预算。
    static let maximumSourcePixels = 8_000_000
    /// 缓存指纹里的模型段落：换模型或换 tile 参数时必须让旧结果失效。
    /// 按规格的稳定 id 拼，目录里只换资源名不会漏改这里。
    static func modelVersion(for model: ComicUpscaleModelSpec) -> String {
        "upscale-\(model.id)-tile\(model.tileSize)"
    }

    /// source 是方向修正后的源像素尺寸，demand 是这次显示请求的像素档。
    static func shouldEnhance(source: CGSize, demand: CGFloat, isNativeUnavailable: Bool,
                              tier: ComicUpscaleTier = .fast) -> Bool {
        guard !isNativeUnavailable,
              demand.isFinite, demand > 0,
              source.width.isFinite, source.height.isFinite,
              source.width > 0, source.height > 0 else { return false }
        let longest = max(source.width, source.height)
        guard longest < demand * tier.minimumSourceRatio else { return false }
        guard source.height / source.width <= tier.maximumAspectRatio,
              source.width / source.height <= tier.maximumAspectRatio else { return false }
        guard source.width * source.height <= CGFloat(maximumSourcePixels) else { return false }
        return true
    }

    static func cacheKey(pageID: String, width: Int, height: Int,
                         tier: ComicUpscaleTier = .fast,
                         model: ComicUpscaleModelSpec) -> String {
        "\(modelVersion(for: model))|\(tier.cacheTag)|\(pageID)|\(width)x\(height)"
    }
}
