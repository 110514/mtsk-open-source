import Foundation
import Testing
@testable import mtsk

@Suite("TTS queue unexpected pause recovery")
struct QueueUnexpectedPauseRecoveryPolicyTests {

    @Test func firstUnexpectedPauseAttemptsRecoveryOnceWithoutProgress() {
        let item = NSObject()
        let itemID = ObjectIdentifier(item)
        var policy = QueueUnexpectedPauseRecoveryPolicy()

        #expect(policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 0))
        #expect(!policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 0))
        #expect(!policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 1.9))
    }

    @Test func recoveryAllowedAgainAfterPlaybackProgresses() {
        let item = NSObject()
        let itemID = ObjectIdentifier(item)
        var policy = QueueUnexpectedPauseRecoveryPolicy()

        #expect(policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 3))
        #expect(!policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 4))
        #expect(policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 5))
    }

    @Test func nextSegmentGetsItsOwnRecoveryAttempt() {
        let first = NSObject()
        let second = NSObject()
        var policy = QueueUnexpectedPauseRecoveryPolicy()

        #expect(policy.shouldAttemptRecovery(itemID: ObjectIdentifier(first), playbackTime: 0))
        #expect(!policy.shouldAttemptRecovery(itemID: ObjectIdentifier(first), playbackTime: 0))
        #expect(policy.shouldAttemptRecovery(itemID: ObjectIdentifier(second), playbackTime: 0))
    }

    @Test func manualResetAllowsRecoveryAtSamePosition() {
        let item = NSObject()
        let itemID = ObjectIdentifier(item)
        var policy = QueueUnexpectedPauseRecoveryPolicy()

        #expect(policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 0))
        #expect(!policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 0))
        policy.reset()
        #expect(policy.shouldAttemptRecovery(itemID: itemID, playbackTime: 0))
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
