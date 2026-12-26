//
//  ReaderContentFilterView.swift
//  mtsk
//
//  阅读设置 → 更多 → 过滤：标点、字词、语句。
//  Legado「替换净化」规则的导入、启停、删除及导出。
//

import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct ReaderContentFilterView: View {
    private enum RulePurpose: CaseIterable {
        case all, cleaning, replacement

        var title: String {
            switch self {
            case .all: String(localized: "全部")
            case .cleaning: String(localized: "净化")
            case .replacement: String(localized: "文字替换")
            }
        }
    }

    @ObservedObject private var store = ReaderContentFilterStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var rulePurpose = RulePurpose.all
    @State private var isImporting = false
    @State private var isExporting = false
    @State private var exportDocument: RuleExportDocument?
    @State private var showsURLImport = false
    @State private var pendingURLImport: ReaderFilterRuleCodec.ImportPreview?
    @State private var ruleImportPreview: ReaderFilterRuleCodec.ImportPreview?
    @State private var importCompletionMessage: String?
    @State private var editingRule: ReaderFilterRule?
    @State private var isCreatingRule = false
    @State private var message: String?
    let bookScope: ReaderFilterBookScope?

    init(bookScope: ReaderFilterBookScope? = nil) {
        self.bookScope = bookScope
    }

    var body: some View {
        CompatibleNavigationRoot {
            List {
                punctuationSection
                rulesSection
                toolsSection
                Section {
                    EmptyView()
                } footer: {
                    Text("过滤只影响阅读时看到的文字，缓存里仍是原文，改动后当前章节会立即重新排版。含行内图片的 <img> 标记不会被改动。")
                }
            }
            .navigationTitle("内容过滤")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isCreatingRule = true
                    } label: {
                        Label("新建规则", systemImage: "plus")
                    }
                    .accessibilityIdentifier("reader.filter.addRule")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .accessibilityIdentifier("reader.filter.done")
                }
            }
        }
        .sheet(isPresented: $isCreatingRule) {
            ReaderFilterRuleEditorSheet(initialRule: nil, currentBook: bookScope) { newRule in
                saveRule(newRule)
            }
        }
        .sheet(item: $editingRule) { rule in
            ReaderFilterRuleEditorSheet(initialRule: rule, currentBook: bookScope) { updatedRule in
                saveRule(updatedRule)
            }
        }
        .sheet(isPresented: $showsURLImport, onDismiss: {
            ruleImportPreview = pendingURLImport
            pendingURLImport = nil
        }) {
            ReaderFilterURLImportView { data in
                pendingURLImport = try ReaderFilterRuleCodec.previewImport(from: data)
            }
        }
        .sheet(item: $ruleImportPreview, onDismiss: {
            if let completion = importCompletionMessage {
                importCompletionMessage = nil
                message = completion
            }
        }) { preview in
            ReaderFilterImportPreviewSheet(preview: preview, onCancel: { ruleImportPreview = nil }) {
                let result = store.importRules(preview.rules)
                importCompletionMessage = (result.messages + preview.skipMessages).joined(separator: "\n")
                ruleImportPreview = nil
            }
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json, .plainText, .data]) { result in
            importFile(result)
        }
        .fileExporter(isPresented: $isExporting, document: exportDocument, contentType: .json,
                      defaultFilename: "replace-rules.json") { result in
            exportDocument = nil
            if case .failure(let error) = result {
                message = String(localized: "规则导出失败：\(error.localizedDescription)")
            }
        }
        .alert("提示", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(message ?? "") }
    }

    // MARK: 标点

    private var punctuationSection: some View {
        Section {
            Toggle("过滤标点符号", isOn: Binding(
                get: { store.config.punctuationEnabled },
                set: { newValue in store.update { $0.punctuationEnabled = newValue } }
            ))
            .accessibilityIdentifier("reader.filter.punctuationToggle")

            if store.config.punctuationEnabled {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(ReaderPunctuationPreset.all) { preset in
                        let isOn = isSelected(preset)
                        Button { toggle(preset) } label: {
                            Text(preset.title)
                                .font(.footnote)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity, minHeight: 32)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isOn ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(isOn ? Color.accentColor : .clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(preset.title)
                        .accessibilityValue(isOn ? "已选择" : "未选择")
                    }
                }
                .padding(.vertical, 4)

                HStack {
                    Text("其他字符")
                    TextField("例如 ※★", text: Binding(
                        get: { extraCharacters },
                        set: { setExtraCharacters($0) }
                    ))
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                }
            }
        } header: {
            Text("标点")
        } footer: {
            if store.config.punctuationEnabled {
                Text("勾选的标点会从正文里删掉；换行和段落不受影响。")
            }
        }
    }

    private var presetCharacters: Set<Character> {
        Set(ReaderPunctuationPreset.all.flatMap { Array($0.characters) })
    }

    private var extraCharacters: String {
        let preset = presetCharacters
        return String(store.config.punctuation.filter { !preset.contains($0) })
    }

    private func setExtraCharacters(_ text: String) {
        let preset = presetCharacters
        let kept = store.config.punctuation.filter { preset.contains($0) }
        let extra = text.filter { !$0.isNewline && !$0.isWhitespace }
        store.update { $0.punctuation = Self.unique(String(kept) + extra) }
    }

    private func isSelected(_ preset: ReaderPunctuationPreset) -> Bool {
        let current = Set(store.config.punctuation)
        return preset.characters.allSatisfy { current.contains($0) }
    }

    private func toggle(_ preset: ReaderPunctuationPreset) {
        let on = isSelected(preset)
        store.update { config in
            if on {
                let removing = Set(preset.characters)
                config.punctuation = String(config.punctuation.filter { !removing.contains($0) })
            } else {
                config.punctuation = Self.unique(config.punctuation + preset.characters)
            }
        }
    }

    private static func unique(_ text: String) -> String {
        var seen = Set<Character>()
        return String(text.filter { seen.insert($0).inserted })
    }

    // MARK: 规则

    private var rulesSection: some View {
        let rules = store.config.rulesVisible(from: bookScope).filter { rule in
            switch rulePurpose {
            case .all: true
            case .cleaning: rule.isCleaningRule
            case .replacement: !rule.isCleaningRule
            }
        }
        return Section {
            AppSegmentedControl(
                options: RulePurpose.allCases.map { ($0, $0.title) },
                selection: $rulePurpose,
                style: .surface,
                height: 34,
                accessibilityIdentifier: "reader.filter.purpose"
            )

            if rules.isEmpty {
                Text("没有符合当前用途的规则。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(rules) { rule in
                HStack(spacing: 12) {
                    Button {
                        editingRule = rule
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(rule.displayName).foregroundStyle(rule.isEnabled ? .primary : .secondary)
                            HStack(spacing: 6) {
                                if rule.isRegex {
                                    Text("正则").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                                }
                                if rule.bookScope != nil {
                                    Image(systemName: "book.closed")
                                        .font(.caption2)
                                        .accessibilityLabel("已限定书籍")
                                }
                                Text(rule.usesUnsupportedScript
                                     ? "脚本规则已停用"
                                     : (rule.replacement.isEmpty ? "删除" : "替换为 \(rule.replacement)"))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Toggle("", isOn: Binding(
                        get: { rule.isEnabled },
                        set: { value in setEnabled(rule.id, value) }
                    ))
                    .labelsHidden()
                    .disabled(rule.usesUnsupportedScript)
                    .accessibilityLabel("启用 \(rule.displayName)")
                }
            }
            .onDelete { offsets in
                let ids = Set(offsets.map { rules[$0].id })
                store.update { $0.rules.removeAll { ids.contains($0.id) } }
            }

            Button {
                isCreatingRule = true
            } label: {
                Label("新建净化 / 替换规则", systemImage: "plus.circle")
            }
            .accessibilityIdentifier("reader.filter.addRuleRow")

        } header: {
            Text("字词与语句")
        } footer: {
            Text("可手动新建、点击编辑，或导入/启停/删除规则。启用的规则按从上到下的顺序执行。")
        }
    }

    private func saveRule(_ rule: ReaderFilterRule) {
        guard !store.config.rules.contains(rule) else { return }
        if !store.save(rule) {
            message = String(localized: "内容过滤规则已达上限。")
        }
    }

    private func setEnabled(_ id: UUID, _ value: Bool) {
        store.update { config in
            guard let index = config.rules.firstIndex(where: { $0.id == id }) else { return }
            config.rules[index].isEnabled = value
        }
    }

    // MARK: 导入导出

    private var toolsSection: some View {
        Section {
            Button { isImporting = true } label: {
                Label("从文件导入规则", systemImage: "square.and.arrow.down")
            }
            Button { showsURLImport = true } label: {
                Label("从网络链接导入规则", systemImage: "link")
            }
            .accessibilityIdentifier("reader.filter.importURL")
            Button { importFromClipboard() } label: {
                Label("从剪贴板导入规则", systemImage: "doc.on.clipboard")
            }
            .accessibilityIdentifier("reader.filter.importClipboard")
            Button { exportToClipboard() } label: {
                Label("复制全部规则", systemImage: "doc.on.doc")
            }
            .disabled(store.config.rules.isEmpty)
            Button { exportToFile() } label: {
                Label("导出全部规则", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("reader.filter.exportFile")
            .disabled(store.config.rules.isEmpty)
            if let bookScope {
                if store.config.rules.contains(where: { $0.bookScope?.key == bookScope.key }) {
                    Button(role: .destructive) {
                        store.update { $0.rules.removeAll { $0.bookScope?.key == bookScope.key } }
                    } label: {
                        Label("清空本书专用规则", systemImage: "trash")
                    }
                }
            } else if !store.config.rules.isEmpty {
                Button(role: .destructive) {
                    store.update { $0.rules.removeAll() }
                } label: {
                    Label("清空规则", systemImage: "trash")
                }
            }
        } header: {
            Text("导入导出")
        } footer: {
            Text("支持导入、复制和保存 Legado「替换净化」格式的规则 JSON。")
        }
    }

    private func importFile(_ result: Result<URL, Error>) {
        do {
            ruleImportPreview = try ReaderFilterRuleCodec.previewImport(fromFile: result.get())
        } catch {
            message = error.localizedDescription
        }
    }

    private func importFromClipboard() {
        guard let text = UIPasteboard.general.string, let data = text.data(using: .utf8) else {
            message = "剪贴板里没有文字。"
            return
        }
        do {
            ruleImportPreview = try ReaderFilterRuleCodec.previewImport(from: data)
        } catch {
            message = error.localizedDescription
        }
    }

    private func exportToClipboard() {
        do {
            let data = try ReaderFilterRuleCodec.exportRules(store.config.rules)
            UIPasteboard.general.string = String(data: data, encoding: .utf8)
            message = "已复制 \(store.config.rules.count) 条规则（Legado 格式）。"
        } catch {
            message = error.localizedDescription
        }
    }

    private func exportToFile() {
        do {
            exportDocument = RuleExportDocument(data: try ReaderFilterRuleCodec.exportRules(store.config.rules))
            isExporting = true
        } catch {
            message = error.localizedDescription
        }
    }
}

private struct RuleExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - 网络链接导入

enum ReaderFilterURLImporter {
    static let maxPayloadBytes = 2_000_000

    enum ImportError: LocalizedError, Equatable {
        case emptyURL
        case invalidURL
        case httpStatus(Int?)
        case payloadTooLarge

        var errorDescription: String? {
            switch self {
            case .emptyURL:
                return "请输入规则链接。"
            case .invalidURL:
                return "链接格式不正确，需要 http 或 https 开头。"
            case .httpStatus(let code):
                if let code {
                    return "链接请求失败（HTTP \(code)），请检查网络或链接。"
                }
                return "链接请求失败，请检查网络或链接。"
            case .payloadTooLarge:
                return "规则文件过大（上限 2 MB）。"
            }
        }
    }

    static func validateURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ImportError.emptyURL }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            throw ImportError.invalidURL
        }
        return url
    }

    static func fetchRulesData(
        from rawURL: String,
        transport: @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
            try await URLSession.shared.data(for: $0)
        }
    ) async throws -> Data {
        let url = try validateURL(rawURL)
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw ImportError.httpStatus((response as? HTTPURLResponse)?.statusCode)
        }
        guard data.count <= maxPayloadBytes else {
            throw ImportError.payloadTooLarge
        }
        return data
    }
}

private struct ReaderFilterURLImportView: View {
    let onImported: @MainActor (Data) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var fetchTask: Task<Void, Never>?

    private var canImport: Bool {
        !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isLoading
    }

    var body: some View {
        CompatibleNavigationRoot {
            Form {
                Section {
                    TextField("https://example.com/replace.json", text: $urlText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(isLoading)
                        .accessibilityIdentifier("reader.filter.urlField")
                } header: {
                    Text("规则链接")
                } footer: {
                    Text("支持返回 Legado「替换净化」JSON 数组或本应用规则格式的 http(s) 链接。")
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.footnote)
                            .accessibilityIdentifier("reader.filter.urlError")
                    }
                }
            }
            .appSettingsSurface()
            .navigationTitle("从网络链接导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        fetchTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isLoading {
                        ProgressView()
                    } else {
                        Button("导入") { startImport() }
                            .disabled(!canImport)
                            .accessibilityIdentifier("reader.filter.urlConfirm")
                    }
                }
            }
        }
        .onDisappear { fetchTask?.cancel() }
    }

    private func startImport() {
        errorMessage = nil
        let raw = urlText
        fetchTask?.cancel()
        isLoading = true
        fetchTask = Task {
            do {
                let data = try await ReaderFilterURLImporter.fetchRulesData(from: raw)
                try Task.checkCancellation()
                try onImported(data)
                isLoading = false
                dismiss()
            } catch is CancellationError {
                isLoading = false
            } catch {
                isLoading = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct ReaderFilterRuleEditorSheet: View {
    let initialRule: ReaderFilterRule?
    let currentBook: ReaderFilterBookScope?
    let onSave: (ReaderFilterRule) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var pattern: String
    @State private var replacement: String
    @State private var isRegex: Bool
    @State private var isEnabled: Bool
    @State private var bookScope: ReaderFilterBookScope?
    @State private var scopeTitle: Bool
    @State private var scopeContent: Bool
    @State private var errorMessage: String?

    init(
        initialRule: ReaderFilterRule?,
        currentBook: ReaderFilterBookScope?,
        prefilledPattern: String? = nil,
        defaultToCurrentBook: Bool = false,
        onSave: @escaping (ReaderFilterRule) -> Void
    ) {
        self.initialRule = initialRule
        self.currentBook = currentBook
        self.onSave = onSave
        _name = State(initialValue: initialRule?.name ?? "")
        _pattern = State(initialValue: initialRule?.pattern ?? prefilledPattern ?? "")
        _replacement = State(initialValue: initialRule?.replacement ?? "")
        _isRegex = State(initialValue: initialRule?.isRegex ?? false)
        _isEnabled = State(initialValue: initialRule?.isEnabled ?? true)
        _scopeTitle = State(initialValue: initialRule?.scopeTitle ?? false)
        _scopeContent = State(initialValue: initialRule?.scopeContent ?? true)
        let savedScope = initialRule?.bookScope
        if let savedScope {
            _bookScope = State(initialValue: savedScope.key == currentBook?.key ? currentBook : savedScope)
        } else {
            _bookScope = State(initialValue: defaultToCurrentBook ? currentBook : nil)
        }
    }

    private var canSave: Bool {
        !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (scopeContent || scopeTitle)
    }

    var body: some View {
        CompatibleNavigationRoot {
            Form {
                Section("规则内容") {
                    TextField("规则名称（选填）", text: $name)
                        .accessibilityIdentifier("reader.filter.editor.name")
                    TextField("查找内容（必填）", text: $pattern)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("reader.filter.editor.pattern")
                    TextField("替换为（留空即删除/净化）", text: $replacement)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("reader.filter.editor.replacement")
                }

                Section {
                    Toggle("使用正则表达式", isOn: $isRegex)
                        .accessibilityIdentifier("reader.filter.editor.regex")
                    Toggle("启用此规则", isOn: $isEnabled)
                        .accessibilityIdentifier("reader.filter.editor.enabled")
                } footer: {
                    Text("「替换为」留空即可净化删除匹配的文字；开启正则后可用 $1、$2 引用分组。")
                }

                Section("生效范围") {
                    Toggle("应用于正文", isOn: $scopeContent)
                        .accessibilityIdentifier("reader.filter.editor.scopeContent")
                    Toggle("应用于目录标题", isOn: $scopeTitle)
                        .accessibilityIdentifier("reader.filter.editor.scopeTitle")
                    if currentBook != nil || initialRule?.bookScope != nil {
                        Picker("应用于", selection: $bookScope) {
                            Text("所有书籍").tag(nil as ReaderFilterBookScope?)
                            if let currentBook {
                                Text("仅当前书籍").tag(Optional(currentBook))
                            }
                            if let saved = initialRule?.bookScope, saved.key != currentBook?.key {
                                Text(saved.title.isEmpty ? String(localized: "已限定书籍") : saved.title)
                                    .tag(Optional(saved))
                            }
                        }
                        .accessibilityIdentifier("reader.filter.editor.bookScope")
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .appSettingsSurface()
            .navigationTitle(initialRule == nil ? "新建规则" : "编辑规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { commit() }
                        .disabled(!canSave)
                        .accessibilityIdentifier("reader.filter.editor.save")
                }
            }
        }
    }

    private func commit() {
        errorMessage = nil
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPattern.isEmpty else {
            errorMessage = String(localized: "请输入查找内容。")
            return
        }
        guard trimmedPattern.count <= ReaderFilterConfig.maxPatternLength else {
            errorMessage = String(localized: "查找内容过长，请控制在 \(ReaderFilterConfig.maxPatternLength) 字以内。")
            return
        }
        var rule = initialRule ?? ReaderFilterRule()
        rule.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        rule.pattern = pattern
        rule.replacement = replacement
        rule.isRegex = isRegex
        rule.isEnabled = isEnabled
        rule.bookScope = bookScope
        rule.scopeTitle = scopeTitle
        rule.scopeContent = scopeContent
        if rule.usesUnsupportedScript {
            errorMessage = String(localized: "暂不支持脚本规则，请使用普通文字或正则表达式。")
            return
        }
        if isRegex {
            do {
                _ = try NSRegularExpression(pattern: pattern)
            } catch {
                errorMessage = String(localized: "正则表达式无效：\(error.localizedDescription)")
                return
            }
        }
        onSave(rule)
        dismiss()
    }
}
