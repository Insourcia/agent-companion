import AgtCore
import Darwin
import Foundation

/// Process reading through sysctl and libproc: liveness, start time, tty, memory, CPU time.
public enum Processes {
    public struct Info: Sendable, Hashable {
        public var pid: pid_t
        public var ppid: pid_t
        public var startSec: Int
        public var tty: String?
        public var comm: String
    }

    /// All processes of the current user.
    public static func all() -> [Info] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(getuid())]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let count = size / MemoryLayout<kinfo_proc>.stride + 16
        var buf = [kinfo_proc](repeating: kinfo_proc(), count: count)
        size = count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &buf, &size, nil, 0) == 0 else { return [] }
        let n = size / MemoryLayout<kinfo_proc>.stride
        return buf.prefix(n).map(info)
    }

    /// `devname` walks `/dev` again on every call: with over a thousand processes, the live session scan
    /// spent several seconds in it and held up everything waiting on it (sleep, open, rooms). A
    /// terminal number always maps to the same name (`ttysNNN` comes from the minor): the answer can be cached.
    nonisolated(unsafe) static var ttyNames: [dev_t: String?] = [:]
    static let ttyLock = NSLock()

    static func ttyName(_ dev: dev_t) -> String? {
        ttyLock.lock(); defer { ttyLock.unlock() }
        if let known = ttyNames[dev] { return known }
        let name = devname(dev, S_IFCHR).map { "/dev/" + String(cString: $0) }
        ttyNames[dev] = name
        return name
    }

    public static func info(pid: pid_t) -> Info? {
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0, size > 0, kp.kp_proc.p_pid == pid else { return nil }
        return info(kp)
    }

    static func info(_ kp: kinfo_proc) -> Info {
        var p = kp
        let comm = withUnsafeBytes(of: &p.kp_proc.p_comm) { raw -> String in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let dev = kp.kp_eproc.e_tdev
        let tty = dev != UInt32(bitPattern: -1) ? ttyName(dev_t(dev)) : nil
        return Info(pid: kp.kp_proc.p_pid, ppid: kp.kp_eproc.e_ppid, startSec: Int(kp.kp_proc.p_starttime.tv_sec),
                    tty: tty, comm: comm)
    }

    /// Does the process still exist (signal 0)?
    public static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// Start time formatted like `TZ=UTC ps -o lstart` ("Fri Nov 20 11:08:04 2026"), the shape of the `procStart` field.
    public static func lstart(_ startSec: Int) -> String {
        var t = time_t(startSec)
        var tmv = tm()
        gmtime_r(&t, &tmv)   // `procStart` comes from `TZ=UTC ps -o lstart`
        // Hard-coded English names: strftime follows the process locale, and `ps` writes in English (C locale).
        let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        func two(_ n: Int32) -> String { n < 10 ? "0\(n)" : "\(n)" }
        let day = tmv.tm_mday < 10 ? " \(tmv.tm_mday)" : "\(tmv.tm_mday)"
        return "\(days[Int(tmv.tm_wday)]) \(months[Int(tmv.tm_mon)]) \(day) \(two(tmv.tm_hour)):\(two(tmv.tm_min)):\(two(tmv.tm_sec)) \(1900 + tmv.tm_year)"
    }

    /// Compares the registry's `procStart` with the actual start time (rules out reused PIDs).
    public static func matches(procStart: String?, startSec: Int) -> Bool {
        guard let ps = procStart?.trimmingCharacters(in: .whitespaces), !ps.isEmpty else { return true }
        let normalize = { (s: String) in s.split(separator: " ").joined(separator: " ") }
        if normalize(ps) == normalize(lstart(startSec)) { return true }
        // Possible numeric format (seconds or milliseconds).
        if let n = Double(ps) {
            let sec = n > 1e11 ? n / 1000 : n
            return abs(sec - Double(startSec)) < 2
        }
        return false
    }

    public struct Usage: Sendable {
        public var rss: Int64
        public var cpuMs: Int64
        /// Physical footprint (compressed and swapped pages included), like `top`: it is what stopping frees.
        public var footprint: Int64
    }

    static let timebase: mach_timebase_info_data_t = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return t
    }()

    public static func usage(_ pid: pid_t) -> Usage? {
        var ti = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, size) == size else { return nil }
        let ticks = ti.pti_total_user + ti.pti_total_system
        let ns = Double(ticks) * Double(timebase.numer) / Double(timebase.denom)
        var ru = rusage_info_v2()
        let fp: Int64 = withUnsafeMutablePointer(to: &ru) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { p in
                proc_pid_rusage(pid, RUSAGE_INFO_V2, p) == 0 ? Int64(ptr.pointee.ri_phys_footprint) : Int64(ti.pti_resident_size)
            }
        }
        return Usage(rss: Int64(ti.pti_resident_size), cpuMs: Int64(ns / 1e6), footprint: fp)
    }

    /// Arguments of a process (KERN_PROCARGS2), executable excluded.
    public static func arguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size && buf[i] != 0 { i += 1 }
        while i < size && buf[i] == 0 { i += 1 }
        var out: [String] = []
        while i < size && out.count < argc {
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            out.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return out
    }

    /// Sends a signal and waits for the process to disappear (polling every 0.2 s).
    @discardableResult
    public static func terminate(_ pid: pid_t, startSec: Int, signal sig: Int32, wait: TimeInterval) -> Bool {
        guard let i = info(pid: pid), i.startSec == startSec else { return true }
        kill(pid, sig)
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            guard let j = info(pid: pid), j.startSec == startSec else { return true }
            usleep(200_000)
        }
        return info(pid: pid).map { $0.startSec != startSec } ?? true
    }

    /// Descendants of a process (children, grandchildren…).
    public static func descendants(of pid: pid_t, in table: [Info]) -> [Info] {
        var children: [pid_t: [Info]] = [:]
        for p in table { children[p.ppid, default: []].append(p) }
        var out: [Info] = []
        var stack = children[pid] ?? []
        while let p = stack.popLast() {
            out.append(p)
            stack += children[p.pid] ?? []
        }
        return out
    }

    /// Environment variables of a process of the user (KERN_PROCARGS2).
    public static func environment(_ pid: pid_t) -> [String: String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [:] }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size && buf[i] != 0 { i += 1 }        // executable path
        while i < size && buf[i] == 0 { i += 1 }        // remplissage
        var seen = 0
        while i < size && seen < argc {                 // arguments
            while i < size && buf[i] != 0 { i += 1 }
            i += 1; seen += 1
        }
        var env: [String: String] = [:]
        while i < size {
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            if i == start { break }
            let s = String(decoding: buf[start..<i], as: UTF8.self)
            if let eq = s.firstIndex(of: "=") { env[String(s[..<eq])] = String(s[s.index(after: eq)...]) }
            i += 1
        }
        return env
    }
}
