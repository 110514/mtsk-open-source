//
//  LastActualReadingStore.swift
//  mtsk
//
//  独立持久化「最后一次真正进入并阅读的书籍」。
//  仅在用户实际打开阅读器/播放器或更新真实阅读进度时写入；
//  加入书架、安装内置示例书、刷新书籍信息、导入/恢复备份、后台更新章节、编辑书籍资料绝不写入。
//

import Foundation

struct LastActualReadingRecord: Codable, Equatable, Sendable {
    let bookID: String
    let sourceID: String
    let mediaKind: String
    let isLocal: Bool
    let lastReadAt: Date

    init(
        bookID: String,
        sourceID: String,
        mediaKind: String,
        isLocal: Bool,
        lastReadAt: Date = Date()
    ) {
        self.bookID = bookID
        self.sourceID = sourceID
        self.mediaKind = mediaKind
        self.isLocal = isLocal
        self.lastReadAt = lastReadAt
    }
}

/// 明确区分更新来源：仅 `.actualReading` 允许写入最后实际阅读记录。
enum LastActualReadingUpdateSource: Equatable, Sendable {
    case actualReading
    case addToBookshelf
    case builtinSampleInstall
    case refreshBookMetadata
    case backupImportOrRestore
    case backgroundChapterUpdate
    case editBookInfo
    case inactiveSessionFlush

    var allowsRecording: Bool {
        self == .actualReading
    }
}

/// 触发「实际阅读」确认的真实事件：必须是正文/图像已呈现，或音视频已开始播放。
enum ActualReadingConfirmationTrigger: Equatable, Sendable {
    case textBodyVisible
    case comicImageDisplayed
    case audioPlaybackStarted
    case videoPlaybackStarted
}

/// 单次阅读会话的确认门：未确认前不得写入最近实际阅读记录；
/// 会话失效（离场、换书、换源、失败）后不再接受确认或进度保存抢占。
struct ActualReadingSessionGate: Equatable, Sendable {
    private(set) var isActive: Bool = true
    private(set) var hasConfirmedActualReading: Bool = false
    private(set) var confirmedAt: Date?

    init(isActive: Bool = true) {
        self.isActive = isActive
    }

    mutating func reset(active: Bool = true) {
        isActive = active
        hasConfirmedActualReading = false
        confirmedAt = nil
    }

    mutating func invalidate() {
        isActive = false
    }

    @discardableResult
    mutating func confirmActualReading(
        trigger _: ActualReadingConfirmationTrigger,
        eventTime: Date = Date()
    ) -> Date? {
        guard isActive else { return nil }
        hasConfirmedActualReading = true
        if let existing = confirmedAt {
            confirmedAt = max(existing, eventTime)
        } else {
            confirmedAt = eventTime
        }
        return eventTime
    }

    func canRecordProgressSave(source: LastActualReadingUpdateSource) -> Bool {
        isActive && hasConfirmedActualReading && source.allowsRecording
    }
}

/// UserDefaults 写入会同步触发 SwiftUI AppStorage 观察者，保持在 MainActor 上读写。
@MainActor
final class LastActualReadingStore {
    static let shared = LastActualReadingStore()
    nonisolated static let storageKey = "mtsk.lastActualReading.v1"

    private let defaults: UserDefaults
    private var cachedData: Data?
    private var cachedRecord: LastActualReadingRecord?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var latest: LastActualReadingRecord? {
        let raw = defaults.data(forKey: Self.storageKey)
        if raw == cachedData {
            return cachedRecord
        }
        cachedData = raw
        if let raw, let decoded = try? JSONDecoder().decode(LastActualReadingRecord.self, from: raw) {
            cachedRecord = decoded
        } else {
            cachedRecord = nil
        }
        return cachedRecord
    }

    /// 仅当 `source == .actualReading` 且 `bookID` 非空时记录；
    /// 拒绝比当前记录更旧的延迟落盘时间戳，防止旧书后台 flush 覆盖新打开的书。
    @discardableResult
    func record(
        bookID: String,
        sourceID: String,
        mediaKind: String,
        isLocal: Bool,
        lastReadAt: Date = Date(),
        source: LastActualReadingUpdateSource = .actualReading
    ) -> Bool {
        guard source.allowsRecording else { return false }
        let trimmedBookID = bookID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBookID.isEmpty else { return false }
        let trimmedSourceID = sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedKind = Self.normalizedMediaKind(mediaKind)

        if let existing = latest, lastReadAt < existing.lastReadAt {
            return false
        }

        let record = LastActualReadingRecord(
            bookID: trimmedBookID,
            sourceID: trimmedSourceID,
            mediaKind: normalizedKind,
            isLocal: isLocal,
            lastReadAt: lastReadAt
        )
        guard let data = try? JSONEncoder().encode(record) else { return false }
        defaults.set(data, forKey: Self.storageKey)
        cachedData = data
        cachedRecord = record
        return true
    }

    func clear() {
        defaults.removeObject(forKey: Self.storageKey)
        cachedData = nil
        cachedRecord = nil
    }

    func clearIfMatches(bookID: String, isLocal: Bool? = nil) {
        let trimmedBookID = bookID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBookID.isEmpty, let existing = latest else { return }
        guard existing.bookID == trimmedBookID else { return }
        if let isLocal, existing.isLocal != isLocal { return }
        clear()
    }

    private static func normalizedMediaKind(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch trimmed {
        case "comic", "image", "manga", "picture":
            return "comic"
        case "audio", "tts":
            return "audio"
        case "video":
            return "video"
        case "text", "novel", "file", "local":
            return "text"
        default:
            return trimmed.isEmpty ? "text" : trimmed
        }
    }
}
