import Foundation

/// Finds processes nobody owns any more. A process qualifies only when its
/// parent is gone and launchd didn't start it, so anything run from an open
/// terminal or a live session is never touched.
public struct Cleaner {
    public struct Stale {
        public var proc: Proc
        public var reason: String
    }

    static let devServer = try! NSRegularExpression(pattern: [
        "vite", "next-server", "next dev", "react-router", "pnpm (-s )?(dev|start|preview)", "npm (run )?(dev|start)",
        "bun (run )?dev", "http\\.server", "webpack", "astro dev", "storybook", "wrangler dev", "hyperframes preview",
        "browser_harness",
    ].joined(separator: "|"))
    static let interpreters: Set = ["node", "bun", "deno", "python", "python3", "Python", "sh", "bash", "zsh"]
    public static let modelServers: Set = ["whisper-server", "llama-server", "mlx_lm.server", "ollama_llama_server"]

    public var home = NSHomeDirectory()
    public var fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    public init() {}

    public func orphans(_ all: [Proc], launchd: Set<pid_t>) -> [Proc] {
        all.filter { $0.ppid == 1 && $0.uid == getuid() && !launchd.contains($0.pid) && !$0.isApp && !$0.args.isEmpty && !$0.path.hasPrefix("/System/") }
    }

    /// `idleSince` says when a model server last did any work.
    public func stale(_ all: [Proc], launchd: Set<pid_t>, now: Date = Date(), idleSince: [pid_t: Date] = [:]) -> [Stale] {
        orphans(all, launchd: launchd).compactMap { proc in
            reason(proc, age: now.timeIntervalSince(proc.started), idle: idleSince[proc.pid].map { now.timeIntervalSince($0) } ?? 0)
                .map { Stale(proc: proc, reason: $0) }
        }
    }

    private func reason(_ proc: Proc, age: TimeInterval, idle: TimeInterval) -> String? {
        let hour: TimeInterval = 3600
        if proc.name == "tail", age > hour / 6, let files = followedFiles(proc.args), !files.contains(where: fileExists) {
            return "follows a file that is gone"
        }
        if Self.modelServers.contains(proc.name), idle > hour / 2 { return "AI model idle for 30 minutes" }
        // Puppeteer and Playwright stay the parent of a browser while they use it.
        if age > hour / 2, proc.automated, let profile = proc.browserProfile, ["puppeteer", "playwright"].contains(where: profile.contains) {
            return "abandoned test browser"
        }
        guard age > 12 * hour else { return nil }
        let command = proc.command
        if Self.devServer.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) != nil {
            return "abandoned dev server"
        }
        if proc.automated, proc.browserProfile.map(Processes.isTemporary) == true { return "abandoned test browser" }
        if age > 24 * hour, Self.interpreters.contains(proc.name), let script = proc.args.dropFirst().first(where: { !$0.hasPrefix("-") }),
           Processes.isTemporary(script) || script.hasPrefix(home + "/.claude/") {
            return "leftover script from a finished session"
        }
        return nil
    }

    private func followedFiles(_ args: [String]) -> [String]? {
        guard args.contains(where: { $0 == "-f" || $0 == "-F" }) else { return nil }
        let files = args.dropFirst().filter { $0.hasPrefix("/") }
        return files.isEmpty ? nil : files
    }
}

extension Proc {
    /// An app the user opened. Python and node ship as .app bundles inside
    /// Homebrew, so only the real application folders count.
    public var isApp: Bool {
        guard !automated, path.contains(".app/Contents/") else { return false }
        return ["/Applications/", "/System/", NSHomeDirectory() + "/Applications/"].contains { path.hasPrefix($0) }
    }
    public var isClaude: Bool { name == "claude" || path.contains("/claude/versions/") }
    /// A shell waiting for someone to type, as opposed to `sh -c "..."` or `sh script`.
    var isInteractiveShell: Bool {
        ["zsh", "bash", "sh", "fish", "login"].contains(name) && !args.dropFirst().contains { !$0.hasPrefix("-") || $0 == "-c" }
    }
}
