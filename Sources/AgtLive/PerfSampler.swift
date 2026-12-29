import AgtCore
import Darwin
import Foundation
import GRDB

/// Performance view: one measurement per minute of each live session (memory and CPU, the session and its
/// subprocesses) and of the Mac (load, memory, swap). Kept 7 days (`perf_samples`, `perf_system`).
///
/// CPU is the share of one core over the last minute (100 % = one core busy the whole time, 250 % = two and a
/// half cores), derived from the process's cumulative CPU time. The subprocesses' time drops when one of them
/// exits: a drop counts as zero.
public final class PerfSampler {
    public static let interval: Int64 = 60_000
    public static let retention: Int64 = 7 * 86_400_000

    var lastAt: Int64 = 0
    var lastPrune: Int64 = 0
    var previous: [String: (own: Int64, kids: Int64, at: Int64)] = [:]

    public init() {}

    /// Called on every live process scan (every 5 s): writes only once per minute.
    func sample(_ live: [LiveSession], skip: Set<String>, db: DatabasePool, now: Int64 = nowMs()) {
        guard now - lastAt >= Self.interval else { return }
        lastAt = now
        var rows: [(LiveSession, Double?, Double?)] = []
        var next: [String: (own: Int64, kids: Int64, at: Int64)] = [:]
        for s in live where !skip.contains(s.entry.sessionId) {
            let k = "\(s.entry.pid):\(s.startSec)"
            next[k] = (s.cpuMs, s.childrenCpuMs, now)
            guard let p = previous[k], now > p.at else { rows.append((s, nil, nil)); continue }
            let wall = Double(now - p.at)
            rows.append((s, Double(max(0, s.cpuMs - p.own)) / wall * 100, Double(max(0, s.childrenCpuMs - p.kids)) / wall * 100))
        }
        previous = next
        let sys = SystemStats.read()
        _ = try? db.write { db in
            for (s, own, kids) in rows {
                try db.execute(sql: """
                    INSERT INTO perf_samples(at, session_id, profile_id, rss_bytes, children_rss_bytes, cpu_pct, children_cpu_pct, children)
                    VALUES(?,?,?,?,?,?,?,?)
                    """, arguments: [now, s.entry.sessionId, s.profileID, s.memory, s.childrenMemory, own, kids, s.children.count])
            }
            try db.execute(sql: """
                INSERT INTO perf_system(at, load1, mem_used, mem_total, swap_used, cpu_count, free_pct, pressure_level) VALUES(?,?,?,?,?,?,?,?)
                """, arguments: [now, sys.load1, sys.memUsed, sys.memTotal, sys.swapUsed, sys.cpuCount, sys.freePct, sys.pressureLevel])
            if now - lastPrune >= 3_600_000 {
                lastPrune = now
                try db.execute(sql: "DELETE FROM perf_samples WHERE at < ?", arguments: [now - Self.retention])
                try db.execute(sql: "DELETE FROM perf_system WHERE at < ?", arguments: [now - Self.retention])
            }
        }
    }
}

/// Load and memory of the Mac, as in Activity Monitor: used memory = active + wired + compressed.
/// Plus macOS memory pressure, which drives adaptive hibernation (gap 93).
public struct SystemStats: Sendable {
    public var load1: Double
    public var memUsed: Int64
    public var memTotal: Int64
    public var swapUsed: Int64
    public var cpuCount: Int
    /// Free memory according to macOS, in % (`kern.memorystatus_level`, the figure shown by `memory_pressure`).
    public var freePct: Int?
    /// macOS alert (`kern.memorystatus_vm_pressure_level`): 1 normal, 2 warning, 4 critical.
    public var pressureLevel: Int

    /// The two pressure signals alone, without the rest of the sample: read every minute by hibernation.
    public static func pressure() -> (freePct: Int?, level: Int) {
        var free: Int32 = 0, level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let okFree = sysctlbyname("kern.memorystatus_level", &free, &size, nil, 0) == 0
        size = MemoryLayout<Int32>.size
        let okLevel = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0
        return (okFree ? Int(free) : nil, okLevel ? Int(level) : 1)
    }

    public static func read() -> SystemStats {
        var loads = [Double](repeating: 0, count: 3)
        _ = getloadavg(&loads, 3)
        var total: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &total, &size, nil, 0)
        var used: Int64 = 0
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        if ok == KERN_SUCCESS {
            let page = Int64(vm_kernel_page_size)
            used = (Int64(vm.active_count) + Int64(vm.wire_count) + Int64(vm.compressor_page_count)) * page
        }
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)
        let p = pressure()
        return SystemStats(load1: loads[0], memUsed: used, memTotal: Int64(total), swapUsed: Int64(swap.xsu_used),
                           cpuCount: ProcessInfo.processInfo.activeProcessorCount, freePct: p.freePct, pressureLevel: p.level)
    }
}
