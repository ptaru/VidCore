import Darwin
import Foundation

struct ProcessResources {
    let footprint: UInt64
    let peakFootprint: UInt64
    /// malloc bytes (sender buffers); footprint also counts AVPlayer's media buffers.
    let heap: Int
    let cpuSeconds: Double
    let wall: ContinuousClock.Instant

    var footprintMB: Double { Double(footprint) / 1_048_576 }
    var peakFootprintMB: Double { Double(peakFootprint) / 1_048_576 }
    var heapMB: Double { Double(heap) / 1_048_576 }

    static func now() -> ProcessResources {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        var heap = malloc_statistics_t()
        malloc_zone_statistics(nil, &heap)
        return ProcessResources(
            footprint: status == KERN_SUCCESS ? info.phys_footprint : 0,
            peakFootprint: status == KERN_SUCCESS ? UInt64(max(0, info.ledger_phys_footprint_peak)) : 0,
            heap: Int(heap.size_in_use),
            cpuSeconds: seconds(usage.ru_utime) + seconds(usage.ru_stime),
            wall: .now)
    }

    /// CPU time over wall time since `earlier`, as a percentage of one core.
    func cpuPercent(since earlier: ProcessResources) -> Double {
        let wallSeconds = (wall - earlier.wall) / .seconds(1)
        return wallSeconds > 0 ? (cpuSeconds - earlier.cpuSeconds) / wallSeconds * 100 : 0
    }
}
