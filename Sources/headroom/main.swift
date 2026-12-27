import AppKit
import HeadroomCore

let usage = """
    headroom [status]            what is using the memory, and when the next restart is
    headroom clean [--dry-run]   stop processes nobody owns any more
    headroom resume | stop       continue or end a job that was paused
    headroom restart [--now]     what would hold up a restart, or restart now and bring everything back
    headroom restore [--now]     what the last snapshot holds, or reopen it
    headroom wifi                save the login for Wi-Fi that asks for one
    headroom setup               what still needs your permission

    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("headroom: " + message + "\n").utf8))
    exit(1)
}

func ask(_ request: String) {
    guard Processes.all().contains(where: { $0.name == "headroom" && $0.args.last == "watch" }) else { fail("the background part isn't running, run bin/install") }
    Store.save(request, as: "request.json")
}

let args = Array(CommandLine.arguments.dropFirst()), flag = args.dropFirst().first
switch args.first ?? "status" {
case "watch":
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let watcher = Watcher()
    watcher.start()
    withExtendedLifetime(watcher) { app.run() }
case "status": Commands.status()
case "clean": Commands.clean(dryRun: flag == "--dry-run")
case "resume": PausedJobs.resume()
case "stop": PausedJobs.stop()
case "restart": Commands.restart(now: flag == "--now")
case "restore": Commands.restore(now: flag == "--now")
case "open": Commands.open(flag ?? "")
case "wifi": Commands.wifi()
case "setup": Commands.setup()
case "help", "--help", "-h": print(usage, terminator: "")
default: fail("no such command: \(args[0])\n\n\(usage)")
}
