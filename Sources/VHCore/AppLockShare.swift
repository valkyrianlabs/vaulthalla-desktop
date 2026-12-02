public import Foundation

/// What the app tells the bundled MCP bridge about its lock: `app-lock.json` next to the node registry, beside
/// ``AgentAccess``'s file, where the bridge already reads its configuration. It holds a boolean and a timestamp, nothing
/// secret: whether AI apps are paused because Vaulthalla Desktop is locked ("Pause AI apps while Vaulthalla is
/// locked", Settings ▸ Security), and since when.
///
/// ```json
/// {"version": 1, "agentsPaused": true, "since": "2026-12-02T10:00:00Z"}
/// ```
/// The app writes it (atomically) whenever the answer changes and removes it while the pause or the app lock is off.
/// The bridge reads it on every tool call. A missing, unreadable or newer file means "not paused": a bridge that can't
/// read the state behaves as it did before the switch existed.
public struct AppLockShare: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let fileName = "app-lock.json"

    public var version: Int = Self.currentVersion
    /// True while the app is locked with "Pause AI apps while Vaulthalla is locked" on.
    public var agentsPaused: Bool
    /// When `agentsPaused` last changed.
    public var since: Date

    public init(agentsPaused: Bool, since: Date = Date()) {
        self.agentsPaused = agentsPaused
        self.since = since
    }

    /// The file beside a registry (`nodes.json`).
    public static func fileURL(besideRegistry registry: URL) -> URL {
        registry.deletingLastPathComponent().appending(path: fileName, directoryHint: .notDirectory)
    }

    /// Whether AI apps are paused now, by the file at `url`. Anything but a readable version-1 file that says so is
    /// "no".
    public static func agentsPaused(at url: URL) -> Bool {
        load(from: url)?.agentsPaused == true
    }

    /// The file's contents, or nil when it is missing, unreadable or from a newer Vaulthalla.
    public static func load(from url: URL) -> AppLockShare? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let share = try? decoder.decode(AppLockShare.self, from: data),
              share.version == currentVersion else { return nil }
        return share
    }

    /// Writes the file durably and atomically (a new file renamed over the old one).
    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try RegistryMigration.writeDurably(try encoder.encode(self) + Data([0x0A]), to: url)
    }

    /// Removes the file (nothing paused); a file already gone is fine.
    public static func remove(at url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
        }
    }
}
