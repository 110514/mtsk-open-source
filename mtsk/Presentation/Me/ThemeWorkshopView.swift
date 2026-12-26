import SwiftUI
import UIKit

enum ThemeGallerySample: String, CaseIterable {
    case pine, plum, coast

    var title: String {
        switch self {
        case .pine: return "松间"
        case .plum: return "梅笺"
        case .coast: return "海盐"
        }
    }

    var summary: String {
        switch self {
        case .pine: return "松绿与暖白 · 经典目录"
        case .plum: return "胭脂与浅杏 · 精选首页"
        case .coast: return "海蓝与雾灰 · 书架续读卡"
        }
    }

    var colors: [(role: AppSkinColorRole, light: String, dark: String)] {
        let accent: (String, String)
        let canvas: (String, String)
        let surface: (String, String)
        switch self {
        case .pine:
            accent = ("#28644E", "#91D9B0")
            canvas = ("#EFF3E9", "#15241E")
            surface = ("#FFFEF6", "#23372E")
        case .plum:
            accent = ("#A13B53", "#F6A5B2")
            canvas = ("#F8EDE6", "#2A1B21")
            surface = ("#FFFBF5", "#402730")
        case .coast:
            accent = ("#235E8F", "#91C9FE")
            canvas = ("#EAF2F8", "#111F2C")
            surface = ("#FAFCFF", "#223348")
        }
        return [(.inkAccent, accent.0, accent.1), (.inkCanvas, canvas.0, canvas.1),
                (.inkSurface, surface.0, surface.1)]
    }

    func makeDraft() throws -> ThemeDraft {
        var draft = try ThemeDraft(data: ThemeDraft.builtinManifest(.refined), copy: true)
        draft.setMetadata("name", title)
        draft.setMetadata("description", summary)
        for color in colors {
            draft.set("colors", color.role.name, ["light": color.light, "dark": color.dark])
        }
        switch self {
        case .pine: draft.set("layout", "catalog", "classic")
        case .plum: draft.set("presentationDefaults", "discoverDisplayMode", "curated")
        case .coast: draft.set("presentationDefaults", "showsBookshelfResumeCard", true)
        }
        return draft
    }
}

struct ThemeGallerySampleRow: View {
    let sample: ThemeGallerySample
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: -7) {
                ForEach(sample.colors, id: \.role) { color in
                    Circle()
                        .fill(Color(uiColor: ThemeManifest.parseHex(scheme == .dark ? color.dark : color.light)?.uiColor ?? .clear))
                        .frame(width: 23, height: 23)
                        .overlay(Circle().stroke(Color.primary.opacity(0.12)))
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(sample.title).font(.headline)
                Text(sample.summary).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}

/// 目录返回方向设置的目标主题项（内置主题、已安装主题或尚未保存的新作品草稿）。
struct ThemeCatalogDirectionTarget: Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    let isBuiltin: Bool
    let isUnsavedDraft: Bool
}

/// 主题工坊内「目录返回方向」本机偏好的目标解析与状态辅助，便于视图复用与单测覆盖。
enum ThemeWorkshopCatalogDirectionModel {
    static func defaultTargetID(draft: ThemeDraft, currentTheme: AppTheme) -> String {
        if let originalID = draft.originalID {
            return ReaderCatalogDismissDirectionPreference.normalizedThemeID(originalID)
        }
        if let presetID = draft.fields["preset"] as? String,
           let builtin = AppTheme.builtin(id: presetID) {
            return builtin.id
        }
        return ReaderCatalogDismissDirectionPreference.normalizedThemeID(currentTheme.id)
    }

    static func targets(
        draft: ThemeDraft,
        currentTheme: AppTheme,
        installed: [ThemeLibrary.Entry]
    ) -> [ThemeCatalogDirectionTarget] {
        var list: [ThemeCatalogDirectionTarget] = []
        var seen = Set<String>()

        func append(_ item: ThemeCatalogDirectionTarget) {
            if seen.insert(item.id).inserted {
                list.append(item)
            }
        }

        if let originalID = draft.originalID {
            let normalized = ReaderCatalogDismissDirectionPreference.normalizedThemeID(originalID)
            let rawName = (draft.fields["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (rawName?.isEmpty == false ? rawName! : normalized)
            append(ThemeCatalogDirectionTarget(
                id: normalized,
                title: title,
                isBuiltin: AppTheme.builtin(id: normalized) != nil,
                isUnsavedDraft: false
            ))
        }

        for builtin in AppTheme.builtins {
            let suffix = builtin.id == currentTheme.id ? "（内置 · 当前）" : "（内置）"
            append(ThemeCatalogDirectionTarget(
                id: builtin.id,
                title: builtin.title + suffix,
                isBuiltin: true,
                isUnsavedDraft: false
            ))
        }

        for entry in installed where entry.isUsable {
            let normalized = ReaderCatalogDismissDirectionPreference.normalizedThemeID(entry.id)
            let suffix = normalized == currentTheme.id ? "（当前）" : ""
            append(ThemeCatalogDirectionTarget(
                id: normalized,
                title: entry.title + suffix,
                isBuiltin: false,
                isUnsavedDraft: false
            ))
        }

        if draft.originalID == nil {
            let normalized = ReaderCatalogDismissDirectionPreference.normalizedThemeID(draft.id)
            let rawName = (draft.fields["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (rawName?.isEmpty == false ? "\(rawName!)（保存后生效）" : "当前新作品（保存后生效）")
            append(ThemeCatalogDirectionTarget(
                id: normalized,
                title: title,
                isBuiltin: false,
                isUnsavedDraft: true
            ))
        }

        return list
    }

    static func resolvedDirection(
        for target: ThemeCatalogDirectionTarget,
        pendingDraftDirection: ReaderCatalogDismissDirection?,
        in defaults: UserDefaults = .standard
    ) -> ReaderCatalogDismissDirection {
        if target.isUnsavedDraft {
            return pendingDraftDirection ?? .defaultDirection
        }
        return ReaderCatalogDismissDirectionPreference.resolved(forThemeID: target.id, in: defaults)
    }

    static func hasCustomDirection(
        for target: ThemeCatalogDirectionTarget,
        pendingDraftDirection: ReaderCatalogDismissDirection?,
        in defaults: UserDefaults = .standard
    ) -> Bool {
        if target.isUnsavedDraft {
            return pendingDraftDirection != nil
        }
        return ReaderCatalogDismissDirectionPreference.hasCustomDirection(forThemeID: target.id, in: defaults)
    }
}

/// 表单和预览都使用独立清单，保存前不切换 App 的全局外观。
struct ThemeWorkshopView: View {
    @ObservedObject var store: AppSkinStore
    @State var draft: ThemeDraft
    private let directionDefaults: UserDefaults
    @Environment(\.dismiss) private var dismiss
    @State private var editingDark = false
    @State private var confirmsUpdate = false
    @State private var saving = false
    @State private var errorMessage: String?
    @State private var paywall: PremiumFeature?
    @State private var copied = false
    @State private var selectedDirectionTargetID: String?
    @State private var pendingDraftDirection: ReaderCatalogDismissDirection?
    @State private var directionRevision = 0
    @State private var directionPreviewTrigger = 0

    init(store: AppSkinStore, draft: ThemeDraft, directionDefaults: UserDefaults = .standard) {
        _store = ObservedObject(wrappedValue: store)
        _draft = State(initialValue: draft)
        self.directionDefaults = directionDefaults
    }

    var body: some View {
        CompatibleNavigationRoot {
            Form {
                if let preview = try? draft.preview() {
                    Section {
                        ThemePreviewPair(theme: preview, radius: preview.tokens.largeRadius)
                            .listRowBackground(Color.clear)
                    } footer: {
                        Text("浅色与深色配色示意。具体排版与按钮以实际页面为准。")
                    }
                    colorSection(preview)
                    layoutSection(preview)
                }
                Section("作品信息") {
                    TextField("名称（最多 40 字）", text: metadata("name"))
                        .accessibilityIdentifier("theme.editor.name")
                    TextField("作者（选填）", text: metadata("author"))
                    TextField("版本，例如 1.0.0", text: metadata("version"))
                    TextField("简介（选填）", text: metadata("description"))
                    Text(draft.id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Section {
                    Button {
                        do {
                            let data = try draft.candidate().manifestData
                            UIPasteboard.general.string = Self.aiInstructions + "\n" + String(decoding: data, as: UTF8.self)
                            copied = true
                        } catch { errorMessage = error.localizedDescription }
                    } label: {
                        Label(copied ? "已复制说明与 JSON" : "复制给 AI 修改", systemImage: "doc.on.clipboard")
                    }
                } footer: {
                    Text("复制后可在电脑上粘贴给 AI。修改后将 JSON 存为 UTF-8 文件，传回手机导入。更换 id 可保留原件。")
                }
            }
            .appSettingsSurface()
            .navigationTitle(draft.originalID == nil ? "创作主题" : "编辑主题")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if draft.originalID != nil { confirmsUpdate = true }
                        else { save() }
                    }
                    .accessibilityIdentifier("theme.editor.save")
                }
            }
            .disabled(saving)
            .onChange(of: draft.fields as NSDictionary) { _ in copied = false }
            .confirmationDialog(store.theme.id == draft.id ? "保存将替换并立即应用当前主题" : "保存将更新原主题",
                                isPresented: $confirmsUpdate, titleVisibility: .visible) {
                Button("确认更新") { save() }
                Button("另存为副本") { save(copy: true) }
                Button("取消", role: .cancel) {}
            }
            .alert("无法完成操作", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(errorMessage ?? "") }
            .premiumPaywallSheet(feature: $paywall) { _ in save() }
        }
        .interactiveDismissDisabled()
    }

    private func metadata(_ key: String) -> Binding<String> {
        Binding(get: { draft.fields[key] as? String ?? "" },
                set: { draft.setMetadata(key, $0) })
    }

    private func colorSection(_ theme: AppTheme) -> some View {
        Section {
            Picker("编辑配色", selection: $editingDark) {
                Text("浅色").tag(false)
                Text("深色").tag(true)
            }
            .pickerStyle(.segmented)
            colorPicker("页面底色", theme: theme, role: .pageCanvas, related: [.inkCanvas, .groupedCanvas])
            colorPicker("卡片底色", theme: theme, role: .cardSurface, related: [.inkSurface])
            colorPicker("主要文字", theme: theme, role: .primaryText, related: [.inkText, .primaryStyle, .labelText])
            colorPicker("次要文字", theme: theme, role: .secondaryText, related: [.inkTextSecondary, .secondaryStyle, .secondaryLabelText])
            colorPicker("强调色", theme: theme, role: .inkAccent, related: [.appTint, .chromeAccent])
            ColorPicker("经典阅读按钮 · 明暗共用", selection: Binding(
                get: { theme.tokens.readerAccent.color },
                set: { draft.set("tokens", "readerAccent", Self.hex(UIColor($0))) }
            ), supportsOpacity: false)
            Stepper("大卡片圆角 \(Int(theme.tokens.largeRadius)) pt", value: Binding(
                get: { Int(theme.tokens.largeRadius) },
                set: { draft.set("tokens", "largeRadius", $0) }
            ), in: 0...40)
        } header: { Text("配色与样式") }
    }

    private func colorPicker(_ title: String, theme: AppTheme, role: AppSkinColorRole,
                             related: [AppSkinColorRole]) -> some View {
        let light = UITraitCollection(userInterfaceStyle: .light)
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        return ColorPicker(title, selection: Binding(
            get: { Color(uiColor: theme.palette.ui(role).resolvedColor(with: editingDark ? dark : light)) },
            set: { color in
                let hex = Self.hex(UIColor(color))
                for key in [role] + related {
                    let previous = theme.palette.optional(key) == nil ? UIColor.systemBlue : theme.palette.ui(key)
                    let pair = ["light": editingDark ? Self.hex(previous.resolvedColor(with: light)) : hex,
                                "dark": editingDark ? hex : Self.hex(previous.resolvedColor(with: dark))]
                    draft.set("colors", key.name, pair)
                }
            }
        ), supportsOpacity: false)
    }

    private static func hex(_ color: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        let bytes = [r, g, b, a].map { Int((min(1, max(0, $0)) * 255).rounded()) }
        return "#" + bytes.map { String(format: "%02X", $0) }.joined()
    }

    private func layoutSection(_ theme: AppTheme) -> some View {
        Section {
            layoutPicker("书架封面", "shelfCover", theme.layout.shelfCover)
            layoutPicker("发现页", "discoverTabs", theme.layout.discoverTabs)
            layoutPicker("书籍详情", "bookDetail", theme.layout.bookDetail)
            layoutPicker("目录", "catalog", theme.layout.catalog)
            if draft.schema == 2 {
                VStack(alignment: .leading, spacing: 8) {
                    Text("详情按钮 · 点按向左移").font(.subheadline)
                    HStack {
                        ForEach(theme.detailActionOrder, id: \.rawValue) { action in
                            Button(action.title) { draft.moveActionLeft(action, in: theme.detailActionOrder) }
                                .buttonStyle(.bordered)
                                .disabled(action == theme.detailActionOrder.first)
                        }
                    }
                }
                Picker("发现默认模式", selection: Binding(
                    get: { theme.presentationDefaults.discoverDisplayMode.rawValue },
                    set: { draft.set("presentationDefaults", "discoverDisplayMode", $0) }
                )) {
                    Text("列表").tag("list")
                    Text("精选").tag("curated")
                }
                Toggle("默认显示续读卡", isOn: Binding(
                    get: { theme.presentationDefaults.showsBookshelfResumeCard },
                    set: { draft.set("presentationDefaults", "showsBookshelfResumeCard", $0) }
                ))
                Toggle("书架顶部显示排序", isOn: Binding(
                    get: { theme.presentationDefaults.bookshelfSortPlacement == .header },
                    set: { draft.set("presentationDefaults", "bookshelfSortPlacement", $0 ? "header" : "settingsOnly") }
                ))
            }
            catalogDismissDirectionControls(fallbackPreviewTheme: theme)
        } header: { Text("页面组合") }
        footer: {
            Text(draft.schema == 2
                 ? "更换详情模板会恢复其默认按钮顺序。发现模式与续读卡仅在用户选择跟随主题时生效。目录返回方向按主题仅保存于本机，修改内置主题即时生效、无需另存副本，也不写入主题包。"
                 : "编辑原件保留 V1 格式。复制并编辑可使用 V2 模板与首页默认设置。目录返回方向按主题仅保存于本机，修改内置主题即时生效、无需另存副本，也不写入主题包。")
        }
    }

    @ViewBuilder
    private func catalogDismissDirectionControls(fallbackPreviewTheme: AppTheme) -> some View {
        let _ = directionRevision
        let targets = ThemeWorkshopCatalogDirectionModel.targets(
            draft: draft,
            currentTheme: store.theme,
            installed: store.installed
        )
        let effectiveTargetID = selectedDirectionTargetID
            ?? ThemeWorkshopCatalogDirectionModel.defaultTargetID(
                draft: draft,
                currentTheme: store.theme
            )
        let activeTarget = targets.first { $0.id == effectiveTargetID }
            ?? targets.first
            ?? ThemeCatalogDirectionTarget(
                id: store.theme.id,
                title: store.theme.title,
                isBuiltin: store.theme.isBuiltin,
                isUnsavedDraft: false
            )
        let selectedDirection = ThemeWorkshopCatalogDirectionModel.resolvedDirection(
            for: activeTarget,
            pendingDraftDirection: pendingDraftDirection,
            in: directionDefaults
        )
        let hasCustom = ThemeWorkshopCatalogDirectionModel.hasCustomDirection(
            for: activeTarget,
            pendingDraftDirection: pendingDraftDirection,
            in: directionDefaults
        )
        let previewTheme = previewThemeForDirectionTarget(activeTarget, fallback: fallbackPreviewTheme)
        let legacyConflict = legacyDirectionConflict(for: activeTarget)

        Picker("方向生效主题", selection: Binding(
            get: { activeTarget.id },
            set: { newID in
                guard newID != activeTarget.id else { return }
                selectedDirectionTargetID = newID
                directionPreviewTrigger += 1
            }
        )) {
            ForEach(targets) { target in
                Text(target.title).tag(target.id)
            }
        }
        .accessibilityIdentifier("theme.workshop.catalogDismissDirection.target")

        Picker("目录返回方向", selection: Binding(
            get: { selectedDirection },
            set: { newDirection in
                applyCatalogDismissDirection(newDirection, to: activeTarget)
            }
        )) {
            ForEach(ReaderCatalogDismissDirection.allCases) { direction in
                Text(direction.title).tag(direction)
            }
        }
        .accessibilityIdentifier("theme.workshop.catalogDismissDirection")

        ThemeCatalogDirectionPreview(
            theme: previewTheme,
            direction: selectedDirection,
            trigger: directionPreviewTrigger
        )

        HStack {
            Text(hasCustom ? "已为该主题保存本机方向" : "当前使用默认方向（向右）")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Button("恢复默认") {
                resetCatalogDismissDirection(for: activeTarget)
            }
            .buttonStyle(.borderless)
            .disabled(!hasCustom && selectedDirection == .defaultDirection)
            .accessibilityIdentifier("theme.workshop.catalogDismissDirection.reset")
        }

        if let legacyConflict {
            Label(legacyConflict.message, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("theme.workshop.catalogDismissDirection.legacyConflict")
        }
    }

    private func previewThemeForDirectionTarget(
        _ target: ThemeCatalogDirectionTarget,
        fallback: AppTheme
    ) -> AppTheme {
        if let builtin = AppTheme.builtin(id: target.id) {
            return builtin
        }
        if !target.isUnsavedDraft, let installed = store.installedTheme(id: target.id) {
            return installed
        }
        return fallback
    }

    private func legacyDirectionConflict(
        for target: ThemeCatalogDirectionTarget
    ) -> ReaderCatalogDismissDirectionPreference.LegacyConflict? {
        guard !target.isBuiltin, !target.isUnsavedDraft else { return nil }
        let rawManifestData: Data?
        if let installed = store.installedTheme(id: target.id) {
            rawManifestData = try? store.sourceManifest(for: installed)
        } else if target.id == draft.originalID {
            rawManifestData = try? draft.data()
        } else {
            rawManifestData = nil
        }
        return ReaderCatalogDismissDirectionPreference.resolve(
            forThemeID: target.id,
            in: directionDefaults,
            rawManifestData: rawManifestData
        ).legacyConflict
    }

    private func applyCatalogDismissDirection(
        _ direction: ReaderCatalogDismissDirection,
        to target: ThemeCatalogDirectionTarget
    ) {
        if target.isUnsavedDraft {
            pendingDraftDirection = direction
        } else {
            ReaderCatalogDismissDirectionPreference.set(
                direction,
                forThemeID: target.id,
                in: directionDefaults
            )
            directionRevision += 1
        }
        AppHaptics.selection()
        directionPreviewTrigger += 1
    }

    private func resetCatalogDismissDirection(for target: ThemeCatalogDirectionTarget) {
        if target.isUnsavedDraft {
            pendingDraftDirection = nil
        } else {
            ReaderCatalogDismissDirectionPreference.reset(
                forThemeID: target.id,
                in: directionDefaults
            )
            directionRevision += 1
        }
        AppHaptics.selection()
        directionPreviewTrigger += 1
    }

    private func layoutPicker(_ title: String, _ key: String, _ selected: AppSkinVariant) -> some View {
        Picker(title, selection: Binding(
            get: { selected.rawValue },
            set: { draft.set("layout", key, $0) }
        )) {
            ForEach(ThemeManifest.variants(for: key, schema: draft.schema), id: \.rawValue) { variant in
                switch variant {
                case .classic: Text("经典").tag(variant.rawValue)
                case .ink: Text("纸墨").tag(variant.rawValue)
                case .dengxia: Text("灯下").tag(variant.rawValue)
                case .yelan: Text("夜阑").tag(variant.rawValue)
                }
            }
        }
    }

    private func save(copy: Bool = false) {
        guard !saving else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                let source = copy ? try ThemeDraft(data: draft.data(), copy: true) : draft
                try await store.installResolved(source.candidate(), activate: false)
                if !copy, draft.originalID == nil, let pendingDraftDirection {
                    ReaderCatalogDismissDirectionPreference.set(
                        pendingDraftDirection,
                        forThemeID: source.id,
                        in: directionDefaults
                    )
                }
                AppHaptics.success()
                dismiss()
            } catch {
                if let feature = error.premiumRequiredFeature { paywall = feature }
                else { errorMessage = error.localizedDescription }
            }
        }
    }

    private static let aiInstructions = """
    请修改下面的红笺墨语界面主题，只返回一个合法 JSON 对象。保持协议版本与 base，保留未要求修改的字段。
    新作品请改 id（3–64 位小写字母、数字、点、短横线或下划线，首位字母或数字，禁用 builtin. 前缀）。
    colors 里 inkAccent、inkCanvas、inkSurface、inkText 可用 #RRGGBB 或 light/dark 成对值。同步修改已有的对应显式色值。
    layout 的 bookDetail、shelfCover、discoverTabs 支持 classic/ink，V2 还支持 dengxia/yelan，catalog 在 V2 只额外支持 dengxia。
    V2 的 version 用三段数字。presentationDefaults 仅支持 discoverDisplayMode(list/curated)、showsBookshelfResumeCard(布尔)、bookshelfSortPlacement(header/settingsOnly)。
    V2 可用 components.detailActions.order 重排 startReading、toggleBookshelf，纸墨和夜阑详情还须包含 catalog。每项各一次，更换详情模板时可删除 components 恢复默认顺序。
    不添加脚本、图片路径或未支持的字段。以下是主题数据。
    """
}

/// 目录返回方向即时开合示意卡片：切换方向或点击「演示开合」时立即演示退出与打开路径。
private struct ThemeCatalogDirectionPreview: View {
    let theme: AppTheme
    let direction: ReaderCatalogDismissDirection
    let trigger: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isCatalogVisible = true
    @State private var previewTask: Task<Void, Never>?

    private let previewSize = CGSize(width: 124, height: 78)

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                // 底层正文纸面
                VStack(alignment: .leading, spacing: 5) {
                    Capsule().fill(theme.swatchText.opacity(0.65)).frame(width: 46, height: 4)
                    Capsule().fill(theme.swatchSecondaryText.opacity(0.45)).frame(width: 84, height: 3)
                    Capsule().fill(theme.swatchSecondaryText.opacity(0.45)).frame(width: 72, height: 3)
                    Capsule().fill(theme.swatchSecondaryText.opacity(0.45)).frame(width: 78, height: 3)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .frame(width: previewSize.width, height: previewSize.height, alignment: .topLeading)
                .background(theme.swatchCanvas)

                // 底层微暗遮罩（随目录退出淡出）
                Color.black
                    .opacity(isCatalogVisible ? 0.105 : 0)
                    .allowsHitTesting(false)

                // 上层目录页
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Image(systemName: direction.symbolName)
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(theme.swatchAccent)
                        Capsule().fill(theme.swatchText.opacity(0.85)).frame(width: 34, height: 4)
                        Spacer(minLength: 0)
                    }
                    Divider().opacity(0.3)
                    ForEach(0..<3, id: \.self) { index in
                        HStack(spacing: 4) {
                            Circle()
                                .fill(index == 1 ? theme.swatchAccent : theme.swatchSecondaryText.opacity(0.45))
                                .frame(width: 4, height: 4)
                            Capsule()
                                .fill(index == 1 ? theme.swatchAccent : theme.swatchText.opacity(0.7))
                                .frame(width: index == 1 ? 56 : 44, height: 3.5)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(9)
                .frame(width: previewSize.width, height: previewSize.height, alignment: .topLeading)
                .background(theme.swatchSurface)
                .offset(x: catalogOffset.width, y: catalogOffset.height)
                .opacity(reduceMotion ? (isCatalogVisible ? 1 : 0) : 1)
            }
            .frame(width: previewSize.width, height: previewSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            )
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Label(direction.title, systemImage: direction.symbolName)
                    .font(.subheadline.weight(.medium))
                Text(direction.previewSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("演示开合") {
                    replayPreview()
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityLabel("演示目录开合方向")
                .accessibilityValue(direction.previewSummary)
                .accessibilityIdentifier("theme.workshop.catalogDismissDirection.preview")
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .onChange(of: trigger) { _ in
            replayPreview()
        }
        .onDisappear {
            previewTask?.cancel()
            previewTask = nil
        }
    }

    private var catalogOffset: CGSize {
        guard !reduceMotion, !isCatalogVisible else { return .zero }
        switch direction {
        case .right: return CGSize(width: previewSize.width, height: 0)
        case .left: return CGSize(width: -previewSize.width, height: 0)
        case .up: return CGSize(width: 0, height: -previewSize.height)
        case .down: return CGSize(width: 0, height: previewSize.height)
        }
    }

    private func replayPreview() {
        previewTask?.cancel()
        previewTask = Task { @MainActor in
            isCatalogVisible = true
            withAnimation(AppMotion.panel(reduceMotion: reduceMotion)) {
                isCatalogVisible = false
            }
            try? await Task.sleep(nanoseconds: 420_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(AppMotion.panel(reduceMotion: reduceMotion)) {
                isCatalogVisible = true
            }
        }
    }
}
