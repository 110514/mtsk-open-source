//
//  SourceGroupTags.swift
//  mtsk
//
//  书源分组标签的统一解析、序列化与校验。
//  分组是书源自带的多值字段（legado `bookSourceGroup` / sources 表 `source_group`），
//  以半角/全角逗号、分号与竖线分隔多个标签。解析入口只此一处，避免分隔符集合在各处漂移。
//

import Foundation

enum SourceGroupTags {
    static let separators = CharacterSet(charactersIn: ",，;；|")

    /// 原始分组字符串 → 去首尾空白、去掉空段的标签列表（保持书写顺序）。
    static func parse(_ raw: String?) -> [String] {
        (raw ?? "")
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 标签列表 → 原始分组字符串。半角逗号连接，与 legado 导出格式一致。
    static func serialize(_ tags: [String]) -> String {
        tags.joined(separator: ",")
    }

    /// 多个书源共有的标签（批量编辑时的预选集），顺序跟随首个书源的书写顺序。
    static func commonTags(among rawGroups: [String?]) -> [String] {
        let parsed = rawGroups.map(parse)
        guard let first = parsed.first, !first.isEmpty else { return [] }
        return first.filter { tag in parsed.dropFirst().allSatisfy { $0.contains(tag) } }
    }

    /// 筛选菜单与设置分组弹层里标签的展示顺序：小说 → 漫画 → 音频 → 视频 → 其他，
    /// 与列表分节顺序一致（标签可能带前缀 emoji 或空格，按关键字包含判断）；同一档内按本地化名称排序。
    static func sortedForDisplay(_ tags: [String]) -> [String] {
        tags.sorted { lhs, rhs in
            let left = displayKeywords.firstIndex { lhs.contains($0) } ?? displayKeywords.count
            let right = displayKeywords.firstIndex { rhs.contains($0) } ?? displayKeywords.count
            return left != right ? left < right : lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    private static let displayKeywords = ["小说", "漫画", "音频", "视频"]

    /// 新建标签校验：1 至 40 字、不含分隔符。返回 nil 表示合法。
    /// 长度上限与书架自定义分组一致；分隔符一旦混入，解析就会把一个分组拆成多个。
    static func validationError(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 40 else {
            return "请输入 1 至 40 个字的分组名称。"
        }
        if trimmed.unicodeScalars.contains(where: { separators.contains($0) }) {
            return "分组名称不能包含逗号、分号或竖线。"
        }
        return nil
    }

    /// 重命名分组标签：将书源中的 `oldTag` 替换为 `newTag`，保持原顺序并去重；未命中时返回 nil。
    static func replacing(tag oldTag: String, with newTag: String, in raw: String?) -> String? {
        let trimmedNew = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldTag.isEmpty, !trimmedNew.isEmpty, oldTag != trimmedNew else { return nil }
        let original = parse(raw)
        guard original.contains(oldTag) else { return nil }
        var seen = Set<String>()
        var updated: [String] = []
        updated.reserveCapacity(original.count)
        for tag in original {
            let candidate = (tag == oldTag) ? trimmedNew : tag
            if seen.insert(candidate).inserted {
                updated.append(candidate)
            }
        }
        return serialize(updated)
    }

    /// 删除分组标签：仅摘除 `tag` 本身，保留该书源的其余分组；未命中时返回 nil。
    static func removing(tag target: String, from raw: String?) -> String? {
        guard !target.isEmpty else { return nil }
        let original = parse(raw)
        guard original.contains(target) else { return nil }
        return serialize(original.filter { $0 != target })
    }

    /// 清理导入脏分组（剥离装饰 emoji、变体选择符、组合圆圈与营销符号，并去重保留合法短分组）。
    /// 仅供用户在书源管理页预览并确认后调用，绝不静默修改数据库。
    static func cleanedTags(from raw: String?) -> [String] {
        let original = parse(raw)
        var seen = Set<String>()
        var cleaned: [String] = []
        let trimSet = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "·•-_—~|[]【】()（）♡♥★☆✓✔✦✧❀❁❂❃❄❅❆"))
        for tag in original {
            let filteredScalars = tag.unicodeScalars.filter { scalar in
                if scalar.properties.isEmojiPresentation
                    || (scalar.properties.isEmoji && !scalar.isASCII)
                    || scalar.properties.isEmojiModifier
                    || scalar.properties.isVariationSelector
                    || scalar.properties.isJoinControl {
                    return false
                }
                switch scalar.properties.generalCategory {
                case .enclosingMark, .otherSymbol, .control, .format:
                    return false
                default:
                    return true
                }
            }
            var leadingTrimmed = Array(filteredScalars)
            while let first = leadingTrimmed.first,
                  first.properties.generalCategory == .nonspacingMark
                  || first.properties.generalCategory == .spacingMark {
                leadingTrimmed.removeFirst()
            }
            let candidate = String(String.UnicodeScalarView(leadingTrimmed))
                .trimmingCharacters(in: trimSet)
            guard !candidate.isEmpty else { continue }
            // 丢弃纯标点/符号残留，但保留合法单字中文/字母分组（如「漫」「听」）。
            let hasWordChar = candidate.unicodeScalars.contains {
                $0.properties.isAlphabetic || $0.properties.numericType != nil
            }
            guard hasWordChar else { continue }
            let key = candidate.lowercased()
            if seen.insert(key).inserted {
                cleaned.append(candidate)
            }
        }
        return cleaned
    }
}
