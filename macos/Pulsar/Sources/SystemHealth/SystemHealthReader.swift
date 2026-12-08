import Foundation
import Darwin
import IOKit
import IOKit.ps

struct HealthRawReading: Sendable {
    var time: TimeInterval
    var processes: [ProcessReading]
    var hostTicks: [UInt64]?
    var memoryUsed: UInt64?
    var pressure: Int?
    var swapUsed: UInt64?
    var gpu: Double?
    var pulsarGPU: Double? = nil
    var thermal: String
    var diskFree: Int64?
    var battery: Double?
    var power: String
}

struct HealthEnvironmentReading: Sendable {
    var diskFree: Int64?
    var battery: Double?
    var power: String
}
/// Capacity and battery metadata changes slowly; keep it out of the visible CPU sampling path.
final class HealthEnvironmentCache: @unchecked Sendable {
    private let lock = NSLock()
    private let interval: TimeInterval
    private var previous: (time: TimeInterval, value: HealthEnvironmentReading)?
    init(interval: TimeInterval = 30) { self.interval = interval }
    func read(now: TimeInterval, load: () -> HealthEnvironmentReading) -> HealthEnvironmentReading {
        lock.lock(); defer { lock.unlock() }
        if let previous, now >= previous.time, now - previous.time < interval { return previous.value }
        let value = load(); previous = (now, value); return value
    }
}

enum SystemHealthReader {
    private static let environmentCache = HealthEnvironmentCache()
    static func thermal(_ state: ProcessInfo.ThermalState) -> String {
        switch state { case .nominal: return "Nominal"; case .fair: return "Fair"; case .serious: return "Serious"; case .critical: return "Critical"; @unknown default: return "Unknown" }
    }
    static func gpu(_ dictionary: [String: Any]) -> Double? {
        guard let value = (dictionary["Device Utilization %"] as? NSNumber)?.doubleValue,
              value.isFinite, (0...100).contains(value) else { return nil }
        return value
    }
    static func swap(_ data: Data) -> UInt64? {
        guard data.count == MemoryLayout<xsw_usage>.size else { return nil }
        return data.withUnsafeBytes { $0.loadUnaligned(as: xsw_usage.self).xsu_used }
    }
    private static func gpuUtilization() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var values: [Double] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let raw = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any], let value = gpu(raw) { values.append(value) }
        }
        return values.max()
    }
    static func read() -> HealthRawReading {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        // Aggregate host_processor_info counters include every logical processor.
        var processors: natural_t = 0, processorInfo: processor_info_array_t?, processorCount: mach_msg_type_number_t = 0
        var ticks: [UInt64]?
        if host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &processors, &processorInfo, &processorCount) == KERN_SUCCESS, let pointer = processorInfo {
            var totals = [UInt64](repeating: 0, count: 4)
            for index in 0..<Int(processorCount) { totals[index % 4] += UInt64(UInt32(bitPattern: pointer[index])) }
            ticks = totals
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: pointer)), vm_size_t(Int(processorCount) * MemoryLayout<integer_t>.size))
        }
        var vm = vm_statistics64(), count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let vmOK = withUnsafeMutablePointer(to: &vm) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) == KERN_SUCCESS } }
        var pageSize: vm_size_t = 0
        host_page_size(host, &pageSize)
        // App memory + wired + compressor; cached/purgeable pages are reclaimable.
        let used = vmOK ? (UInt64(vm.active_count) + UInt64(vm.inactive_count) + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count) - min(UInt64(vm.purgeable_count) + UInt64(vm.external_page_count), UInt64(vm.active_count) + UInt64(vm.inactive_count))) * UInt64(pageSize) : nil
        var pressure: Int32 = 0, pressureSize = MemoryLayout<Int32>.size
        let pressureOK = sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &pressureSize, nil, 0) == 0
        var swapValue = xsw_usage(), swapSize = MemoryLayout<xsw_usage>.size
        let swapOK = sysctlbyname("vm.swapusage", &swapValue, &swapSize, nil, 0) == 0
        let environment = environmentCache.read(now: ProcessInfo.processInfo.systemUptime) {
            let disk = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            var battery: Double?, power = "Unknown"
            if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
                power = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? ?? "Unknown"
                if let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
                    for source in sources {
                        guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                              let current = description[kIOPSCurrentCapacityKey] as? Double,
                              let maximum = description[kIOPSMaxCapacityKey] as? Double, maximum > 0 else { continue }
                        battery = current / maximum * 100
                    }
                }
            }
            return HealthEnvironmentReading(diskFree: disk, battery: battery, power: power)
        }
        return HealthRawReading(time: ProcessInfo.processInfo.systemUptime, processes: ProcessTable.read(agentUsageOnly: true) ?? [], hostTicks: ticks,
            memoryUsed: used, pressure: pressureOK ? Int(pressure) : nil, swapUsed: swapOK ? swapValue.xsu_used : nil,
            gpu: gpuUtilization(), thermal: thermal(ProcessInfo.processInfo.thermalState), diskFree: environment.diskFree, battery: environment.battery, power: environment.power)
    }
}
