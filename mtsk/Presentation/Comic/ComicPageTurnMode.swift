//
//  ComicPageTurnMode.swift
//  mtsk
//
//  翻页方式：滚动／平移／卡片（持久化键 `cr_pageType`）。
//  平移与卡片的左右方向由独立开关「反转翻页方向」控制；
//  卡片复用横向分页手势：上层页跟随手指，底页以 30% 位移跟随，
//  从底页阴影恢复亮度；回翻时底页随覆盖逐渐变暗。
//

import Foundation

/// 阅读偏好层：翻页方式与方向只影响渲染。
/// 落盘进度仍只用 `ComicReadingMode`（`comic_reading_progress.mode`），
/// 不把朝向写进进度模型，避免旧进度无法解析。
enum ComicPageTurnMode: String, CaseIterable, Sendable {
    case scroll
    /// 普通整页平移；原始值沿用 `ltrNoGap`，保持已有偏好与旧备份可读。
    case paged = "ltrNoGap"
    case card

    var title: String {
        switch self {
        case .scroll: return "滚动"
        case .paged: return "平移"
        case .card: return "卡片"
        }
    }

    /// 单页/滚动的持久化语义。
    var readingMode: ComicReadingMode {
        self == .scroll ? .scroll : .page
    }

    var isScroll: Bool { self == .scroll }

    /// 卡片翻页：层叠位移、连续圆角和底页阴影。
    var isCard: Bool { self == .card }

    /// 上下滚动的滚动方向没有“下一页从哪侧进入”的语义，不响应反转开关。
    var supportsDirectionReversal: Bool { self != .scroll }
}

/// 已保存的翻页偏好：旧版普通、日漫及有间隔值归一为合并后的模式与方向。
struct ComicPageTurnPreference: Equatable, Sendable {
    /// 旧版 `cr_pageType` 的四种取值：同时表达方向与有无间隔，恢复旧备份 / v1 配置时需要联动推导方向。
    static let legacyStoredValues: Set<String> = ["ltrNoGap", "ltrGap", "rtlNoGap", "rtlGap"]

    let mode: ComicPageTurnMode
    let reversesDirection: Bool

    init(storedMode rawValue: String?, storedReversed: Bool?) {
        switch rawValue {
        case "ltrNoGap", "ltrGap":
            mode = .paged
            reversesDirection = storedReversed ?? false
        case "rtlNoGap", "rtlGap":
            mode = .paged
            reversesDirection = true
        case "card":
            mode = .card
            reversesDirection = storedReversed ?? false
        default:
            mode = .scroll
            reversesDirection = storedReversed ?? false
        }
    }
}
