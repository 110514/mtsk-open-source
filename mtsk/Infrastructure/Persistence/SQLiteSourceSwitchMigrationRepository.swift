//
//  SQLiteSourceSwitchMigrationRepository.swift
//  mtsk
//
//  Created by Codex on 2026/9/10.
//

import Foundation

actor SQLiteSourceSwitchMigrationRepository: SourceSwitchMigrationRepositoryProtocol {
    private let database: Database

    init(database: Database) {
        self.database = database
    }

    func checkTargetStatus(targetBookID: String) async throws -> SourceSwitchTargetStatus {
        // Aggregate both tables before deciding: a transient progress row must
        // not shadow a bookshelf book_extra for the same target. Uses the same
        // COUNT/MAX aggregate semantics as the in-transaction guard.
        let progressRows = try await database.query(
            """
            SELECT COUNT(*) AS progress_count,
                   MAX(CASE WHEN in_bookshelf != 0 THEN 1 ELSE 0 END) AS has_bookshelf
            FROM reading_progress WHERE id = ? OR book_id = ?;
            """,
            bindings: [.text(targetBookID), .text(targetBookID)]
        )
        let extraRows = try await database.query(
            "SELECT COUNT(*) AS extra_count FROM book_extra WHERE book_id = ?;",
            bindings: [.text(targetBookID)]
        )
        let progressCount = progressRows.first?.integer("progress_count") ?? 0
        let hasBookshelfProgress = (progressRows.first?.integer("has_bookshelf") ?? 0) != 0
        let hasExtra = (extraRows.first?.integer("extra_count") ?? 0) > 0
        if hasBookshelfProgress || hasExtra {
            return .bookshelf
        }
        return progressCount > 0 ? .transient : .none
    }

    func checkTargetExists(targetBookID: String) async throws -> Bool {
        try await checkTargetStatus(targetBookID: targetBookID) == .bookshelf
    }

    func commitTransientReplacement(
        previousBookID: String?,
        targetProgress: ReadingProgressEntry,
        overwriteTarget: Bool
    ) async throws {
        // The bookshelf guard and all writes run inside one BEGIN IMMEDIATE
        // transaction in Database: a concurrent book_extra (or bookshelf
        // progress) write cannot slip between the check and the insert, and a
        // lone book_extra no longer needs a progress UNIQUE conflict to block us.
        // An explicit user-confirmed overwrite skips the guard and removes the
        // target rows unconditionally inside the same transaction.
        do {
            try await database.executeGuardedTransientReplacement(
                targetBookID: targetProgress.bookID,
                previousBookID: previousBookID,
                insertTarget: makeProgressInsertStatement(from: targetProgress, policy: .insertOnly),
                overwriteTarget: overwriteTarget
            )
        } catch let violation as DatabaseTransientGuardViolation {
            switch violation {
            case .targetBlockedByBookshelf(let bookID):
                throw SourceSwitchCommitError.targetAlreadyExists(bookID)
            }
        } catch {
            let message = error.localizedDescription
            if message.localizedCaseInsensitiveContains("UNIQUE constraint")
                || message.localizedCaseInsensitiveContains("constraint failed") {
                throw SourceSwitchCommitError.targetAlreadyExists(targetProgress.bookID)
            }
            throw SourceSwitchCommitError.storageFailure(message)
        }
    }

    func commitMigration(_ payload: SourceSwitchMigrationPayload) async throws {
        var statements: [SQLiteStatement] = []

        // If overwriteTarget is enabled, purge existing target records first within this atomic transaction
        if payload.overwriteTarget {
            statements.append(
                SQLiteStatement(
                    "DELETE FROM reading_progress WHERE id = ? OR book_id = ?;",
                    bindings: [.text(payload.targetProgress.bookID), .text(payload.targetProgress.bookID)]
                )
            )
            statements.append(
                SQLiteStatement(
                    "DELETE FROM book_extra WHERE book_id = ?;",
                    bindings: [.text(payload.targetProgress.bookID)]
                )
            )
            // 漫画入口优先读这张表；目标以前读过的话，残留行会盖过换源带过来的位置。
            statements.append(
                SQLiteStatement(
                    "DELETE FROM comic_reading_progress WHERE book_id = ?;",
                    bindings: [.text(payload.targetProgress.bookID)]
                )
            )
        }

        // 无条件清理目标 bookID 可能残留的老版本孤儿目录摘要；若守卫拦截目标冲突会整事务回滚。
        statements.append(
            SQLiteStatement(
                "DELETE FROM bookshelf_catalog_summary WHERE book_id = ?;",
                bindings: [.text(payload.targetProgress.bookID)]
            )
        )

        // 1. Insert target reading progress (strictly fails on conflict if not overwritten)
        statements.append(makeProgressInsertStatement(from: payload.targetProgress, policy: .insertOnly))

        // 2. Insert target book extra if provided (strictly fails on conflict if not overwritten)
        if let targetExtra = payload.targetExtra {
            statements.append(SQLiteBookExtraRepository.saveStatement(targetExtra, insertOnly: true))
        }

        // 3. Delete previous book's records if previousBookID is present and different from target
        if let previousBookID = payload.previousBookID,
           !previousBookID.isEmpty,
           previousBookID != payload.targetProgress.bookID {
            statements.append(
                SQLiteStatement(
                    "DELETE FROM reading_progress WHERE id = ? OR book_id = ?;",
                    bindings: [.text(previousBookID), .text(previousBookID)]
                )
            )
            statements.append(
                SQLiteStatement(
                    "DELETE FROM book_extra WHERE book_id = ?;",
                    bindings: [.text(previousBookID)]
                )
            )
            statements.append(
                SQLiteStatement(
                    "DELETE FROM bookshelf_catalog_summary WHERE book_id = ?;",
                    bindings: [.text(previousBookID)]
                )
            )
        }

        do {
            try await database.executeGuardedReplaceMigration(
                targetBookID: payload.targetProgress.bookID,
                requireTargetNotBookshelf: payload.requireTargetNotBookshelf,
                statements: statements
            )
        } catch let violation as DatabaseTransientGuardViolation {
            switch violation {
            case .targetBlockedByBookshelf(let bookID):
                throw SourceSwitchCommitError.targetAlreadyExists(bookID)
            }
        } catch {
            let message = error.localizedDescription
            if message.localizedCaseInsensitiveContains("UNIQUE constraint")
                || message.localizedCaseInsensitiveContains("constraint failed") {
                throw SourceSwitchCommitError.targetAlreadyExists(payload.targetProgress.bookID)
            }
            throw SourceSwitchCommitError.storageFailure(message)
        }
    }
}
