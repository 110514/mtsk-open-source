import SwiftUI
import UIKit
import NaturalLanguage

/// Coordinates are captured from the actual canvas, never found by searching selected text.
public struct ReaderRoleSelection: Equatable {
    public let chapterID: String
    public let sourceID: String
    public let chapterIndex: Int
    public let range: NSRange
    public let text: String
    public var touchUTF16Offset: Int? = nil

    private var anchor: Int? {
        touchUTF16Offset.flatMap { NSLocationInRange($0, range) ? $0 : nil }
    }

    func suggestedName(knownNames: [String]) -> String {
        guard let anchor else { return SpeechRoleConfiguration.isExplicitSpeakerName(text) ? text : "" }
        let selected = text as NSString
        let offset = anchor - range.location
        guard offset < selected.length else { return "" }
        for name in knownNames.sorted(by: { $0.utf16.count > $1.utf16.count }) where !name.isEmpty {
            let length = name.utf16.count
            let start = max(0, offset + 1 - length)
            let end = min(selected.length, offset + length)
            let match = selected.range(of: name, options: .literal, range: NSRange(location: start, length: end - start))
            if match.location != NSNotFound && NSLocationInRange(offset, match) { return name }
        }
        let words = NLTokenizer(unit: .word)
        words.string = text
        let glyph = selected.rangeOfComposedCharacterSequence(at: offset)
        let token = words.tokenRange(at: String.Index(utf16Offset: glyph.location, in: text))
        guard NSLocationInRange(offset, NSRange(token, in: text)) else { return "" }
        let word = String(text[token])
        return SpeechRoleConfiguration.isExplicitSpeakerName(word) && word.rangeOfCharacter(from: .letters) != nil ? word : ""
    }

    func sentence(in chapter: String) -> NSRange? {
        let body = chapter as NSString
        guard range.location >= 0, range.length > 0, range.location <= body.length,
              range.length <= body.length - range.location, body.substring(with: range) == text else { return nil }
        let position = anchor ?? range.location
        let paragraph = body.paragraphRange(for: NSRange(location: position, length: 0))
        let content = body.substring(with: paragraph)
        let local = position - paragraph.location
        let quotes = SpeechRoleAnalyzer.dialogues(in: content)
        let region: NSRange
        if let quote = quotes.first(where: { NSLocationInRange(local, $0.range) }) {
            region = quote.range
        } else {
            let start = quotes.last(where: { NSMaxRange($0.range) <= local }).map { NSMaxRange($0.range) } ?? 0
            let end = quotes.first(where: { $0.range.location > local })?.range.location ?? (content as NSString).length
            region = NSRange(location: start, length: end - start)
        }
        return SpeechCueBuilder.makeCues(segmentText: (content as NSString).substring(with: region), baseUTF16Location: paragraph.location + region.location,
            segmentID: "selection", chapterID: chapterID).first { NSLocationInRange(position, $0.sourceUTF16Range) }?.sourceUTF16Range
    }
}

struct SpeechRoleSettingsView: View {
    private struct VoiceEdit: Identifiable {
        let role: SpeechRole
        var isNew = false
        var id: UUID { role.id }
    }

    private struct RoleMerge {
        let source: SpeechRole
        let target: SpeechRole
    }

    let bookID: String
    let chapterText: String
    let selection: ReaderRoleSelection
    var onRead: ((ReaderRoleSelection) -> Void)?
    @State private var configuration: SpeechRoleConfiguration
    @State private var selectedRange: NSRange
    @State private var editor: VoiceEdit?
    @State private var aliasEditor: SpeechRole?
    @State private var mergeRequest: RoleMerge?
    @State private var aiReview: SpeechRoleAIReview?
    @State private var error: String?
    @State private var notice: String?
    @State private var refiningSelection = false
    @State private var allowsMultiple = PremiumGate.current?.allows(.multiRoleListening) ?? true
    @State private var paywallFeature: PremiumFeature?

    @Environment(\.dismiss) private var dismiss

    init(bookID: String, chapterText: String, selection: ReaderRoleSelection, onRead: ((ReaderRoleSelection) -> Void)? = nil) {
        self.onRead = onRead
        self.bookID = bookID
        self.chapterText = chapterText
        self.selection = selection
        _configuration = State(initialValue: SpeechRoleStore.shared.configuration(for: bookID))
        _selectedRange = State(initialValue: selection.range)
    }

    private var sourceID: String { SpeechRoleConfiguration.sourceID(selection.sourceID, bookID: bookID) }
    private var reviewChapter: SpeechRoleAIReview.Chapter {
        .init(bookID: bookID, sourceID: sourceID, chapterID: selection.chapterID)
    }

    var body: some View {
        Group {
            if allowsMultiple {
                roleSettings
            } else {
                lockedRoleSettings
            }
        }
        .onReceive(PremiumGate.observedAccess(for: .multiRoleListening)) { allowsMultiple = $0 }
        .onChangeCompat(of: allowsMultiple) { allowed in
            if !allowed {
                editor = nil
                aliasEditor = nil
                mergeRequest = nil
                aiReview = nil
            }
        }
        .premiumPaywallSheet(feature: $paywallFeature)
        .sheet(isPresented: $refiningSelection) {
            CompatibleNavigationRoot {
                RoleTextRangePicker(text: chapterText, range: $selectedRange)
                    .navigationTitle("长按并拖动选区")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) {
                        Button("使用选区") { refiningSelection = false }.disabled(selectedRange.length == 0)
                    } }
            }
        }
    }

    private var lockedRoleSettings: some View {
        CompatibleNavigationRoot {
            Form {
                Section("选中文字") {
                    Text((chapterText as NSString).substring(with: selectedRange)).lineLimit(5)
                    selectionPlaybackActions
                }
                Section {
                    Button {
                        Task {
                            do { try await PremiumGate.current?.requireResolved(.multiRoleListening) }
                            catch is CancellationError {}
                            catch let required as PremiumRequiredError { paywallFeature = required.feature }
                            catch { self.error = error.localizedDescription }
                        }
                    } label: {
                        HStack {
                            Text("多人朗读")
                            Spacer()
                            PremiumFeatureBadge()
                        }
                    }
                    .accessibilityIdentifier("speech.roles.pro")
                    if let error { Text(error).foregroundStyle(.secondary) }
                }
            }
            .appSettingsSurface()
            .navigationTitle("角色朗读")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }

    @ViewBuilder private var selectionPlaybackActions: some View {
        if let onRead {
            Button {
                onRead(ReaderRoleSelection(chapterID: selection.chapterID, sourceID: selection.sourceID,
                    chapterIndex: selection.chapterIndex, range: selectedRange,
                    text: (chapterText as NSString).substring(with: selectedRange)))
            } label: { Label("从选区开始听", systemImage: "headphones") }
            .accessibilityIdentifier("speech.roles.read")
        }
        Button("调整选区（可跨页选择）") { refiningSelection = true }
            .accessibilityIdentifier("speech.roles.refine")
    }

    private var roleSettings: some View {
        CompatibleNavigationRoot {
            Form {
                Section("选中文字") {
                    Text((chapterText as NSString).substring(with: selectedRange)).lineLimit(5)
                    let proposedName = currentSelection.suggestedName(knownNames: configuration.knownSpeakerNames)
                    Button("添加到本书角色") {
                        editor = VoiceEdit(role: SpeechRole(name: proposedName,
                            profileID: configuration.castProfileID ?? TTSProviderProfile.defaultSystem.id), isNew: true)
                    }.accessibilityIdentifier("speech.selection.add")
                    if !configuration.roles.isEmpty, !proposedName.isEmpty {
                        Menu {
                            ForEach(configuration.roles) { role in
                                Button(role.name) {
                                    do {
                                        var latest = SpeechRoleStore.shared.configuration(for: bookID)
                                        guard let current = latest.roles.first(where: { $0.id == role.id }) else {
                                            throw SpeechRoleIdentityError.roleUnavailable
                                        }
                                        try latest.setAliases((current.aliases ?? []) + [proposedName], for: role.id)
                                        try saveRoleChanges(latest)
                                    } catch { self.error = error.localizedDescription }
                                }
                            }
                        } label: {
                            Text("添加为已有角色的别名").frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.accessibilityIdentifier("speech.selection.alias")
                    }
                    if let sentence = currentSelection.sentence(in: chapterText) {
                        NavigationLink("改这句的说话人") {
                            ReaderSentenceSpeakerPicker(text: (chapterText as NSString).substring(with: sentence),
                                                       roles: configuration.roles) { speaker in
                                correct(sentence, speaker: speaker)
                            }
                        }.accessibilityIdentifier("speech.selection.speaker")
                        Button("将这句设为旁白") { correct(sentence, speaker: nil) }
                            .accessibilityIdentifier("speech.selection.narrator")
                    }
                    selectionPlaybackActions
                }
                Section {
                    Toggle("自动识别并分配角色", isOn: Binding(get: { configuration.isAutomaticEnabled }, set: { enabled in
                        configuration = SpeechRoleStore.shared.configuration(for: bookID)
                        configuration.automaticEnabled = enabled
                        if enabled {
                            let narrator = configuration.narrator
                            configuration.analyzeLocally(text: chapterText, sourceID: sourceID,
                                chapterID: selection.chapterID, voices: castingVoices(for: narrator))
                        }
                        save()
                    }))
                    .accessibilityIdentifier("speech.roles.automatic")
                    Button("待确认对白") { openAIReview() }
                        .accessibilityIdentifier("speech.roles.ai.review")
                    NavigationLink("角色分析设置") { SpeechRoleAISettingsView() }
                } header: { Text("自动分配") } footer: {
                    Text("默认离线识别说话人，无法确定的对白由旁白朗读。授权后可以获取 AI 建议。手动标注始终优先。")
                }
                Section {
                    Button("设为旁白 / 清除选区角色") { assign(nil) }
                        .accessibilityIdentifier("speech.roles.assign.narrator")
                    ForEach(configuration.roles) { role in
                        HStack {
                            Button { assign(role.id) } label: {
                                VStack(alignment: .leading) {
                                    Label(role.name, systemImage: "person.wave.2")
                                    if let traits = role.traits { Text(traits.label).font(.caption).foregroundStyle(.secondary) }
                                    if let aliases = role.aliases, !aliases.isEmpty {
                                        Text("别名：\(aliases.joined(separator: "、"))")
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                            }
                            .accessibilityIdentifier("speech.roles.assign.\(role.name)")
                            Spacer()
                            Button { editor = VoiceEdit(role: role) } label: { Image(systemName: "slider.horizontal.3") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("配置\(role.name)的声音")
                            roleMenu(for: role)
                        }
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { configuration.roles[$0].id }
                        configuration = SpeechRoleStore.shared.configuration(for: bookID)
                        for id in ids { configuration.removeRole(id) }
                        save()
                    }
                    Button {
                        editor = VoiceEdit(role: SpeechRole(name: "", profileID: TTSProviderProfile.defaultSystem.id), isNew: true)
                    } label: { Label("新增角色", systemImage: "person.badge.plus") }
                    .accessibilityIdentifier("speech.roles.add")
                } header: { Text("指定角色") } footer: {
                    Text("标注仅作用于本书。未识别或未标注文字使用旁白。手动设为旁白后不会被自动识别覆盖；删除角色后，其标注恢复旁白；正文或书源改变后，旧标注不会套用到新正文。")
                }
                Section("朗读配置") {
                    Button("配置旁白声音") { editor = VoiceEdit(role: configuration.narrator) }
                    NavigationLink("管理语音服务") { TTSConfigSettingsView() }
                    Text("保存后，正在播放的本书会从当前句按新配置继续；暂停状态保持暂停。回到阅读器点听书，即可按角色连续朗读。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
                Section("本章角色标注") {
                    let annotations = configuration.annotations.filter {
                        $0.chapterID == selection.chapterID && $0.sourceID == sourceID
                    }.sorted { $0.location < $1.location }
                    if annotations.isEmpty { Text("尚未标注").foregroundStyle(.secondary) }
                    ForEach(annotations) { annotation in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(configuration.roles.first { $0.id == annotation.roleID }?.name ?? "旁白").font(.headline)
                            Text(annotation.text).lineLimit(3)
                            Text(annotation.origin == .ai ? String(localized: "AI 识别") : annotation.origin == .local ? String(localized: "本地识别") : String(localized: "手动指定"))
                                .font(.caption).foregroundStyle(.secondary)
                            if annotation.chapterDigest != SpeechRoleConfiguration.chapterDigest(chapterText) {
                                Text("正文已变化，此标注已失效").font(.caption).foregroundStyle(.orange)
                            }
                            Button(annotation.roleID == configuration.narrator.id ? String(localized: "恢复本地自动识别") : String(localized: "设为旁白"), role: .destructive) {
                                configuration = SpeechRoleStore.shared.configuration(for: bookID)
                                if annotation.roleID == configuration.narrator.id {
                                    configuration.annotations.removeAll { $0.id == annotation.id }
                                    if configuration.isAutomaticEnabled {
                                        let dialogues = SpeechRoleAnalyzer.dialogues(in: chapterText, knownNames: configuration.knownSpeakerNames)
                                        configuration.applyAutomatic(dialogues, origin: .local,
                                            text: chapterText, sourceID: sourceID, chapterID: selection.chapterID,
                                            voices: castingVoices(for: configuration.narrator))
                                    }
                                } else if annotation.chapterDigest == SpeechRoleConfiguration.chapterDigest(chapterText) {
                                    configuration.assign(roleID: nil, sourceID: sourceID, chapterID: selection.chapterID,
                                        text: chapterText, range: annotation.range)
                                } else { configuration.annotations.removeAll { $0.id == annotation.id } }
                                save()
                            }
                        }
                    }
                }
            }
            .appSettingsSurface()
            .safeAreaInset(edge: .top, spacing: 0) {
                if let notice {
                    Text(notice).font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                        .background(Color(UIColor.secondarySystemBackground))
                        .accessibilityIdentifier("speech.roles.notice")
                }
            }
            .task {
                _ = await SystemSpeechVoiceCatalog.load()
                guard !Task.isCancelled, PremiumGate.current?.allows(.multiRoleListening) != false else { return }
                let profiles = TTSProfileStore.shared
                configuration = SpeechRoleStore.shared.prepare(bookID: bookID, text: chapterText,
                    sourceID: sourceID, chapterID: selection.chapterID, profiles: profiles.profiles, fallback: profiles.activeProfile)
            }
            .navigationTitle("角色朗读")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .sheet(item: $editor) { request in
                SpeechRoleEditor(role: request.role, isNarrator: request.role.id == configuration.narrator.id,
                    sample: currentSelection.sentence(in: chapterText).map { (chapterText as NSString).substring(with: $0) }) { updated in
                    try SpeechRoleStore.shared.saveRole(updated, replacing: request.isNew ? nil : request.role, for: bookID)
                    configuration = SpeechRoleStore.shared.configuration(for: bookID)
                }
            }
            .sheet(item: $aliasEditor) { role in
                SpeechRoleAliasEditor(role: role) { aliases in
                    var latest = SpeechRoleStore.shared.configuration(for: bookID)
                    guard let current = latest.roles.first(where: { $0.id == role.id }),
                          current.aliases == role.aliases else { throw SpeechRoleIdentityError.roleUnavailable }
                    try latest.setAliases(aliases, for: role.id)
                    try saveRoleChanges(latest)
                }
            }
            .sheet(item: $aiReview) { review in
                SpeechRoleAIReviewView(review: review, loadSuggestions: { try await suggestions(for: review) }) { selections, suggestions in
                    try apply(review, selections: selections, suggestions: suggestions)
                }
            }
            .alert("合并角色", isPresented: Binding(
                get: { mergeRequest != nil },
                set: { if !$0 { mergeRequest = nil } }
            ), presenting: mergeRequest) { request in
                Button("合并", role: .destructive) { merge(request) }
                Button("取消", role: .cancel) {}
            } message: { request in
                Text("将“\(request.source.name)”合并到“\(request.target.name)”。全书沿用目标角色的配音，原称呼和单句标注会保留。")
            }
        }
    }

    private func roleMenu(for role: SpeechRole) -> some View {
        Menu {
            Button("编辑别名") { aliasEditor = role }
            if configuration.roles.count > 1 {
                Menu("合并到其他角色") {
                    ForEach(configuration.roles.filter { $0.id != role.id }) { target in
                        Button(target.name) { mergeRequest = RoleMerge(source: role, target: target) }
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("管理\(role.name)")
        .accessibilityIdentifier("speech.roles.manage.\(role.name)")
    }

    private func merge(_ request: RoleMerge) {
        do {
            var latest = SpeechRoleStore.shared.configuration(for: bookID)
            try latest.mergeRole(request.source.id, into: request.target.id)
            try saveRoleChanges(latest)
            if let target = configuration.roles.first(where: { $0.id == request.target.id }) {
                notice = String(localized: "已合并到“\(target.name)”")
            }
        } catch {
            configuration = SpeechRoleStore.shared.configuration(for: bookID)
            self.error = error.localizedDescription
        }
    }

    private func saveRoleChanges(_ latest: SpeechRoleConfiguration) throws {
        try PremiumGate.current?.require(.multiRoleListening)
        var updated = latest
        updated.analyzeLocally(text: chapterText, sourceID: sourceID, chapterID: selection.chapterID,
            voices: castingVoices(for: latest.narrator))
        try SpeechRoleStore.shared.save(updated, for: bookID)
        configuration = SpeechRoleStore.shared.configuration(for: bookID)
        error = nil
    }

    private func castingVoices(for narrator: SpeechRole) -> [SpeechCastingVoice] {
        let profiles = TTSProfileStore.shared
        return SpeechCastingVoice.installed(narrator: narrator, profiles: profiles.profiles, fallback: profiles.activeProfile)
    }

    private func openAIReview() {
        let latest = SpeechRoleStore.shared.configuration(for: bookID)
        aiReview = SpeechRoleAIReview(chapter: reviewChapter, text: chapterText, configuration: latest)
    }

    private func suggestions(for review: SpeechRoleAIReview) async throws -> [Int: [SpeechRoleAIAnalyzer.Candidate]] {
        #if DEBUG
        if let fixture = try AppSkinLocalReadingFixture.aiReviewSuggestions(for: review) { return fixture }
        #endif
        let settings = SpeechRoleAISettings.load()
        guard settings.isConfigured else { throw SpeechRoleAIError.configuration }
        guard settings.isConsented else { throw SpeechRoleAIError.consentRequired }
        let key = settings.usesOfficialGateway ? "" : KeychainCredentialStore.shared.string(for: settings.credentialAccount) ?? ""
        let result = try await SpeechRoleAIAnalyzer.suggest(text: chapterText, dialogues: review.dialogues,
            settings: settings, apiKey: key, knownSpeakers: review.roles.flatMap(\.attributionNames))
        guard SpeechRoleAISettings.load() == settings else { throw SpeechRoleAIError.configuration }
        return result
    }

    private func apply(_ review: SpeechRoleAIReview, selections: [Int: SpeechRoleAIReview.Selection],
                       suggestions: [Int: [SpeechRoleAIAnalyzer.Candidate]]) throws {
        try PremiumGate.current?.require(.multiRoleListening)
        let store = SpeechRoleStore.shared
        var latest = store.configuration(for: bookID)
        let narrator = latest.narrator
        let result = review.apply(selections, suggestions: suggestions, chapter: reviewChapter, text: chapterText,
                                  to: &latest, voices: castingVoices(for: narrator))
        if result.count > 0 { try store.save(latest, for: bookID) }
        configuration = store.configuration(for: bookID)
        error = nil
        if result.count == 0 {
            notice = String(localized: "对白或角色已更新，请重新打开待确认对白。")
        } else if result.skipped > 0 {
            notice = String(localized: "已应用 \(result.count) 条对白，已跳过 \(result.skipped) 条更新项。")
        } else {
            notice = String(localized: "已应用 \(result.count) 条对白。")
        }
    }

    private var currentSelection: ReaderRoleSelection {
        ReaderRoleSelection(chapterID: selection.chapterID, sourceID: selection.sourceID, chapterIndex: selection.chapterIndex,
            range: selectedRange, text: (chapterText as NSString).substring(with: selectedRange),
            touchUTF16Offset: selectedRange == selection.range ? selection.touchUTF16Offset : nil)
    }

    private func correct(_ range: NSRange, speaker: UUID?) {
        do {
            try ReadAloudSessionStore.shared.assignBookSentence(speaker, bookID: bookID, sourceID: sourceID,
                chapterID: selection.chapterID, text: chapterText, range: range)
            configuration = SpeechRoleStore.shared.configuration(for: bookID)
            let role = configuration.roles.first { $0.id == speaker }?.name ?? String(localized: "旁白")
            notice = String(localized: "这句已设为“\(role)”")
        } catch { self.error = error.localizedDescription }
    }

    private func assign(_ id: UUID?) {
        configuration = SpeechRoleStore.shared.configuration(for: bookID)
        configuration.assign(roleID: id, sourceID: sourceID, chapterID: selection.chapterID,
            text: chapterText, range: selectedRange)
        save()
        let roleName = configuration.roles.first { $0.id == id }?.name ?? String(localized: "旁白")
        notice = String(localized: "已将选文设为“\(roleName)”")
    }

    private func save() {
        do {
            try PremiumGate.current?.require(.multiRoleListening)
            try SpeechRoleStore.shared.save(configuration, for: bookID)
            error = nil
        } catch { self.error = String(localized: "保存角色失败：\(error.localizedDescription)") }
    }
}

private struct ReaderSentenceSpeakerPicker: View {
    let text: String
    let roles: [SpeechRole]
    let onSelect: (UUID?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        List {
            Section("这句正文") { Text(text) }
            Section("说话人") {
                Button("设为旁白") { choose(nil) }
                ForEach(roles.filter { search.isEmpty || $0.attributionNames.contains { $0.localizedCaseInsensitiveContains(search) } }) { role in
                    Button(role.name) { choose(role.id) }
                        .accessibilityIdentifier("speech.selection.pick.\(role.name)")
                }
            }
        }
        .navigationTitle("改这句的说话人")
        .searchable(text: $search, prompt: "角色名或别名")
    }

    private func choose(_ id: UUID?) {
        onSelect(id)
        dismiss()
    }
}

private struct SpeechRoleAliasEditor: View {
    let roleName: String
    let onSave: ([String]) throws -> Void
    @State private var text: String
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    init(role: SpeechRole, onSave: @escaping ([String]) throws -> Void) {
        roleName = role.name
        self.onSave = onSave
        _text = State(initialValue: (role.aliases ?? []).joined(separator: "\n"))
    }

    var body: some View {
        CompatibleNavigationRoot {
            Form {
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 100)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("角色别名")
                        .accessibilityIdentifier("speech.roles.aliases")
                } header: {
                    Text(roleName)
                } footer: {
                    Text("每行一个别名，例如简称、昵称或称呼。")
                }
                if let errorMessage { Section { Text(errorMessage).foregroundStyle(.red) } }
            }
            .appSettingsSurface()
            .navigationTitle("编辑别名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do {
                            try onSave(text.components(separatedBy: .newlines))
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .accessibilityIdentifier("speech.roles.aliases.save")
                }
            }
        }
    }
}

struct SpeechRoleEditor: View {
    @State private var role: SpeechRole
    @State private var aliases: String
    @StateObject private var audition = SpeechVoiceAudition()
    let fallback: TTSProviderProfile?
    let sample: String
    let isNarrator: Bool
    let onSave: (SpeechRole) throws -> Void
    private let onInlineClose: (() -> Void)?
    @ObservedObject private var profiles = TTSProfileStore.shared
    @State private var consent: TTSProviderProfile?
    @State private var pendingConsentAction: (() -> Void)?
    @State private var consentApproved = false
    @State private var voices: [TTSVoice] = []
    @State private var voiceError: String?
    @Environment(\.dismiss) private var dismiss

    init(role: SpeechRole, isNarrator: Bool, fallback: TTSProviderProfile? = nil, sample: String? = nil,
         onInlineClose: (() -> Void)? = nil,
         onSave: @escaping (SpeechRole) throws -> Void) {
        _role = State(initialValue: role)
        _aliases = State(initialValue: (role.aliases ?? []).joined(separator: "，"))
        self.fallback = fallback
        self.sample = sample ?? String(localized: "好，且听我慢慢道来。")
        self.isNarrator = isNarrator
        self.onInlineClose = onInlineClose
        self.onSave = onSave
    }

    private var profile: TTSProviderProfile? {
        var edited = role
        edited.manuallyConfigured = true
        return edited.profile(in: profiles.profiles, fallback: fallback ?? profiles.activeProfile)
    }
    private var availableProfiles: [TTSProviderProfile] {
        let enabled = profiles.profiles.filter { $0.isEnabled && !$0.isOfficial }
        return enabled.contains { $0.id == TTSProviderProfile.defaultSystem.id } ? enabled : [.defaultSystem] + enabled
    }

    var body: some View {
        editorLayout
            .onChange(of: role.voice) { _ in audition.reset() }
            .onChange(of: role.profileID) { _ in
                role.voice = ""
                voices = []
                voiceError = nil
                audition.reset()
            }
            .onDisappear { audition.stop() }
            .sheet(item: $consent, onDismiss: {
                let action = pendingConsentAction
                pendingConsentAction = nil
                let approved = consentApproved
                consentApproved = false
                if approved { action?() }
            }) { profile in
                CloudTTSConsentView(profile: profile) { consentApproved = true }
            }
    }

    @ViewBuilder private var editorLayout: some View {
        if onInlineClose != nil {
            VStack(alignment: .leading, spacing: AppSpacing.small) {
                roleFields
                Divider()
                voiceFields
                HStack(spacing: AppSpacing.compact) {
                    Spacer()
                    Button("取消", action: close)
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("speech.roles.cancel")
                    saveButton
                        .buttonStyle(.borderedProminent)
                }
            }
            .appFont(size: 15)
            .pickerStyle(.menu)
            .textFieldStyle(.roundedBorder)
            .tint(XiangseStyle.readerAccent)
            .padding(AppSpacing.standard)
            .background(InkPaper.groupedCanvas)
        } else {
            CompatibleNavigationRoot {
                Form {
                    Section("角色") { roleFields }
                    Section { voiceFields } header: { Text("朗读声音") }
                }
                .appSettingsSurface()
                .navigationTitle(isNarrator ? String(localized: "旁白声音") : String(localized: "角色声音"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消", action: close) }
                    ToolbarItem(placement: .confirmationAction) { saveButton }
                }
            }
        }
    }

    @ViewBuilder private var roleFields: some View {
        if !isNarrator || onInlineClose == nil {
            TextField("角色名称", text: $role.name).disabled(isNarrator)
                .accessibilityIdentifier("speech.roles.name")
        }
        if !isNarrator {
            TextField("别名（用逗号分隔）", text: $aliases).accessibilityIdentifier("speech.roles.aliases.input")
        }
        if role.traits != nil {
            editorPickerRow("性别") {
                Picker("性别", selection: Binding(get: { role.traits?.gender ?? .unknown }, set: { role.traits?.gender = $0 })) {
                    ForEach(SpeechRoleGender.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            editorPickerRow("年龄") {
                Picker("年龄", selection: Binding(get: { role.traits?.age ?? .unknown }, set: { role.traits?.age = $0 })) {
                    ForEach(SpeechRoleAge.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            Toggle("按年龄调整系统音调（近似）", isOn: Binding(get: { role.usesAgeAdjustment ?? false }, set: { role.usesAgeAdjustment = $0 }))
        }
        editorPickerRow("语音服务") {
            Picker("语音服务", selection: $role.profileID) {
                Text("跟随当前听书服务").tag(nil as UUID?)
                ForEach(availableProfiles) { profile in
                    Text(profile.name).tag(Optional(profile.id))
                }
                if let id = role.profileID, !availableProfiles.contains(where: { $0.id == id }) {
                    Text("原配置已删除或停用").tag(Optional(id))
                }
            }
            .accessibilityIdentifier("speech.roles.provider")
        }
    }

    @ViewBuilder private var voiceFields: some View {
        if let profile {
            if profile.isOfficial {
                editorPickerRow("音色") {
                    OfficialSpeechVoicePicker(selection: $role.voice)
                }
            } else if profile.kind == .system {
                editorPickerRow("音色") {
                    SystemSpeechVoicePicker(identifier: $role.voice, defaultIdentifier: "", defaultTitle: String(localized: "使用服务默认声音"))
                }
            } else {
                TextField("音色 ID（留空使用服务默认音色）", text: $role.voice)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("speech.roles.voice")
                if !voices.isEmpty {
                    editorPickerRow("可用音色") {
                        Picker("可用音色", selection: $role.voice) {
                            Text("服务默认").tag("")
                            if !role.voice.isEmpty, !voices.contains(where: { $0.id == role.voice }) {
                                Text(role.voice).tag(role.voice)
                            }
                            ForEach(voices) { voice in Text(voice.name).tag(voice.id) }
                        }
                    }
                }
                Button("加载可用音色") {
                    if CloudTTSConsentStore.shared.isGranted(for: profile) { loadVoices(profile) }
                    else {
                        pendingConsentAction = { loadVoices(profile) }
                        consent = profile
                    }
                }
            }
            Text("语速及其他参数沿用所选服务的配置。音色可以按角色分别选择。")
                .font(.footnote).foregroundStyle(.secondary)
            Button(audition.active ? "停止试听" : "试听声音") {
                if audition.active { audition.stop() }
                else if CloudTTSConsentStore.shared.isGranted(for: profile) { audition.start(profile: profile, text: sample) }
                else {
                    pendingConsentAction = { audition.start(profile: profile, text: sample) }
                    consent = profile
                }
            }.accessibilityIdentifier("speech.roles.preview")
            if audition.finished { Text("试听完成").font(.caption).foregroundStyle(.secondary) }
            if let error = audition.error { Text(error).foregroundStyle(.secondary) }
        } else { Text("请选择可用的语音服务").foregroundStyle(.red) }
        if let voiceError { Text(voiceError).foregroundStyle(.secondary) }
    }

    @ViewBuilder private func editorPickerRow<Control: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder control: () -> Control
    ) -> some View {
        if onInlineClose != nil {
            HStack(spacing: AppSpacing.compact) {
                Text(title)
                    .foregroundStyle(InkPaper.primaryText)
                    .accessibilityHidden(true)
                Spacer(minLength: AppSpacing.small)
                VStack(alignment: .trailing, spacing: AppSpacing.xSmall, content: control)
                    .labelsHidden()
                    .tint(InkPaper.secondaryText)
            }
            .frame(minHeight: AppControlMetrics.minimumTouchTarget)
        } else {
            control()
        }
    }

    private var saveButton: some View {
        Button("保存") {
            guard let profile else { return }
            if CloudTTSConsentStore.shared.isGranted(for: profile) {
                commitSave()
            } else {
                pendingConsentAction = { commitSave() }
                consent = profile
            }
        }
        .disabled(role.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || profile == nil)
        .accessibilityIdentifier("speech.roles.save")
    }

    private func close() {
        if let onInlineClose { onInlineClose() } else { dismiss() }
    }

    private func commitSave() {
        role.name = role.name.trimmingCharacters(in: .whitespacesAndNewlines)
        role.voice = role.voice.trimmingCharacters(in: .whitespacesAndNewlines)
        role.manuallyConfigured = true
        role.aliases = aliases.components(separatedBy: CharacterSet(charactersIn: ",，、\n")).map(SpeechRoleConfiguration.speakerNameKey).filter { !$0.isEmpty }
        do {
            try onSave(role)
            close()
        } catch {
            voiceError = error.localizedDescription
        }
    }

    private func loadVoices(_ profile: TTSProviderProfile) {
        Task { @MainActor in
            do {
                let loaded = try await TTSProviderFactory.makeProvider(for: profile).voices()
                guard self.profile?.id == profile.id else { return }
                voices = loaded
                voiceError = loaded.isEmpty ? String(localized: "服务未提供音色列表，请手动填写音色 ID。") : nil
            } catch {
                guard self.profile?.id == profile.id else { return }
                voiceError = error.localizedDescription
            }
        }
    }
}

private struct RoleTextRangePicker: UIViewRepresentable {
    let text: String
    @Binding var range: NSRange
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.text = text
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.isEditable = false
        view.isSelectable = true
        view.selectedRange = range
        view.delegate = context.coordinator
        view.accessibilityIdentifier = "speech.roles.textSelection"
        DispatchQueue.main.async { view.becomeFirstResponder(); view.scrollRangeToVisible(range) }
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) { context.coordinator.parent = self }
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: RoleTextRangePicker
        init(_ parent: RoleTextRangePicker) { self.parent = parent }
        func textViewDidChangeSelection(_ textView: UITextView) {
            if textView.selectedRange.length > 0 { parent.range = textView.selectedRange }
        }
    }
}
