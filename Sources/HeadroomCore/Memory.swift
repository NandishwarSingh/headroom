import Darwin
import Foundation

public struct Memory {
    public enum Pressure: Int, Comparable {
        case normal = 1, warning = 2, critical = 4
        public static func < (a: Pressure, b: Pressure) -> Bool { a.rawValue < b.rawValue }
    }

    public var total: UInt64
    public var wired: UInt64
    /// RAM the compressor is using to hold squeezed pages.
    public var compressor: UInt64
    public var swapUsed: UInt64
    public var kernelPressure: Pressure

    public init(total: UInt64, wired: UInt64, compressor: UInt64, swapUsed: UInt64, kernelPressure: Pressure) {
        (self.total, self.wired, self.compressor) = (total, wired, compressor)
        (self.swapUsed, self.kernelPressure) = (swapUsed, kernelPressure)
    }

    /// The kernel's own pressure level can stay calm while the compressor
    /// fills up, and a full compressor is what makes macOS kill things. On
    /// 21 Dec 2026 it held 68% of RAM when 106 processes were killed.
    public var pressure: Pressure {
        let share = Double(compressor) / Double(total)
        if kernelPressure == .critical || share >= 0.55 { return .critical }
        if kernelPressure == .warning || share >= 0.40 { return .warning }
        return .normal
    }

    /// The numbers behind the decision, for the log.
    public var detail: String { "kernel level \(kernelPressure.rawValue), compressor \(compressor * 100 / total)% of RAM, swap \(gigabytes(swapUsed))" }

    public static func now() -> Memory {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        withUnsafeMutablePointer(to: &stats) {
            _ = $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        let page = UInt64(sysconf(_SC_PAGESIZE))
        return Memory(
            total: ProcessInfo.processInfo.physicalMemory, wired: UInt64(stats.wire_count) * page,
            compressor: UInt64(stats.compressor_page_count) * page,
            swapUsed: sysctlValue("vm.swapusage", xsw_usage()).xsu_used,
            kernelPressure: Pressure(rawValue: Int(sysctlValue("kern.memorystatus_vm_pressure_level", Int32(1)))) ?? .normal)
    }

    public static func bootTime() -> Date {
        Date(timeIntervalSince1970: Double(sysctlValue("kern.boottime", timeval()).tv_sec))
    }

    static func sysctlValue<T: BitwiseCopyable>(_ name: String, _ initial: T) -> T {
        var value = initial, size = MemoryLayout<T>.size
        withUnsafeMutableBytes(of: &value) { _ = sysctlbyname(name, $0.baseAddress, &size, nil, 0) }
        return value
    }
}

public func gigabytes(_ bytes: UInt64) -> String {
    bytes < 1_000_000_000 ? "\(bytes / 1_000_000) MB" : String(format: "%.1f GB", Double(bytes) / 1e9)
}

/// macOS loses about 1 KB of kernel memory each time one `#!` script starts
/// another, and only a restart gives it back. The blocks sit in the
/// data.kalloc.1024 zone, which zprint can count without admin rights.
public enum Leak {
    public struct Sample: Codable, Equatable {
        public var at: Date
        public var bytes: UInt64
        public init(at: Date, bytes: UInt64) { (self.at, self.bytes) = (at, bytes) }
    }

    public static func measure() -> UInt64? { parse(Shell.run("/usr/bin/zprint", []).output) }

    static func parse(_ zprint: String) -> UInt64? {
        for line in zprint.split(separator: "\n") {
            let fields = line.split(separator: " ")
            if fields.count > 6, fields[0] == "data.kalloc.1024", let blocks = UInt64(fields[6]) { return blocks * 1024 }
        }
        return nil
    }

    /// Bytes a day, from the samples since the last restart. Until there is a
    /// day of them, the average since the restart.
    public static func perDay(_ samples: [Sample], boot: Date) -> Double? {
        let recent = samples.filter { $0.at > boot }
        guard let last = recent.last else { return nil }
        let first = recent.first!, span = last.at.timeIntervalSince(first.at)
        if span >= 86_400 { return (Double(last.bytes) - Double(first.bytes)) / span * 86_400 }
        let uptime = last.at.timeIntervalSince(boot)
        return uptime > 3600 ? Double(last.bytes) / uptime * 86_400 : nil
    }
}
