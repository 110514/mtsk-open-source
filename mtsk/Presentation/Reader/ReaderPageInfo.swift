//
//  ReaderPageInfo.swift
//  mtsk
//
//  页内信息（章节标题 / 章节页进度 / 全书百分比 / 时间 / 电池 / 电量）的唯一可见性契约。
//
//  背景：这套开关此前只接到 SwiftUI 外层的 compactStatusOverlay，UIKit 阅读内核
//  （MTSKReadPageViewController）自己又无条件画了一套标题/时间/电池/页数/百分比，
//  于是分页模式下两套页内信息同时渲染。这里把可见性收敛成一份配置，由 SwiftUI
//  表层一路传到阅读内核，两个渲染层共用同一份真相。
//

import Foundation
import UIKit

/// 页眉字号与字重独立于章首大标题；共享给布局和实际绘制。
public struct ReaderPageHeaderStyle: Equatable, Hashable, Codable, Sendable {
    public static let fontSizeRange: ClosedRange<Double> = 10...24
    public static let fontWeightRange: ClosedRange<Double> = -3...5
    public let fontSize: Double
    public let fontWeight: Double

    public init(fontSize: Double = 12, fontWeight: Double = 0) {
        self.fontSize = fontSize.isFinite ? min(max(fontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound) : 12
        self.fontWeight = fontWeight.isFinite ? min(max(fontWeight, Self.fontWeightRange.lowerBound), Self.fontWeightRange.upperBound) : 0
    }

    private enum CodingKeys: String, CodingKey {
        case fontSize
        case fontWeight
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawSize = try container.decodeIfPresent(Double.self, forKey: .fontSize) ?? 12
        let rawWeight = try container.decodeIfPresent(Double.self, forKey: .fontWeight) ?? 0
        self.init(fontSize: rawSize, fontWeight: rawWeight)
    }

    public var font: UIFont {
        .systemFont(ofSize: fontSize, weight: ReaderFontWeightResolver.uiFontWeight(for: fontWeight))
    }

    var height: CGFloat { singleLineHeight }

    /// 单行真实页眉高度：与页脚 `ReaderPageFooterStyle.singleLineHeight` 同一上下内边距口径
    /// （文字行高 + 4pt，最低 18pt），页眉栏内容在该高度内垂直居中绘制。
    public var singleLineHeight: CGFloat { max(18, ceil(font.lineHeight) + 4) }
}

/// 页脚字号与字重独立于正文和页眉；共享给分页、滚动、预览与正文保护区。
public struct ReaderPageFooterStyle: Equatable, Hashable, Codable, Sendable {
    public static let fontSizeRange: ClosedRange<Double> = 10...24
    public static let fontWeightRange: ClosedRange<Double> = -3...5
    public static let defaultFontSize: Double = 11
    public static let defaultFontWeight: Double = 0
    public static let baselineBatterySize = CGSize(width: 20, height: 9)

    public let fontSize: Double
    public let fontWeight: Double

    public init(fontSize: Double = 11, fontWeight: Double = 0) {
        self.fontSize = fontSize.isFinite
            ? min(max(fontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
            : Self.defaultFontSize
        self.fontWeight = fontWeight.isFinite
            ? min(max(fontWeight, Self.fontWeightRange.lowerBound), Self.fontWeightRange.upperBound)
            : Self.defaultFontWeight
    }

    private enum CodingKeys: String, CodingKey {
        case fontSize
        case fontWeight
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawSize = try container.decodeIfPresent(Double.self, forKey: .fontSize) ?? Self.defaultFontSize
        let rawWeight = try container.decodeIfPresent(Double.self, forKey: .fontWeight) ?? Self.defaultFontWeight
        self.init(fontSize: rawSize, fontWeight: rawWeight)
    }

    public var font: UIFont {
        .systemFont(ofSize: fontSize, weight: ReaderFontWeightResolver.uiFontWeight(for: fontWeight))
    }

    /// 单行真实页脚高度（文字行高 + 4pt，最低 18pt），与页眉 `ReaderPageHeaderStyle.singleLineHeight` 同口径。
    public var singleLineHeight: CGFloat {
        max(18, ceil(font.lineHeight) + 4)
    }
}

public enum ReaderPageInfoBarKind: String, Hashable, Sendable {
    case header, footer
}

/// 页眉 / 页脚四个槽位（编辑器与拖拽用）。
public enum ReaderPageInfoSlot: String, CaseIterable, Hashable, Sendable, Identifiable {
    case headerLeading, headerTrailing, footerLeading, footerTrailing

    public var id: String { rawValue }

    public var bar: ReaderPageInfoBarKind {
        switch self {
        case .headerLeading, .headerTrailing: return .header
        case .footerLeading, .footerTrailing: return .footer
        }
    }

    public var title: String {
        switch self {
        case .headerLeading: return "页眉左侧"
        case .headerTrailing: return "页眉右侧"
        case .footerLeading: return "页脚左侧"
        case .footerTrailing: return "页脚右侧"
        }
    }
}

public extension ReaderPageInfoBars {
    subscript(slot: ReaderPageInfoSlot) -> [ReaderPageInfoModuleKind] {
        get {
            switch slot {
            case .headerLeading: return headerLeading
            case .headerTrailing: return headerTrailing
            case .footerLeading: return footerLeading
            case .footerTrailing: return footerTrailing
            }
        }
        set {
            switch slot {
            case .headerLeading: headerLeading = newValue
            case .headerTrailing: headerTrailing = newValue
            case .footerLeading: footerLeading = newValue
            case .footerTrailing: footerTrailing = newValue
            }
        }
    }
}

/// 页眉 / 页脚可自由摆放的模块类型。原始值写入排版快照，解码时忽略未知值。
public enum ReaderPageInfoModuleKind: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case bookTitle
    case chapterTitle
    case time
    case batteryIcon
    case batteryLevel
    case chapterPage
    case chapterProgress
    case bookPage
    case bookProgress

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .bookTitle: return "书名"
        case .chapterTitle: return "章节标题"
        case .time: return "时间"
        case .batteryIcon: return "电池图标"
        case .batteryLevel: return "电量"
        case .chapterPage: return "章节页码"
        case .chapterProgress: return "章节进度"
        case .bookPage: return "全书页码"
        case .bookProgress: return "全书进度"
        }
    }
}

/// 页眉 / 页脚四个槽位（页眉左、页眉右、页脚左、页脚右）的模块排列。
/// 规则：同一侧同种模块只保留一个；左右两侧、页眉与页脚之间允许重复。
public struct ReaderPageInfoBars: Codable, Equatable, Hashable, Sendable {
    public var headerLeading: [ReaderPageInfoModuleKind]
    public var headerTrailing: [ReaderPageInfoModuleKind]
    public var footerLeading: [ReaderPageInfoModuleKind]
    public var footerTrailing: [ReaderPageInfoModuleKind]

    public init(
        headerLeading: [ReaderPageInfoModuleKind] = [.bookTitle, .chapterTitle],
        headerTrailing: [ReaderPageInfoModuleKind] = [],
        footerLeading: [ReaderPageInfoModuleKind] = [],
        footerTrailing: [ReaderPageInfoModuleKind] = [.chapterPage, .bookProgress]
    ) {
        self.headerLeading = headerLeading
        self.headerTrailing = headerTrailing
        self.footerLeading = footerLeading
        self.footerTrailing = footerTrailing
    }

    /// 由旧版 6 个页内信息开关迁移得到，保证默认外观与旧版一致。
    public init(
        legacyShowingChapterTitle showChapterTitle: Bool,
        showTime: Bool,
        showBatteryView: Bool,
        showBatteryLabel: Bool,
        showChapterProgress: Bool,
        showBookProgress: Bool
    ) {
        self.init(
            // 默认排版：页眉左侧启用书名（每章首页显示）与章节标题（其余页显示）
            headerLeading: showChapterTitle ? [.bookTitle, .chapterTitle] : [],
            headerTrailing: [],
            footerLeading: [
                showTime ? .time : nil,
                showBatteryView ? .batteryIcon : nil,
                showBatteryLabel ? .batteryLevel : nil
            ].compactMap { $0 },
            footerTrailing: [
                showChapterProgress ? .chapterPage : nil,
                showBookProgress ? .bookProgress : nil
            ].compactMap { $0 }
        )
    }

    private enum CodingKeys: String, CodingKey {
        case headerLeading, headerTrailing, footerLeading, footerTrailing
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func decodeSide(_ key: CodingKeys) -> [ReaderPageInfoModuleKind] {
            let raw = (try? container.decodeIfPresent([String].self, forKey: key)) ?? []
            return raw.compactMap(ReaderPageInfoModuleKind.init(rawValue:))
        }
        self.init(
            headerLeading: decodeSide(.headerLeading),
            headerTrailing: decodeSide(.headerTrailing),
            footerLeading: decodeSide(.footerLeading),
            footerTrailing: decodeSide(.footerTrailing)
        )
        self = normalized()
    }

    /// 同一侧去重（保留首次出现顺序）。
    public func normalized() -> ReaderPageInfoBars {
        func dedupe(_ list: [ReaderPageInfoModuleKind]) -> [ReaderPageInfoModuleKind] {
            var seen = Set<ReaderPageInfoModuleKind>()
            return list.filter { seen.insert($0).inserted }
        }
        return ReaderPageInfoBars(
            headerLeading: dedupe(headerLeading),
            headerTrailing: dedupe(headerTrailing),
            footerLeading: dedupe(footerLeading),
            footerTrailing: dedupe(footerTrailing)
        )
    }

    public var headerIsEmpty: Bool { headerLeading.isEmpty && headerTrailing.isEmpty }
    public var footerIsEmpty: Bool { footerLeading.isEmpty && footerTrailing.isEmpty }

    /// 页眉任意一侧是否包含指定模块。
    public func headerContains(_ kind: ReaderPageInfoModuleKind) -> Bool {
        headerLeading.contains(kind) || headerTrailing.contains(kind)
    }

    /// 旧版外观/配置键使用的 6 个布尔值，始终由槽位内容推导，保持与旧代码兼容。
    public var legacyFlags: (
        showChapterTitle: Bool,
        showTime: Bool,
        showBattery: Bool,
        showBatteryLevel: Bool,
        showChapterProgress: Bool,
        showBookProgress: Bool
    ) {
        let header = headerLeading + headerTrailing
        let footer = footerLeading + footerTrailing
        return (
            showChapterTitle: header.contains(.chapterTitle),
            showTime: footer.contains(.time),
            showBattery: footer.contains(.batteryIcon),
            showBatteryLevel: footer.contains(.batteryLevel),
            showChapterProgress: footer.contains(.chapterPage),
            showBookProgress: footer.contains(.bookProgress)
        )
    }

    /// 6 个兼容布尔值是否与另一份配置一致（用于旧键配置导入后判定是否沿用存储槽位）。
    public func legacyFlagsMatch(_ other: ReaderPageInfoBars) -> Bool {
        let a = legacyFlags, b = other.legacyFlags
        return a.showChapterTitle == b.showChapterTitle
            && a.showTime == b.showTime
            && a.showBattery == b.showBattery
            && a.showBatteryLevel == b.showBatteryLevel
            && a.showChapterProgress == b.showChapterProgress
            && a.showBookProgress == b.showBookProgress
    }
}

public extension ReaderPageInfoBars {
    /// 按旧版开关语义开启 / 关闭单个模块：章节标题与书名归页眉左；时间 / 电池图标 / 电量归页脚左；
    /// 章节页码 / 章节进度 / 全书页码 / 全书进度归页脚右；开启时先清掉页眉两侧同种模块再追加到归属槽位。
    mutating func setLegacyModuleEnabled(_ kind: ReaderPageInfoModuleKind, _ isOn: Bool) {
        switch kind {
        case .bookTitle, .chapterTitle:
            headerLeading.removeAll { $0 == kind }
            headerTrailing.removeAll { $0 == kind }
            if isOn { headerLeading.append(kind) }
        case .time, .batteryIcon, .batteryLevel:
            footerLeading.removeAll { $0 == kind }
            if isOn { footerLeading.append(kind) }
        case .chapterPage, .chapterProgress, .bookPage, .bookProgress:
            footerTrailing.removeAll { $0 == kind }
            if isOn { footerTrailing.append(kind) }
        }
        self = normalized()
    }
}

/// 某一栏（页眉或页脚）在指定页面上实际会显示的模块。
/// 规则：书名仅在章节首页显示；**同一侧**同时存在书名与章节标题时，章节首页只显示书名、
/// 其余页显示章节标题。左右两侧互相独立——左侧有书名不会影响右侧放置的章节标题。
public enum ReaderPageInfoModuleResolver {
    /// - Parameter suppressesChapterTitleForHeading: 章首页实际显示章首大标题时为 true：
    ///   整栏没有任何书名模块时隐藏章节标题，避免与正文大标题重复（与分页页眉规则一致）。
    public static func visibleKinds(
        leading: [ReaderPageInfoModuleKind],
        trailing: [ReaderPageInfoModuleKind],
        isChapterFirstPage: Bool,
        hasBatteryLevel: Bool,
        hasBookPage: Bool,
        suppressesChapterTitleForHeading: Bool = false
    ) -> (leading: [ReaderPageInfoModuleKind], trailing: [ReaderPageInfoModuleKind]) {
        let barHasBookTitle = leading.contains(.bookTitle) || trailing.contains(.bookTitle)
        let hidesChapterTitleForHeading = isChapterFirstPage
            && suppressesChapterTitleForHeading
            && !barHasBookTitle
        func isVisible(_ kind: ReaderPageInfoModuleKind, sideHasBookTitle: Bool) -> Bool {
            switch kind {
            case .bookTitle: return isChapterFirstPage
            case .chapterTitle: return !(isChapterFirstPage && (sideHasBookTitle || hidesChapterTitleForHeading))
            case .batteryIcon, .batteryLevel: return hasBatteryLevel
            case .bookPage: return hasBookPage
            default: return true
            }
        }
        let leadingHasBookTitle = leading.contains(.bookTitle)
        let trailingHasBookTitle = trailing.contains(.bookTitle)
        return (
            leading.filter { isVisible($0, sideHasBookTitle: leadingHasBookTitle) },
            trailing.filter { isVisible($0, sideHasBookTitle: trailingHasBookTitle) }
        )
    }
}

/// 页内信息可见性。以四槽位模块 `pageInfoBars` 为唯一真相；
/// 旧版 6 个开关保留为只读计算属性（由槽位推导），仅用于兼容旧调用与旧配置键，不再单独存储。
public struct ReaderPageInfoVisibility: Equatable, Hashable, Sendable {
    public var headerStyle: ReaderPageHeaderStyle
    public var footerStyle: ReaderPageFooterStyle
    /// 四槽位模块配置：页眉 / 页脚显示内容的唯一状态来源。
    public var pageInfoBars: ReaderPageInfoBars

    public init(
        showChapterTitle: Bool = true,
        showChapterProgress: Bool = true,
        showBookProgress: Bool = true,
        showTime: Bool = true,
        showBattery: Bool = true,
        showBatteryLevel: Bool = true,
        headerStyle: ReaderPageHeaderStyle = ReaderPageHeaderStyle(),
        footerStyle: ReaderPageFooterStyle = ReaderPageFooterStyle(),
        pageInfoBars: ReaderPageInfoBars? = nil
    ) {
        self.headerStyle = headerStyle
        self.footerStyle = footerStyle
        self.pageInfoBars = (pageInfoBars ?? ReaderPageInfoBars(
            legacyShowingChapterTitle: showChapterTitle,
            showTime: showTime,
            showBatteryView: showBattery,
            showBatteryLabel: showBatteryLevel,
            showChapterProgress: showChapterProgress,
            showBookProgress: showBookProgress
        )).normalized()
    }

    /// 旧版兼容：页眉槽位里是否含「章节标题」模块。
    public var showChapterTitle: Bool { pageInfoBars.legacyFlags.showChapterTitle }
    /// 旧版兼容：页脚槽位里是否含「章节页码」模块。
    public var showChapterProgress: Bool { pageInfoBars.legacyFlags.showChapterProgress }
    /// 旧版兼容：页脚槽位里是否含「全书进度」模块。
    public var showBookProgress: Bool { pageInfoBars.legacyFlags.showBookProgress }
    /// 旧版兼容：页脚槽位里是否含「时间」模块。
    public var showTime: Bool { pageInfoBars.legacyFlags.showTime }
    /// 旧版兼容：页脚槽位里是否含「电池图标」模块。
    public var showBattery: Bool { pageInfoBars.legacyFlags.showBattery }
    /// 旧版兼容：页脚槽位里是否含「电量」模块。
    public var showBatteryLevel: Bool { pageInfoBars.legacyFlags.showBatteryLevel }

    /// 页脚左侧是否有模块。
    public var showsFooterLeadingItems: Bool { !pageInfoBars.footerLeading.isEmpty }

    /// 页脚右侧是否有模块。
    public var showsFooterProgress: Bool { !pageInfoBars.footerTrailing.isEmpty }

    /// 页脚整体是否有内容。全空时整个 footer 不占位、不渲染。
    public var showsFooter: Bool { !pageInfoBars.footerIsEmpty }

    /// 页眉整体是否有内容（任一槽位有模块即保留占位）。
    public var showsHeader: Bool { !pageInfoBars.headerIsEmpty }

    /// 预览页去重 / 遮挡临时隐藏：返回移除页眉两侧「章节标题」模块后的副本。
    public func hidingHeaderChapterTitle() -> ReaderPageInfoVisibility {
        var next = pageInfoBars
        next.headerLeading.removeAll { $0 == .chapterTitle }
        next.headerTrailing.removeAll { $0 == .chapterTitle }
        var copy = self
        copy.pageInfoBars = next.normalized()
        return copy
    }
}

/// 页内挂件的位置契约。
///
/// 五个值与「排版 → 挂件边距」一一对应，非负值为**相对页面边缘的绝对距离**。
/// 纵向负值表示从安全基准向页面边缘移动（页眉上移、页脚下移），不改变旧非负值的位置。
/// 与 `topMargin` / `bottomMargin`（正文留白）是两套独立设置——香色闺阁的
/// `plist_paibanKeyInfo.plist` 把它们列为各自可调的项（下边距/左边距/右边距/
/// 标题左边距/标题上边距）。因此页脚位置不能由 `bottomMargin` 推导：
/// Phone 预设两者恰好接近，iPad 预设（bottomMargin 60 / widgetBottom 16）会差 26pt。
public struct ReaderPageWidgetInsets: Equatable, Hashable, Sendable {
    /// 页脚左边距。
    public var left: CGFloat
    /// 页脚右边距。
    public var right: CGFloat
    /// 页脚底边距；负值从安全基准向下移动。
    public var bottom: CGFloat
    /// 顶部章节标题左边距。
    public var titleLeft: CGFloat
    /// 顶部章节标题右边距（右侧模块的右边距）。
    public var titleRight: CGFloat
    /// 顶部章节标题上边距；负值从安全基准向上移动。
    public var titleTop: CGFloat
    /// 页眉下边距：页眉与正文之间的额外留白（0 为默认）。
    public var titleBottom: CGFloat
    /// 页脚上边距：正文与页脚之间的额外留白（0 为默认）。
    public var top: CGFloat

    public init(
        left: CGFloat = 20,
        right: CGFloat = 20,
        bottom: CGFloat = 0,
        titleLeft: CGFloat = 20,
        titleTop: CGFloat = 0,
        titleRight: CGFloat = 20,
        titleBottom: CGFloat = 0,
        top: CGFloat = 0
    ) {
        self.left = left
        self.right = right
        self.bottom = bottom
        self.titleLeft = titleLeft
        self.titleTop = titleTop
        self.titleRight = titleRight
        self.titleBottom = titleBottom
        self.top = top
    }
}

/// Shared dimensions for the chapter title and its separation from the body.
enum ReaderPageLayout {
    static let titleHeight: CGFloat = 16
    /// 页眉与下方内容（章首大标题 / 正文）之间的基础留白；页眉按真实栏高（含上下内边距）
    /// 预留后，预览与阅读页的内容不再紧贴页眉下缘。
    static let titleToBodySpacing: CGFloat = 12
}

/// 页内信息里随时间变化的部分：时钟与电量。
///
/// 由 SwiftUI 表层作为唯一来源下发——阅读内核不再自己起 timer，也不再自己读
/// `UIDevice`，否则两套刷新机制会同时存在，且内核拿不到
/// `batteryLevelDidChangeNotification`。
public struct ReaderPageInfoSnapshot: Equatable, Sendable {
    /// 已格式化的时间文案，例："15:53"。
    public var clockText: String
    /// 电量 0...1；`nil` 表示未知（模拟器、或监控尚未生效）。未知时不渲染电池
    /// 图标与百分比——显示一个假的 0% 比不显示更容易误导。
    public var batteryLevel: Float?

    public init(clockText: String, batteryLevel: Float?) {
        self.clockText = clockText
        self.batteryLevel = batteryLevel
    }
}

/// 页内信息的归属层。
///
/// 分页 / 仿真 / 上下平移模式由 UIKit 阅读页负责页内信息——标题与页脚挂在纸张上，
/// 翻页时随纸一起运动；连续滚动模式的固定页眉、页脚由 SwiftUI 外层接管。
/// 两者互斥，避免同一份信息被渲染两遍。
enum ReaderPageInfoOwner {
    /// 连续滚动模式（turnPageType == 3）的固定页眉、页脚由 SwiftUI 接管。
    static func usesSwiftUIStatusOverlay(turnPageType: Int) -> Bool {
        turnPageType == 3
    }

    /// 分页模式（0: 左右平移 / 1: 仿真 / 2: 上下平移）由 UIKit 阅读页负责。
    static func usesUIKitPageChrome(turnPageType: Int) -> Bool {
        !usesSwiftUIStatusOverlay(turnPageType: turnPageType)
    }
}

/// 页内信息文案合成。抽成纯函数以便单测覆盖开关组合。
enum ReaderPageInfoText {
    /// 章节页进度文案，例："6/32"。
    static func chapterPage(pageIndex: Int, totalPages: Int) -> String {
        "\(max(pageIndex + 1, 1))/\(max(totalPages, 1))"
    }

    /// 电量文案，例："86%"。
    static func batteryLevel(_ level: Float) -> String {
        "\(Int(max(0, min(1, level)) * 100))%"
    }

    /// 全书百分比文案，例："83.7%"。
    ///
    /// 只按「这一页自己」的坐标算：所在章节 + 章内页序 + 本章总页数 + 全书章节数。
    /// 不能改成传一个「当前页格式化好的字符串」——阅读容器会为转场预加载目标页，
    /// 那串值还停留在源页，于是正在翻出来的那一页上「7/32」配的是上一页的百分比
    /// （跨章翻页时差异尤其明显）。按各自的 page model 计算，预加载页与相邻章页
    /// 天然正确。
    static func bookProgress(
        chapterIndex: Int,
        pageIndex: Int,
        totalPages: Int,
        chapterCount: Int
    ) -> String {
        let completedChapters = Double(max(chapterIndex, 0))
        let currentChapterRatio = Double(max(pageIndex + 1, 1)) / Double(max(totalPages, 1))
        let ratio = (completedChapters + currentChapterRatio) / Double(max(chapterCount, 1))
        return ratio.formatted(.percent.precision(.fractionLength(1)))
    }

    /// 章节进度百分比，例："16.7%"。
    static func chapterProgress(pageIndex: Int, totalPages: Int) -> String {
        let ratio = Double(max(pageIndex + 1, 1)) / Double(max(totalPages, 1))
        return ratio.formatted(.percent.precision(.fractionLength(1)))
    }

    /// 全书页码，例："37/420"；总页数未估算出时只给页序 "第 37 页"；页序未就绪返回 nil（模块不显示）。
    static func bookPage(ordinal: Int?, totalPages: Int?) -> String? {
        guard let ordinal, ordinal > 0 else { return nil }
        guard let totalPages, totalPages >= ordinal else { return "第 \(ordinal) 页" }
        return "\(ordinal)/\(totalPages)"
    }

    /// 解析单个模块的展示文案；电池图标由渲染层绘制，返回 nil；数据未就绪时返回 nil（该模块不参与排版）。
    static func moduleText(
        for kind: ReaderPageInfoModuleKind,
        bookTitle: String,
        chapterTitle: String,
        chapterPageText: String,
        chapterProgressText: String,
        bookProgressText: String,
        bookPageText: String?,
        snapshot: ReaderPageInfoSnapshot
    ) -> String? {
        switch kind {
        case .bookTitle: return bookTitle
        case .chapterTitle: return chapterTitle
        case .time: return snapshot.clockText
        case .batteryIcon: return nil
        case .batteryLevel:
            guard let level = snapshot.batteryLevel else { return nil }
            return batteryLevel(level)
        case .chapterPage: return chapterPageText
        case .chapterProgress: return chapterProgressText
        case .bookPage: return bookPageText
        case .bookProgress: return bookProgressText
        }
    }

    /// 时间文案，例："15:53"。与 SwiftUI 外层状态栏保持同一格式。
    ///
    /// 格式固定、只在主线程使用，因此复用同一个 formatter——它现在会被 SwiftUI
    /// 每次 body 求值读到（构造下发快照），不适合每次现建一个。
    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    static func clock(_ date: Date) -> String {
        clockFormatter.string(from: date)
    }
}

/// 全书页码估算。
///
/// 全书总页数需要每章都排版后才能精确得到，而阅读器只会预排版当前章与相邻章，
/// 因此这里采用统一口径：
/// - 已知章节（当前章 + 已预排版的相邻章）使用真实页数；
/// - 未排版章节按已知章节的平均页数估算。
///
/// 分页、连续滚动与排版预览共用这一份估算，保证三层显示的全书页码一致。
enum ReaderBookPageNumber {
    /// 返回当前页的全书页序（从 1 开始）与估算的全书总页数；当前章尚未分页时返回 nil（模块不显示）。
    static func estimate(
        chapterIndex: Int,
        pageIndex: Int,
        knownChapterPageCounts: [Int: Int],
        totalChapterCount: Int
    ) -> (ordinal: Int, totalPages: Int)? {
        let chapterCount = max(totalChapterCount, 1)
        guard chapterIndex >= 0, chapterIndex < chapterCount else { return nil }
        let known = knownChapterPageCounts.filter { $0.key >= 0 && $0.key < chapterCount && $0.value > 0 }
        guard let currentChapterPages = known[chapterIndex] else { return nil }

        let averagePages = max(1, Int((Double(known.values.reduce(0, +)) / Double(known.count)).rounded()))
        func pages(inChapter index: Int) -> Int {
            known[index] ?? averagePages
        }
        let pagesBefore = (0..<chapterIndex).reduce(0) { $0 + pages(inChapter: $1) }
        let clampedPageIndex = min(max(pageIndex, 0), currentChapterPages - 1)
        let ordinal = pagesBefore + clampedPageIndex + 1
        let totalPages = (0..<chapterCount).reduce(0) { $0 + pages(inChapter: $1) }
        return (ordinal, max(totalPages, ordinal))
    }

    /// 直接生成「全书页码」模块文案；估算未就绪时返回 nil。
    static func text(
        chapterIndex: Int,
        pageIndex: Int,
        knownChapterPageCounts: [Int: Int],
        totalChapterCount: Int
    ) -> String? {
        guard let resolved = estimate(
            chapterIndex: chapterIndex,
            pageIndex: pageIndex,
            knownChapterPageCounts: knownChapterPageCounts,
            totalChapterCount: totalChapterCount
        ) else { return nil }
        return ReaderPageInfoText.bookPage(ordinal: resolved.ordinal, totalPages: resolved.totalPages)
    }
}
