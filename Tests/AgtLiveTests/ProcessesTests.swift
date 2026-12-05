import AgtLive
import Foundation
import Testing

/// The CPU of an exited child the test process waited for shows up in `reapedChildrenCpuMs`, in milliseconds:
/// the stall check counts the compilers of a build that already exited.
@Test func reapedChildrenCPUIsCountedInMilliseconds() throws {
    let before = try #require(Processes.usage(getpid())).reapedChildrenCpuMs
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    // Pure shell arithmetic: one busy process, no grandchildren.
    p.arguments = ["-c", "i=0; while [ $i -lt 400000 ]; do i=$((i+1)); done"]
    let start = Date()
    try p.run()
    p.waitUntilExit()
    let wall = Date().timeIntervalSince(start) * 1000
    // `Process` reaps the child on its own queue, just after the exit is reported.
    var after = before
    for _ in 0..<50 {
        after = try #require(Processes.usage(getpid())).reapedChildrenCpuMs
        if after > before { break }
        usleep(20_000)
    }
    // Other tests of the same process reap their own children meanwhile, and a loaded Mac stretches the wall time:
    // only bounds that hold either way. The loop costs well over 10 ms of CPU; in microseconds it would exceed a minute.
    let used = Double(after - before)
    #expect(used >= 10, "child CPU \(used) ms for \(wall) ms of wall time")
    #expect(used < 60_000, "child CPU \(used) ms for \(wall) ms of wall time: not milliseconds")
}
