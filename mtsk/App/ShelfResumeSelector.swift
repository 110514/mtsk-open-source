import Foundation

struct ShelfResumeCandidate: Equatable, Sendable {
    enum Identity: Hashable, Sendable {
        case online(String)
        case local(String)

        var key: String {
            switch self {
            case .online(let id): return "online:\(id)"
            case .local(let id): return "local:\(id)"
            }
        }
    }

    let id: Identity
    let bookID: String
    let date: Date
    let hasPosition: Bool

    init(id: Identity, bookID: String, date: Date, hasPosition: Bool) {
        self.id = id
        self.bookID = bookID
        self.date = date
        self.hasPosition = hasPosition
    }
}

enum ShelfResumeSelector {
    static func selectLatest(
        online: [ShelfResumeCandidate],
        local: [ShelfResumeCandidate],
        lastReading: LastActualReadingRecord?
    ) -> ShelfResumeCandidate.Identity? {
        // 与冷启动共用实际阅读记录。更新书籍资料、刷新章节都可能改动 updatedAt。
        if let record = lastReading {
            if record.isLocal {
                if let match = local.first(where: { $0.bookID == record.bookID }) {
                    return match.id
                }
            } else if let match = online.first(where: { $0.bookID == record.bookID && $0.hasPosition }) {
                return match.id
            }
            // 最近阅读记录对应的书已不在当前书架或链接暂不可用时，继续向后回退，
            // 不能因为这一条记录没匹配上就让顶部「阅读进度」卡片整体消失。
        }
        // 旧版书库没有实际阅读记录时，仅从已保存进度的书里选择。
        func newest(_ current: ShelfResumeCandidate?, _ candidate: ShelfResumeCandidate) -> ShelfResumeCandidate? {
            guard candidate.hasPosition else { return current }
            guard let current else { return candidate }
            if current.date == candidate.date {
                return current.id.key < candidate.id.key ? current : candidate
            }
            return current.date > candidate.date ? current : candidate
        }
        let chosen = local.reduce(online.reduce(nil, newest), newest)
        return chosen?.id
    }
}
