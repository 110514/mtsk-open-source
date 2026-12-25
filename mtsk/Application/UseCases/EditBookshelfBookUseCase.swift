import Foundation

struct EditBookshelfBookUseCase {
    let repository: any BookExtraRepositoryProtocol

    func execute(bookID: String, title: String?, coverData: Data?, removeCustomCover: Bool) async throws {
        let trimmedTitle: String?
        if let title {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw LocalBookImportError.invalid("书名不能为空。") }
            trimmedTitle = trimmed
        } else {
            trimmedTitle = nil
        }
        var extra = try await repository.fetch(bookID: bookID) ?? BookExtraEntry(bookID: bookID)
        let oldCover = extra.customCover
        if let trimmedTitle {
            extra.customTitle = trimmedTitle
            guard extra.customTitle == trimmedTitle else {
                throw LocalBookImportError.invalid("书籍扩展资料无法读取，原资料已保留。")
            }
        }
        var createdURL: URL?
        if let coverData {
            let data = try await Task.detached(priority: .utility) { try BookCoverImage.prepare(coverData) }.value
            let url = BookCustomCoverFiles.root.appendingPathComponent(UUID().uuidString + ".jpg")
            try FileManager.default.createDirectory(at: BookCustomCoverFiles.root, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            createdURL = url
            extra.customCover = url.lastPathComponent
        } else if removeCustomCover {
            extra.customCover = nil
        }
        let replacementCover = extra.customCover
        let changesCover = coverData != nil || removeCustomCover
        do {
            try await repository.update(bookID: bookID) { current in
                if let trimmedTitle {
                    current.customTitle = trimmedTitle
                    guard current.customTitle == trimmedTitle else {
                        throw LocalBookImportError.invalid("书籍扩展资料无法读取，原资料已保留。")
                    }
                }
                if changesCover { current.customCover = replacementCover }
            }
        } catch { if let createdURL { try? FileManager.default.removeItem(at: createdURL) }; throw error }
        // 旧封面可能被换源迁移出的另一条记录共用：只在没有其他记录引用时才删文件。
        if let oldCover, oldCover != extra.customCover,
           let oldURL = BookCustomCoverFiles.url(for: oldCover),
           let isReferenced = try? await repository.isCustomCoverReferenced(oldCover),
           !isReferenced {
            try? FileManager.default.removeItem(at: oldURL)
        }
        await MainActor.run { BookshelfChangeEvent.post(.bookUpserted(bookID: bookID)) }
    }
}
