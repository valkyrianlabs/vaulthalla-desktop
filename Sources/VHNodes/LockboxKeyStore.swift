public import Foundation
public import VHCore
public import VHLockbox
public import VHVaultKeys

/// What this Mac keeps for one lockbox it opens (`device` opener): the key (its kind and stored representation: a
/// Secure Enclave handle, or a software key's scalar), its 65-byte public key, and the template text exactly as it was
/// created, so an envelope is checked against what this Mac asked rather than what the node serves. Never an answer.
extension LockboxKeyKind {
    /// How the lockbox inspector names where this Mac keeps the key. A software key is what a Mac without a Secure
    /// Enclave gets, and the person should know (as with a device key, ``KeyBackend/displayName``).
    public var displayName: String {
        switch self {
        case .secureEnclave: "Secure Enclave"
        case .software: "Software key (no Secure Enclave)"
        }
    }
}

public struct LockboxKeyItem: Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    public let nodeID: NodeID
    public let lockboxID: String
    public let kind: LockboxKeyKind
    public let storedRepresentation: Data
    public let publicKey: Data
    public let template: String

    public init(nodeID: NodeID, lockboxID: String, kind: LockboxKeyKind, storedRepresentation: Data, publicKey: Data,
                template: String) {
        self.nodeID = nodeID
        self.lockboxID = lockboxID
        self.kind = kind
        self.storedRepresentation = storedRepresentation
        self.publicKey = publicKey
        self.template = template
    }

    public var description: String { "LockboxKeyItem(\(nodeID.rawValue), \(lockboxID), \(kind.rawValue), redacted)" }
    public var customMirror: Mirror { Mirror(self, children: ["nodeID": nodeID, "lockboxID": lockboxID, "kind": kind]) }
}

/// Lockbox keys in the account's keychain items (`AccountItemStore`): one item per lockbox, named by node id and
/// lockbox id, plus a per-node index of the lockbox ids that have one (the store can't enumerate), which reconciling
/// walks. The items live in the app-only group, this device only.
public struct LockboxKeyStore: Sendable {
    public enum Failure: Error, Sendable, Equatable {
        /// A lockbox id that isn't a UUID: refused before it names an item.
        case badLockboxID
        /// An item or the index that doesn't decode.
        case corrupt(String)
        /// The item store refused.
        case store(String)
    }

    public let items: any AccountItemStore

    public init(items: any AccountItemStore) {
        self.items = items
    }

    public static func itemName(node: NodeID, lockbox: String) -> String { "lockbox.key.\(node.rawValue).\(lockbox)" }
    public static func indexName(node: NodeID) -> String { "lockbox.index.\(node.rawValue)" }

    private struct Record: Codable {
        var v = 1
        var node: String
        var lockbox: String
        var kind: LockboxKeyKind
        var stored: Data
        var publicKey: Data
        var template: String

        enum CodingKeys: String, CodingKey {
            case v, node, lockbox, kind, stored, template
            case publicKey = "public_key"
        }
    }

    private static func checkID(_ lockbox: String) throws(Failure) {
        guard UUID(uuidString: lockbox) != nil else { throw .badLockboxID }
    }

    /// The item for a lockbox; nil when this Mac has none (not its lockbox, or finished).
    public func read(node: NodeID, lockbox: String) throws(Failure) -> LockboxKeyItem? {
        try Self.checkID(lockbox)
        let data: Data?
        do {
            data = try items.read(Self.itemName(node: node, lockbox: lockbox))
        } catch {
            throw .store("\(error)")
        }
        guard var data else { return nil }
        defer { data.resetBytes(in: 0..<data.count) }
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.v == 1,
              record.node == node.rawValue, record.lockbox == lockbox
        else { throw .corrupt(Self.itemName(node: node, lockbox: lockbox)) }
        return LockboxKeyItem(nodeID: node, lockboxID: lockbox, kind: record.kind,
                              storedRepresentation: record.stored, publicKey: record.publicKey,
                              template: record.template)
    }

    /// Writes the item, then adds it to the node's index; when the index can't be written the item is removed again.
    public func save(_ item: LockboxKeyItem) throws(Failure) {
        try Self.checkID(item.lockboxID)
        let name = Self.itemName(node: item.nodeID, lockbox: item.lockboxID)
        let record = Record(node: item.nodeID.rawValue, lockbox: item.lockboxID, kind: item.kind,
                            stored: item.storedRepresentation, publicKey: item.publicKey, template: item.template)
        var data: Data
        do {
            data = try JSONEncoder().encode(record)
        } catch {
            throw .corrupt(name)
        }
        defer { data.resetBytes(in: 0..<data.count) }
        do {
            try items.write(name, data)
        } catch {
            throw .store("\(error)")
        }
        do {
            var ids = try lockboxIDs(node: item.nodeID)
            if !ids.contains(item.lockboxID) {
                ids.append(item.lockboxID)
                try writeIndex(ids, node: item.nodeID)
            }
        } catch {
            try? items.delete(name)
            throw error
        }
    }

    /// Removes the item and its index entry. Removing the item is what matters (an enclave key goes with its handle);
    /// a stale index entry is harmless and the next removal or reconcile drops it.
    public func remove(node: NodeID, lockbox: String) throws(Failure) {
        try Self.checkID(lockbox)
        do {
            try items.delete(Self.itemName(node: node, lockbox: lockbox))
        } catch {
            throw .store("\(error)")
        }
        let ids = try lockboxIDs(node: node)
        if ids.contains(lockbox) { try writeIndex(ids.filter { $0 != lockbox }, node: node) }
    }

    /// The lockbox ids with an item on `node`, as the index lists them.
    public func lockboxIDs(node: NodeID) throws(Failure) -> [String] {
        let data: Data?
        do {
            data = try items.read(Self.indexName(node: node))
        } catch {
            throw .store("\(error)")
        }
        guard let data else { return [] }
        guard let ids = try? JSONDecoder().decode([String].self, from: data) else {
            throw .corrupt(Self.indexName(node: node))
        }
        return ids
    }

    private func writeIndex(_ ids: [String], node: NodeID) throws(Failure) {
        do {
            if ids.isEmpty {
                try items.delete(Self.indexName(node: node))
            } else {
                try items.write(Self.indexName(node: node), try JSONEncoder().encode(ids))
            }
        } catch {
            throw .store("\(error)")
        }
    }
}
