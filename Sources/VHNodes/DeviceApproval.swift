public import CryptoKit
public import Foundation
public import LocalAuthentication
public import Security
public import VHContract
public import VHTransport

/// This Mac's **approval key** for one node (server #361, docs/reference/device-approvals.md): a second P-256 key,
/// in the Secure Enclave, every signature asking for Touch ID or the Mac's password. It answers a command's
/// `step_up_required` for the families the server lets it (`keys`, `device.trust`): `cloud.key.confirm`,
/// `vault.keys.recipients.add`, `vault.remote.attach` and the like. CryptoKit signs; the payload is the server's and is
/// checked byte for byte against what this Mac knows before anything is signed.
public protocol ApprovalSigner: Sendable {
    /// The key's SubjectPublicKeyInfo (91 bytes of DER).
    var publicKeySPKI: Data { get }
    /// ECDSA P-256 over SHA-256 of `payload`, DER. May ask for Touch ID.
    func sign(_ payload: Data) throws -> Data
}

/// What an approval key's signature asks the person for, fixed when the key is made (its access control).
///
/// Per the macOS SDK's `SecAccessControl.h`, `kSecAccessControlUserPresence` is "biometry or Passcode": no Apple Watch.
/// Watch approval (the side-button double-click) is `kSecAccessControlCompanion` ("Paired companion device", which
/// replaced the deprecated `kSecAccessControlWatch`), joined with `kSecAccessControlOr` ("at least one of them must be
/// satisfied") to `BiometryAny` and `DevicePasscode`. Keys made before this have `.userPresence` and keep working as
/// they are: Touch ID or the password. Only the signature ever reaches the node, never which of these was used.
public enum ApprovalKeyPrompt: String, Codable, Hashable, Sendable, CaseIterable {
    /// Touch ID, Apple Watch, or the Mac's password: every new key.
    case touchIDWatchOrPassword
    /// Touch ID or the Mac's password (`.userPresence`): keys made before Watch approval.
    case touchIDOrPassword
    /// No prompt: an unsigned process can't make a key with an explicit access control (development only).
    case none

    /// The flags a new key of this kind is made with; nil: no access control.
    public var accessFlags: SecAccessControlCreateFlags? {
        switch self {
        case .touchIDWatchOrPassword: [.privateKeyUsage, .biometryAny, .or, .companion, .or, .devicePasscode]
        case .touchIDOrPassword: [.privateKeyUsage, .userPresence]
        case .none: nil
        }
    }

    /// Whether the person can approve with Apple Watch.
    public var allowsWatch: Bool { self == .touchIDWatchOrPassword }

    /// What the sheet says will be asked: "Touch ID, your Apple Watch or your Mac's password".
    public var asked: String {
        switch self {
        case .touchIDWatchOrPassword: "Touch ID, your Apple Watch (double-click its side button) or your Mac's password"
        case .touchIDOrPassword: "Touch ID or your Mac's password"
        case .none: "nothing (a development build's key asks for no confirmation)"
        }
    }
}

/// A Secure Enclave approval key.
public struct EnclaveApprovalKey: ApprovalSigner {
    public let key: SecureEnclave.P256.Signing.PrivateKey
    public var publicKeySPKI: Data { key.publicKey.derRepresentation }
    public var storedRepresentation: Data { key.dataRepresentation }

    /// A new key; with `userPresence` every signature asks for Touch ID, Apple Watch or the password (a signed build
    /// only: an unsigned process can't make a key with an explicit access control).
    public static func create(userPresence: Bool) throws -> EnclaveApprovalKey {
        try create(prompt: userPresence ? .touchIDWatchOrPassword : .none)
    }

    /// A new key whose signatures ask for `prompt`.
    public static func create(prompt: ApprovalKeyPrompt) throws -> EnclaveApprovalKey {
        guard let flags = prompt.accessFlags else {
            return EnclaveApprovalKey(key: try SecureEnclave.P256.Signing.PrivateKey())
        }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                           flags, &error)
        else { throw DeviceApprovalError.keyUnavailable }
        return EnclaveApprovalKey(key: try SecureEnclave.P256.Signing.PrivateKey(accessControl: access))
    }

    public init(storedRepresentation: Data) throws {
        key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: storedRepresentation)
    }

    /// The stored key, signing with `authenticationContext`: a context that already passed a check (the app lock's
    /// unlock) answers the key's access control, so its signature asks nothing more while that context is valid.
    public init(storedRepresentation: Data, authenticationContext: LAContext) throws {
        key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: storedRepresentation,
                                                         authenticationContext: authenticationContext)
    }

    init(key: SecureEnclave.P256.Signing.PrivateKey) { self.key = key }

    public func sign(_ payload: Data) throws -> Data { try key.signature(for: payload).derRepresentation }
}

/// A software approval key (tests; Macs without a Secure Enclave).
public struct SoftwareApprovalKey: ApprovalSigner {
    public let key: P256.Signing.PrivateKey
    public init(key: P256.Signing.PrivateKey = P256.Signing.PrivateKey()) { self.key = key }
    public var publicKeySPKI: Data { key.publicKey.derRepresentation }
    public func sign(_ payload: Data) throws -> Data { try key.signature(for: payload).derRepresentation }
}

public enum DeviceApprovalError: Error, Hashable, Sendable {
    /// The node's challenge isn't for this node, server key, device, family, target or expiry.
    case payloadMismatch
    /// The node wants a console approval: a person approves in the web console with a passkey.
    case consoleApprovalRequired(WsStepUp)
    /// The console approval was denied or expired.
    case notApproved(String)
    case keyUnavailable
}

/// What this Mac knows about a paired node, which the approval payload must name.
public struct ApprovalContext: Hashable, Sendable {
    /// The node id `device.pair.status` reported (`Node.serverNodeID`).
    public var nodeID: String
    /// SHA-256 of the SPKI of the node's device listener certificate: the pin.
    public var serverSPKISHA256: Data
    /// SHA-256 of this Mac's own mTLS key SPKI (its device id).
    public var deviceSPKISHA256: Data

    public init(nodeID: String, serverSPKISHA256: Data, deviceSPKISHA256: Data) {
        self.nodeID = nodeID
        self.serverSPKISHA256 = serverSPKISHA256
        self.deviceSPKISHA256 = deviceSPKISHA256
    }
}

public enum DeviceApproval {
    /// The payload an approval key signs, byte for byte (device-approvals.md, "Challenge and signature"):
    /// "vh-device-approval-v1" 0 node_id 0 server_spki_sha256[32] approving_device_spki_sha256[32] challenge[32]
    /// family 0 target 0 UInt64BE(expires_at). nil when a field can't be written (a NUL in a text, a wrong length).
    /// The target is empty for family `identity` alone, which takes none (design/core/identity-gates.md, the server
    /// signs "" there); every other family names one.
    public static func payload(_ context: ApprovalContext, challenge: Data, family: String, target: String,
                               expiresAt: Int64) -> Data? {
        let texts = [context.nodeID, family, target]
        guard texts.allSatisfy({ !$0.utf8.contains(0) }), !context.nodeID.isEmpty, !family.isEmpty,
              target.isEmpty == (family == IdentityCheck.family),
              context.serverSPKISHA256.count == 32,
              context.deviceSPKISHA256.count == 32, challenge.count == 32, expiresAt >= 0
        else { return nil }
        var out = Data("vh-device-approval-v1".utf8)
        out.append(0)
        out.append(Data(context.nodeID.utf8))
        out.append(0)
        out.append(context.serverSPKISHA256)
        out.append(context.deviceSPKISHA256)
        out.append(challenge)
        out.append(Data(family.utf8))
        out.append(0)
        out.append(Data(target.utf8))
        out.append(0)
        withUnsafeBytes(of: UInt64(expiresAt).bigEndian) { out.append(contentsOf: $0) }
        return out
    }

    /// Answers `stepUp` with the approval key: asks for a challenge, checks the node's payload is exactly the one
    /// this Mac builds from what it knows, signs it and submits. The grant is then on this session for one use.
    public static func approve(_ stepUp: WsStepUp, signer: any ApprovalSigner, context: ApprovalContext,
                               via transport: any NodeTransport) async throws {
        guard stepUp.approvalKeyMayAnswer, let target = stepUp.target,
              let family = Ws.Device.Approval.Challenge.Payload.Family(rawValue: stepUp.family)
        else { throw DeviceApprovalError.consoleApprovalRequired(stepUp) }
        let c = try await transport.send(Ws.Device.Approval.Challenge.self, payload: .init(family: family, target: target))
        guard c.family == stepUp.family, c.target == target, let challenge = hex(c.challenge),
              let expected = payload(context, challenge: challenge, family: c.family, target: c.target, expiresAt: c.expiresAt),
              Data(base64Encoded: c.payloadB64) == expected
        else { throw DeviceApprovalError.payloadMismatch }
        let signature = try signer.sign(expected)
        _ = try await transport.send(Ws.Device.Approval.Submit.self,
                                     payload: .init(challengeID: c.challengeID, signatureB64: signature.base64EncodedString()))
    }

    /// Sends `request`; a `step_up_required` the approval key may answer is answered (one Touch ID) and the request
    /// sent once more. Any other refusal is the caller's.
    /// `expecting`, when given, must accept the refusal's target before anything is signed (else
    /// ``DeviceApprovalError/payloadMismatch``): a caller that knows what the target has to name checks it.
    public static func send<R: WsRequest>(_ request: R.Type, payload: R.Payload, signer: (any ApprovalSigner)?,
                                          context: ApprovalContext?, expecting: (@Sendable (String) -> Bool)? = nil,
                                          via transport: any NodeTransport) async throws -> R.Response {
        do {
            return try await transport.send(request, payload: payload)
        } catch .stepUpRequired(let stepUp, _) {
            if let expecting, !(stepUp.target.map(expecting) ?? false) { throw DeviceApprovalError.payloadMismatch }
            guard let signer, let context else { throw DeviceApprovalError.consoleApprovalRequired(stepUp) }
            try await approve(stepUp, signer: signer, context: context, via: transport)
            return try await transport.send(request, payload: payload)
        }
    }

    public enum Registration: Sendable, Equatable {
        case registered
        /// A person approves it in the web console with a passkey; poll ``finishRegistration(_:signer:via:)``.
        case waitingForConsole(approvalID: String)
    }

    /// Registers the approval key with the node. A node that lets this paired Mac register its first key on its own
    /// takes it at once; otherwise the answer is a `device.trust` step-up a person approves in the web console
    /// (`device.approval.request`), and once approved ``finishRegistration`` sends it again. With
    /// `requestingConsoleApproval` false that step-up is thrown as it came and no console approval is requested.
    public static func register(_ signer: any ApprovalSigner, summary: String = "Register this Mac's approval key",
                                requestingConsoleApproval: Bool = true,
                                via transport: any NodeTransport) async throws -> Registration {
        do {
            _ = try await transport.send(Ws.Device.Approval.Key.Register.self,
                                         payload: .init(publicKeySpkiB64: signer.publicKeySPKI.base64EncodedString()))
            return .registered
        } catch .stepUpRequired(let stepUp, let message) {
            guard requestingConsoleApproval else { throw WsError.stepUpRequired(stepUp, message: message) }
            let r = try await transport.send(Ws.Device.Approval.Request.self,
                                             payload: .init(family: .deviceTrust, target: stepUp.target.map { .value($0) },
                                                            summary: summary))
            return .waitingForConsole(approvalID: r.approvalID)
        }
    }

    /// Checks the console approval; approved, sends the registration again (the grant is on this session).
    public static func finishRegistration(_ approvalID: String, signer: any ApprovalSigner,
                                          via transport: any NodeTransport) async throws -> Registration {
        let s = try await transport.send(Ws.Device.Approval.Status.self, payload: .init(approvalID: approvalID))
        switch s.state {
        case "pending": return .waitingForConsole(approvalID: approvalID)
        case "approved":
            _ = try await transport.send(Ws.Device.Approval.Key.Register.self,
                                         payload: .init(publicKeySpkiB64: signer.publicKeySPKI.base64EncodedString()))
            return .registered
        default: throw DeviceApprovalError.notApproved(s.state)
        }
    }

    static func hex(_ text: String) -> Data? {
        guard text.count % 2 == 0 else { return nil }
        var out = Data()
        var i = text.startIndex
        while i < text.endIndex {
            let j = text.index(i, offsetBy: 2)
            guard let b = UInt8(text[i ..< j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        return out
    }
}

// MARK: - Replacing a key

/// Where one node's approval key lives on this Mac while ``ApprovalKeyReplacement`` moves it (the app keeps it in the
/// account's keychain items). The order is the point: the new key is staged before the node sees a signature for it,
/// takes the old key's place only once the node answered `replaced: true`, and is deleted on every other outcome, so
/// the old key stays the one in use until the node retired it.
public protocol ApprovalKeySlot {
    /// Keeps the new key's stored representation beside the key in use; nothing signs with it yet.
    func stage(_ stored: Data, prompt: ApprovalKeyPrompt) throws
    /// The staged key becomes the key in use, written in place of the old one (whose stored representation is then
    /// gone), and the stage is cleared.
    func promote() throws
    /// Deletes the staged key.
    func discardStaged() throws
}

/// A newly made approval key: what signs, what is stored, and what its signatures ask for.
public struct NewApprovalKey: Sendable {
    public var signer: any ApprovalSigner
    public var stored: Data
    public var prompt: ApprovalKeyPrompt

    public init(signer: any ApprovalSigner, stored: Data, prompt: ApprovalKeyPrompt) {
        self.signer = signer
        self.stored = stored
        self.prompt = prompt
    }
}

/// Replacing this Mac's approval key on a node with a new one, for instance one that also allows Apple Watch
/// (``ApprovalKeyPrompt``), as device-approvals.md "Replacing the approval key" says: `device.approval.key.replace`
/// with the new key alone answers a challenge whose canonical payload (family `approval_key.replace`, target
/// `device.approval.key.replace:<device row>:<current key SPKI SHA-256>:<new key SPKI SHA-256>`) is checked byte for
/// byte, with the current and the new key's hashes, before the **current** key signs it (the Touch ID, Watch or
/// password prompt); the same call with the signature answers `replaced: true`, and only then is the new key stored in
/// place of the old one.
///
/// A node without a key for this Mac (`approval_key_unavailable`) gets the new key the way a first key is registered
/// (``start(_:via:slot:)``, approved in the web console). Nothing but public keys and signatures reaches the node.
public enum ApprovalKeyReplacement {
    public static let family = Ws.Device.Approval.Key.Replace.Response.Family.approvalKeyReplace
    public static let targetPrefix = "device.approval.key.replace:"

    public enum Outcome: Hashable, Sendable {
        /// The node took the new key and it is the one in use here; the old key is gone.
        case replaced
        /// The node has no approval key for this Mac: register the new one as a first key (``start(_:via:slot:)``).
        case noCurrentKey
        /// A person approves the new key in the web console; poll ``finish(_:new:via:slot:)``.
        case waitingForConsole(approvalID: String)
        /// The node kept the old key, in its words; the new key was deleted.
        case refused(String)
        /// The signature went out but no answer came back, so the node may have taken the new key: it stays staged
        /// (never in use), and the next replacement finds out which key the node holds.
        case unconfirmed
    }

    /// The hashes a replacement's target names, as 64 lowercase hex digits each.
    struct Target: Hashable {
        var row: Int64
        var current: String
        var new: String

        init?(_ text: String) {
            guard text.hasPrefix(ApprovalKeyReplacement.targetPrefix) else { return nil }
            let parts = text.dropFirst(ApprovalKeyReplacement.targetPrefix.count).split(separator: ":",
                                                                                         omittingEmptySubsequences: false)
            guard parts.count == 3, let row = Int64(parts[0]), row > 0,
                  parts[1].count == 64, parts[2].count == 64,
                  Hex.decode(String(parts[1]), length: 32) != nil, Hex.decode(String(parts[2]), length: 32) != nil
            else { return nil }
            self.row = row
            current = parts[1].lowercased()
            new = parts[2].lowercased()
        }
    }

    static func hash(_ signer: any ApprovalSigner) -> String {
        Hex.encode(Data(SHA256.hash(data: signer.publicKeySPKI))).lowercased()
    }

    /// Replaces `current` with `new` on the node. `staged` is a key an earlier replacement left staged without an
    /// answer (``Outcome/unconfirmed``): when the node names it as this Mac's key, it is promoted and nothing is
    /// signed. Throws ``DeviceApprovalError/payloadMismatch`` before anything is signed when the node's challenge isn't
    /// exactly for this node, this Mac, the current key and the new key; the signer's own error when the prompt was
    /// cancelled (the new key is then deleted); a storage error from `slot`.
    public static func replace(current: any ApprovalSigner, with new: NewApprovalKey, staged: (any ApprovalSigner)? = nil,
                               context: ApprovalContext, via transport: any NodeTransport, slot: any ApprovalKeySlot,
                               isolation: isolated (any Actor)? = #isolation) async throws -> Outcome {
        typealias Replace = Ws.Device.Approval.Key.Replace
        let spki = new.signer.publicKeySPKI.base64EncodedString()
        let first: Replace.Response
        do {
            first = try await transport.send(Replace.self, payload: .init(publicKeySpkiB64: spki))
        } catch {
            if error.code == "approval_key_unavailable" { return .noCurrentKey }
            return .refused(error.message)
        }
        guard !first.replaced, let challengeID = first.challengeID, let challenge = first.challenge.flatMap(DeviceApproval.hex),
              let family = first.family, family == Self.family, let target = first.target,
              let names = Target(target), names.new == hash(new.signer), let expiresAt = first.expiresAt,
              let expected = DeviceApproval.payload(context, challenge: challenge, family: family, target: target,
                                                    expiresAt: expiresAt),
              first.payloadB64.flatMap({ Data(base64Encoded: $0) }) == expected
        else { throw DeviceApprovalError.payloadMismatch }
        // An earlier replacement's key the node took without this Mac hearing so: it is this Mac's key now.
        if let staged, names.current == hash(staged) {
            try slot.promote()
            return .replaced
        }
        guard names.current == hash(current) else { throw DeviceApprovalError.payloadMismatch }

        try slot.stage(new.stored, prompt: new.prompt)
        let signature: Data
        do {
            signature = try current.sign(expected)
        } catch {
            try? slot.discardStaged()
            throw error
        }
        let second: Replace.Response
        do {
            second = try await transport.send(Replace.self, payload: .init(
                publicKeySpkiB64: spki, challengeID: .value(challengeID),
                signatureB64: .value(signature.base64EncodedString())))
        } catch {
            switch error {
            case .timeout, .disconnected, .cancelled: return .unconfirmed
            default:
                try? slot.discardStaged()
                return .refused(error.message)
            }
        }
        guard second.replaced else {
            try? slot.discardStaged()
            return .refused("The node kept the current approval key.")
        }
        try slot.promote()
        return .replaced
    }

    /// A node without a key for this Mac: asks it to register `new` as a first key would be (a person approves it in
    /// the web console), storing it once registered.
    public static func start(_ new: NewApprovalKey, via transport: any NodeTransport, slot: any ApprovalKeySlot,
                             isolation: isolated (any Actor)? = #isolation) async throws -> Outcome {
        do {
            switch try await DeviceApproval.register(
                new.signer, summary: "Register this Mac's approval key (allows Apple Watch)", via: transport) {
            case .registered:
                try slot.stage(new.stored, prompt: new.prompt)
                try slot.promote()
                return .replaced
            case .waitingForConsole(let id):
                return .waitingForConsole(approvalID: id)
            }
        } catch let error as WsError {
            return .refused(error.message)
        }
    }

    /// Checks the console approval; approved, registers the key again and stores it.
    public static func finish(_ approvalID: String, new: NewApprovalKey, via transport: any NodeTransport,
                              slot: any ApprovalKeySlot, isolation: isolated (any Actor)? = #isolation) async throws -> Outcome {
        do {
            switch try await DeviceApproval.finishRegistration(approvalID, signer: new.signer, via: transport) {
            case .registered:
                try slot.stage(new.stored, prompt: new.prompt)
                try slot.promote()
                return .replaced
            case .waitingForConsole(let id):
                return .waitingForConsole(approvalID: id)
            }
        } catch let error as WsError {
            return .refused(error.message)
        }
    }
}
