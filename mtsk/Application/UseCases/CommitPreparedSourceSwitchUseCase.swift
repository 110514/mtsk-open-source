//
//  CommitPreparedSourceSwitchUseCase.swift
//  mtsk
//
//  Created by Codex on 2026/9/10.
//

import CoreGraphics
import Foundation

protocol CommitPreparedSourceSwitchUseCaseProtocol: Sendable {
    func execute(request: SourceSwitchCommitRequest) async throws -> SourceSwitchCommitResult
}

struct CommitPreparedSourceSwitchUseCase: CommitPreparedSourceSwitchUseCaseProtocol {
    private let migrationRepository: SourceSwitchMigrationRepositoryProtocol
    private let progressRepository: ProgressRepositoryProtocol
    private let bookExtraRepository: BookExtraRepositoryProtocol

    init(
        migrationRepository: SourceSwitchMigrationRepositoryProtocol,
        progressRepository: ProgressRepositoryProtocol,
        bookExtraRepository: BookExtraRepositoryProtocol
    ) {
        self.migrationRepository = migrationRepository
        self.progressRepository = progressRepository
        self.bookExtraRepository = bookExtraRepository
    }

    func execute(request: SourceSwitchCommitRequest) async throws -> SourceSwitchCommitResult {
        // 1. Transient Mode: atomic replacement via the migration repository.
        // Without explicit overwrite the transaction refuses a bookshelf
        // target; with overwriteTarget (user-confirmed force from a transient
        // conflict) it uses replacement semantics inside the same transaction.
        if request.mode == .transient {
            let transientProgress = makeTargetProgress(
                prepared: request.prepared,
                previousProgress: request.previousProgress,
                isInBookshelf: false
            )
            let previousBookID = request.previousBookID.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                try await migrationRepository.commitTransientReplacement(
                    previousBookID: previousBookID.isEmpty ? nil : previousBookID,
                    targetProgress: transientProgress,
                    overwriteTarget: request.overwriteTarget
                )
            } catch let error as SourceSwitchCommitError {
                throw error
            } catch {
                throw SourceSwitchCommitError.storageFailure("保存临时阅读进度失败: \(error.localizedDescription)")
            }
            if let fromAlias = request.previousProgress?.locator?.sourceID, !fromAlias.isEmpty {
                let bookKey = "\(request.prepared.targetDetail.displayTitle)|\(request.prepared.targetDetail.author ?? "")"
                SourceExecutionSignalsStore.shared.recordSourceSwitch(
                    bookKey: bookKey,
                    fromAlias: fromAlias,
                    toAlias: request.prepared.targetSourceID
                )
            }

            return SourceSwitchCommitResult(
                targetBookID: request.prepared.targetBookID,
                targetProgress: transientProgress,
                targetExtra: nil,
                didReplaceBookshelfEntry: false
            )
        }

        // 2. Replace Bookshelf Entry Mode: only a real bookshelf record blocks the switch.
        // A transient target (in_bookshelf == false) is overwritten atomically instead.
        // The pre-check below is an early exit for conflict UX; the migration
        // repository rechecks inside the same BEGIN IMMEDIATE transaction, so a
        // target promoted between the check and the commit aborts instead of
        // being deleted. Only an explicit user-confirmed overwrite skips the
        // in-transaction recheck.
        var effectiveOverwriteTarget = request.overwriteTarget
        var requireTargetNotBookshelf = false
        if !request.overwriteTarget {
            let targetStatus: SourceSwitchTargetStatus
            do {
                targetStatus = try await migrationRepository.checkTargetStatus(
                    targetBookID: request.prepared.targetBookID
                )
            } catch let error as SourceSwitchCommitError {
                throw error
            } catch {
                throw SourceSwitchCommitError.storageFailure("检查目标书源冲突失败: \(error.localizedDescription)")
            }

            if targetStatus == .bookshelf {
                throw SourceSwitchCommitError.targetAlreadyExists(request.prepared.targetBookID)
            }
            requireTargetNotBookshelf = true
            if targetStatus == .transient {
                effectiveOverwriteTarget = true
            }
        }

        // 3. Resolve previous records strictly (never swallow errors or missing book as transient)
        let previousProgress: ReadingProgressEntry
        if let passed = request.previousProgress {
            previousProgress = passed
        } else {
            let fetched: ReadingProgressEntry?
            do {
                fetched = try await progressRepository.fetch(bookID: request.previousBookID)
            } catch {
                throw SourceSwitchCommitError.storageFailure("获取原书籍进度失败: \(error.localizedDescription)")
            }
            guard let valid = fetched else {
                throw SourceSwitchCommitError.previousBookNotFound(request.previousBookID)
            }
            previousProgress = valid
        }

        let previousExtra: BookExtraEntry?
        if let passed = request.previousExtra {
            previousExtra = passed
        } else {
            do {
                previousExtra = try await bookExtraRepository.fetch(bookID: request.previousBookID)
            } catch {
                throw SourceSwitchCommitError.storageFailure("获取原书籍扩展信息失败: \(error.localizedDescription)")
            }
        }

        // 4. Build target reading progress
        let targetProgress = makeTargetProgress(
            prepared: request.prepared,
            previousProgress: previousProgress,
            isInBookshelf: true
        )

        // 5. Build target book extra (migrating user-customized fields, updating total chapter count)
        let targetExtra = makeTargetBookExtra(
            prepared: request.prepared,
            previousExtra: previousExtra
        )

        // 6. Execute atomic transaction in SQLite
        let payload = SourceSwitchMigrationPayload(
            previousBookID: request.previousBookID,
            targetProgress: targetProgress,
            targetExtra: targetExtra,
            overwriteTarget: effectiveOverwriteTarget,
            requireTargetNotBookshelf: requireTargetNotBookshelf
        )
        try await migrationRepository.commitMigration(payload)
        if let fromAlias = previousProgress.locator?.sourceID, !fromAlias.isEmpty {
            let bookKey = "\(request.prepared.targetDetail.displayTitle)|\(request.prepared.targetDetail.author ?? "")"
            SourceExecutionSignalsStore.shared.recordSourceSwitch(
                bookKey: bookKey,
                fromAlias: fromAlias,
                toAlias: request.prepared.targetSourceID
            )
        }

        return SourceSwitchCommitResult(
            targetBookID: request.prepared.targetBookID,
            targetProgress: targetProgress,
            targetExtra: targetExtra,
            didReplaceBookshelfEntry: true
        )
    }

    private func makeTargetProgress(
        prepared: PreparedSourceSwitch,
        previousProgress: ReadingProgressEntry?,
        isInBookshelf: Bool
    ) -> ReadingProgressEntry {
        let effectiveOffset = prepared.isFallbackToFirstChapter ? 0.0 : prepared.suggestedOffset
        let resolvedAuthor = trimmedNonEmptyString(prepared.targetDetail.author)
            ?? previousProgress?.author
            ?? ""
        // Candidate source's cover takes precedence; fallback to previous cover if candidate has none
        let resolvedCover = trimmedNonEmptyString(prepared.targetDetail.cover)
            ?? previousProgress?.coverURL
            ?? ""

        let locator = makeTargetLocator(
            prepared: prepared,
            previousLocator: previousProgress?.locator
        )

        let createdAt = previousProgress?.createdAt ?? Date()
        let updatedAt = Date()

        return ReadingProgressEntry(
            bookID: prepared.targetBookID,
            bookTitle: prepared.targetDetail.displayTitle,
            author: resolvedAuthor,
            coverURL: resolvedCover,
            coverLocalPath: "", // Cleared: candidate source cover must be re-cached
            chapterURL: prepared.mappedChapter.url,
            chapterTitle: prepared.mappedChapter.title,
            offset: effectiveOffset,
            createdAt: createdAt,
            updatedAt: updatedAt,
            locator: locator,
            isInBookshelf: isInBookshelf
        )
    }

    private func makeTargetLocator(
        prepared: PreparedSourceSwitch,
        previousLocator: ReaderLocator?
    ) -> ReaderLocator {
        let effectiveOffset = prepared.isFallbackToFirstChapter ? 0.0 : prepared.suggestedOffset
        return ReaderLocator(
            bookID: prepared.targetBookID,
            sourceID: prepared.targetSourceID,
            chapterID: prepared.mappedChapter.id,
            chapterURL: prepared.mappedChapter.url,
            chapterTitle: prepared.mappedChapter.title,
            chapterIndex: prepared.mappedChapter.index,
            paragraphIndex: 0, // Reset: old text coordinates do not apply to candidate source
            textOffset: 0,     // Reset: old text coordinates do not apply to candidate source
            scrollOffset: effectiveOffset,
            pageIndex: prepared.isFallbackToFirstChapter ? 0 : Int(effectiveOffset.rounded()),
            totalPages: 1,
            progressPercent: 0.0,
            fontSize: previousLocator?.fontSize ?? 18.0,
            lineHeight: previousLocator?.lineHeight ?? 1.5,
            screenSize: previousLocator?.screenSize ?? .zero,
            readingMode: previousLocator?.readingMode ?? .paged,
            updatedAt: Date()
        )
    }

    private func makeTargetBookExtra(
        prepared: PreparedSourceSwitch,
        previousExtra: BookExtraEntry?
    ) -> BookExtraEntry {
        BookExtraEntry(
            bookID: prepared.targetBookID,
            customCover: previousExtra?.customCover,
            customIntro: previousExtra?.customIntro,
            groupID: previousExtra?.groupID,
            stopUpdate: previousExtra?.stopUpdate ?? false,
            totalChapterNum: prepared.targetChapters.count,
            lastCheckTime: Date(),
            customTag: previousExtra?.customTag,
            extraJSON: previousExtra?.extraJSON
        )
    }
}
