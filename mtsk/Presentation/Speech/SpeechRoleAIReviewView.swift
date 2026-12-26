import SwiftUI

struct SpeechRoleAIReviewView: View {
    let review: SpeechRoleAIReview
    let loadSuggestions: () async throws -> [Int: [SpeechRoleAIAnalyzer.Candidate]]
    let onApply: ([Int: SpeechRoleAIReview.Selection], [Int: [SpeechRoleAIAnalyzer.Candidate]]) throws -> Void

    @State private var suggestions: [Int: [SpeechRoleAIAnalyzer.Candidate]]?
    @State private var selections: [Int: SpeechRoleAIReview.Selection] = [:]
    @State private var analysisTask: Task<Void, Never>?
    @State private var analysisID: UUID?
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatibleNavigationRoot {
            Form {
                if review.dialogues.isEmpty {
                    Text("本章没有待确认的对白")
                        .foregroundStyle(.secondary)
                } else {
                    analysisSection
                    Section {
                        ForEach(review.dialogues, id: \.id) { dialogue in
                            dialogueRow(dialogue)
                        }
                    }
                }
            }
            .appSettingsSurface()
            .navigationTitle("待确认对白")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认应用") { apply() }
                        .disabled(selections.isEmpty)
                        .accessibilityIdentifier("speech.roles.ai.apply")
                }
            }
            .onDisappear { cancelAnalysis() }
        }
    }

    private var analysisSection: some View {
        Section {
            if analysisID != nil {
                HStack {
                    ProgressView()
                    Text("正在分析本章…")
                    Spacer()
                    Button("取消分析") { cancelAnalysis() }
                }
            } else if suggestions == nil {
                Button("获取 AI 建议") { requestSuggestions() }
                    .accessibilityIdentifier("speech.roles.ai.suggest")
            }
            NavigationLink("角色分析设置") { SpeechRoleAISettingsView() }
                .accessibilityIdentifier("speech.roles.ai.review.settings")
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
        } footer: {
            Text("请选择要应用的对白，确认后才会保存。")
        }
    }

    private struct Option: Identifiable {
        let choice: SpeechRoleAIReview.Selection
        let role: SpeechRole?
        let name: String
        var id: SpeechRoleAIReview.Selection { choice }
    }

    private func options(for dialogueID: Int) -> [Option] {
        var displayedRoles: Set<UUID> = []
        return (suggestions?[dialogueID] ?? []).compactMap { candidate in
            let role = review.role(named: candidate.speaker)
            if let role, !displayedRoles.insert(role.id).inserted { return nil }
            let choice = role.map { SpeechRoleAIReview.Selection.role($0.id) } ?? .suggestedName(candidate.speaker)
            let speaker = role?.name ?? candidate.speaker
            let voice = role?.officialVoiceConfirmed == true ? role?.officialVoice
                : (role?.acceptsOfficialVoiceSuggestion == false ? nil : candidate.voice)
            let name = voice.map { "\(speaker) · \($0)" } ?? speaker
            return Option(choice: choice, role: role, name: name)
        }
    }

    private func dialogueRow(_ dialogue: SpeechDialogue) -> some View {
        let candidates = options(for: dialogue.id)
        let candidateRoleIDs = Set(candidates.compactMap { $0.role?.id })
        let selection = Binding<SpeechRoleAIReview.Selection>(
            get: { selections[dialogue.id] ?? .skip },
            set: { selections[dialogue.id] = $0 == .skip ? nil : $0 }
        )
        return VStack(alignment: .leading, spacing: 8) {
            Text(dialogue.text)
                .accessibilityIdentifier("speech.roles.ai.dialogue.\(dialogue.id)")
            if !candidates.isEmpty {
                Text("AI 候选：\(candidates.map(\.name).joined(separator: "、"))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("说话人", selection: selection) {
                Text("暂不处理").tag(SpeechRoleAIReview.Selection.skip)
                if !candidates.isEmpty {
                    Section("AI 候选角色") {
                        ForEach(candidates) { candidate in
                            if candidate.role == nil {
                                Text("新角色：\(candidate.name)").tag(candidate.choice)
                            } else {
                                Text(candidate.name).tag(candidate.choice)
                            }
                        }
                    }
                }
                Text("旁白").tag(SpeechRoleAIReview.Selection.narrator)
                ForEach(review.roles.filter { !candidateRoleIDs.contains($0.id) }) { role in
                    Text(role.name).tag(SpeechRoleAIReview.Selection.role(role.id))
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("speech.roles.ai.speaker.\(dialogue.id)")
        }
    }

    private func requestSuggestions() {
        let id = UUID()
        analysisID = id
        errorMessage = nil
        analysisTask = Task { @MainActor in
            defer { if analysisID == id { analysisID = nil; analysisTask = nil } }
            do {
                let result = try await loadSuggestions()
                try Task.checkCancellation()
                guard analysisID == id else { return }
                suggestions = result
            } catch {
                guard !Task.isCancelled, analysisID == id else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func cancelAnalysis() {
        analysisTask?.cancel()
        analysisTask = nil
        analysisID = nil
    }

    private func apply() {
        do {
            try onApply(selections, suggestions ?? [:])
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
