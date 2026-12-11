import Foundation

/// Relocatable resource lookup for installed apps, SwiftPM executables and
/// XCTest. Never embed or fall back to the build machine's absolute path.
///
/// Never call `Bundle.module` in this target. SwiftPM's generated accessor only
/// looks beside the main bundle (Orbit.app/Pulsar_Pulsar.bundle, outside
/// Contents/, which codesign rejects) or at the absolute .build path of the
/// machine that compiled it, and it calls fatalError when both are missing.
/// Releases v0.0.9 to v0.0.11 crashed on launch on every Mac except the build
/// runner for exactly this reason. `scripts/check-app-resources.sh` fails the
/// release if `Bundle.module` appears anywhere else in Sources.
enum PulsarResources {
    static let bundleName = "Pulsar_Pulsar.bundle"

    /// Every place Pulsar_Pulsar.bundle can live: Contents/Resources in the
    /// packaged app, beside the executable for `swift run`, beside the .xctest
    /// for `swift test`.
    private static let bundleCandidates: [URL] = {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent(bundleName))
        }
        if let executable = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(executable.appendingPathComponent(bundleName))
        }
        for bundle in Bundle.allBundles where bundle.bundleURL.pathExtension == "xctest" {
            candidates.append(bundle.bundleURL.deletingLastPathComponent().appendingPathComponent(bundleName))
        }
        return candidates
    }()

    private static func resourceDirectory(in candidate: URL) -> URL? {
        for directory in [candidate, candidate.appendingPathComponent("Contents/Resources")] {
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("cast.json").path) { return directory }
        }
        return nil
    }

    static let root: URL = {
        let candidates = [Bundle.main.resourceURL].compactMap { $0 } + bundleCandidates
        for candidate in candidates {
            if let directory = resourceDirectory(in: candidate) { return directory }
        }
        preconditionFailure("Pulsar's bundled resources are missing")
    }()

    /// The resource directory of Pulsar_Pulsar.bundle itself, when it can be found.
    static let bundleRoot: URL? = bundleCandidates.lazy.compactMap { resourceDirectory(in: $0) }.first

    /// Pulsar_Pulsar.bundle's resources, else the flat root.
    static var resourceURL: URL? { bundleRoot ?? root }

    static func url(forResource name: String, withExtension ext: String) -> URL? {
        let url = root.appendingPathComponent(name + "." + ext)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Main bundle first (the packaging lifts some folders into Contents/Resources),
    /// then Pulsar_Pulsar.bundle.
    static func url(forResource name: String, withExtension ext: String, subdirectory: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: subdirectory) { return url }
        for base in [bundleRoot, root].compactMap({ $0 }) {
            let url = base.appendingPathComponent(subdirectory, isDirectory: true).appendingPathComponent(name + "." + ext)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }
}
