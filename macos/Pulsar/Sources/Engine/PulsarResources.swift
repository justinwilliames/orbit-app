import Foundation

/// Relocatable resource lookup for installed apps, SwiftPM executables and
/// XCTest. Never embed or fall back to the build machine's absolute path.
enum PulsarResources {
    static let root: URL = {
        var candidates = [Bundle.main.resourceURL].compactMap { $0 }
        if let executable = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(executable.appendingPathComponent("Pulsar_Pulsar.bundle"))
        }
        for bundle in Bundle.allBundles where bundle.bundleURL.pathExtension == "xctest" {
            candidates.append(bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("Pulsar_Pulsar.bundle"))
        }
        for candidate in candidates {
            for directory in [candidate, candidate.appendingPathComponent("Contents/Resources")] {
                if FileManager.default.fileExists(atPath: directory.appendingPathComponent("cast.json").path) { return directory }
            }
        }
        preconditionFailure("Pulsar's bundled resources are missing")
    }()
    static func url(forResource name: String, withExtension ext: String) -> URL? {
        let url = root.appendingPathComponent(name + "." + ext)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}
