import SwiftUI
import UniformTypeIdentifiers

/// 阅读器的「主题与背景」面板内容：纯色 / 纸张 / 我的图片三栏，每格是一张 3:4 小纸样，
/// 中间一个「文」字用当前生效配色主题的正文颜色写，选中的描一圈陶土色。
/// - 纯色页列出全部配色主题（当前生效明暗在前，另一明暗随后）；
///   同色调主题写入当前模式主题槽并清空壁纸，另一明暗主题作为日夜共用的纯色壁纸写入壁纸槽并按当前模式浓度适配。
/// - 纸张 / 我的图片是独立于明暗的壁纸：任何明暗都列出，预览按当前模式浓度叠图；选择只改壁纸。
/// - 「我的图片」支持直接点「添加」导入（相册 / 文件）及长按缩略图删除。
struct ReaderBackgroundGrid: View {
    struct Item: Identifiable {
        enum Kind {
            case colorTheme(ReaderColorTheme)
            case wallpaper(ReaderWallpaper)
        }

        let id: String
        let storageIndex: Int
        /// 用于绘制预览的组合外观（配色 + 当前模式适配后的壁纸浓度）。
        let option: ReaderThemeOption
        let title: String
        let requiresPro: Bool
        let kind: Kind
        let importedTheme: ReaderImportedTheme?
    }

    let selectedColorThemeIndex: Int?
    let selectedWallpaperIndex: Int?
    let colorThemes: [Item]
    let papers: [Item]
    let imported: [Item]
    let onSelectColorTheme: (ReaderColorTheme) -> Void
    let onSelectWallpaper: (ReaderWallpaper) -> Void
    var scopeNotice: String? = nil
    var onError: ((String) -> Void)? = nil

    enum Tab: String, CaseIterable, Identifiable {
        case plain = "纯色", paper = "纸张", mine = "我的图片"
        var id: String { rawValue }
    }

    @ObservedObject private var library = ReaderAppearanceLibrary.shared
    @State private var tab: Tab?
    @State private var showsImportChoices = false
    @State private var importingFile = false
    @State private var importingPhoto = false
    @State private var pickedPhoto: Result<Data, Error>?
    @State private var paywallFeature: PremiumFeature?
    @State private var importTask: Task<Void, Never>?
    @State private var busy = false
    @State private var pendingDeleteTheme: ReaderImportedTheme?
    @State private var pendingDeleteReport: ReaderThemeReferenceReport?

    private var currentTab: Tab {
        if let tab { return tab }
        if let index = selectedWallpaperIndex {
            return index < 0 ? .mine : .paper
        }
        return .plain
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: 4)

    var body: some View {
        VStack(spacing: 12) {
            AppSegmentedControl(
                options: Tab.allCases.map { ($0, $0.rawValue) },
                selection: Binding(get: { currentTab }, set: { tab = $0 }),
                style: .readerChrome,
                height: 34,
                accessibilityIdentifier: "reader.backgroundGrid.tabs"
            )

            if let scopeNotice, !scopeNotice.isEmpty {
                Text(scopeNotice)
                    .appChromeFont(size: 11.5)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.62))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("reader.backgroundGrid.scopeNotice")
            }

            ScrollView(showsIndicators: false) {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(options) { item in
                        swatch(item)
                    }
                    if currentTab == .mine {
                        addTile
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .disabled(busy)
        .accessibilityIdentifier("reader.backgroundGrid")
        .confirmationDialog("添加自定义背景", isPresented: $showsImportChoices, titleVisibility: .visible) {
            Button("从相册选择图片") { beginPhotoImport() }
            Button("从文件选择图片") { beginFileImport() }
            Button("取消", role: .cancel) {}
        }
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [.image]) { result in
            receiveFile(result) { url in
                let data = try await Task.detached { try ReaderAppearanceLibrary.readFile(url) }.value
                let title = url.deletingPathExtension().lastPathComponent
                let theme = try await library.addTheme(
                    title: title.isEmpty ? String(localized: "导入的背景") : String(title.prefix(40)),
                    imageData: data
                )
                selectImportedTheme(theme)
            }
        }
        .sheet(isPresented: $importingPhoto, onDismiss: preparePickedPhoto) {
            ReaderBackgroundPhotoPicker { result in
                pickedPhoto = result
                importingPhoto = false
            }
        }
        .premiumPaywallSheet(feature: $paywallFeature)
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
                guard let themeToDelete = pendingDeleteTheme else { return }
                pendingDeleteTheme = nil
                pendingDeleteReport = nil
                do {
                    try library.deleteThemeClearingReferences(themeToDelete)
                } catch {
                    onError?(error.localizedDescription)
                }
            }
        } message: {
            Text(pendingDeleteReport?.confirmationMessage(themeTitle: pendingDeleteTheme?.title ?? "") ?? "")
        }
        .onDisappear { importTask?.cancel() }
    }

    private var options: [Item] {
        switch currentTab {
        case .paper: return papers
        case .plain: return colorThemes
        case .mine: return imported
        }
    }

    private func isSelected(_ item: Item) -> Bool {
        switch item.kind {
        case .colorTheme(let theme):
            // 同色调走当前模式主题槽（无壁纸时按配色主题比对）；另一明暗走日夜共用壁纸槽（与壁纸索引比对）。
            if selectedWallpaperIndex == theme.storageIndex { return true }
            return selectedWallpaperIndex == nil && selectedColorThemeIndex == theme.storageIndex
        case .wallpaper(let wallpaper):
            return selectedWallpaperIndex == wallpaper.storageIndex
        }
    }

    private func select(_ item: Item) {
        switch item.kind {
        case .colorTheme(let theme): onSelectColorTheme(theme)
        case .wallpaper(let wallpaper): onSelectWallpaper(wallpaper)
        }
    }

    @ViewBuilder
    private func swatch(_ item: Item) -> some View {
        let on = isSelected(item)
        let customTheme = item.importedTheme
        Button { select(item) } label: {
            VStack(spacing: 6) {
                ZStack {
                    item.option.fallbackBackgroundColor
                    ReaderThemeTextureView(theme: item.option, isThumbnail: true)
                        .opacity(item.option.effectiveImageOpacity)
                    Text("文")
                        .dengxiaChromeTitle(size: 20, bold: true)
                        .foregroundStyle(item.option.textColor)
                }
                .aspectRatio(3 / 4, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5))
                .padding(2.5)
                .overlay(alignment: .topLeading) {
                    ReaderWallpaperBadge(isRequired: item.requiresPro)
                }
                .overlay(RoundedRectangle(cornerRadius: 12.5, style: .continuous)
                    .strokeBorder(on ? ReaderSettingsStyle.accent : .clear, lineWidth: 2))
                .overlay(alignment: .topTrailing) {
                    if on {
                        Image(systemName: "checkmark")
                            .appChromeFont(size: 9, weight: .heavy)
                            .foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(ReaderSettingsStyle.accent))
                            .offset(x: -6, y: 6)
                    }
                }
                Text(item.title)
                    .appChromeFont(size: 12, weight: on ? .semibold : .regular)
                    .foregroundStyle(ReadingChromeStyle.onChrome(on ? 1 : 0.66))
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("reader.wallpaper.option.\(item.storageIndex)")
        .accessibilityLabel("\(item.title)背景")
        .accessibilityAddTraits(on ? .isSelected : [])
        .contextMenu {
            if let customTheme {
                Button("删除", role: .destructive) {
                    requestDeleteTheme(customTheme)
                }
            }
        }
    }

    private var addTile: some View {
        Button {
            showsImportChoices = true
        } label: {
            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(ReadingChromeStyle.onChrome(0.25), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .overlay(Image(systemName: "plus").font(.system(size: 18, weight: .light))
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.6)))
                    .padding(2.5)
                    .overlay(alignment: .topLeading) { ReaderWallpaperBadge() }
                Text("添加").appChromeFont(size: 12).foregroundStyle(ReadingChromeStyle.onChrome(0.66))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("添加背景图片")
    }

    private func selectImportedTheme(_ theme: ReaderImportedTheme) {
        switch library.customThemeTarget(for: theme) {
        case .wallpaper(let wallpaper):
            onSelectWallpaper(wallpaper)
        case .colorTheme(let palette):
            onSelectColorTheme(palette)
        case .none:
            break
        }
    }

    private func requestDeleteTheme(_ theme: ReaderImportedTheme) {
        let selectedIndex = selectedColorThemeIndex ?? selectedWallpaperIndex
        let report = library.themeReferences(for: theme, selectedIndex: selectedIndex)
        if report.isReferenced {
            pendingDeleteTheme = theme
            pendingDeleteReport = report
        } else {
            do {
                try library.deleteTheme(theme, selectedIndex: selectedIndex ?? 0)
            } catch {
                onError?(error.localizedDescription)
            }
        }
    }

    private func performImportAction(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        importTask = Task {
            defer { busy = false }
            do {
                try Task.checkCancellation()
                try await action()
            } catch is CancellationError {
            } catch let required as PremiumRequiredError {
                paywallFeature = required.feature
            } catch {
                onError?(error.localizedDescription)
            }
        }
    }

    private func beginPhotoImport() {
        guard !importingPhoto, !importingFile else { return }
        performImportAction {
            try await library.requireWallpaperAccess()
            importingPhoto = true
        }
    }

    private func beginFileImport() {
        guard !importingFile, !importingPhoto else { return }
        performImportAction {
            try await library.requireWallpaperAccess()
            importingFile = true
        }
    }

    private func preparePickedPhoto() {
        guard let result = pickedPhoto else { return }
        pickedPhoto = nil
        performImportAction {
            let data = try result.get()
            let theme = try await library.addTheme(title: String(localized: "导入的背景"), imageData: data)
            selectImportedTheme(theme)
        }
    }

    private func receiveFile(_ result: Result<URL, Error>, action: @escaping @MainActor (URL) async throws -> Void) {
        switch result {
        case .success(let url):
            performImportAction { try await action(url) }
        case .failure(let error):
            onError?(error.localizedDescription)
        }
    }
}
