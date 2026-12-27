import Foundation
import Testing
@testable import HeadroomCore

@Suite struct SessionTests {
    @Test func keepsOptionsAndDropsTheConversation() {
        let options = ClaudeSession.options(from: [
            "claude", "--resume", "old-id", "--effort", "xhigh", "fix the bug", "--allowed-tools", "Bash", "Edit", "--permission-mode", "bypassPermissions",
            "-c", "--mcp-config", "/m.json", "--append-system-prompt", "You are -- the boss", "--model=opus", "--unknown",
        ])
        #expect(options == ["--effort", "xhigh", "--allowed-tools", "Bash", "Edit", "--permission-mode", "bypassPermissions",
                            "--mcp-config", "/m.json", "--append-system-prompt", "You are -- the boss", "--model=opus"])
        #expect(ClaudeSession.options(from: ["claude", "-r", "--chrome"]) == ["--chrome"], "a bare -r has no value")
        #expect(ClaudeSession.options(from: ["claude"]) == [])
        #expect(ClaudeSession.options(from: ["claude", "--model"]) == [])
    }

    @Test func putsTheMessageWhereNoOptionCanSwallowIt() {
        let session = ClaudeSession(id: "abc", name: "n", folder: "/", options: ["--allowed-tools", "Bash"], wasBusy: true, background: [])
        #expect(session.arguments(prompt: "go on") == ["--resume", "abc", "go on", "--allowed-tools", "Bash"])
        #expect(session.arguments(prompt: nil) == ["--resume", "abc", "--allowed-tools", "Bash"])
    }

    @Test func onlyWakesSessionsWithSomethingToDo() {
        func message(busy: Bool, _ background: [String]) -> String? {
            ClaudeSession(id: "", name: "", folder: "", options: [], wasBusy: busy, background: background).wakeUp(restartedAt: Date())
        }
        #expect(message(busy: false, []) == nil)
        #expect(message(busy: true, [])!.contains("carry on"))
        #expect(message(busy: false, ["vite --port 5210"])!.contains("- vite --port 5210"))
        #expect(!message(busy: false, ["vite"])!.contains("in the middle"))
    }

    @Test func readsLiveSessionsFromClaudesOwnFiles() throws {
        let folder = NSTemporaryDirectory() + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        func write(_ pid: Int, kind: String = "interactive", entry: String = "cli", status: String = "idle") throws {
            try #"{"pid":\#(pid),"sessionId":"s\#(pid)","cwd":"/w","kind":"\#(kind)","entrypoint":"\#(entry)","status":"\#(status)","name":"N"}"#
                .write(toFile: folder + "/\(pid).json", atomically: true, encoding: .utf8)
        }
        try write(1000, status: "busy"); try write(1001, entry: "sdk-cli"); try write(1002); try write(1003); try write(1004)
        try "half a fi".write(toFile: folder + "/9.json", atomically: true, encoding: .utf8)
        let procs = [
            Proc(pid: 1000, args: ["claude", "--effort", "high"], tty: "ttys001"), Proc(pid: 1001, args: ["claude"], tty: "ttys002"),
            Proc(pid: 1002, args: ["vim"], tty: "ttys003"), Proc(pid: 1003, args: ["claude"]),
        ]
        let live = ClaudeSession.live(in: procs, records: folder)
        #expect(live.keys.sorted() == [1000], "not the SDK's, a reused pid, one without a terminal, or one that ended")
        #expect(live[1000] == ClaudeSession(id: "s1000", name: "N", folder: "/w", options: ["--effort", "high"], wasBusy: true, background: []))
        #expect(ClaudeSession.live(in: procs, records: "/nowhere").isEmpty)
    }
}

@Suite struct ScheduleTests {
    var schedule: Schedule {
        var schedule = Schedule(config: Config())
        schedule.calendar.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        return schedule
    }
    func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        schedule.calendar.date(from: DateComponents(year: 2027, month: 1, day: day, hour: hour, minute: minute))!
    }

    @Test func restartsWeeklyAtNight() {
        let boot = date(1, 5)
        #expect(!schedule.isDue(at: date(7, 5), boot: boot, leaked: 0))
        #expect(schedule.isDue(at: date(8, 4, 30), boot: boot, leaked: 0))
        #expect(!schedule.isDue(at: date(8, 4, 29), boot: boot, leaked: 0))
        #expect(!schedule.isDue(at: date(8, 6, 30), boot: boot, leaked: 0))
        #expect(!schedule.isDue(at: date(8, 15), boot: boot, leaked: 0))
        #expect(schedule.isDue(at: date(9, 5), boot: boot, leaked: 0), "the night after a missed one")
        #expect(schedule.next(after: date(2, 12), boot: boot) == date(8, 4, 30))
        #expect(schedule.next(after: date(20, 12), boot: boot) == date(21, 4, 30))
    }

    @Test func comesSoonerWhenALotHasLeaked() {
        #expect(schedule.isDue(at: date(3, 5), boot: date(1, 5), leaked: 5_000_000_000))
        #expect(!schedule.isDue(at: date(1, 5, 30), boot: date(1, 5), leaked: 5_000_000_000), "not twice in a night")
    }

    @Test func handlesOddSettings() throws {
        var odd = schedule
        odd.config.restartFrom = "23:30"; odd.config.restartUntil = "01:30"
        #expect(odd.windowProgress(at: date(1, 0, 30)) == 0.5)
        #expect(odd.windowProgress(at: date(1, 2)) == nil)
        odd.config.restartFrom = "late"
        #expect(odd.windowProgress(at: date(1, 0)) == nil)
        odd = schedule
        odd.config.automaticRestart = false
        #expect(!odd.isDue(at: date(30, 5), boot: date(1, 5), leaked: 0))
        #expect(odd.next(after: date(1, 5), boot: date(1, 5)) == nil)
        #expect(try JSONDecoder().decode(Config.self, from: Data(#"{"restartEveryDays":3}"#.utf8)).restartEveryDays == 3)
    }
}

@Suite struct BlockerTests {
    let quiet = Blockers.Facts(idleSeconds: 9999, batteryPercent: 90, charging: false, autoLogin: true, keepingDisplayOn: [], sessions: [], otherTerminals: [], working: [], downloading: false)

    @Test func goesAheadOnlyWhenNothingIsGoingOn() {
        #expect(Blockers.find(quiet).isEmpty)
        let changes: [(inout Blockers.Facts) -> Void] = [
            { $0.idleSeconds = 60 }, { $0.batteryPercent = 20 }, { $0.autoLogin = false }, { $0.keepingDisplayOn = ["Zoom"] },
            { $0.otherTerminals = ["vim notes"] }, { $0.working = [("ffmpeg", 4)] }, { $0.downloading = true },
        ]
        for change in changes {
            var facts = quiet
            change(&facts)
            #expect(Blockers.find(facts).count == 1)
            #expect(Blockers.find(facts).allSatisfy { !$0.soft })
        }
    }

    @Test func waitsForClaudeButNotForever() {
        var facts = quiet
        let session = ClaudeSession(id: "", name: "x", folder: "", options: [], wasBusy: true, background: [])
        facts.sessions = [session]
        #expect(Blockers.find(facts).map(\.soft) == [true])
    }

    @Test func seesWorkInProgress() {
        let before = [Proc(pid: 5, args: ["ffmpeg"], cpuSeconds: 10), Proc(pid: 6, args: ["postgres"], cpuSeconds: 50),
                      Proc(pid: 7, path: "/Applications/Final Cut Pro.app/Contents/MacOS/Final Cut Pro", cpuSeconds: 0)]
        var after = before
        after[0].cpuSeconds += 30; after[1].cpuSeconds += 1; after[2].cpuSeconds += 90
        #expect(Blockers.working(from: before, to: after, seconds: 60, launchd: []).map(\.name) == ["Final Cut Pro", "ffmpeg"])
        #expect(Blockers.working(from: before, to: before, seconds: 60, launchd: []).isEmpty)
    }
}

@Suite struct SnapshotTests {
    @Test func survivesBeingSaved() throws {
        let old = Store.folder
        Store.folder = NSTemporaryDirectory() + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: Store.folder); Store.folder = old }
        var snapshot = Snapshot(takenAt: Date(timeIntervalSince1970: 1_800_000_000))
        let session = ClaudeSession(id: "a", name: "it's \"quoted\"", folder: "/w", options: [], wasBusy: true, background: ["vite"])
        snapshot.terminals = [.init(id: "ttys001", place: .init(window: 1, tab: 1, order: 0), folder: "/w", claude: session)]
        Store.save(snapshot, as: "s.json")
        let back = try #require(Store.load(Snapshot.self, from: "s.json"))
        #expect(back.takenAt == snapshot.takenAt && back.sessions == [session])
        #expect(try FileManager.default.attributesOfItem(atPath: Store.folder + "/s.json")[.posixPermissions] as? Int == 0o600)
        #expect(back.withoutPrompts().sessions[0].wakeUp(restartedAt: Date()) == nil)
        #expect(Store.load(Snapshot.self, from: "missing.json") == nil)
    }

    @Test func rebuildsTabsAndSplits() {
        func terminal(_ tab: Int, _ order: Int) -> Snapshot.Terminal { .init(id: "\(order)", place: .init(window: 1, tab: tab, order: order), folder: "/\(order)") }
        let script = Desktop.openWindow([terminal(2, 4), terminal(1, 3), terminal(1, 0), terminal(1, 1), terminal(1, 2)]) { $0.id == "2" ? "go" : nil }
        let steps = script.split(separator: "\n").filter { $0.contains("directory") || $0.contains("made to") || $0.contains("input") }.map(String.init)
        #expect(steps == [
            #"set initial working directory of c to "/0""#, "set made to new window with configuration c",
            #"set initial working directory of c to "/2""#, #"set initial input of c to "go" & linefeed"#, "set made to split t1 direction right with configuration c",
            #"set initial working directory of c to "/1""#, "set made to split t1 direction down with configuration c",
            #"set initial working directory of c to "/3""#, "set made to split t2 direction down with configuration c",
            #"set initial working directory of c to "/4""#, "set made to new tab in w with configuration c",
        ])
    }

    @Test func quotesForAppleScript() {
        #expect(Desktop.quoted(#"/a "b" \c"#) == #""/a \"b\" \\c""#)
    }
}
