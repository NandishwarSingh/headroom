import Darwin
import Foundation

/// One running process, as the kernel describes it.
public struct Proc: Equatable {
    public var pid: pid_t
    public var ppid: pid_t
    public var uid: uid_t
    public var started: Date
    public var path: String
    public var args: [String]
    /// What Activity Monitor calls "Memory": RAM plus compressed and swapped pages.
    public var footprint: UInt64
    public var cpuSeconds: Double
    public var tty: String?
    /// True when the process is the one its terminal is talking to.
    public var foreground: Bool
    /// A browser that a script is driving, or part of one. It runs from the
    /// same app as the user's own browser but belongs to the script.
    public var automated = false

    public init(pid: pid_t, ppid: pid_t = 1, uid: uid_t = getuid(), started: Date = .distantPast, path: String = "",
                args: [String] = [], footprint: UInt64 = 0, cpuSeconds: Double = 0, tty: String? = nil, foreground: Bool = false) {
        (self.pid, self.ppid, self.uid, self.started) = (pid, ppid, uid, started)
        (self.path, self.args, self.footprint, self.cpuSeconds) = (path, args, footprint, cpuSeconds)
        (self.tty, self.foreground) = (tty, foreground)
    }

    public var name: String {
        let first = args.first.map { $0.hasPrefix("-") ? String($0.dropFirst()) : $0 } ?? path
        return (first as NSString).lastPathComponent
    }
    var browserProfile: String? {
        args.first { $0.hasPrefix("--user-data-dir=") }.map { String($0.dropFirst("--user-data-dir=".count)) }
    }
    public var command: String { args.isEmpty ? path : args.joined(separator: " ") }
}

public enum Processes {
    private static let ticksToSeconds: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom) / 1e9
    }()

    public static func all() -> [Proc] {
        var pids = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var argsBuffer = [CChar](repeating: 0, count: 1 << 20)
        return markAutomated(pids.prefix(max(0, count)).compactMap { read($0, &argsBuffer) })
    }

    static func markAutomated(_ all: [Proc]) -> [Proc] {
        let browsers = all.filter { proc in
            proc.args.contains { $0.hasPrefix("--headless") }
                || (proc.args.contains { $0.hasPrefix("--remote-debugging") } && proc.browserProfile.map(isTemporary) == true)
        }
        guard !browsers.isEmpty else { return all }
        let marked = Set(browsers.flatMap { [$0] + descendants(of: $0.pid, in: all) }.map(\.pid))
        return all.map { proc in
            var copy = proc
            copy.automated = marked.contains(proc.pid)
            return copy
        }
    }

    static func isTemporary(_ path: String) -> Bool {
        ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"].contains { path.hasPrefix($0) }
    }

    public static func one(_ pid: pid_t) -> Proc? {
        var buffer = [CChar](repeating: 0, count: 1 << 20)
        return read(pid, &buffer)
    }

    private static func read(_ pid: pid_t, _ buffer: inout [CChar]) -> Proc? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return outline(pid) }
        var usage = rusage_info_v4()
        withUnsafeMutablePointer(to: &usage) {
            _ = $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        var path = [CChar](repeating: 0, count: 4096)
        proc_pidpath(pid, &path, UInt32(path.count))
        let tty = info.e_tdev == UInt32.max ? nil : devname(dev_t(bitPattern: info.e_tdev), S_IFCHR).map { String(cString: $0) }
        return Proc(
            pid: pid, ppid: pid_t(info.pbi_ppid), uid: info.pbi_uid,
            started: Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6),
            path: String(cString: path), args: info.pbi_uid == getuid() ? arguments(pid, &buffer) : [],
            footprint: usage.ri_phys_footprint,
            cpuSeconds: Double(usage.ri_user_time + usage.ri_system_time) * ticksToSeconds,
            tty: tty == "??" ? nil : tty, foreground: tty != nil && info.e_tpgid == info.pbi_pgid)
    }

    /// For processes of other users, such as the root `login` between a
    /// terminal and its shell, the kernel only shares the basics.
    private static func outline(_ pid: pid_t) -> Proc? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.size
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        let name = withUnsafeBytes(of: &info.kp_proc.p_comm) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        let tty = info.kp_eproc.e_tdev == -1 ? nil : devname(info.kp_eproc.e_tdev, S_IFCHR).map { String(cString: $0) }
        return Proc(pid: pid, ppid: info.kp_eproc.e_ppid, uid: info.kp_eproc.e_ucred.cr_uid,
                    started: Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1e6), path: name, tty: tty == "??" ? nil : tty)
    }

    private static func arguments(_ pid: pid_t, _ buffer: inout [CChar]) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
        return buffer.withUnsafeBytes { raw in
            let argc = Int(raw.load(as: Int32.self))
            var i = 4
            while i < size, raw[i] != 0 { i += 1 }  // the executable's path
            while i < size, raw[i] == 0 { i += 1 }  // padding
            var found: [String] = []
            while found.count < argc, i < size {
                let start = i
                while i < size, raw[i] != 0 { i += 1 }
                found.append(String(decoding: raw[start..<i], as: UTF8.self))
                i += 1
            }
            return found
        }
    }

    public static func folder(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }

    public static func isListening(_ pid: pid_t) -> Bool {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return false }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.stride)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bytes)
        return fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride).contains { fd in
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return false }
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size else { return false }
            return socket.psi.soi_kind == SOCKINFO_TCP && socket.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN
        }
    }

    /// Processes launchd started itself: services and apps. They have pid 1 as
    /// their parent just like an abandoned process, so they must be told apart.
    public static func launchdJobs() -> Set<pid_t> {
        Set(Shell.run("/bin/launchctl", ["list"]).output.split(separator: "\n").compactMap {
            $0.split(separator: "\t").first.flatMap { pid_t($0) }
        })
    }

    public static func descendants(of pid: pid_t, in all: [Proc]) -> [Proc] {
        let children = Dictionary(grouping: all, by: \.ppid)
        var found: [Proc] = [], queue = children[pid] ?? []
        while let next = queue.popLast() {
            found.append(next)
            queue += children[next.pid] ?? []
        }
        return found
    }

    /// Sends a signal only if the pid still belongs to the process we looked at.
    @discardableResult
    public static func signal(_ proc: Proc, _ signal: Int32) -> Bool {
        guard let now = one(proc.pid), now.started == proc.started else { return false }
        return kill(proc.pid, signal) == 0
    }

    /// Asks a process and everything under it to stop, then insists.
    public static func stop(_ roots: [Proc], in all: [Proc], patience: TimeInterval = 5) {
        let doomed = roots.flatMap { [$0] + descendants(of: $0.pid, in: all) }
        for proc in doomed { signal(proc, SIGTERM); signal(proc, SIGCONT) }
        let deadline = Date().addingTimeInterval(patience)
        while Date() < deadline, doomed.contains(where: { one($0.pid)?.started == $0.started }) { usleep(100_000) }
        for proc in doomed { signal(proc, SIGKILL) }
    }
}

public enum Shell {
    /// For programs that ask something in the terminal. `Process` would put
    /// them in the background, where reading from the terminal freezes them.
    public static func interactive(_ path: String, _ args: [String]) -> Int32 {
        var pid: pid_t = 0, status: Int32 = 0
        var arguments = ([path] + args).map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        guard posix_spawn(&pid, path, nil, nil, &arguments, environ) == 0 else { return -1 }
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        return status == 0 ? 0 : 1
    }

    /// For programs that leave something running: waiting for the end of their
    /// output would mean waiting for that too.
    public static func launch(_ path: String, _ args: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        (process.standardInput, process.standardOutput, process.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, FileHandle.nullDevice)
        guard (try? process.run()) != nil else { return }
        process.waitUntilExit()
    }

    /// Runs a program and waits for it. No shell is involved.
    @discardableResult
    public static func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
