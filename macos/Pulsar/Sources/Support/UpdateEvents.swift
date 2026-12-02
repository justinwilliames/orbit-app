import Foundation
import Sparkle

final class UpdateEvents: NSObject, SPUUpdaterDelegate {
    static let shared = UpdateEvents()
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        LocalEvents.shared.record("update.available", surface: "setup", props: ["version": item.versionString])
    }
    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        LocalEvents.shared.record("update.downloaded", surface: "setup", props: ["version": item.versionString])
    }
    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        LocalEvents.shared.record("update.install", surface: "setup", props: ["version": item.versionString])
        // A worker flush survives Sparkle terminating the application soon afterwards.
        DispatchQueue.global(qos: .utility).async { LocalEvents.shared.flush() }
    }
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        LocalEvents.shared.record("update.failed", surface: "setup", props: ["code": (error as NSError).code])
    }
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        LocalEvents.shared.record("update.relaunch", surface: "setup")
    }
}
