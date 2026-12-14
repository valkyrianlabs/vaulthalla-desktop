public import Foundation
public import VHCore

/// The recovery kit (vaulthalla-server spec 03 §5.3; vl-keykit `kit.hpp`), the document a customer keeps to recover
/// vaults from their buckets (in the vault's 1Password item, printed, or from `vh-recovery kit create`):
///
///     {"type": "vh.recovery-kit", "v": 1, "recovery_seed": "<27 symbols>",
///      "vaults": [{"vault_uid": "<b32>", "origin": {"node_id": "…", "vault_id": 42},
///                  "attestation_public_keys": [{"key_id": 3, "public_key": "<b64>"}],
///                  "checkpoint": {"epoch": 812, "root_sha256": "<hex>", "at": "…"}}]}
///
/// Members a reader doesn't know are ignored. Reading one never stores the seed anywhere.
public struct RecoveryKit: Sendable {
    public static let type = "vh.recovery-kit"
    public static let version = 1

    public enum Failure: Error, Sendable, Equatable {
        case badKit(String)
        case unsupportedVersion
        case seed(RecoverySeed.Failure)
    }

    public struct AttestationKey: Sendable, Equatable {
        public let keyID: UInt32
        public let publicKey: Data  // Ed25519, 32 bytes
    }

    public struct Checkpoint: Sendable, Equatable {
        public let epoch: UInt64
        public let rootSHA256: String
        public let at: String?
    }

    public struct Vault: Sendable, Equatable {
        public let uid: Uid
        public let originNodeID: String?
        public let originVaultID: UInt64?
        public let attestationKeys: [AttestationKey]
        public let checkpoint: Checkpoint?
    }

    public let seed: RecoverySeed
    public let vaults: [Vault]

    public func vault(_ uid: Uid) -> Vault? { vaults.first { $0.uid == uid } }

    public init(json data: Data) throws(Failure) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw .badKit("not a JSON object")
        }
        guard root["type"] as? String == Self.type else { throw .badKit("not a recovery kit") }
        guard let v = root["v"] as? Int else { throw .badKit("no version") }
        guard v == Self.version else { throw .unsupportedVersion }
        guard let text = root["recovery_seed"] as? String else { throw .badKit("no recovery_seed") }
        do {
            seed = try RecoverySeed(text: text)
        } catch {
            throw .seed(error)
        }
        var out: [Vault] = []
        for entry in root["vaults"] as? [[String: Any]] ?? [] {
            guard let uidText = entry["vault_uid"] as? String, let uid = Uid(base32: uidText) else {
                throw .badKit("a vault without a valid vault_uid")
            }
            let origin = entry["origin"] as? [String: Any]
            var keys: [AttestationKey] = []
            for k in entry["attestation_public_keys"] as? [[String: Any]] ?? [] {
                guard let id = (k["key_id"] as? NSNumber)?.uint32Value, let b64 = k["public_key"] as? String,
                      let pk = Data(base64Encoded: b64), pk.count == 32
                else { throw .badKit("a malformed attestation public key") }
                keys.append(AttestationKey(keyID: id, publicKey: pk))
            }
            var checkpoint: Checkpoint?
            if let c = entry["checkpoint"] as? [String: Any] {
                guard let epoch = (c["epoch"] as? NSNumber)?.uint64Value, let root = c["root_sha256"] as? String
                else { throw .badKit("a malformed checkpoint") }
                checkpoint = Checkpoint(epoch: epoch, rootSHA256: root, at: c["at"] as? String)
            }
            out.append(Vault(uid: uid, originNodeID: origin?["node_id"] as? String,
                             originVaultID: (origin?["vault_id"] as? NSNumber)?.uint64Value, attestationKeys: keys,
                             checkpoint: checkpoint))
        }
        vaults = out
    }
}

// MARK: - writing a kit

extension RecoveryKit {
    /// One vault a written kit names: its uid and, when known, where it was made (the kit's `origin`).
    public struct Entry: Sendable, Equatable {
        public var uid: Uid
        public var originNodeID: String?
        public var originVaultID: UInt64?

        public init(uid: Uid, originNodeID: String? = nil, originVaultID: UInt64? = nil) {
            self.uid = uid
            self.originNodeID = originNodeID
            self.originVaultID = originVaultID
        }
    }

    /// The kit document for `seed` and `vaults`, exactly the members vl-keykit's `toJson(const Kit&)` (`kit.cpp`) writes:
    /// `type`, `v`, `recovery_seed`, and per vault `vault_uid`, `attestation_public_keys` (none: this Mac attests
    /// through its custodian's records, never in a kit) and `origin` when known; keys sorted as nlohmann writes them,
    /// two-space indents so a person can read or print it. Nothing about the format is new: ``init(json:)`` and
    /// vl-keykit's `parseKit` read it back. The bytes hold the recovery seed: they go only where the person keeps the kit
    /// (a file they save, 1Password), never a log.
    public static func document(seed: RecoverySeed, vaults: [Entry]) -> SecretBytes {
        var out: [UInt8] = []
        defer { out.withUnsafeMutableBufferPointer { $0.update(repeating: 0) } }
        func add(_ s: String) { out.append(contentsOf: Array(s.utf8)) }
        func string(_ s: String) {
            out.append(UInt8(ascii: "\""))
            for scalar in s.unicodeScalars {
                switch scalar {
                case "\"": add("\\\"")
                case "\\": add("\\\\")
                case "\n": add("\\n")
                case "\r": add("\\r")
                case "\t": add("\\t")
                case _ where scalar.value < 0x20: add(String(format: "\\u%04x", scalar.value))
                default: add(String(scalar))
                }
            }
            out.append(UInt8(ascii: "\""))
        }
        add("{\n  \"recovery_seed\": ")
        string(seed.text())
        add(",\n  \"type\": ")
        string(type)
        add(",\n  \"v\": \(version),\n  \"vaults\": [")
        for (i, v) in vaults.enumerated() {
            add(i == 0 ? "\n    {\n" : ",\n    {\n")
            add("      \"attestation_public_keys\": [],\n")
            if v.originNodeID != nil || v.originVaultID != nil {
                add("      \"origin\": {")
                var first = true
                if let node = v.originNodeID {
                    add("\n        \"node_id\": ")
                    string(node)
                    first = false
                }
                if let id = v.originVaultID { add((first ? "\n" : ",\n") + "        \"vault_id\": \(id)") }
                add("\n      },\n")
            }
            add("      \"vault_uid\": ")
            string(v.uid.base32)
            add("\n    }")
        }
        add(vaults.isEmpty ? "]\n}\n" : "\n  ]\n}\n")
        return SecretBytes(out)
    }
}
