import Foundation
import Testing
@testable import HeadroomCore

@Suite struct CleanerTests {
    let now = Date()
    func proc(_ args: [String], hours: Double = 48, ppid: pid_t = 1, pid: pid_t = 500, uid: uid_t = getuid(), path: String = "") -> Proc {
        Proc(pid: pid, ppid: ppid, uid: uid, started: now.addingTimeInterval(-hours * 3600), path: path, args: args)
    }
    func isStale(_ proc: Proc, launchd: Set<pid_t> = [], idleSince: [pid_t: Date] = [:]) -> Bool {
        var cleaner = Cleaner()
        cleaner.home = "/Users/me"
        cleaner.fileExists = { $0 == "/here.log" }
        return !cleaner.stale(Processes.markAutomated([proc]), launchd: launchd, now: now, idleSince: idleSince).isEmpty
    }

    @Test func stopsWhatNobodyOwns() {
        #expect(isStale(proc(["tail", "-n", "+1", "-f", "/gone/says"], hours: 1)))
        #expect(isStale(proc(["node", "/x/.bin/hyperframes", "preview", "/w"])))
        #expect(isStale(proc(["node", "/x/node_modules/.bin/vite", "--port", "5173"], hours: 13)))
        #expect(isStale(proc(["npm exec vite"], hours: 13)))
        #expect(isStale(proc(["bun", "/private/tmp/claude-501/x/scratchpad/server.ts"], hours: 25)))
        #expect(isStale(proc(["python3", "/Users/me/.claude/skills/x/viewer.py"], hours: 25)))
        #expect(isStale(proc(["/x/browser", "--headless=new", "--user-data-dir=/tmp/profile"], hours: 13)))
    }

    @Test func stopsHeadlessChromesLeftByScripts() {
        let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        let puppeteer = [chrome, "--headless=new", "--user-data-dir=/var/folders/x/T/puppeteer_dev_chrome_profile-1"]
        #expect(isStale(proc(puppeteer, hours: 0.6, path: chrome)))
        #expect(!isStale(proc(puppeteer, hours: 0.4, path: chrome)))
        #expect(!isStale(proc(puppeteer, hours: 9, ppid: 300, path: chrome)), "its script is still there")
        #expect(!isStale(proc([chrome, "--headless", "--user-data-dir=/tmp/mine"], hours: 1, path: chrome)), "started by hand, may be in use")
        #expect(!isStale(proc([chrome, "--restore-last-session"], path: chrome)), "the user's own")
        #expect(!isStale(proc([chrome, "--remote-debugging-port=9334", "--user-data-dir=/Users/me/.ceo/chrome"], path: chrome)))
    }

    @Test func leavesEverythingElse() {
        #expect(!isStale(proc(["tail", "-f", "/here.log"])), "the file is still there")
        #expect(!isStale(proc(["tail", "-f", "relative.log"])), "can't tell where it is")
        #expect(!isStale(proc(["tail", "-n", "5", "/gone"])), "not following")
        #expect(!isStale(proc(["vite"], hours: 11)), "too young")
        #expect(!isStale(proc(["vite"], ppid: 300)), "someone still owns it")
        #expect(!isStale(proc(["vite"], uid: 0)), "not ours")
        #expect(!isStale(proc(["bun", "run", "dev"]), launchd: [500]), "a service")
        #expect(!isStale(proc(["vite"], path: "/Applications/Vite.app/Contents/MacOS/vite")), "an app")
        #expect(!isStale(proc(["postgres", "-D", "/Users/me/work/pg"])))
        #expect(!isStale(proc(["bun", "src/server.ts"])))
        #expect(!isStale(proc(["/x/browser", "--headless", "--user-data-dir=/Users/me/profile"])), "a real profile")
        #expect(!isStale(proc([])))
    }

    @Test func unloadsAModelOnlyOnceIdle() {
        let server = proc(["whisper-server", "-m", "x.bin"], hours: 1)
        #expect(!isStale(server), "not watched long enough to know")
        #expect(!isStale(server, idleSince: [500: now.addingTimeInterval(-600)]))
        #expect(isStale(server, idleSince: [500: now.addingTimeInterval(-1900)]))
        #expect(!isStale(server, launchd: [500], idleSince: [500: now.addingTimeInterval(-1900)]))
    }
}
