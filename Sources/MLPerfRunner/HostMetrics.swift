import Darwin
import Foundation
import IOKit
import IOKit.ps

struct HostMetrics: Sendable {
    let cpuBusyPercent: Double?
    let memory: Memory?
    let gpuBusyPercent: Double?
    let power: Power?

    struct Memory: Sendable {
        let availableBytes: UInt64
        let totalBytes: UInt64

        var usedFraction: Double? {
            guard totalBytes > 0, availableBytes <= totalBytes else { return nil }
            return Double(totalBytes - availableBytes) / Double(totalBytes)
        }
    }

    struct Power: Sendable {
        let source: Source?
        let battery: Battery?

        enum Source: Sendable {
            case ac, battery, ups
        }

        struct Battery: Sendable {
            let chargeFraction: Double?

            init?(description: [String: Any]) {
                guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                      description[kIOPSIsPresentKey] as? Bool == true else { return nil }
                if let current = Self.capacity(description[kIOPSCurrentCapacityKey]),
                   let maximum = Self.capacity(description[kIOPSMaxCapacityKey]),
                   maximum > 0, (0...maximum).contains(current) {
                    chargeFraction = Double(current) / Double(maximum)
                } else {
                    chargeFraction = nil
                }
            }

            private static func capacity(_ value: Any?) -> Int? {
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID() else { return nil }
                return number as? Int
            }
        }
    }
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

    func sample() throws(CancellationError) -> HostMetrics {
        guard !Task.isCancelled else { throw CancellationError() }
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        let currentCPU = cpuTicks(host: host)
        let busy = previousCPU.flatMap { previous in currentCPU?.busyPercent(since: previous) }
        previousCPU = currentCPU
        return HostMetrics(cpuBusyPercent: busy, memory: memory(host: host), gpuBusyPercent: gpuUtilization(), power: powerStatus())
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

    private func gpuUtilization() -> Double? {
        guard let matching = IOServiceMatching("IOAccelerator") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var busiest: Double?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
                let percent = Self.gpuUtilization(in: stats) else { continue }
            busiest = max(percent, busiest ?? percent)
        }
        return busiest
    }

    static func gpuUtilization(in statistics: [String: Any]) -> Double? {
        // Driver-reported device utilization; engine-specific counters are not a substitute.
        guard let number = statistics["Device Utilization %"] as? NSNumber,
              CFGetTypeID(number) == CFNumberGetTypeID(),
              (0...100).contains(number.doubleValue) else { return nil }
        return number.doubleValue
    }

    private func powerStatus() -> HostMetrics.Power? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return nil }
        let source: HostMetrics.Power.Source? = switch IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
        case kIOPMACPowerKey: .ac
        case kIOPMBatteryPowerKey: .battery
        case kIOPMUPSPowerKey: .ups
        default: nil
        }
        let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
        let battery = sources.lazy.compactMap { handle -> HostMetrics.Power.Battery? in
            guard let description = IOPSGetPowerSourceDescription(info, handle)?.takeUnretainedValue() as? [String: Any]
            else { return nil }
            return HostMetrics.Power.Battery(description: description)
        }.first
        return HostMetrics.Power(source: source, battery: battery)
    }
}
