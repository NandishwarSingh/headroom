import Foundation
import Testing
@testable import HeadroomCore

private let gb: UInt64 = 1_000_000_000
private func memory(_ kernel: Memory.Pressure = .normal, compressor: UInt64 = gb) -> Memory {
    Memory(total: 17 * gb, wired: 2 * gb, compressor: compressor, swapUsed: 0, kernelPressure: kernel)
}

@Suite struct JobTests {
    let desktop: [Proc] = [
        Proc(pid: 10, path: "/Applications/Ghostty.app/Contents/MacOS/ghostty", args: ["ghostty"]),
        Proc(pid: 11, ppid: 10, uid: 0, path: "login"),
        Proc(pid: 12, ppid: 11, args: ["-/bin/zsh"], tty: "ttys001"),
        Proc(pid: 13, ppid: 12, args: ["claude", "--resume"], footprint: gb),
        Proc(pid: 14, ppid: 13, args: ["/bin/zsh", "-c", "source x"], footprint: 1),
        Proc(pid: 15, ppid: 14, args: ["python", "train.py"], footprint: gb),
        Proc(pid: 16, ppid: 15, args: ["python", "worker"], footprint: 5 * gb),
        Proc(pid: 20, ppid: 12, args: ["ffmpeg", "-i"], footprint: 2 * gb),
        Proc(pid: 30, args: ["/bin/sh", "/x/openbro/bin/start"]),
        Proc(pid: 31, ppid: 30, args: ["bun", "server.ts"], footprint: 9 * gb),
        Proc(pid: 40, args: ["python", "orphan.py"], footprint: 3),
        Proc(pid: 50, path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", args: ["Google Chrome"], footprint: 8 * gb),
    ]

    @Test func groupsWorkAndLeavesAppsServicesAndClaude() {
        let jobs = Job.all(in: desktop, launchd: [10, 30, 50])
        #expect(jobs.map(\.root.pid) == [14, 20, 40])
        #expect(jobs[0].members.count == 3)
        #expect(jobs[0].name == "python")
        #expect(jobs[0].footprint == 6 * gb + 1)
    }

    @Test func countsAScriptsBrowserWithTheScript() {
        let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", helper = "/Applications/Google Chrome.app/Contents/Frameworks/Helper"
        let procs = Processes.markAutomated(desktop + [
            Proc(pid: 51, ppid: 50, path: helper, args: [helper, "--type=renderer"], footprint: gb),
            Proc(pid: 60, ppid: 14, args: ["node", "render.mjs"], footprint: 1),
            Proc(pid: 61, ppid: 60, path: chrome, args: [chrome, "--headless=new", "--user-data-dir=/tmp/p"], footprint: 2 * gb),
            Proc(pid: 62, ppid: 61, path: helper, args: [helper, "--type=renderer"], footprint: 3 * gb),
        ])
        #expect(Guardian.apps(in: procs).first?.bytes == 9 * gb, "only the user's own Chrome")
        #expect(Job.all(in: procs, launchd: [10, 30, 50]).first?.footprint == 11 * gb + 2)
    }

    @Test func pausesOnlyARealRunaway() {
        let jobs = Job.all(in: desktop, launchd: [10, 30, 50])
        var guardian = Guardian()
        func decide(_ memory: Memory, _ jobs: [Job], at time: Double = 0) -> String {
            switch guardian.decide(memory, now: Date(timeIntervalSince1970: time), biggestApp: "Chrome", jobs: jobs) {
            case .nothing: "nothing"
            case .warn(let cause): "warn \(cause)"
            case .pause(let job): "pause \(job.name)"
            }
        }
        #expect(decide(memory(), jobs) == "nothing")
        #expect(decide(memory(.critical), jobs) == "nothing", "one reading is not enough")
        #expect(decide(memory(.critical), jobs) == "pause python")
        #expect(decide(memory(.critical), [jobs[1]]) == "nothing")
        #expect(decide(memory(.critical), [jobs[1]]) == "warn ffmpeg (2.0 GB) and Chrome", "too small to be the cause")
        #expect(decide(memory(.critical), [jobs[1]], at: 60) == "nothing", "already said so")
        #expect(decide(memory(.critical), [jobs[1]], at: 1801) != "nothing")
        #expect(decide(memory(), jobs) == "nothing")
        #expect(decide(memory(.warning), jobs, at: 9000) == "nothing", "calm in between starts the count again")
        #expect(decide(memory(.warning), jobs, at: 9010).hasPrefix("warn python"))
    }

    @Test func noticesAFullCompressorBeforeTheKernelDoes() {
        #expect(memory(compressor: 4 * gb).pressure == .normal)
        #expect(memory(compressor: 7 * gb).pressure == .warning)
        #expect(memory(compressor: 11_710_000_000).pressure == .critical, "21 Dec 2026")
    }

    @Test func pausesAndResumesARealProcessTree() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "for i in 1 2 3; do (while :; do :; done) & done; wait"]
        try process.run()
        defer { Processes.stop([Processes.one(process.processIdentifier)].compactMap { $0 }, in: Processes.all(), patience: 1) }
        usleep(300_000)
        func cpu() -> Double { Processes.descendants(of: process.processIdentifier, in: Processes.all()).reduce(0) { $0 + $1.cpuSeconds } }
        let root = try #require(Processes.one(process.processIdentifier))
        let paused = Job(root: root, members: [root]).pause()
        #expect(paused.count == 4)
        let before = cpu()
        usleep(300_000)
        #expect(cpu() == before)
        for proc in paused { Processes.signal(proc, SIGCONT) }
        usleep(300_000)
        #expect(cpu() > before)
    }

    @Test func neverSignalsAReusedPid() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["20"]
        try process.run()
        defer { process.terminate() }
        var other = try #require(Processes.one(process.processIdentifier))
        other.started.addTimeInterval(-60)
        #expect(!Processes.signal(other, SIGKILL))
        #expect(process.isRunning)
    }
}

@Suite struct LeakTests {
    let boot = Date(timeIntervalSince1970: 0)
    func sample(_ day: Double, _ gigabytes: Double) -> Leak.Sample { .init(at: boot.addingTimeInterval(day * 86_400), bytes: UInt64(gigabytes * 1e9)) }

    @Test func readsTheZone() {
        #expect(Leak.parse("data.kalloc.1024            1024          0K          0K          0           0     1953262     0K      0") == 1953262 * 1024)
        #expect(Leak.parse("data.kalloc.10240  1 2 3 4 5 6 7\nnonsense") == nil)
        #expect((Leak.measure() ?? 0) > 0)
    }

    @Test func worksOutTheRate() throws {
        #expect(try abs(#require(Leak.perDay([sample(34, 0.74), sample(40, 1.94)], boot: boot)) - 0.2e9) < 1e6)
        #expect(try abs(#require(Leak.perDay([sample(10, 2)], boot: boot)) - 0.2e9) < 1e6, "average since the restart")
        #expect(Leak.perDay([sample(-3, 2)], boot: boot) == nil, "from before the restart")
        #expect(Leak.perDay([], boot: boot) == nil)
    }
}

@Suite struct ShellTests {
    @Test func doesNotWaitForWhatAProgramLeavesRunning() {
        let start = Date()
        Shell.launch("/bin/sh", ["-c", "sleep 4 & exit 0"])
        #expect(Date().timeIntervalSince(start) < 2)
    }

    @Test func readsOutputAndFailure() {
        #expect(Shell.run("/bin/echo", ["a b"]).output == "a b\n")
        #expect(Shell.run("/usr/bin/false", []).status == 1)
        #expect(Shell.run("/no/such/program", []).status == -1)
    }

    @Test func seesListeningServers() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-m", "http.server", "47997", "--bind", "127.0.0.1"]
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { process.terminate() }
        for _ in 0..<50 where !Processes.isListening(process.processIdentifier) { usleep(100_000) }
        #expect(Processes.isListening(process.processIdentifier))
        #expect(!Processes.isListening(getpid()))
        #expect(Processes.folder(of: process.processIdentifier) == FileManager.default.currentDirectoryPath)
    }
}
