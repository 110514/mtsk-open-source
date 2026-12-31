import Foundation

/// 书源手动排序的纯逻辑：编号、拖动钳制与进入条件。
///
/// 顺序只有一个全局序列，存 `sources.custom_order`（升序）；管理页的
/// TOP / 小说 / 漫画 / 音频 / 视频分区只是视图。拖动只在分区内进行，
/// 落库时按当前全量显示序（分区顺序展平）整体重编号，避免分区内编号
/// 在全局产生同值交错。搜索候选、发现页选源与执行索引本来就按
/// `custom_order` 升序取源，手动顺序因此同时决定搜索优先级。
enum SourceManualOrderPolicy {
    /// 重编号步长：留出间隔，新导入书源追加到末尾时不用整表重排。
    static let step = 10

    /// 按展平后的显示序生成 `(alias, order)`，从 `step` 起递增。
    /// 输入含重复 alias 时只保留首次出现（fail-closed，不写重复行）。
    static func renumberedOrders(flattenedAliases: [String]) -> [(alias: String, order: Int)] {
        var seen = Set<String>()
        var orders: [(alias: String, order: Int)] = []
        orders.reserveCapacity(flattenedAliases.count)
        for alias in flattenedAliases where !alias.isEmpty && seen.insert(alias).inserted {
            orders.append((alias: alias, order: (orders.count + 1) * step))
        }
        return orders
    }

    /// 把一次拖动应用到分区 id 表：目标分区钳制为源分区（跨区拖动意味着
    /// 改置顶/改类型，不是排序），行号钳制到分区范围内。
    /// 源位置无效时原样返回，调用方据此判定无变化、不落库。
    static func movedSectionIDs(
        _ sections: [[String]],
        fromSection: Int, fromRow: Int,
        toSection: Int, toRow: Int
    ) -> [[String]] {
        guard sections.indices.contains(fromSection),
              sections[fromSection].indices.contains(fromRow) else {
            return sections
        }
        var result = sections
        let moved = result[fromSection].remove(at: fromRow)
        let clampedRow = min(max(toRow, 0), result[fromSection].count)
        result[fromSection].insert(moved, at: clampedRow)
        return result
    }

    /// 进入排序模式的门槛（fail-closed）：筛选/搜索子集拖动后全局编号
    /// 无定义，不可见行会插队；批量编辑、检测、导入进行中完成回调会
    /// 整表刷新，打断拖动。任一不满足都不许进入。
    static func canEnterSortMode(
        isFiltered: Bool,
        isBatchEditing: Bool,
        isCheckingSources: Bool,
        isImporting: Bool,
        sourceCount: Int
    ) -> Bool {
        !isFiltered && !isBatchEditing && !isCheckingSources && !isImporting && sourceCount > 1
    }

    /// 分区内展示比较：手动顺序升序为主键；旧数据全 0/同值时以权重
    /// 降序、名称升序兜底，与手动排序上线前的显示一致，不跳变。
    static func isOrderedBefore(
        _ lhs: (customOrder: Int, weight: Int, name: String),
        _ rhs: (customOrder: Int, weight: Int, name: String)
    ) -> Bool {
        if lhs.customOrder != rhs.customOrder { return lhs.customOrder < rhs.customOrder }
        if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }
}

/// 本机已确认手动排序标记（区分“用户手排/备份恢复的有效顺序”与“外部导入自带 customOrder”）。
/// 纯 Foundation + UserDefaults，不修改 `sources` 表结构；缺键默认空集。
final class SourceManualOrderConfirmationStore: @unchecked Sendable {
    static let shared = SourceManualOrderConfirmationStore()
    static let storageKey = "sourceManualOrder.confirmedAliases.v1"

    private let box: UserDefaultsLockedBox<Set<String>>

    init(defaults: UserDefaults = .standard) {
        self.box = UserDefaultsLockedBox(
            defaults: defaults,
            read: { defaults in
                Set(defaults.stringArray(forKey: Self.storageKey) ?? [])
            },
            write: { defaults, previous, next in
                guard next != previous else { return }
                if next.isEmpty {
                    defaults.removeObjectIfPresent(forKey: Self.storageKey)
                } else {
                    defaults.set(next.sorted(), forKey: Self.storageKey)
                }
            }
        )
    }

    func confirmedAliases() -> Set<String> {
        box.read()
    }

    func markConfirmed(aliases: some Sequence<String>) {
        let valid = aliases.filter { !$0.isEmpty }
        guard !valid.isEmpty else { return }
        box.mutate { current in
            let before = current.count
            current.formUnion(valid)
            return current.count != before
        }
    }

    func remove(aliases: some Sequence<String>) {
        let targets = Array(aliases)
        guard !targets.isEmpty else { return }
        box.mutate { current in
            let before = current.count
            current.subtract(targets)
            return current.count != before
        }
    }

    func clear() {
        box.mutate { current in
            guard !current.isEmpty else { return false }
            current.removeAll()
            return true
        }
    }
}
