import Foundation
import Testing

/// Every bundle that opens the device listener's HTTP lanes must ship App Transport Security relaxed for arbitrary
/// hosts. Nodes are reached by any host name a person pairs and present self-signed device certificates that the lanes
/// trust by their pinned key (LaneTrustTests); ATS would run the system's trust evaluation first and refuse every node
/// added by host name (NSURLErrorDomain -1200, "ATS failed system trust"). Fixed first-party HTTPS hosts stay under
/// ATS's defaults as strict exception domains.
///
/// Read from the sources: Package.swift says which modules reach VHTransport, the Xcode project which targets link
/// them and which Info.plist each target's configurations use.
///
/// Worth: catches a shipped bundle whose ATS settings would refuse every node added by host name.
@Suite struct AppTransportSecurityTests {
    static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    /// Keys that make ATS ignore NSAllowsArbitraryLoads when present.
    static let neutralizing = ["NSAllowsArbitraryLoadsInWebContent", "NSAllowsArbitraryLoadsForMedia", "NSAllowsLocalNetworking"]

    /// The fixed first-party hosts the app's own code reaches over HTTPS: the Sparkle feed (and GitHub's release-asset
    /// host it redirects downloads to) and Vaulthalla Cloud.
    static func firstPartyHosts() throws -> Set<String> {
        let app = try plist("App/Info.plist")
        var hosts: Set<String> = ["objects.githubusercontent.com", "release-assets.githubusercontent.com"]
        if let feed = app["SUFeedURL"] as? String, let host = URL(string: feed)?.host() { hosts.insert(host) }
        let portal = try String(contentsOf: root.appending(path: "Sources/VHCloud/CloudPortal.swift"), encoding: .utf8)
        for match in portal.matches(of: #/"https://([a-z0-9.-]+)"/#) { hosts.insert(String(match.output.1)) }
        return hosts
    }

    static func plist(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: root.appending(path: path))
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    /// Package targets that are VHTransport or depend on it, transitively.
    static func laneModules() throws -> Set<String> {
        let manifest = try String(contentsOf: root.appending(path: "Package.swift"), encoding: .utf8)
        var deps: [String: [String]] = [:]
        for m in manifest.matches(of: #/\.(?:target|executableTarget)\(\s*name:\s*"([\w-]+)"(?:,\s*dependencies:\s*\[([^\]]*)\])?/#) {
            let list = m.output.2.map(String.init) ?? ""
            deps[String(m.output.1)] = list.matches(of: #/"([\w-]+)"/#).map { String($0.output.1) }
        }
        func reaches(_ target: String, _ seen: inout Set<String>) -> Bool {
            if target == "VHTransport" { return true }
            guard seen.insert(target).inserted else { return false }
            return (deps[target] ?? []).contains { reaches($0, &seen) }
        }
        return Set(deps.keys.filter { var seen: Set<String> = []; return reaches($0, &seen) })
    }

    /// Xcode targets linking a lane module, with the Info.plist paths (relative to App/) of their configurations.
    static func laneTargets() throws -> [String: Set<String>] {
        let project = try String(contentsOf: root.appending(path: "App/Vaulthalla.xcodeproj/project.pbxproj"),
                                 encoding: .utf8)
        let modules = try laneModules()
        var result: [String: Set<String>] = [:]
        for target in project.matches(of: #/\w{24} /\* ([^*]+) \*/ = \{\s*isa = PBXNativeTarget;([\s\S]*?)\n\t\t\};/#) {
            let body = String(target.output.2)
            let products = body.firstMatch(of: #/packageProductDependencies = \(([\s\S]*?)\);/#)
                .map { String($0.output.1).matches(of: #/\/\* ([\w-]+) \*\//#).map { String($0.output.1) } } ?? []
            guard !modules.isDisjoint(with: products),
                  let list = body.firstMatch(of: #/buildConfigurationList = (\w{24})/#)?.output.1
            else { continue }
            let configurations = try #require(project.firstMatch(
                of: try Regex("\(list) /\\* [^*]+ \\*/ = \\{\\s*isa = XCConfigurationList;\\s*buildConfigurations = \\(([\\s\\S]*?)\\);")))
            var plists: Set<String> = []
            for id in String(configurations.output[1].substring!).matches(of: #/\w{24}/#) {
                let configuration = try #require(project.firstMatch(
                    of: try Regex("\(id.output) /\\* [^*]+ \\*/ = \\{\\s*isa = XCBuildConfiguration;([\\s\\S]*?)\\n\\t\\t\\};")))
                let settings = String(configuration.output[1].substring!)
                let file = try #require(settings.firstMatch(of: #/\bINFOPLIST_FILE = "?([^";]+)"?;/#),
                                        "\(target.output.1) has no INFOPLIST_FILE")
                plists.insert(String(file.output.1))
            }
            result[String(target.output.1)] = plists
        }
        return result
    }

    @Test func everyBundleThatOpensLanesAllowsArbitraryHostsAndKeepsFirstPartyHostsStrict() throws {
        let targets = try Self.laneTargets()
        // The parse found what is known to open lanes: the app, the MCP helper and the File Provider extension.
        #expect(Set(targets.keys).isSuperset(of: ["Vaulthalla", "vaulthalla-mcp", "VaulthallaFileProvider"]))
        let firstParty = try Self.firstPartyHosts()
        #expect(firstParty.contains("github.com") && firstParty.contains("api.vaulthalla.cloud"))

        var dictionaries: [String: NSDictionary] = [:]
        for (target, plists) in targets {
            for path in plists {
                let info = try Self.plist("App/\(path)")
                let ats = try #require(info["NSAppTransportSecurity"] as? [String: Any],
                                       "\(target) (\(path)) ships without NSAppTransportSecurity")
                #expect(ats["NSAllowsArbitraryLoads"] as? Bool == true, "\(path): NSAllowsArbitraryLoads")
                for key in Self.neutralizing {
                    #expect(ats[key] == nil, "\(path): \(key) would make ATS ignore NSAllowsArbitraryLoads")
                }
                let exceptions = ats["NSExceptionDomains"] as? [String: [String: Any]] ?? [:]
                for (domain, settings) in exceptions {
                    #expect(settings["NSExceptionAllowsInsecureHTTPLoads"] as? Bool != true, "\(path): \(domain) allows http")
                    #expect(settings["NSExceptionRequiresForwardSecrecy"] as? Bool != false, "\(path): \(domain) drops PFS")
                    let tls = settings["NSExceptionMinimumTLSVersion"] as? String
                    #expect(tls == nil || tls == "TLSv1.2" || tls == "TLSv1.3", "\(path): \(domain) lowers the TLS floor")
                    #expect(!settings.keys.contains { $0.hasPrefix("NSThirdParty") }, "\(path): \(domain) relaxes third-party")
                }
                for host in firstParty {
                    let covered = exceptions.contains { domain, settings in
                        host == domain || (host.hasSuffix("." + domain) && settings["NSIncludesSubdomains"] as? Bool == true)
                    }
                    #expect(covered, "\(path): \(host) isn't kept under ATS")
                }
                dictionaries[path] = ats as NSDictionary
            }
        }
        // One policy everywhere, so a bundle can't drift.
        #expect(Set(dictionaries.values).count == 1)
    }
}
