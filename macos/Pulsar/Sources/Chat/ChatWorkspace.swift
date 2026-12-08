import Foundation
import Darwin

/// There is no caller-supplied project path in production: trust is only granted
/// to the directory owned by this module, never to the selected mission/repo.
struct ChatWorkspace {
    var home = FileManager.default.homeDirectoryForCurrentUser
    var account: ClaudeAccount = .default
    var directory: URL { home.appendingPathComponent("Library/Application Support/Pulsar/orchestrator-chat") }
    var config: URL { account.configDirectory(home: home)?.appendingPathComponent(".claude.json") ?? home.appendingPathComponent(".claude.json") }

    static func realPath(_ url: URL) throws -> String {
        guard let path = Darwin.realpath(url.path, nil) else { throw POSIXError(.ENOENT) }
        defer { free(path) }
        return String(cString: path)
    }

    func prepare() throws -> URL {
        let fm = FileManager.default
        try ClaudeAccounts(home: home).prepare(account)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let real = URL(fileURLWithPath: try Self.realPath(directory))
        // Refuse redirects outside the home or a symlink at the owned directory.
        let attrs = try fm.attributesOfItem(atPath: directory.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              real.path == (try Self.realPath(home)) + "/Library/Application Support/Pulsar/orchestrator-chat",
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { throw POSIXError(.EPERM) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try acceptTrust(for: real)
        return real
    }

    func acceptTrust(for folder: URL) throws {
        guard folder.path == (try Self.realPath(home)) + "/Library/Application Support/Pulsar/orchestrator-chat",
              folder.path == (try Self.realPath(directory)) else { throw POSIXError(.EPERM) }
        let lock = Darwin.open(config.path + ".pulsar.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw POSIXError(.EACCES) }
        defer { flock(lock, LOCK_UN); close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
        var info = stat()
        let exists = lstat(config.path, &info) == 0
        guard !exists || (info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()) else { throw POSIXError(.EPERM) }
        var object: [String: Any] = [:]
        if exists {
            guard let value = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            object = value
        }
        guard object["projects"] == nil || object["projects"] is [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        var projects = object["projects"] as? [String: Any] ?? [:]
        guard projects[folder.path] == nil || projects[folder.path] is [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        var project = projects[folder.path] as? [String: Any] ?? [:]
        if project["hasTrustDialogAccepted"] as? Bool == true { return }
        project["hasTrustDialogAccepted"] = true
        projects[folder.path] = project; object["projects"] = projects
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let temporary = config.deletingLastPathComponent().appendingPathComponent(".claude.json.pulsar-" + UUID().uuidString)
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        defer { close(fd); unlink(temporary.path) }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(.EIO) }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw POSIXError(.EIO) }
        // Other Claude processes do not take our lock. Refuse a stale overwrite
        // when their config changed during this read-modify-write.
        var current = stat()
        let stillExists = lstat(config.path, &current) == 0
        guard stillExists == exists, !exists || (current.st_ino == info.st_ino && current.st_size == info.st_size &&
              current.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec && current.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec) else {
            throw POSIXError(.EBUSY)
        }
        guard rename(temporary.path, config.path) == 0 else { throw POSIXError(.EIO) }
    }

    func transcript(session: String) -> URL {
        let path = (try? Self.realPath(directory)) ?? directory.path
        let key = path.replacingOccurrences(of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
        return account.projects(home: home).appendingPathComponent("\(key)/\(session).jsonl")
    }
}

/// Only reads appended bytes from the allocated session, never scans a user's
/// project history. Incomplete JSON/UTF-8 remains buffered by ChatJSONLines.
struct ChatTranscriptTail {
    let url: URL
    private(set) var offset: UInt64 = 0
    private var identity: UInt64?
    // Explicit: a private stored property makes the memberwise init private in release builds.
    init(url: URL) { self.url = url }
    mutating func read() throws -> Data {
        guard FileManager.default.fileExists(atPath: url.path) else { return Data() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EIO) }
        let inode = UInt64(info.st_ino)
        // Replacement/truncation fails closed; replaying half a JSON record could
        // splice two messages together. A new connection can safely re-read it.
        guard identity == nil || (identity == inode && UInt64(info.st_size) >= offset) else { throw CocoaError(.fileReadCorruptFile) }
        identity = inode
        try handle.seek(toOffset: offset)
        let bytes = try handle.read(upToCount: 262_144) ?? Data()
        offset += UInt64(bytes.count)
        return bytes
    }
}
