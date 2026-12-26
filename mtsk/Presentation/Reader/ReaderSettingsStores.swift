//
//  ReaderSettingsStores.swift
//  mtsk
//
//  Created by Codex on 2026/5/11.
//

import Combine
import Foundation
import enum SwiftUI.ColorScheme
#if canImport(UIKit)
import UIKit
#endif

struct ReaderTypographySettings: Hashable, Sendable {
    let headIndentCharacters: Double
    let fontWeight: Double
    let wordSpacing: Double
    let paragraphSpacing: Double
    let titleWordSpacing: Double
    let titleLineSpacing: Double
    let titleTopSpacing: Double
    let titleBottomSpacing: Double
    let titleFontWeight: Double
    let titleFontSizeOffset: Double
    var titleAlignmentRaw: Int = 0

    static let standardReader = ReaderTypographySettings(
        headIndentCharacters: 2,
        fontWeight: 0,
        wordSpacing: 0,
        paragraphSpacing: 14,
        titleWordSpacing: 0,
        titleLineSpacing: 10,
        titleTopSpacing: ReaderTypographyLimits.defaultTitleTopSpacing,
        titleBottomSpacing: ReaderTypographyLimits.defaultTitleBottomSpacing,
        titleFontWeight: 5,
        titleFontSizeOffset: 1
    )

    var cacheSignature: String {
        [
            Self.signatureComponent(headIndentCharacters),
            Self.signatureComponent(fontWeight),
            Self.signatureComponent(wordSpacing),
            Self.signatureComponent(paragraphSpacing),
            Self.signatureComponent(titleWordSpacing),
            Self.signatureComponent(titleLineSpacing),
            Self.signatureComponent(titleTopSpacing),
            Self.signatureComponent(titleBottomSpacing),
            Self.signatureComponent(titleFontWeight),
            Self.signatureComponent(titleFontSizeOffset),
            String(titleAlignmentRaw)
        ].joined(separator: ",")
    }

    private static func signatureComponent(_ value: Double) -> String {
        guard value.isFinite else { return "invalid" }
        return String(Int((value * 10).rounded()))
    }
}

struct ReaderLayoutPreset: Identifiable, Hashable, Sendable {
    /// Stored picker value: justified body text, with a natural-aligned final line.
    static let defaultAlignmentRaw = 3
    enum DeviceClass: Sendable {
        case phone
        case notch
        case pad
    }

    let id: String
    let title: String
    let lineSpacing: Double
    let paragraphSpacing: Double
    let horizontalMargin: Double
    let topMargin: Double
    let bottomMargin: Double
    let widgetLeft: Double
    let widgetRight: Double
    let widgetBottom: Double
    let widgetTitleLeft: Double
    let widgetTitleTop: Double
    let typography: ReaderTypographySettings
    let alignmentRaw = Self.defaultAlignmentRaw

    static func presets(for deviceClass: DeviceClass) -> [ReaderLayoutPreset] {
        switch deviceClass {
        case .phone:
            return phonePresets
        case .notch:
            return notchPresets
        case .pad:
            return padPresets
        }
    }

    static func preset(id: String, deviceClass: DeviceClass) -> ReaderLayoutPreset {
        let presets = presets(for: deviceClass)
        return presets.first(where: { $0.id == id }) ?? presets[0]
    }

    /// 上/下边距是「在状态栏、页眉标题和页脚之外再留的空白」（不是到屏幕边的距离），默认不额外留。
    /// 页眉上边距与页脚下边距均改为「相对默认安全基准位置的偏移」，0 表示贴齐默认安全位置。
    private static let phonePresets: [ReaderLayoutPreset] = [
        make(id: "default1", title: "默认排版", lineSpacing: 10, paragraphSpacing: 14, horizontalMargin: 20, topMargin: 0, bottomMargin: 0, widgetBottom: 0, widgetTitleTop: 0),
        make(id: "default2", title: "默认排版紧凑", lineSpacing: 6, paragraphSpacing: 10, horizontalMargin: 20, topMargin: 0, bottomMargin: 0, widgetBottom: 0, widgetTitleTop: 0),
        make(id: "default3", title: "默认排版宽松", lineSpacing: 14, paragraphSpacing: 18, horizontalMargin: 20, topMargin: 0, bottomMargin: 0, widgetBottom: 0, widgetTitleTop: 0)
    ]

    private static let notchPresets: [ReaderLayoutPreset] = [
        make(id: "default1", title: "默认排版", lineSpacing: 10, paragraphSpacing: 14, horizontalMargin: 20, topMargin: 0, bottomMargin: 0, widgetBottom: 0, widgetTitleTop: 0),
        make(id: "default2", title: "默认排版紧凑", lineSpacing: 6, paragraphSpacing: 10, horizontalMargin: 20, topMargin: 0, bottomMargin: 0, widgetBottom: 0, widgetTitleTop: 0),
        make(id: "default3", title: "默认排版宽松", lineSpacing: 14, paragraphSpacing: 18, horizontalMargin: 20, topMargin: 0, bottomMargin: 0, widgetBottom: 0, widgetTitleTop: 0)
    ]

    private static let padPresets: [ReaderLayoutPreset] = [
        make(id: "default1", title: "默认排版", lineSpacing: 10, paragraphSpacing: 14, horizontalMargin: 72, topMargin: 0, bottomMargin: 0, widgetBottom: 0, widgetTitleTop: 0),
        make(id: "default2", title: "默认排版紧凑", lineSpacing: 6, paragraphSpacing: 10, horizontalMargin: 72, topMargin: 0, bottomMargin: 0, widgetBottom: 0, widgetTitleTop: 0),
        make(id: "default3", title: "默认排版宽松", lineSpacing: 14, paragraphSpacing: 18, horizontalMargin: 72, topMargin: 0, bottomMargin: 0, widgetBottom: 0, widgetTitleTop: 0)
    ]

    private static func make(
        id: String,
        title: String,
        lineSpacing: Double,
        paragraphSpacing: Double,
        horizontalMargin: Double,
        topMargin: Double,
        bottomMargin: Double,
        widgetBottom: Double,
        widgetTitleTop: Double
    ) -> ReaderLayoutPreset {
        ReaderLayoutPreset(
            id: id,
            title: title,
            lineSpacing: lineSpacing,
            paragraphSpacing: paragraphSpacing,
            horizontalMargin: horizontalMargin,
            topMargin: topMargin,
            bottomMargin: bottomMargin,
            widgetLeft: 0,
            widgetRight: 0,
            widgetBottom: widgetBottom,
            widgetTitleLeft: 0,
            widgetTitleTop: widgetTitleTop,
            typography: ReaderTypographySettings(
                headIndentCharacters: 2,
                fontWeight: 0,
                wordSpacing: 0,
                paragraphSpacing: paragraphSpacing,
                titleWordSpacing: 0,
                titleLineSpacing: lineSpacing,
                titleTopSpacing: ReaderTypographyLimits.defaultTitleTopSpacing,
                titleBottomSpacing: paragraphSpacing,
                titleFontWeight: 5,
                titleFontSizeOffset: 1
            )
        )
    }
}

/// 阅读排版允许的取值范围。对齐香色闺阁 `plist_paibanKeyInfo.plist`（左右边距 0...200、上边距 0...200、下边距 0...120），
/// 设置页滑块、步进按钮、存储读取共用，避免各处写死的数字不一致。
enum ReaderTypographyLimits {
    static let fontSize: ClosedRange<Double> = 14...52
    static let fontWeight: ClosedRange<Double> = -3...6
    static let lineSpacing: ClosedRange<Double> = 0...20
    static let paragraphSpacing: ClosedRange<Double> = 0...40
    static let titleFontSizeOffset: ClosedRange<Double> = -2...8
    static let titleFontWeight: ClosedRange<Double> = 0...6
    static let titleLineSpacing: ClosedRange<Double> = 0...24
    static let wordSpacing: ClosedRange<Double> = -2...6
    static let headIndentCharacters: ClosedRange<Double> = 0...4
    static let horizontalPadding: ClosedRange<Double> = 0...200
    static let topMargin: ClosedRange<Double> = -100...200
    static let bottomMargin: ClosedRange<Double> = -100...120
    static let widgetHorizontal: ClosedRange<Double> = -120...200
    static let widgetTitleTop: ClosedRange<Double> = -100...200
    static let widgetBottom: ClosedRange<Double> = -100...120
    /// 页眉下边距 / 页脚上边距（挂件与正文之间的额外留白，以 0 为基准，支持负值收紧）。
    static let widgetVerticalSpacing: ClosedRange<Double> = -120...120
    static let headerFontSize: ClosedRange<Double> = 10...24
    static let headerFontWeight: ClosedRange<Double> = -3...5
    static let footerFontSize: ClosedRange<Double> = 10...24
    static let footerFontWeight: ClosedRange<Double> = -3...5
    static let defaultTitleTopSpacing: Double = 0
    static let defaultTitleBottomSpacing: Double = 14
    static let titleSpacingStep: Double = 1
    static let titleSpacingSlider: ClosedRange<Double> = 0...100
    static let titleSpacingInput: ClosedRange<Double> = 0...300
    static let titleTopSpacingInput: ClosedRange<Double> = -120...300

    static func clampedWidgetOffset(_ value: Double, to range: ClosedRange<Double>) -> Double {
        clamped(value.isFinite ? value : 0, to: range)
    }

    static func clampedWidgetOffsetInteger(_ value: Double, to range: ClosedRange<Double>) -> Double {
        clampedWidgetOffset(value.isFinite ? value.rounded() : 0, to: range)
    }

    static func clamped(_ value: Double, to range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    static func clampedInteger(_ value: Double, to range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        return clamped(value.rounded(), to: range)
    }

    static func roundedOneDecimal(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let rounded = (value * 10).rounded() / 10
        return rounded == 0 ? 0 : rounded
    }

    static func clampedOneDecimal(_ value: Double, to range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        return clamped(roundedOneDecimal(value), to: range)
    }

    static func safeTitleSpacing(_ value: Double) -> CGFloat {
        guard value.isFinite else { return 0 }
        return CGFloat(clamped(value, to: titleSpacingInput))
    }

    static func safeTitleTopSpacing(_ value: Double) -> CGFloat {
        guard value.isFinite else { return 0 }
        return CGFloat(clamped(value, to: titleTopSpacingInput))
    }

    /// 渲染与分页时的标题上/下间距安全钳制：上间距支持负值（受 `maxNegativeTopSpacing` 限制），下间距保持在 0...300；
    /// 若提供了可用页面高度，仅限制正留白 `max(0, top) + bottom` 不超过可用高度的 45%，超限时按比例缩减正留白，避免撑爆首页导致空白页或分页异常。
    static func safeTitleSpacings(
        top: Double,
        bottom: Double,
        availableHeight: CGFloat? = nil,
        maxNegativeTopSpacing: CGFloat = 0
    ) -> (top: CGFloat, bottom: CGFloat) {
        let clampedTop = safeTitleTopSpacing(top)
        let clampedBottom = safeTitleSpacing(bottom)
        let allowedUpwardShift = maxNegativeTopSpacing.isFinite ? max(0, maxNegativeTopSpacing) : 0
        let effectiveTop: CGFloat
        let positiveTop: CGFloat
        if clampedTop < 0 {
            let shifted = max(clampedTop, -allowedUpwardShift)
            effectiveTop = abs(shifted) < 1e-6 ? 0 : shifted
            positiveTop = 0
        } else {
            effectiveTop = clampedTop
            positiveTop = clampedTop
        }
        guard let availableHeight, availableHeight.isFinite, availableHeight > 0 else {
            return (effectiveTop, clampedBottom)
        }
        let maxTotal = max(0, (availableHeight * 0.45).rounded(.down))
        let positiveTotal = positiveTop + clampedBottom
        guard positiveTotal > maxTotal, positiveTotal > 0 else {
            return (effectiveTop, clampedBottom)
        }
        if positiveTop > 0 {
            let scaledTop = ((positiveTop * maxTotal) / positiveTotal).rounded(.down)
            let scaledBottom = ((clampedBottom * maxTotal) / positiveTotal).rounded(.down)
            return (scaledTop, scaledBottom)
        }
        return (effectiveTop, maxTotal)
    }
}

/// 旧版全局排版/页内信息/页眉页脚默认值快照，用于在解码旧版昼夜外观方案（仅含 23 字段）时
/// 补齐缺失的新增字段，避免把用户原本生效的全局偏好重置为硬编码默认值。
struct ReaderLayoutLegacyGlobalDefaults: Equatable, Sendable {
    let titleAlignmentRaw: Int
    let typesetStyleRaw: Int
    let showChapterTitle: Bool
    let showChapterProgress: Bool
    let showBookProgress: Bool
    let showTime: Bool
    let showBatteryView: Bool
    let showBatteryLabel: Bool
    let headerFontSize: Double
    let headerFontWeight: Double
    let footerFontSize: Double
    let footerFontWeight: Double

    init(defaults: UserDefaults) {
        let headerStyle = ReaderPageHeaderStyle(
            fontSize: defaults.object(forKey: "reader.header.fontSize") as? Double ?? 12,
            fontWeight: defaults.object(forKey: "reader.header.fontWeight") as? Double ?? 0
        )
        let footerStyle = ReaderPageFooterStyle(
            fontSize: defaults.object(forKey: "reader.footer.fontSize") as? Double ?? ReaderPageFooterStyle.defaultFontSize,
            fontWeight: defaults.object(forKey: "reader.footer.fontWeight") as? Double ?? ReaderPageFooterStyle.defaultFontWeight
        )
        titleAlignmentRaw = min(max(defaults.integer(forKey: "reader.typography.titleAlignment"), 0), 2)
        typesetStyleRaw = (ReaderTypesetStyle(rawValue: defaults.integer(forKey: "reader.typeset.style")) ?? .classic).rawValue
        showChapterTitle = defaults.object(forKey: "tr_showCpTitle") as? Bool ?? true
        showChapterProgress = defaults.object(forKey: "tr_showProgress") as? Bool ?? true
        showBookProgress = (defaults.object(forKey: "tr_showFProgress") as? Bool) ?? true
        showTime = defaults.bool(forKey: "tr_showTime")
        showBatteryView = defaults.bool(forKey: "tr_showBatView")
        showBatteryLabel = defaults.bool(forKey: "tr_showBatLabel")
        headerFontSize = headerStyle.fontSize
        headerFontWeight = headerStyle.fontWeight
        footerFontSize = footerStyle.fontSize
        footerFontWeight = footerStyle.fontWeight
    }
}

final class ReaderLayoutLegacyMigrationTracker {
    var didBackfillLegacyFields = false
    var hasDeferredVerticalWidgetMigration = false
}

struct ReaderLayoutPreferences: Codable, Equatable, Sendable {
    static let currentWidgetVerticalMarginsVersion = 2
    static let legacyGlobalDefaultsUserInfoKey = CodingUserInfoKey(
        rawValue: "reader.layoutPreferences.legacyGlobalDefaults"
    )!
    static let legacyMigrationTrackerUserInfoKey = CodingUserInfoKey(
        rawValue: "reader.layoutPreferences.legacyMigrationTracker"
    )!
    static let migrationSafeAreaUserInfoKey = CodingUserInfoKey(
        rawValue: "reader.layoutPreferences.migrationSafeArea"
    )!
    var fontName: String
    var fontSize: Double
    var layoutPresetID: String
    var alignmentRaw: Int
    var lineSpacing: Double
    var horizontalPadding: Double
    var verticalPadding: Double
    var topMargin: Double
    var bottomMargin: Double
    var widgetLeft: Double
    var widgetRight: Double
    var widgetBottom: Double
    var widgetTitleLeft: Double
    var widgetTitleTop: Double
    /// 页眉右边距（新）；旧数据缺省时回退为页眉左边距。
    var widgetTitleRight: Double
    /// 页眉下边距：页眉与正文之间的额外留白。
    var widgetTitleBottom: Double
    /// 页脚上边距：正文与页脚之间的额外留白。
    var widgetTop: Double
    var headIndentCharacters: Double
    var fontWeight: Double
    var wordSpacing: Double
    var paragraphSpacing: Double
    var titleWordSpacing: Double
    var titleLineSpacing: Double
    var titleTopSpacing: Double
    var titleBottomSpacing: Double
    var titleFontWeight: Double
    var titleFontSizeOffset: Double
    var titleAlignmentRaw: Int
    var typesetStyleRaw: Int
    var headerFontSize: Double
    var headerFontWeight: Double
    var footerFontSize: Double
    var footerFontWeight: Double
    var headerHorizontalFollowsBody: Bool
    var footerHorizontalFollowsBody: Bool
    /// 页眉 / 页脚上下边距是否跟随正文的上/下边距。
    var headerVerticalFollowsBody: Bool
    var footerVerticalFollowsBody: Bool
    /// 页眉 / 页脚四槽位模块配置：页眉 / 页脚内容的唯一状态来源。
    var pageInfoBars: ReaderPageInfoBars

    /// 旧版 6 个兼容开关均为由 `pageInfoBars` 推导的计算属性：读直接取槽位状态，写直接改槽位
    /// （映射规则见 `ReaderPageInfoBars.setLegacyModuleEnabled`）。
    var showChapterTitle: Bool {
        get { pageInfoBars.legacyFlags.showChapterTitle }
        set { setPageInfoModuleEnabled(.chapterTitle, newValue) }
    }
    var showChapterProgress: Bool {
        get { pageInfoBars.legacyFlags.showChapterProgress }
        set { setPageInfoModuleEnabled(.chapterPage, newValue) }
    }
    var showBookProgress: Bool {
        get { pageInfoBars.legacyFlags.showBookProgress }
        set { setPageInfoModuleEnabled(.bookProgress, newValue) }
    }
    var showTime: Bool {
        get { pageInfoBars.legacyFlags.showTime }
        set { setPageInfoModuleEnabled(.time, newValue) }
    }
    var showBatteryView: Bool {
        get { pageInfoBars.legacyFlags.showBattery }
        set { setPageInfoModuleEnabled(.batteryIcon, newValue) }
    }
    var showBatteryLabel: Bool {
        get { pageInfoBars.legacyFlags.showBatteryLevel }
        set { setPageInfoModuleEnabled(.batteryLevel, newValue) }
    }

    init(
        fontName: String,
        fontSize: Double,
        layoutPresetID: String,
        alignmentRaw: Int,
        lineSpacing: Double,
        horizontalPadding: Double,
        verticalPadding: Double,
        topMargin: Double,
        bottomMargin: Double,
        widgetLeft: Double,
        widgetRight: Double,
        widgetBottom: Double,
        widgetTitleLeft: Double,
        widgetTitleTop: Double,
        widgetTitleRight: Double? = nil,
        widgetTitleBottom: Double = 0,
        widgetTop: Double = 0,
        headIndentCharacters: Double,
        fontWeight: Double,
        wordSpacing: Double,
        paragraphSpacing: Double,
        titleWordSpacing: Double,
        titleLineSpacing: Double,
        titleTopSpacing: Double = ReaderTypographyLimits.defaultTitleTopSpacing,
        titleBottomSpacing: Double = ReaderTypographyLimits.defaultTitleBottomSpacing,
        titleFontWeight: Double,
        titleFontSizeOffset: Double,
        titleAlignmentRaw: Int = 0,
        typesetStyleRaw: Int = ReaderTypesetStyle.classic.rawValue,
        showChapterTitle: Bool = true,
        showChapterProgress: Bool = true,
        showBookProgress: Bool = true,
        showTime: Bool = false,
        showBatteryView: Bool = false,
        showBatteryLabel: Bool = false,
        headerFontSize: Double = 12,
        headerFontWeight: Double = 0,
        footerFontSize: Double = ReaderPageFooterStyle.defaultFontSize,
        footerFontWeight: Double = ReaderPageFooterStyle.defaultFontWeight,
        headerHorizontalFollowsBody: Bool = true,
        footerHorizontalFollowsBody: Bool = true,
        headerVerticalFollowsBody: Bool = false,
        footerVerticalFollowsBody: Bool = false,
        pageInfoBars: ReaderPageInfoBars? = nil
    ) {
        self.fontName = fontName
        self.fontSize = fontSize
        self.layoutPresetID = layoutPresetID
        self.alignmentRaw = alignmentRaw
        self.lineSpacing = lineSpacing
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.topMargin = topMargin
        self.bottomMargin = bottomMargin
        self.widgetLeft = widgetLeft
        self.widgetRight = widgetRight
        self.widgetBottom = widgetBottom
        self.widgetTitleLeft = widgetTitleLeft
        self.widgetTitleTop = widgetTitleTop
        self.widgetTitleRight = widgetTitleRight ?? widgetTitleLeft
        self.widgetTitleBottom = widgetTitleBottom
        self.widgetTop = widgetTop
        self.headIndentCharacters = headIndentCharacters
        self.fontWeight = fontWeight
        self.wordSpacing = wordSpacing
        self.paragraphSpacing = paragraphSpacing
        self.titleWordSpacing = titleWordSpacing
        self.titleLineSpacing = titleLineSpacing
        self.titleTopSpacing = titleTopSpacing
        self.titleBottomSpacing = titleBottomSpacing
        self.titleFontWeight = titleFontWeight
        self.titleFontSizeOffset = titleFontSizeOffset
        self.titleAlignmentRaw = titleAlignmentRaw
        self.typesetStyleRaw = typesetStyleRaw
        self.headerFontSize = headerFontSize
        self.headerFontWeight = headerFontWeight
        self.footerFontSize = footerFontSize
        self.footerFontWeight = footerFontWeight
        self.headerHorizontalFollowsBody = headerHorizontalFollowsBody
        self.footerHorizontalFollowsBody = footerHorizontalFollowsBody
        self.headerVerticalFollowsBody = headerVerticalFollowsBody
        self.footerVerticalFollowsBody = footerVerticalFollowsBody
        self.pageInfoBars = (pageInfoBars ?? ReaderPageInfoBars(
            legacyShowingChapterTitle: showChapterTitle,
            showTime: showTime,
            showBatteryView: showBatteryView,
            showBatteryLabel: showBatteryLabel,
            showChapterProgress: showChapterProgress,
            showBookProgress: showBookProgress
        )).normalized()
    }

    init(
        snapshot: ReaderLayoutSnapshot,
        fontName: String,
        layoutPresetID: String
    ) {
        self.init(
            fontName: fontName,
            fontSize: snapshot.fontSize,
            layoutPresetID: layoutPresetID,
            alignmentRaw: snapshot.alignmentRaw,
            lineSpacing: snapshot.lineSpacing,
            horizontalPadding: snapshot.horizontalPadding,
            verticalPadding: snapshot.topMargin,
            topMargin: snapshot.topMargin,
            bottomMargin: snapshot.bottomMargin,
            widgetLeft: snapshot.widgetLeft,
            widgetRight: snapshot.widgetRight,
            widgetBottom: snapshot.widgetBottom,
            widgetTitleLeft: snapshot.widgetTitleLeft,
            widgetTitleTop: snapshot.widgetTitleTop,
            widgetTitleRight: snapshot.widgetTitleRight,
            widgetTitleBottom: snapshot.widgetTitleBottom,
            widgetTop: snapshot.widgetTop,
            headIndentCharacters: snapshot.headIndentCharacters,
            fontWeight: snapshot.fontWeight,
            wordSpacing: snapshot.wordSpacing,
            paragraphSpacing: snapshot.paragraphSpacing,
            titleWordSpacing: snapshot.titleWordSpacing,
            titleLineSpacing: snapshot.titleLineSpacing,
            titleTopSpacing: snapshot.titleTopSpacing,
            titleBottomSpacing: snapshot.titleBottomSpacing,
            titleFontWeight: snapshot.titleFontWeight,
            titleFontSizeOffset: snapshot.titleFontSizeOffset,
            titleAlignmentRaw: snapshot.titleAlignmentRaw,
            typesetStyleRaw: snapshot.typesetStyleRaw,
            showChapterTitle: snapshot.showChapterTitle,
            showChapterProgress: snapshot.showChapterProgress,
            showBookProgress: snapshot.showBookProgress,
            showTime: snapshot.showTime,
            showBatteryView: snapshot.showBatteryView,
            showBatteryLabel: snapshot.showBatteryLabel,
            headerFontSize: snapshot.headerFontSize,
            headerFontWeight: snapshot.headerFontWeight,
            footerFontSize: snapshot.footerFontSize,
            footerFontWeight: snapshot.footerFontWeight,
            headerHorizontalFollowsBody: snapshot.headerHorizontalFollowsBody,
            footerHorizontalFollowsBody: snapshot.footerHorizontalFollowsBody,
            headerVerticalFollowsBody: snapshot.headerVerticalFollowsBody,
            footerVerticalFollowsBody: snapshot.footerVerticalFollowsBody,
            pageInfoBars: snapshot.pageInfoBars
        )
    }

    /// 兼容旧版「显示章节标题」开关：按模块归属写入页眉槽位。
    mutating func setShowChapterTitle(_ isOn: Bool) {
        setPageInfoModuleEnabled(.chapterTitle, isOn)
    }

    /// 兼容旧版页眉/页脚开关：按模块归属写入对应槽位（章节标题/书名 → 页眉左；时间/电池/电量 → 页脚左；页码/进度 → 页脚右）。
    mutating func setPageInfoModuleEnabled(_ kind: ReaderPageInfoModuleKind, _ isOn: Bool) {
        pageInfoBars.setLegacyModuleEnabled(kind, isOn)
    }

    /// 向槽位追加模块；同一侧同种模块只保留一个。
    mutating func addPageInfoModule(_ kind: ReaderPageInfoModuleKind, to slot: ReaderPageInfoSlot) {
        guard !pageInfoBars[slot].contains(kind) else { return }
        var bars = pageInfoBars
        bars[slot].append(kind)
        pageInfoBars = bars.normalized()
    }

    /// 从槽位移除模块。
    mutating func removePageInfoModule(_ kind: ReaderPageInfoModuleKind, from slot: ReaderPageInfoSlot) {
        guard pageInfoBars[slot].contains(kind) else { return }
        var bars = pageInfoBars
        bars[slot].removeAll { $0 == kind }
        pageInfoBars = bars.normalized()
    }

    /// 槽位间移动（同栏拖拽或菜单跨页眉/页脚）；目标槽位已有同种模块时忽略。
    mutating func movePageInfoModule(
        _ kind: ReaderPageInfoModuleKind,
        from source: ReaderPageInfoSlot,
        to target: ReaderPageInfoSlot
    ) {
        guard source != target, pageInfoBars[source].contains(kind), !pageInfoBars[target].contains(kind) else { return }
        var bars = pageInfoBars
        bars[source].removeAll { $0 == kind }
        bars[target].append(kind)
        pageInfoBars = bars.normalized()
    }

    /// 同槽位拖拽排序：把模块移到末尾（拖到槽位空白处时使用）。
    mutating func movePageInfoModuleToEnd(_ kind: ReaderPageInfoModuleKind, in slot: ReaderPageInfoSlot) {
        guard let index = pageInfoBars[slot].firstIndex(of: kind), index != pageInfoBars[slot].count - 1 else { return }
        var bars = pageInfoBars
        bars[slot].remove(at: index)
        bars[slot].append(kind)
        pageInfoBars = bars.normalized()
    }

    private enum CodingKeys: String, CodingKey {
        case fontName
        case fontSize
        case layoutPresetID
        case alignmentRaw
        case lineSpacing
        case horizontalPadding
        case verticalPadding
        case topMargin
        case bottomMargin
        case widgetLeft
        case widgetRight
        case widgetBottom
        case widgetTitleLeft
        case widgetTitleTop
        case widgetTitleRight
        case widgetTitleBottom
        case widgetTop
        case headIndentCharacters
        case fontWeight
        case wordSpacing
        case paragraphSpacing
        case titleWordSpacing
        case titleLineSpacing
        case titleTopSpacing
        case titleBottomSpacing
        case titleParagraphSpacing // 仅用于读取旧版昼夜方案/布局快照
        case titleFontWeight
        case titleFontSizeOffset
        case titleAlignmentRaw
        case typesetStyleRaw
        case showChapterTitle
        case showChapterProgress
        case showBookProgress
        case showTime
        case showBatteryView
        case showBatteryLabel
        case headerFontSize
        case headerFontWeight
        case footerFontSize
        case footerFontWeight
        case headerHorizontalFollowsBody
        case footerHorizontalFollowsBody
        case headerVerticalFollowsBody
        case footerVerticalFollowsBody
        case pageInfoBars
        case widgetVerticalMarginsVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = decoder.userInfo[Self.legacyGlobalDefaultsUserInfoKey] as? ReaderLayoutLegacyGlobalDefaults
        let migrationTracker = decoder.userInfo[Self.legacyMigrationTrackerUserInfoKey] as? ReaderLayoutLegacyMigrationTracker
        func decodeLegacyField<T: Decodable>(_ type: T.Type, forKey key: CodingKeys, fallback: () -> T) throws -> T {
            if let explicit = try container.decodeIfPresent(type, forKey: key) {
                return explicit
            }
            migrationTracker?.didBackfillLegacyFields = true
            return fallback()
        }
        let fontName = try container.decodeIfPresent(String.self, forKey: .fontName) ?? ""
        let fontSize = try container.decodeIfPresent(Double.self, forKey: .fontSize) ?? 20
        let layoutPresetID = try container.decodeIfPresent(String.self, forKey: .layoutPresetID) ?? "default1"
        let alignmentRaw = try container.decodeIfPresent(Int.self, forKey: .alignmentRaw) ?? ReaderLayoutPreset.defaultAlignmentRaw
        let lineSpacing = try container.decodeIfPresent(Double.self, forKey: .lineSpacing) ?? 10
        let horizontalPadding = try container.decodeIfPresent(Double.self, forKey: .horizontalPadding) ?? 20
        let verticalPadding = try container.decodeIfPresent(Double.self, forKey: .verticalPadding) ?? 0
        let topMargin = try container.decodeIfPresent(Double.self, forKey: .topMargin) ?? 0
        let bottomMargin = try container.decodeIfPresent(Double.self, forKey: .bottomMargin) ?? 0
        let widgetLeft = try container.decodeIfPresent(Double.self, forKey: .widgetLeft) ?? horizontalPadding
        let widgetRight = try container.decodeIfPresent(Double.self, forKey: .widgetRight) ?? horizontalPadding
        let widgetTitleLeft = try container.decodeIfPresent(Double.self, forKey: .widgetTitleLeft) ?? horizontalPadding
        let verticalMarginsVersion = try container.decodeIfPresent(Int.self, forKey: .widgetVerticalMarginsVersion) ?? 1
        let rawWidgetBottom = try container.decodeIfPresent(Double.self, forKey: .widgetBottom)
        let rawWidgetTitleTop = try container.decodeIfPresent(Double.self, forKey: .widgetTitleTop)
        let widgetBottom: Double
        let widgetTitleTop: Double
        if verticalMarginsVersion < Self.currentWidgetVerticalMarginsVersion {
            if rawWidgetBottom == nil && rawWidgetTitleTop == nil {
                widgetBottom = 0
                widgetTitleTop = 0
                migrationTracker?.didBackfillLegacyFields = true
            } else if let safeArea = (decoder.userInfo[Self.migrationSafeAreaUserInfoKey] as? UIEdgeInsets)
                ?? ReaderViewportLayout.currentWindowSafeAreaInsetsIfAvailable() {
                widgetBottom = rawWidgetBottom.map {
                    ReaderViewportLayout.migratedLegacyWidgetBottom($0, safeAreaBottom: safeArea.bottom)
                } ?? 0
                widgetTitleTop = rawWidgetTitleTop.map {
                    ReaderViewportLayout.migratedLegacyWidgetTitleTop($0, safeAreaTop: safeArea.top)
                } ?? 0
                migrationTracker?.didBackfillLegacyFields = true
            } else {
                widgetBottom = ReaderTypographyLimits.clampedWidgetOffset(
                    rawWidgetBottom ?? 0,
                    to: ReaderTypographyLimits.widgetBottom
                )
                widgetTitleTop = ReaderTypographyLimits.clampedWidgetOffset(
                    rawWidgetTitleTop ?? 0,
                    to: ReaderTypographyLimits.widgetTitleTop
                )
                migrationTracker?.hasDeferredVerticalWidgetMigration = true
            }
        } else {
            widgetBottom = ReaderTypographyLimits.clampedWidgetOffset(
                rawWidgetBottom ?? 0,
                to: ReaderTypographyLimits.widgetBottom
            )
            widgetTitleTop = ReaderTypographyLimits.clampedWidgetOffset(
                rawWidgetTitleTop ?? 0,
                to: ReaderTypographyLimits.widgetTitleTop
            )
        }
        let headIndentCharacters = try container.decodeIfPresent(Double.self, forKey: .headIndentCharacters) ?? 2
        let fontWeight = try container.decodeIfPresent(Double.self, forKey: .fontWeight) ?? 0
        let wordSpacing = try container.decodeIfPresent(Double.self, forKey: .wordSpacing) ?? 0
        let paragraphSpacing = try container.decodeIfPresent(Double.self, forKey: .paragraphSpacing) ?? 14
        let titleWordSpacing = try container.decodeIfPresent(Double.self, forKey: .titleWordSpacing) ?? 0
        let titleLineSpacing = try container.decodeIfPresent(Double.self, forKey: .titleLineSpacing) ?? 10
        let rawTitleTopSpacing = try container.decodeIfPresent(Double.self, forKey: .titleTopSpacing)
        let rawTitleBottomSpacing = try container.decodeIfPresent(Double.self, forKey: .titleBottomSpacing)
        let legacyTitleParagraphSpacing = try container.decodeIfPresent(Double.self, forKey: .titleParagraphSpacing)
        if rawTitleTopSpacing == nil || rawTitleBottomSpacing == nil {
            migrationTracker?.didBackfillLegacyFields = true
        }
        let titleTopSpacing = ReaderTypographyLimits.clampedWidgetOffset(
            rawTitleTopSpacing ?? ReaderTypographyLimits.defaultTitleTopSpacing,
            to: ReaderTypographyLimits.titleTopSpacingInput
        )
        let titleBottomSpacing = ReaderTypographyLimits.clamped(
            rawTitleBottomSpacing ?? legacyTitleParagraphSpacing ?? ReaderTypographyLimits.defaultTitleBottomSpacing,
            to: ReaderTypographyLimits.titleSpacingInput
        )
        let titleFontWeight = try container.decodeIfPresent(Double.self, forKey: .titleFontWeight) ?? 3
        let titleFontSizeOffset = try container.decodeIfPresent(Double.self, forKey: .titleFontSizeOffset) ?? 1
        let rawTitleAlignment = try decodeLegacyField(Int.self, forKey: .titleAlignmentRaw) {
            legacy?.titleAlignmentRaw ?? 0
        }
        let titleAlignmentRaw = min(max(rawTitleAlignment, 0), 2)
        let rawTypesetStyle = try decodeLegacyField(Int.self, forKey: .typesetStyleRaw) {
            legacy?.typesetStyleRaw ?? ReaderTypesetStyle.classic.rawValue
        }
        let typesetStyleRaw = (ReaderTypesetStyle(rawValue: rawTypesetStyle) ?? .classic).rawValue
        // 旧版 6 个开关：仅在快照没有 pageInfoBars 时作为迁移来源；存在槽位配置时以槽位为准。
        let legacyShowChapterTitle = try decodeLegacyField(Bool.self, forKey: .showChapterTitle) {
            legacy?.showChapterTitle ?? true
        }
        let legacyShowChapterProgress = try decodeLegacyField(Bool.self, forKey: .showChapterProgress) {
            legacy?.showChapterProgress ?? true
        }
        let legacyShowBookProgress = try decodeLegacyField(Bool.self, forKey: .showBookProgress) {
            legacy?.showBookProgress ?? false
        }
        let legacyShowTime = try decodeLegacyField(Bool.self, forKey: .showTime) {
            legacy?.showTime ?? false
        }
        let legacyShowBatteryView = try decodeLegacyField(Bool.self, forKey: .showBatteryView) {
            legacy?.showBatteryView ?? false
        }
        let legacyShowBatteryLabel = try decodeLegacyField(Bool.self, forKey: .showBatteryLabel) {
            legacy?.showBatteryLabel ?? false
        }
        let rawHeaderFontSize = try decodeLegacyField(Double.self, forKey: .headerFontSize) {
            legacy?.headerFontSize ?? 12
        }
        let rawHeaderFontWeight = try decodeLegacyField(Double.self, forKey: .headerFontWeight) {
            legacy?.headerFontWeight ?? 0
        }
        let decodedHeader = ReaderPageHeaderStyle(
            fontSize: rawHeaderFontSize,
            fontWeight: rawHeaderFontWeight
        )
        let rawFooterFontSize = try decodeLegacyField(Double.self, forKey: .footerFontSize) {
            legacy?.footerFontSize ?? ReaderPageFooterStyle.defaultFontSize
        }
        let rawFooterFontWeight = try decodeLegacyField(Double.self, forKey: .footerFontWeight) {
            legacy?.footerFontWeight ?? ReaderPageFooterStyle.defaultFontWeight
        }
        let decodedFooter = ReaderPageFooterStyle(
            fontSize: rawFooterFontSize,
            fontWeight: rawFooterFontWeight
        )
        let headerHorizontalFollowsBody = try decodeLegacyField(Bool.self, forKey: .headerHorizontalFollowsBody) {
            abs(widgetTitleLeft - horizontalPadding) < 0.01
        }
        let footerHorizontalFollowsBody = try decodeLegacyField(Bool.self, forKey: .footerHorizontalFollowsBody) {
            abs(widgetLeft - horizontalPadding) < 0.01 && abs(widgetRight - horizontalPadding) < 0.01
        }
        let headerVerticalFollowsBody = (((try? container.decodeIfPresent(Bool.self, forKey: .headerVerticalFollowsBody)) ?? nil) ?? false)
        let footerVerticalFollowsBody = (((try? container.decodeIfPresent(Bool.self, forKey: .footerVerticalFollowsBody)) ?? nil) ?? false)
        let rawDecodedTitleRight: Double? = (try? container.decodeIfPresent(Double.self, forKey: .widgetTitleRight)) ?? nil
        let widgetTitleRight = ReaderTypographyLimits.clamped(rawDecodedTitleRight ?? widgetTitleLeft, to: ReaderTypographyLimits.widgetHorizontal)
        let rawDecodedTitleBottom: Double? = (try? container.decodeIfPresent(Double.self, forKey: .widgetTitleBottom)) ?? nil
        let widgetTitleBottom = ReaderTypographyLimits.clamped(rawDecodedTitleBottom ?? 0, to: ReaderTypographyLimits.widgetVerticalSpacing)
        let rawDecodedWidgetTop: Double? = (try? container.decodeIfPresent(Double.self, forKey: .widgetTop)) ?? nil
        let widgetTop = ReaderTypographyLimits.clamped(rawDecodedWidgetTop ?? 0, to: ReaderTypographyLimits.widgetVerticalSpacing)
        let pageInfoBars: ReaderPageInfoBars
        if let decodedBars = try? container.decodeIfPresent(ReaderPageInfoBars.self, forKey: .pageInfoBars) {
            pageInfoBars = decodedBars.normalized()
        } else {
            // 旧数据没有槽位字段：由 6 个旧开关迁移，默认外观与旧版一致
            pageInfoBars = ReaderPageInfoBars(
                legacyShowingChapterTitle: legacyShowChapterTitle,
                showTime: legacyShowTime,
                showBatteryView: legacyShowBatteryView,
                showBatteryLabel: legacyShowBatteryLabel,
                showChapterProgress: legacyShowChapterProgress,
                showBookProgress: legacyShowBookProgress
            )
        }
        self.init(
            fontName: fontName,
            fontSize: fontSize,
            layoutPresetID: layoutPresetID,
            alignmentRaw: alignmentRaw,
            lineSpacing: lineSpacing,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            topMargin: topMargin,
            bottomMargin: bottomMargin,
            widgetLeft: widgetLeft,
            widgetRight: widgetRight,
            widgetBottom: widgetBottom,
            widgetTitleLeft: widgetTitleLeft,
            widgetTitleTop: widgetTitleTop,
            widgetTitleRight: widgetTitleRight,
            widgetTitleBottom: widgetTitleBottom,
            widgetTop: widgetTop,
            headIndentCharacters: headIndentCharacters,
            fontWeight: fontWeight,
            wordSpacing: wordSpacing,
            paragraphSpacing: paragraphSpacing,
            titleWordSpacing: titleWordSpacing,
            titleLineSpacing: titleLineSpacing,
            titleTopSpacing: titleTopSpacing,
            titleBottomSpacing: titleBottomSpacing,
            titleFontWeight: titleFontWeight,
            titleFontSizeOffset: titleFontSizeOffset,
            titleAlignmentRaw: titleAlignmentRaw,
            typesetStyleRaw: typesetStyleRaw,
            showChapterTitle: legacyShowChapterTitle,
            showChapterProgress: legacyShowChapterProgress,
            showBookProgress: legacyShowBookProgress,
            showTime: legacyShowTime,
            showBatteryView: legacyShowBatteryView,
            showBatteryLabel: legacyShowBatteryLabel,
            headerFontSize: decodedHeader.fontSize,
            headerFontWeight: decodedHeader.fontWeight,
            footerFontSize: decodedFooter.fontSize,
            footerFontWeight: decodedFooter.fontWeight,
            headerHorizontalFollowsBody: headerHorizontalFollowsBody,
            footerHorizontalFollowsBody: footerHorizontalFollowsBody,
            headerVerticalFollowsBody: headerVerticalFollowsBody,
            footerVerticalFollowsBody: footerVerticalFollowsBody,
            pageInfoBars: pageInfoBars
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fontName, forKey: .fontName)
        try container.encode(fontSize, forKey: .fontSize)
        try container.encode(layoutPresetID, forKey: .layoutPresetID)
        try container.encode(alignmentRaw, forKey: .alignmentRaw)
        try container.encode(lineSpacing, forKey: .lineSpacing)
        try container.encode(horizontalPadding, forKey: .horizontalPadding)
        try container.encode(verticalPadding, forKey: .verticalPadding)
        try container.encode(topMargin, forKey: .topMargin)
        try container.encode(bottomMargin, forKey: .bottomMargin)
        try container.encode(widgetLeft, forKey: .widgetLeft)
        try container.encode(widgetRight, forKey: .widgetRight)
        try container.encode(widgetBottom, forKey: .widgetBottom)
        try container.encode(widgetTitleLeft, forKey: .widgetTitleLeft)
        try container.encode(widgetTitleTop, forKey: .widgetTitleTop)
        try container.encode(widgetTitleRight, forKey: .widgetTitleRight)
        try container.encode(widgetTitleBottom, forKey: .widgetTitleBottom)
        try container.encode(widgetTop, forKey: .widgetTop)
        try container.encode(headIndentCharacters, forKey: .headIndentCharacters)
        try container.encode(fontWeight, forKey: .fontWeight)
        try container.encode(wordSpacing, forKey: .wordSpacing)
        try container.encode(paragraphSpacing, forKey: .paragraphSpacing)
        try container.encode(titleWordSpacing, forKey: .titleWordSpacing)
        try container.encode(titleLineSpacing, forKey: .titleLineSpacing)
        try container.encode(titleTopSpacing, forKey: .titleTopSpacing)
        try container.encode(titleBottomSpacing, forKey: .titleBottomSpacing)
        try container.encode(titleFontWeight, forKey: .titleFontWeight)
        try container.encode(titleFontSizeOffset, forKey: .titleFontSizeOffset)
        try container.encode(titleAlignmentRaw, forKey: .titleAlignmentRaw)
        try container.encode(typesetStyleRaw, forKey: .typesetStyleRaw)
        try container.encode(showChapterTitle, forKey: .showChapterTitle)
        try container.encode(showChapterProgress, forKey: .showChapterProgress)
        try container.encode(showBookProgress, forKey: .showBookProgress)
        try container.encode(showTime, forKey: .showTime)
        try container.encode(showBatteryView, forKey: .showBatteryView)
        try container.encode(showBatteryLabel, forKey: .showBatteryLabel)
        try container.encode(headerFontSize, forKey: .headerFontSize)
        try container.encode(headerFontWeight, forKey: .headerFontWeight)
        try container.encode(footerFontSize, forKey: .footerFontSize)
        try container.encode(footerFontWeight, forKey: .footerFontWeight)
        try container.encode(headerHorizontalFollowsBody, forKey: .headerHorizontalFollowsBody)
        try container.encode(footerHorizontalFollowsBody, forKey: .footerHorizontalFollowsBody)
        try container.encode(headerVerticalFollowsBody, forKey: .headerVerticalFollowsBody)
        try container.encode(footerVerticalFollowsBody, forKey: .footerVerticalFollowsBody)
        try container.encode(pageInfoBars, forKey: .pageInfoBars)
        try container.encode(Self.currentWidgetVerticalMarginsVersion, forKey: .widgetVerticalMarginsVersion)
    }

    var effectiveWidgetTitleLeft: Double {
        headerHorizontalFollowsBody ? horizontalPadding : widgetTitleLeft
    }

    var effectiveWidgetTitleRight: Double {
        headerHorizontalFollowsBody ? horizontalPadding : widgetTitleRight
    }

    /// 页眉 / 页脚上下边距：开启「上下边距跟随正文」时分别取正文的上/下边距。
    var effectiveWidgetTitleTop: Double {
        headerVerticalFollowsBody ? topMargin : widgetTitleTop
    }

    var effectiveWidgetTitleBottom: Double {
        headerVerticalFollowsBody ? bottomMargin : widgetTitleBottom
    }

    var effectiveWidgetTop: Double {
        footerVerticalFollowsBody ? topMargin : widgetTop
    }

    var effectiveWidgetBottom: Double {
        footerVerticalFollowsBody ? bottomMargin : widgetBottom
    }

    var effectiveWidgetLeft: Double {
        footerHorizontalFollowsBody ? horizontalPadding : widgetLeft
    }

    var effectiveWidgetRight: Double {
        footerHorizontalFollowsBody ? horizontalPadding : widgetRight
    }

    var headerStyle: ReaderPageHeaderStyle {
        ReaderPageHeaderStyle(fontSize: headerFontSize, fontWeight: headerFontWeight)
    }

    var footerStyle: ReaderPageFooterStyle {
        ReaderPageFooterStyle(fontSize: footerFontSize, fontWeight: footerFontWeight)
    }

    var pageInfoVisibility: ReaderPageInfoVisibility {
        ReaderPageInfoVisibility(
            showChapterTitle: showChapterTitle,
            showChapterProgress: showChapterProgress,
            showBookProgress: showBookProgress,
            showTime: showTime,
            showBattery: showBatteryView,
            showBatteryLevel: showBatteryLabel,
            headerStyle: headerStyle,
            footerStyle: footerStyle,
            pageInfoBars: pageInfoBars
        )
    }

    var widgetInsets: ReaderPageWidgetInsets {
        ReaderPageWidgetInsets(
            left: CGFloat(effectiveWidgetLeft),
            right: CGFloat(effectiveWidgetRight),
            bottom: CGFloat(effectiveWidgetBottom),
            titleLeft: CGFloat(effectiveWidgetTitleLeft),
            titleTop: CGFloat(effectiveWidgetTitleTop),
            titleRight: CGFloat(effectiveWidgetTitleRight),
            titleBottom: CGFloat(effectiveWidgetTitleBottom),
            top: CGFloat(effectiveWidgetTop)
        )
    }

    var typesetStyle: ReaderTypesetStyle {
        ReaderTypesetStyle(rawValue: typesetStyleRaw) ?? .classic
    }

    var typographySettings: ReaderTypographySettings {
        ReaderTypographySettings(
            headIndentCharacters: headIndentCharacters,
            fontWeight: fontWeight,
            wordSpacing: wordSpacing,
            paragraphSpacing: paragraphSpacing,
            titleWordSpacing: titleWordSpacing,
            titleLineSpacing: titleLineSpacing,
            titleTopSpacing: titleTopSpacing,
            titleBottomSpacing: titleBottomSpacing,
            titleFontWeight: titleFontWeight,
            titleFontSizeOffset: titleFontSizeOffset,
            titleAlignmentRaw: titleAlignmentRaw
        )
    }

    static func normalizedPresetID(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default1" : raw
    }

    func validated() -> ReaderLayoutPreferences {
        ReaderLayoutPreferences(
            snapshot: toSnapshot().validated(),
            fontName: fontName,
            layoutPresetID: Self.normalizedPresetID(layoutPresetID)
        )
    }

    func toSnapshot() -> ReaderLayoutSnapshot {
        ReaderLayoutSnapshot(from: self)
    }
}

enum ReaderLayoutEditScopeToken: Equatable, Sendable {
    case standard
    case global
    case book(bookID: String)
}

struct ReaderLayoutEditSession: Equatable, Sendable {
    let scopeToken: ReaderLayoutEditScopeToken
    let scopeBadgeText: String
    let forceStandard: Bool
    let initialLayout: ReaderLayoutPreferences
    var draft: ReaderLayoutPreferences

    var hasUnsavedChanges: Bool {
        draft != initialLayout
    }
}

@MainActor
final class ReaderPreferencesStore: ObservableObject {
    nonisolated static let readerTutorialNeverShowKey = "reader.tutorial.never.show"
    nonisolated static let followsSystemReduceMotionKey = "reader.page.turn.followSystemReduceMotion"
    nonisolated static let themeIndexStorageKey = "reader.theme.index"
    nonisolated static let previousThemeIndexStorageKey = "reader.theme.previousIndex"
    nonisolated static let preferredNightThemeStorageKey = "reader.theme.preferredNightIndex"
    nonisolated static let appearanceModeStorageKey = "reader.appearance.mode"
    nonisolated static let dayThemeIndexStorageKey = "reader.appearance.dayTheme"
    nonisolated static let nightThemeIndexStorageKey = "reader.appearance.nightTheme"
    nonisolated static let dayThemeCustomIDStorageKey = "reader.appearance.dayThemeCustomID"
    nonisolated static let nightThemeCustomIDStorageKey = "reader.appearance.nightThemeCustomID"
    nonisolated static let wallpaperIndexStorageKey = "reader.wallpaper.index"
    nonisolated static let wallpaperCustomIDStorageKey = "reader.wallpaper.customID"
    /// 新版默认壁纸槽的显式版本标记（1）：存在即表示壁纸槽已明确落盘，缺少 `reader.wallpaper.index` 表示无壁纸。
    nonisolated static let wallpaperVersionStorageKey = "reader.wallpaper.version"
    nonisolated static let legacyAutoDarkModeStorageKey = "tr_autoDarkModel"
    nonisolated static let globalAppearanceStorageKey = "reader.globalAppearance"
    nonisolated static let bookAppearanceStoragePrefix = "reader.bookAppearance."
    nonisolated static let widgetVerticalMarginsAreRelativeKey = "reader.layout.widgetVerticalMarginsAreRelative.v1"
    nonisolated static let widgetTitleTopKey = "reader.layout.widgetTitleTop"
    nonisolated static let widgetBottomKey = "reader.layout.widgetBottom"
    private static let dialogueHighlightDidChange = Notification.Name("reader.dialogueHighlight.didChange")
    private nonisolated static let standardLayoutReloaded = Notification.Name("reader.standardLayout.didReload")

    private enum Key {
        static let themeIndex = "reader.theme.index"
        static let previousThemeIndex = "reader.theme.previousIndex"
        static let preferredNightTheme = "reader.theme.preferredNightIndex"
        static let appearanceMode = "reader.appearance.mode"
        static let dayThemeIndex = "reader.appearance.dayTheme"
        static let nightThemeIndex = "reader.appearance.nightTheme"
        static let dayThemeCustomID = "reader.appearance.dayThemeCustomID"
        static let nightThemeCustomID = "reader.appearance.nightThemeCustomID"
        static let wallpaperIndex = "reader.wallpaper.index"
        static let wallpaperCustomID = "reader.wallpaper.customID"
        static let wallpaperVersion = "reader.wallpaper.version"
        static let fontName = "tr_fontName"
        static let fontSize = "tr_fontSize"
        static let lineSpacing = "reader.line.spacing"
        static let layoutPresetID = "reader.layout.presetID"
        static let topMargin = "reader.layout.topMargin"
        static let bottomMargin = "reader.layout.bottomMargin"
        static let marginsAreExtraSpace = "reader.layout.marginsAreExtraSpace.v1"
        static let widgetVerticalMarginsAreRelative = ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey
        static let widgetLeft = "reader.layout.widgetLeft"
        static let widgetRight = "reader.layout.widgetRight"
        static let widgetBottom = ReaderPreferencesStore.widgetBottomKey
        static let widgetTitleLeft = "reader.layout.widgetTitleLeft"
        static let widgetTitleTop = ReaderPreferencesStore.widgetTitleTopKey
        static let widgetTitleRight = "reader.layout.widgetTitleRight"
        static let widgetTitleBottom = "reader.layout.widgetTitleBottom"
        static let widgetTop = "reader.layout.widgetTop"
        static let headerHorizontalFollowsBody = "reader.layout.headerHorizontalFollowsBody"
        static let footerHorizontalFollowsBody = "reader.layout.footerHorizontalFollowsBody"
        static let headerVerticalFollowsBody = "reader.layout.headerVerticalFollowsBody"
        static let footerVerticalFollowsBody = "reader.layout.footerVerticalFollowsBody"
        static let headIndentCharacters = "reader.typography.headIndentCharacters"
        static let fontWeight = "reader.typography.fontWeight"
        static let wordSpacing = "reader.typography.wordSpacing"
        static let paragraphSpacing = "reader.typography.paragraphSpacing"
        static let titleWordSpacing = "reader.typography.titleWordSpacing"
        static let titleLineSpacing = "reader.typography.titleLineSpacing"
        static let titleTopSpacing = "reader.typography.titleTopSpacing"
        static let titleBottomSpacing = "reader.typography.titleBottomSpacing"
        static let legacyTitleParagraphSpacing = "reader.typography.titleParagraphSpacing"
        static let titleFontWeight = "reader.typography.titleFontWeight"
        static let titleFontSizeOffset = "reader.typography.titleFontSizeOffset"
        static let titleAlignmentRaw = "reader.typography.titleAlignment"
        static let horizontalPadding = "reader.padding.horizontal"
        static let verticalPadding = "reader.padding.vertical"
        static let alignmentRaw = "reader.alignment"
        static let typesetStyle = "reader.typeset.style"
        static let fanjianMode = "fanjianZi"
        static let iPadDoubleCol = "tr_iPadDoubleCol"
        static let keepScreenOn = "changLiang"
        static let autoDarkMode = "tr_autoDarkModel"
        static let autoHideHomeIndicator = "tr_autoHomeIndicator"
        static let statusBarStatus = "r_statusBarStatus"
        static let turnPageType = "tr_turnPageType"
        static let pageTurnAnimationEnabled = "reader.page.turn.animation"
        static let followsSystemReduceMotion = ReaderPreferencesStore.followsSystemReduceMotionKey
        static let showTime = "tr_showTime"
        static let showBatteryView = "tr_showBatView"
        static let showBatteryLabel = "tr_showBatLabel"
        static let headerFontSize = "reader.header.fontSize"
        static let headerFontWeight = "reader.header.fontWeight"
        static let footerFontSize = "reader.footer.fontSize"
        static let footerFontWeight = "reader.footer.fontWeight"
        static let showChapterTitle = "tr_showCpTitle"
        static let showChapterProgress = "tr_showProgress"
        static let showBookProgress = "tr_showFProgress"
        static let readerTutorialCompleted = "reader.tutorial.completed"
        static let hapticsEnabled = AppHaptics.userDefaultsKey
        static let globalDialogueHighlight = "reader.dialogueHighlightDefault"
        static let bookDialogueHighlightPrefix = "reader.dialogueHighlight."
        static let globalAppearance = "reader.globalAppearance"
        static let bookAppearancePrefix = "reader.bookAppearance."
        /// 页眉 / 页脚四槽位模块配置（JSON Data）；旧 6 个布尔键继续同步写入以兼容导入导出。
        static let pageInfoBars = "reader.pageInfo.bars"
    }

    private let defaults: UserDefaults
    @Published private(set) var dialogueHighlightRevision = 0
    private var dialogueHighlightObserver: NSObjectProtocol?
    private var standardLayoutReloadObserver: NSObjectProtocol?
    private var configTransferImportObserver: NSObjectProtocol?
    private var configTransferResetObserver: NSObjectProtocol?

    var globalDialogueHighlight: ReaderDialogueHighlightSettings {
        storedDialogueHighlight(forKey: Key.globalDialogueHighlight) ?? .init()
    }

    func dialogueHighlight(for bookID: String) -> ReaderDialogueHighlightSettings {
        storedDialogueHighlight(forKey: Key.bookDialogueHighlightPrefix + bookID) ?? globalDialogueHighlight
    }

    func effectiveDialogueHighlight(for bookID: String, allowed: Bool) -> ReaderDialogueHighlightSettings {
        allowed ? dialogueHighlight(for: bookID) : .init()
    }

    func hasDialogueHighlightOverride(for bookID: String) -> Bool {
        storedDialogueHighlight(forKey: Key.bookDialogueHighlightPrefix + bookID) != nil
    }

    func setGlobalDialogueHighlight(_ settings: ReaderDialogueHighlightSettings) {
        saveDialogueHighlight(settings, forKey: Key.globalDialogueHighlight)
    }

    func setDialogueHighlight(_ settings: ReaderDialogueHighlightSettings, for bookID: String) {
        saveDialogueHighlight(settings, forKey: Key.bookDialogueHighlightPrefix + bookID)
    }

    func clearDialogueHighlightOverride(for bookID: String) {
        let key = Key.bookDialogueHighlightPrefix + bookID
        guard defaults.object(forKey: key) != nil else { return }
        defaults.removeObject(forKey: key)
        notifyDialogueHighlightChange()
    }

    /// A source switch changes the online book ID. Preserve the current book's
    /// choice, without replacing an explicit choice already saved for the target.
    func inheritDialogueHighlight(from oldBookID: String, to newBookID: String) {
        guard !oldBookID.isEmpty, !newBookID.isEmpty, oldBookID != newBookID,
              let settings = storedDialogueHighlight(forKey: Key.bookDialogueHighlightPrefix + oldBookID),
              !hasDialogueHighlightOverride(for: newBookID) else { return }
        setDialogueHighlight(settings, for: newBookID)
    }

    private func storedDialogueHighlight(forKey key: String) -> ReaderDialogueHighlightSettings? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(ReaderDialogueHighlightSettings.self, from: data)
    }

    private func saveDialogueHighlight(_ settings: ReaderDialogueHighlightSettings, forKey key: String) {
        guard storedDialogueHighlight(forKey: key) != settings,
              let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: key)
        notifyDialogueHighlightChange()
    }

    private func notifyDialogueHighlightChange() {
        NotificationCenter.default.post(name: Self.dialogueHighlightDidChange, object: defaults)
    }

    private struct BookAppearance: Equatable {
        var scope: ReaderBookAppearanceScope
        var saved: ReaderBookAppearanceProfile?
    }

    private enum ActiveAppearanceTarget {
        case book(bookID: String, profile: ReaderBookAppearanceProfile)
        case global(profile: ReaderBookAppearanceProfile)

        var profile: ReaderBookAppearanceProfile {
            switch self {
            case .book(_, let profile), .global(let profile):
                return profile
            }
        }
    }

    private static let bookAppearanceUpdates =
        PassthroughSubject<(defaults: UserDefaults, bookID: String, profile: ReaderBookAppearanceProfile), Never>()
    static let globalAppearanceUpdates =
        PassthroughSubject<(defaults: UserDefaults, profile: ReaderBookAppearanceProfile?), Never>()
    private static let themeRemovedUpdates =
        PassthroughSubject<(defaults: UserDefaults, removedIndex: Int, fallbackIndex: Int), Never>()
    private let bookAppearanceGate: PremiumGate?
    private var bookAppearanceAccessObservation: AnyCancellable?
    private var bookAppearanceUpdatesObservation: AnyCancellable?
    private var globalAppearanceUpdatesObservation: AnyCancellable?
    private var themeRemovedUpdatesObservation: AnyCancellable?
    @Published private var allowsBookAppearance: Bool
    @Published private var globalAppearance: ReaderBookAppearanceProfile?
    @Published private var bookAppearance: BookAppearance?
    @Published private var standardLayout: ReaderLayoutPreferences
    @Published private(set) var isAdjustingTypography = false
    private var isSyncingStandardPreferences = false
    private var fontObserver: NSObjectProtocol?

    /// 全局昼夜方案是否已开启（无论当前是否绑定了具体书籍，供设置页与全局开关使用）。
    var hasEnabledGlobalAppearance: Bool {
        allowsBookAppearance
            && bookAppearanceGate?.allows(.readerBookAppearance) != false
            && globalAppearance?.enabled == true
    }

    /// 仅当当前阅读器绑定了书籍作用域时，才按三层优先级生效：单书独立方案 > 全局昼夜方案 > 默认阅读设置。
    /// 未绑定书籍作用域（如 PDF 原版、EPUB 原版）时返回 nil，完全与全局小说方案隔离。
    private var activeAppearanceTarget: ActiveAppearanceTarget? {
        guard allowsBookAppearance,
              bookAppearanceGate?.allows(.readerBookAppearance) != false,
              let bookAppearance else { return nil }
        if let saved = bookAppearance.saved, saved.enabled {
            return .book(bookID: bookAppearance.scope.bookID, profile: saved)
        }
        if let global = globalAppearance, global.enabled {
            return .global(profile: global)
        }
        return nil
    }

    private var activeBookAppearance: ReaderBookAppearanceProfile? {
        activeAppearanceTarget?.profile
    }

    var bookAppearanceIsDark: Bool? {
        guard let target = activeAppearanceTarget else { return nil }
        let systemIsDark = bookAppearance?.scope.systemIsDark ?? false
        return target.profile.mode.isDark(systemIsDark: systemIsDark)
    }

    private var bookAppearanceVariant: ReaderBookAppearanceProfile.Variant? {
        guard let bookAppearanceIsDark else { return nil }
        return activeBookAppearance?[bookAppearanceIsDark]
    }

    private var layout: ReaderLayoutPreferences { activeBookAppearance?.unifiedLayout ?? standardLayout }
    var currentLayoutPreferences: ReaderLayoutPreferences { layout }
    var effectiveWidgetTitleLeft: Double { layout.effectiveWidgetTitleLeft }
    var effectiveWidgetLeft: Double { layout.effectiveWidgetLeft }
    var effectiveWidgetRight: Double { layout.effectiveWidgetRight }
    var headerStyle: ReaderPageHeaderStyle { layout.headerStyle }
    var footerStyle: ReaderPageFooterStyle { layout.footerStyle }
    var pageInfoVisibility: ReaderPageInfoVisibility { layout.pageInfoVisibility }
    var widgetInsets: ReaderPageWidgetInsets { layout.widgetInsets }
    var typographySettings: ReaderTypographySettings { layout.typographySettings }
    var isBookAppearanceAvailable: Bool { bookAppearance != nil }
    var isPerBookAppearanceEnabled: Bool {
        if case .book = activeAppearanceTarget { return true }
        return false
    }
    var isGlobalAppearanceEnabled: Bool {
        if case .global = activeAppearanceTarget { return true }
        return false
    }
    var isBookAppearanceEnabled: Bool { activeAppearanceTarget != nil }
    var appearanceSchemeSummary: String {
        if isPerBookAppearanceEnabled { return String(localized: "仅本书") }
        if isGlobalAppearanceEnabled { return String(localized: "全局方案") }
        return String(localized: "默认")
    }

    var activeEditingScopeLabel: String {
        guard activeAppearanceTarget != nil else {
            return String(localized: "默认设置")
        }
        if isPerBookAppearanceEnabled {
            return String(localized: "仅本书方案")
        }
        return String(localized: "全局方案")
    }

    var activeEditingScopeNotice: String {
        guard activeAppearanceTarget != nil else {
            return String(localized: "当前调整将保存到默认阅读设置。")
        }
        if isPerBookAppearanceEnabled {
            return String(localized: "正在编辑「仅本书方案」，日夜共用同一排版，修改仅对本书生效。")
        }
        return String(localized: "正在编辑「全局方案」，日夜共用同一排版，修改将应用到所有未单独设置的书籍。")
    }

    @Published private(set) var standardAppearanceMode: ReaderDayNightMode {
        didSet {
            guard !isSyncingStandardPreferences else { return }
            persistStandardAppearance()
        }
    }
    @Published private(set) var standardDayThemeIndex: Int {
        didSet {
            guard !isSyncingStandardPreferences else { return }
            persistStandardAppearance()
        }
    }
    @Published private(set) var standardNightThemeIndex: Int {
        didSet {
            guard !isSyncingStandardPreferences else { return }
            persistStandardAppearance()
        }
    }
    @Published private(set) var standardWallpaperIndex: Int? {
        didSet {
            guard !isSyncingStandardPreferences else { return }
            persistStandardAppearance()
        }
    }
    private var standardDayThemeCustomID: String?
    private var standardNightThemeCustomID: String?
    private var standardWallpaperCustomID: String?

    /// 旧版标准主题索引：读取时返回当前生效的配色主题索引；
    /// 写入时按主题明暗更新对应模式的主题槽并清空壁纸（纯色外观），不改明暗模式。
    var themeIndex: Int {
        get {
            if let variant = bookAppearanceVariant {
                return variant.themeIndex
            }
            return standardAppearanceMode == .night ? standardNightThemeIndex : standardDayThemeIndex
        }
        set {
            let library = ReaderAppearanceLibrary.shared
            let isDark: Bool
            if let theme = library.colorTheme(forAnyBrightness: newValue) {
                isDark = theme.isDark
            } else {
                isDark = ReaderThemeOption.option(forStorageIndex: newValue).isDark
            }
            _ = applyColorThemeSelection(
                index: newValue,
                isDark: isDark,
                customID: library.customThemeID(for: newValue)
            )
        }
    }

    private func persistStandardAppearance() {
        Self.writeStandardAppearanceSlots(
            mode: standardAppearanceMode,
            dayThemeIndex: standardDayThemeIndex,
            nightThemeIndex: standardNightThemeIndex,
            dayCustomID: standardDayThemeCustomID,
            nightCustomID: standardNightThemeCustomID,
            wallpaperIndex: standardWallpaperIndex,
            wallpaperCustomID: standardWallpaperCustomID,
            in: defaults
        )
    }

    /// 壁纸槽单独变更（选择/清除壁纸）只重写壁纸键与版本标记，不触碰配色槽与旧版镜像键；
    /// 但旧版单主题键设备尚未落盘完整新槽时，先物化完整外观槽，避免只写版本标记导致半迁移。
    private func persistStandardAppearanceWallpaper() {
        guard Self.hasMaterializedStandardAppearanceSlots(in: defaults) else {
            persistStandardAppearance()
            return
        }
        Self.writeStandardWallpaperSlot(index: standardWallpaperIndex, customID: standardWallpaperCustomID, in: defaults)
    }

    /// 是否已落盘完整的新版外观槽（模式 + 日间 / 夜间配色主题），版本标记单独存在不算。
    private static func hasMaterializedStandardAppearanceSlots(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: appearanceModeStorageKey) != nil
            && defaults.object(forKey: dayThemeIndexStorageKey) != nil
            && defaults.object(forKey: nightThemeIndexStorageKey) != nil
    }
    var fontName: String {
        get { layout.fontName }
        set { updateLayout(\.fontName, value: newValue, key: Key.fontName) }
    }
    var fontSize: Double {
        get { layout.fontSize }
        set { updateLayout(\.fontSize, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.fontSize), key: Key.fontSize) }
    }
    var lineSpacing: Double {
        get { layout.lineSpacing }
        set { updateLayout(\.lineSpacing, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.lineSpacing), key: Key.lineSpacing) }
    }
    var layoutPresetID: String {
        get { layout.layoutPresetID }
        set { updateLayout(\.layoutPresetID, value: newValue, key: Key.layoutPresetID) }
    }
    var topMargin: Double {
        get { layout.topMargin }
        set {
            let clamped = ReaderTypographyLimits.clampedWidgetOffset(newValue, to: ReaderTypographyLimits.topMargin)
            updateLayout(\.topMargin, value: clamped, key: Key.topMargin)
        }
    }
    var bottomMargin: Double {
        get { layout.bottomMargin }
        set {
            let clamped = ReaderTypographyLimits.clampedWidgetOffset(newValue, to: ReaderTypographyLimits.bottomMargin)
            updateLayout(\.bottomMargin, value: clamped, key: Key.bottomMargin)
        }
    }
    var widgetLeft: Double {
        get { layout.widgetLeft }
        set { updateLayout(\.widgetLeft, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.widgetHorizontal), key: Key.widgetLeft) }
    }
    var widgetRight: Double {
        get { layout.widgetRight }
        set { updateLayout(\.widgetRight, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.widgetHorizontal), key: Key.widgetRight) }
    }
    var widgetBottom: Double {
        get { layout.widgetBottom }
        set { updateLayout(\.widgetBottom, value: ReaderTypographyLimits.clampedWidgetOffset(newValue, to: ReaderTypographyLimits.widgetBottom), key: Key.widgetBottom) }
    }
    var widgetTitleLeft: Double {
        get { layout.widgetTitleLeft }
        set { updateLayout(\.widgetTitleLeft, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.widgetHorizontal), key: Key.widgetTitleLeft) }
    }
    var widgetTitleTop: Double {
        get { layout.widgetTitleTop }
        set { updateLayout(\.widgetTitleTop, value: ReaderTypographyLimits.clampedWidgetOffset(newValue, to: ReaderTypographyLimits.widgetTitleTop), key: Key.widgetTitleTop) }
    }
    var widgetTitleRight: Double {
        get { layout.widgetTitleRight }
        set { updateLayout(\.widgetTitleRight, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.widgetHorizontal), key: Key.widgetTitleRight) }
    }
    var widgetTitleBottom: Double {
        get { layout.widgetTitleBottom }
        set { updateLayout(\.widgetTitleBottom, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.widgetVerticalSpacing), key: Key.widgetTitleBottom) }
    }
    var widgetTop: Double {
        get { layout.widgetTop }
        set { updateLayout(\.widgetTop, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.widgetVerticalSpacing), key: Key.widgetTop) }
    }
    var headIndentCharacters: Double {
        get { layout.headIndentCharacters }
        set { updateLayout(\.headIndentCharacters, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.headIndentCharacters), key: Key.headIndentCharacters) }
    }
    var fontWeight: Double {
        get { layout.fontWeight }
        set { updateLayout(\.fontWeight, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.fontWeight), key: Key.fontWeight) }
    }
    var wordSpacing: Double {
        get { layout.wordSpacing }
        set { updateLayout(\.wordSpacing, value: ReaderTypographyLimits.clampedOneDecimal(newValue, to: ReaderTypographyLimits.wordSpacing), key: Key.wordSpacing) }
    }
    var paragraphSpacing: Double {
        get { layout.paragraphSpacing }
        set { updateLayout(\.paragraphSpacing, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.paragraphSpacing), key: Key.paragraphSpacing) }
    }
    var titleWordSpacing: Double {
        get { layout.titleWordSpacing }
        set { updateLayout(\.titleWordSpacing, value: ReaderTypographyLimits.clampedOneDecimal(newValue, to: ReaderTypographyLimits.wordSpacing), key: Key.titleWordSpacing) }
    }
    var titleLineSpacing: Double {
        get { layout.titleLineSpacing }
        set { updateLayout(\.titleLineSpacing, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.titleLineSpacing), key: Key.titleLineSpacing) }
    }
    var titleTopSpacing: Double {
        get { layout.titleTopSpacing }
        set {
            let clamped = ReaderTypographyLimits.clampedWidgetOffset(newValue, to: ReaderTypographyLimits.titleTopSpacingInput)
            updateLayout(\.titleTopSpacing, value: clamped, key: Key.titleTopSpacing)
        }
    }
    var titleBottomSpacing: Double {
        get { layout.titleBottomSpacing }
        set {
            let clamped = ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.titleSpacingInput)
            updateLayout(\.titleBottomSpacing, value: clamped, key: Key.titleBottomSpacing)
        }
    }
    var titleFontWeight: Double {
        get { layout.titleFontWeight }
        set { updateLayout(\.titleFontWeight, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.titleFontWeight), key: Key.titleFontWeight) }
    }
    var titleFontSizeOffset: Double {
        get { layout.titleFontSizeOffset }
        set { updateLayout(\.titleFontSizeOffset, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.titleFontSizeOffset), key: Key.titleFontSizeOffset) }
    }
    var horizontalPadding: Double {
        get { layout.horizontalPadding }
        set {
            let clamped = ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.horizontalPadding)
            updateLayout(\.horizontalPadding, value: clamped, key: Key.horizontalPadding)
        }
    }
    var verticalPadding: Double {
        get { layout.verticalPadding }
        set { updateLayout(\.verticalPadding, value: newValue, key: Key.verticalPadding) }
    }
    var alignmentRaw: Int {
        get { layout.alignmentRaw }
        set { updateLayout(\.alignmentRaw, value: min(max(newValue, 0), 3), key: Key.alignmentRaw) }
    }
    /// 章首标题对齐：0 靠左、1 居中、2 靠右。
    var titleAlignmentRaw: Int {
        get { layout.titleAlignmentRaw }
        set { updateLayout(\.titleAlignmentRaw, value: min(max(newValue, 0), 2), key: Key.titleAlignmentRaw) }
    }
    /// 正文排版算法（经典 / 精排）。随当前编辑作用域保存。
    var typesetStyle: ReaderTypesetStyle {
        get { layout.typesetStyle }
        set { updateLayout(\.typesetStyleRaw, value: newValue.rawValue, key: Key.typesetStyle) }
    }
    var headerHorizontalFollowsBody: Bool {
        get { layout.headerHorizontalFollowsBody }
        set { updateLayout(\.headerHorizontalFollowsBody, value: newValue, key: Key.headerHorizontalFollowsBody) }
    }
    var footerHorizontalFollowsBody: Bool {
        get { layout.footerHorizontalFollowsBody }
        set { updateLayout(\.footerHorizontalFollowsBody, value: newValue, key: Key.footerHorizontalFollowsBody) }
    }

    var headerVerticalFollowsBody: Bool {
        get { layout.headerVerticalFollowsBody }
        set { updateLayout(\.headerVerticalFollowsBody, value: newValue, key: Key.headerVerticalFollowsBody) }
    }

    var footerVerticalFollowsBody: Bool {
        get { layout.footerVerticalFollowsBody }
        set { updateLayout(\.footerVerticalFollowsBody, value: newValue, key: Key.footerVerticalFollowsBody) }
    }
    @Published var fanjianMode: Int { didSet { defaults.set(fanjianMode, forKey: Key.fanjianMode) } }
    @Published var iPadDoubleCol: Bool { didSet { defaults.set(iPadDoubleCol, forKey: Key.iPadDoubleCol) } }
    @Published var keepScreenOn: Bool { didSet { defaults.set(keepScreenOn, forKey: Key.keepScreenOn) } }
    @Published private(set) var sessionAppearanceOverride: ColorScheme?
    /// 只读快捷判断：当前生效作用域是否处于「跟随系统」。
    var autoDarkMode: Bool { activeAppearanceMode == .system }

    /// 显式切换当前生效作用域的「自动深色（跟随系统）」。关闭时按当前生效明暗锁定为固定 `.night` / `.day`，
    /// 配色主题槽与壁纸保持不变（画面不跳变）：单书 / 全局方案层用已解析的 `bookAppearanceIsDark`，
    /// 默认层用调用方传入的真实系统明暗 `systemIsDark`。
    func setAutoDarkMode(_ enabled: Bool, systemIsDark: Bool) {
        clearSessionAppearanceOverride()
        if let isDark = bookAppearanceIsDark {
            updateBookAppearance { $0.mode = enabled ? .system : (isDark ? .night : .day) }
        } else {
            setStandardAppearanceMode(enabled ? .system : (systemIsDark ? .night : .day))
        }
    }

    /// 当前生效作用域（单书 / 全局方案优先，否则默认设置）的明暗模式。
    var activeAppearanceMode: ReaderDayNightMode {
        activeBookAppearance?.mode.readerDayNightMode ?? standardAppearanceMode
    }

    /// 当前生效作用域完整的独立外观选择，供 `ReaderAppearanceLibrary` 的唯一解析入口消费。
    var activeAppearanceSelection: ReaderAppearanceSelection {
        if let target = activeAppearanceTarget {
            let profile = target.profile
            if profile.wallpaperVersion != nil {
                return ReaderAppearanceSelection(
                    mode: profile.mode.readerDayNightMode,
                    dayThemeIndex: profile.day.themeIndex,
                    nightThemeIndex: profile.night.themeIndex,
                    wallpaperIndex: profile.wallpaperIndex,
                    wallpaperCustomID: profile.wallpaperCustomID,
                    hasExplicitWallpaper: true
                )
            }
            return ReaderAppearanceSelection(
                mode: profile.mode.readerDayNightMode,
                dayThemeIndex: profile.day.themeIndex,
                nightThemeIndex: profile.night.themeIndex,
                wallpaperIndex: nil,
                wallpaperCustomID: nil,
                hasExplicitWallpaper: false
            )
        }
        return ReaderAppearanceSelection(
            mode: standardAppearanceMode,
            dayThemeIndex: standardDayThemeIndex,
            nightThemeIndex: standardNightThemeIndex,
            wallpaperIndex: standardWallpaperIndex,
            wallpaperCustomID: standardWallpaperCustomID,
            hasExplicitWallpaper: true
        )
    }

    /// 供「设置 → 文本阅读」页面使用（无具体书籍绑定）：启用全局方案时同步全局方案的 `.system`，否则读写默认设置，互不覆盖。
    var globalOrStandardAutoDarkMode: Bool {
        if hasEnabledGlobalAppearance, let global = globalAppearance {
            return global.mode == .system
        }
        return standardAppearanceMode == .system
    }

    func setGlobalOrStandardAutoDarkMode(_ enabled: Bool, systemIsDark: Bool) {
        clearSessionAppearanceOverride()
        if hasEnabledGlobalAppearance, var global = globalAppearance {
            let nextMode: ReaderBookAppearanceProfile.Mode = enabled ? .system : (systemIsDark ? .night : .day)
            guard global.mode != nextMode else { return }
            global.mode = nextMode
            try? storeGlobalAppearance(global)
        } else {
            setStandardAppearanceMode(enabled ? .system : (systemIsDark ? .night : .day))
        }
    }

    /// 切换日 / 夜：只改明暗模式，配色主题按模式各自记忆，壁纸与排版保持不变。
    /// 跟随系统时仅写入会话覆盖，不修改持久偏好。
    func toggleStandardDayNight() {
        switch standardAppearanceMode {
        case .day: setStandardAppearanceMode(.night)
        case .night: setStandardAppearanceMode(.day)
        // 走到这里的 `.system` 只可能是非跟随路径（PDF 原版图片版面，systemScheme 为 nil），
        // 该场景按日间解析；首次切换应进入夜间，而不是原地写回 `.day` 造成第一次点击无变化。
        case .system: setStandardAppearanceMode(.night)
        }
    }

    /// 在阅读器面板里显式选择 日间 / 夜间 / 跟随系统。
    func setAppearanceMode(_ mode: ReaderDayNightMode) {
        clearSessionAppearanceOverride()
        if activeAppearanceTarget != nil {
            updateBookAppearance { profile in
                self.migratingLegacyProfileIfNeeded(&profile)
                profile.mode = mode.profileMode
            }
        } else {
            setStandardAppearanceMode(mode)
        }
    }

    /// 更新某个明暗模式对应的配色主题槽；默认同时清空壁纸（选择纯色主题 = 纯色外观）。
    @discardableResult
    func applyColorThemeSelection(
        index: Int,
        isDark: Bool,
        customID: String?,
        clearsWallpaper: Bool = true
    ) -> Bool {
        if activeAppearanceTarget != nil {
            guard let currentIsDark = bookAppearanceIsDark, currentIsDark == isDark else { return false }
            updateBookAppearance { profile in
                self.migratingLegacyProfileIfNeeded(&profile)
                profile[isDark].themeIndex = index
                profile[isDark].customThemeID = customID
                if clearsWallpaper {
                    profile.wallpaperIndex = nil
                    profile.wallpaperCustomID = nil
                }
            }
            return true
        }
        if isDark {
            standardNightThemeCustomID = index < 0 ? customID : nil
            if standardNightThemeIndex != index { standardNightThemeIndex = index } else { persistStandardAppearance() }
        } else {
            standardDayThemeCustomID = index < 0 ? customID : nil
            if standardDayThemeIndex != index { standardDayThemeIndex = index } else { persistStandardAppearance() }
        }
        if clearsWallpaper { clearStandardWallpaper() }
        return true
    }

    /// 只改壁纸槽：不改明暗模式、不改日间 / 夜间配色主题。
    @discardableResult
    func applyWallpaperSelection(index: Int?, customID: String?) -> Bool {
        if activeAppearanceTarget != nil {
            updateBookAppearance { profile in
                self.migratingLegacyProfileIfNeeded(&profile)
                profile.wallpaperIndex = index
                profile.wallpaperCustomID = index == nil ? nil : customID
            }
            return true
        }
        standardWallpaperCustomID = index == nil ? nil : customID
        if standardWallpaperIndex != index {
            standardWallpaperIndex = index
        } else {
            persistStandardAppearanceWallpaper()
        }
        return true
    }

    /// 外部（如分享导入的 XMS 主题）写入前，把当前默认外观完整落到新键，避免半迁移状态。
    func materializeStandardAppearanceForExternalWrite() {
        persistStandardAppearance()
    }

    func recordQuickThemeUse(_ storageIndex: Int) {
        ReaderQuickThemeHistory.recordUse(ofStorageIndex: storageIndex, in: defaults)
    }

    private func clearStandardWallpaper() {
        standardWallpaperCustomID = nil
        if standardWallpaperIndex != nil {
            standardWallpaperIndex = nil
        } else {
            persistStandardAppearanceWallpaper()
        }
    }

    private func setStandardAppearanceMode(_ mode: ReaderDayNightMode) {
        if standardAppearanceMode != mode {
            standardAppearanceMode = mode
        } else {
            persistStandardAppearance()
        }
    }

    /// 旧版单书 / 全局方案（没有独立壁纸槽）在首次被新逻辑修改时转成新结构。
    private func migratingLegacyProfileIfNeeded(_ profile: inout ReaderBookAppearanceProfile) {
        guard profile.wallpaperVersion == nil else { return }
        profile = ReaderAppearanceLibrary.shared.migratedProfileForStorage(profile)
    }

    func toggleSessionAppearanceIfFollowingSystem(isDark: Bool) -> Bool {
        guard autoDarkMode else { return false }
        sessionAppearanceOverride = isDark ? .light : .dark
        return true
    }

    func clearSessionAppearanceOverride() {
        if sessionAppearanceOverride != nil { sessionAppearanceOverride = nil }
    }
    @Published var autoHideHomeIndicator: Bool { didSet { defaults.set(autoHideHomeIndicator, forKey: Key.autoHideHomeIndicator) } }
    @Published var statusBarStatus: Int { didSet { defaults.set(statusBarStatus, forKey: Key.statusBarStatus) } }
    @Published var turnPageType: Int { didSet { defaults.set(turnPageType, forKey: Key.turnPageType) } }
    @Published var pageTurnAnimationEnabled: Bool {
        didSet {
            guard !isSyncingStandardPreferences else { return }
            defaults.set(pageTurnAnimationEnabled, forKey: Key.pageTurnAnimationEnabled)
        }
    }
    @Published var followsSystemReduceMotion: Bool {
        didSet {
            guard !isSyncingStandardPreferences else { return }
            defaults.set(followsSystemReduceMotion, forKey: Key.followsSystemReduceMotion)
        }
    }
    var showTime: Bool {
        get { layout.showTime }
        set { updateLayout(\.showTime, value: newValue, key: Key.showTime) }
    }
    var showBatteryView: Bool {
        get { layout.showBatteryView }
        set { updateLayout(\.showBatteryView, value: newValue, key: Key.showBatteryView) }
    }
    var showBatteryLabel: Bool {
        get { layout.showBatteryLabel }
        set { updateLayout(\.showBatteryLabel, value: newValue, key: Key.showBatteryLabel) }
    }
    var headerFontSize: Double {
        get { layout.headerFontSize }
        set { updateLayout(\.headerFontSize, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.headerFontSize), key: Key.headerFontSize) }
    }
    var headerFontWeight: Double {
        get { layout.headerFontWeight }
        set { updateLayout(\.headerFontWeight, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.headerFontWeight), key: Key.headerFontWeight) }
    }
    var footerFontSize: Double {
        get { layout.footerFontSize }
        set { updateLayout(\.footerFontSize, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.footerFontSize), key: Key.footerFontSize) }
    }
    var footerFontWeight: Double {
        get { layout.footerFontWeight }
        set { updateLayout(\.footerFontWeight, value: ReaderTypographyLimits.clamped(newValue, to: ReaderTypographyLimits.footerFontWeight), key: Key.footerFontWeight) }
    }
    var showChapterTitle: Bool {
        get { layout.showChapterTitle }
        set { updateLayout(\.showChapterTitle, value: newValue, key: Key.showChapterTitle) }
    }
    var showChapterProgress: Bool {
        get { layout.showChapterProgress }
        set { updateLayout(\.showChapterProgress, value: newValue, key: Key.showChapterProgress) }
    }
    var showBookProgress: Bool {
        get { layout.showBookProgress }
        set { updateLayout(\.showBookProgress, value: newValue, key: Key.showBookProgress) }
    }
    @Published var readerTutorialCompleted: Bool { didSet { defaults.set(readerTutorialCompleted, forKey: Key.readerTutorialCompleted) } }
    @Published var readerTutorialNeverShow: Bool { didSet { defaults.set(readerTutorialNeverShow, forKey: Self.readerTutorialNeverShowKey) } }
    @Published var hapticsEnabled: Bool {
        didSet {
            defaults.set(hapticsEnabled, forKey: Key.hapticsEnabled)
        }
    }

    init(
        defaults: UserDefaults = .standard,
        premiumGate: PremiumGate? = nil,
        migrationSafeArea: UIEdgeInsets? = nil
    ) {
        _ = ReaderAppearanceLibrary.shared
        self.defaults = defaults
        let bookAppearanceGate = premiumGate ?? PremiumGate.current
        self.bookAppearanceGate = bookAppearanceGate
        allowsBookAppearance = bookAppearanceGate?.allows(.readerBookAppearance) ?? true
        let initialAppearance = Self.resolvedStandardAppearance(from: defaults)
        standardAppearanceMode = initialAppearance.mode
        standardDayThemeIndex = initialAppearance.dayThemeIndex
        standardNightThemeIndex = initialAppearance.nightThemeIndex
        standardDayThemeCustomID = initialAppearance.dayThemeCustomID
        standardNightThemeCustomID = initialAppearance.nightThemeCustomID
        standardWallpaperIndex = initialAppearance.wallpaperIndex
        standardWallpaperCustomID = initialAppearance.wallpaperCustomID
        standardLayout = Self.loadStandardLayout(
            from: defaults,
            deviceClass: Self.defaultDeviceClass,
            migrationSafeArea: migrationSafeArea
        )
        fanjianMode = defaults.integer(forKey: Key.fanjianMode)
        iPadDoubleCol = defaults.bool(forKey: Key.iPadDoubleCol)
        keepScreenOn = defaults.bool(forKey: Key.keepScreenOn)
        autoHideHomeIndicator = defaults.object(forKey: Key.autoHideHomeIndicator) as? Bool ?? true
        statusBarStatus = defaults.integer(forKey: Key.statusBarStatus)
        turnPageType = defaults.object(forKey: Key.turnPageType) as? Int ?? 0
        pageTurnAnimationEnabled = defaults.object(forKey: Key.pageTurnAnimationEnabled) as? Bool ?? true
        followsSystemReduceMotion = defaults.object(forKey: Key.followsSystemReduceMotion) as? Bool ?? true
        readerTutorialCompleted = defaults.bool(forKey: Key.readerTutorialCompleted)
        readerTutorialNeverShow = defaults.bool(forKey: Self.readerTutorialNeverShowKey)
        hapticsEnabled = defaults.object(forKey: Key.hapticsEnabled) as? Bool ?? true

        fontObserver = NotificationCenter.default.addObserver(
            forName: .readerFontDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self else { return }
                let newFont = (notification.userInfo?["fontName"] as? String) ?? self.defaults.string(forKey: Key.fontName) ?? ""
                if self.standardLayout.fontName != newFont {
                    self.standardLayout.fontName = newFont
                }
            }
        }
        dialogueHighlightObserver = NotificationCenter.default.addObserver(
            forName: Self.dialogueHighlightDidChange,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dialogueHighlightRevision &+= 1 }
        }
        standardLayoutReloadObserver = NotificationCenter.default.addObserver(
            forName: Self.standardLayoutReloaded,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncStandardPreferencesFromDefaults() }
        }
        configTransferImportObserver = NotificationCenter.default.addObserver(
            forName: .appConfigurationDidImport,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let targetDefaults = notification.userInfo?[ConfigTransferService.defaultsUserInfoKey] as? UserDefaults
            MainActor.assumeIsolated {
                guard let self, targetDefaults == nil || targetDefaults === self.defaults else { return }
                self.syncPageTurnPreferencesFromDefaults()
            }
        }
        configTransferResetObserver = NotificationCenter.default.addObserver(
            forName: .appConfigurationDidReset,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let targetDefaults = notification.userInfo?[ConfigTransferService.defaultsUserInfoKey] as? UserDefaults
            MainActor.assumeIsolated {
                guard let self, targetDefaults == nil || targetDefaults === self.defaults else { return }
                self.syncPageTurnPreferencesFromDefaults()
            }
        }
        bookAppearanceAccessObservation = bookAppearanceGate?.accessChanges(for: .readerBookAppearance).sink { [weak self] allowed in
            MainActor.assumeIsolated {
                guard let self, self.allowsBookAppearance != allowed else { return }
                self.allowsBookAppearance = allowed
            }
        }
        bookAppearanceUpdatesObservation = Self.bookAppearanceUpdates.sink { [weak self] update in
            guard let self, self.defaults === update.defaults,
                  self.bookAppearance?.scope.bookID == update.bookID,
                  self.bookAppearance?.saved != update.profile else { return }
            self.bookAppearance?.saved = update.profile
        }
        globalAppearance = Self.loadAndMigrateGlobalAppearance(from: defaults, migrationSafeArea: migrationSafeArea)
        globalAppearanceUpdatesObservation = Self.globalAppearanceUpdates.sink { [weak self] update in
            guard let self, self.defaults === update.defaults,
                  self.globalAppearance != update.profile else { return }
            self.globalAppearance = update.profile
        }
        themeRemovedUpdatesObservation = Self.themeRemovedUpdates.sink { [weak self] update in
            guard let self, self.defaults === update.defaults else { return }
            if self.standardDayThemeIndex == update.removedIndex {
                self.standardDayThemeCustomID = nil
                self.standardDayThemeIndex = ReaderColorTheme.dayFallbackIndex
            }
            if self.standardNightThemeIndex == update.removedIndex {
                self.standardNightThemeCustomID = nil
                self.standardNightThemeIndex = ReaderColorTheme.nightFallbackIndex
            }
            if self.standardWallpaperIndex == update.removedIndex {
                self.standardWallpaperCustomID = nil
                self.standardWallpaperIndex = nil
            }
        }
    }

    /// 读取默认作用域的新版外观键；新键尚未写入时，按旧版单主题索引一次性迁移到新结构（不落盘，不覆盖旧键）。
    private static func resolvedStandardAppearance(
        from defaults: UserDefaults
    ) -> (mode: ReaderDayNightMode, dayThemeIndex: Int, nightThemeIndex: Int,
          wallpaperIndex: Int?, wallpaperCustomID: String?,
          dayThemeCustomID: String?, nightThemeCustomID: String?) {
        let storedWallpaper = defaults.object(forKey: Key.wallpaperIndex) as? Int
        let storedWallpaperCustomID = defaults.string(forKey: Key.wallpaperCustomID)
        let hasStoredAppearance = defaults.object(forKey: Key.appearanceMode) != nil
            || defaults.object(forKey: Key.dayThemeIndex) != nil
            || defaults.object(forKey: Key.nightThemeIndex) != nil
        if hasStoredAppearance {
            let mode = defaults.string(forKey: Key.appearanceMode)
                .flatMap(ReaderDayNightMode.init(rawValue:)) ?? .system
            let day = defaults.object(forKey: Key.dayThemeIndex) as? Int
                ?? defaults.object(forKey: Key.themeIndex) as? Int ?? 0
            let night = defaults.object(forKey: Key.nightThemeIndex) as? Int ?? ReaderColorTheme.nightFallbackIndex
            let dayCustomID = day < 0 ? defaults.string(forKey: Key.dayThemeCustomID) : nil
            let nightCustomID = night < 0 ? defaults.string(forKey: Key.nightThemeCustomID) : nil
            return (mode, day, night, storedWallpaper, storedWallpaper == nil ? nil : storedWallpaperCustomID,
                    dayCustomID, nightCustomID)
        }

        // 旧版单一 `reader.theme.index` 迁移：纯色主题归配色槽、整页纸张 / 自定义图片归壁纸槽。
        let legacyIndex = defaults.object(forKey: Key.themeIndex) as? Int ?? 0
        let legacyPrevious = defaults.object(forKey: Key.previousThemeIndex) as? Int
        let legacyPreferredNight = defaults.object(forKey: Key.preferredNightTheme) as? Int
        let autoDark = defaults.object(forKey: Key.autoDarkMode) as? Bool ?? true
        let library = ReaderAppearanceLibrary.shared
        let current = library.legacyClassification(of: legacyIndex)
        let previous = legacyPrevious.map { library.legacyClassification(of: $0) }
        let preferred = legacyPreferredNight.map { library.legacyClassification(of: $0) }

        let mode: ReaderDayNightMode = autoDark ? .system : (current.isDark ? .night : .day)
        let dayTheme: Int
        if let palette = current.paletteIndex, !current.isDark {
            dayTheme = palette
        } else if let previous, !previous.isDark, let palette = previous.paletteIndex {
            dayTheme = palette
        } else {
            dayTheme = ReaderColorTheme.dayFallbackIndex
        }
        let nightTheme: Int
        if let palette = current.paletteIndex, current.isDark {
            nightTheme = palette
        } else if let preferred, preferred.isDark, let palette = preferred.paletteIndex {
            nightTheme = palette
        } else {
            nightTheme = ReaderColorTheme.nightFallbackIndex
        }
        let wallpaperIndex = current.wallpaperIndex ?? storedWallpaper
        let wallpaperCustomID: String?
        if current.wallpaperIndex != nil {
            wallpaperCustomID = current.wallpaperIndex.flatMap { $0 < 0 ? library.customThemeID(for: $0) : nil }
        } else {
            wallpaperCustomID = wallpaperIndex == nil ? nil : storedWallpaperCustomID
        }
        let dayCustomID = dayTheme < 0 ? library.customThemeID(for: dayTheme) : nil
        let nightCustomID = nightTheme < 0 ? library.customThemeID(for: nightTheme) : nil
        return (mode, dayTheme, nightTheme, wallpaperIndex, wallpaperCustomID, dayCustomID, nightCustomID)
    }

    /// 从本机 `UserDefaults` 读取当前有效标准排版并序列化为 JSON，供仅恢复阅读配色时补全缺失的本地 `reader.globalAppearance`。
    /// 计算迁移后的有效值但不写回未选中的本机排版键；若当前无法取得安全区，则保留旧坐标版本标记以延后换算。
    static func currentStandardLayoutJSON(
        in defaults: UserDefaults,
        deviceClass: ReaderLayoutPreset.DeviceClass? = nil,
        verticalSafeArea: BackupVerticalSafeArea? = nil
    ) -> String? {
        let resolvedDeviceClass = deviceClass ?? Self.defaultDeviceClass
        let migrationSafeArea = verticalSafeArea.map {
            UIEdgeInsets(top: $0.top, left: 0, bottom: $0.bottom, right: 0)
        }
        let result = loadStandardLayoutWithMigrationInfo(
            from: defaults,
            deviceClass: resolvedDeviceClass,
            migrationSafeArea: migrationSafeArea,
            persistMigrations: false
        )
        guard let data = try? JSONEncoder().encode(result.layout) else {
            return nil
        }
        if result.hasDeferredVerticalWidgetMigration {
            return Self.markingLegacyVerticalMarginsVersion(inLayoutData: data)
        }
        return String(data: data, encoding: .utf8)
    }

    private static func markingLegacyVerticalMarginsVersion(inLayoutData data: Data) -> String? {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        object["widgetVerticalMarginsVersion"] = 1
        guard let updated = try? JSONSerialization.data(withJSONObject: object),
              let json = String(data: updated, encoding: .utf8) else {
            return nil
        }
        return json
    }

    static func markingLegacyVerticalMarginsVersion(inProfileData data: Data) -> String? {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        for variantKey in ["day", "night"] {
            if var variant = object[variantKey] as? [String: Any],
               var layout = variant["layout"] as? [String: Any] {
                layout["widgetVerticalMarginsVersion"] = 1
                variant["layout"] = layout
                object[variantKey] = variant
            }
        }
        guard let updated = try? JSONSerialization.data(withJSONObject: object),
              let json = String(data: updated, encoding: .utf8) else {
            return nil
        }
        return json
    }

    private static func loadStandardLayout(
        from defaults: UserDefaults,
        deviceClass: ReaderLayoutPreset.DeviceClass,
        migrationSafeArea: UIEdgeInsets? = nil,
        persistMigrations: Bool = true
    ) -> ReaderLayoutPreferences {
        loadStandardLayoutWithMigrationInfo(
            from: defaults,
            deviceClass: deviceClass,
            migrationSafeArea: migrationSafeArea,
            persistMigrations: persistMigrations
        ).layout
    }

    private static func loadStandardLayoutWithMigrationInfo(
        from defaults: UserDefaults,
        deviceClass: ReaderLayoutPreset.DeviceClass,
        migrationSafeArea: UIEdgeInsets? = nil,
        persistMigrations: Bool = true
    ) -> (layout: ReaderLayoutPreferences, hasDeferredVerticalWidgetMigration: Bool) {
        let rawPresetID = defaults.string(forKey: Key.layoutPresetID)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedPresetID = (rawPresetID?.isEmpty == false) ? rawPresetID! : "default1"
        let preset = ReaderLayoutPreset.preset(
            id: storedPresetID,
            deviceClass: deviceClass
        )
        let typography = preset.typography
        let verticalResolution = Self.resolveWidgetVerticalMargins(
            defaults: defaults,
            safeAreaInsets: migrationSafeArea
        )
        if persistMigrations {
            Self.persistWidgetVerticalMarginResolution(verticalResolution, to: defaults)
        }
        let marginResolution = Self.resolveExtraSpaceMargins(
            defaults: defaults,
            preset: preset,
            deviceClass: deviceClass,
            verticalMargins: verticalResolution
        )
        if persistMigrations {
            Self.persistExtraSpaceMarginResolution(marginResolution, to: defaults)
        }
        let storedHorizontal = defaults.object(forKey: Key.horizontalPadding) as? Double
        let rawStoredTop = defaults.object(forKey: Key.topMargin) as? Double
        let rawStoredBottom = defaults.object(forKey: Key.bottomMargin) as? Double
        let isLegacyPadPreset = storedHorizontal == 44 && rawStoredTop == 87 && rawStoredBottom == 60
        let horizontalPadding = ReaderTypographyLimits.clamped(
            (isLegacyPadPreset ? nil : storedHorizontal) ?? preset.horizontalMargin,
            to: ReaderTypographyLimits.horizontalPadding
        )
        let widgetLeft = ReaderTypographyLimits.clamped(
            (isLegacyPadPreset ? nil : (defaults.object(forKey: Key.widgetLeft) as? Double)) ?? preset.widgetLeft,
            to: ReaderTypographyLimits.widgetHorizontal
        )
        let widgetRight = ReaderTypographyLimits.clamped(
            (isLegacyPadPreset ? nil : (defaults.object(forKey: Key.widgetRight) as? Double)) ?? preset.widgetRight,
            to: ReaderTypographyLimits.widgetHorizontal
        )
        let widgetTitleLeft = ReaderTypographyLimits.clamped(
            (isLegacyPadPreset ? nil : (defaults.object(forKey: Key.widgetTitleLeft) as? Double)) ?? preset.widgetTitleLeft,
            to: ReaderTypographyLimits.widgetHorizontal
        )
        let widgetTitleRight = ReaderTypographyLimits.clamped(
            (isLegacyPadPreset ? nil : (defaults.object(forKey: Key.widgetTitleRight) as? Double)) ?? widgetTitleLeft,
            to: ReaderTypographyLimits.widgetHorizontal
        )
        let widgetBottom = ReaderTypographyLimits.clampedWidgetOffset(
            (isLegacyPadPreset ? nil : verticalResolution.widgetBottom) ?? preset.widgetBottom,
            to: ReaderTypographyLimits.widgetBottom
        )
        let widgetTitleTop = ReaderTypographyLimits.clampedWidgetOffset(
            (isLegacyPadPreset ? nil : verticalResolution.widgetTitleTop) ?? preset.widgetTitleTop,
            to: ReaderTypographyLimits.widgetTitleTop
        )
        let widgetTitleBottom = ReaderTypographyLimits.clamped(
            (defaults.object(forKey: Key.widgetTitleBottom) as? Double) ?? 0,
            to: ReaderTypographyLimits.widgetVerticalSpacing
        )
        let widgetTop = ReaderTypographyLimits.clamped(
            (defaults.object(forKey: Key.widgetTop) as? Double) ?? 0,
            to: ReaderTypographyLimits.widgetVerticalSpacing
        )
        let legacyGlobals = ReaderLayoutLegacyGlobalDefaults(defaults: defaults)
        // 新安装跟随正文。旧版没有联动开关时，保留单独设置的边距。
        let headerFollowsBody = (defaults.object(forKey: Key.headerHorizontalFollowsBody) as? Bool)
            ?? (isLegacyPadPreset || defaults.object(forKey: Key.widgetTitleLeft) == nil
                || abs(widgetTitleLeft - horizontalPadding) < 0.01)
        let footerFollowsBody = (defaults.object(forKey: Key.footerHorizontalFollowsBody) as? Bool)
            ?? (isLegacyPadPreset || ((defaults.object(forKey: Key.widgetLeft) == nil || abs(widgetLeft - horizontalPadding) < 0.01)
                && (defaults.object(forKey: Key.widgetRight) == nil || abs(widgetRight - horizontalPadding) < 0.01)))
        let bodyTopMargin = ReaderTypographyLimits.clampedWidgetOffset((isLegacyPadPreset ? nil : marginResolution.topMargin) ?? preset.topMargin, to: ReaderTypographyLimits.topMargin)
        let bodyBottomMargin = ReaderTypographyLimits.clampedWidgetOffset((isLegacyPadPreset ? nil : marginResolution.bottomMargin) ?? preset.bottomMargin, to: ReaderTypographyLimits.bottomMargin)
        let headerVerticalFollowsBody = (defaults.object(forKey: Key.headerVerticalFollowsBody) as? Bool)
            ?? (abs(widgetTitleTop - bodyTopMargin) < 0.01 && abs(widgetTitleBottom - bodyBottomMargin) < 0.01)
        let footerVerticalFollowsBody = (defaults.object(forKey: Key.footerVerticalFollowsBody) as? Bool)
            ?? (abs(widgetTop - bodyTopMargin) < 0.01 && abs(widgetBottom - bodyBottomMargin) < 0.01)

        let legacyBars = ReaderPageInfoBars(
            legacyShowingChapterTitle: legacyGlobals.showChapterTitle,
            showTime: legacyGlobals.showTime,
            showBatteryView: legacyGlobals.showBatteryView,
            showBatteryLabel: legacyGlobals.showBatteryLabel,
            showChapterProgress: legacyGlobals.showChapterProgress,
            showBookProgress: legacyGlobals.showBookProgress
        )
        var resolvedBars = legacyBars
        if let data = defaults.data(forKey: Key.pageInfoBars),
           let stored = try? JSONDecoder().decode(ReaderPageInfoBars.self, from: data) {
            let normalizedStored = stored.normalized()
            // 旧键仍是配置导入/备份的写入路径：两者不一致时以旧键为准重建槽位，避免旧入口改动被覆盖
            if normalizedStored.legacyFlagsMatch(legacyBars) {
                resolvedBars = normalizedStored
            }
        }
        let layout = ReaderLayoutPreferences(
            fontName: defaults.string(forKey: Key.fontName) ?? "",
            fontSize: ReaderTypographyLimits.clamped(defaults.object(forKey: Key.fontSize) as? Double ?? 20, to: ReaderTypographyLimits.fontSize),
            layoutPresetID: storedPresetID,
            alignmentRaw: min(max(defaults.object(forKey: Key.alignmentRaw) as? Int ?? preset.alignmentRaw, 0), 3),
            lineSpacing: ReaderTypographyLimits.clamped(defaults.object(forKey: Key.lineSpacing) as? Double ?? preset.lineSpacing, to: ReaderTypographyLimits.lineSpacing),
            horizontalPadding: horizontalPadding,
            verticalPadding: (isLegacyPadPreset ? nil : (defaults.object(forKey: Key.verticalPadding) as? Double)) ?? preset.topMargin,
            topMargin: ReaderTypographyLimits.clampedWidgetOffset((isLegacyPadPreset ? nil : marginResolution.topMargin) ?? preset.topMargin, to: ReaderTypographyLimits.topMargin),
            bottomMargin: ReaderTypographyLimits.clampedWidgetOffset((isLegacyPadPreset ? nil : marginResolution.bottomMargin) ?? preset.bottomMargin, to: ReaderTypographyLimits.bottomMargin),
            widgetLeft: widgetLeft,
            widgetRight: widgetRight,
            widgetBottom: ReaderTypographyLimits.clampedWidgetOffset((isLegacyPadPreset ? nil : verticalResolution.widgetBottom) ?? preset.widgetBottom, to: ReaderTypographyLimits.widgetBottom),
            widgetTitleLeft: widgetTitleLeft,
            widgetTitleTop: ReaderTypographyLimits.clampedWidgetOffset((isLegacyPadPreset ? nil : verticalResolution.widgetTitleTop) ?? preset.widgetTitleTop, to: ReaderTypographyLimits.widgetTitleTop),
            widgetTitleRight: widgetTitleRight,
            widgetTitleBottom: widgetTitleBottom,
            widgetTop: widgetTop,
            headIndentCharacters: ReaderTypographyLimits.clamped(defaults.object(forKey: Key.headIndentCharacters) as? Double ?? typography.headIndentCharacters, to: ReaderTypographyLimits.headIndentCharacters),
            fontWeight: ReaderTypographyLimits.clamped(defaults.object(forKey: Key.fontWeight) as? Double ?? typography.fontWeight, to: ReaderTypographyLimits.fontWeight),
            wordSpacing: ReaderTypographyLimits.clampedOneDecimal(defaults.object(forKey: Key.wordSpacing) as? Double ?? typography.wordSpacing, to: ReaderTypographyLimits.wordSpacing),
            paragraphSpacing: ReaderTypographyLimits.clamped(defaults.object(forKey: Key.paragraphSpacing) as? Double ?? typography.paragraphSpacing, to: ReaderTypographyLimits.paragraphSpacing),
            titleWordSpacing: ReaderTypographyLimits.clampedOneDecimal(defaults.object(forKey: Key.titleWordSpacing) as? Double ?? typography.titleWordSpacing, to: ReaderTypographyLimits.wordSpacing),
            titleLineSpacing: ReaderTypographyLimits.clamped(defaults.object(forKey: Key.titleLineSpacing) as? Double ?? typography.titleLineSpacing, to: ReaderTypographyLimits.titleLineSpacing),
            titleTopSpacing: ReaderTypographyLimits.clampedWidgetOffset(
                defaults.object(forKey: Key.titleTopSpacing) as? Double ?? typography.titleTopSpacing,
                to: ReaderTypographyLimits.titleTopSpacingInput
            ),
            titleBottomSpacing: ReaderTypographyLimits.clamped(
                (defaults.object(forKey: Key.titleBottomSpacing) as? Double)
                    ?? (defaults.object(forKey: Key.legacyTitleParagraphSpacing) as? Double)
                    ?? typography.titleBottomSpacing,
                to: ReaderTypographyLimits.titleSpacingInput
            ),
            titleFontWeight: ReaderTypographyLimits.clamped(defaults.object(forKey: Key.titleFontWeight) as? Double ?? typography.titleFontWeight, to: ReaderTypographyLimits.titleFontWeight),
            titleFontSizeOffset: ReaderTypographyLimits.clamped(defaults.object(forKey: Key.titleFontSizeOffset) as? Double ?? typography.titleFontSizeOffset, to: ReaderTypographyLimits.titleFontSizeOffset),
            titleAlignmentRaw: legacyGlobals.titleAlignmentRaw,
            typesetStyleRaw: legacyGlobals.typesetStyleRaw,
            showChapterTitle: legacyGlobals.showChapterTitle,
            showChapterProgress: legacyGlobals.showChapterProgress,
            showBookProgress: legacyGlobals.showBookProgress,
            showTime: legacyGlobals.showTime,
            showBatteryView: legacyGlobals.showBatteryView,
            showBatteryLabel: legacyGlobals.showBatteryLabel,
            headerFontSize: legacyGlobals.headerFontSize,
            headerFontWeight: legacyGlobals.headerFontWeight,
            footerFontSize: legacyGlobals.footerFontSize,
            footerFontWeight: legacyGlobals.footerFontWeight,
            headerHorizontalFollowsBody: headerFollowsBody,
            footerHorizontalFollowsBody: footerFollowsBody,
            headerVerticalFollowsBody: headerVerticalFollowsBody,
            footerVerticalFollowsBody: footerVerticalFollowsBody,
            pageInfoBars: resolvedBars
        )
        return (layout, !isLegacyPadPreset && verticalResolution.hasDeferredMigration)
    }

    /// 从 UserDefaults 重新同步最新落盘的默认排版、默认背景、自动深色和全局方案，
    /// 避免在设置页通过 @AppStorage 修改后新建方案仍读到旧内存缓存。
    func syncStandardPreferencesFromDefaults() {
        isSyncingStandardPreferences = true
        defer { isSyncingStandardPreferences = false }
        let latestLayout = Self.loadStandardLayout(from: defaults, deviceClass: Self.defaultDeviceClass)
        if standardLayout != latestLayout {
            standardLayout = latestLayout
        }
        let latest = Self.resolvedStandardAppearance(from: defaults)
        if standardAppearanceMode != latest.mode {
            standardAppearanceMode = latest.mode
        }
        if standardDayThemeIndex != latest.dayThemeIndex {
            standardDayThemeIndex = latest.dayThemeIndex
        }
        if standardNightThemeIndex != latest.nightThemeIndex {
            standardNightThemeIndex = latest.nightThemeIndex
        }
        standardDayThemeCustomID = latest.dayThemeCustomID
        standardNightThemeCustomID = latest.nightThemeCustomID
        standardWallpaperCustomID = latest.wallpaperCustomID
        if standardWallpaperIndex != latest.wallpaperIndex {
            standardWallpaperIndex = latest.wallpaperIndex
        }
        syncPageTurnPreferencesFromDefaults()
        let latestGlobal = loadGlobalAppearance()
        if globalAppearance != latestGlobal {
            globalAppearance = latestGlobal
        }
        if let currentBook = bookAppearance, !isAdjustingTypography {
            let latestBook = loadBookAppearance(for: currentBook.scope.bookID)
            if bookAppearance?.saved != latestBook {
                bookAppearance?.saved = latestBook
            }
        }
    }

    private func syncPageTurnPreferencesFromDefaults() {
        let wasSyncing = isSyncingStandardPreferences
        isSyncingStandardPreferences = true
        defer { isSyncingStandardPreferences = wasSyncing }
        let latestPageTurnAnimation = defaults.object(forKey: Key.pageTurnAnimationEnabled) as? Bool ?? true
        if pageTurnAnimationEnabled != latestPageTurnAnimation {
            pageTurnAnimationEnabled = latestPageTurnAnimation
        }
        let latestFollowsReduceMotion = defaults.object(forKey: Key.followsSystemReduceMotion) as? Bool ?? true
        if followsSystemReduceMotion != latestFollowsReduceMotion {
            followsSystemReduceMotion = latestFollowsReduceMotion
        }
    }

    deinit {
        if let fontObserver {
            NotificationCenter.default.removeObserver(fontObserver)
        }
        if let dialogueHighlightObserver {
            NotificationCenter.default.removeObserver(dialogueHighlightObserver)
        }
        if let standardLayoutReloadObserver {
            NotificationCenter.default.removeObserver(standardLayoutReloadObserver)
        }
        if let configTransferImportObserver {
            NotificationCenter.default.removeObserver(configTransferImportObserver)
        }
        if let configTransferResetObserver {
            NotificationCenter.default.removeObserver(configTransferResetObserver)
        }
    }

    func bindBookAppearance(to scope: ReaderBookAppearanceScope?) {
        let next = scope.map {
            BookAppearance(scope: $0, saved: bookAppearance?.scope.bookID == $0.bookID
                ? bookAppearance?.saved : loadBookAppearance(for: $0.bookID))
        }
        if bookAppearance != next { bookAppearance = next }
    }

    func inheritBookAppearance(from oldBookID: String, to newBookID: String) {
        guard oldBookID != newBookID, let saved = loadBookAppearance(for: oldBookID),
              defaults.object(forKey: Key.bookAppearancePrefix + newBookID) == nil else { return }
        try? storeBookAppearance(saved, for: newBookID)
    }

    func editBookAppearance(using appearance: ReaderAppearanceLibrary) async throws -> ReaderBookAppearanceDraft? {
        guard let scope = bookAppearance?.scope else { return nil }
        try await bookAppearanceGate?.requireResolved(.readerBookAppearance)
        try Task.checkCancellation()
        guard let current = bookAppearance, current.scope.bookID == scope.bookID else { return nil }
        return makeAppearanceDraft(using: appearance, bookID: scope.bookID, systemIsDark: current.scope.systemIsDark)
    }

    func editGlobalAppearance(
        using appearance: ReaderAppearanceLibrary,
        systemIsDark: Bool
    ) async throws -> ReaderBookAppearanceDraft {
        try await bookAppearanceGate?.requireResolved(.readerBookAppearance)
        try Task.checkCancellation()
        return makeAppearanceDraft(using: appearance, bookID: nil, systemIsDark: systemIsDark)
    }

    private func makeAppearanceDraft(
        using appearance: ReaderAppearanceLibrary,
        bookID: String?,
        systemIsDark: Bool
    ) -> ReaderBookAppearanceDraft {
        syncStandardPreferencesFromDefaults()
        let latestLayout = Self.loadStandardLayout(from: defaults, deviceClass: Self.defaultDeviceClass)
        let day = appearance.normalizedThemeIndex(standardDayThemeIndex, isDark: false)
        let night = appearance.normalizedThemeIndex(standardNightThemeIndex, isDark: true)

        let freshDefaultProfile = ReaderBookAppearanceProfile(
            enabled: false,
            mode: standardAppearanceMode.profileMode,
            day: .init(
                themeIndex: day,
                customThemeID: appearance.customThemeID(for: day),
                layout: latestLayout
            ),
            night: .init(
                themeIndex: night,
                customThemeID: appearance.customThemeID(for: night),
                layout: latestLayout
            ),
            wallpaperIndex: standardWallpaperIndex,
            wallpaperCustomID: standardWallpaperCustomID,
            wallpaperVersion: 1
        )

        let storedGlobal = loadGlobalAppearance()
        let globalProfile = storedGlobal ?? freshDefaultProfile

        let storedBook = bookID.flatMap { loadBookAppearance(for: $0) }
        let bookSeed = (storedGlobal?.enabled == true ? storedGlobal : nil) ?? freshDefaultProfile
        let bookProfile = storedBook ?? ReaderBookAppearanceProfile(
            enabled: false,
            mode: bookSeed.mode,
            day: bookSeed.day,
            night: bookSeed.night,
            wallpaperIndex: bookSeed.wallpaperIndex,
            wallpaperCustomID: bookSeed.wallpaperCustomID,
            wallpaperVersion: bookSeed.wallpaperVersion
        )

        let initialTab: ReaderBookAppearanceDraft.ScopeTab = (bookID != nil && storedBook?.enabled == true) ? .book : .global
        return ReaderBookAppearanceDraft(
            bookID: bookID,
            systemIsDark: systemIsDark,
            globalProfileAtOpen: storedGlobal,
            globalProfile: globalProfile,
            bookProfileAtOpen: storedBook,
            bookProfile: bookProfile,
            initialTab: initialTab
        )
    }

    func saveBookAppearance(
        _ draft: ReaderBookAppearanceDraft,
        using appearance: ReaderAppearanceLibrary? = nil
    ) async throws {
        try await bookAppearanceGate?.requireResolved(.readerBookAppearance)
        try Task.checkCancellation()
        if let bookID = draft.bookID {
            guard bookAppearance?.scope.bookID == bookID else { throw CancellationError() }
            guard loadBookAppearance(for: bookID) == draft.bookProfileAtOpen else {
                throw ReaderAppearanceError.invalid("这本书的阅读方案已更新，请关闭后重新打开。")
            }
        }
        guard loadGlobalAppearance() == draft.globalProfileAtOpen else {
            throw ReaderAppearanceError.invalid("全局阅读方案已更新，请关闭后重新打开。")
        }

        let resolvedAppearance = appearance ?? (defaults === UserDefaults.standard ? .shared : nil)
        var didMutate = false
        if draft.globalProfile != draft.globalProfileAtOpen,
           (draft.globalProfileAtOpen != nil || draft.globalProfile.enabled) {
            let stampedGlobal = Self.preparingProfileForStorage(draft.globalProfile, using: resolvedAppearance)
            try storeGlobalAppearance(stampedGlobal)
            didMutate = true
        }

        if let bookID = draft.bookID,
           draft.bookProfile != draft.bookProfileAtOpen,
           (draft.bookProfileAtOpen != nil || draft.bookProfile.enabled) {
            let stampedBook = Self.preparingProfileForStorage(draft.bookProfile, using: resolvedAppearance)
            try storeBookAppearance(stampedBook, for: bookID)
            didMutate = true
        }

        if didMutate {
            clearSessionAppearanceOverride()
        }
    }

    /// 保存单书 / 全局方案前：把旧方案（无独立壁纸槽）迁移成新结构并补全自定义主题 ID。
    static func preparingProfileForStorage(
        _ profile: ReaderBookAppearanceProfile,
        using appearance: ReaderAppearanceLibrary?
    ) -> ReaderBookAppearanceProfile {
        let library = appearance ?? .shared
        let migrated = library.migratedProfileForStorage(profile)
        return stampingCustomThemeIDs(on: migrated, using: appearance)
    }

    static func stampingCustomThemeIDs(
        on profile: ReaderBookAppearanceProfile,
        using appearance: ReaderAppearanceLibrary?
    ) -> ReaderBookAppearanceProfile {
        var resolved = profile
        func stamp(_ variant: inout ReaderBookAppearanceProfile.Variant) {
            if variant.themeIndex >= 0 {
                variant.customThemeID = nil
            } else if let matchedID = appearance?.customThemeID(for: variant.themeIndex) {
                variant.customThemeID = matchedID
            }
        }
        stamp(&resolved.day)
        stamp(&resolved.night)
        if resolved.wallpaperVersion != nil, let wallpaperIndex = resolved.wallpaperIndex {
            if wallpaperIndex >= 0 {
                resolved.wallpaperCustomID = nil
            } else if let matchedID = appearance?.customThemeID(for: wallpaperIndex) {
                resolved.wallpaperCustomID = matchedID
            }
        }
        return resolved
    }

    static func reconcileGlobalAppearanceForRestore(
        _ profile: ReaderBookAppearanceProfile,
        using appearance: ReaderAppearanceLibrary?
    ) -> (profile: ReaderBookAppearanceProfile, fallback: BackupGlobalAppearanceRestoreFallback) {
        var resolved = profile
        var fallback = BackupGlobalAppearanceRestoreFallback()

        func reconcile(_ variant: inout ReaderBookAppearanceProfile.Variant, isDark: Bool) -> Bool {
            if variant.themeIndex >= 0 {
                variant.customThemeID = nil
                return false
            }
            if let customID = variant.customThemeID,
               let matched = appearance?.importedTheme(matchingCustomThemeID: customID),
               matched.option.isDark == isDark {
                variant.themeIndex = matched.storageIndex
                variant.customThemeID = matched.id.uuidString
                return false
            }
            variant.themeIndex = isDark
                ? ReaderAppearanceLibrary.defaultNightFallbackThemeIndex
                : ReaderAppearanceLibrary.defaultDayFallbackThemeIndex
            variant.customThemeID = nil
            return true
        }

        fallback.dayFellBack = reconcile(&resolved.day, isDark: false)
        fallback.nightFellBack = reconcile(&resolved.night, isDark: true)

        // 独立壁纸槽：内置壁纸索引跨设备不变；自定义壁纸（图片或纯色配色主题）按 UUID 重新匹配本机索引，找不到则回退为无壁纸。
        if let wallpaperIndex = resolved.wallpaperIndex {
            if wallpaperIndex >= 0 {
                resolved.wallpaperCustomID = nil
            } else if let customID = resolved.wallpaperCustomID,
                      let matched = appearance?.importedTheme(matchingCustomThemeID: customID) {
                resolved.wallpaperIndex = matched.storageIndex
                resolved.wallpaperCustomID = matched.id.uuidString
            } else {
                resolved.wallpaperIndex = nil
                resolved.wallpaperCustomID = nil
                fallback.wallpaperFellBack = true
            }
        }
        return (resolved, fallback)
    }

    /// 默认作用域（未启用单书 / 全局方案时）的日 / 夜配色主题槽与壁纸槽跨设备恢复对账：
    /// - 新格式包（含任一外观槽键）：内置索引各设备一致；自定义负索引按 UUID 重新匹配本机导入主题的索引，
    ///   找不到时回退默认值并上报。新版备份中 `reader.wallpaper.version`（或配色槽键）表示壁纸槽已明确
    ///   包含在本次恢复里：此时缺少 `reader.wallpaper.index` 记录即源设备「明确无壁纸」，需要清掉目标旧壁纸；
    ///   完全不含外观槽键的恢复（如仅恢复排版）不触碰外观与壁纸。
    /// - 旧格式包（只含 `reader.theme.index` / `tr_autoDarkModel`，不含任何新槽键）：即使目标设备已升级并
    ///   落盘新槽，也按与首次升级相同的 `ReaderAppearanceLibrary.legacyClassification` 规则迁入新槽，
    ///   并显式写入 `reader.wallpaper.version`，避免旧包恢复静默不生效。
    static func reconcileStandardAppearanceForRestore(
        in defaults: UserDefaults,
        using appearance: ReaderAppearanceLibrary?,
        incomingKeys: Set<String>
    ) -> (dayFellBack: Bool, nightFellBack: Bool, wallpaperFellBack: Bool) {
        let newAppearanceKeys: Set<String> = [
            appearanceModeStorageKey, dayThemeIndexStorageKey, nightThemeIndexStorageKey,
            dayThemeCustomIDStorageKey, nightThemeCustomIDStorageKey,
            wallpaperIndexStorageKey, wallpaperCustomIDStorageKey, wallpaperVersionStorageKey
        ]
        let legacyAppearanceKeys: Set<String> = [themeIndexStorageKey, legacyAutoDarkModeStorageKey]
        let incomingHasNewAppearance = !incomingKeys.isDisjoint(with: newAppearanceKeys)
        let incomingHasLegacyAppearance = !incomingKeys.isDisjoint(with: legacyAppearanceKeys)

        if !incomingHasNewAppearance {
            guard incomingHasLegacyAppearance else { return (false, false, false) }
            migrateLegacyAppearanceRestore(in: defaults, using: appearance ?? .shared)
            return (false, false, false)
        }

        func reconcileTheme(indexKey: String, customIDKey: String, isDark: Bool, fallbackIndex: Int) -> Bool {
            guard incomingKeys.contains(indexKey) || incomingKeys.contains(customIDKey) else { return false }
            let incomingIndex = incomingKeys.contains(indexKey)
                ? defaults.object(forKey: indexKey) as? Int : nil
            guard let index = incomingIndex, index < 0 else {
                if defaults.object(forKey: customIDKey) != nil { defaults.removeObject(forKey: customIDKey) }
                return false
            }
            let customID = incomingKeys.contains(customIDKey)
                ? defaults.string(forKey: customIDKey) : nil
            if let customID,
               let matched = appearance?.importedTheme(matchingCustomThemeID: customID),
               matched.option.isDark == isDark,
               matched.imageFileName == nil, matched.bundledImageName == nil {
                defaults.set(matched.storageIndex, forKey: indexKey)
                defaults.set(matched.id.uuidString, forKey: customIDKey)
                return false
            }
            defaults.set(fallbackIndex, forKey: indexKey)
            defaults.removeObject(forKey: customIDKey)
            return true
        }

        let dayFellBack = reconcileTheme(
            indexKey: dayThemeIndexStorageKey, customIDKey: dayThemeCustomIDStorageKey,
            isDark: false, fallbackIndex: ReaderColorTheme.dayFallbackIndex
        )
        let nightFellBack = reconcileTheme(
            indexKey: nightThemeIndexStorageKey, customIDKey: nightThemeCustomIDStorageKey,
            isDark: true, fallbackIndex: ReaderColorTheme.nightFallbackIndex
        )

        // 新版外观备份自带明确的壁纸槽语义：版本键或任一配色槽键进入本次恢复即视为包含壁纸槽。
        let wallpaperFellBack: Bool
        defaults.set(1, forKey: wallpaperVersionStorageKey)
        if incomingKeys.contains(wallpaperIndexStorageKey),
           let index = defaults.object(forKey: wallpaperIndexStorageKey) as? Int {
            if index >= 0 {
                defaults.removeObject(forKey: wallpaperCustomIDStorageKey)
                wallpaperFellBack = false
            } else {
                let customID = incomingKeys.contains(wallpaperCustomIDStorageKey)
                    ? defaults.string(forKey: wallpaperCustomIDStorageKey) : nil
                if let customID,
                   let matched = appearance?.importedTheme(matchingCustomThemeID: customID) {
                    defaults.set(matched.storageIndex, forKey: wallpaperIndexStorageKey)
                    defaults.set(matched.id.uuidString, forKey: wallpaperCustomIDStorageKey)
                    wallpaperFellBack = false
                } else {
                    defaults.removeObject(forKey: wallpaperIndexStorageKey)
                    defaults.removeObject(forKey: wallpaperCustomIDStorageKey)
                    wallpaperFellBack = true
                }
            }
        } else {
            // 包含壁纸槽的新版恢复却没有 index 记录：源设备明确无壁纸，清掉目标旧壁纸。
            defaults.removeObject(forKey: wallpaperIndexStorageKey)
            defaults.removeObject(forKey: wallpaperCustomIDStorageKey)
            wallpaperFellBack = false
        }
        let incomingHasAppearanceSlots = incomingKeys.contains(appearanceModeStorageKey)
            || incomingKeys.contains(dayThemeIndexStorageKey)
            || incomingKeys.contains(nightThemeIndexStorageKey)
            || incomingKeys.contains(dayThemeCustomIDStorageKey)
            || incomingKeys.contains(nightThemeCustomIDStorageKey)
        if incomingHasAppearanceSlots {
            refreshLegacyMirrorKeys(in: defaults)
        }
        return (dayFellBack, nightFellBack, wallpaperFellBack)
    }

    /// 旧格式恢复包（仅旧键）迁入新版外观槽：纯色主题归配色槽、整页纸张 / 自定义图片归壁纸槽，
    /// 与首次升级读取路径使用同一套 `legacyClassification` 规则；旧包未携带的值按旧版默认（主题 0、自动深色开启）。
    private static func migrateLegacyAppearanceRestore(
        in defaults: UserDefaults,
        using library: ReaderAppearanceLibrary
    ) {
        let legacyIndex = defaults.object(forKey: themeIndexStorageKey) as? Int ?? 0
        let autoDark = defaults.object(forKey: legacyAutoDarkModeStorageKey) as? Bool ?? true
        let current = library.legacyClassification(of: legacyIndex)
        let mode: ReaderDayNightMode = autoDark ? .system : (current.isDark ? .night : .day)
        let dayThemeIndex: Int
        if let palette = current.paletteIndex, !current.isDark {
            dayThemeIndex = palette
        } else {
            dayThemeIndex = ReaderColorTheme.dayFallbackIndex
        }
        let nightThemeIndex: Int
        if let palette = current.paletteIndex, current.isDark {
            nightThemeIndex = palette
        } else {
            nightThemeIndex = ReaderColorTheme.nightFallbackIndex
        }
        let wallpaperIndex = current.wallpaperIndex
        writeStandardAppearanceSlots(
            mode: mode,
            dayThemeIndex: dayThemeIndex,
            nightThemeIndex: nightThemeIndex,
            dayCustomID: dayThemeIndex < 0 ? library.customThemeID(for: dayThemeIndex) : nil,
            nightCustomID: nightThemeIndex < 0 ? library.customThemeID(for: nightThemeIndex) : nil,
            wallpaperIndex: wallpaperIndex,
            wallpaperCustomID: wallpaperIndex.flatMap { $0 < 0 ? library.customThemeID(for: $0) : nil },
            in: defaults
        )
    }

    /// 落盘默认作用域完整的外观槽：新槽键 + 显式壁纸版本标记 + 旧版镜像键（兼容旧版本读取）。
    private static func writeStandardAppearanceSlots(
        mode: ReaderDayNightMode,
        dayThemeIndex: Int,
        nightThemeIndex: Int,
        dayCustomID: String?,
        nightCustomID: String?,
        wallpaperIndex: Int?,
        wallpaperCustomID: String?,
        in defaults: UserDefaults
    ) {
        defaults.set(mode.rawValue, forKey: appearanceModeStorageKey)
        defaults.set(dayThemeIndex, forKey: dayThemeIndexStorageKey)
        defaults.set(nightThemeIndex, forKey: nightThemeIndexStorageKey)
        writeStandardThemeCustomID(dayCustomID, index: dayThemeIndex, key: dayThemeCustomIDStorageKey, in: defaults)
        writeStandardThemeCustomID(nightCustomID, index: nightThemeIndex, key: nightThemeCustomIDStorageKey, in: defaults)
        writeStandardWallpaperSlot(index: wallpaperIndex, customID: wallpaperCustomID, in: defaults)
        refreshLegacyMirrorKeys(
            mode: mode, dayThemeIndex: dayThemeIndex, nightThemeIndex: nightThemeIndex, in: defaults
        )
    }

    private static func writeStandardThemeCustomID(
        _ customID: String?,
        index: Int,
        key: String,
        in defaults: UserDefaults
    ) {
        if index < 0, let customID, !customID.isEmpty {
            defaults.set(customID, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private static func writeStandardWallpaperSlot(
        index: Int?,
        customID: String?,
        in defaults: UserDefaults
    ) {
        // 版本标记让备份能区分「新版明确无壁纸」与「未包含该设置」。
        defaults.set(1, forKey: wallpaperVersionStorageKey)
        if let index {
            defaults.set(index, forKey: wallpaperIndexStorageKey)
            if index < 0, let customID, !customID.isEmpty {
                defaults.set(customID, forKey: wallpaperCustomIDStorageKey)
            } else {
                defaults.removeObject(forKey: wallpaperCustomIDStorageKey)
            }
        } else {
            defaults.removeObject(forKey: wallpaperIndexStorageKey)
            defaults.removeObject(forKey: wallpaperCustomIDStorageKey)
        }
    }

    private static func refreshLegacyMirrorKeys(
        mode: ReaderDayNightMode,
        dayThemeIndex: Int,
        nightThemeIndex: Int,
        in defaults: UserDefaults
    ) {
        defaults.set(mode == .night ? nightThemeIndex : dayThemeIndex, forKey: themeIndexStorageKey)
        defaults.set(mode == .system, forKey: legacyAutoDarkModeStorageKey)
    }

    private static func refreshLegacyMirrorKeys(in defaults: UserDefaults) {
        let mode = defaults.string(forKey: appearanceModeStorageKey)
            .flatMap(ReaderDayNightMode.init(rawValue:)) ?? .system
        let dayThemeIndex = defaults.object(forKey: dayThemeIndexStorageKey) as? Int
            ?? defaults.object(forKey: themeIndexStorageKey) as? Int ?? 0
        let nightThemeIndex = defaults.object(forKey: nightThemeIndexStorageKey) as? Int
            ?? ReaderColorTheme.nightFallbackIndex
        refreshLegacyMirrorKeys(
            mode: mode, dayThemeIndex: dayThemeIndex, nightThemeIndex: nightThemeIndex, in: defaults
        )
    }

    func toggleBookAppearance() -> Bool {
        guard let isDark = bookAppearanceIsDark else { return false }
        updateBookAppearance { $0.mode = isDark ? .day : .night }
        return true
    }

    static func decodeAppearanceProfileWithMigrationInfo(
        defaults: UserDefaults,
        key: String,
        verticalSafeArea: BackupVerticalSafeArea?
    ) -> (profile: ReaderBookAppearanceProfile, didBackfillLegacyFields: Bool, hasDeferredVerticalWidgetMigration: Bool)? {
        decodeAppearanceProfileWithMigrationInfo(
            defaults: defaults,
            key: key,
            migrationSafeArea: verticalSafeArea.map { UIEdgeInsets(top: $0.top, left: 0, bottom: $0.bottom, right: 0) }
        )
    }

    static func decodeAppearanceProfileWithMigrationInfo(
        defaults: UserDefaults,
        key: String,
        migrationSafeArea: UIEdgeInsets? = nil
    ) -> (profile: ReaderBookAppearanceProfile, didBackfillLegacyFields: Bool, hasDeferredVerticalWidgetMigration: Bool)? {
        let decoder = JSONDecoder()
        let tracker = ReaderLayoutLegacyMigrationTracker()
        decoder.userInfo[ReaderLayoutPreferences.legacyGlobalDefaultsUserInfoKey] =
            ReaderLayoutLegacyGlobalDefaults(defaults: defaults)
        decoder.userInfo[ReaderLayoutPreferences.legacyMigrationTrackerUserInfoKey] = tracker
        if let migrationSafeArea {
            decoder.userInfo[ReaderLayoutPreferences.migrationSafeAreaUserInfoKey] = migrationSafeArea
        }
        if let data = defaults.data(forKey: key),
           let decoded = try? decoder.decode(ReaderBookAppearanceProfile.self, from: data) {
            return (decoded, tracker.didBackfillLegacyFields, tracker.hasDeferredVerticalWidgetMigration)
        }
        tracker.didBackfillLegacyFields = false
        tracker.hasDeferredVerticalWidgetMigration = false
        if let json = defaults.string(forKey: key),
           let data = json.data(using: .utf8),
           let decoded = try? decoder.decode(ReaderBookAppearanceProfile.self, from: data) {
            return (decoded, tracker.didBackfillLegacyFields, tracker.hasDeferredVerticalWidgetMigration)
        }
        return nil
    }

    static func decodeAppearanceProfile(
        defaults: UserDefaults,
        key: String,
        migrationSafeArea: UIEdgeInsets? = nil
    ) -> ReaderBookAppearanceProfile? {
        decodeAppearanceProfileWithMigrationInfo(
            defaults: defaults,
            key: key,
            migrationSafeArea: migrationSafeArea
        )?.profile
    }

    static func loadAndMigrateGlobalAppearance(
        from defaults: UserDefaults,
        migrationSafeArea: UIEdgeInsets? = nil
    ) -> ReaderBookAppearanceProfile? {
        guard let result = decodeAppearanceProfileWithMigrationInfo(
            defaults: defaults,
            key: Key.globalAppearance,
            migrationSafeArea: migrationSafeArea
        ) else {
            return nil
        }
        if result.didBackfillLegacyFields,
           !result.hasDeferredVerticalWidgetMigration,
           let data = try? JSONEncoder().encode(result.profile),
           let json = String(data: data, encoding: .utf8) {
            defaults.set(json, forKey: Key.globalAppearance)
        }
        return result.profile
    }

    static func loadAndMigrateBookAppearance(
        for bookID: String,
        from defaults: UserDefaults,
        migrationSafeArea: UIEdgeInsets? = nil
    ) -> ReaderBookAppearanceProfile? {
        let key = Key.bookAppearancePrefix + bookID
        guard let result = decodeAppearanceProfileWithMigrationInfo(
            defaults: defaults,
            key: key,
            migrationSafeArea: migrationSafeArea
        ) else {
            return nil
        }
        if result.didBackfillLegacyFields,
           !result.hasDeferredVerticalWidgetMigration,
           let data = try? JSONEncoder().encode(result.profile) {
            defaults.set(data, forKey: key)
        }
        return result.profile
    }

    static func notifyGlobalAppearanceUpdated(_ profile: ReaderBookAppearanceProfile?, in defaults: UserDefaults) {
        globalAppearanceUpdates.send((defaults, profile))
    }

    static func notifyGlobalAppearanceReloaded(in defaults: UserDefaults) {
        let profile = loadAndMigrateGlobalAppearance(from: defaults)
        globalAppearanceUpdates.send((defaults, profile))
    }

    static func notifyStandardLayoutReloaded(in defaults: UserDefaults) {
        NotificationCenter.default.post(name: standardLayoutReloaded, object: defaults)
    }

    static func notifyBookAppearanceUpdated(
        _ profile: ReaderBookAppearanceProfile,
        bookID: String,
        in defaults: UserDefaults
    ) {
        bookAppearanceUpdates.send((defaults, bookID, profile))
    }

    static func notifyThemeRemoved(removedIndex: Int, fallbackIndex: Int, in defaults: UserDefaults) {
        themeRemovedUpdates.send((defaults, removedIndex, fallbackIndex))
    }

    private func loadGlobalAppearance() -> ReaderBookAppearanceProfile? {
        Self.loadAndMigrateGlobalAppearance(from: defaults)
    }

    private func storeGlobalAppearance(_ profile: ReaderBookAppearanceProfile) throws {
        let data = try JSONEncoder().encode(profile)
        guard let json = String(data: data, encoding: .utf8) else {
            throw ReaderAppearanceError.invalid("无法编码全局阅读方案。")
        }
        defaults.set(json, forKey: Key.globalAppearance)
        globalAppearance = profile
        Self.globalAppearanceUpdates.send((defaults, profile))
    }

    private func loadBookAppearance(for bookID: String) -> ReaderBookAppearanceProfile? {
        Self.loadAndMigrateBookAppearance(for: bookID, from: defaults)
    }

    private func storeBookAppearance(_ profile: ReaderBookAppearanceProfile, for bookID: String) throws {
        let data = try JSONEncoder().encode(profile)
        defaults.set(data, forKey: Key.bookAppearancePrefix + bookID)
        // Deliver on the main actor before a second window can edit its cached copy.
        Self.bookAppearanceUpdates.send((defaults, bookID, profile))
    }

    private func updateBookAppearance(persist: Bool = true, _ update: (inout ReaderBookAppearanceProfile) -> Void) {
        guard let target = activeAppearanceTarget else { return }
        var next = target.profile
        update(&next)
        guard next != target.profile else { return }
        switch target {
        case .book(let bookID, _):
            if persist {
                try? storeBookAppearance(next, for: bookID)
            } else {
                bookAppearance?.saved = next
            }
        case .global:
            if persist {
                try? storeGlobalAppearance(next)
            } else {
                globalAppearance = next
            }
        }
    }

    var currentLayoutEditScopeToken: ReaderLayoutEditScopeToken {
        guard let target = activeAppearanceTarget else {
            return .standard
        }
        switch target {
        case .book(let bookID, _):
            return .book(bookID: bookID)
        case .global:
            return .global
        }
    }

    private static func scopeBadgeText(for token: ReaderLayoutEditScopeToken) -> String {
        switch token {
        case .standard:
            return String(localized: "默认设置")
        case .global:
            return String(localized: "全局方案")
        case .book:
            return String(localized: "仅本书")
        }
    }

    func makeLayoutEditSession(forceStandard: Bool = false) -> ReaderLayoutEditSession {
        if forceStandard {
            syncStandardPreferencesFromDefaults()
            let initial = standardLayout
            return ReaderLayoutEditSession(
                scopeToken: .standard,
                scopeBadgeText: Self.scopeBadgeText(for: .standard),
                forceStandard: true,
                initialLayout: initial,
                draft: initial
            )
        }
        let token = currentLayoutEditScopeToken
        let initial = layout
        return ReaderLayoutEditSession(
            scopeToken: token,
            scopeBadgeText: Self.scopeBadgeText(for: token),
            forceStandard: false,
            initialLayout: initial,
            draft: initial
        )
    }

    func commitLayoutEditSession(_ session: ReaderLayoutEditSession) throws {
        let validated = session.draft.validated()
        if session.forceStandard {
            standardLayout = validated
            persistStandardLayout(validated)
            Self.notifyStandardLayoutReloaded(in: defaults)
            return
        }
        guard currentLayoutEditScopeToken == session.scopeToken else {
            throw ReaderAppearanceError.invalid("当前编辑目标已变化（原目标：\(session.scopeBadgeText)），已阻止误写，请关闭后重新打开。")
        }
        try commitFullLayout(validated, for: session.scopeToken)
    }

    private func commitFullLayout(
        _ next: ReaderLayoutPreferences,
        for token: ReaderLayoutEditScopeToken
    ) throws {
        switch token {
        case .book(let bookID):
            guard case .book(let activeBookID, var profile) = activeAppearanceTarget,
                  activeBookID == bookID else {
                throw ReaderAppearanceError.invalid("当前书籍方案已变化，请关闭后重新打开。")
            }
            guard profile.unifiedLayout != next else { return }
            profile.unifiedLayout = next
            try storeBookAppearance(profile, for: bookID)
        case .global:
            guard case .global(var profile) = activeAppearanceTarget else {
                throw ReaderAppearanceError.invalid("全局方案状态已变化，请关闭后重新打开。")
            }
            guard profile.unifiedLayout != next else { return }
            profile.unifiedLayout = next
            try storeGlobalAppearance(profile)
        case .standard:
            guard standardLayout != next else { return }
            standardLayout = next
            persistStandardLayout(next)
            Self.notifyStandardLayoutReloaded(in: defaults)
        }
    }

    static func applyingBuiltInPreset(
        _ preset: ReaderLayoutPreset,
        to base: ReaderLayoutPreferences
    ) -> ReaderLayoutPreferences {
        var next = base
        next.layoutPresetID = preset.id
        next.alignmentRaw = preset.alignmentRaw
        next.lineSpacing = preset.lineSpacing
        next.horizontalPadding = preset.horizontalMargin
        next.verticalPadding = preset.topMargin
        next.topMargin = preset.topMargin
        next.bottomMargin = preset.bottomMargin
        next.widgetLeft = preset.widgetLeft
        next.widgetRight = preset.widgetRight
        next.widgetBottom = preset.widgetBottom
        next.widgetTitleLeft = preset.widgetTitleLeft
        next.widgetTitleTop = preset.widgetTitleTop
        next.headerHorizontalFollowsBody = true
        next.footerHorizontalFollowsBody = true
        next.headerVerticalFollowsBody = false
        next.footerVerticalFollowsBody = false
        next.headIndentCharacters = preset.typography.headIndentCharacters
        next.fontWeight = preset.typography.fontWeight
        next.wordSpacing = preset.typography.wordSpacing
        next.paragraphSpacing = preset.typography.paragraphSpacing
        next.titleWordSpacing = preset.typography.titleWordSpacing
        next.titleLineSpacing = preset.typography.titleLineSpacing
        next.titleTopSpacing = preset.typography.titleTopSpacing
        next.titleBottomSpacing = preset.typography.titleBottomSpacing
        next.titleFontWeight = preset.typography.titleFontWeight
        next.titleFontSizeOffset = preset.typography.titleFontSizeOffset
        return next
    }

    private func updateLayout<Value: Equatable>(_ path: WritableKeyPath<ReaderLayoutPreferences, Value>, value: Value, key: String) {
        guard layout[keyPath: path] != value else { return }
        var next = layout
        next[keyPath: path] = value
        if activeAppearanceTarget != nil {
            updateBookAppearance(persist: !isAdjustingTypography) { $0.unifiedLayout = next }
            return
        }
        standardLayout = next
        if !isAdjustingTypography {
            defaults.set(value, forKey: key)
            if key == Key.widgetTitleTop || key == Key.widgetBottom {
                defaults.set(true, forKey: Key.widgetVerticalMarginsAreRelative)
            }
        }
    }

    func setTypographyEditing(_ editing: Bool) {
        guard isAdjustingTypography != editing else { return }
        isAdjustingTypography = editing
        ReaderPerformance.event(editing ? "TypographyEditingBegin" : "TypographyEditingEnd")
        if !editing { persistLayout() }
    }

    /// 更新页眉 / 页脚模块（整份布局写入，槽位与 6 个兼容布尔键同步持久化）。
    func setPageInfoModuleEnabled(_ kind: ReaderPageInfoModuleKind, _ isOn: Bool) {
        var next = layout
        next.setPageInfoModuleEnabled(kind, isOn)
        applyPageInfoLayout(next)
    }

    private func applyPageInfoLayout(_ next: ReaderLayoutPreferences) {
        guard next != layout else { return }
        if let isDark = bookAppearanceIsDark {
            updateBookAppearance(persist: !isAdjustingTypography) { $0[isDark].layout = next }
            return
        }
        standardLayout = next
        if !isAdjustingTypography {
            let flags = next.pageInfoBars.legacyFlags
            defaults.set(flags.showChapterTitle, forKey: Key.showChapterTitle)
            defaults.set(flags.showTime, forKey: Key.showTime)
            defaults.set(flags.showBattery, forKey: Key.showBatteryView)
            defaults.set(flags.showBatteryLevel, forKey: Key.showBatteryLabel)
            defaults.set(flags.showChapterProgress, forKey: Key.showChapterProgress)
            defaults.set(flags.showBookProgress, forKey: Key.showBookProgress)
            if let data = try? JSONEncoder().encode(next.pageInfoBars.normalized()) {
                defaults.set(data, forKey: Key.pageInfoBars)
            }
        }
    }

    private func persistLayout() {
        if let target = activeAppearanceTarget {
            switch target {
            case .book(let bookID, let profile):
                try? storeBookAppearance(profile, for: bookID)
            case .global(let profile):
                try? storeGlobalAppearance(profile)
            }
            return
        }
        persistStandardLayout(standardLayout)
    }

    private func persistStandardLayout(_ layout: ReaderLayoutPreferences) {
        defaults.set(layout.fontName, forKey: Key.fontName)
        defaults.set(layout.fontSize, forKey: Key.fontSize)
        defaults.set(layout.layoutPresetID, forKey: Key.layoutPresetID)
        defaults.set(layout.alignmentRaw, forKey: Key.alignmentRaw)
        defaults.set(layout.lineSpacing, forKey: Key.lineSpacing)
        defaults.set(layout.horizontalPadding, forKey: Key.horizontalPadding)
        defaults.set(layout.verticalPadding, forKey: Key.verticalPadding)
        defaults.set(layout.topMargin, forKey: Key.topMargin)
        defaults.set(layout.bottomMargin, forKey: Key.bottomMargin)
        defaults.set(layout.widgetLeft, forKey: Key.widgetLeft)
        defaults.set(layout.widgetRight, forKey: Key.widgetRight)
        defaults.set(layout.widgetBottom, forKey: Key.widgetBottom)
        defaults.set(layout.widgetTitleLeft, forKey: Key.widgetTitleLeft)
        defaults.set(layout.widgetTitleTop, forKey: Key.widgetTitleTop)
        defaults.set(layout.widgetTitleRight, forKey: Key.widgetTitleRight)
        defaults.set(layout.widgetTitleBottom, forKey: Key.widgetTitleBottom)
        defaults.set(layout.widgetTop, forKey: Key.widgetTop)
        defaults.set(true, forKey: Key.widgetVerticalMarginsAreRelative)
        defaults.set(layout.headerHorizontalFollowsBody, forKey: Key.headerHorizontalFollowsBody)
        defaults.set(layout.footerHorizontalFollowsBody, forKey: Key.footerHorizontalFollowsBody)
        defaults.set(layout.headerVerticalFollowsBody, forKey: Key.headerVerticalFollowsBody)
        defaults.set(layout.footerVerticalFollowsBody, forKey: Key.footerVerticalFollowsBody)
        defaults.set(layout.headIndentCharacters, forKey: Key.headIndentCharacters)
        defaults.set(layout.fontWeight, forKey: Key.fontWeight)
        defaults.set(layout.wordSpacing, forKey: Key.wordSpacing)
        defaults.set(layout.paragraphSpacing, forKey: Key.paragraphSpacing)
        defaults.set(layout.titleWordSpacing, forKey: Key.titleWordSpacing)
        defaults.set(layout.titleLineSpacing, forKey: Key.titleLineSpacing)
        defaults.set(layout.titleTopSpacing, forKey: Key.titleTopSpacing)
        defaults.set(layout.titleBottomSpacing, forKey: Key.titleBottomSpacing)
        defaults.set(layout.titleFontWeight, forKey: Key.titleFontWeight)
        defaults.set(layout.titleFontSizeOffset, forKey: Key.titleFontSizeOffset)
        defaults.set(layout.titleAlignmentRaw, forKey: Key.titleAlignmentRaw)
        defaults.set(layout.typesetStyleRaw, forKey: Key.typesetStyle)
        defaults.set(layout.showChapterTitle, forKey: Key.showChapterTitle)
        defaults.set(layout.showChapterProgress, forKey: Key.showChapterProgress)
        defaults.set(layout.showBookProgress, forKey: Key.showBookProgress)
        defaults.set(layout.showTime, forKey: Key.showTime)
        defaults.set(layout.showBatteryView, forKey: Key.showBatteryView)
        defaults.set(layout.showBatteryLabel, forKey: Key.showBatteryLabel)
        if let pageInfoBarsData = try? JSONEncoder().encode(layout.pageInfoBars.normalized()) {
            defaults.set(pageInfoBarsData, forKey: Key.pageInfoBars)
        }
        defaults.set(layout.headerFontSize, forKey: Key.headerFontSize)
        defaults.set(layout.headerFontWeight, forKey: Key.headerFontWeight)
        defaults.set(layout.footerFontSize, forKey: Key.footerFontSize)
        defaults.set(layout.footerFontWeight, forKey: Key.footerFontWeight)
    }

    /// 将旧版绝对坐标的页眉上边距/页脚下边距一次性换算为新版「相对安全基准位置偏移」：
    /// 负数保持原值，非负数按旧版实际显示位置换算 `max(0, oldValue - baseline)`。
    /// 不硬编码设备安全区：若未显式传入且当前窗口尚未挂载，则延后至窗口就绪再执行，避免误用 `.zero` 覆盖标记。
    @discardableResult
    static func migrateWidgetVerticalMarginsToRelative(
        defaults: UserDefaults,
        verticalSafeArea: BackupVerticalSafeArea?
    ) -> Bool {
        migrateWidgetVerticalMarginsToRelative(
            defaults: defaults,
            safeAreaInsets: verticalSafeArea.map { UIEdgeInsets(top: $0.top, left: 0, bottom: $0.bottom, right: 0) }
        )
    }

    private struct WidgetVerticalMarginMigrationResolution {
        let widgetTitleTop: Double?
        let widgetBottom: Double?
        let shouldMarkRelative: Bool
        let didMigrateValues: Bool
        let hasDeferredMigration: Bool
    }

    private static func resolveWidgetVerticalMargins(
        defaults: UserDefaults,
        safeAreaInsets: UIEdgeInsets? = nil
    ) -> WidgetVerticalMarginMigrationResolution {
        let storedTitleTop = defaults.object(forKey: Key.widgetTitleTop) as? Double
        let storedBottom = defaults.object(forKey: Key.widgetBottom) as? Double
        guard !defaults.bool(forKey: Key.widgetVerticalMarginsAreRelative) else {
            return WidgetVerticalMarginMigrationResolution(
                widgetTitleTop: storedTitleTop,
                widgetBottom: storedBottom,
                shouldMarkRelative: false,
                didMigrateValues: false,
                hasDeferredMigration: false
            )
        }
        guard storedTitleTop != nil || storedBottom != nil else {
            return WidgetVerticalMarginMigrationResolution(
                widgetTitleTop: nil,
                widgetBottom: nil,
                shouldMarkRelative: true,
                didMigrateValues: false,
                hasDeferredMigration: false
            )
        }
        guard let resolvedSafeArea = safeAreaInsets ?? ReaderViewportLayout.currentWindowSafeAreaInsetsIfAvailable() else {
            return WidgetVerticalMarginMigrationResolution(
                widgetTitleTop: storedTitleTop,
                widgetBottom: storedBottom,
                shouldMarkRelative: false,
                didMigrateValues: false,
                hasDeferredMigration: true
            )
        }
        let migratedTitleTop = storedTitleTop.map {
            ReaderViewportLayout.migratedLegacyWidgetTitleTop($0, safeAreaTop: resolvedSafeArea.top)
        }
        let migratedBottom = storedBottom.map {
            ReaderViewportLayout.migratedLegacyWidgetBottom($0, safeAreaBottom: resolvedSafeArea.bottom)
        }
        return WidgetVerticalMarginMigrationResolution(
            widgetTitleTop: migratedTitleTop,
            widgetBottom: migratedBottom,
            shouldMarkRelative: true,
            didMigrateValues: true,
            hasDeferredMigration: false
        )
    }

    @discardableResult
    private static func persistWidgetVerticalMarginResolution(
        _ resolution: WidgetVerticalMarginMigrationResolution,
        to defaults: UserDefaults
    ) -> Bool {
        guard resolution.shouldMarkRelative else { return false }
        if resolution.didMigrateValues {
            if let migratedTitleTop = resolution.widgetTitleTop {
                defaults.set(migratedTitleTop, forKey: Key.widgetTitleTop)
            }
            if let migratedBottom = resolution.widgetBottom {
                defaults.set(migratedBottom, forKey: Key.widgetBottom)
            }
        }
        defaults.set(true, forKey: Key.widgetVerticalMarginsAreRelative)
        return resolution.didMigrateValues
    }

    @discardableResult
    static func migrateWidgetVerticalMarginsToRelative(
        defaults: UserDefaults,
        safeAreaInsets: UIEdgeInsets? = nil
    ) -> Bool {
        let resolution = resolveWidgetVerticalMargins(defaults: defaults, safeAreaInsets: safeAreaInsets)
        return persistWidgetVerticalMarginResolution(resolution, to: defaults)
    }

    /// 仅对单个旧版绝对坐标垂直边距值执行相对安全基准换算，不改动 `UserDefaults` 中的未包含字段，
    /// 也不重置共用的 `widgetVerticalMarginsAreRelative` 版本标记。
    nonisolated static func migratedLegacyVerticalWidgetMarginValue(
        forKey key: String,
        rawValue: Double,
        verticalSafeArea: BackupVerticalSafeArea
    ) -> Double? {
        migratedLegacyVerticalWidgetMarginValue(
            forKey: key,
            rawValue: rawValue,
            safeAreaInsets: UIEdgeInsets(top: verticalSafeArea.top, left: 0, bottom: verticalSafeArea.bottom, right: 0)
        )
    }

    nonisolated static func migratedLegacyVerticalWidgetMarginValue(
        forKey key: String,
        rawValue: Double,
        safeAreaInsets: UIEdgeInsets
    ) -> Double? {
        switch key {
        case Self.widgetTitleTopKey:
            return ReaderViewportLayout.migratedLegacyWidgetTitleTop(
                rawValue,
                safeAreaTop: safeAreaInsets.top
            )
        case Self.widgetBottomKey:
            return ReaderViewportLayout.migratedLegacyWidgetBottom(
                rawValue,
                safeAreaBottom: safeAreaInsets.bottom
            )
        default:
            return nil
        }
    }

    private struct ExtraSpaceMarginMigrationResolution {
        let topMargin: Double?
        let bottomMargin: Double?
        let shouldMarkExtraSpace: Bool
        let didMigrateValues: Bool
    }

    private static func resolveExtraSpaceMargins(
        defaults: UserDefaults,
        preset: ReaderLayoutPreset,
        deviceClass: ReaderLayoutPreset.DeviceClass,
        verticalMargins: WidgetVerticalMarginMigrationResolution? = nil
    ) -> ExtraSpaceMarginMigrationResolution {
        let storedTop = defaults.object(forKey: Key.topMargin) as? Double
        let storedBottom = defaults.object(forKey: Key.bottomMargin) as? Double
        guard !defaults.bool(forKey: Key.marginsAreExtraSpace) else {
            return ExtraSpaceMarginMigrationResolution(
                topMargin: storedTop,
                bottomMargin: storedBottom,
                shouldMarkExtraSpace: false,
                didMigrateValues: false
            )
        }
        guard storedTop != nil || storedBottom != nil else {
            return ExtraSpaceMarginMigrationResolution(
                topMargin: nil,
                bottomMargin: nil,
                shouldMarkExtraSpace: true,
                didMigrateValues: false
            )
        }
        // 旧 iPad 预设（44/87/60）由 init 整体换回当前预设，这里不动，免得改了数值认不出来。
        let storedHorizontal = defaults.object(forKey: Key.horizontalPadding) as? Double
        guard !(storedHorizontal == 44 && storedTop == 87 && storedBottom == 60) else {
            return ExtraSpaceMarginMigrationResolution(
                topMargin: storedTop,
                bottomMargin: storedBottom,
                shouldMarkExtraSpace: true,
                didMigrateValues: false
            )
        }
        let safeArea: UIEdgeInsets
        switch deviceClass {
        case .notch: safeArea = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        case .phone: safeArea = UIEdgeInsets(top: 20, left: 0, bottom: 0, right: 0)
        case .pad: safeArea = UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0)
        }
        func stored(_ key: String, _ fallback: Double) -> CGFloat {
            CGFloat(defaults.object(forKey: key) as? Double ?? fallback)
        }
        let verticalAlreadyRelative = verticalMargins.map { !$0.hasDeferredMigration }
            ?? defaults.bool(forKey: Key.widgetVerticalMarginsAreRelative)
        let rawWidgetBottom = verticalMargins?.widgetBottom ?? (defaults.object(forKey: Key.widgetBottom) as? Double)
        let rawWidgetTitleTop = verticalMargins?.widgetTitleTop ?? (defaults.object(forKey: Key.widgetTitleTop) as? Double)
        let resolvedWidgetBottom: CGFloat = {
            guard let raw = rawWidgetBottom else {
                return CGFloat(preset.widgetBottom)
            }
            return verticalAlreadyRelative
                ? CGFloat(raw)
                : CGFloat(ReaderViewportLayout.migratedLegacyWidgetBottom(raw, safeAreaBottom: safeArea.bottom))
        }()
        let resolvedWidgetTitleTop: CGFloat = {
            guard let raw = rawWidgetTitleTop else {
                return CGFloat(preset.widgetTitleTop)
            }
            return verticalAlreadyRelative
                ? CGFloat(raw)
                : CGFloat(ReaderViewportLayout.migratedLegacyWidgetTitleTop(raw, safeAreaTop: safeArea.top))
        }()
        let resolvedTitleLeft = stored(Key.widgetTitleLeft, preset.widgetTitleLeft)
        let widgets = ReaderPageWidgetInsets(
            left: stored(Key.widgetLeft, preset.widgetLeft),
            right: stored(Key.widgetRight, preset.widgetRight),
            bottom: resolvedWidgetBottom,
            titleLeft: resolvedTitleLeft,
            titleTop: resolvedWidgetTitleTop,
            titleRight: stored(Key.widgetTitleRight, resolvedTitleLeft),
            titleBottom: 0,
            top: 0
        )
        let visibility = ReaderPageInfoVisibility(
            showChapterTitle: defaults.object(forKey: Key.showChapterTitle) as? Bool ?? true,
            showChapterProgress: defaults.object(forKey: Key.showChapterProgress) as? Bool ?? true,
            showBookProgress: defaults.bool(forKey: Key.showBookProgress),
            showTime: defaults.bool(forKey: Key.showTime),
            showBattery: defaults.bool(forKey: Key.showBatteryView),
            showBatteryLevel: defaults.bool(forKey: Key.showBatteryLabel)
        )
        let isScroll = (defaults.object(forKey: Key.turnPageType) as? Int) == 3
        let protected = ReaderViewportLayout.protectedInsets(
            safeAreaInsets: safeArea, widgetInsets: widgets, visibility: visibility, isScroll: isScroll
        )
        return ExtraSpaceMarginMigrationResolution(
            topMargin: storedTop.map { max(0, $0 - Double(protected.top)).rounded() },
            bottomMargin: storedBottom.map { max(0, $0 - Double(protected.bottom)).rounded() },
            shouldMarkExtraSpace: true,
            didMigrateValues: true
        )
    }

    private static func persistExtraSpaceMarginResolution(
        _ resolution: ExtraSpaceMarginMigrationResolution,
        to defaults: UserDefaults
    ) {
        guard resolution.shouldMarkExtraSpace else { return }
        defaults.set(true, forKey: Key.marginsAreExtraSpace)
        guard resolution.didMigrateValues else { return }
        if let migratedTop = resolution.topMargin {
            defaults.set(migratedTop, forKey: Key.topMargin)
        }
        if let migratedBottom = resolution.bottomMargin {
            defaults.set(migratedBottom, forKey: Key.bottomMargin)
        }
    }

    /// 旧版本（构建 39 及以前）存的上/下边距是「正文到屏幕边的距离」，而且只有超过状态栏、页眉标题
    /// 或页脚占的位置才生效；现在改成在这些位置之外「额外」留的空白。换算一次：减去旧版本本来就会让出的那段，
    /// 保持老用户的版面不变（默认值 72/46 等都换成 0）。窗口安全区此时还拿不到，按各设备类型的常见值估。
    static func migrateMarginsToExtraSpace(
        defaults: UserDefaults,
        preset: ReaderLayoutPreset,
        deviceClass: ReaderLayoutPreset.DeviceClass
    ) {
        let resolution = resolveExtraSpaceMargins(defaults: defaults, preset: preset, deviceClass: deviceClass)
        persistExtraSpaceMarginResolution(resolution, to: defaults)
    }

    static var defaultDeviceClass: ReaderLayoutPreset.DeviceClass {
        // 按当前窗口判断，而不是设备型号 / 主屏：分屏、台前调度与折叠屏展开后随窗口变化。
        WindowMetrics.current.readerDeviceClass
    }
}
