import Darwin
import Foundation

/// A background shell counts as running only while it is doing something: it or a child
/// used real CPU, or its output file grew, within the last ten minutes.
struct ShellProgress {
    struct Reading: Equatable {
        var pid: Int32
        var identity: String
        var started: Date
        /// CPU of the shell, its live descendants and those already reaped, in seconds.
        var cpu: Double
        var outputAt: Date?
    }
    static let quiet: TimeInterval = 600
    /// Share of one core over a sample. A wait, or a loop that only polls, stays below it.
    static let busyShare = 0.01
    static let sample: TimeInterval = 10
    private struct Seen { var identity: String; var cpu: Double; var at: Date; var progress: Date }
    private var seen: [Int32: Seen] = [:]

    /// True while any of these shells has made progress recently.
    mutating func update(_ readings: [Reading], now: Date) -> Bool {
        var any = false
        for reading in readings {
            var entry = seen[reading.pid].flatMap { $0.identity == reading.identity ? $0 : nil }
                ?? Seen(identity: reading.identity, cpu: reading.cpu, at: now, progress: reading.started)
            let elapsed = now.timeIntervalSince(entry.at)
            if elapsed >= Self.sample {
                if (reading.cpu - entry.cpu) / elapsed >= Self.busyShare { entry.progress = now }
                entry.cpu = reading.cpu; entry.at = now
            }
            if let output = reading.outputAt, output <= now { entry.progress = max(entry.progress, output) }
            seen[reading.pid] = entry
            if now.timeIntervalSince(entry.progress) < Self.quiet { any = true }
        }
        return any
    }
    mutating func forget(except alive: Set<Int32>) { seen = seen.filter { alive.contains($0.key) } }

    /// The shells a Claude process started, with their whole trees.
    static func shells(of parent: Int32) -> [Reading] {
        children(parent).compactMap { pid in
            guard let row = ProcessTable.read(pid: pid, identityOnly: true), ["zsh", "bash", "sh"].contains(row.name) else { return nil }
            var total = 0.0, queue = [pid], visited = Set<Int32>(), output: Date?
            while let next = queue.popLast(), visited.insert(next).inserted, visited.count < 256 {
                total += cpu(next); queue += children(next)
                if let at = outputAt(next) { output = max(output ?? at, at) }
            }
            return Reading(pid: pid, identity: row.identity, started: Date(timeIntervalSince1970: row.started), cpu: total, outputAt: output)
        }
    }
    private static func children(_ pid: Int32) -> [Int32] {
        var pids = [Int32](repeating: 0, count: 256)
        let count = pids.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
        return count > 0 ? pids.prefix(Int(count)).filter { $0 > 0 } : []
    }
    private static let tick: Double = {
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info)
        return Double(info.numer) / Double(max(1, info.denom)) / 1_000_000_000
    }()
    private static func cpu(_ pid: Int32) -> Double {
        var usage = rusage_info_v2()
        let ok = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) == 0 }
        }
        guard ok else { return 0 }
        return Double(usage.ri_user_time + usage.ri_system_time + usage.ri_child_user_time + usage.ri_child_system_time) * tick
    }
    /// Newest write to a regular file this process has open as stdout or stderr.
    private static func outputAt(_ pid: Int32) -> Date? {
        [1, 2].compactMap { descriptor -> Date? in
            var info = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, Int32(descriptor), PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout.size(ofValue: info))) > 0,
                  info.pvip.vip_vi.vi_stat.vst_mode & S_IFMT == S_IFREG, info.pvip.vip_vi.vi_stat.vst_size > 0 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(info.pvip.vip_vi.vi_stat.vst_mtime))
        }.max()
    }
}
