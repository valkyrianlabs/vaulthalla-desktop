public import Foundation
import VHCore

/// The File Provider service a Desktop-held vault's extension vends while Finder shows the vault (design/lite-node.md,
/// "Vaults shown in Finder"): the app sends ``EngineRequest``s it has already decided, the extension runs them on the
/// engine it holds (``EngineOps``, the code the app runs on its own engine) and answers. One engine per vault stays
/// true: the app never opens the state file the extension holds, and nothing reads the vault's files through their
/// paths on this Mac, so no link is ever followed and nothing outside the vault is reached.
///
/// The extension accepts only the app (its signature, by `NSXPCConnection.setCodeSigningRequirement`); the app accepts
/// only the extension the same way.
public enum VaultEngineService {
    /// The service's name (`NSFileProviderServiceName`).
    public static let name = "sh.vaulthalla.app.vault-engine"
    /// The extension's code identifier, for the app's requirement on it.
    public static let extensionIdentifier = "sh.vaulthalla.app.fileprovider"

    /// The app's code identifier, for the extension's requirement on it.
    public static let appIdentifier = "sh.vaulthalla.app"

    /// The code requirement a peer must meet: `identifier` signed by this process's team, read from its App Group
    /// (`<TEAM>.sh.vaulthalla.app`). nil in a build without the group (unsigned): a release build then refuses every
    /// connection, a DEBUG build accepts one without a requirement.
    public static func requirement(for identifier: String) -> String? {
        guard let group = AppGroup.entitledIdentifier() else { return nil }
        let team = String(group.prefix(10))
        guard team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { return nil }
        return "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }

    /// The interface both sides set on the connection.
    public static func interface() -> NSXPCInterface { NSXPCInterface(with: (any VaultEngineXPC).self) }

    /// An answer as it crosses: the engine's answer or why it wasn't done.
    public static func encode(_ outcome: Result<EngineAnswer, EngineOpFailure>) -> Data {
        let wire: Wire = switch outcome {
        case .success(let answer): Wire(answer: answer, failure: nil)
        case .failure(let failure): Wire(answer: nil, failure: failure)
        }
        return (try? PropertyListEncoder.binary.encode(wire)) ?? Data()
    }

    public static func decode(_ data: Data) -> Result<EngineAnswer, EngineOpFailure> {
        guard let wire = try? PropertyListDecoder().decode(Wire.self, from: data) else {
            return .failure(.unavailable("Finder's side of this vault answered something Vaulthalla can't read."))
        }
        if let answer = wire.answer { return .success(answer) }
        return .failure(wire.failure ?? .unavailable("Finder's side of this vault didn't answer."))
    }

    public static func encode(_ request: EngineRequest) -> Data { (try? PropertyListEncoder.binary.encode(request)) ?? Data() }

    public static func decodeRequest(_ data: Data) -> EngineRequest? { try? PropertyListDecoder().decode(EngineRequest.self, from: data) }

    struct Wire: Codable {
        var answer: EngineAnswer?
        var failure: EngineOpFailure?
    }

    /// Runs an encoded request on `vault` (the extension's), off the caller: what the extension's exported object does.
    public static func serve(_ request: Data, on vault: Vault?) async -> (data: Data, changed: Bool) {
        guard let request = decodeRequest(request) else {
            return (encode(.failure(.unavailable("The request couldn't be read."))), false)
        }
        guard let vault else {
            return (encode(.failure(.unavailable("Finder's side of this vault isn't open yet. Try again in a moment."))), false)
        }
        let outcome: Result<EngineAnswer, EngineOpFailure>
        do {
            outcome = try await vault.perform { v throws(VaultError) in
                do throws(EngineOpFailure) { return .success(try EngineOps.run(request, on: v)) } catch { return .failure(error) }
            }
        } catch {
            outcome = .failure(EngineOpFailure(error))
        }
        let changed = request.isChange && (try? outcome.get()) != nil
        return (encode(outcome), changed)
    }
}

extension EngineRequest {
    /// Whether it changes the vault.
    public var isChange: Bool {
        switch self {
        case .position, .snapshot, .read: false
        case .write, .mkdir, .rename, .move, .copyFile, .trash, .discard: true
        }
    }
}

/// The XPC interface: one call, a request and its answer as bytes (``VaultEngineService``'s encoding).
@objc public protocol VaultEngineXPC {
    func perform(_ request: Data, reply: @escaping @Sendable (Data) -> Void)
}

extension PropertyListEncoder {
    static var binary: PropertyListEncoder {
        let e = PropertyListEncoder()
        e.outputFormat = .binary
        return e
    }
}
