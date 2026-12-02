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
    var isAgent: Bool { ProcessTable.agentNames.contains(name) }
}

enum ProcessTable {
    private static let inventory = ProcessNameInventory()
    static func invalidateNameCache() { inventory.invalidate() }
    static let agentNames: Set<String> = ["claude", "codex", "xcodebuild", "xctest", "swift-build", "swift-test", "swift-frontend"]
    static func read(agentUsageOnly: Bool = false) -> [ProcessReading]? {
        if agentUsageOnly { return filtered(names: agentNames, includingSelf: true, usage: true) }
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return nil }
        var pids = [Int32](repeating: 0, count: Int(capacity) + 256)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return nil }
        return pids.prefix(Int(count)).filter { $0 > 0 }.compactMap { read(pid: $0, agentUsageOnly: agentUsageOnly) }
    }
    /// Filter the kernel executable name before allocating paths or reading BSD
    /// metadata/usage. Both consumers need ancestors of selected processes only.
    static func sessionCandidates(fresh: Bool = false) -> [ProcessReading]? {
        filtered(names: ["claude", "codex"], includingSelf: false, usage: false, fresh: fresh)
    }
    private static func filtered(names: Set<String>, includingSelf: Bool, usage: Bool, fresh: Bool = false) -> [ProcessReading]? {
        guard let listed = inventory.read(fresh: fresh) else { return nil }
        var result: [Int: ProcessReading] = [:]
        for (pid, name) in listed where names.contains(name) || (includingSelf && pid == getpid()) {
            guard let row = read(pid: pid, agentUsageOnly: usage, identityOnly: !usage) else {
                if !usage && (errno == EPERM || errno == EACCES) { return nil }
                continue // exited or inaccessible between name and identity reads
            }
            result[row.pid] = row
        }
        for row in Array(result.values) {
            var parent = row.parent, seen = Set<Int>()
            while parent > 1, result[parent] == nil, seen.insert(parent).inserted,
                  let ancestor = read(pid: Int32(parent), identityOnly: true) {
                result[parent] = ancestor; parent = ancestor.parent
            }
        }
        return result.values.sorted { $0.pid < $1.pid }
    }
    static func hasShellChild(of pid: Int32) -> Bool {
        var pids = [Int32](repeating: 0, count: 128)
        let count = pids.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return false }
        return pids.prefix(Int(count)).contains { child in
            child > 0 && read(pid: child, identityOnly: true).map { ["zsh", "bash", "sh"].contains($0.name) } == true
        }
    }
    static func read(pid: Int32, agentUsageOnly: Bool = false, identityOnly: Bool = false) -> ProcessReading? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info) else { return nil }
        let command = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        let name: String
        if identityOnly || agentUsageOnly || agentNames.contains(command) {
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
        let needsUsage = !identityOnly && (!agentUsageOnly || pid == getpid() || agentNames.contains(name))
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

/// Health and identity subscribers wake on the same clock edge. Share the name
/// inventory for that edge; BSD identity/CPU reads always remain fresh. This avoids
/// repeated full proc_name walks, without caching signal targets. Stable PID sets
/// use a ten-second name deadline; new PIDs are selected on the next clock edge.
private final class ProcessNameInventory: @unchecked Sendable {
    private let lock = NSLock()
    private var previous: (time: TimeInterval, names: [Int32: String])?
    private var knownPIDs = Set<Int32>()
    private var lastFullRead = -Double.infinity
    func invalidate() { lock.withLock { previous = nil; lastFullRead = -.infinity } }
    func read(fresh: Bool) -> [Int32: String]? {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if !fresh, let previous, now >= previous.time, now - previous.time < 1 { return previous.names }
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return nil }
        var pids = [Int32](repeating: 0, count: Int(capacity) + 256)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return nil }
        let current = Set(pids.prefix(Int(count)).filter { $0 > 0 })
        // New PIDs are checked immediately. An exec or a PID recycled entirely
        // between polls is discovered by the bounded full-name deadline.
        let full = fresh || now < lastFullRead || now - lastFullRead >= 10
        let changed = full ? current : current.subtracting(knownPIDs)
        var selected = (previous?.names ?? [:]).filter { current.contains($0.key) }
        if full { selected.removeAll(keepingCapacity: true) }
        var readable = 0
        var name = [CChar](repeating: 0, count: 64)
        for pid in changed {
            guard proc_name(pid, &name, UInt32(name.count)) > 0 else { continue }
            readable += 1
            let value = String(cString: name)
            if ProcessTable.agentNames.contains(value) || pid == getpid() { selected[pid] = value }
        }
        guard !full || readable > 0 else { return nil }
        knownPIDs = current
        if full { lastFullRead = now }
        previous = (ProcessInfo.processInfo.systemUptime, selected)
        return selected
    }
}
