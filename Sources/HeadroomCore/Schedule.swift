import AppKit
import CoreGraphics
import Foundation
import IOKit.ps
import IOKit.pwr_mgt

/// When a restart is due, and what stands in its way.
public struct Schedule {
    public var config: Config
    public var calendar = Calendar.current
    public init(config: Config) { self.config = config }

    /// The part of tonight's window we're in, from 0 to 1, or nil outside it.
    public func windowProgress(at now: Date) -> Double? {
        guard let from = minutes(config.restartFrom), let until = minutes(config.restartUntil), from != until else { return nil }
        let clock = calendar.dateComponents([.hour, .minute], from: now)
        let length = (until - from + 1440) % 1440, into = (clock.hour! * 60 + clock.minute! - from + 1440) % 1440
        return into < length ? Double(into) / Double(length) : nil
    }

    public func isDue(at now: Date, boot: Date, leaked: UInt64) -> Bool {
        guard config.automaticRestart, windowProgress(at: now) != nil else { return false }
        let days = now.timeIntervalSince(boot) / 86_400
        // Half a day of slack, so a weekly restart stays on the same night.
        return days >= Double(config.restartEveryDays) - 0.5 || (days >= 1 && Double(leaked) >= config.leakLimitGB * 1e9)
    }

    /// The first night a restart is due.
    public func next(after now: Date, boot: Date) -> Date? {
        guard config.automaticRestart, let from = minutes(config.restartFrom) else { return nil }
        let earliest = max(now, boot.addingTimeInterval((Double(config.restartEveryDays) - 0.5) * 86_400))
        return calendar.nextDate(after: earliest, matching: DateComponents(hour: from / 60, minute: from % 60), matchingPolicy: .nextTime)
    }

    private func minutes(_ clock: String) -> Int? {
        let parts = clock.split(separator: ":").compactMap { Int($0) }
        return parts.count == 2 && (0..<24).contains(parts[0]) && (0..<60).contains(parts[1]) ? parts[0] * 60 + parts[1] : nil
    }
}

public struct Blocker: Equatable {
    public var reason: String
    /// A soft blocker is worth waiting for, but not worth missing the night for.
    public var soft = false
    public init(_ reason: String, soft: Bool = false) { (self.reason, self.soft) = (reason, soft) }
}

public enum Blockers {
    public struct Facts {
        public var idleSeconds: TimeInterval
        public var batteryPercent: Int?
        public var charging: Bool
        public var autoLogin: Bool
        public var keepingDisplayOn: [String]
        public var sessions: [ClaudeSession]
        public var otherTerminals: [String]
        /// Jobs and apps by how much of a CPU core each used just now.
        public var working: [(name: String, cores: Double)]
        public var downloading: Bool
        public init(idleSeconds: TimeInterval, batteryPercent: Int?, charging: Bool, autoLogin: Bool, keepingDisplayOn: [String],
                    sessions: [ClaudeSession], otherTerminals: [String], working: [(name: String, cores: Double)], downloading: Bool) {
            (self.idleSeconds, self.batteryPercent, self.charging, self.autoLogin) = (idleSeconds, batteryPercent, charging, autoLogin)
            (self.keepingDisplayOn, self.sessions, self.otherTerminals) = (keepingDisplayOn, sessions, otherTerminals)
            (self.working, self.downloading) = (working, downloading)
        }
    }

    public static func find(_ facts: Facts) -> [Blocker] {
        var found: [Blocker] = []
        if !facts.autoLogin { found.append(Blocker("automatic login is off, so the Mac would wait at the login screen")) }
        if facts.idleSeconds < 1200 { found.append(Blocker("you used the Mac in the last 20 minutes")) }
        if let battery = facts.batteryPercent, !facts.charging, battery < 40 { found.append(Blocker("the battery is at \(battery)% and not charging")) }
        found += facts.keepingDisplayOn.map { Blocker("\($0) is keeping the screen on") }
        found += facts.working.map { Blocker("\($0.name) is working") }
        found += facts.otherTerminals.map { Blocker("a terminal is running \($0.prefix(60))") }
        if facts.downloading { found.append(Blocker("a download is running")) }
        found += facts.sessions.filter(\.wasBusy).map { Blocker("Claude is working on \"\($0.name)\"", soft: true) }
        return found
    }

    public static func gather(snapshot: Snapshot, working: [(name: String, cores: Double)]) -> Facts {
        let (battery, charging) = power()
        return Facts(idleSeconds: idleSeconds(), batteryPercent: battery, charging: charging, autoLogin: autoLogin(), keepingDisplayOn: keepingDisplayOn(),
                     sessions: snapshot.sessions, otherTerminals: snapshot.terminals.compactMap(\.other), working: working, downloading: downloading())
    }

    /// Work done between two looks at the process list. A job counts from a
    /// fifth of a core, since GPU work shows little CPU. An app counts from
    /// one full core, which rendering and exporting pass and idling doesn't.
    public static func working(from before: [Proc], to after: [Proc], seconds: TimeInterval, launchd: Set<pid_t>) -> [(name: String, cores: Double)] {
        let earlier = Dictionary(before.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func cores(_ proc: Proc) -> Double {
            let start = earlier[proc.pid].flatMap { $0.started == proc.started ? $0.cpuSeconds : nil } ?? 0
            return max(0, proc.cpuSeconds - start) / seconds
        }
        let jobs = Job.all(in: after, launchd: launchd).map { ($0.name, $0.members.map(cores).reduce(0, +)) }.filter { $0.1 >= 0.2 }
        var apps: [String: Double] = [:]
        for proc in after where proc.isApp && proc.path.hasPrefix("/Applications/") && !proc.path.contains("/Ghostty.app/") {
            apps[String(proc.path.split(separator: "/")[1].dropLast(4)), default: 0] += cores(proc)
        }
        return (jobs + apps.filter { $0.value >= 1 }.map { ($0.key, $0.value) }).sorted { $0.1 > $1.1 }
    }

    static func idleSeconds() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    public static func autoLogin() -> Bool {
        NSDictionary(contentsOfFile: "/Library/Preferences/com.apple.loginwindow.plist")?["autoLoginUser"] as? String == NSUserName()
    }

    private static func power() -> (Int?, Bool) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef], let first = sources.first,
              let details = IOPSGetPowerSourceDescription(info, first)?.takeUnretainedValue() as? [String: Any] else { return (nil, true) }
        return (details[kIOPSCurrentCapacityKey] as? Int, details[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
    }

    /// Films, calls and presentations hold the display awake.
    private static func keepingDisplayOn() -> [String] {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess, let byPid = raw?.takeRetainedValue() as? [Int: [[String: Any]]] else { return [] }
        return byPid.compactMap { pid, assertions in
            let holds = assertions.contains {
                ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"].contains($0[kIOPMAssertionTypeKey] as? String) && ($0[kIOPMAssertionLevelKey] as? Int ?? 0) > 0
            }
            guard holds, let app = NSRunningApplication(processIdentifier: pid_t(pid)), app.activationPolicy == .regular else { return nil }
            return app.localizedName
        }
    }

    private static func downloading() -> Bool {
        let folder = NSHomeDirectory() + "/Downloads"
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).contains { name in
            guard ["crdownload", "part", "download"].contains((name as NSString).pathExtension) else { return false }
            let changed = (try? FileManager.default.attributesOfItem(atPath: folder + "/" + name))?[.modificationDate] as? Date
            return changed.map { Date().timeIntervalSince($0) < 120 } ?? false
        }
    }
}
