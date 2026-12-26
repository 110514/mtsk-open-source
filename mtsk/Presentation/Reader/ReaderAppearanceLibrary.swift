import CoreText
import CryptoKit
import ImageIO
import SwiftUI
import UIKit

enum ReaderBackgroundStyle: Int, Codable, CaseIterable, Identifiable {
    case fill = 0, stretch = 1, tile = 2
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .fill: return "等比例铺满"
        case .stretch: return "拉伸铺满"
        case .tile: return "平铺"
        }
    }
}

struct ReaderImportedFont: Codable, Identifiable, Equatable {
    let id: UUID
    let title: String
    let fileName: String
    let postScriptName: String
    var option: ReaderFontOption {
        .init(title: title, fontName: postScriptName, detail: "已导入", previewImage: nil)
    }
}

struct ReaderImportedTheme: Codable, Identifiable, Equatable {
    let id: UUID
    let storageIndex: Int
    var title: String
    var imageFileName: String?
    var bundledImageName: String?
    var style: ReaderBackgroundStyle
    var backgroundHex: String
    var textHex: String
    var secondaryHex: String
    /// 背景图浓度；旧清单里没有这个字段，解码为 nil（按主题明暗取默认）。
    var imageOpacity: Double?

    var option: ReaderThemeOption {
        let background = ReaderAppearanceColor.uiColor(backgroundHex)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        background.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return ReaderThemeOption(
            id: id.uuidString, title: title,
            textColor: Color(uiColor: ReaderAppearanceColor.uiColor(textHex)),
            subTextColor: Color(uiColor: ReaderAppearanceColor.uiColor(secondaryHex)),
            fallbackBackgroundColor: Color(uiColor: background),
            isDark: red * 0.2126 + green * 0.7152 + blue * 0.0722 < 0.4,
            storageIndex: storageIndex, shouldTileImage: style == .tile,
            customImageFileName: imageFileName, customBundledImageName: bundledImageName,
            backgroundStyle: style, isCustom: true, imageOpacity: imageOpacity
        )
    }
}

enum ReaderAppearanceError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): return message }
    }
}

struct ReaderThemeReferenceReport: Equatable, Sendable {
    let storageIndex: Int
    let usesDefaultTheme: Bool
    let usesGlobalDay: Bool
    let usesGlobalNight: Bool
    let bookDayIDs: [String]
    let bookNightIDs: [String]
    var usesDefaultWallpaper: Bool = false
    var usesGlobalWallpaper: Bool = false
    var bookWallpaperIDs: [String] = []

    var isReferenced: Bool {
        usesDefaultTheme || usesGlobalDay || usesGlobalNight
            || !bookDayIDs.isEmpty || !bookNightIDs.isEmpty
            || usesDefaultWallpaper || usesGlobalWallpaper || !bookWallpaperIDs.isEmpty
    }

    var affectedBookIDs: [String] {
        Array(Set(bookDayIDs).union(bookNightIDs).union(bookWallpaperIDs)).sorted()
    }

    func referenceDescriptions(bookTitleResolver: ((String) -> String?)? = nil) -> [String] {
        var items: [String] = []
        if usesDefaultTheme {
            items.append(String(localized: "默认背景"))
        }
        if usesGlobalDay {
            items.append(String(localized: "全局白天方案"))
        }
        if usesGlobalNight {
            items.append(String(localized: "全局夜间方案"))
        }
        if usesDefaultWallpaper {
            items.append(String(localized: "默认壁纸"))
        }
        if usesGlobalWallpaper {
            items.append(String(localized: "全局方案壁纸"))
        }
        let books = Array(Set(bookDayIDs).union(bookNightIDs)).sorted()
        if !books.isEmpty {
            let resolvedNames: [String] = books.compactMap { bookID in
                guard let title = bookTitleResolver?(bookID)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !title.isEmpty else { return nil }
                return "《\(title)》"
            }
            let variantNote: String
            if !bookDayIDs.isEmpty && !bookNightIDs.isEmpty {
                variantNote = "白天/夜间"
            } else if !bookDayIDs.isEmpty {
                variantNote = "白天"
            } else {
                variantNote = "夜间"
            }
            if !resolvedNames.isEmpty {
                let preview = resolvedNames.prefix(3).joined(separator: "、")
                let needsCountSuffix = resolvedNames.count > 3 || resolvedNames.count < books.count
                let suffix = needsCountSuffix ? "等 \(books.count) 本书" : ""
                items.append("单书\(variantNote)方案（\(preview)\(suffix)）")
            } else {
                items.append("单书\(variantNote)方案（共 \(books.count) 本书）")
            }
        }
        if !bookWallpaperIDs.isEmpty {
            let wallpaperBooks = bookWallpaperIDs.sorted()
            let resolvedNames: [String] = wallpaperBooks.compactMap { bookID in
                guard let title = bookTitleResolver?(bookID)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !title.isEmpty else { return nil }
                return "《\(title)》"
            }
            if !resolvedNames.isEmpty {
                let preview = resolvedNames.prefix(3).joined(separator: "、")
                let needsCountSuffix = resolvedNames.count > 3 || resolvedNames.count < wallpaperBooks.count
                let suffix = needsCountSuffix ? "等 \(wallpaperBooks.count) 本书" : ""
                items.append("单书方案壁纸（\(preview)\(suffix)）")
            } else {
                items.append("单书方案壁纸（共 \(wallpaperBooks.count) 本书）")
            }
        }
        return items
    }

    func confirmationMessage(themeTitle: String, bookTitleResolver: ((String) -> String?)? = nil) -> String {
        let items = referenceDescriptions(bookTitleResolver: bookTitleResolver)
        let list = items.map { "• \($0)" }.joined(separator: "\n")
        return "「\(themeTitle)」正被以下阅读设置引用：\n\(list)\n\n删除后将恢复为默认背景，是否继续删除？"
    }
}

enum ReaderAppearanceColor {
    static func normalized(_ value: String) throws -> String {
        var hex = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "").uppercased()
        // 三位简写（如 FA0）按 CSS 习惯展开为 FFAA00。
        if hex.count == 3, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            hex = hex.map { "\($0)\($0)" }.joined()
        }
        guard hex.count == 6, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw ReaderAppearanceError.invalid("颜色请输入六位十六进制值，例如 FFFFFF（也可输入三位简写，如 FFF）。")
        }
        return hex
    }

    static func uiColor(_ hex: String) -> UIColor {
        let value = UInt32(hex, radix: 16) ?? 0
        return UIColor(red: CGFloat((value >> 16) & 255) / 255,
                       green: CGFloat((value >> 8) & 255) / 255,
                       blue: CGFloat(value & 255) / 255, alpha: 1)
    }

    /// 与 `ReaderImportedTheme.option` 相同的明暗判断（相对亮度 < 0.4 视为深色）。
    static func isDark(_ hex: String) -> Bool {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        uiColor(hex).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return red * 0.2126 + green * 0.7152 + blue * 0.0722 < 0.4
    }

    /// 把 `top` 以 `opacity` 叠在不透明的 `bottom` 上（与 `blend(_:over:opacity:)` 对图片的混合一致），返回不透明结果。
    static func composite(_ top: Color, over bottom: Color, opacity: Double) -> Color {
        func components(_ color: UIColor) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if color.getRed(&r, green: &g, blue: &b, alpha: &a) { return (r, g, b, a) }
            var white: CGFloat = 0
            if color.getWhite(&white, alpha: &a) { return (white, white, white, a) }
            return (0, 0, 0, 1)
        }
        let topColor = components(UIColor(top))
        let bottomColor = components(UIColor(bottom))
        let alpha = CGFloat(min(max(opacity, 0), 1)) * topColor.a
        return Color(uiColor: UIColor(
            red: topColor.r * alpha + bottomColor.r * (1 - alpha),
            green: topColor.g * alpha + bottomColor.g * (1 - alpha),
            blue: topColor.b * alpha + bottomColor.b * (1 - alpha),
            alpha: 1
        ))
    }

    static func hex(_ color: UIColor, over background: UIColor? = nil) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        if let background {
            var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
            background.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
            r = r * a + br * (1 - a)
            g = g * a + bg * (1 - a)
            b = b * a + bb * (1 - a)
        }
        return String(format: "%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }

    static func referenceColor(_ value: Any?, fallback: String) throws -> String {
        guard let value else { return fallback }
        if let text = value as? String {
            if text.isEmpty { return fallback }
            if !text.contains(",") { return try normalized(text) }
            let components = text.split(separator: ",", omittingEmptySubsequences: false)
            guard components.count == 3 else { throw ReaderAppearanceError.invalid("主题颜色格式无效。") }
            return try rgb(components.map { Double($0.trimmingCharacters(in: .whitespaces)) })
        }
        if let components = value as? [NSNumber], components.count == 3 {
            return try rgb(components.map { $0.doubleValue })
        }
        throw ReaderAppearanceError.invalid("主题颜色格式无效。")
    }

    private static func rgb(_ values: [Double?]) throws -> String {
        guard values.allSatisfy({ value in value.map { $0.isFinite && (0...255).contains($0) } ?? false }) else {
            throw ReaderAppearanceError.invalid("主题 RGB 颜色必须在 0 到 255 之间。")
        }
        return values.map { String(format: "%02X", Int($0!.rounded())) }.joined()
    }

    static func referenceRGB(_ hex: String) -> String {
        let value = UInt32(hex, radix: 16) ?? 0
        return "\((value >> 16) & 255),\((value >> 8) & 255),\(value & 255)"
    }
}

/// Files and their manifest live together. Selections retain the existing preference keys.
@MainActor
final class ReaderAppearanceLibrary: ObservableObject {
    static let shared = ReaderAppearanceLibrary()
    @Published private(set) var fonts: [ReaderImportedFont] = []
    @Published private(set) var themes: [ReaderImportedTheme] = []
    @Published private(set) var loadError: String?
    @Published private(set) var resourceWarnings: [String] = []
    private let directory: URL
    private let defaults: UserDefaults
    private let premiumGateOverride: PremiumGate?
    private var nextThemeIndex = -1
    private let imageCache = NSCache<NSString, UIImage>()
    private var importingFontNames: Set<String> = []

    private struct Manifest: Codable {
        var fonts: [ReaderImportedFont]
        var themes: [ReaderImportedTheme]
        var nextThemeIndex: Int
    }

    init(directory: URL? = nil, defaults: UserDefaults = .standard, premiumGate: PremiumGate? = nil) {
        self.defaults = defaults
        self.premiumGateOverride = premiumGate
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ReaderAppearance", isDirectory: true)
        imageCache.totalCostLimit = 32 * 1024 * 1024
        imageCache.countLimit = 24
        dimmedImageCache.totalCostLimit = 16 * 1024 * 1024
        dimmedImageCache.countLimit = 16
        do {
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
            let manifestURL = self.directory.appendingPathComponent("manifest.json")
            if FileManager.default.fileExists(atPath: manifestURL.path) {
                let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
                guard manifest.nextThemeIndex < 0,
                      Set(manifest.themes.map(\.storageIndex)).count == manifest.themes.count,
                      manifest.themes.allSatisfy({ $0.storageIndex < 0 && $0.storageIndex > manifest.nextThemeIndex }) else {
                    throw ReaderAppearanceError.invalid("主题资源索引损坏。")
                }
                // Never resolve paths supplied by a manifest outside this resource directory.
                for font in manifest.fonts { _ = try resourceURL(font.fileName) }
                for theme in manifest.themes {
                    if let name = theme.imageFileName { _ = try resourceURL(name) }
                    _ = try ReaderAppearanceColor.normalized(theme.backgroundHex)
                    _ = try ReaderAppearanceColor.normalized(theme.textHex)
                    _ = try ReaderAppearanceColor.normalized(theme.secondaryHex)
                }
                fonts = manifest.fonts
                themes = manifest.themes
                nextThemeIndex = manifest.nextThemeIndex
                for font in fonts {
                    do { try registerFont(at: resourceURL(font.fileName), expectedName: font.postScriptName) }
                    catch { resourceWarnings.append("\(font.title)：字体无法恢复，可切换字体后删除并重新导入。") }
                }
                for theme in themes {
                    if let name = theme.imageFileName, !FileManager.default.fileExists(atPath: try resourceURL(name).path) {
                        resourceWarnings.append("\(theme.title)：背景图片缺失，暂时使用背景颜色。")
                    }
                }
            }
        } catch { loadError = "阅读资源恢复失败：\(error.localizedDescription)" }
    }

    private var availablePresetFonts: [ReaderFontOption] {
        let importedNames = Set(fonts.map(\.postScriptName))
        // A preset name may become available only because its file was imported.
        // Keep it under the imported entry so it has one row and follows the font entitlement.
        return ReaderFontOption.presets.filter { $0.isAvailable && !importedNames.contains($0.fontName) }
    }

    /// 各处字体选择器只列出当前能加载的字体；导入的字体沿用 Pro 权益。
    var fontOptions: [ReaderFontOption] {
        let presets = availablePresetFonts
        if let gate = PremiumGate.current, !gate.allows(.customFonts) { return presets }
        return presets + fonts.map(\.option).filter(\.isAvailable)
    }

    /// 管理页保留已导入的记录，用户可以处理损坏或缺失的字体文件。
    var allFontOptions: [ReaderFontOption] { availablePresetFonts + fonts.map(\.option) }
    /// 旧版单索引入口（按内置预设 / 自定义记录还原外观），供迁移与既有调用方使用。
    func theme(for index: Int) -> ReaderThemeOption {
        themes.first(where: { $0.storageIndex == index })?.option ?? .option(forStorageIndex: index)
    }

    func customThemeID(for index: Int) -> String? {
        guard index < 0 else { return nil }
        return themes.first(where: { $0.storageIndex == index })?.id.uuidString
    }

    func importedTheme(matchingCustomThemeID rawID: String) -> ReaderImportedTheme? {
        let normalized = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        return themes.first(where: { $0.id.uuidString.lowercased() == normalized })
    }

    private var wallpaperGate: PremiumGate? { premiumGateOverride ?? PremiumGate.current }

    func requireWallpaperAccess() async throws {
        try Task.checkCancellation()
        try await wallpaperGate?.requireResolved(.readerWallpaper)
    }

    func requireThemeSelection(_ option: ReaderThemeOption) async throws {
        try Task.checkCancellation()
        if option.requiresProWallpaper {
            try await requireWallpaperAccess()
        }
    }

    // MARK: - 配色主题与壁纸（与明暗模式分离）

    /// 全部配色主题：内置纯色 / 纹理主题 + 导入的纯色自定义主题（不带图片）。
    var colorThemes: [ReaderColorTheme] {
        ReaderColorTheme.builtIns + themes.compactMap { theme in
            guard theme.imageFileName == nil, theme.bundledImageName == nil else { return nil }
            return ReaderColorTheme(option: theme.option, customThemeID: theme.id.uuidString)
        }
    }

    /// 指定明暗下可选的配色主题。
    func colorThemes(for isDark: Bool) -> [ReaderColorTheme] {
        colorThemes.filter { $0.isDark == isDark }
    }

    /// 全部日夜共用壁纸：纯色配色主题（作为纯色壁纸，按色调与当前模式浓度适配）+ 内置纸张 + 导入的图片壁纸
    /// （含「我的图片」与带图的 XMS 主题）。日 / 夜两种模式都列出同一份，可互相选用。
    var wallpapers: [ReaderWallpaper] {
        colorThemes.map { ReaderWallpaper(solidColorTheme: $0) }
            + ReaderWallpaper.builtIns
            + themes.compactMap { theme in
                guard theme.imageFileName != nil || theme.bundledImageName != nil else { return nil }
                return ReaderWallpaper(imported: theme, isLightTone: isLightTone(for: theme))
            }
    }

    /// 图片壁纸（纸张与我的图片）：按是否自定义分栏，不含纯色壁纸。
    func imageWallpapers(custom: Bool) -> [ReaderWallpaper] {
        wallpapers.filter { $0.isCustom == custom && !$0.isSolidColor }
    }

    func colorTheme(for index: Int, isDark: Bool) -> ReaderColorTheme? {
        colorThemes.first { $0.storageIndex == index && $0.isDark == isDark }
    }

    func colorTheme(forAnyBrightness index: Int) -> ReaderColorTheme? {
        colorThemes.first { $0.storageIndex == index }
    }

    /// 把任意索引规范成当前明暗可用的配色主题索引；不匹配 / 已删除 / 越界回退到默认主题。
    func normalizedThemeIndex(_ index: Int, isDark: Bool) -> Int {
        if colorTheme(for: index, isDark: isDark) != nil { return index }
        return isDark ? ReaderColorTheme.nightFallbackIndex : ReaderColorTheme.dayFallbackIndex
    }

    /// 旧版单一 `themeIndex` 在新模型里的归类：纯色主题 / 壁纸（含已下线纸张与自定义图片）。
    struct LegacyThemeClassification: Equatable {
        let isDark: Bool
        let paletteIndex: Int?
        let wallpaperIndex: Int?
    }

    func legacyClassification(of index: Int) -> LegacyThemeClassification {
        if let theme = colorTheme(forAnyBrightness: index) {
            return LegacyThemeClassification(isDark: theme.isDark, paletteIndex: theme.storageIndex, wallpaperIndex: nil)
        }
        if let wallpaperIndex = legacyWallpaperIndex(forLegacyThemeIndex: index) {
            let isDark: Bool
            if let wallpaper = wallpapers.first(where: { $0.storageIndex == wallpaperIndex }) {
                isDark = !wallpaper.isLightTone
            } else {
                isDark = ReaderThemeOption.option(forStorageIndex: index).isDark
                    || ReaderThemeOption.retiredNightPaperIndexes.contains(index)
            }
            return LegacyThemeClassification(isDark: isDark, paletteIndex: nil, wallpaperIndex: wallpaperIndex)
        }
        // 已下线 / 本机不存在的自定义索引：沿用旧逻辑回退到默认白色纯色主题。
        let fallback = ReaderThemeOption.option(forStorageIndex: index)
        if fallback.customBundledImageName == nil, fallback.customImageFileName == nil {
            return LegacyThemeClassification(isDark: fallback.isDark, paletteIndex: fallback.storageIndex, wallpaperIndex: nil)
        }
        return LegacyThemeClassification(isDark: fallback.isDark, paletteIndex: nil, wallpaperIndex: fallback.storageIndex)
    }

    /// 旧索引若指向壁纸（内置纸张 / 已下线纸张 / 自定义图片），返回在新壁纸槽位使用的索引。
    func legacyWallpaperIndex(forLegacyThemeIndex index: Int) -> Int? {
        if ReaderThemeOption.presets.contains(where: { $0.storageIndex == index && $0.customBundledImageName != nil }) {
            return index
        }
        if ReaderThemeOption.retiredDayPaperIndexes.contains(index) { return ReaderThemeOption.yelanPaperIndex }
        if ReaderThemeOption.retiredNightPaperIndexes.contains(index) { return ReaderThemeOption.yelanNightIndex }
        if index < 0, themes.contains(where: {
            $0.storageIndex == index && ($0.imageFileName != nil || $0.bundledImageName != nil)
        }) {
            return index
        }
        return nil
    }

    /// 旧版单书 / 全局方案没有独立壁纸槽：按方案的固定模式推导出一张稳定、日夜共用的壁纸。
    /// 固定日间取白天变体、固定夜间取夜间变体、跟随系统时优先夜间再退回白天；结果不随系统明暗变化。
    func legacyProfileWallpaper(dayThemeIndex: Int, nightThemeIndex: Int, mode: ReaderDayNightMode) -> Int? {
        let day = legacyWallpaperIndex(forLegacyThemeIndex: dayThemeIndex)
        let night = legacyWallpaperIndex(forLegacyThemeIndex: nightThemeIndex)
        switch mode {
        case .day: return day
        case .night: return night
        case .system: return night ?? day
        }
    }

    /// 把旧版方案（无独立壁纸槽）转成新结构：变体索引规范化为配色主题，
    /// 并按固定规则给出一张日夜共用的壁纸。已是新结构的方案原样返回。
    func migratedProfileForStorage(_ profile: ReaderBookAppearanceProfile) -> ReaderBookAppearanceProfile {
        guard profile.wallpaperVersion == nil else { return profile }
        var resolved = profile
        let dayPalette = normalizedThemeIndex(profile.day.themeIndex, isDark: false)
        let nightPalette = normalizedThemeIndex(profile.night.themeIndex, isDark: true)
        let wallpaper = legacyProfileWallpaper(
            dayThemeIndex: profile.day.themeIndex,
            nightThemeIndex: profile.night.themeIndex,
            mode: profile.mode.readerDayNightMode
        )
        resolved.day.themeIndex = dayPalette
        resolved.day.customThemeID = customThemeID(for: dayPalette)
        resolved.night.themeIndex = nightPalette
        resolved.night.customThemeID = customThemeID(for: nightPalette)
        resolved.wallpaperIndex = wallpaper
        resolved.wallpaperCustomID = wallpaper.flatMap { $0 < 0 ? customThemeID(for: $0) : nil }
        resolved.wallpaperVersion = 1
        return resolved
    }

    static func resolvedIsDark(mode: ReaderDayNightMode, systemScheme: ColorScheme?) -> Bool {
        switch mode {
        case .day: return false
        case .night: return true
        case .system: return systemScheme.map { $0 == .dark } ?? false
        }
    }

    /// 唯一解析入口：明暗模式 + 日间 / 夜间配色主题 + 独立壁纸 → 最终渲染外观。
    func readingAppearance(for preferences: ReaderPreferencesStore, systemScheme: ColorScheme?) -> ReaderResolvedAppearance {
        let selection = preferences.activeAppearanceSelection
        let isDark = preferences.bookAppearanceIsDark
            ?? Self.resolvedIsDark(mode: selection.mode, systemScheme: systemScheme)
        return resolvedAppearance(for: selection, isDark: isDark)
    }

    func resolvedAppearance(for selection: ReaderAppearanceSelection, isDark: Bool) -> ReaderResolvedAppearance {
        let requested = isDark ? selection.nightThemeIndex : selection.dayThemeIndex
        let paletteIndex = normalizedThemeIndex(requested, isDark: isDark)
        let palette = colorThemeForResolution(index: paletteIndex, isDark: isDark)
        let wallpaper = resolvedWallpaper(for: selection)
        return ReaderResolvedAppearance(isDark: isDark, palette: palette, wallpaper: wallpaper)
    }

    private func resolvedWallpaper(for selection: ReaderAppearanceSelection) -> ReaderWallpaper? {
        let rawIndex: Int?
        if selection.hasExplicitWallpaper {
            rawIndex = selection.wallpaperIndex
        } else {
            rawIndex = legacyProfileWallpaper(
                dayThemeIndex: selection.dayThemeIndex,
                nightThemeIndex: selection.nightThemeIndex,
                mode: selection.mode
            )
        }
        guard let rawIndex, let wallpaper = wallpapers.first(where: { $0.storageIndex == rawIndex }) else { return nil }
        return canDisplay(wallpaper) ? wallpaper : nil
    }

    private func colorThemeForResolution(index: Int, isDark: Bool) -> ReaderColorTheme {
        if let theme = colorTheme(for: index, isDark: isDark), canDisplay(theme) { return theme }
        if let fallback = ReaderColorTheme.builtIn(index: isDark ? ReaderColorTheme.nightFallbackIndex : ReaderColorTheme.dayFallbackIndex) {
            return fallback
        }
        return ReaderColorTheme.builtIns[0]
    }

    /// `.readerWallpaper` 权益是否可用于显示 Pro 壁纸 / Pro 纯色主题；
    /// 未拿到已确认权益结论时放行（与原逻辑一致）。
    private func allowsProWallpaperContent() -> Bool {
        guard let gate = wallpaperGate, gate.entitlements.hasResolvedAccess(to: .readerWallpaper) else { return true }
        return gate.allows(.readerWallpaper)
    }

    private func canDisplay(_ theme: ReaderColorTheme) -> Bool {
        !theme.requiresPro || allowsProWallpaperContent()
    }

    private func canDisplay(_ wallpaper: ReaderWallpaper) -> Bool {
        !wallpaper.requiresPro || allowsProWallpaperContent()
    }

    /// PDF 图片版面不跟随系统；手动切换、单书方案与跟随系统共用同一条路径。
    /// 切换日 / 夜只改明暗模式，壁纸与另一模式的配色主题保持不变。
    func toggleNight(for preferences: ReaderPreferencesStore, current: ReaderThemeOption,
                     followsSystem: Bool) {
        if followsSystem, preferences.toggleSessionAppearanceIfFollowingSystem(isDark: current.isDark) { return }
        if preferences.toggleBookAppearance() { return }
        preferences.toggleStandardDayNight()
    }

    /// 当前生效明暗下可选的配色主题选项（供快捷主题条等旧调用方使用）。
    func paletteOptions(for isDark: Bool) -> [ReaderThemeOption] {
        colorThemes(for: isDark).map(\.option)
    }

    /// 用当前配色主题预览某张壁纸：返回按当前模式浓度叠图后的组合渲染外观。
    func previewAppearance(paletteIndex: Int, wallpaper: ReaderWallpaper?, isDark: Bool) -> ReaderResolvedAppearance {
        let normalized = normalizedThemeIndex(paletteIndex, isDark: isDark)
        let palette = colorThemeForResolution(index: normalized, isDark: isDark)
        return ReaderResolvedAppearance(isDark: isDark, palette: palette, wallpaper: wallpaper)
    }

    func readingTheme(for preferences: ReaderPreferencesStore, systemScheme: ColorScheme?) -> ReaderThemeOption {
        readingAppearance(for: preferences, systemScheme: systemScheme).option
    }

    /// 选择一款纯色配色主题：
    /// - 与该模式生效明暗一致：只改该模式的主题槽并清空壁纸（纯色外观）；
    /// - 与生效明暗相反（日间选夜间纯色 / 夜间选日间纯色）：作为纯色壁纸写入日夜共用的壁纸槽，
    ///   按当前模式浓度叠在配色底色上（浅色夜间压暗、深色日间淡化），不改明暗模式与两套主题槽。
    @discardableResult
    func selectColorTheme(_ theme: ReaderColorTheme, for preferences: ReaderPreferencesStore,
                          systemScheme: ColorScheme?) async throws -> Bool {
        try Task.checkCancellation()
        if theme.requiresPro { try await requireWallpaperAccess() }
        let selection = preferences.activeAppearanceSelection
        let isDark = preferences.bookAppearanceIsDark
            ?? Self.resolvedIsDark(mode: selection.mode, systemScheme: systemScheme)
        if theme.isDark == isDark {
            let applied = preferences.applyColorThemeSelection(
                index: theme.storageIndex,
                isDark: isDark,
                customID: theme.isCustom ? theme.customThemeID : nil
            )
            if applied { preferences.recordQuickThemeUse(theme.storageIndex) }
            return applied
        }
        let solid = ReaderWallpaper(solidColorTheme: theme)
        let applied = try await selectWallpaper(solid, for: preferences)
        if applied { preferences.recordQuickThemeUse(theme.storageIndex) }
        return applied
    }

    /// 选择壁纸：只改壁纸槽，不改明暗模式、不改配色主题与文字颜色。
    @discardableResult
    func selectWallpaper(_ wallpaper: ReaderWallpaper, for preferences: ReaderPreferencesStore) async throws -> Bool {
        try Task.checkCancellation()
        if wallpaper.requiresPro { try await requireWallpaperAccess() }
        return preferences.applyWallpaperSelection(
            index: wallpaper.storageIndex,
            customID: wallpaper.isCustom ? wallpaper.customThemeID : nil
        )
    }

    /// 兼容旧入口：按索引把传入外观分派到「纯色配色主题」或「壁纸」，
    /// 不再改写明暗模式，也不会因选择浅色 / 深色而切换日夜间。
    func selectReadingTheme(_ selected: ReaderThemeOption, for preferences: ReaderPreferencesStore,
                            systemScheme: ColorScheme?) async throws {
        if let theme = colorTheme(forAnyBrightness: selected.storageIndex) {
            _ = try await selectColorTheme(theme, for: preferences, systemScheme: systemScheme)
            return
        }
        if let wallpaper = wallpapers.first(where: { $0.storageIndex == selected.storageIndex }) {
            _ = try await selectWallpaper(wallpaper, for: preferences)
            return
        }
        try await requireThemeSelection(selected)
        let selection = preferences.activeAppearanceSelection
        let isDark = preferences.bookAppearanceIsDark
            ?? Self.resolvedIsDark(mode: selection.mode, systemScheme: systemScheme)
        let theme = ReaderColorTheme(option: selected)
        if theme.isDark == isDark {
            _ = try await selectColorTheme(theme, for: preferences, systemScheme: systemScheme)
        }
    }

    /// 自定义导入记录在新模型中的归属：带图片的归壁纸，纯色的归配色主题。
    enum CustomThemeTarget: Equatable {
        case wallpaper(ReaderWallpaper)
        case colorTheme(ReaderColorTheme)
        case none
    }

    func customThemeTarget(for theme: ReaderImportedTheme) -> CustomThemeTarget {
        // 带图的导入主题归图片壁纸；纯色导入主题（不含图片）归配色主题，再由 `selectColorTheme` 按当前明暗分流。
        if theme.imageFileName != nil || theme.bundledImageName != nil,
           let wallpaper = wallpapers.first(where: { $0.storageIndex == theme.storageIndex && !$0.isSolidColor }) {
            return .wallpaper(wallpaper)
        }
        if let palette = colorTheme(forAnyBrightness: theme.storageIndex) {
            return .colorTheme(palette)
        }
        return .none
    }

    /// 把导入 / 选中的自定义主题落到正确槽位：带图片的作为独立壁纸；
    /// 纯色的交给 `selectColorTheme` 按当前明暗分流（同色调写主题槽，另一明暗作为纯色壁纸）。
    /// 两者都不会改写明暗模式。自定义壁纸与配色主题管理页、阅读器背景面板共用。
    @discardableResult
    func applyImportedTheme(
        _ theme: ReaderImportedTheme,
        for preferences: ReaderPreferencesStore,
        isDark: Bool
    ) async throws -> Bool {
        switch customThemeTarget(for: theme) {
        case .wallpaper(let wallpaper):
            try await requireThemeSelection(theme.option)
            let applied = try await selectWallpaper(wallpaper, for: preferences)
            if applied { preferences.recordQuickThemeUse(wallpaper.storageIndex) }
            return applied
        case .colorTheme(let palette):
            return try await selectColorTheme(palette, for: preferences, systemScheme: isDark ? .dark : .light)
        case .none:
            try await requireThemeSelection(theme.option)
            return false
        }
    }

    // MARK: - 壁纸色调判断

    private var wallpaperToneCache: [String: Bool] = [:]

    private func isLightTone(for theme: ReaderImportedTheme) -> Bool {
        let key = theme.imageFileName ?? theme.bundledImageName ?? theme.id.uuidString
        if let cached = wallpaperToneCache[key] { return cached }
        let resolved: Bool
        if let image = importedThemeImage(theme), let light = Self.isLightImage(image) {
            resolved = light
        } else {
            resolved = !theme.option.isDark
        }
        wallpaperToneCache[key] = resolved
        return resolved
    }

    private func importedThemeImage(_ theme: ReaderImportedTheme) -> UIImage? {
        if let name = theme.imageFileName {
            guard let url = try? resourceURL(name) else { return nil }
            return UIImage(contentsOfFile: url.path)
        }
        if let name = theme.bundledImageName { return UIImage(named: name) }
        return nil
    }

    /// 把图片缩成 8×8 后取平均亮度（0…1），>= 0.5 视为浅色壁纸。
    nonisolated static func isLightImage(_ image: UIImage) -> Bool? {
        guard let cgImage = image.cgImage else { return nil }
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: side,
                height: side,
                bitsPerComponent: 8,
                bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return nil }
        var total = 0.0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[offset]) / 255
            let g = Double(pixels[offset + 1]) / 255
            let b = Double(pixels[offset + 2]) / 255
            total += 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        return (total / Double(side * side)) >= 0.5
    }

    func fontURL(for name: String) -> URL? {
        guard let font = fonts.first(where: { $0.postScriptName == name }) else { return nil }
        return try? resourceURL(font.fileName)
    }

    /// 返回已导入字体的本地文件 URL 与实际磁盘字节数；文件缺失返回 `nil`。
    func importedFontFileInfo(_ font: ReaderImportedFont) -> (url: URL, bytes: Int64)? {
        guard let url = try? resourceURL(font.fileName),
              let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              values[.type] as? FileAttributeType == .typeRegular,
              let size = (values[.size] as? NSNumber)?.int64Value,
              size > 0 else {
            return nil
        }
        return (url, size)
    }

    enum BackupFontRestoreOutcome: Equatable, Sendable {
        case imported(ReaderImportedFont)
        case reusedExisting(ReaderImportedFont)
        case conflictPreservedLocal(postScriptName: String, title: String)
    }

    /// 备份恢复专用字体导入：
    /// - 沿用 `customFonts` 权益校验；
    /// - 绝不修改当前 `tr_fontName`；
    /// - 同 PostScript 名且文件 SHA-256 相同 → 复用本机；
    /// - 同 PostScript 名但文件 SHA-256 不同 → 保留本机并返回冲突提示，绝不静默替换。
    func importFontForBackup(
        from url: URL,
        expectedPostScriptName: String? = nil,
        expectedSHA256: String? = nil
    ) async throws -> BackupFontRestoreOutcome {
        try await (premiumGateOverride ?? PremiumGate.current)?.requireResolved(.customFonts)
        let incomingHash: String
        if let expectedSHA256, !expectedSHA256.isEmpty {
            incomingHash = expectedSHA256.lowercased()
        } else {
            incomingHash = try await Task.detached(priority: .userInitiated) {
                try Self.sha256Hex(of: url)
            }.value
        }

        let targetName = expectedPostScriptName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let targetName, !targetName.isEmpty,
           let existing = fonts.first(where: { $0.postScriptName == targetName }) {
            if let existingInfo = importedFontFileInfo(existing),
               let existingHash = try? await Task.detached(priority: .userInitiated, operation: {
                   try Self.sha256Hex(of: existingInfo.url)
               }).value,
               existingHash == incomingHash {
                return .reusedExisting(existing)
            }
            return .conflictPreservedLocal(postScriptName: targetName, title: existing.title)
        }

        let storageDirectory = self.directory
        let staged = try await Task.detached(priority: .userInitiated) {
            try Self.stageAndInspectFontFile(at: url, in: storageDirectory)
        }.value

        let candidateNames = Set(staged.metadata.candidates.map(\.postScriptName))
        if let existing = fonts.first(where: { candidateNames.contains($0.postScriptName) }) {
            try? FileManager.default.removeItem(at: staged.stagedURL)
            if let existingInfo = importedFontFileInfo(existing),
               let existingHash = try? await Task.detached(priority: .userInitiated, operation: {
                   try Self.sha256Hex(of: existingInfo.url)
               }).value,
               existingHash == incomingHash {
                return .reusedExisting(existing)
            }
            return .conflictPreservedLocal(postScriptName: existing.postScriptName, title: existing.title)
        }

        try? FileManager.default.removeItem(at: staged.stagedURL)
        let imported = try await importFont(url, reusingExisting: false)
        return .imported(imported)
    }

    nonisolated private static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: 256 * 1024)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func resourceURL(_ name: String) throws -> URL {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else {
            throw ReaderAppearanceError.invalid("资源文件名无效。")
        }
        return directory.appendingPathComponent(name)
    }

    private func save(fonts: [ReaderImportedFont], themes: [ReaderImportedTheme], nextIndex: Int) throws {
        guard loadError == nil else { throw ReaderAppearanceError.invalid(loadError!) }
        let manifest = Manifest(fonts: fonts, themes: themes, nextThemeIndex: nextIndex)
        try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
        self.fonts = fonts
        self.themes = themes
        nextThemeIndex = nextIndex
    }

    /// 思源黑体/宋体、Noto Sans CJK、霞鹜文楷等完整中文字体单文件常达 100MB~200MB。
    /// 支持高达 300MB 的字体文件导入。
    nonisolated static let maximumFontFileSize = 300 * 1024 * 1024

    struct PreparedFontCandidate: Sendable, Equatable {
        let postScriptName: String
        let title: String
    }

    struct PreparedFontMetadata: Sendable, Equatable {
        let ext: String
        let candidates: [PreparedFontCandidate]
    }

    private struct StagedFontImport: Sendable {
        let stagedURL: URL
        let metadata: PreparedFontMetadata
    }

    /// 在单次安全作用域与文件协调（支持 iCloud Drive / 第三方网盘 FileProvider）内完成校验与复制，
    /// 再对落入沙箱内的文件做元数据解析，避免二次授权失效及外部沙箱拦截。
    nonisolated private static func stageAndInspectFontFile(at url: URL, in directory: URL) throws -> StagedFontImport {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        var coordinationError: NSError?
        var copyResult: Result<(stagedURL: URL, ext: String), Error>?

        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
            copyResult = Result {
                let sizeValues = try coordinatedURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard sizeValues.isRegularFile == true,
                      let count = sizeValues.fileSize,
                      count > 0,
                      count <= maximumFontFileSize else {
                    throw ReaderAppearanceError.invalid("请选择有效文件，文件大小不能超过 \(maximumFontFileSize / 1024 / 1024) MB。")
                }

                // 仅读取前 512 字节校验魔数与扩展名，杜绝 100MB+ 大字体全量读入内存
                let headerData: Data
                do {
                    let handle = try FileHandle(forReadingFrom: coordinatedURL)
                    headerData = (try handle.read(upToCount: 512)) ?? Data()
                    try? handle.close()
                } catch {
                    throw ReaderAppearanceError.invalid("读取字体文件失败：\(error.localizedDescription)")
                }

                guard let ext = fontExtension(pathExtension: coordinatedURL.pathExtension, data: headerData)
                    ?? fontExtension(pathExtension: url.pathExtension, data: headerData) else {
                    throw ReaderAppearanceError.invalid("请选择 TTF、OTF 或 TTC 字体。")
                }

                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let stagedURL = directory.appendingPathComponent(".importing-\(UUID().uuidString).\(ext)")
                if FileManager.default.fileExists(atPath: stagedURL.path) {
                    try FileManager.default.removeItem(at: stagedURL)
                }
                // 利用 APFS copy-on-write 零堆内存拷贝到沙箱目录
                try FileManager.default.copyItem(at: coordinatedURL, to: stagedURL)
                return (stagedURL, ext)
            }
        }

        if let coordinationError {
            throw ReaderAppearanceError.invalid("读取字体文件失败：\(coordinationError.localizedDescription)")
        }
        guard let copyResult else {
            throw ReaderAppearanceError.invalid("读取字体文件失败。")
        }

        let (stagedURL, ext) = try copyResult.get()
        do {
            let fallbackTitle = url.deletingPathExtension().lastPathComponent
            let metadata = try inspectFontMetadata(at: stagedURL, ext: ext, fallbackTitle: fallbackTitle)
            return StagedFontImport(stagedURL: stagedURL, metadata: metadata)
        } catch {
            try? FileManager.default.removeItem(at: stagedURL)
            throw error
        }
    }

    /// 使用 CoreText 字体描述符解析字体元数据，完整支持 TTF、OTF 以及 TTC 字体合集。
    nonisolated static func inspectFontMetadata(
        at url: URL,
        ext: String,
        fallbackTitle: String = ""
    ) throws -> PreparedFontMetadata {
        let cleanFallback = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultTitle = cleanFallback.isEmpty ? url.deletingPathExtension().lastPathComponent : cleanFallback

        var scoredCandidates: [(priority: (Int, Double, Int), candidate: PreparedFontCandidate)] = []
        var seenNames: Set<String> = []

        if let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] {
            for (index, descriptor) in descriptors.enumerated() {
                guard let rawName = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String else {
                    continue
                }
                let postScriptName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !postScriptName.isEmpty, seenNames.insert(postScriptName).inserted else { continue }

                let displayName = (CTFontDescriptorCopyAttribute(descriptor, kCTFontDisplayNameAttribute) as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let familyName = (CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedTitle: String
                if let displayName, !displayName.isEmpty {
                    resolvedTitle = displayName
                } else if let familyName, !familyName.isEmpty {
                    resolvedTitle = familyName
                } else {
                    resolvedTitle = defaultTitle
                }

                let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [String: Any]
                let symbolicRaw = (traits?[kCTFontSymbolicTrait as String] as? NSNumber)?.uint32Value ?? 0
                let symbolic = CTFontSymbolicTraits(rawValue: symbolicRaw)
                let stylePenalty = (symbolic.contains(.traitBold) ? 2 : 0) + (symbolic.contains(.traitItalic) ? 1 : 0)
                let weightDistance = abs((traits?[kCTFontWeightTrait as String] as? NSNumber)?.doubleValue ?? 0)

                scoredCandidates.append((
                    priority: (stylePenalty, weightDistance, index),
                    candidate: PreparedFontCandidate(postScriptName: postScriptName, title: resolvedTitle)
                ))
            }
        }

        var candidates = scoredCandidates
            .sorted { lhs, rhs in
                if lhs.priority.0 != rhs.priority.0 { return lhs.priority.0 < rhs.priority.0 }
                if lhs.priority.1 != rhs.priority.1 { return lhs.priority.1 < rhs.priority.1 }
                return lhs.priority.2 < rhs.priority.2
            }
            .map(\.candidate)

        // 兜底：若 CoreText 未返回描述符，尝试通过 CGDataProvider(url:) 内存映射解析单字体
        if candidates.isEmpty,
           let provider = CGDataProvider(url: url as CFURL),
           let font = CGFont(provider),
           let rawPostScriptName = font.postScriptName as String? {
            let postScriptName = rawPostScriptName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !postScriptName.isEmpty {
                let resolvedTitle: String
                if let fullName = font.fullName as String?, !fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    resolvedTitle = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    resolvedTitle = defaultTitle
                }
                candidates = [PreparedFontCandidate(postScriptName: postScriptName, title: resolvedTitle)]
            }
        }

        guard !candidates.isEmpty else {
            throw ReaderAppearanceError.invalid("字体文件损坏或不受支持。")
        }

        return PreparedFontMetadata(ext: ext, candidates: candidates)
    }

    nonisolated static func readFile(_ url: URL, maximum: Int = 32 * 1024 * 1024) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let size = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard size.isRegularFile == true, let count = size.fileSize, count > 0, count <= maximum else {
            throw ReaderAppearanceError.invalid("请选择有效文件，文件大小不能超过 \(maximum / 1024 / 1024) MB。")
        }
        let data = try Data(contentsOf: url)
        guard data.count <= maximum else { throw ReaderAppearanceError.invalid("文件过大。") }
        return data
    }

    private func registerFont(at url: URL, expectedName: String) throws {
        _ = try Self.registerFontFile(at: url)
        guard UIFont(name: expectedName, size: 20) != nil else {
            throw ReaderAppearanceError.invalid("字体注册失败，请选择有效的 TTF、OTF 或 TTC 字体。")
        }
    }

    nonisolated private static func registerFontFile(at url: URL) throws -> Bool {
        var error: Unmanaged<CFError>?
        let registered = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
        let registrationError = error?.takeRetainedValue()
        guard registered || registrationError.map({ CFErrorGetCode($0) == CTFontManagerError.alreadyRegistered.rawValue }) == true else {
            throw ReaderAppearanceError.invalid("字体注册失败，请选择有效的 TTF、OTF 或 TTC 字体。")
        }
        return registered
    }

    @discardableResult
    func importFont(_ url: URL, reusingExisting: Bool = false) async throws -> ReaderImportedFont {
        try await PremiumGate.current?.requireResolved(.customFonts)
        let storageDirectory = self.directory
        let staged = try await Task.detached(priority: .userInitiated) {
            try Self.stageAndInspectFontFile(at: url, in: storageDirectory)
        }.value

        var shouldCleanupStaged = true
        defer {
            if shouldCleanupStaged {
                try? FileManager.default.removeItem(at: staged.stagedURL)
            }
        }

        try Task.checkCancellation()
        try PremiumGate.current?.require(.customFonts)

        let candidateNames = Set(staged.metadata.candidates.map(\.postScriptName))
        if let existing = fonts.first(where: { candidateNames.contains($0.postScriptName) }) {
            guard reusingExisting else { throw ReaderAppearanceError.invalid("这个字体已经导入。") }
            return existing
        }

        let lockKey = staged.metadata.candidates[0].postScriptName
        guard importingFontNames.insert(lockKey).inserted else {
            throw ReaderAppearanceError.invalid("正在导入这个字体，请稍候。")
        }
        defer { importingFontNames.remove(lockKey) }

        let id = UUID()
        let fileName = "\(id.uuidString).\(staged.metadata.ext)"
        let target = try resourceURL(fileName)
        let stagedURL = staged.stagedURL
        shouldCleanupStaged = false

        let didRegister = try await Task.detached(priority: .userInitiated) {
            do {
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
                try FileManager.default.moveItem(at: stagedURL, to: target)
                return try Self.registerFontFile(at: target)
            } catch {
                try? FileManager.default.removeItem(at: stagedURL)
                try? FileManager.default.removeItem(at: target)
                throw error
            }
        }.value

        do {
            try Task.checkCancellation()
            try PremiumGate.current?.require(.customFonts)
            guard let resolved = staged.metadata.candidates.first(where: { UIFont(name: $0.postScriptName, size: 20) != nil }) else {
                throw ReaderAppearanceError.invalid("字体注册失败，请选择有效的 TTF、OTF 或 TTC 字体。")
            }
            if let existing = fonts.first(where: { $0.postScriptName == resolved.postScriptName }) {
                await Task.detached {
                    if didRegister { CTFontManagerUnregisterFontsForURL(target as CFURL, .process, nil) }
                    try? FileManager.default.removeItem(at: target)
                }.value
                guard reusingExisting else { throw ReaderAppearanceError.invalid("这个字体已经导入。") }
                return existing
            }
            let result = ReaderImportedFont(id: id, title: resolved.title,
                                            fileName: fileName, postScriptName: resolved.postScriptName)
            try save(fonts: fonts + [result], themes: themes, nextIndex: nextThemeIndex)
            return result
        } catch {
            // A failed manifest write must not leave a process-only imported font behind.
            await Task.detached {
                if didRegister { CTFontManagerUnregisterFontsForURL(target as CFURL, .process, nil) }
                try? FileManager.default.removeItem(at: target)
            }.value
            throw error
        }
    }

    /// 返回 "ttf" / "otf" / "ttc"；扩展名可信时直接用，否则看文件头（TrueType 0x00010000/"true"，OpenType "OTTO"，Collection "ttcf"）。
    nonisolated static func fontExtension(pathExtension: String, data: Data) -> String? {
        let ext = pathExtension.lowercased()
        let magic = [UInt8](data.prefix(4))
        let isTrueType = magic == [0, 1, 0, 0] || magic == Array("true".utf8)
        let isOpenType = magic == Array("OTTO".utf8)
        let isCollection = magic == Array("ttcf".utf8)
        guard isTrueType || isOpenType || isCollection else { return nil }
        if ext == "ttf" || ext == "otf" || ext == "ttc" { return ext }
        if isCollection { return "ttc" }
        return isOpenType ? "otf" : "ttf"
    }

    func deleteFont(_ font: ReaderImportedFont, selectedName: String) throws {
        guard selectedName != font.postScriptName, defaults.string(forKey: "tr_fontName") != font.postScriptName else {
            throw ReaderAppearanceError.invalid("不能删除正在使用的字体，请先切换字体。")
        }
        try save(fonts: fonts.filter { $0.id != font.id }, themes: themes, nextIndex: nextThemeIndex)
        let url = try resourceURL(font.fileName)
        CTFontManagerUnregisterFontsForURL(url as CFURL, .process, nil)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        resourceWarnings.removeAll { $0.hasPrefix("\(font.title)：") }
    }

    nonisolated static func preparedImage(_ data: Data) throws -> Data {
        guard !data.isEmpty, data.count <= 32 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw ReaderAppearanceError.invalid("图片损坏或格式不受支持。") }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else {
            throw ReaderAppearanceError.invalid("图片保存失败。")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ReaderAppearanceError.invalid("图片保存失败。") }
        return output as Data
    }

    @discardableResult
    func addTheme(title: String, imageData: Data?, bundledImage: String? = nil,
                  style: ReaderBackgroundStyle = .fill, background: String = "F5F0E6",
                  text: String = "242424", secondary: String = "666666",
                  imageOpacity: Double? = nil) async throws -> ReaderImportedTheme {
        let hasWallpaper = imageData != nil || bundledImage != nil
        if hasWallpaper { try await requireWallpaperAccess() }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 40 else { throw ReaderAppearanceError.invalid("主题名称请输入 1 到 40 个字。") }
        let background = try ReaderAppearanceColor.normalized(background)
        let text = try ReaderAppearanceColor.normalized(text)
        let secondary = try ReaderAppearanceColor.normalized(secondary)
        let prepared: Data?
        if let imageData { prepared = try await Task.detached { try Self.preparedImage(imageData) }.value }
        else { prepared = nil }
        try Task.checkCancellation()
        if hasWallpaper { try wallpaperGate?.require(.readerWallpaper) }
        let id = UUID()
        let fileName = prepared == nil ? nil : "\(id.uuidString).png"
        if let fileName, let prepared { try prepared.write(to: resourceURL(fileName), options: .atomic) }
        let theme = ReaderImportedTheme(id: id, storageIndex: nextThemeIndex, title: title,
                                        imageFileName: fileName, bundledImageName: bundledImage, style: style,
                                        backgroundHex: background, textHex: text, secondaryHex: secondary,
                                        imageOpacity: imageOpacity.map { min(max($0, 0.1), 1) })
        do { try save(fonts: fonts, themes: themes + [theme], nextIndex: nextThemeIndex - 1) }
        catch { if let fileName { try? FileManager.default.removeItem(at: resourceURL(fileName)) }; throw error }
        return theme
    }

    static let defaultDayFallbackThemeIndex = 12
    static let defaultNightFallbackThemeIndex = 11

    func themeReferences(for theme: ReaderImportedTheme, selectedIndex: Int? = nil) -> ReaderThemeReferenceReport {
        let target = theme.storageIndex
        let isWallpaperTheme = theme.imageFileName != nil || theme.bundledImageName != nil
        let storedDay = defaults.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int
        let storedNight = defaults.object(forKey: ReaderPreferencesStore.nightThemeIndexStorageKey) as? Int
        let storedWallpaper = defaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey) as? Int
        let hasNewStandardKeys = defaults.object(forKey: ReaderPreferencesStore.appearanceModeStorageKey) != nil
            || storedDay != nil || storedNight != nil || storedWallpaper != nil
        let legacyStoredDefault = defaults.object(forKey: ReaderPreferencesStore.themeIndexStorageKey) as? Int
        let usesStoredDefault = storedDay == target || storedNight == target
            || (!hasNewStandardKeys && legacyStoredDefault == target)
        let usesDefaultWallpaper = storedWallpaper == target

        func variantReferences(_ profile: ReaderBookAppearanceProfile, _ variant: ReaderBookAppearanceProfile.Variant) -> Bool {
            guard variant.themeIndex == target else { return false }
            // 新方案里图片类自定义主题只作为壁纸引用；旧方案（无独立壁纸槽）仍按变体主题引用处理。
            return profile.wallpaperVersion == nil || !isWallpaperTheme
        }

        var usesGlobalDay = false
        var usesGlobalNight = false
        var usesGlobalWallpaper = false
        if let global = ReaderPreferencesStore.decodeAppearanceProfile(
            defaults: defaults,
            key: ReaderPreferencesStore.globalAppearanceStorageKey
        ) {
            usesGlobalDay = variantReferences(global, global.day)
            usesGlobalNight = variantReferences(global, global.night)
            usesGlobalWallpaper = global.wallpaperVersion != nil && global.wallpaperIndex == target
        }

        let prefix = ReaderPreferencesStore.bookAppearanceStoragePrefix
        var bookDayIDs: [String] = []
        var bookNightIDs: [String] = []
        var bookWallpaperIDs: [String] = []
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            guard let profile = ReaderPreferencesStore.decodeAppearanceProfile(defaults: defaults, key: key) else {
                continue
            }
            let bookID = String(key.dropFirst(prefix.count))
            if variantReferences(profile, profile.day) {
                bookDayIDs.append(bookID)
            }
            if variantReferences(profile, profile.night) {
                bookNightIDs.append(bookID)
            }
            if profile.wallpaperVersion != nil, profile.wallpaperIndex == target {
                bookWallpaperIDs.append(bookID)
            }
        }
        bookDayIDs.sort()
        bookNightIDs.sort()
        bookWallpaperIDs.sort()

        let hasPersistedReference = usesStoredDefault || usesGlobalDay || usesGlobalNight || usesGlobalWallpaper
            || usesDefaultWallpaper || !bookDayIDs.isEmpty || !bookNightIDs.isEmpty || !bookWallpaperIDs.isEmpty
        let usesDefaultTheme = usesStoredDefault || (!hasPersistedReference && selectedIndex == target)

        return ReaderThemeReferenceReport(
            storageIndex: target,
            usesDefaultTheme: usesDefaultTheme,
            usesGlobalDay: usesGlobalDay,
            usesGlobalNight: usesGlobalNight,
            bookDayIDs: bookDayIDs,
            bookNightIDs: bookNightIDs,
            usesDefaultWallpaper: usesDefaultWallpaper,
            usesGlobalWallpaper: usesGlobalWallpaper,
            bookWallpaperIDs: bookWallpaperIDs
        )
    }

    func deleteTheme(_ theme: ReaderImportedTheme, selectedIndex: Int) throws {
        let report = themeReferences(for: theme, selectedIndex: selectedIndex)
        guard !report.isReferenced else {
            throw ReaderAppearanceError.invalid("该自定义背景正被阅读方案或默认背景使用，请确认清理引用后再删除。")
        }
        try removeThemeFromManifestAndDisk(theme)
    }

    @discardableResult
    func deleteThemeClearingReferences(_ theme: ReaderImportedTheme) throws -> ReaderThemeReferenceReport {
        guard loadError == nil else { throw ReaderAppearanceError.invalid(loadError!) }
        let report = themeReferences(for: theme)
        let target = theme.storageIndex
        let defaultFallback = theme.option.isDark
            ? Self.defaultNightFallbackThemeIndex
            : Self.defaultDayFallbackThemeIndex

        // 默认作用域：配色主题槽 + 壁纸槽。
        if (defaults.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int) == target {
            defaults.set(Self.defaultDayFallbackThemeIndex, forKey: ReaderPreferencesStore.dayThemeIndexStorageKey)
            defaults.removeObject(forKey: ReaderPreferencesStore.dayThemeCustomIDStorageKey)
        }
        if (defaults.object(forKey: ReaderPreferencesStore.nightThemeIndexStorageKey) as? Int) == target {
            defaults.set(Self.defaultNightFallbackThemeIndex, forKey: ReaderPreferencesStore.nightThemeIndexStorageKey)
            defaults.removeObject(forKey: ReaderPreferencesStore.nightThemeCustomIDStorageKey)
        }
        if (defaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey) as? Int) == target {
            defaults.removeObject(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey)
            defaults.removeObject(forKey: ReaderPreferencesStore.wallpaperCustomIDStorageKey)
        }
        if (defaults.object(forKey: ReaderPreferencesStore.themeIndexStorageKey) as? Int) == target {
            defaults.set(defaultFallback, forKey: ReaderPreferencesStore.themeIndexStorageKey)
        }
        if (defaults.object(forKey: ReaderPreferencesStore.previousThemeIndexStorageKey) as? Int) == target {
            defaults.removeObject(forKey: ReaderPreferencesStore.previousThemeIndexStorageKey)
        }
        if (defaults.object(forKey: ReaderPreferencesStore.preferredNightThemeStorageKey) as? Int) == target {
            defaults.removeObject(forKey: ReaderPreferencesStore.preferredNightThemeStorageKey)
        }

        func clearProfile(_ profile: inout ReaderBookAppearanceProfile) -> Bool {
            var changed = false
            if profile.day.themeIndex == target {
                profile.day.themeIndex = Self.defaultDayFallbackThemeIndex
                profile.day.customThemeID = nil
                changed = true
            }
            if profile.night.themeIndex == target {
                profile.night.themeIndex = Self.defaultNightFallbackThemeIndex
                profile.night.customThemeID = nil
                changed = true
            }
            if profile.wallpaperVersion != nil, profile.wallpaperIndex == target {
                profile.wallpaperIndex = nil
                profile.wallpaperCustomID = nil
                changed = true
            }
            return changed
        }

        if var global = ReaderPreferencesStore.decodeAppearanceProfile(
            defaults: defaults,
            key: ReaderPreferencesStore.globalAppearanceStorageKey
        ) {
            if clearProfile(&global) {
                let data = try JSONEncoder().encode(global)
                guard let json = String(data: data, encoding: .utf8) else {
                    throw ReaderAppearanceError.invalid("无法更新全局阅读方案。")
                }
                defaults.set(json, forKey: ReaderPreferencesStore.globalAppearanceStorageKey)
                ReaderPreferencesStore.notifyGlobalAppearanceUpdated(global, in: defaults)
            }
        }

        let prefix = ReaderPreferencesStore.bookAppearanceStoragePrefix
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            guard var profile = ReaderPreferencesStore.decodeAppearanceProfile(defaults: defaults, key: key) else {
                continue
            }
            if clearProfile(&profile) {
                let data = try JSONEncoder().encode(profile)
                defaults.set(data, forKey: key)
                let bookID = String(key.dropFirst(prefix.count))
                ReaderPreferencesStore.notifyBookAppearanceUpdated(profile, bookID: bookID, in: defaults)
            }
        }

        ReaderPreferencesStore.notifyThemeRemoved(
            removedIndex: target,
            fallbackIndex: defaultFallback,
            in: defaults
        )

        try removeThemeFromManifestAndDisk(theme)
        return report
    }

    private func removeThemeFromManifestAndDisk(_ theme: ReaderImportedTheme) throws {
        try save(fonts: fonts, themes: themes.filter { $0.id != theme.id }, nextIndex: nextThemeIndex)
        if let fileName = theme.imageFileName {
            imageCache.removeObject(forKey: fileName as NSString)
            dimmedImageCache.removeAllObjects()
            let url = try resourceURL(fileName)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        resourceWarnings.removeAll { $0.hasPrefix("\(theme.title)：") }
    }

    /// The page background image. Swatch-only bundled assets return nil so the page draws its solid color.
    func image(for theme: ReaderThemeOption) -> UIImage? {
        if theme.customImageFileName == nil,
           ReaderThemeOption.swatchOnlyAssetNames.contains(theme.customBundledImageName ?? theme.id) { return nil }
        guard let base = thumbnailImage(for: theme) else { return nil }
        let opacity = theme.effectiveImageOpacity
        guard opacity < 0.999 else { return base }
        // 夜间/深色背景：让图案以较低浓度叠在底色上，保留质感又不抢正文。
        let background = UIColor(theme.fallbackBackgroundColor)
        let key = "\(theme.customImageFileName ?? theme.customBundledImageName ?? theme.id)|\(Int(opacity * 100))|\(ReaderAppearanceColor.hex(background))" as NSString
        if let cached = dimmedImageCache.object(forKey: key) { return cached }
        let dimmed = Self.blend(base, over: background, opacity: opacity)
        dimmedImageCache.setObject(dimmed, forKey: key, cost: Int(dimmed.size.width * dimmed.size.height * dimmed.scale * dimmed.scale * 4))
        return dimmed
    }

    private let dimmedImageCache = NSCache<NSString, UIImage>()

    func clearMemoryCache() {
        imageCache.removeAllObjects()
        dimmedImageCache.removeAllObjects()
    }

    #if DEBUG
    var dimmedImageCacheCountLimit: Int { dimmedImageCache.countLimit }
    var dimmedImageCacheTotalCostLimit: Int { dimmedImageCache.totalCostLimit }
    #endif

    /// 先铺底色，再以 `opacity` 画图；保持原图的 size/scale，平铺图案的节奏不变。
    nonisolated static func blend(_ image: UIImage, over background: UIColor, opacity: Double) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        let rect = CGRect(origin: .zero, size: image.size)
        return UIGraphicsImageRenderer(size: image.size, format: format).image { context in
            background.setFill()
            context.fill(rect)
            image.draw(in: rect, blendMode: .normal, alpha: CGFloat(opacity))
        }
    }

    /// The picker thumbnail image, which may be a framed swatch asset.
    func thumbnailImage(for theme: ReaderThemeOption) -> UIImage? {
        if let name = theme.customImageFileName {
            if let cached = imageCache.object(forKey: name as NSString) { return cached }
            guard let url = try? resourceURL(name), let image = UIImage(contentsOfFile: url.path) else { return nil }
            imageCache.setObject(image, forKey: name as NSString, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
            return image
        }
        if theme.isCustom, theme.customBundledImageName == nil { return nil }
        let name = theme.customBundledImageName ?? theme.id
        if theme.isFramedSwatch { return fullBleedFramedSwatch(named: name) }
        return UIImage(named: name)
    }

    /// 羊皮纸 / 舒适 / 护眼绿 / 烟灰的内置图是 100×100 的圆角色块图标（四周 10px 透明边距 + 2px 描边 + 圆角）。
    /// 预览时只取描边以内的内部色块，返回按原图比例裁出的图，让纹理铺满整个预览格而不是露出边框。
    private func fullBleedFramedSwatch(named name: String) -> UIImage? {
        let key = "framed-swatch-fill|\(name)" as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        guard let source = UIImage(named: name), let cgImage = source.cgImage else { return nil }
        let side = min(cgImage.width, cgImage.height)
        let inset = Int((Double(side) * 0.14).rounded())
        let interior = CGRect(x: inset, y: inset, width: side - inset * 2, height: side - inset * 2)
        guard let cropped = cgImage.cropping(to: interior) else { return nil }
        let image = UIImage(cgImage: cropped, scale: source.scale, orientation: source.imageOrientation)
        imageCache.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
        return image
    }

    struct SharedFileImportResult: Sendable {
        let font: ReaderImportedFont?
        let isTheme: Bool
        let isNew: Bool
    }

    /// Imports a font or XMS theme opened from another app and makes it the reading font or theme.
    /// Returns whether the resource was newly added; an already imported font is reused instead of failing.
    @discardableResult
    func importAndSelectSharedFile(_ url: URL) async throws -> SharedFileImportResult {
        if url.pathExtension.lowercased() == "xms" {
            let theme = try await importTheme(url)
            let store = ReaderPreferencesStore(defaults: defaults, premiumGate: premiumGateOverride)
            store.materializeStandardAppearanceForExternalWrite()
            let hasImage = theme.imageFileName != nil || theme.bundledImageName != nil
            if hasImage {
                let wallpaper = wallpapers.first(where: { $0.storageIndex == theme.storageIndex })
                    ?? ReaderWallpaper(imported: theme, isLightTone: isLightTone(for: theme))
                _ = store.applyWallpaperSelection(index: wallpaper.storageIndex, customID: wallpaper.customThemeID)
            } else if let palette = colorTheme(forAnyBrightness: theme.storageIndex) {
                _ = store.applyColorThemeSelection(index: palette.storageIndex, isDark: palette.isDark, customID: palette.customThemeID)
            } else {
                defaults.set(theme.storageIndex, forKey: "reader.theme.index")
            }
            ReaderQuickThemeHistory.recordUse(ofStorageIndex: theme.storageIndex, in: defaults)
            return SharedFileImportResult(font: nil, isTheme: true, isNew: true)
        }
        let count = fonts.count
        let font = try await importFont(url, reusingExisting: true)
        defaults.set(font.postScriptName, forKey: "tr_fontName")
        NotificationCenter.default.post(
            name: .readerFontDidChange,
            object: nil,
            userInfo: ["fontName": font.postScriptName]
        )
        return SharedFileImportResult(font: font, isTheme: false, isNew: fonts.count != count)
    }

    @discardableResult
    func importTheme(_ url: URL) async throws -> ReaderImportedTheme {
        let data = try await Task.detached { try Self.readFile(url) }.value
        return try await importThemeData(data)
    }

    func importThemeData(_ data: Data) async throws -> ReaderImportedTheme {
        guard data.count <= 32 * 1024 * 1024,
              let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let title = dict["title"] as? String else { throw ReaderAppearanceError.invalid("错误的 XMS 主题文件。") }
        let rawStyle = dict["imgStyle"] as? NSNumber
        guard dict["imgStyle"] == nil || rawStyle != nil,
              let style = ReaderBackgroundStyle(rawValue: rawStyle?.intValue ?? 0),
              rawStyle == nil || rawStyle!.doubleValue == Double(style.rawValue) else {
            throw ReaderAppearanceError.invalid("主题图片样式无效。")
        }
        let background = try ReaderAppearanceColor.referenceColor(dict["bg"], fallback: "F5F0E6")
        let text = try ReaderAppearanceColor.referenceColor(dict["content"], fallback: "242424")
        let secondary = try ReaderAppearanceColor.referenceColor(dict["header"], fallback: "666666")
        var imageData: Data?
        var bundledImage: String?
        if let value = dict["imgData"] {
            guard let bytes = value as? Data else { throw ReaderAppearanceError.invalid("主题内嵌图片无效。") }
            imageData = bytes
        } else if let imageName = dict["img"] as? String, !imageName.isEmpty {
            let name = (imageName as NSString).lastPathComponent
                .replacingOccurrences(of: "@2x", with: "").replacingOccurrences(of: "@3x", with: "")
            let asset = (name as NSString).deletingPathExtension
            guard ReaderThemeOption.presets.contains(where: { $0.id == asset }) else {
                throw ReaderAppearanceError.invalid("主题缺少内嵌背景图片，请使用包含图片的 XMS 文件。")
            }
            bundledImage = asset
        } else if dict["img"] != nil && !(dict["img"] is String) {
            throw ReaderAppearanceError.invalid("主题图片字段无效。")
        }
        return try await addTheme(title: title, imageData: imageData, bundledImage: bundledImage,
                                  style: style, background: background, text: text, secondary: secondary)
    }

    func exportTheme(_ theme: ReaderImportedTheme) throws -> Data {
        var dict: [String: Any] = ["title": theme.title, "imgStyle": theme.style.rawValue,
                                 "bg": ReaderAppearanceColor.referenceRGB(theme.backgroundHex),
                                 "content": ReaderAppearanceColor.referenceRGB(theme.textHex),
                                 "header": ReaderAppearanceColor.referenceRGB(theme.secondaryHex)]
        if let fileName = theme.imageFileName {
            dict["img"] = fileName
            dict["imgData"] = try Data(contentsOf: resourceURL(fileName))
        } else { dict["img"] = theme.bundledImageName ?? "" }
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
    }
}

extension ReaderAppearanceLibrary {
    /// 以实色打底并按原图点尺寸平铺生成不透明位图（供阅读器宿主与开书过渡共享）。
    static func makeTiledBackgroundImage(
        tile image: UIImage,
        size: CGSize,
        scale: CGFloat,
        baseColor: UIColor
    ) -> UIImage? {
        guard size.width > 0, size.height > 0,
              image.size.width > 0, image.size.height > 0,
              size.width.isFinite, size.height.isFinite,
              image.size.width.isFinite, image.size.height.isFinite else {
            return nil
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = (scale.isFinite && scale > 0) ? scale : 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            baseColor.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let tileW = image.size.width
            let tileH = image.size.height
            var y: CGFloat = 0
            while y < size.height {
                var x: CGFloat = 0
                while x < size.width {
                    image.draw(at: CGPoint(x: x, y: y))
                    x += tileW
                }
                y += tileH
            }
        }
    }
}
