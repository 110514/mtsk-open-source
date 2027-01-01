//
//  ComicReaderSettings.swift
//  mtsk
//
//  PR-4：漫画阅读设置。与参考实现（StandarReader 2.56.1
//  `dir_res/plist_settingComicRead.plist` + `plist_settingKeyInfo.plist`）
//  键名、标题、默认值逐项对齐，并接入独立四向手势（`comic.swipeGesture.*`）：
//  - cr_showCpTitle：显示章节标题（default true）
//  - cr_showPProgress：显示章节页进度（default true）
//  - cr_showFProgress：显示全书百分比进度（default true，与文字阅读器 tr_showFProgress 的回落一致）
//  - cr_fastS：快速滚动（default false）
//  - cr_showS：显示分割线（default false）
//  - cr_showSI：显示滚动条（default false）
//  - comic_prefetchingEnabled：边读边自动缓存开关（默认开）
//  - cr_pageType：翻页方式（滚动/平移/卡片），default 滚动
//  - comic.pageTurn.reverseDirection：反转翻页方向（平移/卡片），default false
//  - comic.background：漫画背景颜色（跟随系统/纯白/灰白/深灰/黑色），default 跟随系统
//  - comic.upscale.mode / comic.upscale.model：超分档位与模型，默认关闭、动画模型
//  - comic.swipeGesture.{up,down,left,right}：漫画四向拉动手势，default 均保持默认翻页/滚动
//

import Combine
import Foundation
import SwiftUI
import UIKit

@MainActor final class ComicReaderSettings: ObservableObject {
    enum Key {
        static let showChapterTitle = "cr_showCpTitle"
        static let showPageProgress = "cr_showPProgress"
        static let showFullProgress = "cr_showFProgress"
        static let chapterFontSize = "comic.chapter.fontSize"
        static let chapterFontWeight = "comic.chapter.fontWeight"
        static let fastScroll = "cr_fastS"
        static let showDividers = "cr_showS"
        static let showScrollIndicator = "cr_showSI"
        static let prefetchingEnabled = "comic_prefetchingEnabled"
        static let pageTurn = "cr_pageType"
        static let spreadMode = "comic.spreadMode"
        static let spreadAlignsChapterFirstPage = "comic.spread.alignChapterFirstPage"
        static let upscaleMode = "comic.upscale.mode"
        static let upscaleModel = "comic.upscale.model"
        static let reversePageTurnDirection = "comic.pageTurn.reverseDirection"
        static let comicBackground = "comic.background"
    }

    nonisolated static let titles: [String: String] = [
        Key.showChapterTitle: "显示章节标题",
        Key.showPageProgress: "显示章节页进度",
        Key.showFullProgress: "显示全书百分比进度",
        Key.fastScroll: "快速滚动",
        Key.showDividers: "显示分割线",
        Key.showScrollIndicator: "显示滚动条",
        Key.prefetchingEnabled: "边读边自动缓存",
        Key.comicBackground: "漫画背景",
    ]

    nonisolated static let comicBackgroundDescription = "图片以外的上下留白；平移、卡片翻页与圆角裁切使用同一颜色。"
    nonisolated static let prefetchingDescription = "阅读时在后台渐进缓存本章后续页面与下一章，翻页更流畅。"
    nonisolated static let onlineSwipeActions: [ReaderSwipeGestureAction] = ReaderSwipeGestureAction.allCases.filter {
        $0 == .none || ReaderSwipeGestureConfiguration.comicOnlineSupportedActions.contains($0)
    }
    nonisolated static let localSwipeActions: [ReaderSwipeGestureAction] = ReaderSwipeGestureAction.allCases.filter {
        $0 == .none || ReaderSwipeGestureConfiguration.comicLocalSupportedActions.contains($0)
    }

    /// 设置项标题：漫画阅读设置面板与「我的 → 漫画阅读」设置页共用同一份文案。
    nonisolated static func title(for key: String) -> String {
        titles[key] ?? key
    }

    private let defaults: UserDefaults

    @Published var showChapterTitle: Bool { didSet { defaults.set(showChapterTitle, forKey: Key.showChapterTitle) } }
    @Published var showPageProgress: Bool { didSet { defaults.set(showPageProgress, forKey: Key.showPageProgress) } }
    @Published var showFullProgress: Bool { didSet { defaults.set(showFullProgress, forKey: Key.showFullProgress) } }
    @Published var chapterFontSize: Double { didSet { defaults.set(chapterFontSize, forKey: Key.chapterFontSize) } }
    @Published var chapterFontWeight: Double { didSet { defaults.set(chapterFontWeight, forKey: Key.chapterFontWeight) } }
    var chapterHeaderStyle: ReaderPageHeaderStyle {
        ReaderPageHeaderStyle(fontSize: chapterFontSize, fontWeight: chapterFontWeight)
    }
    @Published var fastScroll: Bool { didSet { defaults.set(fastScroll, forKey: Key.fastScroll) } }
    @Published var showDividers: Bool { didSet { defaults.set(showDividers, forKey: Key.showDividers) } }
    @Published var showScrollIndicator: Bool { didSet { defaults.set(showScrollIndicator, forKey: Key.showScrollIndicator) } }
    @Published var prefetchingEnabled: Bool { didSet { defaults.set(prefetchingEnabled, forKey: Key.prefetchingEnabled) } }

    /// 翻页方式（参考漫画阅读页底栏「翻页」菜单）。
    @Published var pageTurn: ComicPageTurnMode { didSet { defaults.set(pageTurn.rawValue, forKey: Key.pageTurn) } }
    @Published var spreadMode: ComicSpreadMode { didSet { defaults.set(spreadMode.rawValue, forKey: Key.spreadMode) } }

    /// 双页开关：开 = 横屏且屏幕够宽时自动并排两页，关 = 一次一页。
    /// 键与取值沿用 `comic.spreadMode`，旧的 `dual` 读进来同样算开启，只是阈值更宽松。
    var isSpreadEnabled: Bool {
        get { spreadMode != .single }
        set { spreadMode = newValue ? .auto : .single }
    }

    /// 封面对齐：每章第一页单独占一屏，并页从下一对开始。默认关闭，保持既有配对。
    @Published var spreadAlignsChapterFirstPage: Bool {
        didSet { defaults.set(spreadAlignsChapterFirstPage, forKey: Key.spreadAlignsChapterFirstPage) }
    }

    /// 超分档位：默认关闭。模型未打进包时阅读器不显示入口，读取到档位也按普通图处理。
    @Published var upscaleMode: ComicUpscaleMode { didSet { defaults.set(upscaleMode.rawValue, forKey: Key.upscaleMode) } }

    /// 超分模型：默认空。包内没有这一条时按随包提供的模型回落，缓存指纹跟着模型走。
    @Published var upscaleModelID: String {
        didSet { defaults.set(upscaleModelID, forKey: Key.upscaleModel) }
    }

    /// 实际生效的模型：设置里选的那条不在包里时，回落到第一个随包提供的模型；
    /// 包内一条都没有时为空，超分入口也不显示。
    var resolvedUpscaleModel: ComicUpscaleModelSpec? {
        let bundled = ComicUpscaleModelSpec.bundled()
        if let chosen = ComicUpscaleModelSpec.spec(id: upscaleModelID), bundled.contains(chosen) {
            return chosen
        }
        return bundled.first
    }

    /// 面板里可选的模型：只列随包提供的那些。
    var availableUpscaleModels: [ComicUpscaleModelSpec] { ComicUpscaleModelSpec.bundled() }

    /// 反转翻页方向：对平移与卡片生效，开启后下一页从左侧进入。
    @Published var reversePageTurnDirection: Bool {
        didSet { defaults.set(reversePageTurnDirection, forKey: Key.reversePageTurnDirection) }
    }

    /// 漫画背景：图片以外的上下留白颜色，平移与卡片共用。
    @Published var comicBackground: ComicBackgroundColor {
        didSet { defaults.set(comicBackground.rawValue, forKey: Key.comicBackground) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func bool(_ key: String, fallback: Bool) -> Bool {
            defaults.object(forKey: key) as? Bool ?? fallback
        }
        self.showChapterTitle = bool(Key.showChapterTitle, fallback: true)
        self.showPageProgress = bool(Key.showPageProgress, fallback: true)
        self.showFullProgress = bool(Key.showFullProgress, fallback: true)
        let header = ReaderPageHeaderStyle(
            fontSize: defaults.object(forKey: Key.chapterFontSize) as? Double ?? 15,
            fontWeight: defaults.object(forKey: Key.chapterFontWeight) as? Double ?? 2
        )
        chapterFontSize = header.fontSize
        chapterFontWeight = header.fontWeight
        self.fastScroll = bool(Key.fastScroll, fallback: false)
        self.showDividers = bool(Key.showDividers, fallback: false)
        self.showScrollIndicator = bool(Key.showScrollIndicator, fallback: false)
        self.prefetchingEnabled = bool(Key.prefetchingEnabled, fallback: true)
        let storedPageTurn = defaults.string(forKey: Key.pageTurn)
        let storedReverse = defaults.object(forKey: Key.reversePageTurnDirection) as? Bool
        let pageTurnPreference = ComicPageTurnPreference(storedMode: storedPageTurn, storedReversed: storedReverse)
        // 旧版普通、日漫及有间隔值读入后仅在实际变化时规范化落盘。
        if let storedPageTurn, storedPageTurn != pageTurnPreference.mode.rawValue {
            defaults.set(pageTurnPreference.mode.rawValue, forKey: Key.pageTurn)
        }
        if storedReverse != pageTurnPreference.reversesDirection,
           storedReverse != nil || pageTurnPreference.reversesDirection {
            defaults.set(pageTurnPreference.reversesDirection, forKey: Key.reversePageTurnDirection)
        }
        let storedBackground = defaults.string(forKey: Key.comicBackground)
        let comicBackground = ComicBackgroundColor.fromStoredValue(storedBackground)
        if let storedBackground, storedBackground != comicBackground.rawValue {
            defaults.set(comicBackground.rawValue, forKey: Key.comicBackground)
        }
        self.pageTurn = pageTurnPreference.mode
        self.spreadMode = defaults.string(forKey: Key.spreadMode).flatMap(ComicSpreadMode.init(rawValue:)) ?? .single
        self.spreadAlignsChapterFirstPage = defaults.bool(forKey: Key.spreadAlignsChapterFirstPage)
        self.upscaleMode = defaults.string(forKey: Key.upscaleMode).flatMap(ComicUpscaleMode.init(rawValue:)) ?? .off
        // 未知或已下架的模型 id 读入后落回空值，避免面板停在一个没法用的选项上。
        let storedUpscaleModel = defaults.string(forKey: Key.upscaleModel)
        let upscaleModelID = storedUpscaleModel.flatMap(ComicUpscaleModelSpec.spec(id:))?.id ?? ""
        if let storedUpscaleModel, storedUpscaleModel != upscaleModelID {
            defaults.set(upscaleModelID, forKey: Key.upscaleModel)
        }
        self.upscaleModelID = upscaleModelID
        self.reversePageTurnDirection = pageTurnPreference.reversesDirection
        self.comicBackground = comicBackground
    }
}

struct ComicUpscalePicker: View {
    @Binding var selection: ComicUpscaleMode
    @Binding var modelID: String
    /// 随包提供的模型；只有一条时只讲取向，不给选择。
    let models: [ComicUpscaleModelSpec]

    private var modelSummary: String {
        (models.first { $0.id == modelID } ?? models.first)?.summary ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("超分")
                    .appChromeFont(size: 15, weight: .medium)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.9))
                Text(selection.explanation)
                    .appChromeFont(size: 12)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.4))
                    .fixedSize(horizontal: false, vertical: true)
            }
            AppSegmentedControl(
                options: ComicUpscaleMode.allCases.map { (value: $0, title: $0.title) },
                selection: $selection,
                accessibilityIdentifier: "comic.upscale.mode"
            )
            if models.count > 1 {
                AppSegmentedControl(
                    options: models.map { (value: $0.id, title: $0.title) },
                    selection: $modelID,
                    accessibilityIdentifier: "comic.upscale.model"
                )
                Text(modelSummary)
                    .appChromeFont(size: 12)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.4))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, AppSpacing.large)
        .padding(.vertical, 10)
    }
}

/// 双页阅读：一个开关 + 封面对齐。
/// 开关只表达「要不要并页」；真的并排还要求横屏且宽度够，条件不满足时按单页显示。
struct ComicSpreadPicker: View {
    @Binding var isEnabled: Bool
    @Binding var alignsChapterFirstPage: Bool

    private var explanation: String {
        isEnabled
            ? "横屏且宽度足够时自动并排两页；竖屏或屏幕太窄仍按单页显示。"
            : "一次显示一页。打开后横屏会自动尝试并排两页。"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("双页阅读")
                        .appChromeFont(size: 15, weight: .medium)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.9))
                    Text(explanation)
                        .appChromeFont(size: 12)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.4))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("双页阅读", isOn: $isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(ReaderSettingsStyle.accent)
                    .accessibilityIdentifier("comic.spreadMode")
            }
            .frame(minHeight: 44)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("封面对齐")
                        .appChromeFont(size: 15, weight: .medium)
                        .foregroundStyle(ReadingChromeStyle.onChrome(isEnabled ? 0.9 : 0.48))
                    Text("每章第一页（章节封面、卷首彩页）单独占一屏，并页从下一对开始。第一章封面始终单独。")
                        .appChromeFont(size: 12)
                        .foregroundStyle(ReadingChromeStyle.onChrome(isEnabled ? 0.4 : 0.3))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("封面对齐", isOn: $alignsChapterFirstPage)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(ReaderSettingsStyle.accent)
                    .disabled(!isEnabled)
                    .accessibilityIdentifier("comic.spread.alignChapterFirstPage")
            }
            .frame(minHeight: 44)
        }
        .padding(.horizontal, AppSpacing.large)
        .padding(.vertical, 10)
    }
}

// MARK: - 设置面板

/// 漫画阅读设置面板的分页：主面板 + 三个二级页。
/// 二级页的标题与返回按钮画在面板外壳（`ReaderPanelShell`）的标题栏上，页内不再重复标题栏。
enum ComicSettingsPage: String, Hashable {
    case main
    case titleStyle
    case scroll
    case more

    var title: String {
        switch self {
        case .main: return "漫画阅读"
        case .titleStyle: return "章节标题样式"
        case .scroll: return "滚动与分割"
        case .more: return "更多设置"
        }
    }
}

/// 漫画阅读设置面板：主面板（章节标题字号、二级页入口、翻页方式、反转方向、漫画背景、亮度）
/// 与三个二级页（章节标题样式、滚动与分割、更多设置）。
///
/// 与「我的 → 漫画阅读」设置页共用同一份键与文案；页面之间不用分割线，只靠小标题与间距分组。
/// 面板高度由内容撑起：外壳按 `fitsContentHeight` 实测分配，主面板与各二级页各自收束。
@MainActor struct ComicReaderSettingsPanel: View {
    @ObservedObject var settings: ComicReaderSettings
    /// 当前页；由阅读器持有，因为二级页的返回标题栏属于面板外壳。
    var page: ComicSettingsPage = .main
    var onNavigate: (ComicSettingsPage) -> Void = { _ in }
    /// 章节标题样式的实时预览文案：阅读器传当前章节右下角浮标的实际文字。
    var chapterPreviewText: String = ""

    /// 亮度：由阅读器注入与文字阅读器共用的亮度控制器；不支持的宿主隐藏整段。
    var showsBrightnessControl: Bool = false
    var brightness: Double = 1
    var followsSystemBrightness: Bool = true
    var onBrightnessChange: (Double) -> Void = { _ in }
    var onFollowsSystemBrightnessChange: (Bool) -> Void = { _ in }

    /// 四向手势可选动作与支持集；在线漫画含换源，本地 PDF 不含。
    var swipeAvailableActions: [ReaderSwipeGestureAction] = ComicReaderSettings.onlineSwipeActions
    var swipeSupportedActions: Set<ReaderSwipeGestureAction> = ReaderSwipeGestureConfiguration.comicOnlineSupportedActions
    /// 是否展示「边读边自动缓存」开关（本地页面来源不走网络缓存）。
    var showsPrefetchingToggle = true

    private var accent: Color { ReaderSettingsStyle.accent }
    private var primaryText: Color { ReadingChromeStyle.onChrome(0.9) }
    private var secondaryText: Color { ReadingChromeStyle.onChrome(0.56) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch page {
            case .main:
                mainPage
            case .titleStyle:
                titleStylePage
            case .scroll:
                scrollPage
            case .more:
                morePage
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tint(accent)
        .background(ReaderSettingsStyle.panelBackground)
    }

    // MARK: - 主面板

    private var mainPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerCard
            sectionHeader("翻页方式")
            AppSegmentedControl(
                options: ComicPageTurnMode.allCases.map { (value: $0, title: $0.title) },
                selection: $settings.pageTurn,
                accessibilityIdentifier: "comic.pageTurn.segmented"
            )
            .padding(.horizontal, AppSpacing.large)
            ComicReversePageTurnRow(settings: settings)
            sectionHeader(
                ComicReaderSettings.title(for: ComicReaderSettings.Key.comicBackground),
                trailing: settings.comicBackground.title
            )
            ComicBackgroundPalettePicker(selection: $settings.comicBackground)
                .padding(.horizontal, AppSpacing.large)
                .padding(.top, 8)
            brightnessSection
        }
    }

    /// 顶部卡片：章节标题字号与两个二级页入口同处一块圆角卡，行间细分隔线；
    /// 与「阅读背景」等区块的卡片式分组保持一致。
    private var headerCard: some View {
        VStack(spacing: 0) {
            chapterFontRow
                .padding(.horizontal, 14)
                .frame(height: 54)
            Rectangle()
                .fill(ReadingChromeStyle.onChrome(0.08))
                .frame(height: 0.5)
                .padding(.horizontal, 14)
            entryRow
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(ReadingChromeStyle.onChrome(0.06))
        )
        .padding(.horizontal, AppSpacing.large)
    }

    /// 章节标题字号行：步进字号 + 进入「章节标题样式」二级页。
    private var chapterFontRow: some View {
        HStack(spacing: 8) {
            Text("章节标题")
                .appChromeFont(size: 15, weight: .medium)
                .foregroundStyle(primaryText)
            Spacer(minLength: 6)
            Text("\(Int(settings.chapterHeaderStyle.fontSize))")
                .appChromeFont(size: 15, weight: .medium)
                .foregroundStyle(primaryText)
                .monospacedDigit()
                .frame(minWidth: 24)
            Stepper("章节标题字号", value: $settings.chapterFontSize,
                    in: ReaderPageHeaderStyle.fontSizeRange, step: 1)
                .labelsHidden()
                .accessibilityIdentifier("reader.header.fontSize")
            Button {
                onNavigate(.titleStyle)
            } label: {
                HStack(spacing: 1) {
                    Text("标题样式")
                        .appChromeFont(size: 13, weight: .medium)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(accent)
                .padding(.leading, 6)
                .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("comic.settings.titleStyle")
        }
        .frame(minHeight: 44)
    }

    /// 二级页入口胶囊：滚动与分割 / 更多设置。
    private var entryRow: some View {
        HStack(spacing: 10) {
            entryPill(title: "滚动与分割", systemImage: "arrow.up.arrow.down", target: .scroll)
            entryPill(title: "更多设置", systemImage: "slider.horizontal.3", target: .more)
            Spacer(minLength: 0)
        }
    }

    private func entryPill(title: String, systemImage: String, target: ComicSettingsPage) -> some View {
        Button {
            onNavigate(target)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .appChromeFont(size: 13.5, weight: .medium)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .opacity(0.55)
            }
            .foregroundStyle(primaryText)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(Capsule().fill(ReadingChromeStyle.onChrome(0.1)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("comic.settings.entry.\(target.rawValue)")
    }

    @ViewBuilder
    private var brightnessSection: some View {
        if showsBrightnessControl {
            sectionHeader("亮度")
            ReaderSettingsBrightnessControl(
                brightness: brightness,
                followsSystemBrightness: followsSystemBrightness,
                onChange: onBrightnessChange,
                onFollowsSystemBrightnessChange: onFollowsSystemBrightnessChange
            )
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(ReadingChromeStyle.onChrome(0.06))
            )
            .padding(.horizontal, AppSpacing.large)
        }
    }

    // MARK: - 章节标题样式

    private var titleStylePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            chapterStylePreview
            fontSizeRow
            weightRow
            toggleRow(ComicReaderSettings.Key.showChapterTitle, isOn: $settings.showChapterTitle)
            toggleRow(ComicReaderSettings.Key.showPageProgress, isOn: $settings.showPageProgress)
            toggleRow(ComicReaderSettings.Key.showFullProgress, isOn: $settings.showFullProgress)
        }
    }

    /// 实时预览：与阅读页右下角浮标同一套字号、字重与胶囊样式。
    private var chapterStylePreview: some View {
        let text = chapterPreviewText.isEmpty ? "章节标题 12/24 · 42%" : chapterPreviewText
        return HStack(spacing: 0) {
            Spacer(minLength: 0)
            Text(text)
                .font(Font(settings.chapterHeaderStyle.font))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.black.opacity(0.62)))
        }
        .frame(maxWidth: .infinity, minHeight: 72, alignment: .bottomTrailing)
        .padding(.horizontal, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(ReadingChromeStyle.onChrome(0.06))
        )
        .padding(.horizontal, AppSpacing.large)
        .padding(.bottom, 8)
        .accessibilityIdentifier("comic.chapterStyle.preview")
    }

    private var fontSizeRow: some View {
        HStack(spacing: 8) {
            Text("字号")
                .appChromeFont(size: 15, weight: .medium)
                .foregroundStyle(primaryText)
            Spacer(minLength: 6)
            Text("\(Int(settings.chapterHeaderStyle.fontSize))")
                .appChromeFont(size: 15, weight: .medium)
                .foregroundStyle(primaryText)
                .monospacedDigit()
                .frame(minWidth: 24)
            Stepper("章节标题字号", value: $settings.chapterFontSize,
                    in: ReaderPageHeaderStyle.fontSizeRange, step: 1)
                .labelsHidden()
                .accessibilityIdentifier("reader.header.fontSize")
            Text("\(Int(ReaderPageHeaderStyle.fontSizeRange.lowerBound))–\(Int(ReaderPageHeaderStyle.fontSizeRange.upperBound))")
                .appChromeFont(size: 11.5)
                .foregroundStyle(secondaryText)
                .monospacedDigit()
                .frame(minWidth: 44, alignment: .trailing)
        }
        .padding(.horizontal, AppSpacing.large)
        .frame(minHeight: 42)
    }

    private var weightRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("字重")
                    .appChromeFont(size: 15, weight: .medium)
                    .foregroundStyle(primaryText)
                Spacer(minLength: 6)
                Text(ReaderFontWeightResolver.weightDescription(for: settings.chapterHeaderStyle.fontWeight))
                    .appChromeFont(size: 11.5)
                    .foregroundStyle(secondaryText)
            }
            ComicChapterWeightGrid(weight: $settings.chapterFontWeight)
        }
        .padding(.horizontal, AppSpacing.large)
        .padding(.bottom, 6)
    }

    // MARK: - 滚动与分割

    private var scrollPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            toggleRow(ComicReaderSettings.Key.fastScroll, isOn: $settings.fastScroll)
            note("开启后，松手滑行距离更长，适合快速浏览长条漫画。")
            toggleRow(ComicReaderSettings.Key.showDividers, isOn: $settings.showDividers)
            toggleRow(ComicReaderSettings.Key.showScrollIndicator, isOn: $settings.showScrollIndicator)
        }
    }

    // MARK: - 更多设置

    private var morePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            ReaderSwipeGestureSettingsSection(
                scope: .comic,
                style: .readerChrome,
                title: "四向手势",
                availableActions: swipeAvailableActions,
                conflictNotice: { config in
                    ReaderSwipeGesturePolicy.comicPagingConflictNotice(
                        configuration: config,
                        supportedActions: swipeSupportedActions,
                        isScrollMode: settings.pageTurn.isScroll
                    )
                }
            )

            if showsPrefetchingToggle {
                toggleRow(ComicReaderSettings.Key.prefetchingEnabled, isOn: $settings.prefetchingEnabled)
                note(ComicReaderSettings.prefetchingDescription)
            }
        }
    }

    // MARK: - 行与说明

    /// 区块标题：左侧标题，右侧可带当前值（如背景名称），与外观设置的区块标题同排版。
    private func sectionHeader(_ title: String, trailing: String? = nil) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .appChromeFont(size: 12.5, weight: .semibold)
                .foregroundStyle(secondaryText)
            Spacer(minLength: 0)
            if let trailing {
                Text(trailing)
                    .appChromeFont(size: 12, weight: .medium)
                    .foregroundStyle(secondaryText)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, AppSpacing.large)
        .padding(.top, 12)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .appChromeFont(size: 12)
            .foregroundStyle(secondaryText)
            .padding(.horizontal, AppSpacing.large)
            .padding(.bottom, 4)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toggleRow(_ key: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(ComicReaderSettings.title(for: key))
                .appChromeFont(size: 15, weight: .medium)
                .foregroundStyle(primaryText)
        }
        .toggleStyle(.switch)
        .tint(accent)
        .padding(.horizontal, AppSpacing.large)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
    }
}

/// 反转翻页方向：平移与卡片可翻转；滚动没有左右方向语义，保留原值但置灰不可点。
@MainActor struct ComicReversePageTurnRow: View {
    @ObservedObject var settings: ComicReaderSettings

    private var isEnabled: Bool { settings.pageTurn.supportsDirectionReversal }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("反转翻页方向")
                    .appChromeFont(size: 15, weight: .medium)
                    .foregroundStyle(ReadingChromeStyle.onChrome(isEnabled ? 0.9 : 0.48))
                if !isEnabled {
                    Text("滚动翻页没有左右方向，切换到平移或卡片后可开启。")
                        .appChromeFont(size: 12)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.4))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Toggle("反转翻页方向", isOn: $settings.reversePageTurnDirection)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(ReaderSettingsStyle.accent)
                .disabled(!isEnabled)
                .accessibilityIdentifier("comic.pageTurn.reverseDirection")
        }
        .padding(.horizontal, AppSpacing.large)
        .padding(.vertical, 10)
        .frame(minHeight: 46)
    }
}

/// 漫画背景色板：五色圆形色块 + 当前名称；跟随系统用上白下黑的渐变块表达。
/// 与「我的 → 漫画阅读」的分段选择器写同一个键，任一处修改都会同步。
struct ComicBackgroundPalettePicker: View {
    @Binding var selection: ComicBackgroundColor
    /// 未选中标签、色块描边与选中标签颜色：阅读器面板传 chrome 前景色，系统设置页传 .secondary / .primary。
    var captionColor: Color = ReadingChromeStyle.onChrome(0.55)
    var ringColor: Color = ReadingChromeStyle.onChrome(0.2)
    var selectedTitleColor: Color = ReadingChromeStyle.onChrome(0.9)

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(ComicBackgroundColor.allCases) { option in
                let isSelected = option == selection
                Button {
                    guard option != selection else { return }
                    AppHaptics.light()
                    selection = option
                } label: {
                    VStack(spacing: 7) {
                        tile(option, isSelected: isSelected)
                        Text(option.title)
                            .appChromeFont(size: 11.5, weight: isSelected ? .semibold : .regular)
                            .foregroundStyle(isSelected ? selectedTitleColor : captionColor)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("comic.background.option.\(option.rawValue)")
            }
        }
    }

    /// 方形色块：圆角矩形，选中时外圈强调色描边并在右上角带勾选角标。
    private func tile(_ option: ComicBackgroundColor, isSelected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(fill(option))
            .frame(width: 50, height: 50)
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(ringColor, lineWidth: 1)
            )
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 15.5, style: .continuous)
                        .strokeBorder(ReaderSettingsStyle.accent, lineWidth: 2)
                        .padding(-2.5)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(ReaderSettingsStyle.accent))
                        .offset(x: 4, y: -4)
                }
            }
            .frame(width: 50, height: 50)
    }

    private func fill(_ option: ComicBackgroundColor) -> AnyShapeStyle {
        switch option {
        case .system:
            return AnyShapeStyle(LinearGradient(colors: [Color.white, Color(white: 0.12)],
                                                startPoint: .top, endPoint: .bottom))
        case .white:
            return AnyShapeStyle(Color(uiColor: ComicBackgroundColor.white.color))
        case .offWhite:
            return AnyShapeStyle(Color(uiColor: ComicBackgroundColor.offWhite.color))
        case .darkGray:
            return AnyShapeStyle(Color(uiColor: ComicBackgroundColor.darkGray.color))
        case .black:
            return AnyShapeStyle(Color(uiColor: ComicBackgroundColor.black.color))
        }
    }
}

/// 章节标题字重九档：一行排开，选中档以强调色底与文字标出（与预览、阅读页浮标同步）。
struct ComicChapterWeightGrid: View {
    @Binding var weight: Double
    /// 未选中档的文字与底纹：阅读器面板传 chrome 色，系统设置页传 .secondary / .primary。
    var titleColor: Color = ReadingChromeStyle.onChrome(0.55)
    var fillColor: Color = ReadingChromeStyle.onChrome(0.06)

    private static let values: [Double] = [-3, -2, -1, 0, 1, 2, 3, 4, 5]
    private var accent: Color { ReaderSettingsStyle.accent }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Self.values, id: \.self) { value in
                let isSelected = abs(weight - value) < 0.001
                Button {
                    guard !isSelected else { return }
                    AppHaptics.light()
                    weight = value
                } label: {
                    Text(ReaderFontWeightResolver.weightDescription(for: value))
                        .appChromeFont(size: 10.5, weight: .medium)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(isSelected ? accent : titleColor)
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? accent.opacity(0.15) : fillColor)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("comic.chapter.weight.\(Int(value))")
            }
        }
    }
}
