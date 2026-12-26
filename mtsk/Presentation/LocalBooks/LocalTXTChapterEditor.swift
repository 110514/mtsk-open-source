import SwiftUI
import UniformTypeIdentifiers

/// Rebuilds from the retained original; a preview never modifies the library.
struct LocalTXTChapterEditor: View {
    private struct PreviewConfiguration: Equatable {
        let pattern: String
        let replacement: String
        let encodingName: String?
    }

    private struct PreviewResult {
        let config: PreviewConfiguration
        let summary: LocalTXTChapterCatalog.PreviewSummary
    }

    let book: LocalBook
    @ObservedObject var library: LocalBookLibrary
    @ObservedObject private var customRuleStore = LocalTXTCustomRuleStore.shared
    var onApplied: () -> Void = {}
    @EnvironmentObject private var container: DependencyContainer
    @Environment(\.dismiss) private var dismiss
    @State private var pattern: String
    @State private var replacement: String
    @State private var encodingName: String?
    @State private var previewResult: PreviewResult?
    @State private var detectedEvaluations: [LocalTXTChapterRuleEvaluation] = []
    @State private var isLoadingEvaluations = false
    @State private var autoDetectStatus: String?
    @State private var showCustomRegexEditor: Bool
    @State private var customRuleName: String = ""
    @State private var customRuleSaveStatus: String?
    @State private var isPreviewing = false
    @State private var isApplying = false
    @State private var previewToken = 0
    @State private var error: String?
    @State private var isImporting = false
    @State private var importedRules: LocalTXTChapterRuleImport?

    init(book: LocalBook, library: LocalBookLibrary, onApplied: @escaping () -> Void = {}) {
        self.book = book; self.library = library; self.onApplied = onApplied
        let initialPattern = book.txtChapterPattern ?? LocalBookLibraryWorker.defaultTXTChapterPattern
        let initialReplacement = book.txtChapterTitleReplacement ?? ""
        _pattern = State(initialValue: initialPattern)
        _replacement = State(initialValue: initialReplacement)
        _encodingName = State(initialValue: book.txtEncodingName)
        let matchesCustom = LocalTXTCustomRuleStore.shared.matchingRule(pattern: initialPattern, replacement: initialReplacement) != nil
        let matchesPreset = LocalTXTChapterRuleSet.matchingPreset(pattern: initialPattern, replacement: initialReplacement) != nil
        _showCustomRegexEditor = State(initialValue: !matchesCustom && !matchesPreset)
    }

    private var currentConfig: PreviewConfiguration {
        PreviewConfiguration(pattern: pattern, replacement: replacement, encodingName: encodingName)
    }

    private var isPreviewCurrent: Bool {
        previewResult?.config == currentConfig
    }

    private var previewChapters: [LocalBook.Chapter] {
        previewResult?.summary.chapters ?? []
    }

    private var currentRuleName: String {
        customRuleStore.matchingRule(pattern: pattern, replacement: replacement)?.name
            ?? LocalTXTChapterRuleSet.matchingPreset(pattern: pattern, replacement: replacement)?.name
            ?? "自定义规则"
    }

    private var ruleSectionFooter: String {
        let notice = "应用后保留原 TXT 文件并尽量保留阅读位置，本书旧听书进度将重置。"
        if let autoDetectStatus {
            return "\(autoDetectStatus)\n\(notice)"
        }
        return notice
    }

    private var previewSectionTitle: String {
        if isPreviewing {
            return "预览 · 正在识别"
        }
        if let result = previewResult, result.config == currentConfig {
            return "预览 · \(result.summary.chapters.count) 章（均长约 \(result.summary.averageChapterChars) 字）"
        }
        if !previewChapters.isEmpty {
            return "预览 · 待更新（上次 \(previewChapters.count) 章）"
        }
        return "预览"
    }

    var body: some View {
        CompatibleNavigationRoot {
            Form {
                Section {
                    NavigationLink {
                        LocalTXTChapterRulePickerView(
                            customRuleStore: customRuleStore,
                            selectedPattern: pattern,
                            selectedReplacement: replacement,
                            evaluations: detectedEvaluations,
                            isLoadingEvaluations: isLoadingEvaluations,
                            onEnsureEvaluations: loadEvaluationsIfNeeded,
                            onCustomRulesChanged: { detectedEvaluations = [] },
                            onSelect: { newPattern, newReplacement in
                                selectAndPreview(pattern: newPattern, replacement: newReplacement)
                            }
                        )
                    } label: {
                        HStack {
                            Text("当前规则")
                                .foregroundStyle(Color.primary)
                            Spacer()
                            Text(currentRuleName)
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                        }
                    }

                    Picker("文件编码", selection: $encodingName) {
                        Text("自动识别").tag(nil as String?)
                        ForEach(LocalTextEncodingDecoder.manualEncodingOptions) { option in
                            Text(option.title).tag(Optional(option.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(isApplying)
                    .accessibilityIdentifier("local.catalog.encoding")

                    Button("自动识别最佳规则") {
                        Task { await runAutoDetect() }
                    }
                    .disabled(isPreviewing || isApplying)
                    .accessibilityIdentifier("local.catalog.autoDetect")

                    Button("从文件导入规则") { isImporting = true }
                        .disabled(isApplying)
                        .accessibilityIdentifier("local.catalog.import")
                } header: {
                    Text("目录规则与编码")
                } footer: {
                    Text(ruleSectionFooter)
                }

                Section {
                    DisclosureGroup("自定义正则与替换", isExpanded: $showCustomRegexEditor) {
                        regexInputField("章节标题正则表达式", text: $pattern, identifier: "local.catalog.customPattern")
                        regexInputField("标题替换模板（可选，如 $1 $2）", text: $replacement, identifier: "local.catalog.customReplacement")
                        TextField("规则名称（保存时选填）", text: $customRuleName)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .accessibilityIdentifier("local.catalog.customRuleName")
                        Button("预览匹配结果") {
                            Task { await loadPreview() }
                        }
                        .accessibilityIdentifier("local.catalog.preview")
                        .disabled(isPreviewing || isApplying || isPreviewCurrent)
                        Button("保存到我的规则库") {
                            saveCurrentCustomRule()
                        }
                        .accessibilityIdentifier("local.catalog.saveCustomRule")
                        .disabled(isApplying || pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if let customRuleSaveStatus {
                            Text(customRuleSaveStatus)
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                    }
                }

                if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                    }
                }

                Section {
                    if !isPreviewCurrent && !isPreviewing {
                        Text("规则或编码已修改，点击「预览匹配结果」更新目录预览。")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                    if isPreviewCurrent, let warning = previewQualityWarning {
                        Text(warning)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Group {
                        if previewChapters.count <= 53 {
                            ForEach(Array(previewChapters.enumerated()), id: \.element.id) { index, chapter in
                                chapterPreviewRow(number: index + 1, title: chapter.title)
                            }
                        } else {
                            ForEach(Array(previewChapters.prefix(50).enumerated()), id: \.element.id) { index, chapter in
                                chapterPreviewRow(number: index + 1, title: chapter.title)
                            }
                            Text("… 略去中间 \(previewChapters.count - 53) 章 …")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                            ForEach(Array(previewChapters.suffix(3).enumerated()), id: \.element.id) { offset, chapter in
                                chapterPreviewRow(number: previewChapters.count - 3 + offset + 1, title: chapter.title)
                            }
                        }
                    }
                    .opacity(isPreviewCurrent ? 1 : 0.45)
                } header: {
                    HStack(spacing: 8) {
                        Text(previewSectionTitle)
                        if isPreviewing {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
            }
            .appSettingsSurface()
            .disabled(isApplying)
            .overlay {
                if isApplying {
                    ProgressView("正在重建目录…")
                        .padding()
                        .appGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .navigationTitle("重新识别目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(isApplying)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") { Task { await apply() } }
                        .accessibilityIdentifier("local.catalog.apply")
                        .disabled(isApplying || isPreviewing || !isPreviewCurrent || previewChapters.isEmpty)
                }
            }
            .onChangeCompat(of: pattern) { _ in
                if !isPreviewing {
                    autoDetectStatus = nil
                }
                customRuleSaveStatus = nil
                error = nil
            }
            .onChangeCompat(of: replacement) { _ in
                if !isPreviewing {
                    autoDetectStatus = nil
                }
                customRuleSaveStatus = nil
                error = nil
            }
            .onChangeCompat(of: encodingName) { newValue in
                detectedEvaluations = []
                autoDetectStatus = nil
                error = nil
                let nextConfig = PreviewConfiguration(pattern: pattern, replacement: replacement, encodingName: newValue)
                Task { await loadPreview(config: nextConfig) }
            }
            .task { await loadPreview() }
            .interactiveDismissDisabled(isApplying)
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json, .plainText]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= ReaderFilterURLImporter.maxPayloadBytes else {
                    throw LocalBookImportError.invalid("规则文件过大或无法读取。")
                }
                importedRules = try LocalTXTChapterRuleImport.decode(Data(contentsOf: url))
            } catch { self.error = error.localizedDescription }
        }
        .sheet(item: $importedRules) { rules in
            CompatibleNavigationRoot {
                List {
                    if rules.skippedCount > 0 {
                        Text("已跳过 \(rules.skippedCount) 条停用或无效规则。").foregroundStyle(Color.secondary)
                    }
                    ForEach(rules.rules) { rule in
                        Button {
                            importedRules = nil
                            selectAndPreview(pattern: rule.pattern, replacement: rule.replacement)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(rule.name)
                                    .foregroundStyle(Color.primary)
                                if let example = rule.example {
                                    Text(example).font(.caption).foregroundStyle(Color.secondary).lineLimit(1)
                                }
                                Text(rule.pattern).font(.caption2).foregroundStyle(Color.secondary).lineLimit(2)
                            }
                        }
                    }
                }
                .navigationTitle("选择导入的目录规则")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { importedRules = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("全部保存") {
                            let count = customRuleStore.importRules(rules.rules)
                            detectedEvaluations = []
                            importedRules = nil
                            autoDetectStatus = "已保存 \(count) 条规则到自定义规则库。"
                        }
                        .accessibilityIdentifier("local.catalog.import.saveAll")
                        .disabled(rules.rules.isEmpty)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func regexInputField(_ placeholder: String, text: Binding<String>, identifier: String) -> some View {
        Group {
            if #available(iOS 16.0, *) {
                TextField(placeholder, text: text, axis: .vertical)
                    .lineLimit(1...5)
            } else {
                TextField(placeholder, text: text)
            }
        }
        .font(.system(.footnote, design: .monospaced))
        .textInputAutocapitalization(.never)
        .disableAutocorrection(true)
        .submitLabel(.done)
        .onSubmit { Task { await loadPreview() } }
        .accessibilityIdentifier(identifier)
    }

    private func chapterPreviewRow(number: Int, title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.secondary)
                .frame(minWidth: 28, alignment: .trailing)
            Text(title)
        }
    }

    private var previewQualityWarning: String? {
        guard let summary = previewResult?.summary else { return nil }
        if summary.averageChapterChars < 150, summary.chapters.count >= 5 {
            return "平均每章较短，可能误切了正文段落，建议换用更严格的规则。"
        }
        if summary.averageChapterChars > 20_000 {
            return "平均每章较长，可能漏切了部分章节标题。"
        }
        return nil
    }

    private func saveCurrentCustomRule() {
        error = nil
        do {
            let saved = try customRuleStore.save(
                name: customRuleName,
                pattern: pattern,
                replacement: replacement,
                example: isPreviewCurrent ? previewChapters.first?.title : nil
            )
            detectedEvaluations = []
            customRuleName = saved.name
            customRuleSaveStatus = "已保存「\(saved.name)」到自定义规则库，后续导入 TXT 会自动参与识别。"
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func selectAndPreview(pattern newPattern: String, replacement newReplacement: String) {
        pattern = newPattern
        replacement = newReplacement
        autoDetectStatus = nil
        let nextConfig = PreviewConfiguration(pattern: newPattern, replacement: newReplacement, encodingName: encodingName)
        Task { await loadPreview(config: nextConfig) }
    }

    private func loadEvaluationsIfNeeded() async {
        guard detectedEvaluations.isEmpty, !isLoadingEvaluations else { return }
        isLoadingEvaluations = true
        defer { isLoadingEvaluations = false }
        if let evaluations = try? await library.detectTXTChapterRules(id: book.id, encodingName: encodingName) {
            detectedEvaluations = evaluations
        }
    }

    private func runAutoDetect() async {
        guard !isApplying else { return }
        previewToken += 1
        let token = previewToken
        let requestedEncoding = encodingName
        isPreviewing = true
        error = nil
        do {
            let evaluations = try await library.detectTXTChapterRules(id: book.id, encodingName: requestedEncoding)
            guard previewToken == token else { return }
            detectedEvaluations = evaluations
            if let best = evaluations.first, best.score >= LocalTXTChapterRuleDetector.minimumDetectionScore {
                pattern = best.rule.pattern
                replacement = best.rule.replacement
                autoDetectStatus = "已推荐「\(best.rule.name)」，抽样识别 \(best.effectiveChapterCount) 章（均长约 \(best.averageBodyChars) 字）。"
                let config = PreviewConfiguration(
                    pattern: best.rule.pattern,
                    replacement: best.rule.replacement,
                    encodingName: requestedEncoding
                )
                await performPreview(config: config, token: token)
            } else {
                isPreviewing = false
                autoDetectStatus = "未检测到高置信度章节格式，可选择其他规则或自定义正则。"
            }
        } catch {
            guard previewToken == token else { return }
            isPreviewing = false
            self.error = error.localizedDescription
        }
    }

    private func loadPreview(config requested: PreviewConfiguration? = nil) async {
        guard !isApplying else { return }
        previewToken += 1
        let token = previewToken
        isPreviewing = true
        error = nil
        await performPreview(config: requested ?? currentConfig, token: token)
    }

    private func performPreview(config: PreviewConfiguration, token: Int) async {
        let allowFallback = book.txtChapterPattern == nil && config.encodingName != book.txtEncodingName
        do {
            let summary = try await library.previewTXTChapterSummary(
                id: book.id,
                pattern: config.pattern,
                replacement: config.replacement,
                encodingName: config.encodingName,
                allowUnmatchedFallback: allowFallback
            )
            guard previewToken == token else { return }
            isPreviewing = false
            guard currentConfig == config else { return }
            previewResult = PreviewResult(config: config, summary: summary)
        } catch {
            guard previewToken == token else { return }
            isPreviewing = false
            guard currentConfig == config else { return }
            self.error = error.localizedDescription
            previewResult = nil
        }
    }

    private func apply() async {
        guard !isApplying, !isPreviewing, isPreviewCurrent else { return }
        isApplying = true; error = nil
        defer { isApplying = false }
        let allowFallback = book.txtChapterPattern == nil && encodingName != book.txtEncodingName
        let session = ReadAloudSessionStore.shared
        let id = LocalBookReadAloudSource.bookID(for: book)
        let wasPlaying = session.readAloudBookID == id && session.isPlaying
        if wasPlaying { session.pause() }
        do {
            try await library.rebuildTXTChapters(
                id: book.id,
                pattern: pattern,
                replacement: replacement,
                encodingName: encodingName,
                allowUnmatchedFallback: allowFallback
            )
        } catch {
            self.error = error.localizedDescription
            if wasPlaying, session.readAloudBookID == id { session.resume() }
            return
        }
        await session.abandonResume(for: id)
        do {
            try await container.readAloudProgressRepository.retire(bookID: id)
            try await container.readAloudProgressRepository.remove(bookID: id)
        } catch { library.errorMessage = "目录已更新，旧听书进度清理失败：\(error.localizedDescription)" }
        onApplied()
        dismiss()
    }
}

private struct LocalTXTChapterRulePickerView: View {
    @ObservedObject var customRuleStore: LocalTXTCustomRuleStore
    let selectedPattern: String
    let selectedReplacement: String
    let evaluations: [LocalTXTChapterRuleEvaluation]
    let isLoadingEvaluations: Bool
    let onEnsureEvaluations: () async -> Void
    let onCustomRulesChanged: () -> Void
    let onSelect: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if isLoadingEvaluations && evaluations.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在抽样检测各规则命中情况…")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
            if !customRuleStore.rules.isEmpty {
                Section("自定义规则") {
                    ForEach(customRuleStore.rules) { rule in
                        ruleRow(
                            name: rule.name,
                            example: rule.isEnabled ? (rule.example ?? rule.pattern) : "已停用自动识别 · \(rule.example ?? rule.pattern)",
                            ruleID: rule.id,
                            pattern: rule.pattern,
                            replacement: rule.replacement,
                            accessibilityID: "local.catalog.custom.\(rule.id)"
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("删除", role: .destructive) {
                                customRuleStore.remove(id: rule.id)
                                onCustomRulesChanged()
                            }
                            Button(rule.isEnabled ? "停用" : "启用") {
                                customRuleStore.setEnabled(id: rule.id, isEnabled: !rule.isEnabled)
                                onCustomRulesChanged()
                            }
                            .tint(rule.isEnabled ? .orange : .green)
                        }
                    }
                }
            }
            Section("内置常用规则") {
                ForEach(LocalTXTChapterRuleSet.presets) { rule in
                    ruleRow(
                        name: rule.name,
                        example: rule.example,
                        ruleID: rule.id,
                        pattern: rule.pattern,
                        replacement: rule.replacement,
                        accessibilityID: rule.accessibilityID ?? "local.catalog.preset.\(rule.id)"
                    )
                }
            }
        }
        .navigationTitle("选择目录规则")
        .navigationBarTitleDisplayMode(.inline)
        .task { await onEnsureEvaluations() }
    }

    @ViewBuilder
    private func ruleRow(
        name: String,
        example: String,
        ruleID: String,
        pattern: String,
        replacement: String,
        accessibilityID: String
    ) -> some View {
        let isSelected = selectedPattern == pattern && selectedReplacement == replacement
        let evaluation = evaluations.first { $0.rule.id == ruleID && $0.effectiveChapterCount > 0 }
        Button {
            onSelect(pattern, replacement)
            dismiss()
        } label: {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name)
                        .foregroundStyle(Color.primary)
                    Text(example)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if let evaluation {
                    Text("抽样 \(evaluation.effectiveChapterCount) 章")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
                AppSelectionCheckmark(isSelected: isSelected, style: .checkmarkOnly)
            }
        }
        .accessibilityIdentifier(accessibilityID)
    }
}
