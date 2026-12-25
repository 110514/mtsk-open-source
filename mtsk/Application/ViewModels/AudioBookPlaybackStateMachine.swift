//
//  AudioBookPlaybackStateMachine.swift
//  mtsk
//

import Foundation

/// 签名播放地址过期时缓存命中会直接失败（自动下一章最常见），
/// 手动重试的 forceRefresh 能救；这里把那一次自动化，第二次失败照常报错。
/// 换章（或重新选章）才重置，readyToPlay 不重置，避免「能播一会儿又失败」反复刷新。
///
/// 自动刷新任务排队期间旧条目还没被移除，status.failed 与
/// FailedToPlayToEndTime 可能先后报告同一旧条目：第二次必须合并忽略，
/// 不能当成新地址失败清掉播放意图。任务真正执行前还要复验失败的
/// 播放器/条目、章节世代与当前意图，排队后切章/暂停/离开的过期任务不执行。
struct AudioStreamAutoRefreshPolicy: Equatable {
    enum Decision: Equatable {
        case refresh
        case ignoreDuplicate
        case fail
    }

    /// 一次已登记、尚未执行的自动刷新，绑定失败的播放器、条目与章节世代。
    struct PendingRefresh: Equatable {
        let chapterKey: String
        let playerID: Int
        let itemID: Int
        let generation: UInt64
    }

    private(set) var refreshedChapterKey: String?
    private(set) var pendingRefresh: PendingRefresh?

    mutating func handleFailure(
        chapterKey: String,
        playerID: Int,
        itemID: Int,
        generation: UInt64,
        wantsPlayback: Bool,
        hasLeftPlayer: Bool,
        yieldedToOtherPlayback: Bool,
        isInterrupted: Bool
    ) -> Decision {
        // 同一旧条目的重复失败通知（刷新任务还在排队）：合并忽略，
        // 不清播放意图，等已登记的那一次刷新取新地址起播。
        if let pendingRefresh, pendingRefresh.playerID == playerID, pendingRefresh.itemID == itemID {
            return .ignoreDuplicate
        }
        guard wantsPlayback, !hasLeftPlayer, !yieldedToOtherPlayback, !isInterrupted else {
            return .fail
        }
        // 新播放器/新条目在本章已刷新过之后仍失败：真失败，报错。
        guard refreshedChapterKey != chapterKey else { return .fail }
        refreshedChapterKey = chapterKey
        pendingRefresh = PendingRefresh(
            chapterKey: chapterKey,
            playerID: playerID,
            itemID: itemID,
            generation: generation
        )
        return .refresh
    }

    /// 自动刷新任务开始执行前复验：失败的播放器/条目、章节与世代仍是当前
    /// 状态，且用户意图未变，才允许 forceRefresh。过期任务不执行，并释放
    /// 本章的刷新记账（用户已切章/暂停/离开，后续显式播放不被旧记账挡住）。
    mutating func validatePendingRefresh(
        _ pending: PendingRefresh,
        chapterKey: String,
        playerID: Int?,
        itemID: Int?,
        generation: UInt64,
        wantsPlayback: Bool,
        hasLeftPlayer: Bool,
        yieldedToOtherPlayback: Bool,
        isInterrupted: Bool
    ) -> Bool {
        guard pendingRefresh == pending else { return false }
        pendingRefresh = nil
        guard pending.chapterKey == chapterKey,
              pending.playerID == playerID,
              pending.itemID == itemID,
              pending.generation == generation,
              wantsPlayback, !hasLeftPlayer, !yieldedToOtherPlayback, !isInterrupted
        else {
            if refreshedChapterKey == pending.chapterKey {
                refreshedChapterKey = nil
            }
            return false
        }
        return true
    }

    mutating func reset() {
        refreshedChapterKey = nil
        pendingRefresh = nil
    }
}

/// 有声书音频中断结算状态。
///
/// 路由消失触发的中断未必有结束通知，用户明确续播后又可能迟到补发。
/// 迟到的 `.ended` 只能结算那次尚未处理的中断，不能清掉其后显式续播
/// 建立的新播放意图；正常中断（无显式操作）仍按 shouldResume 判定。
struct AudioBookInterruptionState: Equatable {
    enum EndedAction: Equatable {
        /// 无未结算中断，或该中断已被显式操作处理：不改播放意图。
        case ignore
        case resume
        case stop
    }

    private(set) var isInterrupted = false
    private var wasPlayingBeforeInterruption = false
    private var hasUnsettledInterruption = false
    private var handledExplicitly = false

    mutating func began(wasPlaying: Bool) {
        wasPlayingBeforeInterruption = wasPlaying
        isInterrupted = true
        hasUnsettledInterruption = true
        handledExplicitly = false
    }

    /// 用户明确续播：清中断标志起播，并标记这次中断已处理，
    /// 之后迟到的 `.ended` 只结算、不再改播放意图。
    mutating func explicitResume() {
        if hasUnsettledInterruption {
            handledExplicitly = true
        }
        isInterrupted = false
        wasPlayingBeforeInterruption = false
    }

    /// 耳机路由消失：暂停且不自动外放（调用方执行暂停），
    /// 同样标记已处理，迟到的 `.ended` 不得改其后的显式操作。
    mutating func routeUnavailable() {
        explicitResume()
    }

    mutating func ended(shouldResumeOption: Bool, wantsPlayback: Bool) -> EndedAction {
        guard hasUnsettledInterruption else { return .ignore }
        let handled = handledExplicitly
        let wasPlaying = wasPlayingBeforeInterruption
        hasUnsettledInterruption = false
        handledExplicitly = false
        isInterrupted = false
        wasPlayingBeforeInterruption = false
        if handled { return .ignore }
        return shouldResumeOption && wasPlaying && wantsPlayback ? .resume : .stop
    }

    mutating func reset() {
        self = AudioBookInterruptionState()
    }
}

/// 有声书播放生命周期纯值类型状态机。
///
/// 收口播放意图、抢占让路、中断结算、离开、播完本章续播、流失效与自动刷新记账，
/// 并通过 `intentGeneration` 区分「用户当下重试」与「异步登录回调恢复」，
/// 防止迟到登录回调覆盖更新的暂停、切章或其他播放器所有权。
struct AudioBookPlaybackStateMachine: Equatable {
    struct AuthRecoveryTicket: Equatable, Sendable {
        let chapterID: String
        let intentGeneration: UInt64
    }

    enum ToggleAction: Equatable {
        case pause
        case resume
    }

    enum ResumeAction: Equatable {
        /// 已离开播放页：不激活会话、不改状态。
        case ignore
        /// 「播完本章」暂停后续播：先激活音频会话，再切到下一章。
        case advanceToNextChapter
        /// 正在取流中：已恢复播放意图与音频会话，等待当前取流完成后自动起播。
        case waitForInFlightLoad
        /// 需要重新拉取当前章音频流（无播放器或流已失效）。
        case loadChapter(forceRefresh: Bool)
        /// 已有就绪播放器，直接尝试自动起播。
        case startPlayback
    }

    struct ResumeOutcome: Equatable {
        let action: ResumeAction
        let clearedInterruption: Bool
    }

    enum InterruptionEndedDecision: Equatable {
        case ignore
        case resume
        case stop
    }

    private(set) var hasLeftPlayer = false
    private(set) var wantsPlayback = true
    private(set) var yieldedToOtherPlayback = false
    private(set) var resumesAtNextChapter = false
    private(set) var requiresFreshStream = false
    private(set) var intentGeneration: UInt64 = 0
    private(set) var interruption = AudioBookInterruptionState()
    private(set) var streamAutoRefresh = AudioStreamAutoRefreshPolicy()

    /// 唯一自动起播与活跃意图判定：未离开、未让路、有播放意图且未处于中断态。
    var canAutoPlay: Bool {
        !hasLeftPlayer && !yieldedToOtherPlayback && wantsPlayback && !interruption.isInterrupted
    }

    var shouldClaimOwnershipForRemoteCommands: Bool {
        !hasLeftPlayer && !yieldedToOtherPlayback
    }

    var pendingAutoRefresh: AudioStreamAutoRefreshPolicy.PendingRefresh? {
        streamAutoRefresh.pendingRefresh
    }

    func makeAuthRecoveryTicket(chapterID: String) -> AuthRecoveryTicket {
        AuthRecoveryTicket(chapterID: chapterID, intentGeneration: intentGeneration)
    }

    func shouldSustainBackgroundGap(
        isLoadingURL: Bool,
        isWaitingToPlay: Bool,
        isPlaying: Bool,
        currentTime: TimeInterval,
        duration: TimeInterval
    ) -> Bool {
        guard canAutoPlay else { return false }
        if isLoadingURL || isWaitingToPlay {
            return true
        }
        return isPlaying && BackgroundPlaybackKeepAlive.shouldSustainDuringPlayback(
            currentTime: currentTime,
            duration: duration
        )
    }

    func resolveTogglePlayPause(
        hasError: Bool,
        isPlaying: Bool,
        isLoadingURL: Bool,
        hasPendingResumeTime: Bool,
        isRestoringPosition: Bool
    ) -> ToggleAction {
        if !hasError && canAutoPlay && (isPlaying || isLoadingURL || hasPendingResumeTime || isRestoringPosition) {
            return .pause
        }
        return .resume
    }

    mutating func requestResume(
        hasPlayer: Bool,
        playerOrItemFailed: Bool,
        isLoadingURL: Bool
    ) -> ResumeOutcome {
        guard !hasLeftPlayer else {
            return ResumeOutcome(action: .ignore, clearedInterruption: false)
        }
        intentGeneration &+= 1
        let clearedInterruption = interruption.isInterrupted
        if clearedInterruption {
            interruption.explicitResume()
        }
        if resumesAtNextChapter {
            resumesAtNextChapter = false
            wantsPlayback = true
            yieldedToOtherPlayback = false
            return ResumeOutcome(action: .advanceToNextChapter, clearedInterruption: clearedInterruption)
        }
        wantsPlayback = true
        yieldedToOtherPlayback = false
        let needsRefresh = requiresFreshStream || playerOrItemFailed
        if !hasPlayer || needsRefresh {
            let action: ResumeAction = isLoadingURL ? .waitForInFlightLoad : .loadChapter(forceRefresh: needsRefresh)
            return ResumeOutcome(action: action, clearedInterruption: clearedInterruption)
        }
        return ResumeOutcome(action: .startPlayback, clearedInterruption: clearedInterruption)
    }

    /// 显式切换新章或重新加载：同步清理残留中断、让路标志与旧章自动刷新记账，并确立播放意图。
    @discardableResult
    mutating func beginChapterSwitch() -> Bool {
        guard !hasLeftPlayer else { return false }
        intentGeneration &+= 1
        interruption.explicitResume()
        resumesAtNextChapter = false
        requiresFreshStream = false
        streamAutoRefresh.reset()
        wantsPlayback = true
        yieldedToOtherPlayback = false
        return true
    }

    /// 用户当下点击「重试」：直接恢复播放意图并清掉残留中断/让路与旧章刷新记账。
    @discardableResult
    mutating func beginExplicitRetry() -> Bool {
        guard !hasLeftPlayer else { return false }
        intentGeneration &+= 1
        interruption.explicitResume()
        resumesAtNextChapter = false
        wantsPlayback = true
        yieldedToOtherPlayback = false
        streamAutoRefresh.reset()
        return true
    }

    /// 异步登录完成后的恢复：必须核验请求时的章节与播放意图世代，
    /// 若等待登录期间已暂停、切章、离开、中断或被其他播放方抢占，则拒绝接管，不覆盖较新意图。
    @discardableResult
    mutating func beginAuthRecovery(
        ticket: AuthRecoveryTicket,
        currentChapterID: String
    ) -> Bool {
        guard !hasLeftPlayer,
              !yieldedToOtherPlayback,
              !interruption.isInterrupted,
              currentChapterID == ticket.chapterID,
              intentGeneration == ticket.intentGeneration
        else {
            return false
        }
        intentGeneration &+= 1
        resumesAtNextChapter = false
        wantsPlayback = true
        streamAutoRefresh.reset()
        return true
    }

    mutating func pause(preservingIntent: Bool) {
        if !preservingIntent {
            wantsPlayback = false
            intentGeneration &+= 1
        }
    }

    /// 被朗读或视频抢占出声权：同步收回播放意图并推进世代，
    /// 避免缓冲中让路后首次点播放误判为暂停、退后台误持保活或迟到登录回调抢回出声权。
    mutating func yieldToOtherPlayback() {
        yieldedToOtherPlayback = true
        wantsPlayback = false
        intentGeneration &+= 1
    }

    mutating func interruptionBegan(isEffectivelyPlaying: Bool) {
        interruption.began(wasPlaying: wantsPlayback && isEffectivelyPlaying)
    }

    mutating func interruptionEnded(shouldResumeOption: Bool) -> InterruptionEndedDecision {
        switch interruption.ended(shouldResumeOption: shouldResumeOption, wantsPlayback: wantsPlayback) {
        case .ignore:
            return .ignore
        case .resume:
            guard !hasLeftPlayer, !yieldedToOtherPlayback else {
                wantsPlayback = false
                intentGeneration &+= 1
                return .stop
            }
            return .resume
        case .stop:
            wantsPlayback = false
            intentGeneration &+= 1
            return .stop
        }
    }

    mutating func routeUnavailable() {
        interruption.routeUnavailable()
        wantsPlayback = false
        intentGeneration &+= 1
    }

    mutating func markStopAtChapterEnd() {
        wantsPlayback = false
        resumesAtNextChapter = true
        intentGeneration &+= 1
    }

    mutating func clearNextChapterResume() {
        resumesAtNextChapter = false
    }

    mutating func markFreshStreamRequired() {
        requiresFreshStream = true
    }

    mutating func markStreamLoaded() {
        requiresFreshStream = false
    }

    mutating func markPlaybackFailed() {
        requiresFreshStream = true
        wantsPlayback = false
        intentGeneration &+= 1
    }

    mutating func resetStreamAutoRefresh() {
        streamAutoRefresh.reset()
    }

    mutating func handlePlaybackFailure(
        chapterKey: String,
        playerID: Int,
        itemID: Int,
        generation: UInt64
    ) -> AudioStreamAutoRefreshPolicy.Decision {
        streamAutoRefresh.handleFailure(
            chapterKey: chapterKey,
            playerID: playerID,
            itemID: itemID,
            generation: generation,
            wantsPlayback: wantsPlayback,
            hasLeftPlayer: hasLeftPlayer,
            yieldedToOtherPlayback: yieldedToOtherPlayback,
            isInterrupted: interruption.isInterrupted
        )
    }

    mutating func validatePendingRefresh(
        _ pending: AudioStreamAutoRefreshPolicy.PendingRefresh,
        chapterKey: String,
        playerID: Int?,
        itemID: Int?,
        generation: UInt64
    ) -> Bool {
        streamAutoRefresh.validatePendingRefresh(
            pending,
            chapterKey: chapterKey,
            playerID: playerID,
            itemID: itemID,
            generation: generation,
            wantsPlayback: wantsPlayback,
            hasLeftPlayer: hasLeftPlayer,
            yieldedToOtherPlayback: yieldedToOtherPlayback,
            isInterrupted: interruption.isInterrupted
        )
    }

    mutating func leave() {
        hasLeftPlayer = true
        wantsPlayback = false
        resumesAtNextChapter = false
        intentGeneration &+= 1
        interruption.reset()
        streamAutoRefresh.reset()
    }
}
