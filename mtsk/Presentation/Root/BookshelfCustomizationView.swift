import SwiftUI

/// 书架自定义入口：顶部切换「列表 / 书封」。两个模式各自独立草稿、回退历史与样式库。
struct BookshelfCustomizationView: View {
    @AppStorage("bookshelf.display.mode") private var displayModeRaw = BookshelfDisplayMode.list.rawValue
    @State private var mode: ShelfCustomizationMode = .list
    @State private var didChooseInitialMode = false

    var body: some View {
        VStack(spacing: 0) {
            Picker("自定义模式", selection: $mode) {
                ForEach(ShelfCustomizationMode.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(ShelfCustomizationTheme.canvas)
            .accessibilityIdentifier("bookshelf.customization.mode")
            ShelfLayoutEditorView(mode: mode) { appliedMode in
                // 应用后书架自动切换到当前编辑的模式，避免回到书架仍是另一种展示方式。
                switch appliedMode {
                case .list: displayModeRaw = BookshelfDisplayMode.list.rawValue
                case .cover: displayModeRaw = BookshelfDisplayMode.cover.rawValue
                }
            }
            .id(mode)
        }
        .background(ShelfCustomizationTheme.canvas.ignoresSafeArea())
        .onAppear {
            guard !didChooseInitialMode else { return }
            didChooseInitialMode = true
            // 默认进入书架当前展示的模式；从列表 / 书封对应的入口都能直接编辑对应样式。
            mode = BookshelfDisplayMode(rawValue: displayModeRaw) == .cover ? .cover : .list
        }
    }
}

/// 编辑器持有独立草稿。两个入口都只在「应用」时写入书架和个人样式。
private struct ShelfLayoutEditorView: View {
    let mode: ShelfCustomizationMode
    let onApply: (ShelfCustomizationMode) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var draft = ShelfLayoutLibrary()
    @State private var loaded = false
    @State private var history: [BookshelfRowCustomizationConfiguration] = []
    @State private var selected: ShelfCustomField?
    @State private var sample: ShelfPreviewSample = .regular
    @State private var panel: Panel?
    @State private var confirmReset = false
    @State private var failedToSave = false
    @State private var dragSession = UUID()
    @State private var selectedStyleID = "preset.daily"
    @State private var styleBaseline: BookshelfRowCustomizationConfiguration?
    @State private var previousSavedStyleCount = 0

    private var store: BookshelfRowCustomizationStore { mode == .cover ? .forCover : .shared }
    private var defaultStyleChoiceID: String { mode == .cover ? "preset.readTo" : "preset.daily" }

    private enum Panel: Identifiable {
        case style(ShelfCustomField), library
        var id: String {
            switch self {
            case .style(let field): return field.rawValue
            case .library: return "library"
            }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            if mode == .cover {
                ScrollView {
                    VStack(spacing: 0) {
                        coverPreview(width: width)
                        customizationForm(availableWidth: width)
                    }
                }
                .appCanvasBackgroundCompat(ShelfCustomizationTheme.canvas)
            } else {
                let presentation = ShelfCustomRowMetrics.presentation(
                    viewportWidth: width, size: typeSize, configuration: draft.current, values: sample.values
                )
                let canPin = presentation.rowHeight + 44 < proxy.size.height * 0.46
                ScrollView {
                    if #available(iOS 17.0, *) {
                        LazyVStack(spacing: 0, pinnedViews: canPin ? [.sectionHeaders] : []) {
                            Section {
                                customizationForm(availableWidth: width)
                            } header: {
                                preview(width: width, presentation: presentation)
                            }
                        }
                    } else {
                        // iOS 16（16.5.1 真机复现）：NavigationStack 里 LazyVStack 吸顶分区头会反复
                        // 重排滚动位置（AttributeGraph 布局循环，主线程占满被 watchdog 杀掉）。
                        // 老系统改为普通 VStack 滚动，预览随内容滚走。
                        VStack(spacing: 0) {
                            preview(width: width, presentation: presentation)
                            customizationForm(availableWidth: width)
                        }
                    }
                }
                .appCanvasBackgroundCompat(ShelfCustomizationTheme.canvas)
            }
        }
        .tint(ShelfCustomizationTheme.accent)
        .navigationTitle("书架自定义")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("应用") { apply() }
                    .accessibilityIdentifier("bookshelf.customization.apply")
            }
        }
        .onAppear {
            guard !loaded else { return }
            let loadedDraft = store.editingLibrary()
            draft = loadedDraft
            styleBaseline = store.library.current
            previousSavedStyleCount = loadedDraft.saved.count
            loaded = true
            syncStyleSelectionID()
        }
        .sheet(item: $panel) { item in
            switch item {
            case .style(let field):
                ShelfFieldStyleEditor(configuration: draft.current, field: field, mode: mode, sample: sample) { style in
                    edit(feedback: false, animated: false) { $0.current.setStyle(style, for: field) }
                    selected = nil
                }
            case .library:
                ShelfLayoutLibraryView(library: draft, mode: mode) { updated in
                    store.persistSavedStyles(updated.saved)
                    edit(feedback: false, animated: false) { $0 = updated }
                    selected = nil
                    syncStyleSelectionID()
                    if updated.saved.contains(where: { $0.configuration.hasSameStyle(as: updated.current) }) {
                        styleBaseline = updated.current
                    }
                }
            }
        }
        .alert("恢复默认样式？", isPresented: $confirmReset) {
            Button("恢复默认", role: .destructive) {
                edit { $0.current = BookshelfRowCustomizationConfiguration(mode: mode) }
                selected = nil
                syncStyleSelectionID()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(mode == .cover
                 ? "还原内置的书封默认样式和文字样式，保留已保存的样式。点击应用后生效。"
                 : "还原内置的日常样式和文字样式，保留已保存的样式。点击应用后生效。")
        }
        .alert("样式未保存", isPresented: $failedToSave) {
            Button("好", role: .cancel) {}
        } message: { Text("请检查样式后重试，草稿会留在当前页面。") }
    }

    @ViewBuilder
    private func customizationForm(availableWidth width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            presets(availableWidth: min(width, 560) - 32)
            lineEditor
            spacingOptions
            if mode == .cover {
                booksPerRowSection
            }
            libraryActions
        }
        .padding(16)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func coverPreview(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("书封预览").font(.subheadline).foregroundStyle(ShelfCustomizationTheme.secondaryText)
                Spacer()
                sampleMenu
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            ShelfCoverLayoutPreview(
                viewportWidth: width, configuration: draft.current,
                samples: coverPreviewSamples(booksPerRow: draft.current.booksPerRow),
                selected: selected, select: select
            )
            ShelfCustomizationHairline()
        }
        .background(ShelfLayoutPreview.backgroundColor)
    }

    private func coverPreviewSamples(booksPerRow: Int) -> [ShelfPreviewSample] {
        let order = [sample] + ShelfPreviewSample.allCases.filter { $0 != sample }
        // 预览只展示一行，卡片数 = 当前每行书籍量（与真实网格列数一致），整体缩放到固定高度预算内。
        let count = min(max(booksPerRow, BookshelfRowCustomizationConfiguration.booksPerRowRange.lowerBound),
                        BookshelfRowCustomizationConfiguration.booksPerRowRange.upperBound)
        return (0..<count).map { order[$0 % order.count] }
    }

    private var sampleMenu: some View {
        Menu {
            Picker("示例书籍", selection: $sample) {
                ForEach(ShelfPreviewSample.allCases) { example in
                    Text(example.title).tag(example)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(sample.title)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .font(.subheadline)
            .foregroundStyle(ShelfCustomizationTheme.accent)
            .frame(minHeight: 36)
        }
        .accessibilityIdentifier("bookshelf.customization.sample")
    }

    @ViewBuilder
    private func preview(width: CGFloat, presentation: ShelfRowPresentation) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("列表预览").font(.subheadline).foregroundStyle(ShelfCustomizationTheme.secondaryText)
                Spacer()
                sampleMenu
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            ShelfLayoutPreview(width: width, presentation: presentation, sample: sample,
                               selected: selected, select: select)
            ShelfCustomizationHairline()
        }
        .background(ShelfLayoutPreview.backgroundColor)
    }

    private func presets(availableWidth: CGFloat) -> some View {
        let cardWidth: CGFloat
        if mode == .cover {
            // 竖向卡片较窄：同一行尽量多放；超出后横向滑动并露出下一张边缘（沿用列表模式）。
            let visible = max(3, Int((availableWidth + 9) / 87))
            let hasMore = styleChoices.count > visible
            let occupied: CGFloat = hasMore ? 22 : 0
            cardWidth = min(104, max(78, floor((availableWidth - occupied - CGFloat(visible - 1) * 9) / CGFloat(visible))))
        } else {
            // 存在已保存样式时缩小卡片并露出第 4 张边缘，提示右侧还有可滑动内容。
            let hasMoreThanThreeStyles = styleChoices.count > 3
            let occupiedWidth: CGFloat = hasMoreThanThreeStyles ? 49 : 18
            cardWidth = max(78, floor((availableWidth - occupiedWidth) / 3))
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("选个样式").font(.headline).foregroundStyle(ShelfCustomizationTheme.text)
                Spacer()
                Button { panel = .library } label: {
                    Label(isCurrentStyleModified ? String(localized: "保存样式")
                                                 : String(localized: "我的样式"),
                          systemImage: "square.stack")
                        .font(.subheadline)
                }
                .accessibilityIdentifier("bookshelf.customization.library.open")
            }
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 9) {
                        ForEach(styleChoices) { choice in
                            Button { applyStyleChoice(choice.id) } label: {
                                styleCard(choice, active: choice.id == resolvedStyleSelectionID)
                                    .frame(width: cardWidth)
                            }
                            .buttonStyle(AppPressableButtonStyle())
                            .accessibilityAddTraits(choice.id == resolvedStyleSelectionID ? .isSelected : [])
                            .accessibilityIdentifier(styleIdentifier(for: choice))
                            .id(choice.id)
                        }
                    }
                }
                .accessibilityIdentifier("bookshelf.customization.styleStrip")
                .onAppear {
                    scrollStyleIntoView(resolvedStyleSelectionID, proxy: reader, animated: false)
                }
                .onChangeCompat(of: resolvedStyleSelectionID) { id in
                    scrollStyleIntoView(id, proxy: reader, animated: true)
                }
                .onChangeCompat(of: draft.saved.count) { newCount in
                    let didAdd = newCount > previousSavedStyleCount
                    previousSavedStyleCount = newCount
                    guard didAdd, let last = draft.saved.last else { return }
                    scrollStyleIntoView("saved.\(last.id.uuidString)", proxy: reader, animated: true,
                                        anchor: .trailing)
                }
            }
            if isCurrentStyleModified {
                Text("修改已自动保存，点击右上角「应用」后生效。")
                    .font(.caption)
                    .foregroundStyle(ShelfCustomizationTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("bookshelf.customization.draft.hint")
            }
        }
    }

    private func scrollStyleIntoView(_ id: String, proxy: ScrollViewProxy, animated: Bool,
                                     anchor: UnitPoint = .center) {
        DispatchQueue.main.async {
            if animated {
                withAnimation(AppMotion.standard) {
                    proxy.scrollTo(id, anchor: anchor)
                }
            } else {
                proxy.scrollTo(id, anchor: anchor)
            }
        }
    }

    private var styleChoices: [ShelfStyleChoice] {
        let builtins: [ShelfStyleChoice]
        switch mode {
        case .list:
            builtins = ShelfLayoutPreset.allCases.map { preset in
                ShelfStyleChoice(id: "preset.\(preset.rawValue)", title: preset.title, lines: preset.lines,
                                 configuration: previewConfiguration(lines: preset.lines), isSaved: false)
            }
        case .cover:
            builtins = ShelfCoverLayoutPreset.allCases.map { preset in
                ShelfStyleChoice(id: "preset.\(preset.rawValue)", title: preset.title, lines: preset.lines,
                                 configuration: previewConfiguration(lines: preset.lines), isSaved: false)
            }
        }
        let saved = draft.saved.map {
            ShelfStyleChoice(id: "saved.\($0.id.uuidString)", title: $0.name,
                             lines: $0.configuration.lines, configuration: $0.configuration, isSaved: true)
        }
        return builtins + saved
    }

    /// 内置预设只替换行布局，字段样式（字号 / 颜色 / 对齐等）沿用当前草稿。
    private func previewConfiguration(lines: [ShelfLine]) -> BookshelfRowCustomizationConfiguration {
        var config = draft.current
        config.lines = lines
        return config
    }

    private var resolvedStyleSelectionID: String {
        styleChoices.contains { $0.id == selectedStyleID } ? selectedStyleID
            : (styleChoices.first?.id ?? defaultStyleChoiceID)
    }

    private var isCurrentStyleModified: Bool {
        guard let styleBaseline else { return false }
        return draft.current != styleBaseline
    }

    private func styleIdentifier(for choice: ShelfStyleChoice) -> String {
        let raw = choice.id.split(separator: ".", maxSplits: 1).last.map(String.init) ?? choice.id
        return "bookshelf.customization.\(choice.isSaved ? "savedStyle" : "preset").\(raw)"
    }

    private func styleCard(_ choice: ShelfStyleChoice, active: Bool) -> some View {
        VStack(spacing: mode == .cover ? 3 : 7) {
            if mode == .cover {
                ShelfCoverLayoutThumbnail(configuration: choice.configuration)
            } else {
                ShelfLayoutThumbnail(lines: choice.lines)
            }
            Text(choice.title).font(.subheadline.weight(.medium)).lineLimit(1)
        }
        .padding(.vertical, mode == .cover ? 7 : 11)
        .padding(.horizontal, mode == .cover ? 4 : 6)
        .frame(maxWidth: .infinity)
        .foregroundStyle(active ? ShelfCustomizationTheme.accent : ShelfCustomizationTheme.text)
        .background(active ? ShelfCustomizationTheme.accent.opacity(0.10) : ShelfCustomizationTheme.card,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(active ? ShelfCustomizationTheme.accent : ShelfCustomizationTheme.separator,
                              lineWidth: active ? 1.3 : 0.6)
        }
        .contentShape(Rectangle())
    }

    private var builtinPresetLines: [(id: String, lines: [ShelfLine])] {
        switch mode {
        case .list:
            return ShelfLayoutPreset.allCases.map { ("preset.\($0.rawValue)", $0.lines) }
        case .cover:
            return ShelfCoverLayoutPreset.allCases.map { ("preset.\($0.rawValue)", $0.lines) }
        }
    }

    private func applyStyleChoice(_ id: String) {
        if let preset = builtinPresetLines.first(where: { $0.id == id }) {
            selectedStyleID = id
            edit(resetBaseline: true) { $0.current.lines = preset.lines }
            selected = nil
        } else if let entry = draft.saved.first(where: { "saved.\($0.id.uuidString)" == id }) {
            selectedStyleID = id
            edit(resetBaseline: true) { library in
                var next = entry.configuration
                // 每行书籍量属于书架排版偏好，套用个人样式时保持当前值。
                next.booksPerRow = library.current.booksPerRow
                library.current = next
            }
            selected = nil
        }
    }

    private func syncStyleSelectionID() {
        let choices = styleChoices
        if let saved = draft.saved.first(where: { $0.configuration.hasSameStyle(as: draft.current) }) {
            let id = "saved.\(saved.id.uuidString)"
            if choices.contains(where: { $0.id == id }) {
                selectedStyleID = id
                return
            }
        }
        if let preset = builtinPresetLines.first(where: { $0.lines == draft.current.lines }) {
            selectedStyleID = preset.id
            return
        }
        if !choices.contains(where: { $0.id == selectedStyleID }) {
            selectedStyleID = choices.contains(where: { $0.id == defaultStyleChoiceID })
                ? defaultStyleChoiceID : (choices.first?.id ?? defaultStyleChoiceID)
        }
    }

    private var lineEditor: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("逐行排版").font(.headline).foregroundStyle(ShelfCustomizationTheme.text)
                Spacer()
                if !history.isEmpty {
                    Button { undo() } label: { Label("回退", systemImage: "arrow.uturn.backward") }
                        .font(.subheadline)
                }
            }
            VStack(spacing: 0) {
                ForEach(draft.current.lines.indices, id: \.self) { i in
                    let line = draft.current.lines[i]
                    ShelfLineEditorRow(index: i, line: line, lineCount: draft.current.lines.count,
                                       selected: selected, unused: draft.current.unusedFields,
                                       session: dragSession, select: select, place: place,
                                       moveLine: { source, destination in
                                           moveLine(from: source, to: destination)
                                       })
                    if let selected, line.fields.contains(selected) {
                        fieldActions(selected, line: line, index: i)
                    }
                    if i < draft.current.lines.count - 1 {
                        ShelfCustomizationHairline().padding(.leading, 14)
                    }
                }
                if !draft.current.unusedFields.isEmpty {
                    ShelfCustomizationHairline().padding(.leading, 14)
                    Menu {
                        ForEach(draft.current.unusedFields) { field in
                            Button(field.title) { place(field, draft.current.lines.count, nil) }
                        }
                    } label: {
                        Label("添加一行", systemImage: "plus")
                            .font(.subheadline)
                            .foregroundStyle(ShelfCustomizationTheme.accent)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("bookshelf.customization.addLine")
                }
            }
            .background(ShelfCustomizationTheme.card)
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(ShelfCustomizationTheme.separator, lineWidth: 0.6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            Text(mode == .cover
                 ? "　　点击预览文字或标签可选中字段；选中后点其他行的「移到这里」可跨行移动；按住行首手柄拖动整行排序，按住字段标签拖到其他行 / 位置重排；也可用「前移 / 后移 / 上移 / 下移」和「靠左 / 居中 / 靠右」。"
                 : "　　点击预览文字或标签可选中字段；用「前移 / 后移 / 上移 / 下移」排序，也可按住行首手柄或长按字段标签拖动。")
                .font(.footnote)
                .foregroundStyle(ShelfCustomizationTheme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func fieldActions(_ field: ShelfCustomField, line: ShelfLine, index: Int) -> some View {
        let position = line.fields.firstIndex(of: field) ?? 0
        let isTrailing = line.trailing == field
        let leadingCount = line.trailing == nil ? line.fields.count : max(0, line.fields.count - 1)
        let currentAlign = draft.current.style(for: field).align
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 6)], spacing: 6) {
            Button("样式") {
                AppHaptics.selection()
                panel = .style(field)
            }
            .accessibilityIdentifier("bookshelf.customization.style")
            if !isTrailing, position > 0 {
                Button("前移") { place(field, index, position - 1) }
            }
            if !isTrailing, position + 1 < leadingCount {
                Button("后移") { place(field, index, position + 1) }
            }
            if index > 0 {
                Button("上移") { place(field, index - 1, nil) }
                    .accessibilityIdentifier("bookshelf.customization.movePrevLine")
            }
            if index + 1 < draft.current.lines.count {
                Button("下移") { place(field, index + 1, nil) }
                    .accessibilityIdentifier("bookshelf.customization.moveNextLine")
            }
            if mode == .cover {
                // 书封模式：每个字段独立选择靠左 / 居中 / 靠右（取代列表模式的行尾「靠右」）。
                ForEach(ShelfFieldAlignment.allCases, id: \.self) { alignment in
                    Button {
                        edit { library in
                            var style = library.current.style(for: field)
                            style.align = alignment
                            library.current.setStyle(style, for: field)
                        }
                    } label: {
                        Label(alignment.title, systemImage: currentAlign == alignment ? "checkmark" : "circle")
                    }
                    .accessibilityAddTraits(currentAlign == alignment ? .isSelected : [])
                    .accessibilityIdentifier("bookshelf.customization.align.\(alignment.rawValue)")
                }
            } else {
                Button(isTrailing ? "取消靠右" : "靠右") {
                    edit { $0.current.toggleTrailing(field) }
                }
                .accessibilityIdentifier("bookshelf.customization.toggleTrailing")
            }
            if line.fields.count > 1 {
                Button("独占一行") {
                    edit { $0.current.split(field) }
                }
            }
            if line.fields.count > 1 || draft.current.lines.count > 1 {
                Button("隐藏", role: .destructive) {
                    edit { $0.current.hide(field) }
                    selected = nil
                }
            }
            Button("完成") { select(field) }
        }
        .buttonStyle(.bordered)
        .font(.footnote)
        .padding(.horizontal, 8)
        .padding(.bottom, 10)
    }

    private var spacingOptions: some View {
        VStack(spacing: 10) {
            HStack {
                Text("相邻分隔").foregroundStyle(ShelfCustomizationTheme.text)
                Spacer()
                Picker("相邻分隔", selection: setting(\.separator)) {
                    ForEach(ShelfFieldSeparator.allCases, id: \.self) { separator in
                        Text(separator.title).tag(separator)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 190)
            }
            Text("仅对同行连续排列的相邻字段生效；靠右对齐字段与左侧之间不显示圆点。")
                .font(.caption)
                .foregroundStyle(ShelfCustomizationTheme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("bookshelf.customization.separator.hint")
            ShelfCustomizationHairline()
            Stepper(value: setting(\.lineSpacing), in: BookshelfRowCustomizationConfiguration.spacingRange) {
                Text("行间距  \(draft.current.lineSpacing) pt")
                    .monospacedDigit()
                    .foregroundStyle(ShelfCustomizationTheme.text)
            }
        }
        .font(.subheadline)
        .padding(14)
        .background(ShelfCustomizationTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ShelfCustomizationTheme.separator, lineWidth: 0.6)
        }
    }

    private var booksPerRowSection: some View {
        let count = draft.current.booksPerRow
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("每行书籍量").foregroundStyle(ShelfCustomizationTheme.text)
                Spacer()
                Picker("每行书籍量", selection: setting(\.booksPerRow)) {
                    ForEach(Array(BookshelfRowCustomizationConfiguration.booksPerRowRange), id: \.self) { value in
                        Text("\(value) 本").tag(value)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 230)
                .accessibilityIdentifier("bookshelf.customization.booksPerRow")
            }
            Text("沿用「块」的概念：每行 \(count) 本时，块宽 = 可用宽度 ÷ \(count)（扣除列间距），封面按皮肤比例同步缩放；字段随块宽相对 3 列基准自适应缩放 0.90×–1.75×，最小 0.90× 保证文字清晰可读，放不下的内容省略截断。")
                .font(.caption)
                .foregroundStyle(ShelfCustomizationTheme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.subheadline)
        .padding(14)
        .background(ShelfCustomizationTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ShelfCustomizationTheme.separator, lineWidth: 0.6)
        }
    }

    private var libraryActions: some View {
        HStack {
            Button("恢复默认") { confirmReset = true }
                .accessibilityIdentifier("bookshelf.customization.reset")
            Spacer()
        }
        .font(.subheadline)
        .foregroundStyle(ShelfCustomizationTheme.accent)
        .padding(.bottom, 20)
    }

    private func setting<T>(_ key: WritableKeyPath<BookshelfRowCustomizationConfiguration, T>) -> Binding<T> {
        Binding(get: { draft.current[keyPath: key] }, set: { value in
            edit { $0.current[keyPath: key] = value }
        })
    }

    private func select(_ field: ShelfCustomField) {
        guard draft.current.lineIndex(of: field) != nil else { return }
        AppHaptics.selection()
        withAnimation(AppMotion.standard) { selected = selected == field ? nil : field }
    }

    private func place(_ field: ShelfCustomField, _ target: Int, _ position: Int?) {
        edit { $0.current.place(field, in: target, at: position) }
    }

    private func moveLine(from source: Int, to destination: Int) {
        edit { $0.current.moveLine(from: source, to: destination) }
    }

    private func edit(feedback: Bool = true, animated: Bool = true, resetBaseline: Bool = false,
                      _ change: (inout ShelfLayoutLibrary) -> Void) {
        var next = draft
        change(&next)
        if resetBaseline { styleBaseline = next.current }
        guard next != draft else { return }
        // 布局回退只记录 current；个人样式的保存、重命名、删除等不进入回退历史。
        if next.current != draft.current {
            history.append(draft.current)
            if history.count > 40 { history.removeFirst() }
        }
        if feedback { AppHaptics.selection() }
        if animated {
            withAnimation(AppMotion.spring) { draft = next }
        } else {
            draft = next
        }
        store.saveDraft(next)
    }

    private func undo() {
        guard let previous = history.popLast() else { return }
        AppHaptics.selection()
        withAnimation(AppMotion.spring) {
            draft.current = previous
            draft.saved = store.library.saved
            selected = nil
        }
        store.saveDraft(draft)
        syncStyleSelectionID()
    }

    private func apply() {
        guard loaded, store.applyConfiguration(draft.current) else {
            failedToSave = true
            return
        }
        draft.current = store.library.current
        draft.saved = store.library.saved
        styleBaseline = draft.current
        AppHaptics.success()
        onApply(mode)
        dismiss()
    }
}

private struct ShelfStyleChoice: Identifiable {
    let id: String
    let title: String
    let lines: [ShelfLine]
    let configuration: BookshelfRowCustomizationConfiguration
    let isSaved: Bool
}
