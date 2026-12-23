public import VHTransport

/// Why the server refused something about a vault's buckets, in plain words with what to do about it. A code without
/// words here keeps the server's own sentence.
public struct BucketRefusal: Hashable, Sendable {
    /// Where in Vault Settings it can be put right.
    public enum Place: Hashable, Sendable {
        case sync, recovery

        public var action: String {
            switch self {
            case .sync: "Open Sync Settings"
            case .recovery: "Open Recovery Settings"
            }
        }
    }

    public var text: String
    /// What only the server's own terminal offers.
    public var command: String?
    public var place: Place?
    /// The server's sentence says more than these words can (what the provider answered): show it too.
    public var keepsServerWords = false

    init(_ text: String, command: String? = nil, place: Place? = nil, keepsServerWords: Bool = false) {
        self.text = text
        self.command = command
        self.place = place
        self.keepsServerWords = keepsServerWords
    }

    public init?(_ error: WsError, vaultID: Int64) {
        guard let code = error.code else { return nil }
        self.init(code: code, vaultID: vaultID)
    }

    static let notEncrypted = BucketRefusal(
        "Only an encrypted vault can be in several buckets. This one stores its files in the bucket unencrypted.")

    /// Codes every command may answer. Their sentence is the server's, which names what it is about.
    static let generalCodes: Set<String> = ["denied", "invalid", "not_found", "conflict", "unauthorized", "no_remote",
                                            "recovery_cooldown"]

    public init?(code: String, vaultID: Int64) {
        switch code {
        // The vault can't have several buckets, or not now.
        case "layout_not_opaque":
            self.init("This vault still uses an older layout that names files in the bucket. Convert it on the server first, then it can have more buckets:",
                      command: "vh vault migrate-layout \(vaultID)")
        case "too_many_remotes":
            self.init("A vault can be in \(BucketText.maxBuckets) buckets at most. Remove one first.")
        case "mirror_not_local":
            self.init(MirrorPolicyRule.text, place: .sync)
        case "key_rotation_running":
            self.init("The vault's key is being changed. Try again when that has finished.")
        case "key_salvage_running":
            self.init("The vault's keys are being repaired. Try again when that has finished.")
        case "layout_migration_running":
            self.init("The vault's files are being converted in the bucket. Try again when that has finished.")
        case "attach_running":
            self.init("The vault is still moving to its first bucket. Try again when that has finished.")
        case "detach_running":
            self.init("A bucket is being removed from this vault. Try again when that has finished.")
        case "vault_replicated":
            self.init("Other servers use this vault's bucket too. Only a vault that this server alone writes can have several buckets.")
        case "event_sync_active":
            self.init("Turn off event-driven sync first. It works with one bucket only.",
                      command: "vh upstream events disable \(vaultID)")
        case "provider_versioning":
            self.init("This vault keeps earlier versions of files in its bucket. That works with one bucket only. Choose local snapshots, or turn recovery off, first.",
                      place: .recovery)
        case "version_backlog":
            self.init("Earlier versions of files are still being sent to the bucket. Try again after the next sync.")
        case "managed_storage":
            self.init("This vault is in managed storage, which decides where it is kept.")
        case "read_grants":
            self.init("Someone else may read this vault's bucket directly. Take those read grants back first:",
                      command: "vh vault read-grant list --vault \(vaultID)")
        case "sync_conflicts_open":
            self.init("Some files have open sync conflicts. Decide them first, under Sync Conflicts.")
        // The bucket isn't one the vault can have.
        case "bucket_in_use":
            self.init("A vault uses this bucket already. Choose another, empty one.")
        case "bucket_not_empty":
            self.init("This bucket isn't empty. Choose an empty one. Deleted files that the provider still keeps count too.")
        case "bucket_holds_this_vault":
            self.init("This bucket holds a copy of this vault already. It can't be connected again yet. Nothing in it was changed. Choose an empty bucket.")
        case "bucket_protected":
            self.init("This bucket is protected. Vaulthalla won't use it. Choose another one.")
        case "bucket_listing_failed":
            self.init("The bucket can't be read with this credential. Check the bucket's name and what the credential may do.",
                      keepsServerWords: true)
        case "bucket_probe_failed":
            self.init("The bucket didn't pass a write test. Check that the credential may write and delete there.",
                      keepsServerWords: true)
        case "bucket_capability_insufficient":
            self.init("This provider can't hold the vault's index safely. Turn on versioning for the bucket, or choose another provider.",
                      keepsServerWords: true)
        // Removing and changing one.
        case "last_remote":
            self.init("This is the vault's only bucket now, so it can't be removed here. \(BucketRemovalText.lastBucket)")
        case "several_remotes_unsupported":
            self.init("This vault is in several buckets. That works with one bucket only. Remove the others first.")
        case "remote_required":
            self.init("This vault is in several buckets now. Close this and choose the one you mean.")
        case "remote_not_found":
            self.init("That bucket isn't part of the vault any more. Nothing was changed.")
        case "only_copy":
            self.init("Something is only in this bucket. Look at the report again: it has changed.")
        case "only_archived_copies":
            self.init("Some files would be left only as archived copies. Look at the report again: it has changed.")
        case "fetch_no_space":
            self.init("The files that are only in this bucket don't fit on the server. Free some space there or raise the vault's quota.")
        case "step_up_required":
            self.init("This needs your approval, and it wasn't given. Nothing was changed. Try again to be asked once more.")
        default:
            return nil
        }
    }
}
