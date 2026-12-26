//
//  ReaderLayoutPresetLibrary.swift
//  mtsk
//

import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// 排版方案中保存的字体规格，明确区分「不指定字体」「系统默认字体」「指定字体」。
enum ReaderLayoutFontSpec: Codable, Equatable, Hashable, Sendable {
    case unspecified
    case system
    case named(postScriptName: String, displayName: String)

    enum Resolution: Equatable, Sendable {
        case keepCurrent
        case apply(fontName: String)
        case missing(displayName: String, postScriptName: String)
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case postScriptName
        case displayName
    }

    private enum Mode: String, Codable {
        case unspecified
        case system
        case named
    }

    var savesFont: Bool {
        self != .unspecified
    }

    var displayTitle: String {
        switch self {
        case .unspecified:
            return String(localized: "不保存字体")
        case .system:
            return String(localized: "系统默认")
        case .named(let postScriptName, let displayName):
            let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? postScriptName : trimmed
        }
    }

    @MainActor
    static func capturing(
        fontName: String,
        appearanceLibrary: ReaderAppearanceLibrary = .shared
    ) -> ReaderLayoutFontSpec {
        let trimmed = fontName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .system }
        let importedTitle = appearanceLibrary.fonts.first(where: { $0.postScriptName == trimmed })?.title
        let presetTitle = ReaderFontOption.presets.first(where: { $0.fontName == trimmed })?.title
        let displayName = importedTitle ?? presetTitle ?? ReaderFontOption.title(for: trimmed)
        return .named(postScriptName: trimmed, displayName: displayName)
    }

    @MainActor
    func resolve(appearanceLibrary: ReaderAppearanceLibrary = .shared) -> Resolution {
        switch self {
        case .unspecified:
            return .keepCurrent
        case .system:
            return .apply(fontName: "")
        case .named(let postScriptName, let displayName):
            let trimmed = postScriptName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .keepCurrent }
            if appearanceLibrary.fonts.contains(where: { $0.postScriptName == trimmed }) {
                if appearanceLibrary.fontOptions.contains(where: { $0.fontName == trimmed }) {
                    return .apply(fontName: trimmed)
                }
                return .missing(
                    displayName: displayName.isEmpty ? trimmed : displayName,
                    postScriptName: trimmed
                )
            }
            let normalized = ReaderFontOption.normalizedFontName(trimmed)
            if !normalized.isEmpty {
                return .apply(fontName: normalized)
            }
            return .missing(
                displayName: displayName.isEmpty ? trimmed : displayName,
                postScriptName: trimmed
            )
        }
    }

    @MainActor
    func isAvailable(in appearanceLibrary: ReaderAppearanceLibrary = .shared) -> Bool {
        missingDisplayName(in: appearanceLibrary) == nil
    }

    @MainActor
    func missingDisplayName(in appearanceLibrary: ReaderAppearanceLibrary = .shared) -> String? {
        if case .missing(let displayName, _) = resolve(appearanceLibrary: appearanceLibrary) {
            return displayName
        }
        return nil
    }

    func matches(currentFontName: String) -> Bool {
        switch self {
        case .unspecified:
            return true
        case .system:
            return currentFontName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .named(let postScriptName, _):
            let trimmedCurrent = currentFontName.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedCurrent == postScriptName {
                return true
            }
            let normalizedSpec = ReaderFontOption.normalizedFontName(postScriptName)
            let normalizedCurrent = ReaderFontOption.normalizedFontName(trimmedCurrent)
            return !normalizedSpec.isEmpty && normalizedSpec == normalizedCurrent
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try container.decode(Mode.self, forKey: .mode)
        switch mode {
        case .unspecified:
            self = .unspecified
        case .system:
            self = .system
        case .named:
            let rawPostScript = try container.decode(String.self, forKey: .postScriptName)
            let postScriptName = rawPostScript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !postScriptName.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .postScriptName,
                    in: container,
                    debugDescription: "Named font requires a non-empty postScriptName."
                )
            }
            let rawDisplay = try container.decodeIfPresent(String.self, forKey: .displayName)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (rawDisplay?.isEmpty == false) ? rawDisplay! : postScriptName
            self = .named(postScriptName: postScriptName, displayName: displayName)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unspecified:
            try container.encode(Mode.unspecified, forKey: .mode)
        case .system:
            try container.encode(Mode.system, forKey: .mode)
        case .named(let postScriptName, let displayName):
            try container.encode(Mode.named, forKey: .mode)
            try container.encode(postScriptName, forKey: .postScriptName)
            try container.encode(displayName, forKey: .displayName)
        }
    }
}

/// 覆盖已有自定义排版方案时对字体字段的更新策略，明确区分保留原字体引用、替换为当前字体与不指定字体。
enum ReaderLayoutPresetFontUpdateChoice: Equatable, Hashable, Sendable {
    /// 保留模板原字体规格（当前设备未安装该字体时仍保留原 PostScript 标识）。
    case keepExisting
    /// 使用当前草稿的字体重新捕获字体规格。
    case useCurrentFont
    /// 清除保存字体，应用方案时保留阅读器当前字体。
    case unspecified

    @MainActor
    static func defaultChoice(
        for existing: ReaderLayoutFontSpec,
        currentFontName: String,
        appearanceLibrary: ReaderAppearanceLibrary = .shared
    ) -> ReaderLayoutPresetFontUpdateChoice {
        switch existing {
        case .unspecified:
            return .unspecified
        case .system, .named:
            if !existing.isAvailable(in: appearanceLibrary) {
                return .keepExisting
            }
            return existing.matches(currentFontName: currentFontName) ? .keepExisting : .useCurrentFont
        }
    }

    @MainActor
    func resolved(
        existing: ReaderLayoutFontSpec,
        currentFontName: String,
        appearanceLibrary: ReaderAppearanceLibrary = .shared
    ) -> ReaderLayoutFontSpec {
        switch self {
        case .keepExisting:
            return existing
        case .useCurrentFont:
            return ReaderLayoutFontSpec.capturing(
                fontName: currentFontName,
                appearanceLibrary: appearanceLibrary
            )
        case .unspecified:
            return .unspecified
        }
    }
}

/// 排版方案完整参数快照，覆盖正文、章首标题、排版算法、页眉、页脚及水平边距跟随开关。
struct ReaderLayoutSnapshot: Codable, Equatable, Hashable, Sendable {
    var fontSize: Double
    var fontWeight: Double
    var lineSpacing: Double
    var paragraphSpacing: Double
    var wordSpacing: Double
    var headIndentCharacters: Double
    var alignmentRaw: Int
    var horizontalPadding: Double
    var topMargin: Double
    var bottomMargin: Double
    var typesetStyleRaw: Int

    var titleFontSizeOffset: Double
    var titleFontWeight: Double
    var titleLineSpacing: Double
    var titleTopSpacing: Double
    var titleBottomSpacing: Double
    var titleWordSpacing: Double
    var titleAlignmentRaw: Int

    var headerFontSize: Double
    var headerFontWeight: Double
    var widgetTitleTop: Double
    var widgetTitleLeft: Double
    var widgetTitleRight: Double
    var widgetTitleBottom: Double
    var widgetTop: Double
    var headerHorizontalFollowsBody: Bool
    var headerVerticalFollowsBody: Bool

    var footerFontSize: Double
    var footerFontWeight: Double
    var widgetBottom: Double
    var widgetLeft: Double
    var widgetRight: Double
    var footerHorizontalFollowsBody: Bool
    var footerVerticalFollowsBody: Bool
    /// 页眉 / 页脚四槽位模块配置：页眉 / 页脚内容的唯一状态来源；旧快照无此字段时由 6 个旧开关迁移。
    var pageInfoBars: ReaderPageInfoBars

    /// 旧版 6 个兼容开关：均为由 `pageInfoBars` 推导的计算属性（读写直接映射槽位），
    /// 仅用于旧调用与旧配置文件的兼容读写。
    var showChapterTitle: Bool {
        get { pageInfoBars.legacyFlags.showChapterTitle }
        set { pageInfoBars.setLegacyModuleEnabled(.chapterTitle, newValue) }
    }
    var showChapterProgress: Bool {
        get { pageInfoBars.legacyFlags.showChapterProgress }
        set { pageInfoBars.setLegacyModuleEnabled(.chapterPage, newValue) }
    }
    var showBookProgress: Bool {
        get { pageInfoBars.legacyFlags.showBookProgress }
        set { pageInfoBars.setLegacyModuleEnabled(.bookProgress, newValue) }
    }
    var showTime: Bool {
        get { pageInfoBars.legacyFlags.showTime }
        set { pageInfoBars.setLegacyModuleEnabled(.time, newValue) }
    }
    var showBatteryView: Bool {
        get { pageInfoBars.legacyFlags.showBattery }
        set { pageInfoBars.setLegacyModuleEnabled(.batteryIcon, newValue) }
    }
    var showBatteryLabel: Bool {
        get { pageInfoBars.legacyFlags.showBatteryLevel }
        set { pageInfoBars.setLegacyModuleEnabled(.batteryLevel, newValue) }
    }

    init(
        fontSize: Double = 20,
        fontWeight: Double = 0,
        lineSpacing: Double = 10,
        paragraphSpacing: Double = 14,
        wordSpacing: Double = 0,
        headIndentCharacters: Double = 2,
        alignmentRaw: Int = ReaderLayoutPreset.defaultAlignmentRaw,
        horizontalPadding: Double = 20,
        topMargin: Double = 0,
        bottomMargin: Double = 0,
        typesetStyleRaw: Int = ReaderTypesetStyle.classic.rawValue,
        titleFontSizeOffset: Double = 1,
        titleFontWeight: Double = 5,
        titleLineSpacing: Double = 10,
        titleTopSpacing: Double = ReaderTypographyLimits.defaultTitleTopSpacing,
        titleBottomSpacing: Double = ReaderTypographyLimits.defaultTitleBottomSpacing,
        titleWordSpacing: Double = 0,
        titleAlignmentRaw: Int = 0,
        showChapterTitle: Bool = true,
        headerFontSize: Double = 12,
        headerFontWeight: Double = 0,
        widgetTitleTop: Double = 0,
        widgetTitleLeft: Double = 0,
        widgetTitleRight: Double? = nil,
        widgetTitleBottom: Double = 0,
        widgetTop: Double = 0,
        headerHorizontalFollowsBody: Bool = true,
        headerVerticalFollowsBody: Bool = false,
        showChapterProgress: Bool = true,
        showBookProgress: Bool = true,
        showTime: Bool = false,
        showBatteryView: Bool = false,
        showBatteryLabel: Bool = false,
        footerFontSize: Double = ReaderPageFooterStyle.defaultFontSize,
        footerFontWeight: Double = ReaderPageFooterStyle.defaultFontWeight,
        widgetBottom: Double = 0,
        widgetLeft: Double = 0,
        widgetRight: Double = 0,
        footerHorizontalFollowsBody: Bool = true,
        footerVerticalFollowsBody: Bool = false,
        pageInfoBars: ReaderPageInfoBars? = nil
    ) {
        self.fontSize = fontSize
        self.fontWeight = fontWeight
        self.lineSpacing = lineSpacing
        self.paragraphSpacing = paragraphSpacing
        self.wordSpacing = wordSpacing
        self.headIndentCharacters = headIndentCharacters
        self.alignmentRaw = alignmentRaw
        self.horizontalPadding = horizontalPadding
        self.topMargin = topMargin
        self.bottomMargin = bottomMargin
        self.typesetStyleRaw = typesetStyleRaw
        self.titleFontSizeOffset = titleFontSizeOffset
        self.titleFontWeight = titleFontWeight
        self.titleLineSpacing = titleLineSpacing
        self.titleTopSpacing = titleTopSpacing
        self.titleBottomSpacing = titleBottomSpacing
        self.titleWordSpacing = titleWordSpacing
        self.titleAlignmentRaw = titleAlignmentRaw
        self.headerFontSize = headerFontSize
        self.headerFontWeight = headerFontWeight
        self.widgetTitleTop = widgetTitleTop
        self.widgetTitleLeft = widgetTitleLeft
        self.widgetTitleRight = widgetTitleRight ?? widgetTitleLeft
        self.widgetTitleBottom = widgetTitleBottom
        self.widgetTop = widgetTop
        self.headerHorizontalFollowsBody = headerHorizontalFollowsBody
        self.headerVerticalFollowsBody = headerVerticalFollowsBody
        self.footerFontSize = footerFontSize
        self.footerFontWeight = footerFontWeight
        self.widgetBottom = widgetBottom
        self.widgetLeft = widgetLeft
        self.widgetRight = widgetRight
        self.footerHorizontalFollowsBody = footerHorizontalFollowsBody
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

    private enum CodingKeys: String, CodingKey {
        case fontSize
        case fontWeight
        case lineSpacing
        case paragraphSpacing
        case wordSpacing
        case headIndentCharacters
        case alignmentRaw
        case horizontalPadding
        case topMargin
        case bottomMargin
        case typesetStyleRaw
        case titleFontSizeOffset
        case titleFontWeight
        case titleLineSpacing
        case titleTopSpacing
        case titleBottomSpacing
        case titleWordSpacing
        case titleAlignmentRaw
        case showChapterTitle
        case headerFontSize
        case headerFontWeight
        case widgetTitleTop
        case widgetTitleLeft
        case widgetTitleRight
        case widgetTitleBottom
        case widgetTop
        case headerHorizontalFollowsBody
        case headerVerticalFollowsBody
        case showChapterProgress
        case showBookProgress
        case showTime
        case showBatteryView
        case showBatteryLabel
        case footerFontSize
        case footerFontWeight
        case widgetBottom
        case widgetLeft
        case widgetRight
        case footerHorizontalFollowsBody
        case footerVerticalFollowsBody
        case pageInfoBars
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case titleParagraphSpacing // 兼容旧版 v2 排版方案读写（写入下间距以保证旧端正常导入）
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
        let fontSize = try container.decode(Double.self, forKey: .fontSize)
        let fontWeight = try container.decode(Double.self, forKey: .fontWeight)
        let lineSpacing = try container.decode(Double.self, forKey: .lineSpacing)
        let paragraphSpacing = try container.decode(Double.self, forKey: .paragraphSpacing)
        let wordSpacing = try container.decode(Double.self, forKey: .wordSpacing)
        let headIndentCharacters = try container.decode(Double.self, forKey: .headIndentCharacters)
        let alignmentRaw = try container.decode(Int.self, forKey: .alignmentRaw)
        let horizontalPadding = try container.decode(Double.self, forKey: .horizontalPadding)
        let topMargin = try container.decode(Double.self, forKey: .topMargin)
        let bottomMargin = try container.decode(Double.self, forKey: .bottomMargin)
        let typesetStyleRaw = try container.decode(Int.self, forKey: .typesetStyleRaw)
        let titleFontSizeOffset = try container.decode(Double.self, forKey: .titleFontSizeOffset)
        let titleFontWeight = try container.decode(Double.self, forKey: .titleFontWeight)
        let titleLineSpacing = try container.decode(Double.self, forKey: .titleLineSpacing)
        let titleTopSpacing = try container.decodeIfPresent(Double.self, forKey: .titleTopSpacing)
            ?? ReaderTypographyLimits.defaultTitleTopSpacing
        let titleBottomSpacing: Double
        if let explicitBottom = try container.decodeIfPresent(Double.self, forKey: .titleBottomSpacing) {
            titleBottomSpacing = explicitBottom
        } else if let legacy = try legacyContainer.decodeIfPresent(Double.self, forKey: .titleParagraphSpacing) {
            titleBottomSpacing = legacy
        } else {
            titleBottomSpacing = ReaderTypographyLimits.defaultTitleBottomSpacing
        }
        let titleWordSpacing = try container.decode(Double.self, forKey: .titleWordSpacing)
        let titleAlignmentRaw = try container.decode(Int.self, forKey: .titleAlignmentRaw)
        // 旧版 6 个开关：仅在快照没有 pageInfoBars 时作为迁移来源；存在槽位配置时以槽位为准。
        let legacyShowChapterTitle = try container.decode(Bool.self, forKey: .showChapterTitle)
        let headerFontSize = try container.decode(Double.self, forKey: .headerFontSize)
        let headerFontWeight = try container.decode(Double.self, forKey: .headerFontWeight)
        let widgetTitleTop = try container.decode(Double.self, forKey: .widgetTitleTop)
        let widgetTitleLeft = try container.decode(Double.self, forKey: .widgetTitleLeft)
        let widgetTitleRight = try container.decodeIfPresent(Double.self, forKey: .widgetTitleRight) ?? widgetTitleLeft
        let widgetTitleBottom = try container.decodeIfPresent(Double.self, forKey: .widgetTitleBottom) ?? 0
        let widgetTop = try container.decodeIfPresent(Double.self, forKey: .widgetTop) ?? 0
        let headerHorizontalFollowsBody = try container.decodeIfPresent(Bool.self, forKey: .headerHorizontalFollowsBody) ?? true
        let headerVerticalFollowsBody = try container.decodeIfPresent(Bool.self, forKey: .headerVerticalFollowsBody)
            ?? (abs(widgetTitleTop - topMargin) < 0.01 && abs(widgetTitleBottom - bottomMargin) < 0.01)
        let legacyShowChapterProgress = try container.decode(Bool.self, forKey: .showChapterProgress)
        let legacyShowBookProgress = try container.decode(Bool.self, forKey: .showBookProgress)
        let legacyShowTime = try container.decode(Bool.self, forKey: .showTime)
        let legacyShowBatteryView = try container.decode(Bool.self, forKey: .showBatteryView)
        let legacyShowBatteryLabel = try container.decode(Bool.self, forKey: .showBatteryLabel)
        let footerFontSize = try container.decode(Double.self, forKey: .footerFontSize)
        let footerFontWeight = try container.decode(Double.self, forKey: .footerFontWeight)
        let widgetBottom = try container.decode(Double.self, forKey: .widgetBottom)
        let widgetLeft = try container.decode(Double.self, forKey: .widgetLeft)
        let widgetRight = try container.decode(Double.self, forKey: .widgetRight)
        let footerHorizontalFollowsBody = try container.decodeIfPresent(Bool.self, forKey: .footerHorizontalFollowsBody) ?? true
        let footerVerticalFollowsBody = try container.decodeIfPresent(Bool.self, forKey: .footerVerticalFollowsBody)
            ?? (abs(widgetTop - topMargin) < 0.01 && abs(widgetBottom - bottomMargin) < 0.01)
        let pageInfoBars: ReaderPageInfoBars
        if let decodedBars = try? container.decodeIfPresent(ReaderPageInfoBars.self, forKey: .pageInfoBars) {
            pageInfoBars = decodedBars.normalized()
        } else {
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
            fontSize: fontSize,
            fontWeight: fontWeight,
            lineSpacing: lineSpacing,
            paragraphSpacing: paragraphSpacing,
            wordSpacing: wordSpacing,
            headIndentCharacters: headIndentCharacters,
            alignmentRaw: alignmentRaw,
            horizontalPadding: horizontalPadding,
            topMargin: topMargin,
            bottomMargin: bottomMargin,
            typesetStyleRaw: typesetStyleRaw,
            titleFontSizeOffset: titleFontSizeOffset,
            titleFontWeight: titleFontWeight,
            titleLineSpacing: titleLineSpacing,
            titleTopSpacing: titleTopSpacing,
            titleBottomSpacing: titleBottomSpacing,
            titleWordSpacing: titleWordSpacing,
            titleAlignmentRaw: titleAlignmentRaw,
            showChapterTitle: legacyShowChapterTitle,
            headerFontSize: headerFontSize,
            headerFontWeight: headerFontWeight,
            widgetTitleTop: widgetTitleTop,
            widgetTitleLeft: widgetTitleLeft,
            widgetTitleRight: widgetTitleRight,
            widgetTitleBottom: widgetTitleBottom,
            widgetTop: widgetTop,
            headerHorizontalFollowsBody: headerHorizontalFollowsBody,
            headerVerticalFollowsBody: headerVerticalFollowsBody,
            showChapterProgress: legacyShowChapterProgress,
            showBookProgress: legacyShowBookProgress,
            showTime: legacyShowTime,
            showBatteryView: legacyShowBatteryView,
            showBatteryLabel: legacyShowBatteryLabel,
            footerFontSize: footerFontSize,
            footerFontWeight: footerFontWeight,
            widgetBottom: widgetBottom,
            widgetLeft: widgetLeft,
            widgetRight: widgetRight,
            footerHorizontalFollowsBody: footerHorizontalFollowsBody,
            footerVerticalFollowsBody: footerVerticalFollowsBody,
            pageInfoBars: pageInfoBars
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var legacyContainer = encoder.container(keyedBy: LegacyCodingKeys.self)
        try container.encode(fontSize, forKey: .fontSize)
        try container.encode(fontWeight, forKey: .fontWeight)
        try container.encode(lineSpacing, forKey: .lineSpacing)
        try container.encode(paragraphSpacing, forKey: .paragraphSpacing)
        try container.encode(wordSpacing, forKey: .wordSpacing)
        try container.encode(headIndentCharacters, forKey: .headIndentCharacters)
        try container.encode(alignmentRaw, forKey: .alignmentRaw)
        try container.encode(horizontalPadding, forKey: .horizontalPadding)
        try container.encode(topMargin, forKey: .topMargin)
        try container.encode(bottomMargin, forKey: .bottomMargin)
        try container.encode(typesetStyleRaw, forKey: .typesetStyleRaw)
        try container.encode(titleFontSizeOffset, forKey: .titleFontSizeOffset)
        try container.encode(titleFontWeight, forKey: .titleFontWeight)
        try container.encode(titleLineSpacing, forKey: .titleLineSpacing)
        try container.encode(titleTopSpacing, forKey: .titleTopSpacing)
        try container.encode(titleBottomSpacing, forKey: .titleBottomSpacing)
        try legacyContainer.encode(titleBottomSpacing, forKey: .titleParagraphSpacing)
        try container.encode(titleWordSpacing, forKey: .titleWordSpacing)
        try container.encode(titleAlignmentRaw, forKey: .titleAlignmentRaw)
        try container.encode(showChapterTitle, forKey: .showChapterTitle)
        try container.encode(headerFontSize, forKey: .headerFontSize)
        try container.encode(headerFontWeight, forKey: .headerFontWeight)
        try container.encode(widgetTitleTop, forKey: .widgetTitleTop)
        try container.encode(widgetTitleLeft, forKey: .widgetTitleLeft)
        try container.encode(widgetTitleRight, forKey: .widgetTitleRight)
        try container.encode(widgetTitleBottom, forKey: .widgetTitleBottom)
        try container.encode(widgetTop, forKey: .widgetTop)
        try container.encode(headerHorizontalFollowsBody, forKey: .headerHorizontalFollowsBody)
        try container.encode(headerVerticalFollowsBody, forKey: .headerVerticalFollowsBody)
        try container.encode(showChapterProgress, forKey: .showChapterProgress)
        try container.encode(showBookProgress, forKey: .showBookProgress)
        try container.encode(showTime, forKey: .showTime)
        try container.encode(showBatteryView, forKey: .showBatteryView)
        try container.encode(showBatteryLabel, forKey: .showBatteryLabel)
        try container.encode(footerFontSize, forKey: .footerFontSize)
        try container.encode(footerFontWeight, forKey: .footerFontWeight)
        try container.encode(widgetBottom, forKey: .widgetBottom)
        try container.encode(widgetLeft, forKey: .widgetLeft)
        try container.encode(widgetRight, forKey: .widgetRight)
        try container.encode(footerHorizontalFollowsBody, forKey: .footerHorizontalFollowsBody)
        try container.encode(footerVerticalFollowsBody, forKey: .footerVerticalFollowsBody)
        try container.encode(pageInfoBars, forKey: .pageInfoBars)
    }

    init(from layout: ReaderLayoutPreferences) {
        self.init(
            fontSize: layout.fontSize,
            fontWeight: layout.fontWeight,
            lineSpacing: layout.lineSpacing,
            paragraphSpacing: layout.paragraphSpacing,
            wordSpacing: layout.wordSpacing,
            headIndentCharacters: layout.headIndentCharacters,
            alignmentRaw: layout.alignmentRaw,
            horizontalPadding: layout.horizontalPadding,
            topMargin: layout.topMargin,
            bottomMargin: layout.bottomMargin,
            typesetStyleRaw: layout.typesetStyleRaw,
            titleFontSizeOffset: layout.titleFontSizeOffset,
            titleFontWeight: layout.titleFontWeight,
            titleLineSpacing: layout.titleLineSpacing,
            titleTopSpacing: layout.titleTopSpacing,
            titleBottomSpacing: layout.titleBottomSpacing,
            titleWordSpacing: layout.titleWordSpacing,
            titleAlignmentRaw: layout.titleAlignmentRaw,
            showChapterTitle: layout.showChapterTitle,
            headerFontSize: layout.headerFontSize,
            headerFontWeight: layout.headerFontWeight,
            widgetTitleTop: layout.widgetTitleTop,
            widgetTitleLeft: layout.widgetTitleLeft,
            widgetTitleRight: layout.widgetTitleRight,
            widgetTitleBottom: layout.widgetTitleBottom,
            widgetTop: layout.widgetTop,
            headerHorizontalFollowsBody: layout.headerHorizontalFollowsBody,
            headerVerticalFollowsBody: layout.headerVerticalFollowsBody,
            showChapterProgress: layout.showChapterProgress,
            showBookProgress: layout.showBookProgress,
            showTime: layout.showTime,
            showBatteryView: layout.showBatteryView,
            showBatteryLabel: layout.showBatteryLabel,
            footerFontSize: layout.footerFontSize,
            footerFontWeight: layout.footerFontWeight,
            widgetBottom: layout.widgetBottom,
            widgetLeft: layout.widgetLeft,
            widgetRight: layout.widgetRight,
            footerHorizontalFollowsBody: layout.footerHorizontalFollowsBody,
            footerVerticalFollowsBody: layout.footerVerticalFollowsBody,
            pageInfoBars: layout.pageInfoBars
        )
    }

    init(builtIn preset: ReaderLayoutPreset, fontSize: Double = 20) {
        self.init(
            fontSize: ReaderTypographyLimits.clamped(fontSize, to: ReaderTypographyLimits.fontSize),
            fontWeight: preset.typography.fontWeight,
            lineSpacing: preset.lineSpacing,
            paragraphSpacing: preset.paragraphSpacing,
            wordSpacing: preset.typography.wordSpacing,
            headIndentCharacters: preset.typography.headIndentCharacters,
            alignmentRaw: preset.alignmentRaw,
            horizontalPadding: preset.horizontalMargin,
            topMargin: preset.topMargin,
            bottomMargin: preset.bottomMargin,
            typesetStyleRaw: ReaderTypesetStyle.classic.rawValue,
            titleFontSizeOffset: preset.typography.titleFontSizeOffset,
            titleFontWeight: preset.typography.titleFontWeight,
            titleLineSpacing: preset.typography.titleLineSpacing,
            titleTopSpacing: preset.typography.titleTopSpacing,
            titleBottomSpacing: preset.typography.titleBottomSpacing,
            titleWordSpacing: preset.typography.titleWordSpacing,
            titleAlignmentRaw: preset.typography.titleAlignmentRaw,
            showChapterTitle: true,
            headerFontSize: 12,
            headerFontWeight: 0,
            widgetTitleTop: preset.widgetTitleTop,
            widgetTitleLeft: preset.widgetTitleLeft,
            headerHorizontalFollowsBody: true,
            showChapterProgress: true,
            showBookProgress: true,
            showTime: false,
            showBatteryView: false,
            showBatteryLabel: false,
            footerFontSize: ReaderPageFooterStyle.defaultFontSize,
            footerFontWeight: ReaderPageFooterStyle.defaultFontWeight,
            widgetBottom: preset.widgetBottom,
            widgetLeft: preset.widgetLeft,
            widgetRight: preset.widgetRight,
            footerHorizontalFollowsBody: true
        )
    }

    var summaryText: String {
        let size = Int(fontSize.rounded())
        let line = Int(lineSpacing.rounded())
        let para = Int(paragraphSpacing.rounded())
        return "字号 \(size) · 行距 \(line) · 段距 \(para)"
    }

    func validated() -> ReaderLayoutSnapshot {
        let bars = pageInfoBars.normalized()
        let flags = bars.legacyFlags
        return ReaderLayoutSnapshot(
            fontSize: ReaderTypographyLimits.clampedInteger(fontSize, to: ReaderTypographyLimits.fontSize),
            fontWeight: ReaderTypographyLimits.clampedInteger(fontWeight, to: ReaderTypographyLimits.fontWeight),
            lineSpacing: ReaderTypographyLimits.clampedInteger(lineSpacing, to: ReaderTypographyLimits.lineSpacing),
            paragraphSpacing: ReaderTypographyLimits.clampedInteger(paragraphSpacing, to: ReaderTypographyLimits.paragraphSpacing),
            wordSpacing: ReaderTypographyLimits.clampedOneDecimal(wordSpacing, to: ReaderTypographyLimits.wordSpacing),
            headIndentCharacters: ReaderTypographyLimits.clampedInteger(headIndentCharacters, to: ReaderTypographyLimits.headIndentCharacters),
            alignmentRaw: min(max(alignmentRaw, 0), 3),
            horizontalPadding: ReaderTypographyLimits.clampedInteger(horizontalPadding, to: ReaderTypographyLimits.horizontalPadding),
            topMargin: ReaderTypographyLimits.clampedWidgetOffsetInteger(topMargin, to: ReaderTypographyLimits.topMargin),
            bottomMargin: ReaderTypographyLimits.clampedWidgetOffsetInteger(bottomMargin, to: ReaderTypographyLimits.bottomMargin),
            typesetStyleRaw: (ReaderTypesetStyle(rawValue: typesetStyleRaw) ?? .classic).rawValue,
            titleFontSizeOffset: ReaderTypographyLimits.clampedInteger(titleFontSizeOffset, to: ReaderTypographyLimits.titleFontSizeOffset),
            titleFontWeight: ReaderTypographyLimits.clampedInteger(titleFontWeight, to: ReaderTypographyLimits.titleFontWeight),
            titleLineSpacing: ReaderTypographyLimits.clampedInteger(titleLineSpacing, to: ReaderTypographyLimits.titleLineSpacing),
            titleTopSpacing: ReaderTypographyLimits.clampedWidgetOffsetInteger(titleTopSpacing, to: ReaderTypographyLimits.titleTopSpacingInput),
            titleBottomSpacing: ReaderTypographyLimits.clampedInteger(titleBottomSpacing, to: ReaderTypographyLimits.titleSpacingInput),
            titleWordSpacing: ReaderTypographyLimits.clampedOneDecimal(titleWordSpacing, to: ReaderTypographyLimits.wordSpacing),
            titleAlignmentRaw: min(max(titleAlignmentRaw, 0), 2),
            showChapterTitle: flags.showChapterTitle,
            headerFontSize: ReaderTypographyLimits.clampedInteger(headerFontSize, to: ReaderTypographyLimits.headerFontSize),
            headerFontWeight: ReaderTypographyLimits.clampedInteger(headerFontWeight, to: ReaderTypographyLimits.headerFontWeight),
            widgetTitleTop: ReaderTypographyLimits.clampedWidgetOffsetInteger(widgetTitleTop, to: ReaderTypographyLimits.widgetTitleTop),
            widgetTitleLeft: ReaderTypographyLimits.clampedInteger(widgetTitleLeft, to: ReaderTypographyLimits.widgetHorizontal),
            widgetTitleRight: ReaderTypographyLimits.clampedInteger(widgetTitleRight, to: ReaderTypographyLimits.widgetHorizontal),
            widgetTitleBottom: ReaderTypographyLimits.clampedInteger(widgetTitleBottom, to: ReaderTypographyLimits.widgetVerticalSpacing),
            widgetTop: ReaderTypographyLimits.clampedInteger(widgetTop, to: ReaderTypographyLimits.widgetVerticalSpacing),
            headerHorizontalFollowsBody: headerHorizontalFollowsBody,
            headerVerticalFollowsBody: headerVerticalFollowsBody,
            showChapterProgress: flags.showChapterProgress,
            showBookProgress: flags.showBookProgress,
            showTime: flags.showTime,
            showBatteryView: flags.showBattery,
            showBatteryLabel: flags.showBatteryLevel,
            footerFontSize: ReaderTypographyLimits.clampedInteger(footerFontSize, to: ReaderTypographyLimits.footerFontSize),
            footerFontWeight: ReaderTypographyLimits.clampedInteger(footerFontWeight, to: ReaderTypographyLimits.footerFontWeight),
            widgetBottom: ReaderTypographyLimits.clampedWidgetOffsetInteger(widgetBottom, to: ReaderTypographyLimits.widgetBottom),
            widgetLeft: ReaderTypographyLimits.clampedInteger(widgetLeft, to: ReaderTypographyLimits.widgetHorizontal),
            widgetRight: ReaderTypographyLimits.clampedInteger(widgetRight, to: ReaderTypographyLimits.widgetHorizontal),
            footerHorizontalFollowsBody: footerHorizontalFollowsBody,
            footerVerticalFollowsBody: footerVerticalFollowsBody,
            pageInfoBars: bars
        )
    }

    /// 严格校验导入文件参数：拒绝非有限值、越界值与非法枚举。
    func validateStrict() throws -> ReaderLayoutSnapshot {
        func checkRange(_ value: Double, _ range: ClosedRange<Double>, _ label: String) throws {
            guard value.isFinite, range.contains(value) else {
                throw ReaderAppearanceError.invalid("排版参数「\(label)」超出允许范围。")
            }
        }
        try checkRange(fontSize, ReaderTypographyLimits.fontSize, "正文字号")
        try checkRange(fontWeight, ReaderTypographyLimits.fontWeight, "正文字重")
        try checkRange(lineSpacing, ReaderTypographyLimits.lineSpacing, "行距")
        try checkRange(paragraphSpacing, ReaderTypographyLimits.paragraphSpacing, "段距")
        try checkRange(wordSpacing, ReaderTypographyLimits.wordSpacing, "字距")
        try checkRange(headIndentCharacters, ReaderTypographyLimits.headIndentCharacters, "首行缩进")
        guard (0...3).contains(alignmentRaw) else {
            throw ReaderAppearanceError.invalid("排版参数「正文对齐」无效。")
        }
        try checkRange(horizontalPadding, ReaderTypographyLimits.horizontalPadding, "左右边距")
        try checkRange(topMargin, ReaderTypographyLimits.topMargin, "上边距")
        try checkRange(bottomMargin, ReaderTypographyLimits.bottomMargin, "下边距")
        guard ReaderTypesetStyle(rawValue: typesetStyleRaw) != nil else {
            throw ReaderAppearanceError.invalid("排版参数「排版算法」无效。")
        }
        try checkRange(titleFontSizeOffset, ReaderTypographyLimits.titleFontSizeOffset, "标题相对字号")
        try checkRange(titleFontWeight, ReaderTypographyLimits.titleFontWeight, "标题字重")
        try checkRange(titleLineSpacing, ReaderTypographyLimits.titleLineSpacing, "标题行距")
        try checkRange(titleTopSpacing, ReaderTypographyLimits.titleTopSpacingInput, "标题上间距")
        try checkRange(titleBottomSpacing, ReaderTypographyLimits.titleSpacingInput, "标题下间距")
        try checkRange(titleWordSpacing, ReaderTypographyLimits.wordSpacing, "标题字距")
        guard (0...2).contains(titleAlignmentRaw) else {
            throw ReaderAppearanceError.invalid("排版参数「标题对齐」无效。")
        }
        try checkRange(headerFontSize, ReaderTypographyLimits.headerFontSize, "页眉字号")
        try checkRange(headerFontWeight, ReaderTypographyLimits.headerFontWeight, "页眉字重")
        try checkRange(widgetTitleTop, ReaderTypographyLimits.widgetTitleTop, "页眉上边距")
        try checkRange(widgetTitleLeft, ReaderTypographyLimits.widgetHorizontal, "页眉左边距")
        try checkRange(widgetTitleRight, ReaderTypographyLimits.widgetHorizontal, "页眉右边距")
        try checkRange(widgetTitleBottom, ReaderTypographyLimits.widgetVerticalSpacing, "页眉下边距")
        try checkRange(widgetTop, ReaderTypographyLimits.widgetVerticalSpacing, "页脚上边距")
        try checkRange(footerFontSize, ReaderTypographyLimits.footerFontSize, "页脚字号")
        try checkRange(footerFontWeight, ReaderTypographyLimits.footerFontWeight, "页脚字重")
        try checkRange(widgetBottom, ReaderTypographyLimits.widgetBottom, "页脚下边距")
        try checkRange(widgetLeft, ReaderTypographyLimits.widgetHorizontal, "页脚左边距")
        try checkRange(widgetRight, ReaderTypographyLimits.widgetHorizontal, "页脚右边距")
        return validated()
    }

    /// 旧版方案（v1）按绝对坐标存储的页眉上边距 / 页脚下边距换算为相对安全基准偏移（v2）。
    func migratingLegacyVerticalWidgetMargins(safeAreaInsets: UIEdgeInsets) -> ReaderLayoutSnapshot {
        var next = self
        next.widgetTitleTop = ReaderViewportLayout.migratedLegacyWidgetTitleTop(
            widgetTitleTop,
            safeAreaTop: safeAreaInsets.top
        )
        next.widgetBottom = ReaderViewportLayout.migratedLegacyWidgetBottom(
            widgetBottom,
            safeAreaBottom: safeAreaInsets.bottom
        )
        return next
    }

    @MainActor
    func applying(
        to base: ReaderLayoutPreferences,
        fontSpec: ReaderLayoutFontSpec,
        presetID: String,
        appearanceLibrary: ReaderAppearanceLibrary = .shared
    ) -> (layout: ReaderLayoutPreferences, missingFontName: String?) {
        var resolvedFontName = base.fontName
        var missingFontName: String?
        switch fontSpec.resolve(appearanceLibrary: appearanceLibrary) {
        case .keepCurrent:
            break
        case .apply(let fontName):
            resolvedFontName = fontName
        case .missing(let displayName, _):
            missingFontName = displayName
        }
        let next = ReaderLayoutPreferences(
            snapshot: validated(),
            fontName: resolvedFontName,
            layoutPresetID: ReaderLayoutPreferences.normalizedPresetID(presetID)
        )
        return (next, missingFontName)
    }

    func matches(snapshot other: ReaderLayoutSnapshot) -> Bool {
        func eq(_ lhs: Double, _ rhs: Double) -> Bool {
            abs(lhs - rhs) < 0.001
        }
        let headerLeftMatches = headerHorizontalFollowsBody == other.headerHorizontalFollowsBody
            && (headerHorizontalFollowsBody || eq(widgetTitleLeft, other.widgetTitleLeft))
        let footerHorizMatches = footerHorizontalFollowsBody == other.footerHorizontalFollowsBody
            && (footerHorizontalFollowsBody || (eq(widgetLeft, other.widgetLeft) && eq(widgetRight, other.widgetRight)))
        let headerVertMatches = headerVerticalFollowsBody == other.headerVerticalFollowsBody
            && (headerVerticalFollowsBody || (eq(widgetTitleTop, other.widgetTitleTop) && eq(widgetTitleBottom, other.widgetTitleBottom)))
        let footerVertMatches = footerVerticalFollowsBody == other.footerVerticalFollowsBody
            && (footerVerticalFollowsBody || (eq(widgetTop, other.widgetTop) && eq(widgetBottom, other.widgetBottom)))

        return eq(fontSize, other.fontSize)
            && eq(fontWeight, other.fontWeight)
            && eq(lineSpacing, other.lineSpacing)
            && eq(paragraphSpacing, other.paragraphSpacing)
            && eq(wordSpacing, other.wordSpacing)
            && eq(headIndentCharacters, other.headIndentCharacters)
            && alignmentRaw == other.alignmentRaw
            && eq(horizontalPadding, other.horizontalPadding)
            && eq(topMargin, other.topMargin)
            && eq(bottomMargin, other.bottomMargin)
            && typesetStyleRaw == other.typesetStyleRaw
            && eq(titleFontSizeOffset, other.titleFontSizeOffset)
            && eq(titleFontWeight, other.titleFontWeight)
            && eq(titleLineSpacing, other.titleLineSpacing)
            && eq(titleTopSpacing, other.titleTopSpacing)
            && eq(titleBottomSpacing, other.titleBottomSpacing)
            && eq(titleWordSpacing, other.titleWordSpacing)
            && titleAlignmentRaw == other.titleAlignmentRaw
            && showChapterTitle == other.showChapterTitle
            && eq(headerFontSize, other.headerFontSize)
            && eq(headerFontWeight, other.headerFontWeight)
            && eq(widgetTitleTop, other.widgetTitleTop)
            && eq(widgetTitleRight, other.widgetTitleRight)
            && eq(widgetTitleBottom, other.widgetTitleBottom)
            && eq(widgetTop, other.widgetTop)
            && headerLeftMatches
            && headerVertMatches
            && showChapterProgress == other.showChapterProgress
            && showBookProgress == other.showBookProgress
            && showTime == other.showTime
            && showBatteryView == other.showBatteryView
            && showBatteryLabel == other.showBatteryLabel
            && eq(footerFontSize, other.footerFontSize)
            && eq(footerFontWeight, other.footerFontWeight)
            && eq(widgetBottom, other.widgetBottom)
            && footerHorizMatches
            && footerVertMatches
            && pageInfoBars == other.pageInfoBars
    }

    func matches(layout: ReaderLayoutPreferences) -> Bool {
        matches(snapshot: layout.toSnapshot())
    }
}

struct ReaderCustomLayoutPreset: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: String
    var name: String
    var snapshot: ReaderLayoutSnapshot
    var font: ReaderLayoutFontSpec
    let createdAt: Date
    var updatedAt: Date

    static func normalizedTimestamp(_ date: Date = Date()) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
    }

    init(
        id: String,
        name: String,
        snapshot: ReaderLayoutSnapshot,
        font: ReaderLayoutFontSpec,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.name = name
        self.snapshot = snapshot
        self.font = font
        self.createdAt = Self.normalizedTimestamp(createdAt)
        self.updatedAt = Self.normalizedTimestamp(updatedAt)
    }

    var summaryText: String {
        if font.savesFont {
            return "\(snapshot.summaryText) · \(font.displayTitle)"
        }
        return snapshot.summaryText
    }
}

enum ReaderLayoutPresetEntry: Identifiable, Equatable, Hashable, Sendable {
    case builtIn(ReaderLayoutPreset)
    case custom(ReaderCustomLayoutPreset)

    var id: String {
        switch self {
        case .builtIn(let preset): return preset.id
        case .custom(let preset): return preset.id
        }
    }

    var name: String {
        switch self {
        case .builtIn(let preset): return preset.title
        case .custom(let preset): return preset.name
        }
    }

    var isBuiltIn: Bool {
        if case .builtIn = self { return true }
        return false
    }

    var isCustom: Bool {
        !isBuiltIn
    }

    var fontSpec: ReaderLayoutFontSpec {
        switch self {
        case .builtIn: return .unspecified
        case .custom(let preset): return preset.font
        }
    }

    var summaryText: String {
        switch self {
        case .builtIn(let preset):
            return "行距 \(Int(preset.lineSpacing.rounded())) · 段距 \(Int(preset.paragraphSpacing.rounded())) · 边距 \(Int(preset.horizontalMargin.rounded()))"
        case .custom(let preset):
            return preset.summaryText
        }
    }

    /// 统一的方案应用纯计算入口：同时处理内置方案与自定义方案，供草稿试算、正式提交及测试共用。
    @MainActor
    func applied(
        to base: ReaderLayoutPreferences,
        deviceClass: ReaderLayoutPreset.DeviceClass? = nil,
        appearanceLibrary: ReaderAppearanceLibrary = .shared
    ) -> (layout: ReaderLayoutPreferences, missingFontName: String?) {
        let deviceClass = deviceClass ?? ReaderPreferencesStore.defaultDeviceClass
        switch self {
        case .builtIn(let preset):
            let resolved = ReaderLayoutPreset.preset(id: preset.id, deviceClass: deviceClass)
            return (ReaderPreferencesStore.applyingBuiltInPreset(resolved, to: base), nil)
        case .custom(let custom):
            return custom.snapshot.applying(
                to: base,
                fontSpec: custom.font,
                presetID: custom.id,
                appearanceLibrary: appearanceLibrary
            )
        }
    }

    /// 按实际参数比较匹配状态：内置方案仅比较其原本覆盖的字段；自定义方案按完整快照与可选字体比较。
    func matches(
        layout: ReaderLayoutPreferences,
        currentFontName: String? = nil,
        deviceClass: ReaderLayoutPreset.DeviceClass = .phone
    ) -> Bool {
        switch self {
        case .builtIn(let preset):
            let resolved = ReaderLayoutPreset.preset(id: preset.id, deviceClass: deviceClass)
            func eq(_ lhs: Double, _ rhs: Double) -> Bool {
                abs(lhs - rhs) < 0.001
            }
            return layout.alignmentRaw == resolved.alignmentRaw
                && eq(layout.lineSpacing, resolved.lineSpacing)
                && eq(layout.horizontalPadding, resolved.horizontalMargin)
                && eq(layout.topMargin, resolved.topMargin)
                && eq(layout.bottomMargin, resolved.bottomMargin)
                && eq(layout.effectiveWidgetLeft, resolved.horizontalMargin)
                && eq(layout.effectiveWidgetRight, resolved.horizontalMargin)
                && eq(layout.widgetBottom, resolved.widgetBottom)
                && eq(layout.effectiveWidgetTitleLeft, resolved.horizontalMargin)
                && eq(layout.widgetTitleTop, resolved.widgetTitleTop)
                && eq(layout.headIndentCharacters, resolved.typography.headIndentCharacters)
                && eq(layout.fontWeight, resolved.typography.fontWeight)
                && eq(layout.wordSpacing, resolved.typography.wordSpacing)
                && eq(layout.paragraphSpacing, resolved.typography.paragraphSpacing)
                && eq(layout.titleWordSpacing, resolved.typography.titleWordSpacing)
                && eq(layout.titleLineSpacing, resolved.typography.titleLineSpacing)
                && eq(layout.titleTopSpacing, resolved.typography.titleTopSpacing)
                && eq(layout.titleBottomSpacing, resolved.typography.titleBottomSpacing)
                && eq(layout.titleFontWeight, resolved.typography.titleFontWeight)
                && eq(layout.titleFontSizeOffset, resolved.typography.titleFontSizeOffset)
        case .custom(let preset):
            let fontToCheck = currentFontName ?? layout.fontName
            return preset.snapshot.matches(layout: layout)
                && preset.font.matches(currentFontName: fontToCheck)
        }
    }
}

enum ReaderLayoutPresetMatchState: Equatable, Sendable {
    case exact(ReaderLayoutPresetEntry)
    case modified(ReaderLayoutPresetEntry)
    case unsaved
}

struct ReaderLayoutPresetLibraryState: Codable, Equatable, Sendable {
    static let currentVersion = 2
    static let minimumSupportedVersion = 1

    var version: Int
    var customPresets: [ReaderCustomLayoutPreset]
    var orderedIDs: [String]

    init(
        version: Int = currentVersion,
        customPresets: [ReaderCustomLayoutPreset] = [],
        orderedIDs: [String] = []
    ) {
        self.version = version
        self.customPresets = customPresets
        self.orderedIDs = orderedIDs
    }

    func validated(migrationSafeArea: UIEdgeInsets? = nil) throws -> ReaderLayoutPresetLibraryState {
        guard (Self.minimumSupportedVersion...Self.currentVersion).contains(version) else {
            throw ReaderAppearanceError.invalid("排版方案库版本不受支持（v\(version)）。")
        }
        let needsLegacyVerticalMigration = version < Self.currentVersion
        let resolvedSafeArea = needsLegacyVerticalMigration
            ? (migrationSafeArea ?? ReaderViewportLayout.currentWindowSafeAreaInsets())
            : .zero
        let builtInSet = Set(ReaderLayoutPresetStore.builtInIDs)
        var seenIDs = Set<String>()
        var seenNames = Set<String>()
        var normalizedPresets: [ReaderCustomLayoutPreset] = []
        normalizedPresets.reserveCapacity(customPresets.count)

        for preset in customPresets {
            let trimmedID = preset.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty,
                  trimmedID == preset.id,
                  !builtInSet.contains(trimmedID),
                  seenIDs.insert(trimmedID).inserted else {
                throw ReaderAppearanceError.invalid("排版方案库包含无效或重复的方案标识。")
            }
            let trimmedName = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty,
                  trimmedName.count <= ReaderLayoutPresetStore.maxNameLength else {
                throw ReaderAppearanceError.invalid("排版方案名称无效。")
            }
            let nameKey = trimmedName.lowercased()
            guard seenNames.insert(nameKey).inserted else {
                throw ReaderAppearanceError.invalid("排版方案库中存在重复名称：\(trimmedName)。")
            }
            var validSnapshot = try preset.snapshot.validateStrict()
            if needsLegacyVerticalMigration {
                validSnapshot = validSnapshot.migratingLegacyVerticalWidgetMargins(
                    safeAreaInsets: resolvedSafeArea
                )
            }
            normalizedPresets.append(
                ReaderCustomLayoutPreset(
                    id: trimmedID,
                    name: trimmedName,
                    snapshot: validSnapshot,
                    font: preset.font,
                    createdAt: preset.createdAt,
                    updatedAt: preset.updatedAt
                )
            )
        }

        let validIDs = seenIDs.union(builtInSet)
        var seenOrder = Set<String>()
        let cleanedOrder = orderedIDs.filter { validIDs.contains($0) && seenOrder.insert($0).inserted }

        return ReaderLayoutPresetLibraryState(
            version: Self.currentVersion,
            customPresets: normalizedPresets,
            orderedIDs: cleanedOrder
        )
    }
}

@MainActor
final class ReaderLayoutPresetStore: ObservableObject {
    static let shared = ReaderLayoutPresetStore()

    nonisolated static let storageKey = "reader.layout.presetLibrary.v1"
    nonisolated static let builtInIDs = ["default1", "default2", "default3"]
    nonisolated static let maxNameLength = 40
    nonisolated static let maxCustomPresetCount = 200

    private nonisolated static let libraryDidReload = Notification.Name("reader.layout.presetLibrary.didReload")
    private nonisolated static let sourceStoreIDUserInfoKey = "sourceStoreID"

    private let defaults: UserDefaults
    private let instanceID = UUID()
    private var reloadObserver: NSObjectProtocol?

    @Published private(set) var customPresets: [ReaderCustomLayoutPreset] = []
    @Published private(set) var orderedIDs: [String] = []

    init(
        defaults: UserDefaults = .standard,
        migrationSafeArea: UIEdgeInsets? = nil
    ) {
        self.defaults = defaults
        reloadFromDefaults(migrationSafeArea: migrationSafeArea)
        reloadObserver = NotificationCenter.default.addObserver(
            forName: Self.libraryDidReload,
            object: defaults,
            queue: .main
        ) { [weak self] notification in
            let sourceStoreID = notification.userInfo?[Self.sourceStoreIDUserInfoKey] as? UUID
            MainActor.assumeIsolated {
                guard let self, sourceStoreID != self.instanceID else { return }
                self.reloadFromDefaults()
            }
        }
    }

    deinit {
        if let reloadObserver {
            NotificationCenter.default.removeObserver(reloadObserver)
        }
    }

    static func notifyReloaded(in defaults: UserDefaults, sourceStoreID: UUID? = nil) {
        var userInfo: [AnyHashable: Any]?
        if let sourceStoreID {
            userInfo = [sourceStoreIDUserInfoKey: sourceStoreID]
        }
        NotificationCenter.default.post(
            name: libraryDidReload,
            object: defaults,
            userInfo: userInfo
        )
    }

    nonisolated static func validateSerializedLibrary(_ json: String) -> Bool {
        guard let data = json.data(using: .utf8),
              let decoded = try? makeDecoder().decode(ReaderLayoutPresetLibraryState.self, from: data),
              (try? decoded.validated(migrationSafeArea: .zero)) != nil else {
            return false
        }
        return true
    }

    func reloadFromDefaults(migrationSafeArea: UIEdgeInsets? = nil) {
        let state = Self.loadState(from: defaults, migrationSafeArea: migrationSafeArea)
        if customPresets != state.customPresets {
            customPresets = state.customPresets
        }
        if orderedIDs != state.orderedIDs {
            orderedIDs = state.orderedIDs
        }
    }

    func entries(
        for deviceClass: ReaderLayoutPreset.DeviceClass? = nil
    ) -> [ReaderLayoutPresetEntry] {
        let deviceClass = deviceClass ?? ReaderPreferencesStore.defaultDeviceClass
        let builtIns = ReaderLayoutPreset.presets(for: deviceClass)
        let builtInMap = Dictionary(uniqueKeysWithValues: builtIns.map { ($0.id, ReaderLayoutPresetEntry.builtIn($0)) })
        let customMap = Dictionary(uniqueKeysWithValues: customPresets.map { ($0.id, ReaderLayoutPresetEntry.custom($0)) })

        var result: [ReaderLayoutPresetEntry] = []
        var appended = Set<String>()

        for id in orderedIDs {
            if let entry = customMap[id] ?? builtInMap[id], appended.insert(id).inserted {
                result.append(entry)
            }
        }
        // 未记录顺序的自定义方案排在内置之前，保持初始「自定义在前、内置在后」。
        for preset in customPresets where appended.insert(preset.id).inserted {
            result.append(.custom(preset))
        }
        for preset in builtIns where appended.insert(preset.id).inserted {
            result.append(.builtIn(preset))
        }
        return result
    }

    func entry(
        id: String,
        deviceClass: ReaderLayoutPreset.DeviceClass? = nil
    ) -> ReaderLayoutPresetEntry? {
        let deviceClass = deviceClass ?? ReaderPreferencesStore.defaultDeviceClass
        if let custom = customPresets.first(where: { $0.id == id }) {
            return .custom(custom)
        }
        if let builtIn = ReaderLayoutPreset.presets(for: deviceClass).first(where: { $0.id == id }) {
            return .builtIn(builtIn)
        }
        return nil
    }

    func customPreset(id: String) -> ReaderCustomLayoutPreset? {
        customPresets.first(where: { $0.id == id })
    }

    func validateName(_ rawName: String, excludingID: String? = nil) throws -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ReaderAppearanceError.invalid("请输入方案名称。")
        }
        guard trimmed.count <= Self.maxNameLength else {
            throw ReaderAppearanceError.invalid("方案名称不能超过 \(Self.maxNameLength) 个字。")
        }
        let targetKey = trimmed.lowercased()
        let builtInNames = Set(ReaderLayoutPreset.presets(for: .phone).map { $0.title.lowercased() })
        if builtInNames.contains(targetKey) {
            throw ReaderAppearanceError.invalid("方案名称不能与内置方案重名，请更换名称。")
        }
        let hasConflict = customPresets.contains { preset in
            preset.id != excludingID && preset.name.lowercased() == targetKey
        }
        if hasConflict {
            throw ReaderAppearanceError.invalid("已存在同名排版方案「\(trimmed)」，请修改名称。")
        }
        return trimmed
    }

    func suggestedUniqueName(base: String) -> String {
        let cleaned = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let seed = cleaned.isEmpty ? "自定义排版" : String(cleaned.prefix(Self.maxNameLength))
        if (try? validateName(seed)) != nil {
            return seed
        }
        var index = 2
        while index < 10_000 {
            let suffix = " \(index)"
            let maxBaseLen = max(1, Self.maxNameLength - suffix.count)
            let candidate = "\(seed.prefix(maxBaseLen))\(suffix)"
            if (try? validateName(candidate)) != nil {
                return candidate
            }
            index += 1
        }
        return "排版 \(UUID().uuidString.prefix(6))"
    }

    @discardableResult
    func create(
        name: String,
        snapshot: ReaderLayoutSnapshot,
        font: ReaderLayoutFontSpec = .unspecified
    ) throws -> ReaderCustomLayoutPreset {
        guard customPresets.count < Self.maxCustomPresetCount else {
            throw ReaderAppearanceError.invalid("自定义排版方案数量已达上限（\(Self.maxCustomPresetCount) 个）。")
        }
        let validName = try validateName(name)
        let now = ReaderCustomLayoutPreset.normalizedTimestamp()
        let preset = ReaderCustomLayoutPreset(
            id: "custom.\(UUID().uuidString.lowercased())",
            name: validName,
            snapshot: snapshot.validated(),
            font: font,
            createdAt: now,
            updatedAt: now
        )
        var nextCustom = customPresets
        nextCustom.insert(preset, at: 0)
        var nextOrder = currentCanonicalOrder()
        nextOrder.insert(preset.id, at: 0)
        try persist(customPresets: nextCustom, orderedIDs: nextOrder)
        return preset
    }

    @discardableResult
    func update(
        id: String,
        snapshot: ReaderLayoutSnapshot,
        font: ReaderLayoutFontSpec? = nil
    ) throws -> ReaderCustomLayoutPreset {
        guard !Self.builtInIDs.contains(id) else {
            throw ReaderAppearanceError.invalid("内置排版方案不可覆盖，请使用「另存为」。")
        }
        guard let index = customPresets.firstIndex(where: { $0.id == id }) else {
            throw ReaderAppearanceError.invalid("未找到对应的自定义排版方案。")
        }
        var nextCustom = customPresets
        var updated = nextCustom[index]
        updated.snapshot = snapshot.validated()
        if let font {
            updated.font = font
        }
        updated.updatedAt = ReaderCustomLayoutPreset.normalizedTimestamp()
        nextCustom[index] = updated
        try persist(customPresets: nextCustom, orderedIDs: currentCanonicalOrder())
        return updated
    }

    @discardableResult
    func rename(id: String, to newName: String) throws -> ReaderCustomLayoutPreset {
        guard !Self.builtInIDs.contains(id) else {
            throw ReaderAppearanceError.invalid("内置排版方案不可重命名。")
        }
        guard let index = customPresets.firstIndex(where: { $0.id == id }) else {
            throw ReaderAppearanceError.invalid("未找到对应的自定义排版方案。")
        }
        let validName = try validateName(newName, excludingID: id)
        var nextCustom = customPresets
        nextCustom[index].name = validName
        nextCustom[index].updatedAt = ReaderCustomLayoutPreset.normalizedTimestamp()
        try persist(customPresets: nextCustom, orderedIDs: currentCanonicalOrder())
        return nextCustom[index]
    }

    @discardableResult
    func duplicate(
        id: String,
        deviceClass: ReaderLayoutPreset.DeviceClass? = nil,
        currentFontSize: Double = 20
    ) throws -> ReaderCustomLayoutPreset {
        let deviceClass = deviceClass ?? ReaderPreferencesStore.defaultDeviceClass
        guard let source = entry(id: id, deviceClass: deviceClass) else {
            throw ReaderAppearanceError.invalid("未找到要复制的排版方案。")
        }
        let suggested = suggestedUniqueName(base: "\(source.name) 副本")
        switch source {
        case .builtIn(let preset):
            let snapshot = ReaderLayoutSnapshot(builtIn: preset, fontSize: currentFontSize)
            return try create(name: suggested, snapshot: snapshot, font: .unspecified)
        case .custom(let preset):
            return try create(name: suggested, snapshot: preset.snapshot, font: preset.font)
        }
    }

    func delete(id: String) throws {
        guard !Self.builtInIDs.contains(id) else {
            throw ReaderAppearanceError.invalid("内置排版方案不可删除。")
        }
        guard customPresets.contains(where: { $0.id == id }) else {
            throw ReaderAppearanceError.invalid("未找到要删除的排版方案。")
        }
        let nextCustom = customPresets.filter { $0.id != id }
        let nextOrder = currentCanonicalOrder().filter { $0 != id }
        try persist(customPresets: nextCustom, orderedIDs: nextOrder)
    }

    func move(
        fromOffsets source: IndexSet,
        toOffset destination: Int,
        deviceClass: ReaderLayoutPreset.DeviceClass? = nil
    ) throws {
        let deviceClass = deviceClass ?? ReaderPreferencesStore.defaultDeviceClass
        var ids = entries(for: deviceClass).map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        try setOrder(ids)
    }

    func setOrder(_ ids: [String]) throws {
        let validSet = Set(customPresets.map(\.id)).union(Self.builtInIDs)
        var seen = Set<String>()
        var nextOrder = ids.filter { validSet.contains($0) && seen.insert($0).inserted }
        for preset in customPresets where seen.insert(preset.id).inserted {
            nextOrder.append(preset.id)
        }
        for builtInID in Self.builtInIDs where seen.insert(builtInID).inserted {
            nextOrder.append(builtInID)
        }
        try persist(customPresets: customPresets, orderedIDs: nextOrder)
    }

    @discardableResult
    func importTransferFile(
        _ file: ReaderLayoutPresetTransferFile,
        name: String? = nil,
        overwritingCustomID: String? = nil
    ) throws -> ReaderCustomLayoutPreset {
        let validSnapshot = try file.parameters.validateStrict()
        if let targetID = overwritingCustomID {
            guard !Self.builtInIDs.contains(targetID) else {
                throw ReaderAppearanceError.invalid("内置排版方案不可覆盖，请选择另存为新方案。")
            }
            guard let index = customPresets.firstIndex(where: { $0.id == targetID }) else {
                throw ReaderAppearanceError.invalid("要覆盖的自定义方案不存在。")
            }
            let targetName = try name.map { try validateName($0, excludingID: targetID) } ?? customPresets[index].name
            var nextCustom = customPresets
            var updated = nextCustom[index]
            updated.name = targetName
            updated.snapshot = validSnapshot
            updated.font = file.effectiveFont
            updated.updatedAt = ReaderCustomLayoutPreset.normalizedTimestamp()
            nextCustom[index] = updated
            try persist(customPresets: nextCustom, orderedIDs: currentCanonicalOrder())
            return updated
        }
        let resolvedName = try name.map { try validateName($0) } ?? suggestedUniqueName(base: file.name)
        return try create(name: resolvedName, snapshot: validSnapshot, font: file.effectiveFont)
    }

    func matchState(
        for layout: ReaderLayoutPreferences,
        deviceClass: ReaderLayoutPreset.DeviceClass? = nil
    ) -> ReaderLayoutPresetMatchState {
        let deviceClass = deviceClass ?? ReaderPreferencesStore.defaultDeviceClass
        if let source = entry(id: layout.layoutPresetID, deviceClass: deviceClass) {
            if source.matches(layout: layout, deviceClass: deviceClass) {
                return .exact(source)
            }
            return .modified(source)
        }
        if let fallbackMatch = entries(for: deviceClass).first(where: { $0.matches(layout: layout, deviceClass: deviceClass) }) {
            return .exact(fallbackMatch)
        }
        return .unsaved
    }

    func isModified(
        layout: ReaderLayoutPreferences,
        deviceClass: ReaderLayoutPreset.DeviceClass? = nil
    ) -> Bool {
        let deviceClass = deviceClass ?? ReaderPreferencesStore.defaultDeviceClass
        switch matchState(for: layout, deviceClass: deviceClass) {
        case .exact:
            return false
        case .modified, .unsaved:
            return true
        }
    }

    private func currentCanonicalOrder() -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        let validSet = Set(customPresets.map(\.id)).union(Self.builtInIDs)
        for id in orderedIDs where validSet.contains(id) && seen.insert(id).inserted {
            result.append(id)
        }
        for preset in customPresets where seen.insert(preset.id).inserted {
            result.append(preset.id)
        }
        for id in Self.builtInIDs where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    private func persist(
        customPresets: [ReaderCustomLayoutPreset],
        orderedIDs: [String]
    ) throws {
        let state = try ReaderLayoutPresetLibraryState(
            version: ReaderLayoutPresetLibraryState.currentVersion,
            customPresets: customPresets,
            orderedIDs: orderedIDs
        ).validated()
        let data = try Self.makeEncoder().encode(state)
        guard let json = String(data: data, encoding: .utf8) else {
            throw ReaderAppearanceError.invalid("无法编码排版方案库。")
        }
        defaults.set(json, forKey: Self.storageKey)
        self.customPresets = state.customPresets
        self.orderedIDs = state.orderedIDs
        Self.notifyReloaded(in: defaults, sourceStoreID: instanceID)
    }

    @discardableResult
    static func migrateStoredLibraryIfNeeded(
        in defaults: UserDefaults,
        verticalSafeArea: BackupVerticalSafeArea?
    ) -> ReaderLayoutPresetLibraryState? {
        migrateStoredLibraryIfNeeded(
            in: defaults,
            migrationSafeArea: verticalSafeArea.map { UIEdgeInsets(top: $0.top, left: 0, bottom: $0.bottom, right: 0) }
        )
    }

    static func migrateStoredLibraryIfNeeded(
        in defaults: UserDefaults,
        migrationSafeArea: UIEdgeInsets? = nil
    ) -> ReaderLayoutPresetLibraryState? {
        let decoded: ReaderLayoutPresetLibraryState? = {
            if let json = defaults.string(forKey: storageKey),
               let data = json.data(using: .utf8),
               let state = try? makeDecoder().decode(ReaderLayoutPresetLibraryState.self, from: data) {
                return state
            }
            if let data = defaults.data(forKey: storageKey),
               let state = try? makeDecoder().decode(ReaderLayoutPresetLibraryState.self, from: data) {
                return state
            }
            return nil
        }()
        guard let decoded else { return nil }
        if decoded.version < ReaderLayoutPresetLibraryState.currentVersion {
            if let resolvedSafeArea = migrationSafeArea ?? ReaderViewportLayout.currentWindowSafeAreaInsetsIfAvailable() {
                guard let migrated = try? decoded.validated(migrationSafeArea: resolvedSafeArea) else {
                    return nil
                }
                if let encoded = try? makeEncoder().encode(migrated),
                   let json = String(data: encoded, encoding: .utf8) {
                    defaults.set(json, forKey: storageKey)
                }
                return migrated
            }
            return try? decoded.validated(migrationSafeArea: .zero)
        }
        return try? decoded.validated()
    }

    static func encodeSerializedLibrary(_ state: ReaderLayoutPresetLibraryState) -> String? {
        guard let data = try? makeEncoder().encode(state) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func loadState(
        from defaults: UserDefaults,
        migrationSafeArea: UIEdgeInsets? = nil
    ) -> ReaderLayoutPresetLibraryState {
        migrateStoredLibraryIfNeeded(in: defaults, migrationSafeArea: migrationSafeArea)
            ?? ReaderLayoutPresetLibraryState()
    }

    private nonisolated static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private nonisolated static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// 单个排版方案交换文件格式（UTF-8 JSON，扩展名 `.hjmy-layout.json`）。
struct ReaderLayoutPresetTransferFile: Codable, Equatable, Sendable {
    static let formatIdentifier = "hjmy.reader-layout"
    static let currentVersion = 2
    static let minimumSupportedVersion = 1
    static let fileExtensionSuffix = ".hjmy-layout.json"
    static let maximumFileBytes = 1 * 1024 * 1024
    static let importContentTypes: [UTType] = [.json, .plainText, .data]

    let format: String
    let version: Int
    let name: String
    let parameters: ReaderLayoutSnapshot
    let font: ReaderLayoutFontSpec?

    var effectiveFont: ReaderLayoutFontSpec {
        font ?? .unspecified
    }

    init(
        name: String,
        parameters: ReaderLayoutSnapshot,
        font: ReaderLayoutFontSpec = .unspecified
    ) {
        self.format = Self.formatIdentifier
        self.version = Self.currentVersion
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.parameters = parameters.validated()
        self.font = font == .unspecified ? nil : font
    }

    static func make(
        from entry: ReaderLayoutPresetEntry,
        fallbackFontSize: Double = 20
    ) -> ReaderLayoutPresetTransferFile {
        switch entry {
        case .builtIn(let preset):
            return ReaderLayoutPresetTransferFile(
                name: preset.title,
                parameters: ReaderLayoutSnapshot(builtIn: preset, fontSize: fallbackFontSize),
                font: .unspecified
            )
        case .custom(let preset):
            return ReaderLayoutPresetTransferFile(
                name: preset.name,
                parameters: preset.snapshot,
                font: preset.font
            )
        }
    }

    static func suggestedFileName(for name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let sanitized = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: forbidden)
            .joined(separator: "_")
        let base = sanitized.isEmpty ? "排版方案" : sanitized
        return "\(base)\(fileExtensionSuffix)"
    }

    func encodeData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    static func decode(
        from data: Data,
        migrationSafeArea: UIEdgeInsets? = nil
    ) throws -> ReaderLayoutPresetTransferFile {
        guard !data.isEmpty else {
            throw ReaderAppearanceError.invalid("排版方案文件为空。")
        }
        guard data.count <= maximumFileBytes else {
            throw ReaderAppearanceError.invalid("排版方案文件过大（上限 1 MB）。")
        }
        let decoded: ReaderLayoutPresetTransferFile
        do {
            decoded = try JSONDecoder().decode(ReaderLayoutPresetTransferFile.self, from: data)
        } catch {
            throw ReaderAppearanceError.invalid("排版方案文件已损坏或格式不正确。")
        }
        guard decoded.format == formatIdentifier else {
            throw ReaderAppearanceError.invalid("文件格式不受支持，请选择由本应用导出的排版方案文件。")
        }
        if decoded.version > currentVersion {
            throw ReaderAppearanceError.invalid("该排版方案文件版本过高（v\(decoded.version)），请更新应用后再导入。")
        }
        guard decoded.version >= minimumSupportedVersion else {
            throw ReaderAppearanceError.invalid("不支持的排版方案文件版本（v\(decoded.version)）。")
        }
        let trimmedName = decoded.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.count <= ReaderLayoutPresetStore.maxNameLength else {
            throw ReaderAppearanceError.invalid("排版方案文件中的方案名称无效。")
        }
        var validParameters = try decoded.parameters.validateStrict()
        if decoded.version < currentVersion {
            let safeArea = migrationSafeArea ?? ReaderViewportLayout.currentWindowSafeAreaInsets()
            validParameters = validParameters.migratingLegacyVerticalWidgetMargins(safeAreaInsets: safeArea)
        }
        return ReaderLayoutPresetTransferFile(
            name: trimmedName,
            parameters: validParameters,
            font: decoded.effectiveFont
        )
    }

    /// 通过系统安全作用域与文件协调读取（支持 iCloud Drive / 第三方网盘 FileProvider），
    /// 限制文件大小为 1 MiB 并在读取后清理临时文件。
    nonisolated static func readTransferFile(from url: URL) throws -> ReaderLayoutPresetTransferFile {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        var coordinationError: NSError?
        var readResult: Result<Data, Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
            readResult = Result {
                let values = try coordinatedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if let isRegular = values.isRegularFile, !isRegular {
                    throw ReaderAppearanceError.invalid("所选项目不是有效的排版方案文件。")
                }
                if let fileSize = values.fileSize {
                    guard fileSize > 0 else {
                        throw ReaderAppearanceError.invalid("排版方案文件为空。")
                    }
                    guard fileSize <= maximumFileBytes else {
                        throw ReaderAppearanceError.invalid("排版方案文件过大（上限 1 MB）。")
                    }
                }
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("hjmy-layout-import-\(UUID().uuidString).json")
                defer { try? FileManager.default.removeItem(at: tempURL) }
                try FileManager.default.copyItem(at: coordinatedURL, to: tempURL)
                let data = try Data(contentsOf: tempURL, options: .mappedIfSafe)
                guard data.count <= maximumFileBytes else {
                    throw ReaderAppearanceError.invalid("排版方案文件过大（上限 1 MB）。")
                }
                return data
            }
        }

        if let coordinationError {
            throw ReaderAppearanceError.invalid("无法读取排版方案文件：\(coordinationError.localizedDescription)")
        }
        guard let readResult else {
            throw ReaderAppearanceError.invalid("无法读取排版方案文件。")
        }
        let data = try readResult.get()
        return try decode(from: data)
    }
}

struct ReaderLayoutExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    let data: Data

    init(file: ReaderLayoutPresetTransferFile) throws {
        self.data = try file.encodeData()
    }

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
