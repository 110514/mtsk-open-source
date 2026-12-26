//
//  SourceReplayWorkflowView.swift
//  mtsk
//
//  Split from SourceLibraryView.swift：旧书源库页删除（死代码清理），
//  本视图被书源调试器的回放验收引用，随清理迁出。
//

import SwiftUI

struct SourceReplayWorkflowView: View {
    let source: SourceSummary
    @ObservedObject var viewModel: SourceLibraryViewModel
    @Binding var keywordDraft: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatibleNavigationRoot {
            List {
                Section("验收目标") {
                    row("sourceAlias", value: source.alias)
                    row("sourceName", value: source.name)
                    row("sourceUrl", value: source.sourceURL)
                }

                Section("回放参数") {
                    TextField("搜索关键词", text: $keywordDraft)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)

                    Button {
                        Task {
                            await viewModel.runReplayWorkflow(sourceAlias: source.alias, keyword: keywordDraft)
                        }
                    } label: {
                        if viewModel.isReplaying {
                            HStack(spacing: AppSpacing.small) {
                                ProgressView()
                                Text("正在执行四步回放…")
                            }
                        } else {
                            Text("执行四步回放")
                        }
                    }
                    .disabled(viewModel.isReplaying)
                }

                if let error = viewModel.replayErrorMessage {
                    Section("错误") {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if let report = viewModel.replayReport, report.sourceAlias == source.alias {
                    Section("总览") {
                        row("overall", value: report.overallOutcome.rawValue)
                        row("keyword", value: report.keyword)
                        row("requestedAlias", value: report.requestedSourceAlias)
                        row("resolvedAlias", value: report.resolvedSourceAlias)
                    }

                    Section("阶段结果") {
                        ForEach(report.stages) { stage in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(stage.stage)
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text(stage.outcome.rawValue)
                                        .font(.caption)
                                        .padding(.horizontal, AppSpacing.small)
                                        .padding(.vertical, 3)
                                        .background(outcomeColor(stage.outcome).opacity(0.15), in: Capsule())
                                        .foregroundStyle(outcomeColor(stage.outcome))
                                }
                                if let failureGroup = stage.failureGroup, !failureGroup.isEmpty {
                                    Text("failureGroup: \(failureGroup)")
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                                if let message = stage.message, !message.isEmpty {
                                    Text(message)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if let runReport = stage.report {
                                    if let alias = (runReport.resolvedSourceAlias ?? runReport.sourceID).nonEmpty {
                                        Text("alias: \(alias)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let requestURL = runReport.requestURL, !requestURL.isEmpty {
                                        Text("requestURL: \(requestURL)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let executedURL = runReport.executedRequestURL,
                                       !executedURL.isEmpty,
                                       executedURL != runReport.requestURL {
                                        Text("executedURL: \(executedURL)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let finalURL = runReport.finalResponseURL, !finalURL.isEmpty {
                                        Text("finalURL: \(finalURL)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let attempted = runReport.attemptedRequestURLs, !attempted.isEmpty {
                                        Text("retryChain: \(attempted.joined(separator: " -> "))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text("engine: \(runReport.runtimeEngine) · elapsed: \(runReport.elapsedMs)ms")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                if let metrics = stage.metrics {
                                    if let recordsCount = metrics.recordsCount {
                                        Text("recordsCount: \(recordsCount)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let firstTitle = metrics.firstTitle, !firstTitle.isEmpty {
                                        Text("firstTitle: \(firstTitle)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let secondTitle = metrics.secondTitle, !secondTitle.isEmpty {
                                        Text("secondTitle: \(secondTitle)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let firstURL = metrics.firstURL, !firstURL.isEmpty {
                                        Text("firstURL: \(firstURL)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let secondURL = metrics.secondURL, !secondURL.isEmpty {
                                        Text("secondURL: \(secondURL)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let continuity = metrics.firstTwoURLContinuity, !continuity.isEmpty {
                                        Text("firstTwoURLContinuity: \(continuity)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let contentLength = metrics.contentLength {
                                        Text("contentLength: \(contentLength)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }

                    Section("标准报告") {
                        Text(standardReportText(report))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .appSettingsSurface()
            .navigationTitle("四步回放验收")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ key: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
            Text(key)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.footnote)
        }
    }

    private func outcomeColor(_ outcome: SourceExecutionOutcome) -> Color {
        switch outcome {
        case .success:
            return .green
        case .blocked:
            return .orange
        case .fail:
            return .red
        case .cancelled, .skipped:
            return .gray
        }
    }

    private func standardReportText(_ report: SourceWorkflowReplayReport) -> String {
        var lines: [String] = []
        lines.append("requestedAlias=\(report.requestedSourceAlias)")
        lines.append("resolvedAlias=\(report.resolvedSourceAlias)")
        lines.append("sourceAlias=\(report.sourceAlias)")
        lines.append("sourceName=\(report.sourceName)")
        lines.append("keyword=\(report.keyword)")
        for stage in report.stages {
            lines.append("\(stage.stage)=\(stage.outcome.rawValue)")
            if let failureGroup = stage.failureGroup, !failureGroup.isEmpty {
                lines.append("\(stage.stage).failureGroup=\(failureGroup)")
            }
            if let runReport = stage.report {
                let alias = runReport.resolvedSourceAlias?.nonEmpty ?? runReport.sourceID
                lines.append("\(stage.stage).alias=\(alias)")
                if let requestURL = runReport.requestURL, !requestURL.isEmpty {
                    lines.append("\(stage.stage).requestURL=\(requestURL)")
                }
                if let executedURL = runReport.executedRequestURL, !executedURL.isEmpty {
                    lines.append("\(stage.stage).executedURL=\(executedURL)")
                }
                if let finalURL = runReport.finalResponseURL, !finalURL.isEmpty {
                    lines.append("\(stage.stage).finalURL=\(finalURL)")
                }
                if let attempted = runReport.attemptedRequestURLs, !attempted.isEmpty {
                    lines.append("\(stage.stage).retryChain=\(attempted.joined(separator: " -> "))")
                }
            }
            if let metrics = stage.metrics {
                if let recordsCount = metrics.recordsCount {
                    lines.append("\(stage.stage).recordsCount=\(recordsCount)")
                }
                if let firstTitle = metrics.firstTitle, !firstTitle.isEmpty {
                    lines.append("\(stage.stage).firstTitle=\(firstTitle)")
                }
                if let secondTitle = metrics.secondTitle, !secondTitle.isEmpty {
                    lines.append("\(stage.stage).secondTitle=\(secondTitle)")
                }
                if let firstURL = metrics.firstURL, !firstURL.isEmpty {
                    lines.append("\(stage.stage).firstURL=\(firstURL)")
                }
                if let secondURL = metrics.secondURL, !secondURL.isEmpty {
                    lines.append("\(stage.stage).secondURL=\(secondURL)")
                }
                if let continuity = metrics.firstTwoURLContinuity, !continuity.isEmpty {
                    lines.append("\(stage.stage).firstTwoURLContinuity=\(continuity)")
                }
                if let contentLength = metrics.contentLength {
                    lines.append("\(stage.stage).contentLength=\(contentLength)")
                }
            }
        }
        lines.append("overall=\(report.overallOutcome.rawValue)")
        return lines.joined(separator: "\n")
    }
}

private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
