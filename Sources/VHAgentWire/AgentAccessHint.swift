import Foundation

/// Which AI apps have access to any vault this Mac holds: `clients.json` beside the app's socket, written by the app
/// whenever grants change, so a bridge can list This Mac (as not reachable) while the app is closed. Only a hint: it
/// grants nothing, and editing it shows This Mac in a list, nothing more; every request is decided by the app.
///
/// ```json
/// {"version": 1, "clients": ["claude-code"]}
/// ```
public enum AgentAccessHint {
    public static let fileName = "clients.json"

    struct File: Codable {
        var version: Int
        var clients: [String]
    }

    public static func read(in location: AgentSocketLocation) -> Set<String> {
        let url = location.directory.appending(path: fileName)
        guard let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data),
              file.version == 1
        else { return [] }
        return Set(file.clients)
    }

    /// Writes it atomically in the socket's folder (made this user's alone first).
    public static func write(_ clients: [String], in location: AgentSocketLocation) throws {
        try AgentSocket.secureDirectory(location.directory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(File(version: 1, clients: clients.sorted()))
        try data.write(to: location.directory.appending(path: fileName), options: [.atomic])
    }
}
