import AppKit
import Foundation

/// Everything needed to put the desktop back after a restart.
public struct Snapshot: Codable {
    public struct Place: Codable {
        public var window: Int
        public var tab: Int
        public var order: Int
    }
    public struct Terminal: Codable {
        public var id: String
        public var place: Place
        public var folder: String
        public var claude: ClaudeSession?
        /// A server that was running in the terminal, to be started again.
        public var command: [String]?
        /// Something else that was open there, such as an editor. It can't be brought back.
        public var other: String?
    }
    public struct Server: Codable {
        public var command: [String]
        public var folder: String
    }

    public var takenAt: Date
    public var planned = false
    public var restored = false
    public var apps: [String] = []
    public var terminals: [Terminal] = []
    public var servers: [Server] = []
    public var backgroundSessions: [ClaudeSession] = []

    public init(takenAt: Date) { self.takenAt = takenAt }

    public var sessions: [ClaudeSession] { terminals.compactMap(\.claude) + backgroundSessions }

    /// `complete` also asks Claude Code for background sessions, which takes a
    /// second and 200 MB, so the regular snapshots leave it out.
    public static func take(complete: Bool, cleaner: Cleaner = Cleaner()) -> Snapshot {
        let all = Processes.all(), launchd = Processes.launchdJobs()
        var snapshot = Snapshot(takenAt: Date())
        snapshot.apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && ["/Applications/", "/System/"].contains(where: ($0.bundleURL?.path ?? "").hasPrefix)
        }.compactMap(\.bundleIdentifier).filter { !["com.apple.finder", "com.mitchellh.ghostty"].contains($0) }
        snapshot.terminals = terminals(in: all, places: Desktop.places())
        let stale = Set(cleaner.stale(all, launchd: launchd).map(\.proc.pid))
        snapshot.servers = cleaner.orphans(all, launchd: launchd)
            .filter { !stale.contains($0.pid) && $0.tty == nil && Processes.isListening($0.pid) }
            .map { Server(command: $0.args, folder: Processes.folder(of: $0.pid) ?? NSHomeDirectory()) }
        snapshot.backgroundSessions = complete ? Tools.claude.map { BackgroundSessions.running(claude: $0) } ?? [] : []
        return snapshot
    }

    static func terminals(in all: [Proc], places: [String: Place]) -> [Terminal] {
        let sessions = ClaudeSession.live(in: all)
        let ghostty = Set(all.filter { $0.path.hasSuffix("/Ghostty.app/Contents/MacOS/ghostty") }.map(\.pid))
        let logins = all.filter { ghostty.contains($0.ppid) && $0.tty != nil }
        return logins.sorted { $0.started < $1.started }.enumerated().map { index, login in
            let tty = login.tty!, here = all.filter { $0.tty == tty }
            let shell = here.first { $0.isInteractiveShell && $0.uid == getuid() }
            var terminal = Terminal(id: tty, place: places[tty] ?? Place(window: 1000 + index, tab: 1, order: index),
                                    folder: shell.flatMap { Processes.folder(of: $0.pid) } ?? NSHomeDirectory())
            if let (_, session) = sessions.first(where: { pid, _ in here.contains { $0.pid == pid } }) {
                terminal.claude = session
            } else if let front = here.first(where: { $0.foreground && $0.ppid == shell?.pid }) {
                let family = [front] + Processes.descendants(of: front.pid, in: all)
                if family.contains(where: { Processes.isListening($0.pid) }) {
                    terminal.command = front.args
                    terminal.folder = Processes.folder(of: front.pid) ?? terminal.folder
                } else {
                    terminal.other = front.command
                }
            }
            return terminal
        }
    }
}

/// Files Headroom keeps between runs, readable only by their owner because
/// command lines can hold private things.
public enum Store {
    public static var folder = NSHomeDirectory() + "/Library/Application Support/Headroom"

    public static func save<T: Encodable>(_ value: T, as name: String) {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value) else { return }
        let path = folder + "/" + name
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    public static func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return FileManager.default.contents(atPath: folder + "/" + name).flatMap { try? decoder.decode(type, from: $0) }
    }

    public static func remove(_ name: String) { try? FileManager.default.removeItem(atPath: folder + "/" + name) }
}

public enum Tools {
    public static var claude: String? { find("claude") }
    public static var agentNet: String? { find("agentNet") }
    private static func find(_ name: String) -> String? {
        [NSHomeDirectory() + "/.local/bin/", "/opt/homebrew/bin/", "/usr/local/bin/"].map { $0 + name }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

extension Snapshot {
    public static func lastBeforeRestart() -> Snapshot? {
        ["crash.json", "restart.json"].compactMap { Store.load(Snapshot.self, from: $0) }.max { $0.takenAt < $1.takenAt }
    }

    /// The same desktop, with every session waiting instead of carrying on.
    public func withoutPrompts() -> Snapshot {
        func quiet(_ session: ClaudeSession) -> ClaudeSession {
            var copy = session
            (copy.wasBusy, copy.background) = (false, [])
            return copy
        }
        var copy = self
        copy.terminals = terminals.map { var t = $0; t.claude = t.claude.map(quiet); return t }
        copy.backgroundSessions = backgroundSessions.map(quiet)
        return copy
    }
}
