//
//  ComicUpscaleTier.swift
//  mtsk
//
//  超分档位：同一个三通道模型，档位决定判定门槛与长条页放行范围。
//  分块重叠随模型深度不同，改由 ComicUpscaleModelSpec.margin(for:) 提供。
//  放在 Core 是因为分块计划（ComicUpscalePlan）与判定（ComicUpscalePolicy）都按档位取值，
//  而 Core 不引用 Presentation；面向用户的标题与说明留在 ComicUpscaleMode。
//

import CoreGraphics

/// 超分档位。接入更重的模型时补一条 ComicUpscaleModelSpec 即可，
/// 判定、调度与缓存指纹都按档位与规格走，调用方不必再改。
enum ComicUpscaleTier: String, Sendable {
    /// 只补明显不足的页。
    case fast
    /// 所有会被放大的页都补，长条页也整页增强，接缝重叠加倍。
    case fine

    /// 源长边低于这次显示需求的这个比例才增强。
    var minimumSourceRatio: CGFloat {
        switch self {
        case .fast: return 0.85
        case .fine: return 1
        }
    }

    /// 整页增强允许的长宽比上限；精细放开长条页。
    var maximumAspectRatio: CGFloat {
        switch self {
        case .fast: return 2.5
        case .fine: return 4
        }
    }

    /// 缓存键里的档位段：换档不会命中上一档的结果。
    var cacheTag: String { rawValue }
}
