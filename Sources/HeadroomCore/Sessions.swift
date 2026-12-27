import Foundation

/// A Claude Code session and what it takes to bring it back.
public struct ClaudeSession: Codable, Equatable {
    public var id: String
    public var name: String
    public var folder: String
    /// The options it was started with, without the ones that pick a conversation.
    public var options: [String]
    public var wasBusy: Bool
    /// Commands it had running in the background, which a restart ends.
    public var background: [String]

    public init(id: String, name: String, folder: String, options: [String], wasBusy: Bool, background: [String]) {
        (self.id, self.name, self.folder) = (id, name, folder)
        (self.options, self.wasBusy, self.background) = (options, wasBusy, background)
    }

    /// agentNet's boss needs its service running before it starts.
    public var needsAgentNet: Bool { options.contains { $0.contains("/.agentnet/boss/") } }

    /// What to say to it once it's back, or nil when it was only waiting for its user.
    public func wakeUp(restartedAt: Date) -> String? {
        guard wasBusy || !background.isEmpty else { return nil }
        var text = "This Mac was restarted on purpose at \(restartedAt.formatted(date: .omitted, time: .shortened)) to free memory, and this conversation was reopened."
        if !background.isEmpty {
            text += " These background commands of yours stopped with it:\n" + background.map { "- \($0)" }.joined(separator: "\n") + "\n"
        }
        text += wasBusy
            ? " You were in the middle of something. Check what state it was left in, start again whatever is still needed, and carry on from there."
            : " Start again the ones that are still needed. Nothing else was in progress."
        return text
    }

    public func arguments(prompt: String?) -> [String] { ["--resume", id] + (prompt.map { [$0] } ?? []) + options }

    /// One file per live session, written by Claude Code in ~/.claude/sessions.
    struct Record: Decodable {
        var pid: pid_t
        var sessionId: String
        var cwd: String
        var kind: String?
        var entrypoint: String?
        var name: String?
        var status: String?
    }

    /// Sessions open in a terminal, by the pid of their process.
    public static func live(in all: [Proc], records folder: String = NSHomeDirectory() + "/.claude/sessions") -> [pid_t: ClaudeSession] {
        let byPid = Dictionary(all.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        var found: [pid_t: ClaudeSession] = [:]
        for file in files where file.hasSuffix(".json") {
            guard let data = FileManager.default.contents(atPath: folder + "/" + file),
                  let record = try? JSONDecoder().decode(Record.self, from: data),
                  record.kind == "interactive", record.entrypoint == "cli",
                  let proc = byPid[record.pid], proc.isClaude, proc.tty != nil else { continue }
            found[record.pid] = ClaudeSession(
                id: record.sessionId, name: record.name ?? "Claude", folder: record.cwd,
                options: options(from: proc.args), wasBusy: record.status == "busy", background: backgroundCommands(of: proc, in: all))
        }
        return found
    }

    private static let picksConversation: Set = ["--resume", "-r", "--session-id", "--from-pr", "--name", "-n"]
    private static let single: Set = [
        "--append-system-prompt", "--system-prompt", "--model", "--fallback-model", "--effort", "--permission-mode", "--settings",
        "--setting-sources", "--agent", "--agents", "--append-system-prompt-file", "--system-prompt-file", "--autocompact",
    ]
    private static let many: Set = [
        "--mcp-config", "--allowedTools", "--allowed-tools", "--disallowedTools", "--disallowed-tools", "--add-dir", "--plugin-dir", "--tools",
    ]
    private static let flags: Set = [
        "--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "--strict-mcp-config", "--ide", "--chrome", "--no-chrome",
        "--verbose", "--safe-mode", "--bare", "--ax-screen-reader",
    ]

    /// Keeps the options we know. A first message typed on the command line
    /// must not be sent a second time, so anything unknown is dropped.
    static func options(from args: [String]) -> [String] {
        var kept: [String] = [], rest = args.dropFirst()
        while let arg = rest.popFirst() {
            let name = arg.split(separator: "=", maxSplits: 1).first.map(String.init) ?? arg
            if arg.contains("="), arg.hasPrefix("--"), single.contains(name) || many.contains(name) {
                kept.append(arg)
            } else if flags.contains(arg) {
                kept.append(arg)
            } else if single.contains(arg), let value = rest.popFirst() {
                kept += [arg, value]
            } else if many.contains(arg) {
                kept.append(arg)
                while let value = rest.first, !value.hasPrefix("-") { kept.append(value); rest = rest.dropFirst() }
            } else if picksConversation.contains(arg), let next = rest.first, !next.hasPrefix("-") {
                rest = rest.dropFirst()
            }
        }
        return kept
    }

    /// Claude runs each command as `zsh -c "source <snapshot> ... "`, so what
    /// is worth naming is the first process below that wrapper.
    static func backgroundCommands(of session: Proc, in all: [Proc]) -> [String] {
        all.filter { $0.ppid == session.pid && $0.args.contains { $0.contains("/.claude/shell-snapshots/") } }.compactMap { wrapper in
            var current = wrapper
            while current.args.contains("-c"), let child = all.first(where: { $0.ppid == current.pid }) { current = child }
            guard current.pid != wrapper.pid, current.name != "sleep" else { return nil }
            let folder = Processes.folder(of: current.pid).map { " (in \($0))" } ?? ""
            return String(current.command.prefix(200)) + folder
        }
    }
}

/// Sessions started with `claude --bg`, which have no terminal of their own.
/// Ones that are done or waiting for an answer have no process, and Claude
/// Code keeps those itself, so only the ones at work count here.
public enum BackgroundSessions {
    public static func running(claude: String) -> [ClaudeSession] {
        guard let data = Shell.run(claude, ["agents", "--json"]).output.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard item["kind"] as? String == "background", item["pid"] is Int, let id = item["sessionId"] as? String, let folder = item["cwd"] as? String else { return nil }
            return ClaudeSession(id: id, name: item["name"] as? String ?? "Claude", folder: folder, options: [],
                                 wasBusy: true, background: [])
        }
    }
}
