import Foundation
import HeadroomCore

enum Commands {
    static func status() {
        let memory = Memory.now(), all = Processes.all(), memo = Memo.load(), boot = Memory.bootTime()
        let pressure = [Memory.Pressure.normal: "normal", .warning: "tight", .critical: "almost out"][memory.pressure]!
        print("Memory        \(pressure). \(gigabytes(memory.total)) in all, \(gigabytes(memory.compressor)) of it holding compressed data, \(gigabytes(memory.swapUsed)) on disk")
        if let leaked = Leak.measure() {
            let rate = Leak.perDay(memo.leak + [.init(at: Date(), bytes: leaked)], boot: boot).map { ", growing \(gigabytes(UInt64(max(0, $0)))) a day" } ?? ""
            print("Lost by macOS \(gigabytes(leaked)) since the last restart\(rate)")
        }
        let claude = all.filter(\.isClaude).reduce(0) { $0 + $1.footprint }
        var sizes = Guardian.apps(in: all).map { ($0.name, $0.bytes) }
        sizes += Job.all(in: all, launchd: Processes.launchdJobs()).map { ($0.members.count == 1 ? $0.name : "\($0.name) and \($0.members.count - 1) more", $0.footprint) }
        sizes.append(("Claude Code", claude))
        print("\nUsing the most")
        for (name, bytes) in sizes.sorted(by: { $0.1 > $1.1 }).prefix(8) { print("  \(gigabytes(bytes).padding(toLength: 9, withPad: " ", startingAt: 0)) \(name)") }
        let models = all.filter { Cleaner.modelServers.contains($0.name) }
        if !models.isEmpty { print("\nAI models loaded: " + models.map { "\($0.name) (\(gigabytes($0.footprint)))" }.joined(separator: ", ")) }
        for job in memo.paused where !job.alive.isEmpty { print("\nPaused: \(job.name), \(job.alive.count) processes. `headroom resume` or `headroom stop`") }

        let config = (try? Config.load()) ?? Config()
        if !memo.restartWorks {
            print("\nNo automatic restart yet: run `headroom restart --now` once while you're here")
        } else if let next = Schedule(config: config).next(after: Date(), boot: boot) {
            print("\nNext restart: \(next.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute())), if nothing is going on")
        }
    }

    static func clean(dryRun: Bool) {
        let all = Processes.all(), launchd = Processes.launchdJobs(), cleaner = Cleaner()
        let stale = cleaner.stale(all, launchd: launchd)
        for (reason, items) in Dictionary(grouping: stale, by: \.reason).sorted(by: { $0.value.count > $1.value.count }) {
            print("\(items.count) \(reason) (\(gigabytes(items.reduce(0) { $0 + $1.proc.footprint })))")
            for item in items.prefix(4) { print("  \(item.proc.pid) \(item.proc.command.prefix(130))") }
            if items.count > 4 { print("  and \(items.count - 4) more") }
        }
        if stale.isEmpty { print("Nothing to clean") }
        let pids = Set(stale.map(\.proc.pid))
        let left = cleaner.orphans(all, launchd: launchd).filter { !pids.contains($0.pid) && Date().timeIntervalSince($0.started) > 86_400 }
        if !left.isEmpty { print("\nLeft alone, though nothing owns them") }
        for proc in left { print("  \(proc.pid) up \(Int(Date().timeIntervalSince(proc.started) / 86_400))d \(proc.command.prefix(120))") }
        guard !dryRun, !stale.isEmpty else { return }
        Processes.stop(stale.map(\.proc), in: all)
        let still = stale.filter { Processes.one($0.proc.pid)?.started == $0.proc.started }.count
        print("\nStopped \(stale.count - still) of \(stale.count)")
    }

    static func restart(now: Bool) {
        let before = Processes.all()
        if !now { Thread.sleep(forTimeInterval: 5) }
        let snapshot = Snapshot.take(complete: true)
        describe(snapshot)
        if !Blockers.autoLogin() { print("\nAutomatic login is off. Without it the Mac waits at the login screen: run `headroom setup`") }
        let lost = snapshot.terminals.compactMap(\.other)
        if !lost.isEmpty { print("\nWon't come back: " + lost.joined(separator: ", ")) }
        if now {
            guard Blockers.autoLogin() else { exit(1) }
            print("\nRestart now? Unfinished renders, builds and downloads stop. [y/N] ", terminator: "")
            guard readLine()?.lowercased().hasPrefix("y") == true else { return }
            ask("restart")
            return print("Restarting. This terminal closes and comes back.")
        }
        let working = Blockers.working(from: before, to: Processes.all(), seconds: 5, launchd: Processes.launchdJobs())
        let blockers = Blockers.find(Blockers.gather(snapshot: snapshot, working: working))
        print(blockers.isEmpty ? "\nNothing is in the way of a restart" : "\nAn automatic restart would wait, because")
        for blocker in blockers { print("  \(blocker.reason)") }
    }

    static func restore(now: Bool) {
        guard let snapshot = Snapshot.lastBeforeRestart() ?? Store.load(Snapshot.self, from: "latest.json") else { fail("there is no snapshot yet") }
        print("Snapshot from \(snapshot.takenAt.formatted())")
        describe(snapshot)
        print("\nTo reopen one by hand:")
        for session in snapshot.sessions { print("  cd '\(session.folder)' && claude --resume \(session.id)   # \(session.name.prefix(60))") }
        if now { ask("restore") }
    }

    private static func describe(_ snapshot: Snapshot) {
        print("\(snapshot.sessions.count) Claude sessions")
        for session in snapshot.sessions {
            let next = session.wasBusy ? "carries on with its work" : session.background.isEmpty ? "waits for you" : "restarts its background commands"
            print("  \(session.name.prefix(70)): \(next)")
        }
        print("\(snapshot.apps.count) apps: \(snapshot.apps.map { $0.split(separator: ".").last.map(String.init) ?? $0 }.joined(separator: ", "))")
        for server in snapshot.servers { print("Server: \(server.command.joined(separator: " ").prefix(100))") }
    }

    /// Typed into each reopened terminal. Becomes the program that was there.
    static func open(_ id: String) -> Never {
        guard let snapshot = Store.load(Snapshot.self, from: "restore.json"), let terminal = snapshot.terminals.first(where: { $0.id == id }) else { fail("nothing saved for \(id)") }
        var command = terminal.command ?? []
        var folder = terminal.folder
        if let session = terminal.claude {
            if session.needsAgentNet, let agentNet = Tools.agentNet { Shell.launch(agentNet, ["up", "--no-boss"]) }
            command = [Tools.claude ?? "claude"] + session.arguments(prompt: session.wakeUp(restartedAt: snapshot.takenAt))
            folder = session.folder
        }
        guard let program = command.first else { fail("nothing to run for \(id)") }
        guard FileManager.default.changeCurrentDirectoryPath(folder) else { fail("\(folder) is gone") }
        var arguments = command.map { strdup($0) } + [nil]
        execvp(program, &arguments)
        fail("couldn't run \(program): \(String(cString: strerror(errno)))")
    }

    static func wifi() {
        print("Username on the Wi-Fi login page: ", terminator: "")
        guard let user = readLine()?.trimmingCharacters(in: .whitespaces), !user.isEmpty else { fail("no username given") }
        // `security` asks for the password on this terminal and keeps it in the keychain.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["add-generic-password", "-U", "-s", "headroom-wifi", "-a", user, "-w"]
        try? process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0, WiFiLogin.load()?.user == user else { fail("the login wasn't saved") }
        print("Saved in your keychain. It's only sent to \(((try? Config.load()) ?? Config()).wifiHosts.joined(separator: ", "))")
    }

    static func setup() {
        ask("setup")
        print("Click Allow in the windows that appear: Headroom needs Ghostty to reopen your terminals and System Events to restart.")
        print(Blockers.autoLogin() ? "Automatic login is on." : "Automatic login is off. In the settings that open, set \"Automatically log in as\" to yourself.")
        if !Blockers.autoLogin() { Shell.run("/usr/bin/open", ["x-apple.systempreferences:com.apple.Users-Groups-Settings.extension"]) }
        print(WiFiLogin.load() == nil ? "No Wi-Fi login saved. Run `headroom wifi`." : "The Wi-Fi login is saved.")
    }
}
