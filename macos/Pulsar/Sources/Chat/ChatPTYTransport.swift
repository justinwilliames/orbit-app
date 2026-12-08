import Foundation
import Darwin
import ChatPTY

/// Shared by both chat paths. Deliberately an allowlist, never a scrub of an
/// inherited environment: nested Claude markers can disable transcript saving.
enum ChatEnvironment {
    static func clean(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                      source: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        ["HOME": home.path, "PATH": source["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin",
         "LANG": source["LANG"] ?? "en_US.UTF-8", "USER": source["USER"] ?? NSUserName(),
         "TMPDIR": source["TMPDIR"] ?? NSTemporaryDirectory(), "SHELL": source["SHELL"] ?? "/bin/zsh"]
    }
}

@MainActor
final class ChatPTYTransport: ChatTransport {
    private var child: ChatPTYChild?
    private var input: FileHandle?
    private let writes = DispatchQueue(label: "com.pulsar.chat.pty.write")
    private let environment: [String: String]
    private var events: AsyncStream<ChatTransportEvent>.Continuation?

    init(environment: [String: String] = ChatEnvironment.clean()) { self.environment = environment }

    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        stop()
        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let env = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for value in argv + env { free(value) } }
        var master: Int32 = -1
        let child = argv.withUnsafeBufferPointer { args in
            env.withUnsafeBufferPointer { values in
                pulsar_chat_spawn(&master, executable.path, args.baseAddress!, values.baseAddress!, cwd.path)
            }
        }
        guard child > 0 else { throw POSIXError(.EIO) }
        let writer = dup(master)
        guard writer >= 0 else { close(master); kill(child, SIGTERM); throw POSIXError(.EIO) }
        _ = fcntl(writer, F_SETFD, FD_CLOEXEC)
        let lifecycle = ChatPTYChild(pid: child)
        self.child = lifecycle; input = FileHandle(fileDescriptor: writer, closeOnDealloc: true)
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        events = continuation
        DispatchQueue.global(qos: .userInitiated).async {
            var bytes = [UInt8](repeating: 0, count: 16_384)
            while true {
                let count = Darwin.read(master, &bytes, bytes.count)
                if count > 0 { continuation.yield(.bytes(Data(bytes.prefix(count)))) }
                else if count < 0 && errno == EINTR { continue }
                else { break }
            }
            close(master)
            continuation.yield(.exited(lifecycle.wait()))
            continuation.finish()
        }
        return stream
    }

    func write(_ data: Data) throws {
        guard let input, child != nil else { throw POSIXError(.EPIPE) }
        let events = events
        writes.async {
            do { try input.write(contentsOf: data) }
            catch { events?.yield(.writeFailed) }
        }
    }

    func interrupt() throws { try write(Data([3])) }

    func stop() {
        let handle = input
        input = nil; events = nil
        // Serialize close after queued writes; never reuse a closed descriptor in a write.
        writes.async { try? handle?.close() }
        child?.terminate(); child = nil
    }
}

/// PID ownership spans waitid (without reaping) and the locked waitpid. Both
/// termination signals check the same lock before the PID can be recycled.
private final class ChatPTYChild: @unchecked Sendable {
    private let pid: pid_t
    private let lock = NSLock()
    private var reaped = false
    init(pid: pid_t) { self.pid = pid }
    func terminate() {
        signal(SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { self.signal(SIGKILL) }
    }
    private func signal(_ value: Int32) {
        lock.lock(); defer { lock.unlock() }
        if !reaped { Darwin.kill(-pid, value) }
    }
    func wait() -> Int32 {
        _ = pulsar_chat_wait_exit(pid)
        lock.lock(); defer { lock.unlock() }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        reaped = true
        return (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    }
}
