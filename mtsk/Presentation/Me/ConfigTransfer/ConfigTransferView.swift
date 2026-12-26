//
//  ConfigTransferView.swift
//  mtsk
//
//  「配置管理」页面：把各项功能开关打包成一个文件带走。
//
//  交互刻意做成两步：先选文件 → 看差异清单 → 再确认写入。
//  开关被批量覆盖是"小事但烦人"，预览能避免误操作。
//

import Darwin
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 文件类型

extension UTType {
    /// 导出文件使用 `.mtskconfig` 扩展名。
    ///
    /// 这里**不能**用 `UTType(exportedAs:)`：该标识符已经在 Info.plist 的
    /// `UTExportedTypeDeclarations` 里声明过，运行时再声明一次会让这个类型丢掉
    /// 扩展名标签，导出的文件在文件选择器里可能被识别成未知类型而灰掉。
    /// 先用标识符查已声明的类型，查不到再按扩展名解析，最后才退回 JSON。
    static let appConfigTransfer =
        UTType("com.mtsk.config-transfer")
        ?? UTType(filenameExtension: ConfigTransferPackage.fileExtension)
        ?? .json
}

// MARK: - 文件文档

/// 导出用的内存文档。配置文件很小，直接整体持有即可。
struct ConfigTransferDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.appConfigTransfer, .json] }

    let data: Data
    let suggestedFilename: String

    init(data: Data, suggestedFilename: String) {
        self.data = data
        self.suggestedFilename = suggestedFilename
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw ConfigTransferError.malformed(String(localized: "文件内容为空。"))
        }
        self.data = data
        self.suggestedFilename = "import.mtskconfig"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - 文件选择器

/// 导入用的文件选择器。
///
/// 不用 SwiftUI 的 `.fileImporter`：实测它在某些 iOS 版本上会把本 App 导出的
/// `.mtskconfig` 文件置灰、无法选中，哪怕 `allowedContentTypes` 里放了
/// `.item` / `.data` 也没用（系统对扩展名未知/自定义 UTI 的文件过滤过严）。
/// 这里直接用 `UIDocumentPickerViewController` 并放开到 `.item`（任意文件可选），
/// 文件是否合法由 `ConfigTransferPackage.decode` 按内容校验——选错文件也只是提示，
/// 不会写坏设置。
private struct ConfigTransferFilePicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.item],
            asCopy: true
        )
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let parent: ConfigTransferFilePicker

        init(parent: ConfigTransferFilePicker) {
            self.parent = parent
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                parent.onPick(url)
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel()
        }
    }
}

// MARK: - 页面

struct ConfigTransferView: View {
    enum Mode {
        case full
        case resetOnly
    }

    /// 目标存储。默认 App 标准域，单元测试与实际重定向都可注入。
    private let defaults: UserDefaults
    /// 页面模式：`.full` 保留历史 `.mtskconfig` 导入/预览/撤销，`.resetOnly` 仅显示重置操作。
    private let mode: Mode
    /// 从「文件」App 用本 App 打开配置文件时，进入页面直接预载这份文件。
    private let initialFileURL: URL?
    /// 生产环境清除全部本机数据；预览未注入时退回清配置开关。
    private let onResetAllData: (@MainActor () async throws -> Void)?
    @State private var didLoadInitialFile = false
    @State private var isResetting = false
    @State private var didFinishReset = false
    @State private var resetProgressTitle = ""

    @State private var exportDocument: ConfigTransferDocument?
    @State private var isExporterPresented = false
    @State private var isImporterPresented = false
    @State private var preview: ConfigTransferPreview?
    @State private var pendingPackage: ConfigTransferPackage?
    @State private var selectedKeys = Set<String>()
    @State private var lastResultMessage: String?
    @State private var resetResultMessage: String?
    @State private var undoSnapshot: [String: ConfigTransferValue?]?
    @State private var activeAlert: ConfigTransferAlert?
    @State private var showOnlyChanges = true

    init(
        defaults: UserDefaults = .standard,
        mode: Mode = .full,
        initialFileURL: URL? = nil,
        onResetAllData: (@MainActor () async throws -> Void)? = nil
    ) {
        self.defaults = defaults
        self.mode = mode
        self.initialFileURL = initialFileURL
        self.onResetAllData = onResetAllData
    }

    private var usesInkSurface: Bool { AppSkinLayout.active.listSurface.isInk }
    private var primaryText: Color { usesInkSurface ? InkPaper.ink : .primary }
    private var secondaryText: Color { usesInkSurface ? InkPaper.inkSecondary : .secondary }
    private var destructiveText: Color { usesInkSurface ? InkPaper.danger : .red }

    var body: some View {
        Form {
            if mode == .full {
                exportSection.inkListRowSurface()
                importSection.inkListRowSurface()
                if let preview {
                    previewSection(preview).inkListRowSurface()
                }
                undoSection.inkListRowSurface()
            }
            settingsResetSection.inkListRowSurface()
            resetSection.inkListRowSurface()
        }
        .appSettingsSurface()
        .tint(XiangseStyle.accent)
        .navigationTitle(mode == .resetOnly ? String(localized: "重置设置与数据") : String(localized: "配置管理"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !didLoadInitialFile, let initialFileURL else { return }
            didLoadInitialFile = true
            loadPreview(from: initialFileURL)
        }
        .fileExporter(
            isPresented: $isExporterPresented,
            document: exportDocument,
            contentType: .appConfigTransfer,
            defaultFilename: exportDocument?.suggestedFilename ?? "mtsk-config.mtskconfig"
        ) { result in
            switch result {
            case .success:
                lastResultMessage = String(localized: "配置已导出，可在另一台设备用「导入配置」载入。")
            case .failure(let error):
                activeAlert = .error(String(localized: "导出失败：\(error.localizedDescription)"))
            }
            exportDocument = nil
        }
        .sheet(isPresented: $isImporterPresented) {
            // 直接用 UIDocumentPicker（见 ConfigTransferFilePicker 的说明）：
            // .fileImporter 会把 .mtskconfig 置灰选不中，这里放开任意文件、按内容校验。
            ConfigTransferFilePicker(
                onPick: { url in
                    isImporterPresented = false
                    loadPreview(from: url)
                },
                onCancel: {
                    isImporterPresented = false
                }
            )
        }
        .alert(
            activeAlert?.title ?? "",
            isPresented: Binding(
                get: { activeAlert != nil },
                set: { if !$0 { activeAlert = nil } }
            ),
            presenting: activeAlert
        ) { alert in
            switch alert {
            case .error:
                Button(String(localized: "好"), role: .cancel) { activeAlert = nil }
            case .resetFailed:
                Button(String(localized: "退出 App"), role: .destructive) { exit(EXIT_SUCCESS) }
            case .settingsResetConfirmation:
                Button(String(localized: "取消"), role: .cancel) { activeAlert = nil }
                Button(String(localized: "确认"), role: .destructive) {
                    activeAlert = nil
                    resetAllSettings()
                }
            case .resetConfirmation:
                Button(String(localized: "取消"), role: .cancel) { activeAlert = nil }
                Button(String(localized: "确认"), role: .destructive) {
                    activeAlert = nil
                    resetAllData()
                }
            }
        } message: { alert in
            switch alert {
            case .error(let message), .resetFailed(let message):
                Text(message)
            case .settingsResetConfirmation:
                Text(String(localized: "将把 App 内所有设置与界面偏好恢复为初始默认值，并清除全部自定义配置。不会删除书籍、书源、阅读进度、书签、RSS 订阅、登录密码/Token 或已导入的文件。此操作无法撤销，完成后 App 会自动退出，请重新打开。"))
            case .resetConfirmation:
                Text(String(localized: "将删除本机上的书籍、本地文件、书源、阅读进度、书签、RSS、缓存、导入的主题与字体、语音包、自定义设置和登录凭据，并恢复到 App 初始默认状态。此操作无法撤销，完成后 App 会自动退出，已购买的 Pro 权益不受影响。建议先前往「备份与同步」导出备份。"))
            }
        }
        .disabled(isResetting)
        .overlay {
            if isResetting {
                ZStack {
                    Color.black.opacity(0.22).ignoresSafeArea()
                    VStack(spacing: 12) {
                        if didFinishReset {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(.green)
                            Text("重置完成")
                                .font(.headline)
                            Text("正在退出，请重新打开 App。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ProgressView()
                            Text(resetProgressTitle)
                                .font(.headline)
                            Text("请不要关闭 App。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                    .appGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    // MARK: 导出

    private var exportSection: some View {
        Section {
            Button {
                export()
            } label: {
                Label("导出配置", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("configTransfer.export")

            infoRow(
                String(localized: "本次将导出"),
                String(localized: "\(configuredCount) 项已修改的开关")
            )
        } header: {
            Text("导出").foregroundStyle(secondaryText)
        } footer: {
            Text("只导出你改动过的功能开关与界面偏好。书籍、书源、阅读进度、书签、RSS 订阅和登录凭据都不会写入文件。")
                .foregroundStyle(secondaryText)
        }
    }

    /// 用户真正设置过的开关数量（未设置过的走默认值，不进文件）。
    private var configuredCount: Int {
        ConfigTransferService.collectCurrent(from: defaults).count
    }

    // MARK: 导入

    private var importSection: some View {
        Section {
            Button {
                isImporterPresented = true
            } label: {
                Label("导入配置", systemImage: "square.and.arrow.down")
            }
            .accessibilityIdentifier("configTransfer.import")

            if let lastResultMessage {
                Text(lastResultMessage)
                    .font(.footnote)
                    .foregroundStyle(secondaryText)
            }
        } header: {
            Text("导入").foregroundStyle(secondaryText)
        } footer: {
            Text("导入前会先列出差异，确认后才会写入。文件里未登记的键会被忽略；如果选中的不是配置文件会提示无法导入。")
                .foregroundStyle(secondaryText)
        }
    }

    // MARK: 预览

    @ViewBuilder
    private func previewSection(_ preview: ConfigTransferPreview) -> some View {
        Section {
            // 不用 LabeledContent：它要求 iOS 16，而工程的最低版本是 iOS 15。
            infoRow(String(localized: "文件"), preview.fileName)
            infoRow(
                String(localized: "导出时间"),
                preview.exportedAt.formatted(date: .abbreviated, time: .shortened)
            )
            infoRow(String(localized: "将修改"), "\(preview.changedCount) " + String(localized: "项"))
            infoRow(String(localized: "将新增"), "\(preview.addedCount) " + String(localized: "项"))
            infoRow(String(localized: "保持不变"), "\(preview.unchangedCount) " + String(localized: "项"))

            if !preview.ignoredKeys.isEmpty {
                Text(String(localized: "已忽略 \(preview.ignoredKeys.count) 个未知键"))
                    .font(.footnote)
                    .foregroundStyle(secondaryText)
            }
            if preview.changes.isEmpty {
                Text(String(localized: "没有需要导入的项：文件里的配置与当前设置完全一致。"))
                    .font(.footnote)
                    .foregroundStyle(secondaryText)
            }
        } header: {
            Text("导入预览").foregroundStyle(secondaryText)
        }

        Section {
            Toggle(String(localized: "只看会变动的项"), isOn: $showOnlyChanges)
                .foregroundStyle(primaryText)

            ForEach(preview.presentGroups) { group in
                let items = preview.differences(in: group).filter { !showOnlyChanges || $0.change != .unchanged }
                if !items.isEmpty {
                    DisclosureGroup {
                        ForEach(items) { difference in
                            differenceRow(difference)
                        }
                    } label: {
                        Text(String(localized: "\(group.title)（\(items.count)）"))
                            .foregroundStyle(primaryText)
                    }
                }
            }
        } header: {
            Text("差异清单").foregroundStyle(secondaryText)
        }

        if preview.changes.isEmpty {
            Section {
                Button(role: .cancel) {
                    discardPreview()
                } label: {
                    Text(String(localized: "关闭"))
                        .frame(maxWidth: .infinity)
                }
            }
        } else {
            Section {
                Button {
                    applySelected()
                } label: {
                    Text(String(localized: "导入选中的 \(selectedKeys.count) 项"))
                        .frame(maxWidth: .infinity)
                }
                .disabled(selectedKeys.isEmpty)
                .accessibilityIdentifier("configTransfer.apply")

                Button(role: .cancel) {
                    discardPreview()
                } label: {
                    Text(String(localized: "取消"))
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func differenceRow(_ difference: ConfigTransferDifference) -> some View {
        let isSelectable = difference.change != .unchanged
        return Button {
            guard isSelectable else { return }
            if selectedKeys.contains(difference.key) {
                selectedKeys.remove(difference.key)
            } else {
                selectedKeys.insert(difference.key)
            }
        } label: {
            HStack(alignment: .top, spacing: AppSpacing.small) {
                Image(systemName: selectedKeys.contains(difference.key) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selectedKeys.contains(difference.key) ? XiangseStyle.accent : secondaryText)
                    .opacity(isSelectable ? 1 : 0.25)
                VStack(alignment: .leading, spacing: 2) {
                    Text(difference.title)
                        .foregroundStyle(isSelectable ? primaryText : secondaryText)
                    Text("\(difference.local?.displayText ?? String(localized: "未设置")) → \(difference.incoming.displayText)")
                        .font(.caption)
                        .foregroundStyle(secondaryText)
                }
                Spacer()
                Text(difference.changeTitle)
                    .font(.caption2)
                    .foregroundStyle(secondaryText)
            }
        }
        .buttonStyle(.plain)
        .disabled(!isSelectable)
    }

    /// 键值行。`LabeledContent` 要 iOS 16，这里自己拼一个 iOS 15 可用的版本。
    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: AppSpacing.small) {
            Text(title)
                .foregroundStyle(primaryText)
            Spacer(minLength: AppSpacing.small)
            Text(value)
                .foregroundStyle(secondaryText)
                .multilineTextAlignment(.trailing)
        }
    }

    // MARK: 撤销

    @ViewBuilder
    private var undoSection: some View {
        if let undoSnapshot, !undoSnapshot.isEmpty {
            Section {
                Button(role: .destructive) {
                    ConfigTransferService.revert(undoSnapshot: undoSnapshot, in: defaults)
                    if defaults === UserDefaults.standard && undoSnapshot.keys.contains(where: { $0.hasPrefix("webdav.") }) {
                        WebDAVBackgroundSyncScheduler.shared.scheduleFromCurrentSettings()
                    }
                    self.undoSnapshot = nil
                    resetResultMessage = nil
                    lastResultMessage = String(localized: "已撤销上一次导入，设置恢复到导入前的状态。")
                } label: {
                    Text(String(localized: "撤销上一次导入（\(undoSnapshot.count) 项）"))
                        .foregroundStyle(destructiveText)
                }
                .accessibilityIdentifier("configTransfer.undo")
            } footer: {
                Text("撤销只在本次打开页面时可用；离开页面后如需回滚，请导入一份导入前的配置。")
                    .foregroundStyle(secondaryText)
            }
        }
    }

    // MARK: 重置所有设置（保留书籍、书源等数据）

    private var settingsResetSection: some View {
        Section {
            Button {
                activeAlert = .settingsResetConfirmation
            } label: {
                Label("重置所有设置", systemImage: "arrow.counterclockwise")
            }
            .accessibilityIdentifier("configTransfer.resetSettings")

            if let resetResultMessage {
                Text(resetResultMessage)
                    .font(.footnote)
                    .foregroundStyle(secondaryText)
            }
        } header: {
            Text("重置所有设置").foregroundStyle(secondaryText)
        } footer: {
            Text("清除本页所列功能开关与界面偏好的自定义值，恢复APP默认设置。")
                .foregroundStyle(secondaryText)
        }
    }

    // MARK: 清除本机全部数据

    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                activeAlert = .resetConfirmation
            } label: {
                Label("清除本机全部数据", systemImage: "trash")
                    .foregroundStyle(destructiveText)
            }
            .accessibilityIdentifier("configTransfer.reset")

            if let resetResultMessage {
                Text(resetResultMessage)
                    .font(.footnote)
                    .foregroundStyle(secondaryText)
            }
        } header: {
            Text("危险操作").foregroundStyle(secondaryText)
        } footer: {
            Text("将删除本地书籍、书源、阅读进度、自定义设置与登录凭据，并恢复为初始状态。建议先前往「备份与同步」导出备份。")
                .foregroundStyle(secondaryText)
        }
    }

    // MARK: 动作

    private func export() {
        resetResultMessage = nil
        do {
            let package = try ConfigTransferService.makePackage(from: defaults)
            let data = try package.encodedData()
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            formatter.locale = Locale(identifier: "en_US_POSIX")
            exportDocument = ConfigTransferDocument(
                data: data,
                suggestedFilename: "mtsk-config-\(formatter.string(from: package.exportedAt)).\(ConfigTransferPackage.fileExtension)"
            )
            isExporterPresented = true
        } catch {
            activeAlert = .error(error.localizedDescription)
        }
    }

    private func loadPreview(from url: URL) {
        resetResultMessage = nil
        let data: Data
        do {
            data = try readConfigurationData(from: url)
        } catch {
            activeAlert = .error(String(localized: "无法读取「\(url.lastPathComponent)」：\(error.localizedDescription)"))
            return
        }
        do {
            let package = try ConfigTransferPackage.decode(from: data)
            let preview = try ConfigTransferService.preview(
                package,
                against: defaults,
                fileName: url.lastPathComponent
            )
            self.pendingPackage = package
            self.preview = preview
            self.selectedKeys = Set(preview.changes.map(\.key))
            self.lastResultMessage = preview.changes.isEmpty
                ? String(localized: "这份配置与当前设置完全一致，没有需要导入的项。")
                : nil
        } catch {
            activeAlert = .error(
                String(localized: "「\(url.lastPathComponent)」不是可用的配置文件：\(error.localizedDescription)")
            )
        }
    }

    /// 读取用户选中的配置文件。
    ///
    /// 走 `NSFileCoordinator`：iCloud Drive 里尚未下载到本机的文件，直接
    /// `Data(contentsOf:)` 会报"文件不存在"或权限错误；协调器会先触发下载。
    /// 同时兼顾安全作用域——部分位置（如"我的 iPhone"）不需要也能读。
    private func readConfigurationData(from url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var coordinationError: NSError?
        var readResult: Result<Data, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: url,
            options: [],
            error: &coordinationError
        ) { readableURL in
            readResult = Result { try Data(contentsOf: readableURL, options: .mappedIfSafe) }
        }

        if let readResult, case .success(let data) = readResult {
            return data
        }
        if let readResult, case .failure(let error) = readResult {
            throw error
        }
        if let coordinationError {
            throw coordinationError
        }
        // 协调器没给回调时的兜底。
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    private func applySelected() {
        guard let pendingPackage else { return }
        resetResultMessage = nil
        do {
            let result = try ConfigTransferService.apply(
                pendingPackage,
                to: defaults,
                selectedKeys: selectedKeys
            )
            if defaults === UserDefaults.standard && selectedKeys.contains(where: { $0.hasPrefix("webdav.") }) {
                WebDAVBackgroundSyncScheduler.shared.scheduleFromCurrentSettings()
            }
            undoSnapshot = result.undoSnapshot
            lastResultMessage = String(localized: "已导入 \(result.writtenCount) 项，\(result.skippedCount) 项本来就一致。")
            discardPreview(keepMessage: true)
        } catch {
            activeAlert = .error(error.localizedDescription)
        }
    }

    private func resetAllSettings() {
        guard !isResetting else { return }
        guard onResetAllData != nil else {
            resetToDefaults()
            return
        }
        isResetting = true
        didFinishReset = false
        resetProgressTitle = String(localized: "正在重置所有设置…")
        Task { @MainActor in
            await Task.yield()
            _ = ConfigTransferService.resetAllSettingsToInstallDefaults(in: defaults)
            didFinishReset = true
            try? await Task.sleep(nanoseconds: 300_000_000)
            // 等待界面退出期间可能有旧内存状态回写，退出前再清一次，确保下次启动是全新默认设置。
            _ = ConfigTransferService.resetAllSettingsToInstallDefaults(in: defaults)
            exit(EXIT_SUCCESS)
        }
    }

    private func resetAllData() {
        guard !isResetting else { return }
        guard let onResetAllData else {
            resetToDefaults()
            return
        }
        isResetting = true
        didFinishReset = false
        resetProgressTitle = String(localized: "正在清除本机全部数据…")
        Task { @MainActor in
            do {
                try await onResetAllData()
                didFinishReset = true
                try? await Task.sleep(nanoseconds: 300_000_000)
                exit(EXIT_SUCCESS)
            } catch {
                didFinishReset = false
                isResetting = false
                activeAlert = .resetFailed(String(localized: "部分数据可能已经清除，请退出并重新打开 App。\n原因：\(error.localizedDescription)"))
            }
        }
    }

    private func resetToDefaults() {
        let removed = ConfigTransferService.resetToDefaults(in: defaults)
        preview = nil
        pendingPackage = nil
        selectedKeys = []
        undoSnapshot = nil
        lastResultMessage = nil
        resetResultMessage = removed > 0
            ? String(localized: "已重置所有设置，清除了 \(removed) 项自定义设置。")
            : String(localized: "当前已经是默认设置，没有需要清除的自定义设置。")
    }

    private func discardPreview(keepMessage: Bool = false) {
        preview = nil
        pendingPackage = nil
        selectedKeys = []
        if !keepMessage { lastResultMessage = nil }
    }
}

private enum ConfigTransferAlert: Identifiable {
    case error(String)
    case resetFailed(String)
    case settingsResetConfirmation
    case resetConfirmation

    var id: String {
        switch self {
        case .error(let message): return "error:\(message)"
        case .resetFailed(let message): return "resetFailed:\(message)"
        case .settingsResetConfirmation: return "settingsResetConfirmation"
        case .resetConfirmation: return "resetConfirmation"
        }
    }

    var title: String {
        switch self {
        case .error:
            return String(localized: "配置管理")
        case .resetFailed:
            return String(localized: "重置未完成")
        case .settingsResetConfirmation:
            return String(localized: "重置所有设置")
        case .resetConfirmation:
            return String(localized: "清除本机全部数据")
        }
    }
}

// MARK: - Preview

#if DEBUG
#endif
