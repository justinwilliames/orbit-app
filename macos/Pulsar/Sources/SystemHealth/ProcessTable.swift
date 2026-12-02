import Foundation
import Darwin

/// One libproc representation shared by session discovery and health telemetry.
/// CPU is cumulative nanoseconds; memory is physical footprint, never resident size.
struct ProcessReading: Equatable, Sendable {
    var pid: Int
    var parent: Int
    var name: String
    var identity: String
    var started: TimeInterval = 0
    var cpuNanoseconds: UInt64?
    var footprint: UInt64?
    var isAgent: Bool { ["claude", "codex", "xcodebuild", "xctest", "swift-build", "swift-test", "swift-frontend"].contains(name) }
}

enum ProcessTable {
    static func read(agentUsageOnly: Bool = false) -> [ProcessReading]? {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return nil }
        var pids = [Int32](repeating: 0, count: Int(capacity) + 256)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return nil }
        return pids.prefix(Int(count)).filter { $0 > 0 }.compactMap { read(pid: $0, agentUsageOnly: agentUsageOnly) }
    }
    static func read(pid: Int32, agentUsageOnly: Bool = false) -> ProcessReading? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info) else { return nil }
        let command = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        let name: String
        if agentUsageOnly || ["claude", "codex", "xcodebuild", "xctest", "swift-build", "swift-test", "swift-frontend"].contains(command) {
            // Health only displays these short kernel command names. Ancestor rows
            // need identity/parent links, not an allocated executable path and URL.
            name = command
        } else {
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let length = proc_pidpath(pid, &path, UInt32(path.count))
            name = length > 0 ? URL(fileURLWithPath: String(cString: path)).lastPathComponent : command
        }
        // Start time, including microseconds, guards every signal and delta against PID reuse.
        let identity = "\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
        var usage = rusage_info_v2()
        let needsUsage = !agentUsageOnly || pid == getpid() || ["claude", "codex", "xcodebuild", "xctest", "swift-build", "swift-test", "swift-frontend"].contains(name)
        let ok = needsUsage && withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) == 0 }
        }
        return ProcessReading(pid: Int(pid), parent: Int(info.pbi_ppid), name: name, identity: identity,
            started: Double(info.pbi_start_tvsec), cpuNanoseconds: ok ? usage.ri_user_time + usage.ri_system_time : nil,
            footprint: ok ? usage.ri_phys_footprint : nil)
    }
    /// Registry format is the existing CLI's `lstart` format, including space-padded day.
    static func registryStart(_ reading: ProcessReading) -> String {
        var timestamp = time_t(reading.started), local = tm()
        localtime_r(&timestamp, &local)
        var bytes = [CChar](repeating: 0, count: 64)
        strftime(&bytes, bytes.count, "%a %b %e %T %Y", &local)
        return String(cString: bytes)
    }
    static func transcriptPaths(pid: Int32) -> [String] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0, size < 4_194_304 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride + 16)
        let bytes = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard bytes > 0 else { return [] }
        return Array(Set(fds.prefix(Int(bytes) / MemoryLayout<proc_fdinfo>.stride).compactMap { fd -> String? in
            guard fd.proc_fdtype == PROX_FDTYPE_VNODE else { return nil }
            var info = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout.size(ofValue: info))) > 0 else { return nil }
            let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            return path.hasSuffix(".jsonl") && path.contains("/.claude/projects/") && !path.contains("/subagents/") && !path.contains("/tool-results/") ? path : nil
        })).sorted()
    }
}
