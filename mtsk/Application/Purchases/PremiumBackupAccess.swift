import Foundation

/// App-facing backup entry points fail closed when no entitlement provider is configured.
@MainActor
enum PremiumBackupAccess {
    static func requireExport(using explicitGate: PremiumGate? = nil) async throws {
        try await require(.backupExport, using: explicitGate)
    }

    static func require(_ feature: PremiumFeature, using explicitGate: PremiumGate? = nil) async throws {
        guard let gate = explicitGate ?? PremiumGate.current else { throw PremiumEntitlementsUnavailableError() }
        try await gate.requireResolved(feature)
    }
}
