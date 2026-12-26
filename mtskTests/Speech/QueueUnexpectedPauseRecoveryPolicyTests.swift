import Foundation
import Testing
@testable import mtsk

@Suite("TTS queue unexpected pause recovery")
struct QueueUnexpectedPauseRecoveryPolicyTests {

    @Test func firstUnexpectedPauseAttemptsRecoveryOnceWithoutProgress() {
        let item = NSObject()
        let itemID = ObjectIdentifier(item)
        var policy = QueueUnexpectedPauseRecoveryPolicy()

        let initial = policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 0)
        #expect(initial)
        let repeated = policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 0)
        #expect(!repeated)
        let beforeThreshold = policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 1.9)
        #expect(!beforeThreshold)
    }

    @Test func recoveryAllowedAgainAfterPlaybackProgresses() {
        let item = NSObject()
        let itemID = ObjectIdentifier(item)
        var policy = QueueUnexpectedPauseRecoveryPolicy()

        let initial = policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 3)
        #expect(initial)
        let beforeThreshold = policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 4)
        #expect(!beforeThreshold)
        let atThreshold = policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 5)
        #expect(atThreshold)
    }

    @Test func nextSegmentGetsItsOwnRecoveryAttempt() {
        let first = NSObject()
        let second = NSObject()
        var policy = QueueUnexpectedPauseRecoveryPolicy()

        let firstAttempt = policy.shouldAttemptRecovery(itemID: ObjectIdentifier(first), playbackTime: 0)
        #expect(firstAttempt)
        let repeated = policy.shouldAttemptRecovery(itemID: ObjectIdentifier(first), playbackTime: 0)
        #expect(!repeated)
        let nextSegment = policy.shouldAttemptRecovery(itemID: ObjectIdentifier(second), playbackTime: 0)
        #expect(nextSegment)
    }

    @Test func manualResetAllowsRecoveryAtSamePosition() {
        let item = NSObject()
        let itemID = ObjectIdentifier(item)
        var policy = QueueUnexpectedPauseRecoveryPolicy()

        let initial = policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 0)
        #expect(initial)
        let repeated = policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 0)
        #expect(!repeated)
        policy.reset()
        let afterReset = policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 0)
        #expect(afterReset)
    }
}

@Suite("TTS queue recovery confirmation")
struct QueueRecoveryConfirmationPolicyTests {

    private func outcome(
        isCurrentGeneration: Bool = true,
        isSameQueueItem: Bool = true,
        wantsPlayback: Bool = true,
        isPaused: Bool = true,
        isWaiting: Bool = false,
        startPlaybackTime: TimeInterval = 0,
        currentPlaybackTime: TimeInterval = 0
    ) -> QueueRecoveryConfirmationOutcome {
        QueueRecoveryConfirmationPolicy.outcome(
            isCurrentGeneration: isCurrentGeneration,
            isSameQueueItem: isSameQueueItem,
            wantsPlayback: wantsPlayback,
            isPaused: isPaused,
            isWaiting: isWaiting,
            startPlaybackTime: startPlaybackTime,
            currentPlaybackTime: currentPlaybackTime
        )
    }

    @Test func persistentPausedWithoutSecondNotificationSettlesPaused() {
        #expect(outcome() == .settlePaused)
        #expect(outcome(currentPlaybackTime: 0.1) == .settlePaused)
    }

    @Test func userPauseDuringConfirmationDoesNotNotifyAgain() {
        #expect(outcome(wantsPlayback: false) == .stale)
    }

    @Test func normalWaitingBufferingIsNotSettled() {
        #expect(outcome(isPaused: false, isWaiting: true) == .waiting)
    }

    @Test func progressedPlaybackIsNotSettled() {
        #expect(outcome(isPaused: false, currentPlaybackTime: 1) == .progressed)
        #expect(outcome(currentPlaybackTime: 0.5) == .progressed)
    }

    @Test func staleGenerationOrItemIsIgnored() {
        #expect(outcome(isCurrentGeneration: false) == .stale)
        #expect(outcome(isSameQueueItem: false) == .stale)
    }
}

@Suite("Now Playing rate policy")
struct NowPlayingRatePolicyTests {

    @Test func actuallyPlayingNeverPublishesPausedRate() {
        // 中断恢复竞态：意图标志还没翻回 true，但播放器已经出声，
        // 控制中心不能继续显示暂停（否则点播放会被当成无操作）。
        #expect(NowPlayingRatePolicy.rate(wantsPlayback: false, isActuallyPlaying: true, currentRate: 1.25) == 1.25)
    }

    @Test func bufferingWithPlaybackIntentKeepsRate() {
        #expect(NowPlayingRatePolicy.rate(wantsPlayback: true, isActuallyPlaying: false, currentRate: 1.5) == 1.5)
    }

    @Test func pausedPublishesZeroRate() {
        #expect(NowPlayingRatePolicy.rate(wantsPlayback: false, isActuallyPlaying: false, currentRate: 1.5) == 0)
    }
}
