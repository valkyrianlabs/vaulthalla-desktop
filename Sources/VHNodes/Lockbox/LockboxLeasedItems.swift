import Foundation
public import VHVaultKeys

extension LockboxKeyStore {
    /// The account's items as the credential owner writes them (design/architecture.md §3, "Credential ownership"):
    /// a process without the lease reads lockbox keys but can't keep or remove one, so a create there is revoked
    /// rather than left with a link nobody can open.
    public init(leased: LeasedAccountItems) {
        self.init(items: LeasedLockboxItems(leased: leased))
    }
}

struct LeasedLockboxItems: AccountItemStore {
    let leased: LeasedAccountItems

    func read(_ name: String) throws -> Data? { try leased.read(name) }
    func write(_ name: String, _ data: Data) throws { try leased.write(name, data, operation: "keep a lockbox key") }
    func delete(_ name: String) throws { try leased.delete(name, operation: "remove a lockbox key") }
}
