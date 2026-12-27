import AppKit
import Foundation

/// Talks to Ghostty and System Events. Each needs a one-time Allow from the user.
public enum Desktop {
    @discardableResult
    static func script(_ source: String) -> (ok: Bool, value: String) {
        // AppleScript only works on the main thread.
        guard Thread.isMainThread else { return DispatchQueue.main.sync { script(source) } }
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        return (error == nil && result != nil, result?.stringValue ?? "")
    }

    public static func askForPermission() -> [(app: String, allowed: Bool)] {
        [("Ghostty", "com.mitchellh.ghostty"), ("System Events", "com.apple.systemevents")].map { name, id in
            if NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty { Shell.run("/usr/bin/open", ["-g", "-b", id]) }
            return (name, allowed(id, asking: true))
        }
    }

    static func allowed(_ id: String, asking: Bool) -> Bool {
        let target = NSAppleEventDescriptor(bundleIdentifier: id)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, asking) == noErr
    }

    static let ghosttyIsOpen = { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.mitchellh.ghostty").isEmpty }

    /// Where each terminal sits, in the order Ghostty lists them.
    public static func places() -> [String: Snapshot.Place] {
        guard ghosttyIsOpen(), allowed("com.mitchellh.ghostty", asking: false) else { return [:] }
        let result = script("""
            set found to ""
            tell application "Ghostty"
                set n to 0
                repeat with w in windows
                    set n to n + 1
                    repeat with t in tabs of w
                        repeat with s in terminals of t
                            set found to found & n & " " & (index of t) & " " & (tty of s) & linefeed
                        end repeat
                    end repeat
                end repeat
            end tell
            return found
            """)
        var places: [String: Snapshot.Place] = [:]
        for (order, line) in result.value.split(separator: "\n").enumerated() {
            let parts = line.split(separator: " ")
            guard parts.count == 3, let window = Int(parts[0]), let tab = Int(parts[1]) else { continue }
            places[parts[2].replacingOccurrences(of: "/dev/", with: "")] = .init(window: window, tab: tab, order: order)
        }
        return places
    }

    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Opens the same windows, tabs and splits. `typing` is what gets typed
    /// into each new shell, if anything. Returns Ghostty's id for each saved terminal.
    public static func openTerminals(_ terminals: [Snapshot.Terminal], typing: (Snapshot.Terminal) -> String?) -> [String: String] {
        if !ghosttyIsOpen() {
            Shell.run("/usr/bin/open", ["-g", "-a", "Ghostty", "--args", "--initial-window=false", "--window-save-state=never"])
            Thread.sleep(forTimeInterval: 3)
        }
        var ids: [String: String] = [:]
        for window in groups(terminals, by: \.place.window) {
            for line in script(openWindow(window, typing: typing)).value.split(separator: "\n") {
                let parts = line.split(separator: " ")
                if parts.count == 2 { ids[String(parts[0])] = String(parts[1]) }
            }
        }
        return ids
    }

    /// Chooses the second answer in a Claude Code question: "Yes, I trust this folder".
    public static func chooseSecondAnswer(in ghosttyID: String) -> Bool {
        script("""
            tell application "Ghostty"
                set t to first terminal whose id is \(quoted(ghosttyID))
                send key "arrowDown" to t
                delay 0.5
                send key "enter" to t
            end tell
            """).ok
    }

    private static func groups(_ terminals: [Snapshot.Terminal], by key: (Snapshot.Terminal) -> Int) -> [[Snapshot.Terminal]] {
        Dictionary(grouping: terminals, by: key).sorted { $0.key < $1.key }.map { $0.value.sorted { $0.place.order < $1.place.order } }
    }

    /// Ghostty lists splits but not their sizes, so they come back as an even
    /// grid of columns two high, which is the order it lists them in.
    static func openWindow(_ terminals: [Snapshot.Terminal], typing: (Snapshot.Terminal) -> String?) -> String {
        var lines = ["set ids to \"\"", "tell application \"Ghostty\""], count = 0
        func open(_ terminal: Snapshot.Terminal, _ command: String, thenFind found: String) -> String {
            count += 1
            lines.append("set c to new surface configuration")
            lines.append("set initial working directory of c to \(quoted(terminal.folder))")
            if let text = typing(terminal) { lines.append("set initial input of c to \(quoted(text)) & linefeed") }
            lines.append("set made to \(command) with configuration c")
            lines.append("set t\(count) to \(found)")
            lines.append("set ids to ids & \(quoted(terminal.id + " ")) & (id of t\(count)) & linefeed")
            return "t\(count)"
        }
        for (index, tab) in groups(terminals, by: \.place.tab).enumerated() {
            let columns = tab.count <= 3 ? tab.map { [$0] } : stride(from: 0, to: tab.count, by: 2).map { Array(tab[$0..<min($0 + 2, tab.count)]) }
            var tops: [String] = []
            for column in columns {
                if let last = tops.last {
                    tops.append(open(column[0], "split \(last) direction right", thenFind: "made"))
                } else if index == 0 {
                    tops.append(open(column[0], "new window", thenFind: "focused terminal of selected tab of made"))
                    lines.append("set w to made")
                } else {
                    tops.append(open(column[0], "new tab in w", thenFind: "focused terminal of made"))
                }
            }
            for (column, top) in zip(columns, tops) where column.count == 2 { _ = open(column[1], "split \(top) direction down", thenFind: "made") }
            if tab.count > 1 { lines.append("perform action \"equalize_splits\" on \(tops[0])") }
        }
        return (lines + ["end tell", "return ids"]).joined(separator: "\n")
    }

    public static func openApps(_ ids: [String]) {
        for id in ids where NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { continue }
            let quietly = NSWorkspace.OpenConfiguration()
            quietly.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: quietly)
        }
    }

    /// Starts a server on its own, through a login shell so it finds the same tools.
    public static func start(_ server: Snapshot.Server) {
        let logs = Store.folder + "/servers"
        try? FileManager.default.createDirectory(atPath: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = (server.command.first.map { ($0 as NSString).lastPathComponent } ?? "server") + "-\(UInt32.random(in: 0..<10_000)).log"
        FileManager.default.createFile(atPath: logs + "/" + name, contents: nil, attributes: [.posixPermissions: 0o600])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "nohup \"$@\" &", "headroom"] + server.command
        process.currentDirectoryURL = URL(fileURLWithPath: server.folder)
        process.standardInput = FileHandle.nullDevice
        let log = FileHandle(forWritingAtPath: logs + "/" + name)
        process.standardOutput = log
        process.standardError = log
        try? process.run()
        process.waitUntilExit()
    }

    /// Restarts the way the Apple menu does: every app is asked to quit, and
    /// one with unsaved work can say no.
    public static func restart() -> Bool {
        CFPreferencesSetAppValue("TALLogoutSavesState" as CFString, kCFBooleanTrue, "com.apple.loginwindow" as CFString)
        CFPreferencesAppSynchronize("com.apple.loginwindow" as CFString)
        return script("tell application \"System Events\" to restart").ok
    }
}
