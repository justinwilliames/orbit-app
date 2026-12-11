import Darwin
import Foundation

/// Append-only local logs under `~/.claude/pulsar` that hold commands, paths and session ids.
/// Every append leaves the file at 0600 (even one an older build created at 0644) and rotates
/// it by size: at `maxBytes` the file moves to `<name>.1`, the old `.1` to `.2`, and so on up
/// to `keep` old generations. Anything older is deleted, never copied elsewhere.
enum PrivateLog {
    static let defaultMaxBytes = 5 * 1024 * 1024
    static let defaultKeep = 2

    struct Refused: Error {}

    static func append(_ data: Data, to url: URL, maxBytes: Int = defaultMaxBytes, keep: Int = defaultKeep) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        rotateIfNeeded(url, adding: data.count, maxBytes: maxBytes, keep: keep)
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Refused() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              fchmod(fd, 0o600) == 0 else { throw Refused() }
        try handle.write(contentsOf: data)
    }

    static func generation(_ url: URL, _ index: Int) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".\(index)")
    }

    /// Rotation is best effort: a failure here never stops the line being written.
    static func rotateIfNeeded(_ url: URL, adding: Int, maxBytes: Int, keep: Int) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              Int(info.st_size) > 0, Int(info.st_size) + adding > maxBytes else { return }
        guard keep > 0 else { _ = Darwin.unlink(url.path); return }
        _ = Darwin.unlink(generation(url, keep).path)
        if keep > 1 {
            for index in stride(from: keep - 1, through: 1, by: -1) {
                _ = Darwin.rename(generation(url, index).path, generation(url, index + 1).path)
            }
        }
        _ = Darwin.rename(url.path, generation(url, 1).path)
        _ = Darwin.chmod(generation(url, 1).path, 0o600)
    }
}
