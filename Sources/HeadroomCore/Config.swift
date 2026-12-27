import Foundation

/// Settings from ~/.config/headroom/config.json. Every one has a default, so the file is optional.
public struct Config: Codable, Equatable {
    public var restartEveryDays = 7
    /// The restart happens between these times of night, when nothing is going on.
    public var restartFrom = "04:30"
    public var restartUntil = "06:30"
    public var automaticRestart = true
    /// Restart sooner than planned once macOS has lost this much.
    public var leakLimitGB = 4.0
    public var wifiHosts = ["phc.prontonetworks.com"]

    public static var path = NSHomeDirectory() + "/.config/headroom/config.json"
    public init() {}

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self), base = Config()
        restartEveryDays = try box.decodeIfPresent(Int.self, forKey: .restartEveryDays) ?? base.restartEveryDays
        restartFrom = try box.decodeIfPresent(String.self, forKey: .restartFrom) ?? base.restartFrom
        restartUntil = try box.decodeIfPresent(String.self, forKey: .restartUntil) ?? base.restartUntil
        automaticRestart = try box.decodeIfPresent(Bool.self, forKey: .automaticRestart) ?? base.automaticRestart
        leakLimitGB = try box.decodeIfPresent(Double.self, forKey: .leakLimitGB) ?? base.leakLimitGB
        wifiHosts = try box.decodeIfPresent([String].self, forKey: .wifiHosts) ?? base.wifiHosts
    }

    public static func load() throws -> Config {
        guard let data = FileManager.default.contents(atPath: path) else { return Config() }
        return try JSONDecoder().decode(Config.self, from: data)
    }
}
