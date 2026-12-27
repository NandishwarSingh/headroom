import Foundation
import HeadroomCore

/// What Headroom remembers between runs.
struct Memo: Codable {
    var leak: [Leak.Sample] = []
    /// Set once a restart has brought everything back. Until then only the
    /// user can start one, so the first is never at night with nobody there.
    var restartWorks = false
    var paused: [PausedJob] = []
    /// Jobs the user chose to continue. They aren't paused a second time.
    var continued: [PausedJob]?

    struct PausedJob: Codable {
        var name: String
        var pids: [pid_t]
        var started: [Double]
        /// The same processes, leaving out any that ended or whose number was reused.
        var alive: [Proc] {
            zip(pids, started).compactMap { pid, start in
                Processes.one(pid).flatMap { abs($0.started.timeIntervalSince1970 - start) < 0.01 ? $0 : nil }
            }
        }
    }

    static func load() -> Memo { Store.load(Memo.self, from: "memo.json") ?? Memo() }
    func save() { Store.save(self, as: "memo.json") }
}

/// The part that runs all the time.
final class Watcher {
    private var guardian = Guardian()
    private let cleaner = Cleaner()
    private var lastRun: [String: Date] = [:]
    private var modelWork: [pid_t: (cpu: Double, since: Date)] = [:]
    private var earlier: (procs: [Proc], at: Date)?
    private var restartAnnounced: Date?
    private var postponedUntil: Date?
    private var wifiFailures = 0
    private let queue = DispatchQueue(label: "headroom.watch")

    func start() {
        queue.async { [self] in
            log("watching")
            afterLogin()
            while true {
                autoreleasepool { tick() }
                Thread.sleep(forTimeInterval: 10)
            }
        }
    }

    private func every(_ seconds: TimeInterval, _ name: String, _ work: () -> Void) {
        if let last = lastRun[name], Date().timeIntervalSince(last) < seconds { return }
        lastRun[name] = Date()
        work()
    }

    private func tick() {
        checkRequests()
        checkMemory()
        every(3600, "leak") { sampleLeak() }
        every(600, "models") { watchModels() }
        every(3600, "clean") { clean() }
        every(600, "snapshot") { Store.save(Snapshot.take(complete: false), as: "latest.json") }
        every(120, "wifi") { signInToWiFi() }
        every(60, "restart") { considerRestart() }
    }

    // MARK: Memory

    private func checkMemory() {
        let memory = Memory.now()
        let action = guardian.decide(
            memory, biggestApp: Guardian.apps(in: Processes.all()).first.map { "\($0.name) (\(gigabytes($0.bytes)))" },
            jobs: jobs())
        if case .nothing = action {} else { log(memory.detail) }
        switch action {
        case .nothing: break
        case .warn(let cause): Notifier.tell("Memory is getting tight", "Using the most: \(cause).")
        case .pause(let job):
            let paused = job.pause()
            var memo = Memo.load()
            memo.paused.append(.init(name: job.name, pids: paused.map(\.pid), started: paused.map(\.started.timeIntervalSince1970)))
            memo.save()
            Notifier.ask("Paused \(job.name)", "\(job.summary) was about to use up the memory. Nothing in it is lost.", .paused, then: answered)
        }
    }

    private func jobs() -> [Job] {
        let spared = Set((Memo.load().continued ?? []).flatMap(\.alive).map(\.pid))
        return Job.all(in: Processes.all(), launchd: Processes.launchdJobs()).filter { !spared.contains($0.root.pid) }
    }

    private func sampleLeak() {
        guard let bytes = Leak.measure() else { return }
        var memo = Memo.load()
        memo.leak = memo.leak.suffix(24 * 60) + [.init(at: Date(), bytes: bytes)]
        memo.save()
    }

    private func watchModels() {
        for proc in Processes.all() where Cleaner.modelServers.contains(proc.name) {
            if let last = modelWork[proc.pid], proc.cpuSeconds - last.cpu < 0.5 { continue }
            modelWork[proc.pid] = (proc.cpuSeconds, Date())
        }
    }

    private func clean() {
        let all = Processes.all()
        let stale = cleaner.stale(all, launchd: Processes.launchdJobs(), idleSince: modelWork.mapValues(\.since))
        guard !stale.isEmpty else { return }
        for (reason, items) in Dictionary(grouping: stale, by: \.reason) {
            for item in items.prefix(5) { log("stopping \(item.proc.pid), \(reason): \(item.proc.command.prefix(160))") }
            if items.count > 5 { log("and \(items.count - 5) more like it") }
        }
        Processes.stop(stale.map(\.proc), in: all)
    }

    // MARK: Wi-Fi

    /// Tries a wrong password twice and then waits for a new one, so the
    /// account doesn't get locked.
    @discardableResult
    private func signInToWiFi() -> Portal.State {
        let portal = Portal(trustedHosts: Set(settings().wifiHosts)), state = portal.state()
        guard state == .needsLogin else { if state == .online { wifiFailures = 0 }; return state }
        guard wifiFailures < 2, let login = WiFiLogin.load() else { return state }
        do {
            try portal.signIn(user: login.user, password: login.password)
            log("signed in to the Wi-Fi")
            return .online
        } catch Portal.Failure.refused {
            wifiFailures += 1
            Notifier.tell("The Wi-Fi login didn't work", "Sign in by hand, and run `headroom wifi` if the password changed.")
        } catch { log("Wi-Fi login page not usable: \(error)") }
        return state
    }

    // MARK: Restarting

    private func settings() -> Config {
        do { return try Config.load() } catch { log("ignoring \(Config.path): \(error)"); return Config() }
    }

    private func considerRestart() {
        let all = Processes.all(), now = Date()
        defer { earlier = (all, now) }
        let schedule = Schedule(config: settings()), memo = Memo.load()
        guard memo.restartWorks, postponedUntil.map({ $0 < now }) ?? true,
              schedule.isDue(at: now, boot: Memory.bootTime(), leaked: memo.leak.last?.bytes ?? 0), let earlier else { restartAnnounced = nil; return }
        let working = Blockers.working(from: earlier.procs, to: all, seconds: now.timeIntervalSince(earlier.at), launchd: Processes.launchdJobs())
        var blockers = Blockers.find(Blockers.gather(snapshot: Snapshot.take(complete: false), working: working))
        if schedule.windowProgress(at: now) ?? 0 >= 0.75 { blockers.removeAll(where: \.soft) }
        if memo.paused.contains(where: { !$0.alive.isEmpty }) { blockers.append(Blocker("a paused job is waiting for you")) }
        if let first = blockers.first {
            log("restart waits: \(first.reason)")
            restartAnnounced = nil
        } else if let restartAnnounced {
            if now.timeIntervalSince(restartAnnounced) >= 300 { restart() }
        } else {
            restartAnnounced = now
            Notifier.ask("Restarting in 5 minutes", "To free memory. Everything comes back by itself.", .restarting, then: answered)
        }
    }

    private func restart() {
        var snapshot = Snapshot.take(complete: true)
        snapshot.planned = true
        Store.save(snapshot, as: "restart.json")
        log("restarting with \(snapshot.sessions.count) Claude sessions, \(snapshot.apps.count) apps, \(snapshot.servers.count) servers")
        let all = Processes.all(), sessions = ClaudeSession.live(in: all)
        Processes.stop(all.filter { sessions[$0.pid] != nil }, in: [], patience: 15)
        // Ended here rather than by macOS, which would reopen it with empty shells.
        Processes.stop(all.filter { $0.path.hasSuffix("/Ghostty.app/Contents/MacOS/ghostty") }, in: [])
        let asked = Desktop.restart()
        if asked { Thread.sleep(forTimeInterval: 180) }
        // Still here, so an app refused to quit or permission is missing.
        Notifier.tell("The restart didn't happen", asked ? "An app didn't want to quit. Your terminals are open again." : "Headroom isn't allowed to restart the Mac yet. Run `headroom setup`.")
        snapshot.restored = true
        Store.save(snapshot, as: "restart.json")
        restore(snapshot)
    }

    private func afterLogin() {
        let boot = Memory.bootTime()
        if var snapshot = Store.load(Snapshot.self, from: "restart.json"), snapshot.planned, !snapshot.restored, snapshot.takenAt < boot {
            snapshot.restored = true
            Store.save(snapshot, as: "restart.json")
            Store.remove("latest.json")
            let missing = restore(snapshot)
            if missing.isEmpty {
                var memo = Memo.load()
                memo.restartWorks = true
                memo.save()
            }
        } else if let snapshot = Store.load(Snapshot.self, from: "latest.json"), snapshot.takenAt < boot, !snapshot.sessions.isEmpty {
            Store.save(snapshot, as: "crash.json")
            Store.remove("latest.json")
            Notifier.ask("The Mac was restarted", "\(snapshot.sessions.count) Claude sessions were open before.", .restarted, then: answered)
        }
    }

    /// Puts everything back and returns the names of sessions that didn't come up.
    @discardableResult
    private func restore(_ saved: Snapshot) -> [String] {
        var snapshot = saved
        while !Processes.all().contains(where: { $0.path.hasSuffix("/Dock.app/Contents/MacOS/Dock") }) { Thread.sleep(forTimeInterval: 2) }
        Thread.sleep(forTimeInterval: 20)
        Desktop.openApps(snapshot.apps)
        for server in snapshot.servers { Desktop.start(server) }

        if !waitForInternet() {
            // Sessions would only fail to reach Claude, so they reopen quietly.
            snapshot = snapshot.withoutPrompts()
            Notifier.tell("No internet after the restart", "Your Claude sessions are open but haven't continued.")
        }
        Store.save(snapshot, as: "restore.json")
        let me = "\"$HOME/.local/bin/headroom\""
        let opened = Desktop.openTerminals(snapshot.terminals) { $0.claude == nil && $0.command == nil ? nil : "\(me) open \($0.id)" }
        if opened.count < snapshot.terminals.count { log("Ghostty opened \(opened.count) of \(snapshot.terminals.count) terminals") }
        for session in snapshot.backgroundSessions { resumeInBackground(session, restartedAt: snapshot.takenAt) }

        let missing = waitForSessions(snapshot.terminals, opened: opened)
        let running = Processes.all()
        let stopped = snapshot.servers.filter { server in !running.contains { $0.args.dropFirst() == server.command.dropFirst() } }
        for server in stopped { log("didn't stay up: \(server.command.joined(separator: " ").prefix(160)), see \(Store.folder)/servers") }
        if missing.isEmpty {
            let servers = stopped.isEmpty ? "\(snapshot.servers.count) servers" : "\(snapshot.servers.count - stopped.count) of \(snapshot.servers.count) servers"
            Notifier.tell(stopped.isEmpty ? "Everything is back" : "Almost everything is back", "\(snapshot.sessions.count) Claude sessions, \(snapshot.apps.count) apps and \(servers).")
        } else {
            Notifier.tell("Some sessions didn't reopen", missing.map(\.name).joined(separator: ", ") + ". Run `headroom restore` to see their commands.")
        }
        return missing.map(\.name)
    }

    /// Claude Code asks whether to trust the home folder every time and never
    /// saves the answer. Its user said yes when they opened the session, so the
    /// same session gets the same answer. Other folders are remembered.
    private func waitForSessions(_ terminals: [Snapshot.Terminal], opened: [String: String]) -> [ClaudeSession] {
        var waiting = terminals.filter { $0.claude != nil }, answered: Set<String> = []
        for _ in 0..<30 where !waiting.isEmpty {
            Thread.sleep(forTimeInterval: 3)
            let all = Processes.all(), live = Set(ClaudeSession.live(in: all).values.map(\.id))
            waiting.removeAll { live.contains($0.claude!.id) }
            for terminal in waiting where terminal.claude!.folder == NSHomeDirectory() && !answered.contains(terminal.id) {
                let started = all.first { $0.isClaude && $0.args.contains(terminal.claude!.id) }?.started
                guard let started, Date().timeIntervalSince(started) > 8, let id = opened[terminal.id] else { continue }
                answered.insert(terminal.id)
                log("\(Desktop.chooseSecondAnswer(in: id) ? "trusted" : "could not trust") the home folder again for \(terminal.claude!.name)")
            }
        }
        return waiting.compactMap(\.claude)
    }

    private func waitForInternet() -> Bool {
        let start = Date()
        var cycled = false, asked = false
        while Date().timeIntervalSince(start) < 1800 {
            let state = signInToWiFi()
            if state == .online { return true }
            if state == .needsLogin, !asked, wifiFailures == 0 {
                asked = true
                Notifier.tell("Sign in to the Wi-Fi", "Your Claude sessions continue once there's internet.")
            }
            if state == .offline, !cycled, Date().timeIntervalSince(start) > 60 {
                cycled = true
                log("no network after a minute, turning Wi-Fi off and on")
                Shell.run("/usr/sbin/networksetup", ["-setairportpower", "en0", "off"])
                Thread.sleep(forTimeInterval: 3)
                Shell.run("/usr/sbin/networksetup", ["-setairportpower", "en0", "on"])
            }
            Thread.sleep(forTimeInterval: 5)
        }
        return false
    }

    private func resumeInBackground(_ session: ClaudeSession, restartedAt: Date) {
        guard let claude = Tools.claude else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: claude)
        process.arguments = ["--bg"] + session.arguments(prompt: session.wakeUp(restartedAt: restartedAt))
        process.currentDirectoryURL = URL(fileURLWithPath: session.folder)
        try? process.run()
        process.waitUntilExit()
        log("background session \(session.name): exit \(process.terminationStatus)")
    }

    // MARK: Requests

    private func answered(_ answer: String) {
        // Continuing or stopping can't wait for whatever the queue is doing.
        switch answer {
        case "resume": PausedJobs.resume()
        case "stop": PausedJobs.stop()
        default: queue.async { [self] in later(answer) }
        }
    }

    private func later(_ answer: String) {
        switch answer {
        case "restore": if let snapshot = Store.load(Snapshot.self, from: "crash.json") { restore(snapshot) }
        case "postpone": postponedUntil = Date().addingTimeInterval(12 * 3600); restartAnnounced = nil
        default: break
        }
    }

    /// The command line leaves requests here, because the permissions to
    /// restart and to open windows belong to this process.
    private func checkRequests() {
        guard let request = Store.load(String.self, from: "request.json") else { return }
        Store.remove("request.json")
        switch request {
        case "restart": restart()
        case "restore": if let snapshot = Snapshot.lastBeforeRestart() { restore(snapshot) }
        case "setup":
            for (app, allowed) in Desktop.askForPermission() { log("\(app): \(allowed ? "allowed" : "not allowed")") }
        default: log("unknown request \(request)")
        }
    }
}

enum PausedJobs {
    static func resume() {
        var memo = Memo.load()
        memo.continued = (memo.continued ?? []).filter { !$0.alive.isEmpty } + memo.paused
        memo.save()
        finish { for proc in $0 { Processes.signal(proc, SIGCONT) } }
    }
    static func stop() { finish { Processes.stop($0, in: []) } }
    private static func finish(_ act: ([Proc]) -> Void) {
        var memo = Memo.load()
        for job in memo.paused { act(job.alive.reversed()) }
        memo.paused = []
        memo.save()
    }
}
