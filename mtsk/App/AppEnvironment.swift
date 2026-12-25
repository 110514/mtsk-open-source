//
//  AppEnvironment.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation
import UIKit

extension Notification.Name {
    static let bookshelfDidChange = Notification.Name("bookshelf.didChange")
    static let readerFontDidChange = Notification.Name("reader.font.didChange")
}

/// 书架变更通知的事件语义，用于区分单书进度更新、单书增改/移除与批量重载。
/// 未携带事件载荷的旧通知按 `.bulkReload` 兜底，保持向后兼容。
enum BookshelfChangeEvent: Equatable, Sendable {
    case progressUpdated(bookID: String)
    case bookUpserted(bookID: String)
    case bookRemoved(bookID: String)
    case bulkReload

    private static let kindKey = "bookshelfChangeKind"
    private static let bookIDKey = "bookID"

    static func post(_ event: BookshelfChangeEvent, center: NotificationCenter = .default) {
        switch event {
        case .progressUpdated(let bookID):
            center.post(
                name: .bookshelfDidChange,
                object: bookID,
                userInfo: [kindKey: "progressUpdated", bookIDKey: bookID]
            )
        case .bookUpserted(let bookID):
            center.post(
                name: .bookshelfDidChange,
                object: bookID,
                userInfo: [kindKey: "bookUpserted", bookIDKey: bookID]
            )
        case .bookRemoved(let bookID):
            center.post(
                name: .bookshelfDidChange,
                object: bookID,
                userInfo: [kindKey: "bookRemoved", bookIDKey: bookID]
            )
        case .bulkReload:
            center.post(
                name: .bookshelfDidChange,
                object: nil,
                userInfo: [kindKey: "bulkReload"]
            )
        }
    }

    static func decode(from notification: Notification) -> BookshelfChangeEvent {
        let kind = notification.userInfo?[kindKey] as? String
        let bookID = (notification.userInfo?[bookIDKey] as? String ?? notification.object as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case "progressUpdated":
            if let bookID, !bookID.isEmpty { return .progressUpdated(bookID: bookID) }
            return .bulkReload
        case "bookUpserted":
            if let bookID, !bookID.isEmpty { return .bookUpserted(bookID: bookID) }
            return .bulkReload
        case "bookRemoved":
            if let bookID, !bookID.isEmpty { return .bookRemoved(bookID: bookID) }
            return .bulkReload
        case "bulkReload":
            return .bulkReload
        default:
            return .bulkReload
        }
    }

    var affectedBookID: String? {
        switch self {
        case .progressUpdated(let id), .bookUpserted(let id), .bookRemoved(let id):
            return id
        case .bulkReload:
            return nil
        }
    }

    /// 是否可能影响「搜索结果是否在书架」的成员集合或书名/作者键。
    var affectsMembershipOrIdentity: Bool {
        switch self {
        case .progressUpdated:
            return false
        case .bookUpserted, .bookRemoved, .bulkReload:
            return true
        }
    }
}

enum BuildFlavor: String, Codable, Sendable {
    case capability
    case `public`
}

struct SiteSpecificWebViewRule: Hashable, Sendable {
    let hostContains: [String]
    let actionIDs: [String]
    let skipURLContains: [String]
    let defaultWebViewJs: String
    let minimumDelay: TimeInterval
    let finishOnCommit: Bool

    init(
        hostContains: [String],
        actionIDs: [String],
        skipURLContains: [String] = [],
        defaultWebViewJs: String = "document.documentElement.outerHTML",
        minimumDelay: TimeInterval = 0,
        finishOnCommit: Bool = false
    ) {
        self.hostContains = hostContains
        self.actionIDs = actionIDs
        self.skipURLContains = skipURLContains
        self.defaultWebViewJs = defaultWebViewJs
        self.minimumDelay = minimumDelay
        self.finishOnCommit = finishOnCommit
    }

    func matches(descriptorURL: String, actionID: String, actionHost: String) -> Bool {
        let loweredURL = descriptorURL.lowercased()
        if skipURLContains.contains(where: { loweredURL.contains($0.lowercased()) }) {
            return false
        }

        if !actionIDs.isEmpty,
           !actionIDs.contains(where: { $0.caseInsensitiveCompare(actionID) == .orderedSame }) {
            return false
        }

        let resolvedHost = URL(string: descriptorURL)?.host?.lowercased()
            ?? URL(string: actionHost)?.host?.lowercased()
            ?? ""
        return hostContains.isEmpty
            || hostContains.contains { resolvedHost.contains($0.lowercased()) }
    }

    static let defaultRules: [SiteSpecificWebViewRule] = [
        SiteSpecificWebViewRule(
            hostContains: ["linovelib.com", "bilinovel.com"],
            actionIDs: ["chapterList"],
            skipURLContains: ["/api/"],
            minimumDelay: 5,
            finishOnCommit: true
        )
    ]
}

struct AppEnvironment: Sendable {
    let buildFlavor: BuildFlavor
    let maxSearchConcurrency: Int
    let maxChapterPageCount: Int
    let requestTimeout: TimeInterval
    let javaScriptTimeout: TimeInterval
    let siteSpecificWebViewRules: [SiteSpecificWebViewRule]

    init(
        buildFlavor: BuildFlavor,
        maxSearchConcurrency: Int,
        maxChapterPageCount: Int,
        requestTimeout: TimeInterval,
        javaScriptTimeout: TimeInterval,
        siteSpecificWebViewRules: [SiteSpecificWebViewRule] = SiteSpecificWebViewRule.defaultRules
    ) {
        self.buildFlavor = buildFlavor
        self.maxSearchConcurrency = maxSearchConcurrency
        self.maxChapterPageCount = maxChapterPageCount
        self.requestTimeout = requestTimeout
        self.javaScriptTimeout = javaScriptTimeout
        self.siteSpecificWebViewRules = siteSpecificWebViewRules
    }

    var allowsInsecureHTTP: Bool {
        buildFlavor == .capability
    }

    /// 书源流量不校验证书，与 Android Legado 对齐：它的 OkHttp 客户端全局装的是
    /// `SSLHelper.unsafeSSLSocketFactory + unsafeTrustManager + unsafeHostnameVerifier`
    /// （`HttpHelper.kt:63-66`），所有书源请求都不校验证书。
    ///
    /// 之前只有 capability 构建放开，证书过期/自签的站点在正式版直接连不上：2026-10-24 的
    /// 86 源实测里，m.manhuatai.com、m.iyouman.com、www.8kana.com 普通校验全部失败，
    /// 关掉校验就是 200/301（docs/SOURCE_PACK_COMPATIBILITY_2026-10-24.md）。用户据此决定对齐 Legado。
    ///
    /// 范围仅限书源流量（`LegadoHTTPTransport` 与 JS 桥接的原生会话）；App 自身的更新检查、
    /// WebDAV 备份等不走这条链路，仍按系统默认校验。
    var allowsInsecureCertificates: Bool { true }

    static let current = AppEnvironment(
        buildFlavor: {
            #if DEBUG
            return .capability
            #else
            return .public
            #endif
        }(),
        // 与 Legado 默认 threadCount 一致。iPhone SE（A9，双核）实测 86 源搜索：9 → 约 92 秒，
        // 32 → 约 49 秒，结果数和失败数不变。约一半的源是死源，每个都占着一个并发位等超时；
        // 同步 JS 仍由 `SourcePipelineAdmission` 按核数限流，所以调高不会压垮 CPU。
        maxSearchConcurrency: 32,
        maxChapterPageCount: 5,
        requestTimeout: 60,
        javaScriptTimeout: 3
    )
}

enum BookshelfSortMode: String, CaseIterable, Identifiable {
    case mixed = "3"
    case readingTime = "0"
    case addedTime = "1"
    case updateTime = "2"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .readingTime:
            return String(localized: "按阅读时间")
        case .addedTime:
            return String(localized: "按添加时间")
        case .updateTime:
            return String(localized: "按更新时间")
        case .mixed:
            return String(localized: "综合排序")
        }
    }

    static func fromPersistedValue(_ value: String?) -> BookshelfSortMode {
        BookshelfSortMode(rawValue: value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? .mixed
    }
}

enum BookshelfUpdatePolicy: String, CaseIterable, Identifiable {
    case disabled = "0"
    case onLaunch = "-1"
    case everyTenMinutes = "600"
    case everyHalfHour = "1800"
    case everyHour = "3600"
    case everyDay = "86400"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .disabled:
            return String(localized: "不自动更新")
        case .onLaunch:
            return String(localized: "启动App时更新")
        case .everyTenMinutes:
            return String(localized: "十分钟更新一次")
        case .everyHalfHour:
            return String(localized: "半小时更新一次")
        case .everyHour:
            return String(localized: "一个小时更新一次")
        case .everyDay:
            return String(localized: "二十四小时更新一次")
        }
    }

    static func fromPersistedValue(_ value: String?) -> BookshelfUpdatePolicy {
        BookshelfUpdatePolicy(rawValue: value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? .everyHalfHour
    }

    /// 追更提醒 PR1：后台定时检查的间隔。`disabled`/`onLaunch` 不参与后台调度——
    /// 选了这两项时，追更只在打开本书或手动下拉书架时发生，不会被系统唤醒到后台检查。
    var backgroundRefreshInterval: TimeInterval? {
        switch self {
        case .disabled, .onLaunch: return nil
        case .everyTenMinutes, .everyHalfHour, .everyHour, .everyDay: return TimeInterval(rawValue)
        }
    }
}

enum ReaderChineseConversionMode: Int, CaseIterable, Identifiable {
    case original = 0
    case simplified = 1
    case traditional = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .original:
            return String(localized: "保持原文")
        case .simplified:
            return String(localized: "简体")
        case .traditional:
            return String(localized: "繁体")
        }
    }
}

enum ReaderStatusBarMode: Int, CaseIterable, Identifiable {
    case hidden = 0
    case light = 1
    case dark = 3
    case automatic = 4

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .hidden:
            return String(localized: "不显示")
        case .light:
            return String(localized: "白色状态栏")
        case .dark:
            return String(localized: "黑色状态栏")
        case .automatic:
            return String(localized: "随背景")
        }
    }
}

enum ReaderPopGestureMode: Int, CaseIterable, Identifiable {
    case disabled = 0
    case guarded = 1
    case always = 2

    static let comicPopGestureKey = "cr_popGestureType"

    /// 旧的侧滑偏好只迁移到漫画，小说动作完全由四向手势决定。
    static func migrateComicPopGestureIfNeeded(defaults: UserDefaults = .standard) {
        if defaults.object(forKey: comicPopGestureKey) == nil,
           let legacy = defaults.object(forKey: "r_popGestureType") as? Int {
            defaults.set(legacy, forKey: comicPopGestureKey)
        }
    }

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .disabled:
            return String(localized: "禁用")
        case .guarded:
            return String(localized: "工具栏显示后返回")
        case .always:
            return String(localized: "始终允许边缘返回")
        }
    }
}

struct ReaderFontOption: Identifiable, Hashable {
    let title: String
    let fontName: String
    let detail: String
    let previewImage: String?

    var id: String { fontName }

    var isAvailable: Bool { fontName.isEmpty || !Self.normalizedFontName(fontName).isEmpty }

    static let presets: [ReaderFontOption] = [
        ReaderFontOption(title: String(localized: "系统默认"), fontName: "", detail: String(localized: "常规"), previewImage: nil),
        ReaderFontOption(title: String(localized: "苹方"), fontName: "PingFangSC-Regular", detail: String(localized: "常规"), previewImage: "PingFangSC-Regular"),
        ReaderFontOption(title: String(localized: "宋体"), fontName: "STSong", detail: String(localized: "华文"), previewImage: "STSong"),
        ReaderFontOption(title: String(localized: "细黑"), fontName: "STXihei", detail: String(localized: "华文"), previewImage: "STXihei"),
        ReaderFontOption(title: String(localized: "楷体"), fontName: "STKaiti", detail: String(localized: "华文"), previewImage: "STKaiti"),
        ReaderFontOption(title: String(localized: "隶变"), fontName: "STLibianSC-Regular", detail: String(localized: "华文"), previewImage: "STLibianSC-Regular"),
        ReaderFontOption(title: String(localized: "圆体"), fontName: "STYuanti-SC-Regular", detail: String(localized: "华文"), previewImage: "STYuanti-SC-Regular"),
        ReaderFontOption(title: String(localized: "兰亭"), fontName: "FZLTXHK--GBK1-0", detail: String(localized: "方正"), previewImage: "FZLTXHK--GBK1-0"),
        ReaderFontOption(title: String(localized: "翩翩体"), fontName: "HanziPenSC-W3", detail: String(localized: "华康"), previewImage: "HanziPenSC-W3"),
        ReaderFontOption(title: String(localized: "娃娃体"), fontName: "DFWaWaSC-W5", detail: String(localized: "华康"), previewImage: "DFWaWaSC-W5"),
        ReaderFontOption(title: String(localized: "手札体"), fontName: "HannotateSC-W5", detail: String(localized: "华康"), previewImage: "HannotateSC-W5"),
        ReaderFontOption(title: String(localized: "雅痞体"), fontName: "YuppySC-Regular", detail: String(localized: "蒙纳"), previewImage: "YuppySC-Regular"),
        ReaderFontOption(title: String(localized: "凌慧体"), fontName: "MLingWaiMedium-SC", detail: String(localized: "蒙纳"), previewImage: "MLingWaiMedium-SC")
    ]

    static func title(for fontName: String) -> String {
        presets.first(where: { $0.fontName == normalizedFontName(fontName) })?.title
            ?? (normalizedFontName(fontName).isEmpty ? String(localized: "系统默认") : fontName)
    }

    static func normalizedFontName(_ fontName: String) -> String {
        switch fontName {
        case "STHeitiSC-Light":
            return UIFont(name: "STXihei", size: 20) != nil ? "STXihei" : ""
        default:
            return !fontName.isEmpty && UIFont(name: fontName, size: 20) != nil ? fontName : ""
        }
    }
}
