import Foundation

/// The console's sentences for opaque copies (the web console's `web/src/features/mirrors/opaque/copy.ts`, server
/// after #554 slice H and the terms settled by #555, design/encryption/04-opaque-vaults.md §2), word for word: a vault
/// offered to a linked server, which holds it as ciphertext only. Recovering from a copy and claiming a kept one are the
/// server's command line, never this app's.
public enum OpaqueMirrorCopy {
    public static let title = "Opaque copies"
    public static let description =
        "A linked server holds a vault as ciphertext only: no usable keys, names or paths. The vault’s key owner offers it; a super admin on the other server accepts; the key owner then publishes the vault’s encrypted files and manifest to it, and again after every change."
    public static let pendingTitle = "Opaque copies offered to this server"
    public static let pendingDescription =
        "A linked server asks this server to hold one of its vaults as ciphertext only. Nothing is accepted on its own."

    public static let boundary =
        "This server would hold its ciphertext, sizes, hashes, its display name and the key owner’s node id and key fingerprint. It never gets the vault’s keys in any form it can use, its file names or paths."
    public static let noDataYet = "Accepting creates an empty opaque vault here; the key owner then publishes to it."

    public static let accept = "Accept"
    public static let decline = "Decline"
    public static let cancel = "Cancel offer"
    public static let keepOffer = "Keep the offer"

    public static func acceptTitle(_ name: String) -> String { "Hold “\(name)” as an opaque copy?" }
    public static func acceptBody(_ server: String) -> String {
        "\(server) keeps the keys. This server would hold its ciphertext, sizes, hashes, display name and \(server)’s node id and key fingerprint, and no usable keys, file names or paths. An empty opaque vault is created here, and \(server) publishes to it."
    }
    public static func declineTitle(_ name: String) -> String { "Decline the opaque copy of “\(name)”?" }
    public static func declineBody(_ server: String) -> String { "\(server) is told. Nothing is created here." }
    public static func cancelTitle(_ name: String) -> String { "Cancel the offer of “\(name)”?" }
    public static func cancelBody(_ server: String) -> String { "\(server) is told and removes the offer there too." }

    public static func accepted(_ name: String) -> String { "Accepted: “\(name)” is hosted here as an opaque copy" }
    public static let acceptedHint = "It is empty until its key owner publishes to it."
    public static func declined(_ name: String) -> String { "Declined the opaque copy of “\(name)”" }
    public static func cancelled(_ name: String) -> String { "Cancelled the offer of “\(name)”" }
    public static let acceptFailed = "The opaque copy could not be accepted."
    public static let declineFailed = "The opaque copy could not be declined."
    public static let cancelFailed = "The offer could not be cancelled."

    public static func offeredBy(_ server: String) -> String { "offered by \(server)" }
    public static func offeredTo(_ server: String) -> String { "offered to \(server)" }
    public static func heldBy(_ server: String) -> String { "held by \(server)" }
    public static func heldFor(_ server: String) -> String { "held here for \(server)" }
    public static func size(_ bytes: String) -> String { "\(bytes) when offered" }
    public static func retention(_ n: Int64) -> String { "keeps \(n) manifest generation\(n == 1 ? "" : "s")" }
    public static func fingerprint(_ fp: String) -> String { "key \(fp.prefix(16))…" }
    public static func expires(_ when: String) -> String { "expires \(when)" }
    public static let unnamedServer = "A linked server"

    public static let stateOffered = "Waiting for the other server"
    public static let statePending = "Waiting for you"
    public static let stateLinked = "Linked"
    public static let stateDeclined = "Declined"
    public static let stateCancelled = "Cancelled"
    public static let stateExpired = "Expired"
    public static let stateFailed = "Failed"
    public static let stateEnding = "Ending"
    public static let stateEnded = "Ended"
    public static let stateRemoved = "Removed"
    public static func endingNote(removing: Bool) -> String {
        removing
            ? "Ended: nothing is published to it. The other server deletes its copy once it is told."
            : "Ended: nothing is published to it. The other server keeps its copy, closed, once it is told."
    }
    public static let keptNote =
        "Its link ended: the copy is kept here, closed (nothing reads or writes it), until you remove it."
    public static let remove = "Remove copy"
    public static func removeTitle(_ name: String) -> String { "Remove the opaque copy of “\(name)”?" }
    public static func removeBody(_ server: String) -> String {
        "Its ciphertext is deleted from this server. \(server) is told if it still publishes to it. This can’t be undone."
    }
    public static func removed(_ name: String) -> String { "Removed the opaque copy of “\(name)”" }
    public static let removeFailed = "The copy could not be removed."
    public static let notToldYet = "not told yet"

    // MARK: Publishing to an accepted copy (the key owner's side)

    public static let syncNow = "Sync now"
    public static func syncStarted(_ name: String) -> String { "Publishing “\(name)” to its opaque copy" }
    public static let syncFailed = "Publishing could not be started."
    public static let publishNever = "Never published"
    public static let publishPublishing = "Publishing"
    public static let publishCurrent = "Up to date"
    public static let publishBehind = "Behind"
    public static let publishFailed = "Publishing failed"
    public static func generation(_ held: Int64, _ newest: Int64?) -> String {
        if let newest, newest != 0, newest != held { return "generation \(held) of \(newest)" }
        return "generation \(held)"
    }
    public static func lastPublished(_ when: String) -> String { "last published \(when)" }
    public static func sent(_ objects: Int64, _ bytes: String) -> String {
        "\(objects) object\(objects == 1 ? "" : "s"), \(bytes) sent"
    }
    public static func retryAfter(_ when: String) -> String { "retries \(when)" }
    public static func nextAttempt(_ when: String, _ attempts: Int64) -> String {
        "next attempt \(when)\(attempts > 1 ? " (\(attempts) failed in a row)" : "")"
    }
    public static func lastError(_ detail: String) -> String { "Last error: \(detail)" }
    public static let needsPerson = "Not retried on its own: fix the cause, then Sync now."
    public static let history =
        "Version and snapshot history are not included: the copy holds the vault’s current files only."
    public static let reasonHostBusy = "the copy is busy (being dumped there)"
    public static let reasonLinkDown = "the link to the server is down"
    public static let reasonUnreachable = "the server did not answer"
    public static let reasonNothing = "nothing to publish yet"
    public static let reasonContentChanged = "content changed while it was sent; publishing again"
    public static let reasonGenerationRefused = "the server refused a generation; retrying"
    public static let reasonPublishError = "this server could not publish; retrying"
    public static let reasonCopyMissing = "the server no longer holds the copy"
    public static let reasonPeerRevoked = "the link to the server was revoked"
    public static let reasonRolledBack =
        "the server serves an older state than it was sent: end the copy, remove it there, then offer the vault again"
    public static let reasonDiverged =
        "the server holds another chain: end the copy, remove it there, then offer the vault again"
    public static func incompleteFrom(_ through: Int64) -> String {
        "Generations up to \(through) on the copy lack content this server no longer had when they were sent: only generation \(through + 1) and later are restorable in full from it."
    }
    public static func incompleteAll(_ through: Int64) -> String {
        "Generations up to \(through) on the copy may lack content this server did not send it: none it holds is restorable in full until the next sync completes its newest."
    }

    // MARK: Offering a vault (the key owner's side)

    public static let offerOpen = "Offer an opaque copy"
    public static let offerTitle = "Offer a vault as an opaque copy"
    public static let offerDescription =
        "A linked server holds the vault as ciphertext only. This server keeps the keys and publishes every change to it; a super admin there accepts or declines."
    public static let offerVault = "Vault"
    public static let offerVaultHint =
        "One of this server’s own vaults. A copy of another server’s vault held here can’t be offered."
    public static let offerVaultNone = "No vault here can be offered."
    public static let offerServer = "Linked server"
    public static let offerServerHint = "Only a connected server whose version can hold opaque copies."
    public static let offerChoose = "Choose…"
    public static func offerUnavailable(_ server: String) -> String { "\(server) (unavailable)" }
    public static let offerUnavailableTitle = "Not available for this vault:"
    public static let whyLinkDown = "the link is down; offer it once the server is connected again"
    public static let whyNoFeature = "it runs a version that can’t hold opaque copies; upgrade it first"
    public static let whyHolds = "it already holds this vault, as a mirror or an opaque copy"
    public static let whyRevoked = "the link was revoked; link the server again first"
    public static let offerRetention = "Manifest generations to keep (optional)"
    public static let offerRetentionHint =
        "Blank keeps this server’s default. The other server may keep fewer if its own limit is lower."
    public static let offerRetentionInvalid = "A whole number from 1 to 1000, or blank."
    public static func offerHoldsTitle(_ server: String) -> String { "What \(server) will hold" }
    public static let offerHolds = [
        "The vault’s encrypted files and its encrypted manifest, which lists them sealed under the vault’s keys",
        "The vault’s display name, its total size and object counts, and each object’s size",
        "The same identifier for a file from one version to the next, so it can tell that a file changed, never how",
        "The vault’s key version numbers, and when changes happen",
        "The vault’s recovery envelopes, as an encrypted bucket holds them: useless without your recovery kit",
        "This server’s node id and key fingerprint",
    ]
    public static func offerNeverTitle(_ server: String) -> String { "What \(server) never gets" }
    public static let offerNever = ["The vault’s keys, in any form it can use", "File and folder names, paths or contents"]
    public static let offerHistory =
        "Version and snapshot history are not part of a copy: it holds the vault’s current files only."
    public static let offerSubmit = "Offer copy"
    public static func offered(_ name: String, _ server: String) -> String {
        "Offered “\(name)” to \(server) as an opaque copy"
    }
    public static let offeredHint =
        "It waits for a super admin there to accept it. Unanswered offers expire after 7 days."
    public static let offerFailed = "The vault could not be offered."

    // MARK: Ending an accepted copy (the key owner's side): two explicit choices, none chosen for the person

    public static let end = "End copy"
    public static func endTitle(_ name: String) -> String { "End the opaque copy of “\(name)”?" }
    public static func endBody(_ server: String) -> String {
        "Publishing to \(server) stops at once. The copy shows as Ending until \(server) is told, which is retried while it is unreachable."
    }
    public static func endLegend(_ server: String) -> String { "What should \(server) do with its copy?" }
    public static let endRemove = "Remove it there"
    public static func endRemoveHint(_ server: String) -> String {
        "\(server) deletes the copy once it is told, and the vault can no longer be recovered from it; this can’t be undone."
    }
    public static let endKeep = "Keep it there, closed"
    public static func endKeepHint(_ server: String) -> String {
        "\(server) keeps the ciphertext, closed so that nothing reads or writes it, until its operator removes it; until then this vault can’t be offered to \(server) again."
    }
    public static let endConfirm = "End copy"
    public static let keepCopying = "Keep publishing"
    public static func endStarted(_ name: String) -> String { "Ending the opaque copy of “\(name)”" }
    public static let endFailed = "The copy could not be ended."

    // MARK: The server's typed refusals, in words (any other is shown in the server's own sentence)

    public static let refused: [String: String] = [
        "opaque_not_key_owner":
            "Only the server that owns a vault’s keys can offer it: this vault is held here for another server.",
        "vault_pending_deletion": "The vault is scheduled for deletion. Restore it before offering it.",
        "vault_unavailable": "The vault has no permanent id on this server yet, so it can’t be offered.",
        "opaque_already_held":
            "That server already holds this vault, as a mirror or an opaque copy, or has an offer of it open.",
        "legacy_content":
            "The vault still holds files in an older format. An opaque copy holds only the current format: let the format conversion finish first.",
        "opaque_bucket_only_files":
            "The vault keeps its files in its bucket and only caches them here. Switch its sync strategy to sync or mirror first.",
        "peer_not_linked": "That server is no longer linked. Link it again first.",
        "peer_link_down": "The link to that server is down. Offer the copy once it is connected again.",
        "opaque_not_supported": "That server runs a version that can’t hold opaque copies. Upgrade it first.",
        "opaque_offer_not_pending": "That offer is no longer waiting for an answer.",
        "opaque_fingerprint_mismatch":
            "The offer names a key this server did not pin when the servers were linked, so it can’t be accepted.",
        "opaque_vault_exists":
            "This server already holds that vault, or another server’s offer of it is open. A copy kept after its link ended has to be removed first.",
        "opaque_no_space": "This server has no room for the copy.",
        "opaque_copy_held": "That copy was accepted already: end it instead.",
        "opaque_offer_finished": "That offer has finished already.",
        "opaque_offer_open": "That offer has not been accepted yet: cancel it instead.",
        "opaque_copy_ending": "That copy is being ended with the other choice already.",
        "opaque_copy_ended": "That copy has ended already, with the other choice.",
        "opaque_copy_not_held": "No copy is held here for that link any more.",
        "opaque_vault_busy": "The copy is being dumped on this server. Try again once the dump has finished.",
        "opaque_not_linked": "That copy is not accepted, or has ended.",
    ]
    public static let refusedOfferOpenHere = "That offer has not been accepted: decline it instead."

    // MARK: This app's own (the console has no older servers to speak of)

    /// A node whose `meta.hello` doesn't list `mirror.opaque.list`: said where the offer button would be, in the
    /// words this app uses for every feature a node's Vaulthalla doesn't have yet.
    public static let olderServer =
        "This node’s Vaulthalla can’t offer opaque copies yet. Update Vaulthalla on the node to use them."
}
