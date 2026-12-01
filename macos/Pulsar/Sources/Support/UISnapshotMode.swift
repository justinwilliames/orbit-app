import Foundation

/// Explicit, release-build-compatible isolation for the opt-in UI review harness.
/// Check this before opening any personal store, watcher, daemon or web session.
enum UISnapshotMode {
    static let enabled = !(ProcessInfo.processInfo.environment["PULSAR_UI_SNAPSHOTS"] ?? "").isEmpty
    static let isolatedHome = FileManager.default.temporaryDirectory
        .appendingPathComponent("pulsar-ui-snapshots-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    @MainActor static func connectionStatus(connected: Bool = true) -> ClaudeCLIStatus {
        ClaudeCLIStatus(version: "Fixture CLI", loggedIn: connected,
            authMethod: connected ? "Fixture" : nil, verifiedAt: Date(),
            reason: connected ? nil : "Disconnected fixture")
    }
    static let defaults: UserDefaults = enabled
        ? UserDefaults(suiteName: "Pulsar.UISnapshots.\(ProcessInfo.processInfo.processIdentifier)")! : .standard
}

/// XCTest's main bundle is the test runner. Snapshot reviews use the app recipe's
/// Info.plist instead, so version and distribution controls match the served app.
@MainActor
enum PulsarAppInfo {
    static var snapshotMetadata: [String: Any] = [:]
    static func object(forInfoDictionaryKey key: String) -> Any? {
        UISnapshotMode.enabled ? snapshotMetadata[key] : Bundle.main.object(forInfoDictionaryKey: key)
    }
}
