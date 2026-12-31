//
//  SourceSearchHealthStore.swift
//  mtsk
//
//  日常搜索里每个书源连续失败了多少次。
//
//  86 个源的实测里，56 个每次搜索都失败（Android 同样失败，站点侧的问题），它们贡献 0 条结果，
//  却每次都占一个最长 20 秒的超时名额——全源搜索要 40–120 秒收敛主要就是它们拖的。
//  「检测站点」能查出来，但它是用户手动发起的一次性任务；这里把每次搜索的结论累计下来，
//  站点管理页据此标出「搜索屡次失败」并提供一键禁用，决定权留给用户，不自动禁用。
//
//  计数规则：
//  - 有一次成功就清零；失败（不含 `[blocked]`，那是登录/验证一类需要用户处理的）+1
//  - 只在整轮搜索至少有一个源出了结果时才记账：全军覆没多半是用户断网，不是书源坏了
//  - 用户中途停止的搜索不会走到记账这一步
//
//  同时累计成功/失败总次数（同一记账口径），供推荐采样合成健康分（成功率）；
//  站点管理页的标红口径不变，仍只看连续失败。
//

import Foundation

extension UserDefaults {
    /// 仅当键确实存在时删除，避免空键 `removeObject(forKey:)` 白发 `didChangeNotification`（见 CookieManager）。
    func removeObjectIfPresent(forKey key: String) {
        guard object(forKey: key) != nil else { return }
        removeObject(forKey: key)
    }
}

/// 线程安全的 `UserDefaults` 状态容器（无常驻缓存，读写直连 `UserDefaults` 并在写入窗口期以内存快照防脏读）。
/// - 严格锁偏序：`writeLock < SwiftUI 内部更新锁 < stateLock < CFPreferences`；
/// - 读路径仅持 `stateLock`，绝不等待 `writeLock`；
/// - 写路径先在 `stateLock` 内更新在途快照并释放 `stateLock`，再在 `writeLock` 保护下同步落盘，
///   消除后台线程持读锁触发 SwiftUI `@AppStorage` 通知导致的 AB-BA 死锁，同时保证写入严格串行且同步可见。
final class UserDefaultsLockedBox<Value>: @unchecked Sendable {
    private let defaults: UserDefaults
    private let readFromDefaults: (UserDefaults) -> Value
    private let writeToDefaults: (UserDefaults, Value, Value) -> Void

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var inFlightWriteCount = 0
    private var pendingValue: Value?

    init(
        defaults: UserDefaults,
        read: @escaping (UserDefaults) -> Value,
        write: @escaping (UserDefaults, Value, Value) -> Void
    ) {
        self.defaults = defaults
        self.readFromDefaults = read
        self.writeToDefaults = write
    }

    func read() -> Value {
        stateLock.lock()
        defer { stateLock.unlock() }
        if inFlightWriteCount > 0, let pendingValue {
            return pendingValue
        }
        return readFromDefaults(defaults)
    }

    /// 在 `writeLock` 串行保护下修改状态；`transform` 返回 `false` 表示无变更、跳过落盘。
    @discardableResult
    func mutate(_ transform: (inout Value) -> Bool) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }

        stateLock.lock()
        let previous = (inFlightWriteCount > 0 ? pendingValue : nil) ?? readFromDefaults(defaults)
        var next = previous
        guard transform(&next) else {
            stateLock.unlock()
            return false
        }
        pendingValue = next
        inFlightWriteCount += 1
        stateLock.unlock()

        writeToDefaults(defaults, previous, next)

        stateLock.lock()
        inFlightWriteCount -= 1
        if inFlightWriteCount == 0 {
            pendingValue = nil
        }
        stateLock.unlock()
        return true
    }
}

/// 面向单键 JSON `Codable` 载荷的 `UserDefaults` 容器：
/// - 读路径仅持 `stateLock`：有在途写入时直接返回内存最新值；否则比对 `defaults.data(forKey:)`，
///   字节未变时 O(1) 返回内存缓存，并自动感知外部实例或 `AppDataReset` 的修改；
/// - 写路径满足 `writeLock < SwiftUI 内部更新锁 < stateLock < CFPreferences` 严格偏序。
final class UserDefaultsCodableBox<Value: Codable>: @unchecked Sendable {
    private let defaults: UserDefaults
    private let storageKey: String
    private let emptyValue: () -> Value
    private let isEmpty: (Value) -> Bool

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var inFlightWriteCount = 0
    private var lastKnownData: Data?
    private var cached: Value

    init(
        defaults: UserDefaults,
        storageKey: String,
        emptyValue: @escaping () -> Value,
        isEmpty: @escaping (Value) -> Bool
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.emptyValue = emptyValue
        self.isEmpty = isEmpty
        self.cached = emptyValue()
    }

    func read() -> Value {
        stateLock.lock()
        defer { stateLock.unlock() }
        return loadLocked()
    }

    @discardableResult
    func mutate(_ transform: (inout Value) -> Bool) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }

        stateLock.lock()
        var value = loadLocked()
        guard transform(&value) else {
            stateLock.unlock()
            return false
        }
        let encodedData: Data?
        if isEmpty(value) {
            encodedData = nil
        } else if let encoded = try? JSONEncoder().encode(value) {
            encodedData = encoded
        } else {
            stateLock.unlock()
            return false
        }
        if encodedData == lastKnownData, inFlightWriteCount == 0 {
            cached = value
            stateLock.unlock()
            return false
        }
        cached = value
        inFlightWriteCount += 1
        stateLock.unlock()

        if let encodedData {
            defaults.set(encodedData, forKey: storageKey)
        } else {
            defaults.removeObjectIfPresent(forKey: storageKey)
        }

        stateLock.lock()
        lastKnownData = encodedData
        inFlightWriteCount -= 1
        stateLock.unlock()
        return true
    }

    func clear() {
        writeLock.lock()
        defer { writeLock.unlock() }

        stateLock.lock()
        cached = emptyValue()
        inFlightWriteCount += 1
        stateLock.unlock()

        defaults.removeObjectIfPresent(forKey: storageKey)

        stateLock.lock()
        lastKnownData = nil
        inFlightWriteCount -= 1
        stateLock.unlock()
    }

    private func loadLocked() -> Value {
        if inFlightWriteCount > 0 {
            return cached
        }
        let raw = defaults.data(forKey: storageKey)
        if raw == lastKnownData {
            return cached
        }
        lastKnownData = raw
        guard let raw,
              let decoded = try? JSONDecoder().decode(Value.self, from: raw) else {
            let empty = emptyValue()
            cached = empty
            return empty
        }
        cached = decoded
        return decoded
    }
}

final class SourceSearchHealthStore: @unchecked Sendable {
    static let shared = SourceSearchHealthStore()

    /// 连续失败到这个次数，站点管理页就标出来。
    static let flagThreshold = 5

    private static let key = "sourceSearchHealth.consecutiveFailures"
    private static let totalsKey = "sourceSearchHealth.totals"
    /// alias → 上次记账失败的 epoch 秒：推荐半开探测按它轮换死源
    /// （最久没试过的先探），成功清零时一并删除。
    private static let lastFailureKey = "sourceSearchHealth.lastFailureAt"

    private struct Snapshot {
        var counts: [String: Int]
        var totals: [String: [Int]]
        var lastFailures: [String: Double]
    }

    private let box: UserDefaultsLockedBox<Snapshot>

    init(defaults: UserDefaults = .standard) {
        self.box = UserDefaultsLockedBox(
            defaults: defaults,
            read: { defaults in
                Snapshot(
                    counts: defaults.dictionary(forKey: Self.key) as? [String: Int] ?? [:],
                    totals: defaults.dictionary(forKey: Self.totalsKey) as? [String: [Int]] ?? [:],
                    lastFailures: defaults.dictionary(forKey: Self.lastFailureKey) as? [String: Double] ?? [:]
                )
            },
            write: { defaults, previous, next in
                if next.counts != previous.counts {
                    if next.counts.isEmpty {
                        defaults.removeObjectIfPresent(forKey: Self.key)
                    } else {
                        defaults.set(next.counts, forKey: Self.key)
                    }
                }
                if next.totals != previous.totals {
                    if next.totals.isEmpty {
                        defaults.removeObjectIfPresent(forKey: Self.totalsKey)
                    } else {
                        defaults.set(next.totals, forKey: Self.totalsKey)
                    }
                }
                if next.lastFailures != previous.lastFailures {
                    if next.lastFailures.isEmpty {
                        defaults.removeObjectIfPresent(forKey: Self.lastFailureKey)
                    } else {
                        defaults.set(next.lastFailures, forKey: Self.lastFailureKey)
                    }
                }
            }
        )
    }

    func consecutiveFailures(alias: String) -> Int {
        box.read().counts[alias] ?? 0
    }

    /// 连续失败次数达到阈值的书源。
    func flaggedAliases() -> Set<String> {
        Set(box.read().counts.filter { $0.value >= Self.flagThreshold }.keys)
    }

    /// 单个书源的健康快照：连续失败 + 累计成功率（无样本时 successRate 为 nil）
    /// + 上次失败时间（半开探测轮换用，无记录为 nil）。
    struct Health: Equatable {
        let consecutiveFailures: Int
        let successCount: Int
        let failureCount: Int
        var lastFailureAt: Date? = nil
        var sampleCount: Int { successCount + failureCount }
        var successRate: Double? {
            sampleCount > 0 ? Double(successCount) / Double(sampleCount) : nil
        }
    }

    /// 批量健康快照（推荐采样一次取全池，避免逐源加锁读 UserDefaults）。
    func healthByAlias() -> [String: Health] {
        let snapshot = box.read()
        var result: [String: Health] = [:]
        for alias in Set(snapshot.counts.keys).union(snapshot.totals.keys).union(snapshot.lastFailures.keys) {
            let total = snapshot.totals[alias] ?? [0, 0]
            result[alias] = Health(
                consecutiveFailures: snapshot.counts[alias] ?? 0,
                successCount: total.first ?? 0,
                failureCount: total.count > 1 ? total[1] : 0,
                lastFailureAt: snapshot.lastFailures[alias].map { Date(timeIntervalSince1970: $0) }
            )
        }
        return result
    }

    /// 按一轮搜索的报告记账。同一个源在一轮里有多条报告时，任意一条成功就算成功。
    /// 推荐召回截止取消的慢源以 `[slow]` 报告进来（见 SearchBooksUseCase）：
    /// 与普通失败同账（连续计数 + 成功率），只是消息可区分——永远慢的源
    /// 若不记账，健康分永不下降、每轮照占截止名额；成功一次即全清，
    /// 半开探测成功同样恢复。`now` 可注入供单测锁定失败时间。
    func record(reports: [SourceRunReport], now: Date = Date()) {
        var succeeded = Set<String>()
        var failed = Set<String>()
        for report in reports {
            if report.success {
                // 推荐结果缓存命中/早停跳过不是新的成功证据，不清连续失败、不计成功率。
                if !(report.message?.hasPrefix("[cached") ?? false),
                   !(report.message?.hasPrefix("[skipped]") ?? false) {
                    succeeded.insert(report.sourceID)
                }
            } else if Self.countsAsFailure(report) {
                failed.insert(report.sourceID)
            }
        }
        failed.subtract(succeeded)
        guard !succeeded.isEmpty || !failed.isEmpty else { return }

        let nowEpoch = now.timeIntervalSince1970
        box.mutate { snapshot in
            for alias in succeeded {
                snapshot.counts[alias] = nil
                var total = snapshot.totals[alias] ?? [0, 0]
                total[0] += 1
                snapshot.totals[alias] = total
                snapshot.lastFailures[alias] = nil
            }
            for alias in failed {
                snapshot.counts[alias, default: 0] += 1
                var total = snapshot.totals[alias] ?? [0, 0]
                if total.count < 2 { total += [0] }
                total[1] += 1
                snapshot.totals[alias] = total
                snapshot.lastFailures[alias] = nowEpoch
            }
            return true
        }
    }

    /// 被拦（`[blocked]`）和没搜到（`[empty]`）都不是站点坏了：既不记失败，也不清旧账。
    /// 缓存命中（`[cached]`/`[cached-fail]`）与早停跳过（`[skipped]`）不是
    /// 本轮真实请求结论，同样不重复记账（首次失败时已记过）。
    /// 截止慢源（`[slow]`）是真实请求结论，计入失败。
    static func countsAsFailure(_ report: SourceRunReport) -> Bool {
        guard !report.success else { return false }
        let message = report.message ?? ""
        return !message.hasPrefix("[blocked]") && !message.hasPrefix("[empty]")
            && !message.hasPrefix("[cached") && !message.hasPrefix("[skipped]")
    }

    /// 用户重新启用或删除书源时清掉旧账：重新启用意味着用户想再给它一次机会。
    func reset(aliases: some Sequence<String>) {
        let targets = Array(aliases)
        guard !targets.isEmpty else { return }
        box.mutate { snapshot in
            let before = (snapshot.counts.count, snapshot.totals.count, snapshot.lastFailures.count)
            for alias in targets {
                snapshot.counts[alias] = nil
                snapshot.totals[alias] = nil
                snapshot.lastFailures[alias] = nil
            }
            return before != (snapshot.counts.count, snapshot.totals.count, snapshot.lastFailures.count)
        }
    }
}

// MARK: - 阅读全链路客观信号（详情/目录/正文健康、产出元数据率、换源 Pairwise 净胜）

/// 纯书源级客观运行期信号（不含用户阅读书目），持久化于 `sourceIntelligence.executionSignals.v1`。
/// - `clearProfile()` 保留；删源/重新启用按 alias 清除；`AppDataReset` 随 UserDefaults 标准域清空。
/// - 站点检测、预览模式、离线缓存命中、取消、`[blocked]`、`[empty]`、`[cached*]`、`[skipped]` 均不计失败。
final class SourceExecutionSignalsStore: @unchecked Sendable {
    static let shared = SourceExecutionSignalsStore()
    static let storageKey = "sourceIntelligence.executionSignals.v1"

    enum Stage: String, Sendable {
        case detail
        case catalog
        case content
    }

    struct Signals: Codable, Equatable, Sendable {
        var detailSuccess: Int = 0
        var detailFailure: Int = 0
        var catalogSuccess: Int = 0
        var catalogFailure: Int = 0
        var contentSuccess: Int = 0
        var contentFailure: Int = 0
        var coverRate: Double?
        var introRate: Double?
        var categoryRate: Double?
        var metadataSamples: Int = 0
        var switchWins: Int = 0
        var switchLosses: Int = 0
    }

    private struct StoredPayload: Codable {
        var byAlias: [String: Signals] = [:]
        /// "bookHash\u{1F}from\u{1F}to" -> epoch seconds（24h 去重防刷）
        var recentSwitches: [String: Double] = [:]
    }

    private static let metadataAlpha = 0.25
    private static let switchDedupWindow: TimeInterval = 24 * 60 * 60
    private static let maxRecentSwitches = 300

    private let box: UserDefaultsCodableBox<StoredPayload>

    init(defaults: UserDefaults = .standard) {
        self.box = UserDefaultsCodableBox(
            defaults: defaults,
            storageKey: Self.storageKey,
            emptyValue: { StoredPayload() },
            isEmpty: { $0.byAlias.isEmpty && $0.recentSwitches.isEmpty }
        )
    }

    func signals(for alias: String) -> Signals {
        box.read().byAlias[alias] ?? Signals()
    }

    func allSignals() -> [String: Signals] {
        box.read().byAlias
    }

    func recordStageOutcome(
        alias: String,
        stage: Stage,
        succeeded: Bool,
        message: String? = nil
    ) {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !succeeded {
            let msg = message ?? ""
            if msg.hasPrefix("[blocked]") || msg.hasPrefix("[empty]")
                || msg.hasPrefix("[cached") || msg.hasPrefix("[skipped]") {
                return
            }
        }
        box.mutate { payload in
            var entry = payload.byAlias[trimmed] ?? Signals()
            switch (stage, succeeded) {
            case (.detail, true): entry.detailSuccess += 1
            case (.detail, false): entry.detailFailure += 1
            case (.catalog, true): entry.catalogSuccess += 1
            case (.catalog, false): entry.catalogFailure += 1
            case (.content, true): entry.contentSuccess += 1
            case (.content, false): entry.contentFailure += 1
            }
            payload.byAlias[trimmed] = entry
            return true
        }
    }

    /// 收到真实搜索非空回包时，以 EMA 更新该书源的封面/简介/分类产出完整率。
    func recordSearchMetadata(alias: String, items: [SearchBookItem]) {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !items.isEmpty else { return }
        recordSearchMetadataBatch([trimmed: items])
    }

    /// 整轮搜索收尾单次批量落盘，避免流式搜索循环内对 UserDefaults 做数百次整表 JSON 序列化。
    func recordSearchMetadataBatch(_ batch: [String: [SearchBookItem]]) {
        guard !batch.isEmpty else { return }
        var ratios: [(alias: String, cover: Double, intro: Double, category: Double)] = []
        ratios.reserveCapacity(batch.count)
        for (rawAlias, items) in batch {
            let trimmed = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !items.isEmpty else { continue }
            let total = Double(items.count)
            let coverRatio = Double(items.filter { !($0.cover?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }.count) / total
            let introRatio = Double(items.filter { !($0.desc?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }.count) / total
            let categoryRatio = Double(items.filter { !($0.category?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }.count) / total
            ratios.append((trimmed, coverRatio, introRatio, categoryRatio))
        }
        guard !ratios.isEmpty else { return }

        box.mutate { payload in
            for sample in ratios {
                var entry = payload.byAlias[sample.alias] ?? Signals()
                if entry.metadataSamples == 0 {
                    entry.coverRate = sample.cover
                    entry.introRate = sample.intro
                    entry.categoryRate = sample.category
                } else {
                    let alpha = Self.metadataAlpha
                    entry.coverRate = (entry.coverRate ?? sample.cover) * (1 - alpha) + sample.cover * alpha
                    entry.introRate = (entry.introRate ?? sample.intro) * (1 - alpha) + sample.intro * alpha
                    entry.categoryRate = (entry.categoryRate ?? sample.category) * (1 - alpha) + sample.category * alpha
                }
                entry.metadataSamples += 1
                payload.byAlias[sample.alias] = entry
            }
            return true
        }
    }

    /// 换源事务提交成功后记一次 Pairwise 净胜（fromAlias 迁出、toAlias 迁入）。
    /// 同一 (bookKey, fromAlias, toAlias) 24 小时内只记一次，避免反复横跳刷分。
    func recordSourceSwitch(bookKey: String, fromAlias: String, toAlias: String, now: Date = Date()) {
        let from = fromAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        let to = toAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !from.isEmpty, !to.isEmpty, from != to else { return }
        let dedupKey = "\(Self.stableHash(bookKey))\u{1F}\(from)\u{1F}\(to)"
        let nowEpoch = now.timeIntervalSince1970

        box.mutate { payload in
            payload.recentSwitches = payload.recentSwitches.filter { nowEpoch - $0.value < Self.switchDedupWindow }
            if payload.recentSwitches[dedupKey] != nil {
                return false
            }
            payload.recentSwitches[dedupKey] = nowEpoch
            if payload.recentSwitches.count > Self.maxRecentSwitches {
                let keep = payload.recentSwitches
                    .sorted { $0.value > $1.value }
                    .prefix(Self.maxRecentSwitches)
                payload.recentSwitches = Dictionary(uniqueKeysWithValues: Array(keep))
            }
            var fromEntry = payload.byAlias[from] ?? Signals()
            fromEntry.switchLosses += 1
            payload.byAlias[from] = fromEntry
            var toEntry = payload.byAlias[to] ?? Signals()
            toEntry.switchWins += 1
            payload.byAlias[to] = toEntry
            return true
        }
    }

    func reset(aliases: some Sequence<String>) {
        let targets = Array(aliases)
        guard !targets.isEmpty else { return }
        box.mutate { payload in
            let before = payload.byAlias.count
            for alias in targets {
                payload.byAlias[alias] = nil
            }
            return payload.byAlias.count != before
        }
    }

    func clearAll() {
        box.clear()
    }

    private static func stableHash(_ value: String) -> UInt64 {
        // FNV-1a 64-bit：仅用于去重键混淆，不存明文书名。
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }
}

/// 组装运行期共享 store 为 `EffectiveSourceScore` 的统一入口（供搜索排队、换源、推荐采样、管理页共用）。
enum SourceIntelligenceLiveScores {
    struct EntryInput: Sendable {
        let alias: String
        let rawWeight: Int
        var staticMetadataScore: Double = 0
        var latencyMsOverride: Int? = nil
        var manualSourceScoreOverride: Int? = nil
    }

    static let pinnedTopDefaultsKey = "site_manager_pinned_top_ids"

    static func scores(
        for entries: [EntryInput],
        usageByAlias: [String: RecentSourceUsage] = [:],
        durationByAlias: [String: SourceDurationTotal] = [:],
        affinityEnabled: Bool = true,
        useConfirmedManualTier: Bool = false,
        defaults: UserDefaults = .standard,
        healthStore: SourceSearchHealthStore = .shared,
        executionStore: SourceExecutionSignalsStore = .shared,
        latencyStore: SourceLatencyStore = .shared,
        scoreStore: SourceScoreStore = .shared,
        mirrorStore: SourceMirrorStore = .shared,
        manualOrderStore: SourceManualOrderConfirmationStore = .shared,
        now: Date = Date()
    ) -> [String: SourceIntelligenceScorer.EffectiveSourceScore] {
        guard !entries.isEmpty else { return [:] }
        var uniqueEntries: [EntryInput] = []
        uniqueEntries.reserveCapacity(entries.count)
        var seenAliases = Set<String>()
        for entry in entries where !entry.alias.isEmpty && seenAliases.insert(entry.alias).inserted {
            uniqueEntries.append(entry)
        }
        guard !uniqueEntries.isEmpty else { return [:] }
        let aliases = uniqueEntries.map(\.alias)
        let healthByAlias = healthStore.healthByAlias()
        let signalsByAlias = executionStore.allSignals()
        let latencies = latencyStore.latencies(for: aliases)
        let mirrorGroups = mirrorStore.groups(among: aliases)
        let confirmedManual = useConfirmedManualTier ? manualOrderStore.confirmedAliases() : []
        let pinnedTop = Set(defaults.stringArray(forKey: pinnedTopDefaultsKey) ?? [])

        var credInputs: [String: SourceIntelligenceScorer.CredInput] = [:]
        var credOnly: [String: Double] = [:]
        credInputs.reserveCapacity(uniqueEntries.count)
        credOnly.reserveCapacity(uniqueEntries.count)

        for entry in uniqueEntries {
            let health = healthByAlias[entry.alias]
            let signals = signalsByAlias[entry.alias]
            let credInput = SourceIntelligenceScorer.CredInput(
                alias: entry.alias,
                rawWeight: entry.rawWeight,
                staticMetadataScore: entry.staticMetadataScore,
                searchConsecutiveFailures: health?.consecutiveFailures ?? 0,
                searchSuccessCount: health?.successCount ?? 0,
                searchFailureCount: health?.failureCount ?? 0,
                detailSuccess: signals?.detailSuccess ?? 0,
                detailFailure: signals?.detailFailure ?? 0,
                catalogSuccess: signals?.catalogSuccess ?? 0,
                catalogFailure: signals?.catalogFailure ?? 0,
                contentSuccess: signals?.contentSuccess ?? 0,
                contentFailure: signals?.contentFailure ?? 0,
                latencyMs: entry.latencyMsOverride ?? latencies[entry.alias],
                coverRate: signals?.coverRate,
                introRate: signals?.introRate,
                categoryRate: signals?.categoryRate,
                metadataSamples: signals?.metadataSamples ?? 0,
                switchWins: signals?.switchWins ?? 0,
                switchLosses: signals?.switchLosses ?? 0,
                manualSourceScore: entry.manualSourceScoreOverride ?? scoreStore.sourceScore(origin: entry.alias)
            )
            credInputs[entry.alias] = credInput
            credOnly[entry.alias] = SourceIntelligenceScorer.sourceCred(
                from: credInput,
                flagThreshold: SourceSearchHealthStore.flagThreshold
            ).score
        }

        let multipliers = SourceIntelligenceScorer.mirrorMultipliers(
            credByAlias: credOnly,
            mirrorGroups: mirrorGroups
        )

        var output: [String: SourceIntelligenceScorer.EffectiveSourceScore] = [:]
        output.reserveCapacity(uniqueEntries.count)
        for entry in uniqueEntries {
            guard let credInput = credInputs[entry.alias] else { continue }
            let usage = usageByAlias[entry.alias]
            let duration = durationByAlias[entry.alias]
            let lastRead = [usage?.lastReadAt, duration?.latestUpdatedAt].compactMap { $0 }.max()
            let daysSince: Double? = lastRead.map { max(0, now.timeIntervalSince($0) / 86_400) }
            let affinityInput = SourceIntelligenceScorer.AffinityInput(
                durationSeconds90d: duration?.totalSeconds ?? 0,
                daysSinceLastRead: daysSince,
                bookshelfCount: usage?.bookshelfCount ?? 0,
                usageCount: usage?.usageCount ?? 0,
                isPinnedTop: pinnedTop.contains(entry.alias)
            )
            output[entry.alias] = SourceIntelligenceScorer.effectiveScore(
                credInput: credInput,
                affinityInput: affinityInput,
                affinityEnabled: affinityEnabled,
                isConfirmedManualOrder: confirmedManual.contains(entry.alias),
                useConfirmedManualTier: useConfirmedManualTier,
                mirrorFolded: multipliers[entry.alias] != nil,
                flagThreshold: SourceSearchHealthStore.flagThreshold
            )
        }
        return output
    }
}
