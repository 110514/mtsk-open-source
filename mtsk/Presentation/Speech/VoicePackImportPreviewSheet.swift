//
//  VoicePackImportPreviewSheet.swift
//  mtsk
//
//  Preview & diff confirmation sheet shown before writing imported voice packs into TTSProfileStore.
//

import SwiftUI

struct VoicePackImportPreviewSheet: View {
    @ObservedObject var coordinator: VoicePackImportCoordinator
    let pending: VoicePackImportCoordinator.PendingImport

    @State private var selectedIDs: Set<String>
    @State private var activateAfterImport = true
    @State private var paywallFeature: PremiumFeature?

    init(
        coordinator: VoicePackImportCoordinator,
        pending: VoicePackImportCoordinator.PendingImport
    ) {
        self.coordinator = coordinator
        self.pending = pending
        let defaults = pending.previewItems
            .filter(\.isSelectedByDefault)
            .map(\.id)
        let fallbackAll = pending.previewItems.map(\.id)
        _selectedIDs = State(initialValue: Set(defaults.isEmpty ? fallbackAll : defaults))
    }

    private var allIDs: Set<String> {
        Set(pending.previewItems.map(\.id))
    }

    private var isAllSelected: Bool {
        !allIDs.isEmpty && selectedIDs.count == allIDs.count
    }

    private var newCount: Int {
        pending.previewItems.filter { $0.status == .new }.count
    }

    private var updateCount: Int {
        pending.previewItems.filter { $0.status == .update }.count
    }

    private var existingCount: Int {
        pending.previewItems.filter { $0.status == .existing }.count
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                summaryHeader

                List {
                    ForEach(pending.previewItems) { item in
                        VoicePackImportPreviewRow(
                            item: item,
                            isSelected: selectedIDs.contains(item.id)
                        ) {
                            toggleSelection(item.id)
                        }
                    }
                }
                .listStyle(.plain)

                bottomActionBar
            }
            .appSettingsSurface()
            .navigationTitle("导入语音包预览")
            .navigationBarTitleDisplayMode(.inline)
            .tint(XiangseStyle.accent)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        coordinator.cancelImport()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .premiumPaywallSheet(feature: $paywallFeature) { _ in
            coordinator.confirmImport(
                selectedIDs: selectedIDs,
                activateFirst: activateAfterImport
            )
        }
    }

    private var summaryHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("来源：\(pending.sourceLabel)")
                .appFont(size: 12, weight: .medium)
                .foregroundStyle(Color.secondary)
                .lineLimit(1)

            Text("共 \(pending.previewItems.count) 个语音包：\(newCount) 个新增，\(updateCount) 个更新")
                .appFont(size: 15, weight: .semibold)
                .foregroundStyle(Color.primary)

            if existingCount > 0 {
                Text("\(existingCount) 个与本地完全一致，已默认跳过（可手动勾选覆盖）。")
                    .appFont(size: 12)
                    .foregroundStyle(Color.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var bottomActionBar: some View {
        VStack(spacing: AppSpacing.compact) {
            Toggle("导入后立即切换到新语音包", isOn: $activateAfterImport)
                .appFont(size: 13)
                .tint(XiangseStyle.accent)

            HStack {
                Text("已选 \(selectedIDs.count) 个")
                    .appFont(size: 13, weight: .semibold)
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button(isAllSelected ? String(localized: "取消全选") : String(localized: "全选")) {
                    selectedIDs = isAllSelected ? [] : allIDs
                }
                .appFont(size: 13, weight: .semibold)
                .foregroundStyle(XiangseStyle.accent)
            }

            HStack(spacing: AppSpacing.compact) {
                Button("取消") {
                    coordinator.cancelImport()
                }
                .buttonStyle(AppSecondaryButtonStyle())
                .frame(maxWidth: .infinity)

                Button {
                    Task {
                        do {
                            try await SpeechAccessPolicy.requireResolvedCustomThirdPartyTTS()
                            coordinator.confirmImport(
                                selectedIDs: selectedIDs,
                                activateFirst: activateAfterImport
                            )
                        } catch is CancellationError {}
                        catch let required as PremiumRequiredError {
                            paywallFeature = required.feature
                        } catch {
                            coordinator.errorMessage = error.localizedDescription
                        }
                    }
                } label: {
                    Text("导入选中")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(AppPrimaryButtonStyle())
                .disabled(selectedIDs.isEmpty)
                .opacity(selectedIDs.isEmpty ? 0.45 : 1)
                .accessibilityIdentifier("voicepack.import.confirmSelected.button")
            }
        }
        .padding(18)
        .background(
            InkPaper.cardSurface
                .overlay(alignment: .top) {
                    Divider()
                }
        )
    }

    private func toggleSelection(_ id: String) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }
}

private struct VoicePackImportPreviewRow: View {
    let item: VoicePackImportPreviewItem
    let isSelected: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(alignment: .top, spacing: AppSpacing.compact) {
                AppSelectionCheckmark(isSelected: isSelected, style: .circle, size: 21)
                    .padding(.top, 2)

                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                    .padding(.top, AppSpacing.small)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(item.status.badgeTitle)
                            .appFont(size: 11, weight: .semibold)
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(statusColor.opacity(0.14), in: Capsule())

                        Text(item.candidate.displayName)
                            .appFont(size: 15, weight: .semibold)
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                    }

                    Text(endpointSummary)
                        .appFont(size: 12)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        badgeTag(item.candidate.sourceFormat.displayName, tint: .secondary)

                        if let httpRule = item.candidate.profile.voicePackConfig?.httpRule {
                            if let contentType = httpRule.contentType, !contentType.isEmpty {
                                badgeTag(contentType, tint: XiangseStyle.accent)
                            }
                            if !httpRule.parseLoginUIFields().isEmpty || !(httpRule.loginUrl ?? "").isEmpty {
                                badgeTag(String(localized: "含登录/鉴权"), tint: .orange)
                            }
                        }

                        if let offline = item.candidate.profile.voicePackConfig?.offlinePack {
                            badgeTag(offline.engine.displayName, tint: .purple)
                            if offline.installedBytes > 0 {
                                badgeTag(
                                    ByteCountFormatter.string(fromByteCount: offline.installedBytes, countStyle: .file),
                                    tint: .secondary
                                )
                            }
                        }

                        if let config = item.candidate.profile.voicePackConfig, config.supportsVoiceSelection {
                            badgeTag(String(localized: "\(config.availableVoices.count) 音色"), tint: .blue)
                        }
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
    }

    private var endpointSummary: String {
        let ep = item.candidate.profile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ep.isEmpty { return ep }
        return item.candidate.profile.kind.displayName
    }

    private var statusColor: Color {
        switch item.status {
        case .new: return .green
        case .update: return .orange
        case .existing: return .gray
        }
    }

    private func badgeTag(_ text: String, tint: Color) -> some View {
        Text(text)
            .appFont(size: 10.5, weight: .medium)
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}
