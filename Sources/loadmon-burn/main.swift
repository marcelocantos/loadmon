// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

// Synthetic load for loadmon's tests. Not installed.

import Darwin
import Foundation

let usage = """
    loadmon-burn: synthetic load for loadmon tests
    usage: loadmon-burn [--cpu N] [--cpu-seconds S] [--mem MiB] [--write MiB] [--seconds S]
                        [--children N] [--child-seconds S] [--setsid] [--zombie S]
      --cpu N            busy threads for --seconds
      --cpu-seconds S    CPU time to burn per thread, overriding its wall-clock duration
      --mem MiB          allocate and touch this much memory, held for --seconds
      --write MiB        write this much to a temporary file with fsync, then delete it
      --seconds S        how long to hold load (default 1)
      --children N       run N children one after another, each burning --child-seconds
      --child-seconds S  CPU per child (default 0.2)
      --setsid           start a new session first, away from any terminal
      --zombie S         start one child that exits at once and is not reaped for S seconds
      --hold S           stay alive, idle, for S seconds after the load (default 0)
      --delay S          stay idle for S seconds before the load, so a monitor sees the process first
    Prints "ready <pid>" once load has started.
    """

var args = Array(CommandLine.arguments.dropFirst())
if args.contains("--version") { print("0"); exit(0) }
if args.contains("--help") || args.contains("--help-agent") { print(usage); exit(0) }

func value(_ name: String) -> Double? {
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return Double(args[index + 1])
}

let cpuThreads = Int(value("--cpu") ?? 0)
let cpuSeconds = value("--cpu-seconds")
let memMiB = Int(value("--mem") ?? 0)
let writeMiB = Int(value("--write") ?? 0)
let seconds = value("--seconds") ?? 1
let children = Int(value("--children") ?? 0)
let childSeconds = value("--child-seconds") ?? 0.2
let zombieSeconds = value("--zombie")
let hold = value("--hold") ?? 0
let delay = value("--delay") ?? 0

if args.contains("--setsid") { _ = setsid() }

func clockSeconds(_ clock: clockid_t) -> Double {
    Double(clock_gettime_nsec_np(clock)) / 1_000_000_000
}

func burn(until deadline: Double, clock: clockid_t) {
    var x: UInt64 = 1
    while clockSeconds(clock) < deadline {
        for i in 0..<50_000 { x = x &* 6364136223846793005 &+ UInt64(i) }
    }
    if x == 42 { print("") }
}

/// Spawns a program and returns its pid.
func spawn(_ path: String, _ arguments: [String]) -> pid_t {
    var pid: pid_t = 0
    let argv = ([path] + arguments).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    guard posix_spawn(&pid, path, nil, nil, argv, environ) == 0 else {
        fputs("loadmon-burn: spawn \(path) failed\n", stderr)
        exit(1)
    }
    return pid
}

/// Burns CPU in a child process that exits on its own; the parent reaps it.
func runChild(seconds: Double) {
    let pid = spawn(CommandLine.arguments[0], ["--child-burn", String(seconds)])
    var status: Int32 = 0
    waitpid(pid, &status, 0)
}

if let childBurn = value("--child-burn") {
    let clock = CLOCK_THREAD_CPUTIME_ID
    burn(until: clockSeconds(clock) + childBurn, clock: clock)
    exit(0)
}

setvbuf(stdout, nil, _IOLBF, 0)

var zombie: pid_t = 0
if let zombieSeconds {
    zombie = spawn("/usr/bin/true", [])
    print("ready \(getpid()) zombie \(zombie)")
    Thread.sleep(forTimeInterval: zombieSeconds)
    var status: Int32 = 0
    waitpid(zombie, &status, 0)
    exit(0)
}

if delay > 0 { Thread.sleep(forTimeInterval: delay) }

var held: UnsafeMutableRawPointer?
if memMiB > 0 {
    let bytes = memMiB << 20
    held = malloc(bytes)
    if let held { memset(held, 1, bytes) }
}

if writeMiB > 0 {
    let path = NSTemporaryDirectory() + "loadmon-burn-\(getpid()).bin"
    let fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
    guard fd >= 0 else { fputs("loadmon-burn: open \(path) failed\n", stderr); exit(1) }
    let chunk = [UInt8](repeating: 7, count: 1 << 20)
    for _ in 0..<writeMiB {
        _ = chunk.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
    fsync(fd)
    close(fd)
    unlink(path)
}

print("ready \(getpid())")
let deadline = clockSeconds(CLOCK_MONOTONIC) + seconds
let workers = DispatchGroup()
for _ in 0..<cpuThreads {
    workers.enter()
    let thread = Thread {
        defer { workers.leave() }
        if let cpuSeconds {
            let clock = CLOCK_THREAD_CPUTIME_ID
            burn(until: clockSeconds(clock) + cpuSeconds, clock: clock)
        } else {
            burn(until: deadline, clock: CLOCK_MONOTONIC)
        }
    }
    thread.start()
}
for _ in 0..<children {
    runChild(seconds: childSeconds)
}
while clockSeconds(CLOCK_MONOTONIC) < deadline {
    Thread.sleep(forTimeInterval: 0.05)
}
workers.wait()
// Its own account of the CPU it used, for comparison with what the probe reads.
var me = rusage()
var kids = rusage()
getrusage(RUSAGE_SELF, &me)
getrusage(RUSAGE_CHILDREN, &kids)
func nanoseconds(_ time: timeval) -> Int64 { Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_usec) * 1000 }
print("done cpu_ns=\(nanoseconds(me.ru_utime) + nanoseconds(me.ru_stime)) child_ns=\(nanoseconds(kids.ru_utime) + nanoseconds(kids.ru_stime))")
if hold > 0 { Thread.sleep(forTimeInterval: hold) }
if let held { free(held) }
