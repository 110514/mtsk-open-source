//
//  ReadingStatsRepositoryProtocol.swift
//  mtsk
//
//  阅读统计 PR2：按天累加每本书/每种媒介的阅读秒数，供统计页读出今日/本周时长、
//  连续阅读天数和常读排行。只加一张新表（reading_daily_stats），不改任何既有表。
//

import Foundation

/// 四种计时场景：在线/本地文字共用「阅读」，听书播放器和 TTS 朗读分开记
/// （播放体验不同，用户也更想分别看到各花了多久）。
enum ReadingMediaType: String, Codable, Sendable, CaseIterable, Equatable {
    case text
    case comic
    case local
    case audiobook
    case readAloud

    var displayLabel: String {
        switch self {
        case .text: return String(localized: "阅读")
        case .comic: return String(localized: "漫画")
        case .local: return String(localized: "本地阅读")
        case .audiobook: return String(localized: "听书")
        case .readAloud: return String(localized: "朗读")
        }
    }
}

/// 一本书在给定统计范围内的总时长（已合并该书全部阅读媒介）；用于「常读书籍 / 书籍分布」。
struct ReadingStatsBookTotal: Equatable, Sendable {
    let bookID: String
    let bookTitle: String
    /// 该书在统计范围内占比最高的主导媒介。
    let mediaType: ReadingMediaType
    /// 该书在统计范围内所有产生正时长的媒介集合。
    let mediaTypes: Set<ReadingMediaType>
    let seconds: Int

    init(
        bookID: String,
        bookTitle: String,
        mediaType: ReadingMediaType,
        mediaTypes: Set<ReadingMediaType>? = nil,
        seconds: Int
    ) {
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.mediaType = mediaType
        let resolved = mediaTypes ?? [mediaType]
        self.mediaTypes = resolved.isEmpty ? [mediaType] : resolved
        self.seconds = seconds
    }
}

/// 按书源（`reading_progress.source_id`）聚合的阅读时长统计。
struct SourceDurationTotal: Equatable, Sendable {
    let sourceID: String
    let totalSeconds: Int
    let latestDayKey: String
    let latestUpdatedAt: Date
}

protocol ReadingStatsRepositoryProtocol: Sendable {
    /// 把一次心跳记到的秒数累加到「这本书 + 这种媒介 + 这一天」上；同一天同一本书同一媒介会一直累加，
    /// 不会被后来的心跳覆盖。`bookTitle` 每次写入都刷新，排行榜总是显示最新书名。
    func addSeconds(_ seconds: Int, bookID: String, bookTitle: String, mediaType: ReadingMediaType, dayKey: String) async throws

    /// 给定若干天，每天的总秒数（跨书、跨媒介求和）；没有记录的天不会出现在返回值里。
    func fetchDailyTotals(dayKeys: [String]) async throws -> [String: Int]

    /// 给定若干天，先按稳定 `book_id` 合并全部阅读媒介的总秒数，再按秒数从高到低排序并截断 `limit`；用于「常读书籍 / 书籍分布」。
    func fetchBookTotals(dayKeys: [String], limit: Int) async throws -> [ReadingStatsBookTotal]

    /// 给定若干天，按阅读媒介全量汇总的总秒数；用于「时间分配 · 方式」，避免用 Top N 书籍近似。
    func fetchMediaTotals(dayKeys: [String]) async throws -> [ReadingMediaType: Int]

    /// 某天（含）之后有阅读记录的所有 day_key；用于算连续阅读天数，`sinceDayKey` 通常是「N 天前」防止全表扫描。
    func fetchActiveDayKeys(sinceDayKey: String) async throws -> Set<String>

    /// 给定若干天，经 `reading_daily_stats.book_id = reading_progress.id` 联查聚合各 `source_id` 的有效阅读时长。
    func fetchSourceDurationTotals(dayKeys: [String]) async throws -> [String: SourceDurationTotal]
}

extension ReadingStatsRepositoryProtocol {
    func fetchSourceDurationTotals(dayKeys: [String]) async throws -> [String: SourceDurationTotal] {
        [:]
    }
}
