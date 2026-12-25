import SwiftUI

/// 发现页「切换书源」：顶部是当前书源卡片，下面按类型分组的圆角卡片列表。
/// 视觉跟阅读器一致（香色强调红、圆角首字图标），当前书源卡片走 appGlass（iOS 26+ 为玻璃）。
struct DiscoverSourcePickerView: View {
    struct Section: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let sources: [SourceSummary]
    }

    let sections: [Section]
    let current: SourceSummary?
    let selectedAlias: String?
    var isSearching = false
    /// 底部半屏小窗模式：收紧卡片与行高，在半屏高度下展示更多书源。
    var compactSheet = false
    var onOpenSourceSettings: ((String) -> Void)? = nil
    let onSelect: (SourceSummary) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pinned = Set(UserDefaults.standard.stringArray(forKey: "site_manager_pinned_top_ids") ?? [])
    @State private var collapsed = Set(UserDefaults.standard.stringArray(forKey: "discover.collapsedSourceGroups") ?? [])
    @State private var hasInitialScrolled = false
    @State private var scrollTask: Task<Void, Never>?

    private var accent: Color {
        DiscoverAppearanceKind.active.sourcePickerAccent
    }

    var body: some View {
        ScrollViewReader { proxy in
            let groups = Self.grouped(sections, pinned: pinned)
            List {
                if let current {
                    SwiftUI.Section {
                        currentCard(current, proxy: proxy)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                            .listRowBackground(Color.clear)
                    }
                    .id(Self.topAnchor)
                }
                if sections.allSatisfy({ $0.sources.isEmpty }) {
                    SwiftUI.Section {
                        AppPageStateView(
                            kind: .empty,
                            title: String(localized: "没有匹配的书源"),
                            systemImage: "magnifyingglass"
                        )
                        .listRowBackground(Color.clear)
                    }
                } else {
                    ForEach(groups) { section in
                        SwiftUI.Section {
                            if isSearching || !collapsed.contains(section.id) {
                                ForEach(section.sources) { source in
                                row(source)
                                    .id(source.alias)
                                    .inkListRowSurface()
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) { pinButton(source) }
                                    .contextMenu { pinButton(source) }
                                }
                            }
                        } header: {
                            Button {
                                if collapsed.contains(section.id) { collapsed.remove(section.id) }
                                else { collapsed.insert(section.id) }
                                UserDefaults.standard.set(Array(collapsed), forKey: "discover.collapsedSourceGroups")
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: section.symbol)
                                    Text(section.title)
                                    Spacer()
                                    Text("\(section.sources.count)").monospacedDigit()
                                    if !isSearching {
                                        Image(systemName: collapsed.contains(section.id) ? "chevron.down" : "chevron.up")
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isSearching)
                            .accessibilityValue(collapsed.contains(section.id) && !isSearching ? "已折叠" : "已展开")
                            .appFont(size: 13, weight: .medium)
                            .foregroundStyle(InkPaper.secondaryStyle)
                            .textCase(nil)
                            .id(Self.sectionAnchor(section.id))
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .inkScrollBackground()
            .overlay(alignment: .trailing) {
                sectionIndex(groups, proxy: proxy)
                    .padding(.trailing, 2)
            }
            .onAppear {
                guard !hasInitialScrolled else { return }
                scrollToTarget(sourceID: locatableTargetAlias, proxy: proxy, animated: true)
            }
            .onChangeCompat(of: locatableTargetAlias) { alias in
                scrollTask?.cancel()
                guard !hasInitialScrolled else { return }
                scrollToTarget(sourceID: alias, proxy: proxy, animated: true)
            }
            .onDisappear {
                scrollTask?.cancel()
                scrollTask = nil
            }
        }
    }

    @ViewBuilder
    private func sectionIndex(_ groups: [Section], proxy: ScrollViewProxy) -> some View {
        let indexed = groups.filter { $0.id != "pinned" }
        if indexed.count > 1 {
            VStack(spacing: 1) {
                Button {
                    scrollTask?.cancel()
                    hasInitialScrolled = true
                    withAnimation(AppMotion.panel(reduceMotion: reduceMotion)) {
                        if current != nil {
                            proxy.scrollTo(Self.topAnchor, anchor: .top)
                        } else if let first = groups.first {
                            proxy.scrollTo(Self.sectionAnchor(first.id), anchor: .top)
                        }
                    }
                } label: {
                    Text("Top")
                        .appFont(size: 10, weight: .semibold)
                        .foregroundStyle(accent)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("回到顶部")
                .accessibilityIdentifier("discover.sourcePicker.section.top")

                ForEach(indexed) { section in
                    Text("|")
                        .appFont(size: 9, weight: .regular)
                        .foregroundStyle(InkPaper.secondaryStyle.opacity(0.45))
                        .frame(height: 10)
                        .accessibilityHidden(true)

                    Button {
                        scrollTask?.cancel()
                        hasInitialScrolled = true
                        if collapsed.remove(section.id) != nil {
                            UserDefaults.standard.set(Array(collapsed), forKey: "discover.collapsedSourceGroups")
                        }
                        withAnimation(AppMotion.panel(reduceMotion: reduceMotion)) {
                            proxy.scrollTo(Self.sectionAnchor(section.id), anchor: .top)
                        }
                    } label: {
                        Text(section.title.prefix(1))
                            .appFont(size: 11.5, weight: .medium)
                            .foregroundStyle(accent)
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(section.title)
                    .accessibilityIdentifier("discover.sourcePicker.section.\(section.id)")
                }
            }
            .padding(.vertical, 6)
            .frame(maxHeight: .infinity)
        }
    }

    private static let topAnchor = "discover-source-top"
    private static func sectionAnchor(_ id: String) -> String { "discover-source-section-" + id }

    static func grouped(_ sections: [Section], pinned: Set<String>) -> [Section] {
        var groups = sections.map { section in
            Section(id: section.id, title: section.title, symbol: section.symbol,
                    sources: section.sources.filter { !pinned.contains($0.alias) })
        }.filter { !$0.sources.isEmpty }
        let favorites = sections.flatMap(\.sources).filter { pinned.contains($0.alias) }
        if !favorites.isEmpty {
            groups.insert(Section(id: "pinned", title: String(localized: "已置顶"), symbol: "pin.fill", sources: favorites), at: 0)
        }
        return groups
    }

    private func pinButton(_ source: SourceSummary) -> some View {
        let isPinned = pinned.contains(source.alias)
        return Button {
            if isPinned { pinned.remove(source.alias) } else { pinned.insert(source.alias) }
            UserDefaults.standard.set(Array(pinned), forKey: "site_manager_pinned_top_ids")
        } label: {
            Label(isPinned ? "取消置顶" : "置顶", systemImage: isPinned ? "pin.slash" : "pin")
        }
    }

    private var targetAlias: String? {
        Self.resolveTargetAlias(selectedAlias: selectedAlias, currentAlias: current?.alias)
    }

    private var locatableTargetAlias: String? {
        Self.canLocate(sourceID: targetAlias, in: sections) ? targetAlias : nil
    }

    private func scrollToTarget(sourceID: String?, proxy: ScrollViewProxy, animated: Bool, revealCollapsed: Bool = false) {
        guard Self.canLocate(sourceID: sourceID, in: sections) else { return }
        guard let sourceID else { return }

        if !isSearching, let group = Self.grouped(sections, pinned: pinned).first(where: { $0.sources.contains { $0.alias == sourceID } }),
           collapsed.contains(group.id) {
            guard revealCollapsed else { return }
            collapsed.remove(group.id)
            UserDefaults.standard.set(Array(collapsed), forKey: "discover.collapsedSourceGroups")
        }
        scrollTask?.cancel()
        scrollTask = Task { @MainActor in
            // 等待 SwiftUI List 完成初次挂载与 Cell 布局测量
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            if animated {
                withAnimation(AppMotion.panel(reduceMotion: reduceMotion)) {
                    proxy.scrollTo(sourceID, anchor: .center)
                }
            } else {
                proxy.scrollTo(sourceID, anchor: .center)
            }
            hasInitialScrolled = true
        }
    }

    static func resolveTargetAlias(selectedAlias: String?, currentAlias: String?) -> String? {
        if let selectedAlias, !selectedAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return selectedAlias
        }
        if let currentAlias, !currentAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return currentAlias
        }
        return nil
    }

    static func canLocate(sourceID: String?, in sections: [Section]) -> Bool {
        guard let sourceID, !sourceID.isEmpty else { return false }
        return sections.contains { section in
            section.sources.contains { $0.alias == sourceID }
        }
    }

    private func currentCard(_ source: SourceSummary, proxy: ScrollViewProxy) -> some View {
        HStack(spacing: AppSpacing.small) {
            Button {
                scrollToTarget(sourceID: source.alias, proxy: proxy, animated: true, revealCollapsed: true)
            } label: {
                HStack(spacing: AppSpacing.compact) {
                    SourceMonogram(name: source.name, tint: accent, size: compactSheet ? 40 : 48)
                    VStack(alignment: .leading, spacing: compactSheet ? 2 : 3) {
                        Text("当前书源")
                            .appFont(size: 12, weight: .medium)
                            .foregroundStyle(accent)
                        Text(Self.displayName(source))
                            .appFont(size: compactSheet ? 16 : 17, weight: .semibold)
                            .foregroundStyle(InkPaper.primaryStyle)
                            .lineLimit(1)
                        if let host = Self.host(source) {
                            Text(host)
                                .appFont(size: 12)
                                .foregroundStyle(InkPaper.secondaryStyle)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(AppPressableButtonStyle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel("当前书源 \(Self.displayName(source))，轻点定位至列表位置")

            if let onOpenSourceSettings {
                Button {
                    onOpenSourceSettings(source.alias)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(AppPressableButtonStyle())
                .accessibilityLabel("书源设置")
                .accessibilityIdentifier("discover.sourcePicker.settings")
            }
        }
        .padding(compactSheet ? 12 : AppSpacing.standard)
        .appGlass(in: RoundedRectangle(cornerRadius: compactSheet ? 18 : 22, style: .continuous),
                  fallback: Color.skin(.sourcePickerCurrentFill))
    }

    private func row(_ source: SourceSummary) -> some View {
        let isSelected = source.alias == selectedAlias
        return Button {
            onSelect(source)
        } label: {
            HStack(spacing: AppSpacing.compact) {
                SourceMonogram(name: source.name,
                               tint: isSelected ? accent : (InkPaper.secondaryText),
                               size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.displayName(source))
                        .appFont(size: 16, weight: isSelected ? .semibold : .regular)
                        .foregroundStyle(InkPaper.primaryStyle)
                        .lineLimit(1)
                    if let host = Self.host(source) {
                        Text(host)
                            .appFont(size: 12)
                            .foregroundStyle(InkPaper.secondaryStyle)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if isSelected {
                    AppSelectionCheckmark(isSelected: true, style: .circle)
                }
            }
            .frame(maxWidth: .infinity, minHeight: compactSheet ? 46 : 52, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
        .accessibilityIdentifier("discover.sourcePicker.row.\(source.alias)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    static func displayName(_ source: SourceSummary) -> String {
        let name = source.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? source.alias : name
    }

    /// 只显示真实网址的域名；聚合源的 bookSourceUrl 常是一个名字，不显示。
    static func host(_ source: SourceSummary) -> String? {
        let raw = source.sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URL(string: raw)?.host, !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// 书源名的首个文字（跳过 emoji 与符号）放在圆角方块里，作为书源图标。
struct SourceMonogram: View {
    let name: String
    let tint: Color
    let size: CGFloat

    var body: some View {
        Text(Self.glyph(for: name))
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(tint.opacity(0.12))
            )
            .accessibilityHidden(true)
    }

    static func glyph(for name: String) -> String {
        let first = name.first { character in
            character.unicodeScalars.contains { $0.properties.isAlphabetic || $0.properties.numericType != nil }
                && !character.unicodeScalars.contains { $0.properties.isEmojiPresentation }
        }
        return first.map { String($0).uppercased() } ?? String(localized: "源")
    }
}
