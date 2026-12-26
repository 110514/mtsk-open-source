//
//  PremiumCatalog.swift
//  mtsk
//
//  内购商品、权益与付费功能的对应关系。
//
//  购买权益由 StoreKit 交易决定；测试构建另有 Pro 授权（见 `EntitlementStore`）。这里描述「哪个商品给哪种权益、
//  哪个功能需要哪种权益」。新增付费功能时只在这里加一个 case，挂锁处统一问
//  `EntitlementStore.isUnlocked(_:)`。
//
//  计划与边界见 docs/IAP_PREMIUM_PLAN_2026-11-04.md。
//

import Foundation

/// App Store Connect 里配置的商品。rawValue 就是产品 ID，改动前要先在后台建好同名商品。
enum PremiumProduct: String, CaseIterable, Sendable, Hashable {
    /// 终身版：非消耗型。
    case proLifetime = "com.mantou.mtsk.pro.lifetime"
    /// AI 听书：同一订阅组里的月付、年付两档。
    case aiListeningMonthly = "com.mantou.mtsk.tts.monthly"
    case aiListeningYearly = "com.mantou.mtsk.tts.yearly"

    var entitlement: PremiumEntitlement {
        switch self {
        case .proLifetime: return .pro
        case .aiListeningMonthly, .aiListeningYearly: return .aiListening
        }
    }

    var isSubscription: Bool {
        switch self {
        case .proLifetime: return false
        case .aiListeningMonthly, .aiListeningYearly: return true
        }
    }

    static var allIDs: [String] { allCases.map(\.rawValue) }

    /// Only products whose paid features are implemented and configured for sale.
    /// Keep historical subscription IDs for verified entitlement/restore handling.
    static let offered: [PremiumProduct] = [.proLifetime]
}

/// 用户实际持有的权益。
enum PremiumEntitlement: String, CaseIterable, Sendable, Hashable {
    case pro
    case aiListening

    var title: String {
        switch self {
        case .pro: return "Pro 终身版"
        case .aiListening: return "AI 听书"
        }
    }
}

/// 需要权益才能使用的功能。免费功能不在这里出现。
enum PremiumFeature: String, CaseIterable, Sendable, Hashable {
    case themeImport
    /// 内置的付费主题。
    case premiumThemes
    case customFonts
    case readerWallpaper
    case readerBookAppearance
    case alternateAppIcons
    case multiRoleListening
    case customThirdPartyTTS
    case officialUnlimitedListening
    case dialogueHighlight
    case backupExport
    case iCloudBackup
    case webDAVAutoSync
    case lanReading
    case unlimitedBatchCache
    case officialAIListening

    var requiredEntitlement: PremiumEntitlement {
        switch self {
        case .themeImport, .premiumThemes, .customFonts, .readerWallpaper, .readerBookAppearance, .alternateAppIcons,
             .multiRoleListening, .customThirdPartyTTS, .officialUnlimitedListening, .dialogueHighlight,
             .backupExport, .iCloudBackup, .webDAVAutoSync, .lanReading, .unlimitedBatchCache:
            return .pro
        case .officialAIListening:
            return .aiListening
        }
    }

    var title: String {
        switch self {
        case .themeImport: return "导入并启用自定义主题"
        case .premiumThemes: return String(localized: "灯下与夜阑主题")
        case .customFonts: return "导入自定义字体"
        case .readerWallpaper: return "更换与导入阅读壁纸"
        case .readerBookAppearance: return "每本书的日夜阅读方案"
        case .alternateAppIcons: return String(localized: "更换应用图标")
        case .multiRoleListening: return "多人朗读"
        case .customThirdPartyTTS: return String(localized: "自定义第三方听书语音与语音包")
        case .officialUnlimitedListening: return String(localized: "官方听书模型不限时长")
        case .dialogueHighlight: return "对话高亮"
        case .backupExport: return "导出备份与书库"
        case .iCloudBackup: return "iCloud 备份与恢复"
        case .webDAVAutoSync: return "WebDAV 后台自动同步"
        case .lanReading: return String(localized: "局域网阅读")
        case .unlimitedBatchCache: return "批量缓存不限章节"
        case .officialAIListening: return "官方 AI 听书"
        }
    }

    static func marketedFeatures(for entitlement: PremiumEntitlement) -> [PremiumFeature] {
        [.multiRoleListening, .customThirdPartyTTS,
         .premiumThemes, .themeImport, .customFonts, .readerWallpaper, .readerBookAppearance, .alternateAppIcons,
         .dialogueHighlight, .lanReading, .backupExport, .iCloudBackup]
            .filter { $0.requiredEntitlement == entitlement }
    }

    static func features(for entitlement: PremiumEntitlement) -> [PremiumFeature] {
        allCases.filter { $0.requiredEntitlement == entitlement }
    }
}

/// Release always exposes the purchase entry. Debug retains a launch-only override
/// for regression checks of the historical hidden-entry behavior.
enum PremiumAvailability {
    static let entryVisibleKey = "premium.entryVisible"

    static func isEntryVisible(_ defaults: UserDefaults = .standard) -> Bool {
        #if DEBUG
        guard defaults.object(forKey: entryVisibleKey) != nil else { return true }
        return defaults.bool(forKey: entryVisibleKey)
        #else
        return true
        #endif
    }
}
