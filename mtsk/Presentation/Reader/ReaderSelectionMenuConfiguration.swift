import Foundation
import SwiftUI

/// 长按选字悬浮工具栏的内置功能（定义默认顺序、图标、标题与可用范围）。
public enum ReaderSelectionMenuItem: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case readFromHere
    case copy
    case underline
    case share
    case writeNote
    case configureRole
    case lookupDictionary
    case filterContent
    case searchInBook

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .readFromHere: return "从本段听"
        case .copy: return "复制"
        case .underline: return "划线"
        case .share: return "分享"
        case .writeNote: return "写笔记"
        case .configureRole: return "角色"
        case .lookupDictionary: return "词典"
        case .filterContent: return "净化"
        case .searchInBook: return "搜索"
        }
    }

    public func title(for mode: ReaderSelectionMenuBar.Mode) -> String {
        if self == .writeNote, case .existingAnnotation(let item) = mode, item.hasNote {
            return "改笔记"
        }
        return title
    }

    public var systemImage: String {
        switch self {
        case .readFromHere: return "headphones"
        case .copy: return "doc.on.doc"
        case .underline: return "underline"
        case .share: return "square.and.arrow.up"
        case .writeNote: return "square.and.pencil"
        case .configureRole: return "person.wave.2"
        case .lookupDictionary: return "book"
        case .filterContent: return "line.3.horizontal.decrease.circle"
        case .searchInBook: return "magnifyingglass"
        }
    }

    public var accessibilityIdentifier: String {
        switch self {
        case .readFromHere: return "reader.selection.listen"
        case .copy: return "reader.selection.copy"
        case .underline: return "reader.selection.underline"
        case .share: return "reader.selection.share"
        case .writeNote: return "reader.selection.note"
        case .configureRole: return "reader.selection.role"
        case .lookupDictionary: return "reader.selection.dict"
        case .filterContent: return "reader.selection.filter"
        case .searchInBook: return "reader.selection.search"
        }
    }

    public var menuAction: ReaderSelectionMenuAction {
        switch self {
        case .readFromHere: return .readFromHere
        case .copy: return .copy
        case .underline: return .underline
        case .share: return .share
        case .writeNote: return .writeNote
        case .configureRole: return .configureRole
        case .lookupDictionary: return .lookupDictionary
        case .filterContent: return .filterContent
        case .searchInBook: return .searchInBook
        }
    }

    /// 已有划线场景下「划线」由固定保留的「删划线」及下方颜色/线型条替代，其余功能照常可用。
    public func isAvailable(in mode: ReaderSelectionMenuBar.Mode) -> Bool {
        switch mode {
        case .newSelection:
            return true
        case .existingAnnotation:
            return self != .underline
        }
    }
}

/// 长按选字工具栏全局配置（在线与本地小说阅读共用，纳入设置备份恢复，不绑定单书排版方案）。
public struct ReaderSelectionMenuConfiguration: Codable, Equatable, Sendable {
    public static let storageKey = "reader.selectionMenu.configuration.v1"

    public struct Entry: Codable, Equatable, Identifiable, Sendable {
        public let item: ReaderSelectionMenuItem
        public var isEnabled: Bool

        public var id: ReaderSelectionMenuItem { item }

        public init(item: ReaderSelectionMenuItem, isEnabled: Bool = true) {
            self.item = item
            self.isEnabled = isEnabled
        }
    }

    public private(set) var entries: [Entry]

    public static let `default` = ReaderSelectionMenuConfiguration(
        entries: ReaderSelectionMenuItem.allCases.map { Entry(item: $0, isEnabled: true) }
    )

    public init(entries: [Entry]) {
        self.entries = Self.normalized(entries)
    }

    private enum CodingKeys: String, CodingKey {
        case entries
    }

    private struct RawEntry: Decodable {
        let item: String
        let isEnabled: Bool
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawEntries = try container.decodeIfPresent([RawEntry].self, forKey: .entries) ?? []
        let parsed: [Entry] = rawEntries.compactMap { raw in
            guard let item = ReaderSelectionMenuItem(rawValue: raw.item) else { return nil }
            return Entry(item: item, isEnabled: raw.isEnabled)
        }
        self.entries = Self.normalized(parsed)
    }

    /// 保证 7 项完整唯一、保留自定义顺序，且至少有 1 项处于开启状态。
    private static func normalized(_ raw: [Entry]) -> [Entry] {
        var seen = Set<ReaderSelectionMenuItem>()
        var result: [Entry] = []
        for entry in raw where !seen.contains(entry.item) {
            seen.insert(entry.item)
            result.append(entry)
        }
        for item in ReaderSelectionMenuItem.allCases where !seen.contains(item) {
            seen.insert(item)
            result.append(Entry(item: item, isEnabled: true))
        }
        if !result.contains(where: \.isEnabled), !result.isEmpty {
            result[0].isEnabled = true
        }
        return result
    }

    public var enabledItems: [ReaderSelectionMenuItem] {
        entries.filter(\.isEnabled).map(\.item)
    }

    public var isDefault: Bool {
        self == .default
    }

    public func isEnabled(_ item: ReaderSelectionMenuItem) -> Bool {
        entries.first(where: { $0.item == item })?.isEnabled ?? true
    }

    /// 是否允许关闭指定项（至少保留 1 项启用）。
    public func canDisable(_ item: ReaderSelectionMenuItem) -> Bool {
        guard isEnabled(item) else { return true }
        return enabledItems.count > 1
    }

    @discardableResult
    public mutating func setEnabled(_ enabled: Bool, for item: ReaderSelectionMenuItem) -> Bool {
        guard let index = entries.firstIndex(where: { $0.item == item }) else { return false }
        if !enabled && !canDisable(item) {
            return false
        }
        entries[index].isEnabled = enabled
        return true
    }

    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        entries.move(fromOffsets: source, toOffset: destination)
    }

    public mutating func resetToDefault() {
        self = .default
    }

    /// 按模式及当前阅读器支持集合过滤实际可用项。
    /// - 新选区：若当前场景过滤后无任何可用项，临时兜底提供「复制」（若当前场景不支持复制，则按默认顺序回退首个支持项），不修改全局排序与开关。
    /// - 已有划线：排除「划线」，菜单栏固定追加「删划线」与颜色/线型条，因此过滤结果允许为空。
    public func resolvedItems(
        for mode: ReaderSelectionMenuBar.Mode,
        supportedItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases)
    ) -> [ReaderSelectionMenuItem] {
        let filtered = enabledItems.filter { supportedItems.contains($0) && $0.isAvailable(in: mode) }
        guard filtered.isEmpty, case .newSelection = mode else {
            return filtered
        }
        if supportedItems.contains(.copy) {
            return [.copy]
        }
        if let fallback = ReaderSelectionMenuItem.allCases.first(where: {
            supportedItems.contains($0) && $0.isAvailable(in: mode)
        }) {
            return [fallback]
        }
        return []
    }

    /// 当前场景下新选区是否因所有全局已启用项均不受支持而触发了临时兜底（不修改全局配置）。
    public func usesFallbackForNewSelection(
        supportedItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases)
    ) -> Bool {
        let direct = enabledItems.filter { supportedItems.contains($0) && $0.isAvailable(in: .newSelection) }
        return direct.isEmpty && !resolvedItems(for: .newSelection, supportedItems: supportedItems).isEmpty
    }

    public var summaryText: String {
        let enabledCount = enabledItems.count
        let total = ReaderSelectionMenuItem.allCases.count
        if isDefault {
            return "全部启用（\(enabledCount)/\(total)）"
        }
        return "已启用 \(enabledCount)/\(total) 项"
    }

    public func encodedJSONString() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decoded(from jsonString: String?) -> Self {
        guard let jsonString,
              let data = jsonString.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(Self.self, from: data) else {
            return .default
        }
        return decoded
    }

    public static func current(defaults: UserDefaults = .standard) -> Self {
        decoded(from: defaults.string(forKey: storageKey))
    }

    public func save(to defaults: UserDefaults = .standard) {
        if let json = encodedJSONString() {
            defaults.set(json, forKey: Self.storageKey)
        }
    }
}

/// 长按选字工具栏管理页：实时预览 + 单项开关（至少保留一项）+ 拖动排序 + 恢复默认。
/// 不重复增加总开关（总开关由外部「长按选择文字」统一控制）。
struct ReaderSelectionMenuEditorView: View {
    @Environment(\.dismiss) private var dismiss
    var showsDoneButton: Bool = false
    var supportedItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases)
    var onBackToInteraction: (() -> Void)? = nil

    @AppStorage(ReaderSelectionMenuConfiguration.storageKey) private var storedJSON = ""
    @State private var configuration: ReaderSelectionMenuConfiguration = .current()
    @State private var previewMode: PreviewMode = .newSelection

    private enum PreviewMode: Int, CaseIterable {
        case newSelection = 0
        case existingAnnotation = 1

        var title: String {
            switch self {
            case .newSelection: return "新选区"
            case .existingAnnotation: return "已有划线"
            }
        }
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    InkSegmentedControl(
                        options: PreviewMode.allCases.map { ($0, $0.title) },
                        selection: $previewMode,
                        accessibilityIdentifier: "reader.selectionMenu.previewMode"
                    )

                    ReaderSelectionMenuPreviewBar(
                        configuration: configuration,
                        showsExistingAnnotation: previewMode == .existingAnnotation,
                        supportedItems: supportedItems
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
            } header: {
                Text("实时预览（可横向滑动）")
            } footer: {
                previewFooterText
            }

            Section {
                ForEach(configuration.entries) { entry in
                    let isLastEnabled = entry.isEnabled && !configuration.canDisable(entry.item)
                    let isSupportedHere = supportedItems.contains(entry.item)
                    HStack(spacing: 12) {
                        Image(systemName: entry.item.systemImage)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(entry.isEnabled ? ReaderSettingsStyle.accent : .secondary)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.item.title)
                                .foregroundStyle(entry.isEnabled ? .primary : .secondary)
                            if isLastEnabled && !isSupportedHere {
                                Text("至少保留 1 项功能 · 当前阅读器暂不支持")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            } else if isLastEnabled {
                                Text("至少保留 1 项功能")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            } else if !isSupportedHere {
                                Text("当前阅读器暂不支持")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        Toggle(entry.item.title, isOn: Binding(
                            get: { configuration.isEnabled(entry.item) },
                            set: { newValue in
                                var next = configuration
                                guard next.setEnabled(newValue, for: entry.item) else { return }
                                apply(next)
                            }
                        ))
                        .labelsHidden()
                        .disabled(isLastEnabled)
                        .accessibilityIdentifier("reader.selectionMenu.toggle.\(entry.item.rawValue)")
                    }
                }
                .onMove { source, destination in
                    var next = configuration
                    next.move(fromOffsets: source, toOffset: destination)
                    apply(next)
                }
                .deleteDisabled(true)
            } header: {
                Text("功能开关与排序")
            } footer: {
                Text("拖动右侧手柄调整按钮顺序，在线与本地小说阅读共用此配置，并随设置一起备份与恢复。")
            }

            Section {
                Button("恢复默认", role: .destructive) {
                    apply(.default)
                }
                .disabled(configuration.isDefault)
                .accessibilityIdentifier("reader.selectionMenu.reset")
            }
        }
        .environment(\.editMode, .constant(.active))
        .appSettingsSurface()
        .navigationTitle("选字工具栏")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if let onBackToInteraction {
                    Button {
                        dismiss()
                        onBackToInteraction()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.backward")
                                .font(.system(size: 15, weight: .semibold))
                            Text("交互")
                        }
                    }
                    .accessibilityIdentifier("reader.selectionMenu.backToInteraction")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                if showsDoneButton {
                    Button("完成") { dismiss() }
                }
            }
        }
        .onAppear {
            configuration = ReaderSelectionMenuConfiguration.current()
        }
        .onChangeCompat(of: storedJSON) { newValue in
            let decoded = ReaderSelectionMenuConfiguration.decoded(from: newValue)
            if decoded != configuration {
                configuration = decoded
            }
        }
    }

    private var previewFooterText: Text {
        if previewMode == .newSelection,
           configuration.usesFallbackForNewSelection(supportedItems: supportedItems),
           let fallbackItem = configuration.resolvedItems(for: .newSelection, supportedItems: supportedItems).first {
            return Text("当前已启用项在此阅读器中均不可用，选字时将临时保留「\(fallbackItem.title)」，不改动全局顺序与开关。已有划线固定保留「删划线」及颜色、线型条。")
        }
        return Text("工具栏采用单行自适应宽度，超出屏幕时可左右连续滑动。已有划线共用同一套顺序与开关，并固定保留「删划线」及颜色、线型条。")
    }

    private func apply(_ next: ReaderSelectionMenuConfiguration) {
        configuration = next
        if let json = next.encodedJSONString() {
            storedJSON = json
        }
    }
}

enum ReaderSelectionMenuMetrics {
    static let iconPointSize: CGFloat = 15
    static let iconSlotMinWidth: CGFloat = 20
    static let iconSlotHeight: CGFloat = 20
    static let iconTitleSpacing: CGFloat = 4
    static let titlePointSize: CGFloat = 10.5
    static let titleMinHeight: CGFloat = 15
    static let buttonHorizontalPadding: CGFloat = 8
    static let buttonVerticalPadding: CGFloat = 4
    static let buttonMinHeight: CGFloat = 44
}

/// 与 `ReaderSelectionMenuBar` 外观一致的 SwiftUI 实时预览胶囊，支持自适应宽度与横向连续滑动。
struct ReaderSelectionMenuPreviewBar: View {
    let configuration: ReaderSelectionMenuConfiguration
    let showsExistingAnnotation: Bool
    var supportedItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases)

    @State private var containerWidth: CGFloat = 0
    @State private var actionsContentWidth: CGFloat = 0
    @State private var styleContentWidth: CGFloat = 0

    private var previewMode: ReaderSelectionMenuBar.Mode {
        if showsExistingAnnotation {
            return .existingAnnotation(
                ReaderTextAnnotationItem(
                    id: "preview",
                    chapterID: "preview",
                    chapterIndex: 0,
                    range: NSRange(location: 0, length: 4),
                    style: .wave,
                    color: .terracotta,
                    hasNote: false
                )
            )
        }
        return .newSelection
    }

    var body: some View {
        let items = configuration.resolvedItems(for: previewMode, supportedItems: supportedItems)
        let itemsSignature = items.map(\.rawValue).joined(separator: ",") + (showsExistingAnnotation ? "|ann" : "|new")
        let naturalWidth = max(
            64,
            max(actionsContentWidth, showsExistingAnnotation ? styleContentWidth : 0)
        )
        let resolvedWidth: CGFloat? = {
            guard actionsContentWidth > 0 else { return nil }
            if containerWidth > 0 {
                return min(containerWidth, naturalWidth)
            }
            return naturalWidth
        }()

        VStack(spacing: 0) {
            VStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    actionsStrip(items: items)
                        .frame(minWidth: resolvedWidth, alignment: .center)
                }
                .fixedSize(horizontal: false, vertical: true)

                if showsExistingAnnotation {
                    ScrollView(.horizontal, showsIndicators: false) {
                        styleStrip
                            .frame(minWidth: resolvedWidth, alignment: .center)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 8)
            .frame(width: resolvedWidth)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(white: 0.16, opacity: 0.96))
            )
            .shadow(color: .black.opacity(0.22), radius: 10, x: 0, y: 4)
            .animation(.easeInOut(duration: 0.18), value: resolvedWidth)

            // 向下小三角箭头，模拟真实选字浮窗气泡指向。
            TriangleDownShape()
                .fill(Color(white: 0.16, opacity: 0.96))
                .frame(width: 14, height: 7)
        }
        .frame(maxWidth: .infinity)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: SelectionPreviewContainerWidthKey.self,
                    value: floor(geo.size.width)
                )
            }
        )
        // 在 ScrollView 之外用固定自然尺寸测量按钮条与样式条的真实宽度，确保关闭任意项时宽度立即回缩。
        .background(
            ZStack {
                actionsStrip(items: items)
                    .fixedSize(horizontal: true, vertical: true)
                    .id(itemsSignature)
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: SelectionPreviewActionsWidthKey.self,
                                value: ceil(geo.size.width)
                            )
                        }
                    )
                if showsExistingAnnotation {
                    styleStrip
                        .fixedSize(horizontal: true, vertical: true)
                        .background(
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: SelectionPreviewStyleWidthKey.self,
                                    value: ceil(geo.size.width)
                                )
                            }
                        )
                }
            }
            .hidden()
            .allowsHitTesting(false)
        )
        .onPreferenceChange(SelectionPreviewContainerWidthKey.self) { width in
            if width > 0, abs(containerWidth - width) > 0.5 {
                containerWidth = width
            }
        }
        .onPreferenceChange(SelectionPreviewActionsWidthKey.self) { width in
            if abs(actionsContentWidth - width) > 0.5 {
                actionsContentWidth = width
            }
        }
        .onPreferenceChange(SelectionPreviewStyleWidthKey.self) { width in
            if abs(styleContentWidth - width) > 0.5 {
                styleContentWidth = width
            }
        }
        .accessibilityIdentifier("reader.selectionMenu.previewBar")
    }

    private func actionsStrip(items: [ReaderSelectionMenuItem]) -> some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(items) { item in
                previewActionButton(
                    title: item.title(for: previewMode),
                    systemImage: item.systemImage,
                    tint: .white
                )
            }
            if showsExistingAnnotation {
                previewActionButton(
                    title: "删划线",
                    systemImage: "trash",
                    tint: Color(red: 1.0, green: 0.48, blue: 0.44)
                )
            }
        }
        .padding(.horizontal, 10)
    }

    private var styleStrip: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                ForEach(BookHighlightColor.allCases, id: \.self) { color in
                    Circle()
                        .fill(color.swiftUIColor)
                        .frame(width: 20, height: 20)
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    color == .terracotta ? Color.white : Color.white.opacity(0.3),
                                    lineWidth: color == .terracotta ? 2.2 : 1.0
                                )
                        )
                }
            }
            Rectangle()
                .fill(Color.white.opacity(0.22))
                .frame(width: 0.5, height: 16)
            HStack(spacing: 4) {
                ForEach(BookHighlightStyle.allCases, id: \.self) { style in
                    Text(style.title)
                        .font(.system(size: 11, weight: style == .wave ? .semibold : .regular))
                        .foregroundStyle(style == .wave ? Color.white : Color.white.opacity(0.68))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(style == .wave ? Color.white.opacity(0.18) : Color.clear)
                        )
                }
            }
        }
        .padding(.horizontal, 10)
    }

    private func previewActionButton(title: String, systemImage: String, tint: Color) -> some View {
        VStack(alignment: .center, spacing: ReaderSelectionMenuMetrics.iconTitleSpacing) {
            Image(systemName: systemImage)
                .font(.system(size: ReaderSelectionMenuMetrics.iconPointSize, weight: .medium))
                .foregroundStyle(tint)
                .frame(minWidth: ReaderSelectionMenuMetrics.iconSlotMinWidth)
                .frame(height: ReaderSelectionMenuMetrics.iconSlotHeight, alignment: .center)
            Text(title)
                .font(.system(size: ReaderSelectionMenuMetrics.titlePointSize, weight: .medium))
                .foregroundStyle(tint)
                .lineLimit(1)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: true, vertical: true)
                .frame(minHeight: ReaderSelectionMenuMetrics.titleMinHeight, alignment: .center)
        }
        .padding(.horizontal, ReaderSelectionMenuMetrics.buttonHorizontalPadding)
        .padding(.vertical, ReaderSelectionMenuMetrics.buttonVerticalPadding)
        .frame(minHeight: ReaderSelectionMenuMetrics.buttonMinHeight, alignment: .center)
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct TriangleDownShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct SelectionPreviewContainerWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct SelectionPreviewActionsWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct SelectionPreviewStyleWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
