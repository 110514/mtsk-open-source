import Foundation
import SwiftUI

/// 长按选字开关的统一存储键与试用版旧键一次性迁移工具。
public enum ReaderLongPressSelectionPreference {
    /// 与阅读引擎（`MTSKReadPageViewController` / `MTSKReadScrollContainer`）及备份白名单一致的唯一生效键。
    public static let storageKey = "tr_useLongPress"
    /// 试用版交互面板曾误写入的旧键，仅用于一次性迁移后清理，避免后续分叉。
    public static let legacyTrialStorageKey = "reader.interaction.longPressSelectText"
    /// 保持既有 UI 与无障碍测试兼容的开关标识符。
    public static let toggleAccessibilityIdentifier = "reader.interaction.longPressSelectText"

    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: storageKey) as? Bool ?? true
    }

    /// 一次性将试用版写入的 `reader.interaction.longPressSelectText` 合并回 `tr_useLongPress` 并删除试用键。
    /// - Returns: 本次调用是否检测到并清理了试用键。
    @discardableResult
    public static func migrateLegacyTrialKeyIfNeeded(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: legacyTrialStorageKey) != nil else {
            return false
        }
        if let trialValue = defaults.object(forKey: legacyTrialStorageKey) as? Bool {
            let existingCanonical = defaults.object(forKey: storageKey) as? Bool
            if existingCanonical == nil || existingCanonical != trialValue {
                defaults.set(trialValue, forKey: storageKey)
            }
        }
        defaults.removeObject(forKey: legacyTrialStorageKey)
        return true
    }
}

/// 交互面板与交互设置页共用的右上角「？」菜单：聚合阅读手势说明与「显示阅读提示按钮」开关。
struct ReaderInteractionHelpMenu: View {
    enum ChromeStyle {
        case readerChrome
        case navigationBar
    }

    var chromeStyle: ChromeStyle = .readerChrome
    var onShowTutorial: () -> Void

    @AppStorage(ReaderPreferencesStore.readerTutorialNeverShowKey) private var hidesReaderTutorial = false

    var body: some View {
        Menu {
            Button {
                AppHaptics.light()
                onShowTutorial()
            } label: {
                Label("阅读手势说明", systemImage: "hand.tap")
            }

            Button {
                AppHaptics.light()
                hidesReaderTutorial.toggle()
            } label: {
                Label(
                    "显示阅读提示按钮",
                    systemImage: !hidesReaderTutorial ? "checkmark.circle.fill" : "circle"
                )
            }
        } label: {
            Group {
                switch chromeStyle {
                case .readerChrome:
                    if AppSkinLayout.active.readerChrome.isInk {
                        Image(systemName: "questionmark")
                            .appChromeFont(size: 12, weight: .bold)
                            .foregroundStyle(InkReader.secondary)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(InkReader.fillStrong))
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    } else {
                        Image(systemName: "questionmark.circle")
                            .appChromeFont(size: 16, weight: .medium)
                            .foregroundStyle(ReadingChromeStyle.onChrome(0.76))
                            .frame(width: 40, height: 44)
                            .contentShape(Rectangle())
                    }
                case .navigationBar:
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 17, weight: .regular))
                }
            }
        }
        .accessibilityLabel("阅读手势说明与提示开关")
        .accessibilityIdentifier("reader.interaction.helpMenu")
    }
}

/// 统一的阅读交互面板内容：在线阅读器底部面板、本地阅读器底部面板与「我的 → 阅读设置 → 阅读交互」共用同一组控件。
struct ReaderInteractionPanelView: View {
    enum PresentationStyle {
        case readerChrome
        case formPage
    }

    var style: PresentationStyle = .readerChrome
    var allowsSourceSwitch: Bool = true
    var allowsBookmark: Bool = true
    var supportedSelectionItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases)
    var isOriginalEPUB: Bool = false
    let onOpenTapZoneEditor: () -> Void
    let onOpenSelectionMenuEditor: () -> Void
    var onShowTutorial: (() -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.windowMetrics) private var windowMetrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage(ReaderSwipeDirection.up.storageKey) private var upActionRaw = ReaderSwipeGestureAction.none.rawValue
    @AppStorage(ReaderSwipeDirection.down.storageKey) private var downActionRaw = ReaderSwipeGestureAction.none.rawValue
    @AppStorage(ReaderSwipeDirection.left.storageKey) private var leftActionRaw = ReaderSwipeGestureAction.none.rawValue
    @AppStorage(ReaderSwipeDirection.right.storageKey) private var rightActionRaw = ReaderSwipeGestureAction.none.rawValue
    @AppStorage(ReaderSwipeGestureConfiguration.hintEnabledStorageKey) private var showSwipeHint = true
    @AppStorage("tr_turnPageType") private var turnPageType = 0
    @AppStorage(ReaderTapZoneConfiguration.key) private var storedTapZones = ReaderTapZoneConfiguration.standard
    @AppStorage(ReaderLongPressSelectionPreference.storageKey) private var longPressSelectText = true
    @AppStorage(ReaderSelectionMenuConfiguration.storageKey) private var storedSelectionMenuJSON = ""

    private var availableActions: [ReaderSwipeGestureAction] {
        ReaderSwipeGestureAction.allCases.filter { action in
            if !allowsSourceSwitch && action == .openSourceSwitch { return false }
            if !allowsBookmark && action == .toggleBookmark { return false }
            return true
        }
    }

    private var supportedActionSet: Set<ReaderSwipeGestureAction> {
        Set(availableActions)
    }

    private var currentConfiguration: ReaderSwipeGestureConfiguration {
        ReaderSwipeGestureConfiguration(
            up: ReaderSwipeGestureConfiguration.resolvedAction(from: upActionRaw),
            down: ReaderSwipeGestureConfiguration.resolvedAction(from: downActionRaw),
            left: ReaderSwipeGestureConfiguration.resolvedAction(from: leftActionRaw),
            right: ReaderSwipeGestureConfiguration.resolvedAction(from: rightActionRaw)
        )
    }

    private var hasAnySwipeBinding: Bool {
        currentConfiguration.hasAnyAction
    }

    private var conflictNotice: String? {
        ReaderSwipeGesturePolicy.pagingConflictNotice(
            configuration: currentConfiguration,
            supportedActions: supportedActionSet,
            turnPageType: turnPageType
        )
    }

    private var showsChromeDefaultExitNotice: Bool {
        supportedActionSet.contains(.exitReader)
    }

    private var tapZoneStatusText: String {
        let normalized = ReaderTapZoneConfiguration(rawValue: storedTapZones).rawValue
        return normalized == ReaderTapZoneConfiguration.standard ? "默认" : "自定义"
    }

    private var isTapZoneCustomized: Bool {
        ReaderTapZoneConfiguration(rawValue: storedTapZones).rawValue != ReaderTapZoneConfiguration.standard
    }

    private var enabledSelectionMenuCount: Int {
        let config = ReaderSelectionMenuConfiguration.decoded(from: storedSelectionMenuJSON)
        return config.resolvedItems(for: .newSelection, supportedItems: supportedSelectionItems).count
    }

    private var usesSingleColumnGrid: Bool {
        dynamicTypeSize.isAccessibilitySize || windowMetrics.width < 340
    }

    // MARK: - Style Tokens

    private var accentColor: Color {
        switch style {
        case .readerChrome:
            return AppSkinLayout.active.readerSettings.isInk ? InkReader.accent : ReaderSettingsStyle.accent
        case .formPage:
            return InkPaper.accent
        }
    }

    private var primaryText: Color {
        switch style {
        case .readerChrome:
            return AppSkinLayout.active.readerSettings.isInk ? InkReader.text : ReadingChromeStyle.onChrome(0.92)
        case .formPage:
            return InkPaper.ink
        }
    }

    private var secondaryText: Color {
        switch style {
        case .readerChrome:
            return AppSkinLayout.active.readerSettings.isInk ? InkReader.secondary : ReadingChromeStyle.onChrome(0.56)
        case .formPage:
            return InkPaper.inkSecondary
        }
    }

    private var tertiaryText: Color {
        switch style {
        case .readerChrome:
            return AppSkinLayout.active.readerSettings.isInk ? InkReader.tertiary : ReadingChromeStyle.onChrome(0.40)
        case .formPage:
            return InkPaper.inkTertiary
        }
    }

    private var tileFill: Color {
        switch style {
        case .readerChrome:
            return AppSkinLayout.active.readerSettings.isInk ? InkReader.fill : ReadingChromeStyle.wellFill
        case .formPage:
            return InkPaper.fill
        }
    }

    private var tileAccentFill: Color {
        switch style {
        case .readerChrome:
            return AppSkinLayout.active.readerSettings.isInk
                ? InkReader.accentSoft.opacity(0.62)
                : ReaderSettingsStyle.accent.opacity(0.14)
        case .formPage:
            return InkPaper.accentSoft
        }
    }

    private var cardSurface: Color {
        switch style {
        case .readerChrome:
            return .clear
        case .formPage:
            return InkPaper.surface
        }
    }

    private var hairlineColor: Color {
        switch style {
        case .readerChrome:
            return AppSkinLayout.active.readerSettings.isInk ? InkReader.hairline : ReadingChromeStyle.hairline
        case .formPage:
            return InkPaper.hairline
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: style == .formPage ? 16 : 0) {
            if isOriginalEPUB {
                originalEPUBContent
            } else {
                swipeSection
                if style == .readerChrome {
                    Rectangle()
                        .fill(hairlineColor)
                        .frame(height: 0.5)
                        .padding(.horizontal, AppSpacing.large)
                }
                tapAndLongPressSection
            }
        }
        .onAppear {
            normalizeLegacyStoredValues()
        }
    }

    // MARK: - Section 1: 滑动（四格直选 + 悬浮提示开关）

    private var swipeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("滑动")
                    .appChromeFont(size: 13, weight: .semibold)
                    .foregroundStyle(secondaryText)

                Spacer(minLength: 8)

                Button {
                    guard hasAnySwipeBinding else { return }
                    AppHaptics.light()
                    upActionRaw = ReaderSwipeGestureAction.none.rawValue
                    downActionRaw = ReaderSwipeGestureAction.none.rawValue
                    leftActionRaw = ReaderSwipeGestureAction.none.rawValue
                    rightActionRaw = ReaderSwipeGestureAction.none.rawValue
                } label: {
                    Text("恢复默认")
                        .appChromeFont(size: 13, weight: .medium)
                        .foregroundStyle(hasAnySwipeBinding ? accentColor : tertiaryText)
                        .frame(minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasAnySwipeBinding)
                .accessibilityIdentifier("reader.swipeGesture.reset")
            }

            let columns = usesSingleColumnGrid
                ? [GridItem(.flexible(), spacing: 8)]
                : [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

            LazyVGrid(columns: columns, spacing: 8) {
                swipeDirectionTile(direction: .up, binding: $upActionRaw)
                swipeDirectionTile(direction: .down, binding: $downActionRaw)
                swipeDirectionTile(direction: .left, binding: $leftActionRaw)
                swipeDirectionTile(direction: .right, binding: $rightActionRaw)
            }

            if let conflictNotice {
                Text(conflictNotice)
                    .appChromeFont(size: 12)
                    .foregroundStyle(secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("reader.swipeGesture.conflictNotice")
            }

            if showsChromeDefaultExitNotice {
                Text("工具栏收起时生效；工具栏展开时右滑默认退出阅读。")
                    .appChromeFont(size: 12)
                    .foregroundStyle(secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("reader.swipeGesture.chromeDefaultExitNotice")
            }

            Toggle(isOn: $showSwipeHint) {
                Text("滑动时显示提示")
                    .appChromeFont(size: 15, weight: .regular)
                    .foregroundStyle(primaryText)
            }
            .toggleStyle(.switch)
            .tint(accentColor)
            .padding(.top, 2)
            .accessibilityIdentifier("reader.swipeGesture.showHint")
        }
        .padding(.horizontal, style == .formPage ? 16 : AppSpacing.large)
        .padding(.vertical, style == .formPage ? 14 : 12)
        .background(
            Group {
                if style == .formPage {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(cardSurface)
                }
            }
        )
    }

    @ViewBuilder
    private func swipeDirectionTile(
        direction: ReaderSwipeDirection,
        binding: Binding<String>
    ) -> some View {
        let selected = ReaderSwipeGestureConfiguration.resolvedAction(from: binding.wrappedValue)
        let isUnsupportedInCurrentContext = selected != .none && !supportedActionSet.contains(selected)
        let isCustomActive = selected != .none && !isUnsupportedInCurrentContext
        let displayActionText = isUnsupportedInCurrentContext ? "仅在线" : selected.shortTitle

        Menu {
            ForEach(availableActions) { action in
                Toggle(isOn: .radio(isOn: !isUnsupportedInCurrentContext && selected == action) {
                    guard binding.wrappedValue != action.rawValue else { return }
                    AppHaptics.light()
                    binding.wrappedValue = action.rawValue
                }) {
                    Text(action.shortTitle)
                }
            }
        } label: {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: direction.arrowSystemImage)
                        .font(.system(size: 12, weight: .semibold))
                    Text(direction.dragVerb)
                        .appChromeFont(size: 13.5, weight: .medium)
                        .lineLimit(1)
                }
                .foregroundStyle(isCustomActive ? primaryText : secondaryText)
                .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 4)

                HStack(spacing: 3) {
                    Text(displayActionText)
                        .appChromeFont(size: 13.5, weight: isCustomActive ? .semibold : .regular)
                        .foregroundStyle(isCustomActive ? accentColor : secondaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isCustomActive ? accentColor.opacity(0.8) : tertiaryText)
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isCustomActive ? tileAccentFill : tileFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isCustomActive ? accentColor.opacity(0.32) : Color.clear, lineWidth: 0.8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(direction.dragVerb)，\(displayActionText)")
        .accessibilityIdentifier("reader.swipeGesture.\(direction.rawValue)")
    }

    // MARK: - Section 2: 点击与长按

    private var tapAndLongPressSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("点击与长按")
                .appChromeFont(size: 13, weight: .semibold)
                .foregroundStyle(secondaryText)
                .padding(.bottom, 6)

            Button {
                AppHaptics.light()
                onOpenTapZoneEditor()
            } label: {
                HStack(spacing: 10) {
                    Text("点击区域")
                        .appChromeFont(size: 15, weight: .regular)
                        .foregroundStyle(primaryText)
                    Spacer(minLength: 8)
                    Text(tapZoneStatusText)
                        .appChromeFont(size: 13.5, weight: isTapZoneCustomized ? .medium : .regular)
                        .foregroundStyle(isTapZoneCustomized ? accentColor : secondaryText)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(tertiaryText)
                }
                .frame(minHeight: 46)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("reader.tapZones.settings")

            Rectangle()
                .fill(hairlineColor)
                .frame(height: 0.5)

            Toggle(isOn: Binding(
                get: { longPressSelectText },
                set: { newValue in
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        longPressSelectText = newValue
                    }
                }
            )) {
                Text("长按选字")
                    .appChromeFont(size: 15, weight: .regular)
                    .foregroundStyle(primaryText)
            }
            .toggleStyle(.switch)
            .tint(accentColor)
            .frame(minHeight: 46)
            .accessibilityIdentifier(ReaderLongPressSelectionPreference.toggleAccessibilityIdentifier)

            if longPressSelectText {
                Rectangle()
                    .fill(hairlineColor)
                    .frame(height: 0.5)

                Button {
                    AppHaptics.light()
                    onOpenSelectionMenuEditor()
                } label: {
                    HStack(spacing: 10) {
                        Text("选字工具栏")
                            .appChromeFont(size: 15, weight: .regular)
                            .foregroundStyle(primaryText)
                        Spacer(minLength: 8)
                        Text("已启用 \(enabledSelectionMenuCount) 项")
                            .appChromeFont(size: 13.5)
                            .foregroundStyle(secondaryText)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(tertiaryText)
                    }
                    .frame(minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("reader.interaction.selectionMenu")
            }
        }
        .padding(.horizontal, style == .formPage ? 16 : AppSpacing.large)
        .padding(.vertical, style == .formPage ? 14 : 12)
        .background(
            Group {
                if style == .formPage {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(cardSurface)
                }
            }
        )
    }

    // MARK: - Original EPUB fallback

    private var originalEPUBContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let onShowTutorial {
                Button {
                    AppHaptics.light()
                    onShowTutorial()
                } label: {
                    HStack {
                        Text("阅读手势说明")
                            .appChromeFont(size: 15, weight: .regular)
                            .foregroundStyle(primaryText)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(tertiaryText)
                    }
                    .frame(minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("reader.interaction.tutorial")
            }

            Text("原版 EPUB 保留原书手势与排版，不提供自定义滑动与选字工具栏。")
                .appChromeFont(size: 12.5)
                .foregroundStyle(secondaryText)
        }
        .padding(.horizontal, style == .formPage ? 16 : AppSpacing.large)
        .padding(.vertical, 12)
    }

    private func normalizeLegacyStoredValues() {
        if ReaderLongPressSelectionPreference.migrateLegacyTrialKeyIfNeeded() {
            let migrated = ReaderLongPressSelectionPreference.isEnabled()
            if longPressSelectText != migrated {
                longPressSelectText = migrated
            }
        }
        let bindings: [Binding<String>] = [$upActionRaw, $downActionRaw, $leftActionRaw, $rightActionRaw]
        for binding in bindings {
            let resolved = ReaderSwipeGestureConfiguration.resolvedAction(from: binding.wrappedValue).rawValue
            if binding.wrappedValue != resolved {
                binding.wrappedValue = resolved
            }
        }
    }
}

/// 「我的 → 阅读设置 → 阅读交互」独立设置页，与阅读器内底部面板共用同一套交互控件。
struct ReaderInteractionSettingsPage: View {
    @State private var showsTapZoneEditor = false
    @State private var showsSelectionMenuEditor = false
    @State private var showsTutorialSheet = false
    @State private var tutorialStep = 0

    @AppStorage(ReaderPreferencesStore.readerTutorialNeverShowKey) private var hidesReaderTutorial = false

    private static let tutorialSteps: [(title: String, message: String)] = [
        ("轻点左右翻页，中间呼出菜单", "默认轻点屏幕左侧翻上一页、右侧翻下一页，点击中间区域可展开或收起工具栏；工具栏展开时右滑默认退出阅读。"),
        ("四向滑动可自定义动作", "在「滑动」四格中点选即可绑定退出阅读、切换书签、打开目录等动作，立即生效。"),
        ("长按正文选字与划线", "开启「长按选字」后，长按正文可划线、写笔记、净化或搜索，工具栏项支持自定义开关与排序。")
    ]

    var body: some View {
        ScrollView {
            ReaderInteractionPanelView(
                style: .formPage,
                allowsSourceSwitch: true,
                allowsBookmark: true,
                onOpenTapZoneEditor: { showsTapZoneEditor = true },
                onOpenSelectionMenuEditor: { showsSelectionMenuEditor = true },
                onShowTutorial: {
                    tutorialStep = 0
                    showsTutorialSheet = true
                }
            )
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 28)
        }
        .appSettingsSurface()
        .navigationTitle("阅读交互")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                ReaderInteractionHelpMenu(chromeStyle: .navigationBar) {
                    tutorialStep = 0
                    showsTutorialSheet = true
                }
            }
        }
        .sheet(isPresented: $showsTapZoneEditor) {
            ReaderTapZoneEditor()
        }
        .sheet(isPresented: $showsSelectionMenuEditor) {
            CompatibleNavigationRoot {
                ReaderSelectionMenuEditorView(showsDoneButton: true)
            }
        }
        .sheet(isPresented: $showsTutorialSheet) {
            CompatibleNavigationRoot {
                ScrollView {
                    ReaderTutorialCard(
                        step: tutorialStep,
                        totalSteps: Self.tutorialSteps.count,
                        title: Self.tutorialSteps[tutorialStep].title,
                        message: Self.tutorialSteps[tutorialStep].message,
                        onPrevious: tutorialStep > 0 ? { tutorialStep -= 1 } : nil,
                        onNext: tutorialStep + 1 < Self.tutorialSteps.count ? { tutorialStep += 1 } : nil,
                        onDismiss: { showsTutorialSheet = false },
                        onNeverShowAgain: {
                            hidesReaderTutorial = true
                            showsTutorialSheet = false
                        }
                    )
                    .padding(16)
                }
                .appSettingsSurface()
                .navigationTitle("阅读手势说明")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showsTutorialSheet = false }
                    }
                }
            }
        }
    }
}
