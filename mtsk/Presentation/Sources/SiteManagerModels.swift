//
//  SiteManagerModels.swift
//  mtsk
//
//  Split from SiteManagerReplicaView.swift.
//

import SwiftUI

enum SiteReplicaStateFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case enabled = "启用"
    case disabled = "禁用"

    var id: String { rawValue }
}

/// 按书源格式筛（香色 / 阅读 / JS），与启用状态、搜索叠加。
enum SiteReplicaFormatFilter: String, CaseIterable, Identifiable {
    case all = "全部格式"
    case xiangse = "香色"
    case legado = "阅读"
    case js = "JS"

    var id: String { rawValue }

    var format: SourceFormat? {
        switch self {
        case .all: return nil
        case .xiangse: return .xiangse
        case .legado: return .legado
        case .js: return .js
        }
    }
}

enum SiteReplicaType: String, CaseIterable, Identifiable {
    case text = "小说"
    case comic = "漫画"
    case audio = "音频"
    case video = "视频"

    var id: String { rawValue }

    var sourceTypeValue: String {
        switch self {
        case .text:
            return "text"
        case .comic:
            return "comic"
        case .audio:
            return "audio"
        case .video:
            return "video"
        }
    }

    init(sourceTypeValue: String) {
        switch sourceTypeValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "comic":
            self = .comic
        case "audio":
            self = .audio
        case "video":
            self = .video
        default:
            self = .text
        }
    }
}

/// 右侧悬浮索引栏与分节按位置对应：0=TOP，1=小说，2=漫画，3=音频，4=视频。
enum SiteManagerSectionIndex {
    static let titles = ["TOP", "小说", "漫画", "音频", "视频"]
    static let letters = ["Top", "小", "漫", "音", "视"]

    static func title(for section: Int) -> String { titles.indices.contains(section) ? titles[section] : "" }
    static func letter(for section: Int) -> String { letters.indices.contains(section) ? letters[section] : "" }
}

/// 点按悬浮索引栏后让表格滚到对应分节。`id` 区分同一分节的重复点按。
struct SiteManagerTableScrollRequest: Equatable {
    let id = UUID()
    let section: Int
}

/// 按书源分组标签筛（书源自带 `bookSourceGroup` 多值字段），
/// 与启用状态、格式、搜索叠加；一个书源可同时属多个分组。
enum SiteReplicaGroupFilter: Hashable {
    case all
    case ungrouped
    case group(String)

    var title: String {
        switch self {
        case .all:
            return String(localized: "全部")
        case .ungrouped:
            return String(localized: "未分组")
        case .group(let name):
            return name
        }
    }
}

/// 书源管理页排序模式：二选一（默认 `.manual` 保持老用户手动顺序，点「手动排序」同时可拖拽调整）。
enum SiteManagerSortMode: String, CaseIterable, Identifiable, Sendable {
    static let storageKey = "site_manager_sort_mode"

    case quality
    case manual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: return String(localized: "手动排序")
        case .quality: return String(localized: "按质量排序")
        }
    }
}

/// 书源管理页「状态与类型」客观筛选项（精简为高价值维护维度，不与用户分组冲突）。
enum SiteReplicaSmartFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case highQuality = "主力高分"
    case discoverOnly = "仅发现"
    case mirrorGroup = "同站镜像"
    case failing = "屡次失败"

    var id: String { rawValue }
}

/// 书源列表行第二行展示的结构化元数据（状态圆点 + 精简文本），避免 Cell 内重复拼装与字符串解析。
struct SiteManagerRowMeta: Equatable, Sendable {
    enum StatusTone: Equatable, Sendable {
        case none
        case healthy
        case caution
        case failing
    }

    let statusTone: StatusTone
    let text: String
    let isEmphasizedFailing: Bool
}
