import AppKit
import Darwin

/// Cache UI identity while AppKit is healthy. An exception handler must never ask
/// the broken layout/responder tree to describe itself.
final class ExceptionCapture: @unchecked Sendable {
    static let shared = ExceptionCapture()
    private let lock = NSLock()
    private var context: [String: Any] = [:]
    private var observers: [NSObjectProtocol] = []
    private let directory: URL
    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/pulsar/crashes")) { self.directory = directory }
    @MainActor func install() {
        UserDefaults.standard.set(true, forKey: "NSApplicationCrashOnExceptions")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSSetUncaughtExceptionHandler { exception in
            ExceptionCapture.shared.capture(exception)
            // AppKit also traps with NSApplicationCrashOnExceptions. Explicit abort
            // covers exceptions escaping outside its event dispatch.
            Darwin.abort()
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { Self.shared.updateContext() }
            })
        }
        updateContext()
        DispatchQueue.global(qos: .utility).async { self.replay() }
    }
    @MainActor func updateContext() {
        let value: [String: Any] = ["frontWindowID": NSApp.keyWindow?.identifier?.rawValue ?? NSApp.keyWindow.map { String($0.windowNumber) } ?? "",
                                    "frontModuleID": ModuleLayoutStore.shared.focused.rawValue]
        lock.lock(); context = value; lock.unlock()
    }
    func capture(_ exception: NSException) {
        lock.lock(); var object = context; lock.unlock()
        object["frontWindowID"] = object["frontWindowID"] ?? ""
        object["frontModuleID"] = object["frontModuleID"] ?? ""
        object["ts"] = Date().timeIntervalSince1970
        object["name"] = exception.name.rawValue
        object["reason"] = exception.reason ?? ""
        object["callStackSymbols"] = exception.callStackSymbols
        object["buildCommit"] = LocalEvents.build
        let file = directory.appendingPathComponent("\(Int(Date().timeIntervalSince1970 * 1000))-exception.json")
        // Deliberately synchronous: this record must reach disk before the trap.
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            let fd = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }
            data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { break }; offset += count
                }
            }
            fsync(fd)
        } catch { /* Never recurse through logging or AppKit during an exception. */ }
    }
    func replay(events: LocalEvents = .shared) {
        let fm = FileManager.default
        for file in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] where file.lastPathComponent.hasSuffix("-exception.json") {
            let marker = file.appendingPathExtension("reported")
            guard !fm.fileExists(atPath: marker.path), let data = try? Data(contentsOf: file),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            events.record("crash.exception", surface: "app", props: object)
            if events.flush() { fm.createFile(atPath: marker.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        }
    }
}

enum LaunchHealth {
    private static let lock = NSLock()
    private static var reported = false
    static let began: TimeInterval = {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, size) == size else { return Date().timeIntervalSince1970 }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    }()
    static func healthy() {
        lock.lock(); let first = !reported; reported = true; lock.unlock()
        LocalEvents.shared.record(first ? "launch.healthy" : "server.healthy", surface: "app", props: ["seconds": Date().timeIntervalSince1970 - began])
    }
}
