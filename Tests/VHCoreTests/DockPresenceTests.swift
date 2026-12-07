import Foundation
import Testing

@Suite struct DockPresenceTests {
    /// A background launch and a soft close both use AppKit's regular app policy. Guard the app bundle and the
    /// Swift entry points without running the app or registering its Finder extension.
    @Test func theMainAppKeepsMacOSDefaultDockPresence() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let app = root.appending(path: "App")
        let data = try Data(contentsOf: app.appending(path: "Info.plist"))
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["LSUIElement"] as? Bool != true)
        #expect(plist["LSBackgroundOnly"] as? Bool != true)

        let sources = try #require(FileManager.default.enumerator(at: app.appending(path: "Vaulthalla"),
                                                                 includingPropertiesForKeys: nil))
        for case let source as URL in sources where source.pathExtension == "swift" {
            let code = try String(contentsOf: source, encoding: .utf8)
            #expect(!code.contains("setActivationPolicy"), "\(source.lastPathComponent) changes Dock presence")
        }
    }
}
