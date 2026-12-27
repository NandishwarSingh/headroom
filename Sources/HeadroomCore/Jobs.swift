import Foundation

/// A piece of work: a command someone started, with everything it spawned.
public struct Job {
    public var root: Proc
    public var members: [Proc]
    public var footprint: UInt64 { members.reduce(0) { $0 + $1.footprint } }

    /// The member using the most memory names the job better than the `zsh -c` around it.
    public var name: String { members.max { $0.footprint < $1.footprint }?.name ?? root.name }
    public var summary: String {
        members.count == 1 ? "\(name) (\(gigabytes(footprint)))" : "\(name) (\(members.count) processes, \(gigabytes(footprint)))"
    }

    /// Apps, services and Claude sessions are left out: a job is something that
    /// can be paused without breaking the desktop.
    public static func all(in procs: [Proc], launchd: Set<pid_t>) -> [Job] {
        let me = getuid(), byPid = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func root(of proc: Proc) -> Proc? {
            guard proc.uid == me, !proc.isClaude, !proc.isInteractiveShell, proc.pid != getpid() else { return nil }
            var current = proc
            for _ in 0..<100 {
                if launchd.contains(current.pid) || current.isApp { return nil }
                guard current.ppid > 1, let parent = byPid[current.ppid], parent.uid == me else { return current }
                if parent.isClaude || parent.isInteractiveShell { return current }
                current = parent
            }
            return nil
        }
        var groups: [pid_t: Job] = [:]
        for proc in procs {
            guard let root = root(of: proc) else { continue }
            groups[root.pid, default: Job(root: root, members: [])].members.append(proc)
        }
        return groups.values.sorted { $0.footprint > $1.footprint }
    }

    /// Stops the job in place with nothing lost. Workers can be spawned while
    /// this runs, so it looks again until there are none left.
    @discardableResult
    public func pause() -> [Proc] {
        Processes.signal(root, SIGSTOP)
        var paused = [root]
        for _ in 0..<10 {
            let new = Processes.descendants(of: root.pid, in: Processes.all()).filter { proc in !paused.contains { $0.pid == proc.pid } }
            if new.isEmpty { break }
            for proc in new { Processes.signal(proc, SIGSTOP) }
            paused += new
        }
        return paused
    }
}

/// Decides when to speak up and when to pause something.
public struct Guardian {
    public enum Action {
        case nothing
        case warn(cause: String)
        case pause(Job)
    }

    /// A paused job has to be worth pausing: a quarter of the RAM or more.
    public var pauseShare = 0.25
    public var quietFor: TimeInterval = 1800
    private var streak = 0
    private var lastWarning: Date?
    public init() {}

    /// Two readings in a row are needed, so a short spike does nothing.
    public mutating func decide(_ memory: Memory, now: Date = Date(), biggestApp: @autoclosure () -> String?, jobs: @autoclosure () -> [Job]) -> Action {
        guard memory.pressure > .normal else { streak = 0; return .nothing }
        streak += 1
        guard streak >= 2 else { return .nothing }
        let jobs = jobs()
        if memory.pressure == .critical, let worst = jobs.first, Double(worst.footprint) >= Double(memory.total) * pauseShare {
            streak = 0
            return .pause(worst)
        }
        if let last = lastWarning, now.timeIntervalSince(last) < quietFor { return .nothing }
        lastWarning = now
        return .warn(cause: [jobs.first?.summary, biggestApp()].compactMap { $0 }.joined(separator: " and "))
    }

    /// Memory by app, with an app's helpers counted together.
    public static func apps(in procs: [Proc]) -> [(name: String, bytes: UInt64)] {
        var sizes: [String: UInt64] = [:]
        for proc in procs where proc.isApp {
            if let app = proc.path.split(separator: "/").first(where: { $0.hasSuffix(".app") }) {
                sizes[String(app.dropLast(4)), default: 0] += proc.footprint
            }
        }
        return sizes.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 }
    }
}
