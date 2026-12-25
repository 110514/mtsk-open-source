//
//  BackupUIComponents.swift
//  mtsk
//
//  备份与同步页面共用的主题自适应 UI 组件与导出选择器封装。
//  严格使用 AppSkinPalette / XiangseStyle 取色，不写死固定 RGB，不按主题名称分支。
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct BackupHubIconBadge: View {
    let systemImage: String
    var size: CGFloat = 28
    var cornerRadius: CGFloat = 7

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.54, weight: .medium))
            .foregroundStyle(XiangseStyle.accent)
            .frame(width: size, height: size)
            .background(XiangseStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct BackupHubNavigationRow: View {
    let systemImage: String
    let title: String
    var subtitle: String? = nil
    var showsProBadge: Bool = false
    var showsDisclosureIndicator: Bool = true
    var subtitleIsWarning: Bool = false

    private var hasSubtitle: Bool {
        subtitle.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
    }

    var body: some View {
        HStack(spacing: AppSpacing.compact) {
            BackupHubIconBadge(systemImage: systemImage)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.body).foregroundStyle(Color.skin(.primaryText)).fixedSize(horizontal: false, vertical: true)
                    if showsProBadge { PremiumFeatureBadge() }
                }
                if let subtitle, hasSubtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(subtitleIsWarning ? AppPalette.warning : Color.skin(.secondaryText))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: AppSpacing.small)
            if showsDisclosureIndicator {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.skin(.tertiaryText))
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, hasSubtitle ? 2 : 0)
        .contentShape(Rectangle())
    }
}

struct BackupKeyValueRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack {
            Text(title).foregroundStyle(Color.skin(.primaryText))
            Spacer()
            Text(value).foregroundStyle(Color.skin(.secondaryText)).multilineTextAlignment(.trailing)
        }
    }
}

/// iCloud 与 WebDAV 共用的备份记录行（点击预览 + 右侧 44pt 更多操作菜单）。
struct BackupRecordActionRow: View {
    let title: String
    let subtitle: String
    var subtitleIsError: Bool = false
    var isDisabled: Bool = false
    let previewLabel: String
    let previewIcon: String
    let deleteLabel: String
    let onPreview: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: AppSpacing.compact) {
            Button(action: onPreview) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.body).foregroundStyle(Color.skin(.primaryText)).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                    Text(subtitle).font(.footnote)
                        .foregroundStyle(subtitleIsError ? AppPalette.error : Color.skin(.secondaryText))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)

            Menu {
                Button(action: onPreview) { Label(previewLabel, systemImage: previewIcon) }
                Button(role: .destructive, action: onDelete) { Label(deleteLabel, systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.body)
                    .foregroundStyle(Color.skin(.secondaryText))
                    .frame(minWidth: AppControlMetrics.minimumTouchTarget, minHeight: AppControlMetrics.minimumTouchTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多操作")
        }
    }
}

enum BackupIntervalFormatter {
    static func iCloudLabel(forHours hours: Int) -> String {
        switch hours {
        case 6: return String(localized: "每 6 小时")
        case 72: return String(localized: "每 3 天")
        default: return String(localized: "每天")
        }
    }
}

extension View {
    func backupBusyOverlay(_ message: String?) -> some View {
        overlay {
            if let message {
                ProgressView(message)
                    .padding(AppSpacing.standard)
                    .appBlurBackground(in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    func backupNoticeAlert(_ title: String, message: Binding<String?>) -> some View {
        alert(
            title,
            isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } }),
            presenting: message.wrappedValue
        ) { _ in
            Button("知道了", role: .cancel) { message.wrappedValue = nil }
        } message: { text in
            Text(text)
        }
    }
}

struct BackupSelectionUtilityBar: View {
    let selectedCount: Int
    let totalCount: Int
    let isDisabled: Bool
    let onToggleAll: () -> Void

    private var allSelected: Bool { totalCount > 0 && selectedCount == totalCount }

    var body: some View {
        HStack(spacing: AppSpacing.compact) {
            Text(String(localized: "已选 \(selectedCount) / \(totalCount) 项"))
                .font(.footnote).monospacedDigit().foregroundStyle(Color.skin(.secondaryText))
                .accessibilityIdentifier("backup.selection.count")
            Spacer(minLength: AppSpacing.small)
            Button(action: onToggleAll) {
                Text(allSelected ? String(localized: "取消全选") : String(localized: "全选"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(totalCount == 0 || isDisabled ? Color.skin(.tertiaryText) : XiangseStyle.accent)
                    .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(totalCount == 0 || isDisabled)
            .accessibilityIdentifier("backup.selection.toggleAll")
        }
        .padding(.horizontal, AppSpacing.standard)
        .background(Color.skin(.groupedCanvas))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.skin(.separator)).frame(height: 0.5) }
    }
}

struct BackupSelectionBottomBar: View {
    let text: String

    var body: some View {
        HStack {
            Text(text).font(.footnote).foregroundStyle(Color.skin(.secondaryText)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, AppSpacing.standard)
        .padding(.vertical, 10)
        .frame(minHeight: 40)
        .background(Color.skin(.groupedCanvas))
        .overlay(alignment: .top) { Rectangle().fill(Color.skin(.separator)).frame(height: 0.5) }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("backup.selection.footer")
    }
}

/// 导出大文件（字体、本地书原件）用的系统文档选择器，避免整份读入内存。
struct BackupDocumentExporter: UIViewControllerRepresentable {
    let url: URL
    let onCompletion: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCompletion: onCompletion) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onCompletion: (Bool) -> Void
        private var didReport = false

        init(onCompletion: @escaping (Bool) -> Void) { self.onCompletion = onCompletion }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !didReport else { return }; didReport = true; onCompletion(true)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard !didReport else { return }; didReport = true; onCompletion(false)
        }
    }
}

struct BackupSelectableItemRow: View {
    let descriptor: LocalBackupItemDescriptor
    @Binding var selectedItems: Set<LocalBackupItemID>
    let isDisabled: Bool
    let accessibilityPrefix: String

    var body: some View {
        let isOn = Binding<Bool>(
            get: { descriptor.isSelectable && selectedItems.contains(descriptor.id) },
            set: { newValue in
                guard descriptor.isSelectable else { return }
                if newValue { selectedItems.insert(descriptor.id) } else { selectedItems.remove(descriptor.id) }
            }
        )
        Toggle(isOn: isOn) {
            HStack(spacing: AppSpacing.small) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(descriptor.id.title).font(.body)
                        .foregroundStyle(descriptor.isSelectable ? Color.skin(.primaryText) : Color.skin(.tertiaryText))
                    Text(descriptor.effectiveDetail).font(.caption)
                        .foregroundStyle(descriptor.isErrorUnavailable ? AppPalette.warning : Color.skin(.secondaryText))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if let countText = descriptor.countText {
                    Text(countText).font(.footnote).monospacedDigit().foregroundStyle(Color.skin(.secondaryText))
                }
            }
            .padding(.vertical, 2)
        }
        .disabled(!descriptor.isSelectable || isDisabled)
        .accessibilityIdentifier("\(accessibilityPrefix).\(descriptor.id.rawValue)")
    }
}

extension DependencyContainer {
    @MainActor
    func makeLocalBackupCoordinator(localLibrary: LocalBookLibrary?) -> LocalBackupCoordinator {
        LocalBackupCoordinator(
            sourceRepository: sourceRepository,
            progressRepository: progressRepository,
            bookDataStore: backupBookDataStore,
            fetchSearchHistoryUseCase: fetchSearchHistoryUseCase,
            saveSearchHistoryUseCase: saveSearchHistoryUseCase,
            localLibrary: localLibrary,
            userDefaults: .standard,
            appearanceLibrary: .shared,
            premiumGate: premiumGate,
            appLogger: logger
        )
    }
}
