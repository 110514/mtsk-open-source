//
//  ComicReaderSettings.swift
//  mtsk
//
//  PR-4：漫画阅读设置。与参考实现（StandarReader 2.56.1
//  `dir_res/plist_settingComicRead.plist` + `plist_settingKeyInfo.plist`）
//  键名、标题、默认值逐项对齐：
//  - cr_popGestureType：漫画阅读时侧滑返回方式
//  - cr_showCpTitle：显示章节标题（default true）
//  - cr_showPProgress：显示章节页进度（default true）
//  - cr_showFProgress：显示全书百分比进度（default false）
//  - cr_fastS：快速滚动（default false）
//  - cr_showS：显示分割线（default false）
//  - cr_showSI：显示滚动条（default false）
//  - comic_prefetchingEnabled：预加载开关（参考二进制内键，无 plist 条目，默认开）
//  - cr_pageType：翻页方式（滚动/平移/卡片），default 滚动
//  - comic.pageTurn.reverseDirection：反转翻页方向（平移/卡片），default false
//  - comic.background：漫画背景颜色（跟随系统/纯白/灰白/黑色），default 跟随系统
//

import Combine
import Foundation
import SwiftUI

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
        Key.prefetchingEnabled: "预加载",
        Key.comicBackground: "漫画背景",
    ]

    nonisolated static let comicBackgroundDescription = "图片以外的上下留白；平移、卡片翻页与圆角裁切使用同一颜色。"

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
        self.showFullProgress = bool(Key.showFullProgress, fallback: false)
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
        self.reversePageTurnDirection = pageTurnPreference.reversesDirection
        self.comicBackground = comicBackground
    }
}

// MARK: - 设置面板

/// 漫画背景四选一，阅读器设置面板与「我的 → 漫画阅读」设置页共用。
struct ComicBackgroundOptionsPicker: View {
    @Binding var selection: ComicBackgroundColor

    var body: some View {
        Picker("漫画背景颜色", selection: $selection) {
            ForEach(ComicBackgroundColor.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .accessibilityIdentifier("comic.background.picker")
    }
}

/// 漫画阅读设置面板（选项与「我的 → 漫画阅读」设置页一致）：侧滑返回、进度信息、漫画背景、滚动。
@MainActor struct ComicReaderSettingsPanel: View {
    @ObservedObject var settings: ComicReaderSettings
    @AppStorage(ReaderPopGestureMode.comicPopGestureKey) private var popGestureType = ReaderPopGestureMode.guarded.rawValue

    private var accent: Color { ReaderSettingsStyle.accent }
    private var primaryText: Color { ReadingChromeStyle.onChrome(0.9) }
    private var secondaryText: Color { ReadingChromeStyle.onChrome(0.56) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("阅读时侧滑返回方式")
                    .appChromeFont(size: 15, weight: .medium)
                    .foregroundStyle(primaryText)
                Spacer(minLength: 8)
                Picker("阅读时侧滑返回方式", selection: $popGestureType) {
                    ForEach(ReaderPopGestureMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(accent)
            }
            .padding(.horizontal, AppSpacing.large)
            .padding(.vertical, 6)
            .frame(minHeight: 44)

            ReaderSettingsDivider()

            sectionHeader("进度信息")
            toggleRow(ComicReaderSettings.Key.showChapterTitle, isOn: $settings.showChapterTitle)
            ReaderHeaderTypographyControls(
                fontSize: $settings.chapterFontSize,
                fontWeight: $settings.chapterFontWeight,
                title: "章节标题"
            )
            .padding(.horizontal, AppSpacing.large)
            .padding(.vertical, 4)
            toggleRow(ComicReaderSettings.Key.showPageProgress, isOn: $settings.showPageProgress)
            toggleRow(ComicReaderSettings.Key.showFullProgress, isOn: $settings.showFullProgress)

            ReaderSettingsDivider()

            sectionHeader(ComicReaderSettings.title(for: ComicReaderSettings.Key.comicBackground))
            ComicBackgroundOptionsPicker(selection: $settings.comicBackground)
                .padding(.horizontal, AppSpacing.large)
                .padding(.vertical, 6)
            Text(ComicReaderSettings.comicBackgroundDescription)
                .appChromeFont(size: 12)
                .foregroundStyle(secondaryText)
                .padding(.horizontal, AppSpacing.large)
                .padding(.bottom, 4)
                .fixedSize(horizontal: false, vertical: true)

            ReaderSettingsDivider()

            sectionHeader("滚动")
            toggleRow(ComicReaderSettings.Key.fastScroll, isOn: $settings.fastScroll)
            Text("开启后，松手滑行距离更长，适合快速浏览长条漫画。")
                .appChromeFont(size: 12)
                .foregroundStyle(secondaryText)
                .padding(.horizontal, AppSpacing.large)
                .padding(.bottom, 4)
                .fixedSize(horizontal: false, vertical: true)
            toggleRow(ComicReaderSettings.Key.showDividers, isOn: $settings.showDividers)
            toggleRow(ComicReaderSettings.Key.showScrollIndicator, isOn: $settings.showScrollIndicator)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tint(accent)
        .background(ReaderSettingsStyle.panelBackground)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .appChromeFont(size: 12.5, weight: .semibold)
            .foregroundStyle(secondaryText)
            .padding(.horizontal, AppSpacing.large)
            .padding(.top, 10)
            .padding(.bottom, 2)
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
