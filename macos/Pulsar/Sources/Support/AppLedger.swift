import AppKit
import Foundation

enum AppLedger {
    private static let lock = NSLock()
    private static var observers: [NSObjectProtocol] = []
    private static var handoffs: [String: (time: TimeInterval, cause: String)] = [:]
    private static let apps = [
        "com.anthropic.claudefordesktop": "claude",
        "com.tinyspeck.slackmacgap": "slack",
    ]

    static func start() {
        lock.lock()
        defer { lock.unlock() }
        guard observers.isEmpty else { return }
        append([
            "kind": "launch",
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "git": Bundle.main.object(forInfoDictionaryKey: "PulsarGitCommit") as? String ?? "unknown",
        ])
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let running = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let id = running.bundleIdentifier, let app = apps[id] else { return }
                lock.lock()
                defer { lock.unlock() }
                if note.name == NSWorkspace.didActivateApplicationNotification {
                    let elapsed = Date().timeIntervalSince1970 - (handoffs[app]?.time ?? -.infinity)
                    append(["kind": "front", "app": app, "cause": (0...3).contains(elapsed) ? (handoffs[app]?.cause ?? "pulsar") : "user"])
                } else {
                    append(["kind": "back", "app": app])
                }
            })
        }
    }

    static func noteHandoff(app: String, cause: String = "pulsar") {
        guard apps.values.contains(app) else { return }
        lock.lock()
        defer { lock.unlock() }
        handoffs[app] = (Date().timeIntervalSince1970, cause)
        append(["kind": "handoff", "app": app, "cause": cause])
    }

    static func panel(surface: String, visible: Bool) {
        guard surface == "slack" else { return }
        lock.lock()
        defer { lock.unlock() }
        append(["kind": "panel", "surface": surface, "visible": visible])
    }

    // Caller holds the lock; rows contain only the fixed metadata above.
    private static func append(_ fields: [String: Any]) {
        var row = fields
        row["ts"] = Date().timeIntervalSince1970
        guard var data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Pulsar", isDirectory: true)
        let file = directory.appendingPathComponent("ledger.jsonl")
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if !fm.fileExists(atPath: file.path) {
                guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return }
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            NSLog("[AppLedger] append failed: \(error)")
        }
    }
}
