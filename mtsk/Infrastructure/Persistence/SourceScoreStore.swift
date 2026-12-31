//
//  SourceScoreStore.swift
//  mtsk
//
//  换源评分（移植 Legado SourceConfig）：
//  - 每本书在某个书源上的评分（-1 差 / 0 未评 / 1 好），键为 origin + 书名 + 作者
//  - 每次改评分，把差值累加到该书源的总分，换源列表先按书评分、再按书源总分排序
//

import Foundation

final class SourceScoreStore: @unchecked Sendable {
    static let shared = SourceScoreStore()

    private let defaults: UserDefaults
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var pendingInts: [String: Int] = [:]
    private let prefix = "sourceScore."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func bookScore(origin: String, name: String, author: String) -> Int {
        let key = bookKey(origin, name, author)
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingInts[key] ?? defaults.integer(forKey: key)
    }

    func sourceScore(origin: String) -> Int {
        let key = sourceKey(origin)
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingInts[key] ?? defaults.integer(forKey: key)
    }

    /// `score` 是新的绝对评分。书源总分累加的是与旧评分的差值（Legado: score - preScore）。
    func setBookScore(origin: String, name: String, author: String, score: Int) {
        let bKey = bookKey(origin, name, author)
        let sKey = sourceKey(origin)

        writeLock.lock()
        defer { writeLock.unlock() }

        stateLock.lock()
        let previous = pendingInts[bKey] ?? defaults.integer(forKey: bKey)
        if previous == score {
            stateLock.unlock()
            return
        }
        let delta = previous != 0 ? score - previous : score
        let currentTotal = pendingInts[sKey] ?? defaults.integer(forKey: sKey)
        let nextTotal = currentTotal + delta
        pendingInts[sKey] = nextTotal
        pendingInts[bKey] = score
        stateLock.unlock()

        defaults.set(nextTotal, forKey: sKey)
        defaults.set(score, forKey: bKey)

        stateLock.lock()
        pendingInts.removeAll(keepingCapacity: true)
        stateLock.unlock()
    }

    private func bookKey(_ origin: String, _ name: String, _ author: String) -> String {
        "\(prefix)book.\(origin)|\(name)|\(author)"
    }

    private func sourceKey(_ origin: String) -> String {
        "\(prefix)source.\(origin)"
    }
}
