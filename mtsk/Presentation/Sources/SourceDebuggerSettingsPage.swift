//
//  SourceDebuggerSettingsPage.swift
//  mtsk
//
//  Split from MeTabView.swift：书源调试器归位 Sources 目录，
//  改为注入共享 SourceLibraryViewModel，检测进度与导入状态跨入口一致。
//

import SwiftUI
import Foundation
import UIKit

struct SourceDebuggerSettingsPage: View {
    let sourceAlias: String?
    /// 注入的共享书源状态：与站点管理页同一实例，检测进度和导入结果跨入口一致。
    @ObservedObject private var sourceViewModel: SourceLibraryViewModel
    @StateObject private var debugServer: LegadoSourceDebugServer
    @State private var wsServerEnabled = false
    @State private var replayTargetSource: SourceSummary?
    @State private var ruleTargetSource: StoredSource?
    @State private var keywordDraft = ""
    @State private var searchText = ""
    @State private var ruleBreakpointText = ""
    @State private var pauseEveryRule = false
    @State private var selectedRuleTraceEventID: SourceRuleDebugTraceEvent.ID?
    @State private var ruleOutputOverrideText = ""
    @State private var ruleVariableOverrideText = ""

    init(container: DependencyContainer, library: SourceLibraryViewModel, sourceAlias: String? = nil) {
        self.sourceAlias = sourceAlias
        _sourceViewModel = ObservedObject(wrappedValue: library)
        _debugServer = StateObject(wrappedValue: container.legadoSourceDebugServer)
    }

    var body: some View {
        List {
            Section("WebSocket 调试服务") {
                Toggle("启用调试服务", isOn: $wsServerEnabled)
                    .onChangeCompat(of: wsServerEnabled) { enabled in
                        if enabled {
                            debugServer.start()
                        } else {
                            debugServer.stop()
                        }
                    }
                if debugServer.isRunning {
                    Label(debugServer.endpointDescription, systemImage: "network")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("支持 legado Web 前端 /bookSourceDebug 协议：发送 {\"tag\":\"书源URL\",\"key\":\"调试关键词或URL\"}")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                if let error = debugServer.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("调试参数") {
                TextField("搜索关键词", text: $keywordDraft)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                if sourceAlias == nil {
                    TextField("筛选书源", text: $searchText)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                }
                TextField("运行断点 action / rule / output", text: $ruleBreakpointText)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                Toggle("每条规则都暂停", isOn: $pauseEveryRule)
            }

            if let error = sourceViewModel.errorMessage ?? sourceViewModel.replayErrorMessage {
                Section("提示") {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section("书源") {
                if sourceViewModel.sources.isEmpty && !sourceViewModel.isLoaded {
                    ProgressView("正在读取书源…")
                } else if filteredSources.isEmpty {
                    Text("没有匹配的书源")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredSources) { source in
                        VStack(alignment: .leading, spacing: AppSpacing.small) {
                            VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                                Text(source.name)
                                    .foregroundStyle(.primary)
                                Text(source.alias)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Text(source.sourceURL)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                            HStack(spacing: 10) {
                                Button {
                                    replayTargetSource = source
                                } label: {
                                    Label("四步回放", systemImage: "play.rectangle")
                                }
                                .buttonStyle(.borderless)

                                Button {
                                    Task { ruleTargetSource = await sourceViewModel.loadSource(source) }
                                } label: {
                                    Label("规则清单", systemImage: "curlybraces")
                                }
                                .buttonStyle(.borderless)

                                Button {
                                    Task {
                                        await sourceViewModel.runRuleTrace(
                                            sourceAlias: source.alias,
                                            keyword: keywordDraft,
                                            breakpointText: ruleBreakpointText,
                                            pauseEveryRule: pauseEveryRule
                                        )
                                        selectedRuleTraceEventID = sourceViewModel.ruleTraceEvents.first?.id
                                    }
                                } label: {
                                    Label("逐条规则", systemImage: "list.bullet.rectangle")
                                }
                                .buttonStyle(.borderless)
                                .disabled(sourceViewModel.isTracingRules)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
            }

            if sourceViewModel.isTracingRules {
                Section("逐条规则调试") {
                    HStack(spacing: AppSpacing.small) {
                        ProgressView()
                        Text(sourceViewModel.pausedRuleTraceEvent == nil ? String(localized: "正在执行规则并采集输入输出…") : String(localized: "已在断点暂停"))
                    }
                    if let paused = sourceViewModel.pausedRuleTraceEvent {
                        SourceRuleTraceEventRow(event: paused, initiallyExpanded: true)
                        TextEditor(text: $ruleOutputOverrideText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 80)
                            .overlay(alignment: .topLeading) {
                                if ruleOutputOverrideText.isEmpty {
                                    Text("覆盖输出，每行一个结果；留空则使用原输出")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, AppSpacing.small)
                                        .allowsHitTesting(false)
                                }
                            }
                        TextEditor(text: $ruleVariableOverrideText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 64)
                            .overlay(alignment: .topLeading) {
                                if ruleVariableOverrideText.isEmpty {
                                    Text("@put/@get 变量覆盖：每行 key=value")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, AppSpacing.small)
                                        .allowsHitTesting(false)
                                }
                            }
                        HStack {
                            Button {
                                sourceViewModel.resumeRuleTrace()
                                clearRuleTraceOverrides()
                            } label: {
                                Label("继续", systemImage: "play.fill")
                            }
                            Button {
                                sourceViewModel.resumeRuleTrace(
                                    outputOverrideText: ruleOutputOverrideText,
                                    variableOverrideText: ruleVariableOverrideText
                                )
                                clearRuleTraceOverrides()
                            } label: {
                                Label("覆盖并继续", systemImage: "wand.and.stars")
                            }
                            .disabled(
                                ruleOutputOverrideText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    && ruleVariableOverrideText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )
                            Spacer()
                            Button(role: .destructive) {
                                sourceViewModel.stopRuleTrace()
                                clearRuleTraceOverrides()
                            } label: {
                                Label("不再暂停", systemImage: "stop.fill")
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                }
            } else if !sourceViewModel.ruleTraceEvents.isEmpty {
                Section("逐条规则调试") {
                    if let report = sourceViewModel.ruleTraceReport {
                        Text("流程结果：\(report.overallOutcome.rawValue)，共 \(sourceViewModel.ruleTraceEvents.count) 条规则事件")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Text("回放过滤会复用上方断点关键词。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SourceRuleStepDebugger(
                        events: filteredRuleTraceEvents,
                        selectedID: $selectedRuleTraceEventID
                    )
                    ForEach(filteredRuleTraceEvents) { event in
                        SourceRuleTraceEventRow(event: event)
                    }
                }
            }
        }
        .appSettingsSurface()
        .navigationTitle("书源调试器")
        .task {
            await sourceViewModel.loadSources()
        }
        .sheet(item: $replayTargetSource) { source in
            SourceReplayWorkflowView(
                source: source,
                viewModel: sourceViewModel,
                keywordDraft: $keywordDraft
            )
        }
        .sheet(item: $ruleTargetSource) { source in
            SourceRuleInspectorView(source: source)
        }
        .onChangeCompat(of: sourceViewModel.ruleTraceEvents.map(\.id)) { ids in
            if selectedRuleTraceEventID == nil || !ids.contains(selectedRuleTraceEventID!) {
                selectedRuleTraceEventID = ids.first
            }
        }
        .onChangeCompat(of: sourceViewModel.pausedRuleTraceEvent?.id) { _ in
            clearRuleTraceOverrides()
        }
        .pageLifecycleLog("SourceDebuggerSettingsPage") {
            "sources=\(sourceViewModel.sources.count) filter=\(searchText.count)"
        }
    }

    private var filteredSources: [SourceSummary] {
        if let sourceAlias { return sourceViewModel.sources.filter { $0.alias == sourceAlias } }
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return sourceViewModel.sources }
        return sourceViewModel.sources.filter { source in
            source.alias.localizedCaseInsensitiveContains(trimmed)
                || source.name.localizedCaseInsensitiveContains(trimmed)
                || source.sourceURL.localizedCaseInsensitiveContains(trimmed)
        }
    }

    private var filteredRuleTraceEvents: [SourceRuleDebugTraceEvent] {
        let trimmed = ruleBreakpointText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return sourceViewModel.ruleTraceEvents }
        return sourceViewModel.ruleTraceEvents.filter { event in
            event.actionID.localizedCaseInsensitiveContains(trimmed)
                || event.ruleKind.localizedCaseInsensitiveContains(trimmed)
                || event.rule.localizedCaseInsensitiveContains(trimmed)
                || event.inputPreview.localizedCaseInsensitiveContains(trimmed)
                || event.outputPreview.localizedCaseInsensitiveContains(trimmed)
        }
    }

    private func clearRuleTraceOverrides() {
        ruleOutputOverrideText = ""
        ruleVariableOverrideText = ""
    }
}

private struct SourceRuleStepDebugger: View {
    let events: [SourceRuleDebugTraceEvent]
    @Binding var selectedID: SourceRuleDebugTraceEvent.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    moveSelection(by: -1)
                } label: {
                    Label("上一步", systemImage: "chevron.left")
                }
                .disabled(selectedIndex <= 0)

                Spacer()

                Text(stepLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    moveSelection(by: 1)
                } label: {
                    Label("下一步", systemImage: "chevron.right")
                }
                .disabled(selectedIndex < 0 || selectedIndex >= events.count - 1)
            }
            .buttonStyle(.borderless)

            if let event = selectedEvent {
                SourceRuleTraceEventRow(event: event, initiallyExpanded: true)
            } else {
                Text("没有命中断点过滤条件。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, AppSpacing.xSmall)
        .onAppear {
            if selectedID == nil {
                selectedID = events.first?.id
            }
        }
        .onChangeCompat(of: events.map(\.id)) { ids in
            guard !ids.isEmpty else {
                selectedID = nil
                return
            }
            if let selectedID, ids.contains(selectedID) {
                return
            }
            self.selectedID = ids.first
        }
    }

    private var selectedEvent: SourceRuleDebugTraceEvent? {
        guard let selectedID else { return events.first }
        return events.first { $0.id == selectedID } ?? events.first
    }

    private var selectedIndex: Int {
        guard let selectedEvent else { return -1 }
        return events.firstIndex { $0.id == selectedEvent.id } ?? -1
    }

    private var stepLabel: String {
        guard selectedIndex >= 0 else { return "0 / \(events.count)" }
        return "\(selectedIndex + 1) / \(events.count)"
    }

    private func moveSelection(by delta: Int) {
        let nextIndex = selectedIndex + delta
        guard events.indices.contains(nextIndex) else { return }
        selectedID = events[nextIndex].id
    }
}

private struct SourceRuleTraceEventRow: View {
    let event: SourceRuleDebugTraceEvent
    @State private var expanded = false

    init(event: SourceRuleDebugTraceEvent, initiallyExpanded: Bool = false) {
        self.event = event
        _expanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.small) {
            Button {
                expanded.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: AppSpacing.small) {
                    Text(event.actionID.isEmpty ? "rule" : event.actionID)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(event.ruleKind)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                    Spacer()
                    Text("\(event.outputCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text(event.rule)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(expanded ? nil : 2)
                .textSelection(.enabled)

            if expanded {
                traceBlock(String(localized: "输入"), text: event.inputPreview)
                traceBlock(String(localized: "输出"), text: event.outputPreview.isEmpty ? String(localized: "空") : event.outputPreview)
                Text("耗时 \(event.elapsedMs)ms")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, AppSpacing.xSmall)
    }

    private func traceBlock(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(.caption2, design: .monospaced))
                .textSelection(.enabled)
                .padding(AppSpacing.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: AppRadius.small))
        }
    }
}

private struct SourceRuleInspectorView: View {
    let source: StoredSource
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatibleNavigationRoot {
            List {
                Section("书源") {
                    ruleRow("sourceName", value: source.source.sourceName)
                    ruleRow("sourceUrl", value: source.source.sourceUrl)
                    ruleRow("alias", value: source.alias)
                }

                if let legado = source.source.legadoSource {
                    Section("Legado 入口") {
                        ruleRow("searchUrl", value: legado.searchUrl)
                        ruleRow("exploreUrl", value: legado.exploreUrl)
                        ruleRow("bookSourceGroup", value: legado.bookSourceGroup)
                    }
                    ruleSection("ruleSearch", value: legado.ruleSearch)
                    ruleSection("ruleBookInfo", value: legado.ruleBookInfo)
                    ruleSection("ruleToc", value: legado.ruleToc)
                    ruleSection("ruleContent", value: legado.ruleContent)
                    ruleSection("ruleExplore", value: legado.ruleExplore)
                } else {
                    ruleSection("searchBook", value: source.source.searchBook)
                    ruleSection("bookDetail", value: source.source.bookDetail)
                    ruleSection("chapterList", value: source.source.chapterList)
                    ruleSection("chapterContent", value: source.source.chapterContent)
                    if let bookWorld = source.source.bookWorld, !bookWorld.isEmpty {
                        ForEach(bookWorld.keys.sorted(), id: \.self) { key in
                            if let action = bookWorld[key] {
                                ruleSection("bookWorld.\(key)", value: action)
                            }
                        }
                    }
                }
            }
            .appSettingsSurface()
            .navigationTitle("规则清单")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func ruleSection<T: Encodable>(_ title: String, value: T?) -> some View {
        if let value {
            let fields = encodedFields(value)
            Section(title) {
                if fields.isEmpty {
                    Text("无可显示字段")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(fields) { field in
                        ruleRow(field.key, value: field.value)
                    }
                }
            }
        }
    }

    private func ruleRow(_ title: String, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(nonEmpty(value) ?? String(localized: "空"))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle((nonEmpty(value) == nil) ? .secondary : .primary)
        }
        .padding(.vertical, 2)
        .contextMenu {
            if let value, !value.isEmpty {
                Button {
                    UIPasteboard.general.string = value
                } label: {
                    Label("复制规则", systemImage: "doc.on.doc")
                }
            }
        }
    }

    private func encodedFields<T: Encodable>(_ value: T) -> [SourceRuleField] {
        guard let data = try? JSONEncoder().encode(value),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        return object.compactMap { key, value in
            guard let text = nonEmpty(stringify(value)) else { return nil }
            return SourceRuleField(key: key, value: text)
        }
        .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
    }

    private func nonEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func stringify(_ value: Any) -> String? {
        if value is NSNull {
            return nil
        }
        if let string = value as? String {
            return string
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        if let dictionary = value as? [String: Any] {
            guard let data = try? JSONSerialization.data(withJSONObject: dictionary, options: [.prettyPrinted]),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return text
        }
        if let array = value as? [Any] {
            guard let data = try? JSONSerialization.data(withJSONObject: array, options: [.prettyPrinted]),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return text
        }
        return String(describing: value)
    }
}

private struct SourceRuleField: Identifiable, Hashable {
    var id: String { key }
    let key: String
    let value: String
}

