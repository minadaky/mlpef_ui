import Darwin
import Foundation
import IOKit.ps

struct HostMetrics: Sendable {
    let cpuBusyPercent: Double?
    let memory: Memory?
    let power: Power?

    struct Memory: Sendable {
        let availableBytes: UInt64
        let totalBytes: UInt64
    }

    enum Power: Sendable {
        case ac, battery, ups
    }
}

struct RunMetrics {
    var elapsed: Duration
    let host: HostMetrics?
}

struct CPUTicks {
    let user: UInt32
    let system: UInt32
    let idle: UInt32
    let nice: UInt32

    func busyPercent(since previous: Self) -> Double? {
        // The kernel publishes cumulative 32-bit counters, which can wrap between samples.
        let busy = UInt64(user &- previous.user) + UInt64(system &- previous.system) + UInt64(nice &- previous.nice)
        let total = busy + UInt64(idle &- previous.idle)
        return total == 0 ? nil : 100 * Double(busy) / Double(total)
    }
}

actor HostMetricsSampler {
    private let totalMemory = ProcessInfo.processInfo.physicalMemory
    private var previousCPU: CPUTicks?
    private var pageSize: vm_size_t = 0

    func sample() -> HostMetrics {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        let currentCPU = cpuTicks(host: host)
        let busy = previousCPU.flatMap { previous in currentCPU?.busyPercent(since: previous) }
        previousCPU = currentCPU
        return HostMetrics(cpuBusyPercent: busy, memory: memory(host: host), power: powerSource())
    }

    private func cpuTicks(host: host_t) -> CPUTicks? {
        var stats = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return CPUTicks(
            user: stats.cpu_ticks.0, system: stats.cpu_ticks.1,
            idle: stats.cpu_ticks.2, nice: stats.cpu_ticks.3
        )
    }

    private func memory(host: host_t) -> HostMetrics.Memory? {
        if pageSize == 0 {
            guard host_page_size(host, &pageSize) == KERN_SUCCESS, pageSize > 0 else { return nil }
        }
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, totalMemory > 0 else { return nil }
        // Free already includes speculative pages. Inactive pages are an estimate of reclaimable RAM.
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count)
        return HostMetrics.Memory(availableBytes: min(pages * UInt64(pageSize), totalMemory), totalBytes: totalMemory)
    }

    private func powerSource() -> HostMetrics.Power? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return nil }
        switch source as String {
        case kIOPMACPowerKey: return .ac
        case kIOPMBatteryPowerKey: return .battery
        case kIOPMUPSPowerKey: return .ups
        default: return nil
        }
    }
}
