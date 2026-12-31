//
//  SourceMirrorStore.swift
//  mtsk
//
//  哪些书源其实是同一个站：同一次搜索里，返回的结果列表逐条、按同样顺序完全一样。
//
//  10-28 真机（906 源搜「斗破」）：20 多个「♡⃝.笔趣阁xx」换了域名，后端是同一个，每个都返回同样的
//  80 条，各占一个 WebView 名额加载 2–8 秒。结果去重后合成一条，用户看不出多了什么，只是搜得慢。
//  只看规则模板会误伤：很多不相干的站用同一套建站程序、同样的规则，书库却不同。所以按结果判断。
//
//  判定规则：
//  - 只看第一页的全局搜索；某个源这一轮至少返回 `minimumItems` 条，才有资格比；
//  - 签名是前 `signatureLength` 条的「书名|作者」按原顺序拼起来——同一后端连排序都一样；
//  - 签名相同的源记为一组；同组的源这一轮都答了、结果却不同，才拆开（证据以最新一轮为准）；
//  - 这一轮没参与比较、或同组只有自己参与的源，旧记录保留。
//  站点管理据此提示「每组只留一个」，决定权留给用户，不自动禁用。
//

import Foundation

final class SourceMirrorStore: @unchecked Sendable {
    static let shared = SourceMirrorStore()

    static let minimumItems = 8
    static let signatureLength = 20

    private static let key = "sourceMirror.groupByAlias"
    private let box: UserDefaultsLockedBox<[String: String]>

    init(defaults: UserDefaults = .standard) {
        self.box = UserDefaultsLockedBox(
            defaults: defaults,
            read: { defaults in
                defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
            },
            write: { defaults, previous, next in
                guard next != previous else { return }
                if next.isEmpty {
                    defaults.removeObjectIfPresent(forKey: Self.key)
                } else {
                    defaults.set(next, forKey: Self.key)
                }
            }
        )
    }

    /// 一个源这一轮结果的签名；条数不够就是 nil（不参与比较）。
    static func signature(of items: [SearchBookItem]) -> String? {
        guard items.count >= minimumItems else { return nil }
        return items.prefix(signatureLength)
            .map { "\(normalized($0.bookName))|\(normalized($0.author ?? ""))" }
            .joined(separator: "\n")
    }

    /// 按一轮搜索的签名记账。
    ///
    /// 组号固定（取组里名字最小的 alias），换关键词不会变：
    /// 1. 先看分歧：同组里这一轮都给出签名、签名却不同的，按签名拆开；拆出来只剩一个的离组；
    /// 2. 再合并：这一轮签名相同的源归到一组，原来分属不同组的整组并过来；
    /// 只有自己一个参与比较（同组其他源超时或没搜到）不算分歧，记录不动。
    func record(signatures: [String: String]) {
        guard !signatures.isEmpty else { return }
        box.mutate { groups in
            let before = groups

            var membersByGroup: [String: [String]] = [:]
            for (alias, groupID) in groups { membersByGroup[groupID, default: []].append(alias) }
            for (_, members) in membersByGroup {
                var bySignature: [String: [String]] = [:]
                for alias in members {
                    if let signature = signatures[alias] { bySignature[signature, default: []].append(alias) }
                }
                guard bySignature.count > 1 else { continue }
                for (_, part) in bySignature {
                    if part.count == 1 {
                        groups[part[0]] = nil
                    } else {
                        let id = Self.groupID(for: part)
                        for alias in part { groups[alias] = id }
                    }
                }
            }

            var aliasesBySignature: [String: [String]] = [:]
            for (alias, signature) in signatures { aliasesBySignature[signature, default: []].append(alias) }
            for (_, aliases) in aliasesBySignature where aliases.count >= 2 {
                let mergedIDs = Set(aliases.compactMap { groups[$0] })
                let members = Set(aliases).union(groups.filter { mergedIDs.contains($0.value) }.map(\.key))
                let id = Self.groupID(for: Array(members))
                for alias in members { groups[alias] = id }
            }
            return groups != before
        }
    }

    private static func groupID(for aliases: [String]) -> String {
        aliases.min() ?? ""
    }

    /// 在给定的书源里，至少两个同组的才算一组；组内与组间都按名字排好。
    func groups(among aliases: some Sequence<String>) -> [[String]] {
        let present = Set(aliases)
        let stored = box.read()
        var byGroup: [String: [String]] = [:]
        for (alias, groupID) in stored where present.contains(alias) {
            byGroup[groupID, default: []].append(alias)
        }
        return byGroup.values
            .filter { $0.count >= 2 }
            .map { $0.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
            .sorted { $0[0].localizedStandardCompare($1[0]) == .orderedAscending }
    }

    /// 删除书源时清掉记录。
    func reset(aliases: some Sequence<String>) {
        let targets = Array(aliases)
        guard !targets.isEmpty else { return }
        box.mutate { groups in
            let before = groups.count
            for alias in targets { groups[alias] = nil }
            return groups.count != before
        }
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
