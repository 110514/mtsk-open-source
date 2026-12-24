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
