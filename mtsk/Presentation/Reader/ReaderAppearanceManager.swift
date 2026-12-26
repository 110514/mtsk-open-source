import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let readerTheme = UTType(importedAs: "xsreader.config.xms", conformingTo: .data)
}

/// The system photo picker supports iOS 15 without requesting access to the whole library.
struct ReaderBackgroundPhotoPicker: UIViewControllerRepresentable {
    let onSelection: @MainActor (Result<Data, Error>?) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onSelection: onSelection) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onSelection: @MainActor (Result<Data, Error>?) -> Void

        init(onSelection: @escaping @MainActor (Result<Data, Error>?) -> Void) {
            self.onSelection = onSelection
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider else {
                Task { @MainActor in onSelection(nil) }
                return
            }
            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, error in
                // The provider's temporary file is valid only inside this callback.
                let result = Result<Data, Error> {
                    if let error { throw error }
                    guard let url else { throw ReaderAppearanceError.invalid("无法读取照片。") }
                    return try ReaderAppearanceLibrary.readFile(url)
                }
                Task { @MainActor in self.onSelection(result) }
            }
        }
    }
}

/// Unified import targets for fonts, background images, and XMS themes.
enum ReaderAppearanceImportTarget: String {
    case font, image, theme

    var contentTypes: [UTType] {
        switch self {
        case .font:
            // 第三方来源（微信/QQ/网盘等）给的字体常带不到标准字体类型，只列字体类型时会整个变灰、选不了。
            // 所以同时放开 .data，由导入时按扩展名与文件头校验。
            let types = [UTType("public.truetype-font"), UTType("public.truetype-ttf-font"),
                         UTType("public.truetype-collection-font"), UTType("public.opentype-font"),
                         UTType.font, UTType(filenameExtension: "ttf"),
                         UTType(filenameExtension: "otf"), UTType(filenameExtension: "ttc")].compactMap { $0 }
            return types + [.data]
        case .image: return [.image]
        case .theme: return [.readerTheme]
        }
    }
}

struct ReaderThemeDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.readerTheme] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

enum ReaderAppearanceManagerMode: String, Identifiable {
    case fonts
    case backgrounds

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fonts: return "字体管理"
        case .backgrounds: return "自定义背景与主题"
        }
    }
}

struct ReaderAppearanceManager: View {
    @Binding var fontName: String
    let preferences: ReaderPreferencesStore
    /// 当前生效明暗：导入 / 选择纯色主题时按它分流（同色调写入对应模式主题槽，另一明暗作为日夜共用的纯色壁纸）。
    let isDark: Bool
    var mode: ReaderAppearanceManagerMode = .fonts
    @ObservedObject private var library = ReaderAppearanceLibrary.shared
    @Environment(\.dismiss) private var dismiss
    private enum ActiveSheet: Identifiable {
        case filePicker(ReaderAppearanceImportTarget)
        case photoPicker
        case wifiFontTransfer

        var id: String {
            switch self {
            case .filePicker(let target): return "filePicker.\(target.rawValue)"
            case .photoPicker: return "photoPicker"
            case .wifiFontTransfer: return "wifiFontTransfer"
            }
        }
    }

    @State private var activeSheet: ActiveSheet?
    @State private var isDismissingSheet = false
    @State private var pickedPhoto: Result<Data, Error>?
    @State private var busy = false
    @State private var premiumActionTask: Task<Void, Never>?
    @State private var message: String?
    @State private var pendingMessage: String?
    @State private var exportDocument: ReaderThemeDocument?
    @State private var exportName = "阅读主题"
    @State private var exporting = false
    @State private var paywallFeature: PremiumFeature?
    @State private var pendingDeleteTheme: ReaderImportedTheme?
    @State private var pendingDeleteReport: ReaderThemeReferenceReport?

    var body: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                AppChromeBar(
                    title: mode.title,
                    leading: { Color.clear.frame(width: AppControlMetrics.minimumTouchTarget, height: AppControlMetrics.minimumTouchTarget) },
                    trailing: {
                        Button("完成") { dismiss() }
                            .buttonStyle(AppPressableButtonStyle())
                            .appChromeFont(size: 16, weight: .medium)
                            .foregroundStyle(XiangseStyle.accent)
                            .frame(minWidth: 44, minHeight: AppControlMetrics.minimumTouchTarget)
                            .accessibilityIdentifier("reader.appearance.done")
                    }
                )
                List {
                    if let warning = library.loadError { Text(warning).foregroundStyle(.red) }
                    if !library.resourceWarnings.isEmpty {
                        Text(library.resourceWarnings.joined(separator: "\n")).foregroundStyle(.secondary)
                    }
                    if mode == .fonts, !fontName.isEmpty, UIFont(name: fontName, size: 20) == nil {
                        Text("原字体当前不可用，正文使用系统字体。可切换字体或重新导入。").foregroundStyle(.secondary)
                    }
                    if busy { ProgressView("正在处理…") }
                    switch mode {
                    case .fonts:
                        fontSections
                    case .backgrounds:
                        customBackgroundSections
                    }
                }
                .listStyle(.plain)
                .tint(XiangseStyle.accent)
                .disabled(busy)
                .premiumPaywallSheet(feature: $paywallFeature)
            }
            .background(Color(.systemBackground).ignoresSafeArea())
            .hidesNavigationBarCompat(isNavigationRoot: true)
            // Keep exporter on the inner container so it never collides with the outer activeSheet or paywall sheet.
            .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .readerTheme, defaultFilename: exportName) { result in
                if case .failure(let error) = result { presentMessage(error.localizedDescription) }
            }
            .alert(
                "删除自定义背景",
                isPresented: Binding(
                    get: { pendingDeleteTheme != nil },
                    set: {
                        if !$0 {
                            pendingDeleteTheme = nil
                            pendingDeleteReport = nil
                        }
                    }
                )
            ) {
                Button("取消", role: .cancel) {
                    pendingDeleteTheme = nil
                    pendingDeleteReport = nil
                }
                Button("确认删除", role: .destructive) {
                    confirmDeleteTheme()
                }
            } message: {
                Text(pendingDeleteReport?.confirmationMessage(themeTitle: pendingDeleteTheme?.title ?? "") ?? "")
            }
        }
        // 统一使用单一 sheet 承载文件选择、相册选择与 WiFi 传字体，避免同视图多 .sheet/.fileImporter 冲突，
        // 并通过 UIDocumentPickerViewController(asCopy: true) 兼容 iCloud Drive 及第三方网盘字体文件。
        .sheet(item: $activeSheet, onDismiss: handleSheetDismiss) { sheet in
            switch sheet {
            case .filePicker(let target):
                LocalDocumentImportPicker(
                    allowedContentTypes: target.contentTypes,
                    allowsMultipleSelection: false,
                    onPick: { result in
                        isDismissingSheet = true
                        activeSheet = nil
                        switch result {
                        case .success(let urls):
                            guard let url = urls.first else { return }
                            importPickedFile(url, target: target)
                        case .failure(let error):
                            presentMessage(error.localizedDescription)
                        }
                    },
                    onCancel: {
                        isDismissingSheet = true
                        activeSheet = nil
                    }
                )
            case .photoPicker:
                ReaderBackgroundPhotoPicker { result in
                    pickedPhoto = result
                    isDismissingSheet = true
                    activeSheet = nil
                }
            case .wifiFontTransfer:
                LocalWiFiTransferSheet(
                    initialTab: .font,
                    onImportedFont: { importedName in
                        fontName = importedName
                    }
                )
            }
        }
        .alert(mode.title, isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("确定", role: .cancel) { message = nil }
        } message: { Text(message ?? "") }
        .onDisappear { premiumActionTask?.cancel() }
    }

    private func presentMessage(_ text: String) {
        if isDismissingSheet || activeSheet != nil {
            pendingMessage = text
        } else {
            message = text
        }
    }

    private func handleSheetDismiss() {
        isDismissingSheet = false
        if let pending = pendingMessage {
            pendingMessage = nil
            message = pending
        }
        preparePickedPhoto()
    }

    private func importPickedFile(_ url: URL, target: ReaderAppearanceImportTarget) {
        performAppearanceAction {
            defer {
                let tmpPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
                if url.standardizedFileURL.path.hasPrefix(tmpPath) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            switch target {
            case .font:
                let font = try await library.importFont(url)
                fontName = font.postScriptName
            case .theme:
                let theme = try await library.importTheme(url)
                try await applyImportedTheme(theme)
            case .image:
                let data = try await Task.detached { try ReaderAppearanceLibrary.readFile(url) }.value
                try await importBackground(data, title: url.deletingPathExtension().lastPathComponent)
            }
        }
    }

    private func performAppearanceAction(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        premiumActionTask = Task {
            defer { busy = false }
            do {
                try Task.checkCancellation()
                try await action()
            } catch is CancellationError {
            } catch let required as PremiumRequiredError {
                paywallFeature = required.feature
            } catch {
                presentMessage(error.localizedDescription)
            }
        }
    }

    private func beginImport(_ target: ReaderAppearanceImportTarget) {
        guard activeSheet == nil else { return }
        performAppearanceAction {
            switch target {
            case .font: try await PremiumGate.current?.requireResolved(.customFonts)
            case .image: try await library.requireWallpaperAccess()
            case .theme: break
            }
            activeSheet = .filePicker(target)
        }
    }

    private func beginPhotoImport() {
        guard activeSheet == nil else { return }
        performAppearanceAction {
            try await library.requireWallpaperAccess()
            activeSheet = .photoPicker
        }
    }

    private func preparePickedPhoto() {
        guard let result = pickedPhoto else { return }
        pickedPhoto = nil
        performAppearanceAction { try await importBackground(result.get()) }
    }

    private func importBackground(_ data: Data, title: String = "") async throws {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let theme = try await library.addTheme(
            title: name.isEmpty ? String(localized: "导入的背景") : String(name.prefix(40)),
            imageData: data
        )
        try await applyImportedTheme(theme)
    }

    /// 把自定义主题落到正确的槽位（分类与落槽逻辑统一由外观库维护）。
    private func applyImportedTheme(_ theme: ReaderImportedTheme) async throws {
        _ = try await library.applyImportedTheme(theme, for: preferences, isDark: isDark)
    }

    private var activePaletteIndex: Int {
        let selection = preferences.activeAppearanceSelection
        return isDark ? selection.nightThemeIndex : selection.dayThemeIndex
    }

    private func isThemeSelected(_ storageIndex: Int) -> Bool {
        let selection = preferences.activeAppearanceSelection
        if selection.hasExplicitWallpaper, selection.wallpaperIndex == storageIndex { return true }
        return activePaletteIndex == storageIndex
    }

    private func appearanceActionLabel(_ title: String, systemImage: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(XiangseStyle.accent)
        }
    }

    private func sectionHeading(_ text: String) -> some View {
        Text(text)
            .appChromeFont(size: 13, weight: .medium)
            .foregroundStyle(.secondary)
            .textCase(nil)
    }

    private func sectionFootnote(_ text: String) -> some View {
        Text(text)
            .appChromeFont(size: 12)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var availableFontOptions: [ReaderFontOption] {
        library.allFontOptions.filter(\.isAvailable)
    }

    private var unavailableFontOptions: [ReaderFontOption] {
        library.allFontOptions.filter { !$0.isAvailable }
    }

    @ViewBuilder
    private func fontRow(_ option: ReaderFontOption, available: Bool) -> some View {
        Button {
            let isImported = library.fonts.contains { $0.postScriptName == option.fontName }
            guard option.fontName != fontName else { return }
            performAppearanceAction {
                if isImported { try await PremiumGate.current?.requireResolved(.customFonts) }
                fontName = option.fontName
            }
        } label: {
            HStack {
                Text(option.title)
                    .font(option.fontName.isEmpty ? .body : .custom(option.fontName, size: 17))
                Spacer()
                if fontName == option.fontName {
                    Image(systemName: "checkmark").foregroundStyle(XiangseStyle.accent)
                }
            }
        }
        .disabled(!available)
        .accessibilityIdentifier("reader.appearance.font.\(option.fontName)")
        .accessibilityValue(fontName == option.fontName ? "已选择" : "未选择")
        .swipeActions {
            if let font = library.fonts.first(where: { $0.postScriptName == option.fontName }) {
                Button("删除", role: .destructive) {
                    do { try library.deleteFont(font, selectedName: fontName) }
                    catch { message = error.localizedDescription }
                }
            }
        }
    }

    private var fontSections: some View {
        Group {
            Section {
                Button { beginImport(.font) } label: {
                    HStack {
                        appearanceActionLabel("从文件导入字体", systemImage: "square.and.arrow.down")
                        Spacer()
                        if PremiumGate.current?.isEnforced == true { PremiumFeatureBadge() }
                    }
                }
                    .accessibilityIdentifier("reader.appearance.importFont")
                Button {
                    guard activeSheet == nil else { return }
                    performAppearanceAction {
                        try await PremiumGate.current?.requireResolved(.customFonts)
                        activeSheet = .wifiFontTransfer
                    }
                } label: {
                    HStack {
                        appearanceActionLabel("WiFi 传字体", systemImage: "wifi")
                        Spacer()
                        if PremiumGate.current?.isEnforced == true { PremiumFeatureBadge() }
                    }
                }
                    .accessibilityIdentifier("reader.appearance.wifiImportFont")
            } footer: { sectionFootnote("支持 TTF、OTF、TTC。导入成功后立即用于正文，重启后保留。") }
            Section {
                ForEach(availableFontOptions) { option in
                    fontRow(option, available: true)
                }
            } header: { sectionHeading("可选字体") }
            if !unavailableFontOptions.isEmpty {
                Section {
                    ForEach(unavailableFontOptions) { option in
                        fontRow(option, available: false)
                    }
                } header: {
                    sectionHeading("需重新导入")
                } footer: {
                    sectionFootnote("这些已导入的字体当前无法加载，可以删除记录后重新导入。")
                }
            }
        }
    }

    private var customBackgroundSections: some View {
        Group {
            Section {
                Button(action: beginPhotoImport) {
                    wallpaperImportLabel("从相册导入背景", systemImage: "photo")
                }
                .accessibilityIdentifier("reader.appearance.importPhoto")
                Button { beginImport(.image) } label: {
                    wallpaperImportLabel("从文件导入背景", systemImage: "folder")
                }
                .accessibilityIdentifier("reader.appearance.importBackground")
                Button { beginImport(.theme) } label: {
                    appearanceActionLabel("导入 XMS 主题", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("reader.appearance.importTheme")
            } footer: {
                if PremiumGate.current?.isEnforced == true {
                    sectionFootnote("含图片的 XMS 主题需要 Pro。")
                }
            }
            Section {
                if library.themes.isEmpty {
                    Text("还没有自定义背景或 XMS 主题，可从上方导入。内置纸张与纯色可在「主题与背景」中选择。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(library.themes) { theme in
                        let option = theme.option
                        let selected = isThemeSelected(theme.storageIndex)
                        Button {
                            performAppearanceAction {
                                try await applyImportedTheme(theme)
                            }
                        } label: {
                            HStack {
                                ReaderThemeTextureView(theme: option, isThumbnail: true)
                                    .background(option.fallbackBackgroundColor)
                                    .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 6))
                                Text(option.title)
                                Spacer()
                                ReaderWallpaperBadge(isRequired: option.requiresProWallpaper)
                                if selected { Image(systemName: "checkmark").foregroundStyle(XiangseStyle.accent) }
                            }
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("reader.appearance.theme.\(option.storageIndex)")
                        .accessibilityValue(selected ? "已选择" : "未选择")
                        .swipeActions {
                            Button("删除", role: .destructive) {
                                requestDeleteTheme(theme)
                            }
                        }
                        .contextMenu {
                            Button("导出 XMS 主题") {
                                do {
                                    exportDocument = ReaderThemeDocument(data: try library.exportTheme(theme))
                                    exportName = theme.title
                                    exporting = true
                                } catch { message = error.localizedDescription }
                            }
                            Button("删除", role: .destructive) {
                                requestDeleteTheme(theme)
                            }
                        }
                    }
                }
            } header: { sectionHeading("已导入的背景与主题") }
        }
    }

    private func wallpaperImportLabel(_ title: String, systemImage: String) -> some View {
        HStack {
            appearanceActionLabel(title, systemImage: systemImage)
            Spacer()
            ReaderWallpaperBadge()
        }
    }

    private func requestDeleteTheme(_ theme: ReaderImportedTheme) {
        let report = library.themeReferences(for: theme, selectedIndex: activePaletteIndex)
        if report.isReferenced {
            pendingDeleteTheme = theme
            pendingDeleteReport = report
        } else {
            do {
                try library.deleteTheme(theme, selectedIndex: activePaletteIndex)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func confirmDeleteTheme() {
        guard let themeToDelete = pendingDeleteTheme else { return }
        pendingDeleteTheme = nil
        pendingDeleteReport = nil
        do {
            try library.deleteThemeClearingReferences(themeToDelete)
        } catch {
            message = error.localizedDescription
        }
    }
}
