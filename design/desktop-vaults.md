# Desktop-held vaults

A **Desktop-held vault** is a vault whose encryption keys Desktop owns. Desktop runs the same vl-vaultfmt
engine for each storage location. The light node also handles previews, details and search for its own
files (#153). A system-wide server remains optional. See vaulthalla-server #555 and
`design/encryption/04-opaque-vaults.md` §2.

## Storage and migration

The package supports local storage without a Cloud account. The existing app creation flow still provisions
a managed bucket and is **off by default**. Paired-server hosting (#152) needs a separately authorized device
path before the app can offer it. Pairing by itself never selects a host or transfers the keys.

- The owner engine encrypts content, keeps the full file generation in the encrypted manifest, checks
  ciphertext on reads and records the latest authenticated epoch and root hash in private local state.
  A fresh recovery without an independent checkpoint cannot establish freshness.
- An immutable store sees `objects/<id>` for content, segments and recovery envelopes. The shared C++
  engine derives each content id from its VHF1 generation. Names, paths and provider version selectors
  stay out of storage keys. A local directory commits `manifests/<epoch>` with an exclusive, create-only
  install after comparing the previous ETag under the directory lock. Keep the state file outside that directory.
- A direct S3 store can use immutable objects when PUT and multipart completion enforce create-only writes
  and the bucket has native versions and conditional root writes. Select this capability only after verifying
  the provider. It implements the manifest log as native versions of `manifests/head`. Each conditional commit
  checks the previous ETag. The sealed root carries the authenticated epoch and previous digest. An uncertain
  outcome needs reconciliation. A failed condition never triggers an unconditional overwrite.
- Existing managed buckets retain their original provider-versioned layout. No automatic conversion runs.
  Both new adapters retain all roots and defer physical purge requests. Reclamation needs an explicit
  retention decision that accounts for every root still held.
- Device authorization belongs to the hosting service. A storage adapter never receives recovery secrets.
  A host checks its own ciphertext hash chain separately from the owner's authenticated root chain.

To copy a vault, pause edits and settle the only writer. Keep a verified offline recovery kit. Supply
`Vault.copyToImmutable` with a fresh, separate destination. It copies all retained ciphertext and KEV1
envelopes, checks every pinned generation, and continues the original epoch and previous root digest.
It leaves the source active. Keep the returned checkpoint independently of the target. Use
`VaultCopyCheckpoint.openVerifiedCopy` with independently recovered keys and a fresh local state path.
It checks the checkpoint and streams current, historical and trashed files through the engine before
returning the reopened vault. A failed copy may leave staged objects or an unconfirmed commit. Inspect
any committed root before retrying. Keep the source authoritative until recovery succeeds and the owner
explicitly switches. Never delete it as part of the copy.

## Managed storage in the app

```sh
defaults write sh.vaulthalla.app cloud.enabled -bool YES               # the Vaulthalla Cloud section
defaults write sh.vaulthalla.app cloud.desktopVaults.enabled -bool YES # this feature (DesktopVaultsFeature)
```

The cloud's contract is vaulthalla-cloud `docs/design/account-model.md` ("As built" 10 and 16 to 28, "What the cloud
knows about a vault"), `managed-storage.md` ("As built" 13 and 25 to 31, "Ejection") and `key-manager.md` ("As built" 14
and 20); the engine's is vl-vaultfmt `docs/engine.md`. Fields, statuses and reasons follow the daemon's code
(`src/accounts/Deployments.cpp`, `src/storage/ManagedStorage.cpp`, `Routes.cpp`, `Jobs.cpp` `ejectAccount`).

## Pieces

| Where | What |
| --- | --- |
| `tools/vaultfmt/` | `VLVaultfmt.xcframework` from the vendored vl-vaultfmt 0.4.1 source (pin, tarball, build script), built against VLKeykit's vl-keykit source; the archive holds vl-vaultfmt alone (vl-keykit and libcrypto are VLKeykit's). `live-s3.sh`: the live test |
| Modules | `VHVaultKeys` (keychain items: the app-only group and the group shared with the extension), `VHVaultEngine` (the engine, the S3 store, the Finder replica, the extension's host; **no cloud client**), `VHVault` (the lifecycle over a backing and a recovery custody, Vaulthalla Cloud's implementation of each, and `DesktopVaultSession`; re-exports `VHVaultEngine`; `DeviceAccess` itself is VHCloud's). The File Provider extension links `VHVaultEngine` only |
| `Sources/VHVaultEngine/Vault.swift`, `Bridge.swift` | the engine's C API (`vl_vaultfmt_engine.h`) in Swift: the store, keys and state tables, every call run off the cooperative pool, the state file `flock`ed to one process |
| `SigV4.swift`, `S3Store.swift`, `S3Multipart.swift` | Signature Version 4 with CryptoKit; the bucket over `URLSession` (path-style, whole and ranged reads, sealed buffers for content PUTs, multipart uploads above 64 MiB, conditional PUT headers, version listings, deletes by version id), the key lent per request by `DeviceAccess`, a 401/403 reported through `providerRefusedKey()` |
| `Sources/VHVaultKeys/` | `VaultKeyStore` (`vault-key.<uid>`, `vault-key.<uid>.<version>`) and `BucketKeyStore` (`storage-key.<uid>`, `storage-key.<uid>.<key id>`) in the shared group, `VaultItems` (the move from the app-only group), `KeyRefusalSignal`, `SharedKeyState`; `Sources/VHCloud/DesktopVaultRoutes.swift`: enrollment (`PUT /v1/recovery/vaults/{uid}`) and the envelope fetch (`GET /v1/keys/vaults/{uid}/envelopes`) |
| `DesktopVaults.swift`, `DesktopVaultSession.swift`, `DesktopVaultBacking.swift` | the lifecycle over two protocols (`DesktopVaultBacking` with its per-vault `DesktopVaultLink`, `DesktopVaultRecoveryCustody`; [`lite-node.md`](lite-node.md), rule 0) and one session per open vault (its backing's link and the sync) |
| `OwnBucketBacking.swift`, `RecoveryKitCustody.swift`, `Sources/VHVaultEngine/S3ProviderCheck.swift` | the person's own bucket (checked for create-only writes, their key kept as an ejected vault's) and a per-vault recovery kit, with no cloud account ([`lite-node.md`](lite-node.md), step 6) |
| `ManagedStorageBacking.swift`, `AccountKeyCustody.swift` | Vaulthalla Cloud's implementations: managed storage (registration, the storage switch, `DeviceAccess` as the link, the vaults placed on this Mac, the release, the person's own key after an ejection) and the account recovery key (KEV1 envelopes, enrolment with provenance, the sealed label, the keys of a vault placed here) |
| `Sources/VHVaultEngine/VaultBucketCheck.swift` | whether a key the person brings reaches this vault's bucket: one GET of the root, `vl_vaultfmt_root_open` with the vault's keys |
| `EngineReplica.swift`, `Sources/VHReplica/FinderReplica.swift` | the File Provider side behind the seam both kinds of vault use (VHReplica: no node code) |
| `ThumbnailRenderer.swift`, `ThumbnailCache.swift`, `DerivedSeal.swift` | Desktop's own thumbnails of the vault's files: rendered with the system frameworks, sealed with the vault's content encryption, kept on this Mac ("Thumbnails") |
| `DesktopVaultTree.swift`, `DesktopVaultFacts.swift` (`Sources/VHVault/`) | the vault's tree in memory, its details for the info sidebar and search by name ("Details and search") |
| `App/Vaulthalla/Features/ThisMac/` | the app: This Mac ▸ Vaults (`ThisMacVaultsView`, the sheets in `DesktopVaultSheets.swift`, `DesktopVaultsModel.swift`), the local space of [`lite-node.md`](lite-node.md), listing this Mac's own records; the app (`AppModel`) owns the model. Vaulthalla Cloud ▸ Storage's Vaults kept by a Mac (`CloudMacVaultsPanel`) lists the account's vaults this Mac doesn't hold |
| `App/Vaulthalla/Features/ThisMac/DesktopVaultBrowser.swift` | Browse…: the read-only browser with the info sidebar and search |

## Lifecycle

- **Create in the person's own bucket** ([`lite-node.md`](lite-node.md), "Creating a vault without Vaulthalla Cloud"):
  the bucket checked (`S3ProviderCheck`); a fresh uid and recovery seed; the kit saved and read back (1Password, or a
  file) and confirmed to open the vault's envelope; then a new vault key in the keychain, KEV1 to the kit's seed, a local
  record (keeping `own-bucket`, `immutableStore`, `kitSavedIn`, and the envelope as `pendingEnvelope` until it is
  confirmed in the bucket), the bucket key kept (a failure undoes the creation), and the engine creates the vault in the
  immutable layout, adds the key and publishes. Restartable at every step ([`lite-node.md`](lite-node.md), "Restartable
  at every step"). **Recover** one from its bucket and kit with this Mac gone (`adopt` with the
  own-bucket keeping).
- **Create in managed storage** (gated: linked, the account recovery key held, its offline copy confirmed, a plan with `storage_access`
  `full`; the sheet leads to Recovery Key otherwise): a new vault key in the keychain; KEV1 to the account key's X25519
  key; a local record; **enrolled** (which registers the vault as this Mac's) before anything is stored; registered
  (idempotent); storage switched on; `DeviceAccess` waits for the bucket and gets the key; the engine creates the vault,
  adds key 1 with its envelope (PUT before the version is recorded) and publishes. A bucket not ready within two
  minutes leaves the vault registered and enrolled; its session finishes the creation when the key arrives.
- **Open**: from the state file (no network needed to list), else a re-anchor from the bucket. The app opens every vault
  its records hold at launch and again at each refresh (a managed vault waits for the link; one that left doesn't).
- **Adopt** (the account holder placed the vault on this Mac): the cloud's envelopes opened with the account key, every
  version into the keychain, a re-anchor, and a publish that **takes the vault over** (its first root names this Mac
  alone; no `join`, see "One Mac writes a vault").
- **Rename** (This Mac ▸ Vaults ▸ Rename…): the record, Finder's domain name and the sealed label (below).
  The vault's manifest keeps the name it was created with: the engine's C API has no vault rename.
- **Leaving managed storage** (an ejection, below): converted in place, reported, then the person's own key.
- **Stop holding**: `DELETE /v1/vaults/{uid}/replica` through `DeviceAccess.release()`; the session closes; the state,
  the local files and the keys stay (the keys are recovery material); the previews this Mac made of its files are
  deleted ("Thumbnails").
- **Sync**: publish two seconds after the last local change, refresh every minute (one HEAD while nothing moved), GC
  once a day. Each vault's state is said in words (`DesktopVaultSession.Status.sentence`): syncing, up to date, changes
  waiting, paused and why, waiting for storage and why, needs an update (the writer floor), a refused root, stopped
  (released, moved, revoked...), two-sided content conflicts (both versions kept) and files recovered unnamed.

What the sheet says before anything is made: one Mac writes for now; no share links, and search by name on this Mac; recovering
it without this Mac needs the account recovery key; a lost Mac loses the names of changes it hadn't published (their
bytes stay in the bucket and come back under "Recovered").

## The vault's name: a sealed label

The portal and the account's other installations know a Desktop-held vault by its name the way they know a server's:
its **sealed label** (`vh.vault-label.v1`, vl-keykit's `vault_label.hpp` through `vl_keykit_label_seal` / `_open`;
`VHKeykit.VaultLabel`), sent with `PUT /v1/vaults/{uid}/label {label}` (base64url, 204), as a server sends its
replica's (vaulthalla-server `ops::cloud_storage::sendLabel`).

- **Sealed to** the current generation of the account key, taken from the cloud's chain verified against this account's
  public id (`CloudAccount.sealLabel`): only the public statement is needed, so nothing is unlocked. The name is cut as a
  server cuts it (`VaultLabel.sealableName`: control characters dropped, 128 bytes of UTF-8 at a character boundary,
  "vault" if nothing is left).
- **When:** on creation (after its storage is switched on, before the first publish), on a rename, on adoption, and at
  each open when the record's `labelGeneration` isn't the current generation (a vault from before labels, or a rotation
  of the account key: resealed, as servers reseal). Best effort: a failure is logged by its reason and tried at the next open.
- **Read** where Desktop lists the account's vaults (Vaults, Restores, Storage ▸ Vaults kept by a Mac, the name an
  adopted vault takes): `GET /v1/vaults`' labels opened with the held account key (`CloudAccount.openLabels`, one unlock,
  "Show Names"); this Mac's own vaults show their record's name without an unlock.
- **What the cloud sees:** that a label exists; its size, always 240 bytes (the name is padded to 128, so the size says
  nothing about the name); its clear prefix (the format's magic, version and suite, the account key generation, the
  account's public id, the vault uid, the generation's fingerprint, a fresh ephemeral X25519 public key); and when it
  changed (each PUT replaces it; the `vault.label.set` audit event has the time). It checks the size and structure,
  never the content, and can't open it. The name never leaves this Mac in the clear (`DesktopVaultLabelTests`).
- **Refusals** (Deployments.cpp): 400 `invalid_label` (size or structure), 409 `held_by_*` / `unplaced` (a vault this
  Mac doesn't hold), 404 `no_such_vault`.

## Leaving managed storage (an ejection)

The account holder leaves managed storage in the portal (`POST /v1/storage/eject`, the customer's own address): every
provisioned bucket becomes `ejecting`, the subscription ends, and the cloud's `account.eject` job **waits for each
writer's `POST /v1/storage/vaults/{uid}/ejected`** (a Desktop-held vault's writer is its Mac, always waited for) up to
`storage.eject_wait_hours` (72), then hands the provider account to the customer (bucket `ejected`). The tidy step
leaves the holding Mac's key, which still expires at the provider (24 hours from issue); after that the cloud has no
key to give, and no key of its own for the bucket.

What this Mac does (`DeviceAccess`, phases `leaving`, `needsOwnKey`, `ownStorage`):

1. **Notices** the bucket `ejecting` (or `ejected`) in `GET /v1/storage` and **converts the vault in place**: it never
   asks the cloud for a first key for this vault again, and keeps syncing on the key in hand (renewed while the cloud
   can, step 2) until the last one ends. It
   **records locally** that the vault left managed storage, with the bucket's location, in the bucket key's metadata
   item in the shared keychain group (`leftManaged`; the extension reads it too). The record outlives the cloud's key
   (forgotten, expired or refused: only the secret goes) and a relaunch: from it alone the vault starts in `leaving` or
   `needsOwnKey`, asking the cloud nothing, and no answer of the cloud (unreachable, unlinked, the vault or account gone,
   not held) takes it out of those phases (decision 16).
2. **Renews while the cloud can still issue** (decision 17): while the bucket is `ejecting`, before the cloud destroys its
   own credential, the key in hand is renewed at `renew_after` exactly as a held vault's (the same request; never a
   first key, never once the person's key is in use), with the cloud's view read first, before every renewal (not
   only at the round's 15-minute refresh). The first 409 `ejecting` or `ejected`, the caller's key view
   saying renewal is over (`renewable_during_ejection` false), or the bucket `ejected`, ends renewal for
   good, recorded beside the record of leaving (`renewalOver`) so a relaunch asks nothing; any other failure (the
   network, a 5xx, a rate limit) backs off while the key is valid and never stops the vault.
3. **Reports at once** (`POST .../ejected`; `GET /v1/storage/eject` is read first so a relaunch reports nothing twice;
   409 `not_ejecting` means there is nothing to report). The ejection then finishes within the job's next round, not at
   its deadline (decision 11).
4. **Says what is happening and what to do** (`DeviceAccessWording.leaving`, the vault's line in This Mac ▸ Vaults):
   the storage is moving to the person's own Backblaze account; the vault syncs on its current key until
   *when* (or later while it is renewed); then they make an application key there for the bucket *name* and enter it
   ("Use Your Own Key…"). Vaults that left show in **This Mac ▸ Vaults** whatever the link (the This Mac section shows
   with the feature on, the cloud section or not), from this Mac's records alone: the name, that the storage is in the
   person's own provider account, the bucket, and the state (moving, needs your key, key refused, on your own key), with
   the same key sheet.
5. **Pauses** when the cloud's last key ends (or the provider refuses it): *"Paused: this vault's storage is in your own
   Backblaze account now, and Vaulthalla Cloud's key for it has ended. Sign in to Backblaze, make an application key for
   the bucket “…”, and enter it here. Nothing on this Mac is deleted…"*. Folders, names and changes not sent yet stay;
   opening files and adding new ones needs the key (their bytes are in the bucket).
6. **Takes the person's key** (key ID and application key; the secret goes straight into `SecretBytes`) and **checks it
   with reads only** (`VaultBucketCheck`): one GET of `.vaulthalla/root` signed with that key must return a root that
   `vl_vaultfmt_root_open` authenticates with this vault's keys under its uid, and that follows the head this Mac knows
   (no rollback, no fork). A refusal (the provider's 401 or 403, which `S3Store` reports through the credential
   source's `providerRefused()`: wrong key or secret, a key for another bucket; no root; another vault's root; an older
   root) switches nothing and writes nothing.
7. **Switches**: the key is kept where the bucket key lives (`BucketKeyStore`, the keychain group shared with the Finder
   extension, `origin` `customer`, no expiry), lent per request as the cloud's was (the extension reads it too), and the
   session sends what waited. The report is sent here if it was still due (a Mac that was away for the whole ejection).
8. **From then on** the vault is `ownStorage` at every launch (from the keychain item alone) and the cloud is never asked
   for a key for it. A provider refusal of the person's key pauses it again (`needsOwnKey(.refused)`, kept across
   launches by a tombstone that still says the vault is theirs) until they enter another; it never falls back to the
   cloud.

**If the person never enters a key:** the vault stays paused on this Mac indefinitely: nothing here or in the bucket is
deleted, and its local folders, names and unsent changes stay; files can't be opened or added. The bucket and its data
stay in their Backblaze account (Backblaze's terms and billing once they take the account over); Vaulthalla Cloud can't
reach it any more. Recovering the vault elsewhere then needs a key to that bucket and the account recovery key.

The UI is behind `cloud.desktopVaults.enabled`, as the rest of this feature.

## One Mac writes a vault

A Desktop-held vault has exactly one writer, the Mac that holds it. A vault in the person's own bucket uses the
immutable layout, where the engine refuses a second writer outright ("opaque storage has one key owner and one writer");
another Mac takes it over by recovering it from the bucket and its kit. Every vault in managed storage is on a
version_log bucket (Backblaze B2), and Backblaze orders a key's versions by when their upload **started**, not when it finished (measured
live 2026-11-16; vl-vaultfmt 0.4.0's CHANGELOG): another writer's slow root PUT can land below a root this Mac already
settled, which nothing in the protocol makes safe yet (vaulthalla-server `design/encryption/06-publish-without-preconditions.md`
§11 has the proposal). So the engine refuses a second writer on such a bucket: `join` answers `writers_refused`
(status 632) and records nothing, and a root naming several writers is never published. Moving a vault to another Mac
is the account holder's (the portal), and that Mac takes it over.

One writer is safe under that ordering since vl-vaultfmt 0.4.0: a root PUT whose reply was lost and that lands later,
below roots this Mac published since, is recognized as this Mac's own superseded attempt and removed (or adopted when it
landed first), never refused as `order_violation`; for 15 minutes after such a PUT the engine lists the root's versions
instead of trusting one HEAD. `S3Store` bounds every request so a stalled PUT can't land much later
(`S3Store.Bounds`, vaulthalla-server's values): the root PUT 60 s in all, a body's first byte within 30 s, no progress
for 60 s fails any request, content uploads have no total deadline; a bound cancels the task (the connection closes)
and a write cut short is "outcome unknown", never "failed". A root PUT of unknown outcome that no listing shows ends the
publish as `store_outcome_unknown` (603) from the engine itself since vl-vaultfmt 0.4.1 (0.4.0 ended it as `internal`,
which `Vault` used to remap); `LateRootTests` checks it.

## Multipart uploads

A single PUT can't exceed 5 GiB at S3, R2 or Backblaze B2, so a content object larger than `S3Store.Multipart.threshold`
(64 MiB of sealed bytes) goes up as a multipart upload (`S3Multipart.swift`). The engine's contract allows it unchanged
(vl-vaultfmt `engine/Store.hpp`, `vl_vaultfmt_engine.h` `content_*`): a content object is handed over as a stream of
sealed bytes (`begin` with the sealed size when known, `write`, `finish`), always as a plain PUT (no condition: its name
is its file's uid and the manifest names the version the upload produced), and `finish` answers the object's ETag
(quoted, recorded as is, never compared with an MD5) and version id, or "outcome unknown" (the engine then records
nothing). Reads go by that version id; integrity is the format's (each chunk authenticated, the sealed bytes' SHA-256
in the manifest). Conditional PUTs are manifest objects (at most 256 MiB, the engine's whole-object limit, and never
sent on a version_log bucket), so the root and every conditional write stay on the single PUT path.

- **Sizes.** At or below the threshold, the one PUT as before, byte for byte. Above it, parts of `vl_vaultfmt_part_size`
  (the format's own rule, as vaulthalla-server uploads: 5 MiB up to 48.8 GiB, then whatever keeps the count at 10,000),
  equal but the last (R2 requires it), at most 5 GiB each; objects up to 5 TiB (S3's and R2's largest; B2 takes 10 TB).
- **Memory and disk.** Sealed parts are sent as the engine produces them. Up to four buffers are in flight and
  the producer waits for space before filling the next one. When part size increases, concurrency falls to keep
  the nominal in-flight payload at or below 64 MiB, or one part if the provider's part count requires a larger
  part. Each retry reuses the signed part's bytes. Only the multipart journal is written to the scratch folder.
- **Bounds and retries.** Every request has the store's bounds (no progress for 60 s, the first byte within 30 s; parts
  and the completion, like content PUTs, no total deadline). A part, the creation, the abort and the check are tried up
  to four times (after 2, 4 and 8 s) on a transport failure or bound, a 5xx, or S3's `RequestTimeout`, `BadDigest`,
  `XAmzContentSHA256Mismatch`, `SlowDown`; the same part number sent again replaces the part.
- **Integrity.** Each part's SHA-256 is its SigV4 payload hash, which the provider checks (what the single PUT relies
  on; no Content-MD5). The completion names every part's ETag as the provider answered it (a wrong one is refused,
  `InvalidPart`), and a HEAD of the version the completion named must have the size sent and the completion's ETag
  before `finish` succeeds.
- **Outcomes.** A failure before the completion is sent aborts the upload and is `failed` (no object can exist). A
  completion refused (4xx) is `failed`. A completion whose answer is lost (transport, a bound, a 5xx, or S3's 200 that
  carries an error) is `store_outcome_unknown`, as a lost PUT reply is: never sent again, never guessed. It is then
  settled by the engine's rule for content writes: nothing is recorded, the file stays a local change and is written
  again as a new upload; if the lost completion did land, its object is an unreferenced version of `o/<uid>`, as after
  a lost single PUT reply. The store aborts the upload in either case (if it completed, the provider has no such upload
  and the abort changes nothing; an abort can never remove an object). A check that can't be made is also unknown.
- **Keys.** The key is taken per request, as before, so a renewal between parts is used at once and the parts already
  sent stay valid (they belong to the upload, not the key). A 401/403 at any step goes to `providerRefused()`; the same
  request is sent again only once another key is in force (the renewal `DeviceAccess` makes after a refusal), never
  with the refused key; otherwise the upload fails.
- **Uploads left behind.** Each upload is recorded in the vault's scratch folder (`desktop-<uid>.uploads/multipart/`, a
  file per upload id, written durably after CreateMultipartUpload answers and before any part is sent) and forgotten
  once completed or aborted. When the vault opens (`Vault.open`, its state now locked to this process, so no upload of
  this installation for this vault is still being sent), a record older than 24 hours whose upload
  ListMultipartUploads still shows under `o/`, for the same key and with an `Initiated` also older than 24 hours, is
  aborted; a record whose upload isn't listed is forgotten. **This can't abort another writer's live upload:** the
  provider mints an upload id for each CreateMultipartUpload, and only ids this Mac received and recorded qualify, so
  anyone else's upload, of the same key or not, is never touched, nor is a fresh one or any object. A crash between the
  creation's answer and the record leaves an upload with no part, which bills nothing.
- **Progress.** Neither the engine's C API nor the File Provider path reports bytes of a write (the extension's
  `Progress` has one unit), so there is nothing to feed.

## Finder

`EngineReplica` serves a `desktop-<uid>` domain: enumeration of the working content, anchors from `vault_changes`
(`g<generation>`: another generation, or an anchor too old, is expired and the system enumerates again), whole and
ranged authenticated reads, streamed creates and edits with `expected_generation` (an edit from an older generation keeps
both: this Mac's current, the other a version), rename, move, and delete into the vault's trash (an edit beats a
delete). 128-bit uids get item numbers (`desktop-<uid>.ids`), assigned, never hashed. Everything below the extension is
tested by `swift test`; **nothing is proven in Finder**: a File Provider extension can't run unsigned.

### Keys: a keychain group shared with the extension (decided 2026-11-16)

- **The group** `<TEAM>.sh.vaulthalla.app.vault` (`VaultKeychain`, service `sh.vaulthalla.app.vault`), in both targets'
  `keychain-access-groups` (`App/Vaulthalla.Team.entitlements`, `FileProvider.Team.entitlements`). It holds only each
  Desktop-held vault's key versions and its bucket key in force (metadata and secret). The link identity and the
  account key stay in the app-only group `<TEAM>.sh.vaulthalla.app.account`.
- **Attributes:** data protection keychain, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, not synchronizable,
  raw bytes. After first unlock, because the extension runs in the background with no UI, while the screen is locked
  included (`WhenUnlocked` would fail it then); this device only, because a vault key or bucket key must never be
  restored onto another Mac or synced (the cloud's envelopes are the way to another Mac).
- **Who writes:** the app alone (it holds the credential lease and alone talks to the cloud): it runs `DeviceAccess`
  for every vault it holds, Finder-shown or not, and writes each renewed bucket key to the shared group. The extension
  reads it per request and makes no cloud call: `VHVaultEngine` doesn't depend on `VHCloud`, and the extension links
  only it (checked by `SharedKeysTests.theExtensionCannotReachTheCloudClient` against `Package.swift` and the project).
- **The move:** items the unreleased build kept in the app-only group move on first use: written to the shared group,
  read back and compared, then deleted from the old group, never the other order. A failed read-back keeps the old
  item; a crash between the write and the delete leaves both (equal), and the next use deletes the old one; an old item
  that differs from the shared one is never deleted on a guess. No other compatibility path.
- **A refusal in the extension** (401/403): the key is dropped there and the app is told by `KeyRefusalSignal`: a
  marker file per vault in the App Group container (`FileProvider/desktop-<uid>.refused`) and a Darwin notification
  (`<App Group>.vault-key-refused`, no payload). The file is the record (an app that wasn't running finds it at launch
  and on each refresh); the notification wakes an app that is running, whose `DeviceAccess` then reads the cloud's view
  and asks for a new key. Chosen because it needs nothing beyond the App Group both already have.
- **The app not running:** Finder keeps working on the key in the shared group until it expires (24 hours from issue,
  renewed from 12); then reads that need the bucket pause with *"Paused: this vault's storage key expired while
  Vaulthalla wasn't running. Open Vaulthalla to renew it. Your files and changes on this Mac are kept and are sent
  once it is renewed."* Local changes stay journalled in the state; nothing is lost. The background agent
  (`SMAppService.agent`, registered while any vault is in Finder, as for server vaults) now also signals Desktop-held
  vaults' domains, but as a read-only consumer it renews no key; no login item was added.
- **One engine per vault:** while Finder shows the vault the extension runs it (`ExtensionEngineHost`: publish two
  seconds after a change, refresh every minute while it runs) and the app's session hands its engine over
  (`handOverEngine`: publishes what it can, releases the state lock) but keeps `DeviceAccess`; hiding it gives it back.

### Thumbnails (desktop#153, step 1: Desktop as a light node)

No server can read a Desktop-held vault, so nothing renders its previews; Finder asks the extension for thumbnails of
dataless files (`NSFileProviderThumbnailing`) and makes its own only from downloaded ones. The engine replica now makes
them itself, from plaintext the extension has in hand anyway, and keeps them **sealed, on this Mac only**.

- **When:** after a create or an edit through Finder (the file Finder handed over, once the write returned) and after a
  whole download (`fetchContents`; ranged reads are partial and make none). `ThumbnailMaker.prepare` takes an APFS clone
  of the file while the system's URL is valid (an image or PDF within the caps is copied when it can't be cloned; a
  video never), then renders, seals and keeps it in the background, one file at a time, at most 32 waiting (more are
  dropped: the file gets its thumbnails at its next download). Finder's upload or download never waits for it.
- **How** (`ThumbnailRenderer`): images (everything ImageIO opens, camera RAW included) through
  `CGImageSourceCreateThumbnailAtIndex` with a 512 px maximum, after the declared pixel size (from the properties, nothing
  decoded) is checked against 600 MP; PDFs by their first page drawn by Core Graphics (locked documents and pages over
  14,400 pt get none); videos by an `AVAssetImageGenerator` poster with `maximumSize` 512 (at 1 s, or the first frame of
  a clip of 2 s or less). Sizes 128, 256 and 512 px on the long side (`PreviewContract.thumbnailSizes`, as a node
  keeps), never enlarged, drawn from the 512 px image into a fresh sRGB bitmap (no metadata of the original, so no
  location or camera data), JPEG at quality 0.8. Caps: images 512 MiB, PDFs 256 MiB, 15 s per rendering (given up after; Core Graphics
  can't be interrupted, so the renderer's one queue stays busy until it returns). A decode failure, a cap, an
  unsupported type or the time limit is no thumbnail, never an error.
- **Why the system frameworks in the extension:** the untrusted file is decoded in the extension's process, so only
  the frameworks' own reduced-size paths are used (ImageIO's thumbnail call decodes at the reduced size where the format
  allows: JPEG's scaled decoding, HEIC's tiles, a RAW's embedded preview), never a full decode Desktop holds, with the
  pixel and size caps before any decode. QuickLookThumbnailing would decode out of process in Quick Look's sandbox, but
  whether a File Provider extension may call it for a file outside its domain is unproven without a signed build.
- **Sealing** (`DerivedSealer`): the vault's own content encryption and nothing else: a VHF1 file-content object
  (`vl_vaultfmt_sealer_*`, kind 1) under the vault's current key, bound to the vault uid and to a fresh object uid
  (never the file's, so a sealed thumbnail is never a valid version of `o/<file uid>`), opened with
  `vl_vaultfmt_opener_*` against both (every chunk authenticated, the whole object checked). No construction, key or
  derivation of Desktop's own. The sealed plaintext (`ThumbnailBundle`) names the file's uid and generation, checked
  after it opens, so a thumbnail is never served for another file or an older version.
- **Where:** `FileProvider/desktop-<uid>.thumbnails/<file uid>.vhthumb` in the App Group container (folder 0700, files
  0600, written via a temporary file and a rename), the newest generation's only: a clear prefix (`VHTC`, version, the
  object uid, the generation, which the state file beside it already holds in the clear) and the sealed bundle. At most
  256 MiB per vault, oldest written first out, down to three quarters. They outlive an eviction, so a file macOS
  removed from this Mac keeps its thumbnail; a file edited on another Mac (a new generation) has none until it is
  downloaded here.
- **Served:** `EngineReplica.thumbnails` rounds the request up as for a server vault
  (`PreviewContract.thumbnailSize(covering:)`), reads every asked file's current generation in one engine call, opens
  the batch's thumbnails with one keyring, and answers nil (no error) for a folder, an unsupported type, a file without
  sealed thumbnails of its current generation, or one that doesn't open. A cancelled request stops at once; the files
  not answered get no call.

- **The person's choice, per vault** (decided on desktop#153): This Mac ▸ Vaults ▸ *Previews*, **This
  Mac only** (the default, all of the above) or **Off**. Beside it: *"Previews of your files are made on this Mac,
  kept encrypted on this Mac only, and never uploaded. Turning them off removes them."* A preference of this Mac, never
  vault metadata and never uploaded: `thumbnails` in the vault's record in `desktop-vaults.json` (absent: never chosen,
  the default; `DesktopVaultThumbnails`), which the extension already reads, and reads again at each use
  (`DesktopVaultRegistry.makesThumbnails`: held here and not Off). **Off** answers Finder with no thumbnail for every
  item, copies, renders and keeps nothing, and deletes `desktop-<uid>.thumbnails/`: the app records the choice first and
  deletes after, and the extension deletes a thumbnail it finished meanwhile (it asks again after each store), and the
  folder if it finds any while Off (an app that quit between the two). Back on starts empty: a file gets its previews
  the next time this Mac has it in hand. Stopping holding the vault deletes them too, and none are made for a vault this
  Mac doesn't hold. A change signals Finder's working set for a vault shown there; Finder may keep previews it already
  drew until it asks again. A record written by a later build with a choice this one doesn't know loads as the default.
- **Not built: kept with the vault.** The owner's third option, sealed previews kept with the vault (in the bucket for a
  vault straight on a storage provider, on the hosting server for one hosted as an opaque vault, server#552), needs
  the format revision below. The setting is an enum with room for it; the app offers only the two values above.

**Stopped at for the owner: thumbnails in the bucket.** Storing each sealed bundle beside its object, so that another
Mac (after an adoption) has thumbnails without downloading originals, can't be done without a format change, so it is
not built:

1. *A key.* opaque_v1's allowlist (vl-vaultfmt `ObjectKeys.hpp`, held by `S3Store` and every server) has only `o/<uid>`
   and `.vaulthalla/{layout.json, root, seg/, key/, probe/}`; anything else is a foreign object. An `o/<fresh uid>` no
   entry names is what a blind rebuild places under `/Recovered` (a server's too), and the engine's GC never collects
   content objects.
2. *A reference.* A manifest segment entry would carry the bundle (object, generation, size, SHA-256, key version, the
   file generation it was made from): a new member, so writer revision 2 and the writer floor (vl-vaultfmt
   `docs/engine.md`, "The writer floor"), golden vectors, and vaulthalla-server round-tripping it.
3. *A kind.* A VHF1 kind for derived objects (say 4), so the reader's expectation can never take one for file content.
4. *Lifetime.* Purges and new generations delete the old bundle (the engine's purge list), and a server taking the
   vault over keeps or drops them.

Recommendation: decide it in vaulthalla-server (the shared format) as one vl-vaultfmt minor: the key class, the kind
and the entry member together. Desktop would then PUT each bundle after the file's write and fetch it for a dataless
file it has none for. A cheaper alternative with no format change: render on demand by downloading the original when
Finder asks (images and PDFs under a cap), which costs the bucket's egress per file; also the owner's call.

### Details and search (desktop#153, steps 2 and 3)

No server can describe or search a Desktop-held vault, so this Mac does it from what its own engine holds. This Mac ▸
Vaults ▸ **Browse…** opens a read-only browser of the vault's folders and files, with the Files info
sidebar's layout and fact list and a search field. It opens only while this app runs the vault's engine: while Finder
shows the vault the extension runs it (one engine per vault), and the button says to use Finder.

- **The tree** (`DesktopVaultTree.load`): the engine's working content (the last publish plus every local change) read
  from the state file on the engine's queue, no network, never on the main actor; the `Vault` is never kept past the
  read, so Finder can take the engine at any time. Live entries only (trashed ones and tombstones are left out, as Finder
  leaves them out). Each folder's totals (its own entries, the files and folders anywhere below it, their plaintext
  bytes) are summed once per read. It is read again whenever the session's change-log revision moves, and when Finder
  takes the engine or gives it back.
- **Details** (`DesktopVaultFacts`), in the server-backed sidebar's terms where the fact is the same, from the
  manifest only: Kind (from the name; the manifest records no MIME type), Size (a folder's: everything below it),
  Contains and In all (folders), Links to, Modified, Path, Vault, and "Kept by: This Mac"; for a file also "On this
  Mac" (no: the app's engine keeps no file contents, so the bytes are in the vault's storage), its encrypted size in
  storage, and the vault key version it is sealed under. A selection's total counts each byte once (a search can select
  a folder and a file inside it). **Left out**, never shown empty: when an entry was created (the manifest records no
  such time), who created or changed it, sharing and links, photo and media details (a server probes them), and any
  content hash: the manifest records the sealed bytes' SHA-256, but the engine's C API doesn't return it (the
  generation it does return is a random salt, not a hash, so it isn't shown as one).
- **The preview** is the one this Mac kept ("Thumbnails"), opened with the vault's key on each selection
  (`Vault.keptThumbnail`, reads only), when the vault's Previews setting is This Mac only; otherwise the type's icon.
- **Search by name** (`DesktopVaultTree.search`): over the whole vault, a substring of the name with case and
  diacritics ignored ("cafe" finds "Café"), names folded once per read and compared as bytes, off the main actor; a
  newer query or a newer tree cancels the running one, which stops at its next check (every 4,096 entries). It shows
  at most 1,000 results, shallower entries chosen first and then ordered as Finder orders names, with the total
  ("Showing 1,000 of N matches"). A result shows the folder it is in; double-clicking it opens that folder with it
  selected. 100,000 entries are read into the tree and searched in about half a second in a debug test build. **No
  index is written**: the names are held only in memory from the decrypted manifest, and nothing derived from them
  leaves the process or is logged.
- **Read-only**: nothing opens, downloads, Quick Looks, uploads, renames, moves or deletes in the browser.

**Remaining gaps against a server-backed vault** (desktop#153, step 4; each to be decided on its own):

1. Browsing, details and search in the app while Finder shows the vault (Finder's own Get Info and search apply then);
   the app would need the extension to answer it.
2. Opening, Quick Look, downloads, uploads, renames, moves and deletes in the app (Finder does them).
3. Photo and media details (dimensions, camera, duration), which a server probes; this Mac could read them only from a
   file it has in hand.
4. The content hash: a vl-vaultfmt C API change to return the manifest's SHA-256 of the sealed bytes.
5. Versions and the vault's trash in the app: the engine lists both; there is no view for them.
6. Search by anything but the name (content, kind, dates), and thumbnails in the browser's rows (only the sidebar shows
   the kept preview).
7. Previews of files this Mac never had in hand: the "kept with the vault" option ("Thumbnails"), which needs a format
   revision.
8. AI apps' permissions on a vault: built behind the feature switch. To an AI app this Mac is one more node, with the
   role the owner gave it on each vault ([`lite-node.md`](lite-node.md), "This Mac is a node to AI apps"); a vault
   Finder shows is served through the extension's File Provider service. Other users are out by decision: a vault
   here belongs to one macOS user, and a shared space is a server's vault.

### Unproven without a signed build

- Finder shows the sealed thumbnails of dataless files in a `desktop-<uid>` domain, and the extension's sandbox lets
  ImageIO, Core Graphics and AVFoundation read the clones in its container.
- The Developer ID profiles allow `<TEAM>.sh.vaulthalla.app.vault` for the app and the extension.
- The extension reads both items after login without UI, and while the screen is locked.
- The extension's Darwin notification reaches the app, and the marker file is written in the group container.
- Finder enumerates, opens, saves, renames and deletes in a `desktop-<uid>` domain; the agent's signal refreshes it.
- The move from the app-only group on a Mac that ran the earlier build.
- Browse…: its table, info sidebar, kept previews and search have only been compiled and unit tested, never seen
  running.
- The extension's engine service for AI apps (`VaultEngineService`): vended for a `desktop-<uid>` domain, reached by
  the app through `NSFileProviderManager`, each side's code signing requirement honored, Finder refreshed after a
  change made through it.

## Decisions (each with its undo)

1. **One vl-keykit in the app.** VLVaultfmt is compiled against VLKeykit's vl-keykit source and holds no vl-keykit or
   libcrypto. *Undo:* use the library's own `scripts/build-xcframework.sh` once both libraries pin the same vl-keykit.
2. **Vault keys and the bucket key in a group shared with the extension** (decided 2026-11-16, above). *Undo:*
   `VaultItems` over the app-only group, the entitlement lines removed, and the extension back to an XPC or app-run
   design.
3. **Vault key bytes from the seed.** vl-keykit keeps an opened vault key inside its handle and the engine's keys table
   needs bytes, so adoption opens the envelopes with the seed's recipient in VHRecovery's KEV1 (`CloudAccount.openVaultKeys`).
   *Undo:* a vl-keykit call that copies an opened key into a caller's buffer.
4. **Enroll before register.** Enrollment registers the vault; `POST /v1/vaults` follows as a no-op check. *Undo:* swap them.
5. **The engine's node id is the cloud installation id.** *Undo:* any stable per-Mac id.
6. **Uploads use sealed buffers in memory.** The engine streams them into one PUT up to the multipart threshold
   (decision 18) or sends bounded parts as they fill. The provider checks the signed payload hash of each request.
7. **Deletes go to the vault's trash**, as a server vault's delete does; Finder never purges. *Undo:* `purge` in `delete`.
8. **The app runs every held vault's `DeviceAccess`; the engine runs in the extension while Finder shows the vault.**
   *Undo:* `DesktopVaults.open(_:engine:)` with `engine: true` always, and no domain.
9. **The refusal signal is a marker file plus a Darwin notification.** *Undo:* `KeyRefusalSignal`; anything that
   reaches `DesktopVaults.followRefusals()`.
10. **Modules split for the extension** (`VHVaultKeys`, `VHVaultEngine`), re-exported (`@_exported`) by `VHCloud` and
    `VHVault` so their clients didn't change. *Undo:* fold them back, at the cost of the extension linking the cloud
    client.
11. **The ejection report goes as soon as the ejection is seen**, the vault converted in place on the cloud's last key
    (as a server converts in place and reports, vaulthalla-server `design/cloud/managed-remotes.md`), not after the switch
    to the person's key: that key can exist only once the ejection hands them the account, and the ejection waits for
    this report, so reporting after the switch would make every ejection wait its 72-hour deadline. A Mac that missed the
    ejection reports after its switch (the cloud takes a late report). *Undo:* in `DeviceAccess.stepLeaving`, report only
    in `.ownStorage`.
12. **The key check is one GET of the current root** and `vl_vaultfmt_root_open` (the vault's keys, its uid, the chain
    rules against the head this Mac knows), not an engine open, which may delete stray root versions (a write). *Undo:*
    `VaultBucketCheck.verify`.
13. **The person's key lives in the bucket key's items** (`origin: customer`, expiry 9999-12-31) and a refused one leaves
    a tombstone that still says the vault is theirs. *Undo:* `BucketKey.Origin` and `BucketKeyStore.isOwnStorage`.
14. **Labels are sealed to the cloud's verified current generation** (no unlock; any linked Mac can seal), resealed when
    the generation changes (`labelGeneration`), and sent best effort. *Undo:* `CloudAccount.sealLabel` over
    `heldStatement()`; throw from `DesktopVaults.sendLabel`.
15. **A rename changes the record, Finder's name and the label, not the manifest** (the engine's C API has no vault
    rename). *Undo:* none needed until the engine has one.
16. **Leaving managed storage is recorded on this Mac** (found in review, 2026-11-17): the first time the ejection is
    seen, `leftManaged` and the bucket's location go into the bucket key's metadata item, which is never deleted after
    that (`BucketKeyStore.delete` keeps it without the secret; an item written before the field decodes as managed).
    `DeviceAccess` starts from it in `leaving` or `needsOwnKey` and ignores the cloud's stops there, and
    `DesktopVaults.open` opens such a vault without a link (as the writer its record names), so the person's bucket
    and this Mac's vault keys can always be joined. *Undo:* `markLeftManaged`, `hasLeftManagedStorage` and the field;
    the phases then follow the cloud's view alone.
17. **The cloud's key is renewed while leaving** (2026-11-17; the cloud's side is vaulthalla-cloud managed-storage.md
    "As built" 32; tested against the fake and, by the drill's stage 5, the daemon): in `leaving`, at `renew_after`, the
    cloud's view read first (whatever its own refresh), then the same
    exchange as a held vault's, until the first 409 `ejecting` / `ejected`, a key view with
    `renewable_during_ejection` false, or the
    bucket `ejected`; that end is recorded (`renewalOver` in the bucket key's metadata) so no relaunch asks again. Other
    failures back off (from 30 s, doubling to 30 minutes, longer when a 429 says so) while the key is valid. A vault on the
    person's own key, or without a cloud key, asks for none. *Undo:* `renewWhileLeaving` and `renewalOver`; the key in
    hand is then the last from the moment the ejection is seen.

18. **Multipart above 64 MiB of sealed bytes** (2026-11-17), parts of `vl_vaultfmt_part_size`, four in flight, four tries
    each, up to 5 TiB ("Multipart uploads"). *Undo:* `Multipart.threshold = S3Store.maxSinglePut` and `maxObject` back
    to 5 GiB: one PUT up to 5 GiB, larger files refused.
19. **Part integrity is the SigV4 payload hash; the completed object is checked with one HEAD** (size, the completion's
    ETag and version), not by recomputing S3's ETag of ETags here (providers don't all promise MD5 part ETags). *Undo:*
    drop `verify` (trust the completion's answer), or add Content-MD5 per part.
20. **A lost completion is "outcome unknown", not repeated, and the upload aborted**; the engine writes the file again,
    and a completion that did land is an unreferenced version, as after a lost PUT. *Undo:* leave the upload for the
    next open's cleanup (no abort in `multipartUpload`'s completion catch), or settle by listing the key's versions for
    the completion's ETag (a store-side guess this design avoids).
21. **Uploads left behind are aborted at open, only from this Mac's own record, after 24 hours** by both clocks. *Undo:*
    `S3Store.cleanUpAbandonedUploads` back to the protocol's no-op (a bucket lifecycle rule
    `AbortIncompleteMultipartUpload`, which this Mac doesn't set, would then be the only cleanup).
22. **After a 401/403 a request is sent again only with another key**, waiting up to 14 s for one (`providerRefused()`
    first, as on every path). *Undo:* `attempt` without the refusal case: a refusal fails the upload at once.

## Key provenance: this Mac attests the versions it creates (2026-11-17)

A server takes a Mac's vault over canonically only if each key version is proven by its origin (vaulthalla-server
`design/encryption/03-metadata-recovery.md` §6.5; found by the drill, decided by Cooper 2026-11-17). So this Mac signs
for every key version it creates exactly as a server does, with vl-keykit's one implementation (`VHKeykit.Provenance`
over its C API; no Swift copy of the formats):

- **The origin**: node id = this Mac's Vaulthalla Cloud installation id; vault id = `macOriginVaultId(uid)`, a number
  derived from the vault uid in a server vault id's range (nothing stored). The key check is over that vault id.
- **The signing key**: an Ed25519 seed in the item `attestation-key` of the account's **app-only** keychain group
  (this device only, like the link and the account key); never in the group shared with the File Provider extension.
  Not the Secure Enclave: it signs only P-256, and the format is Ed25519. Made on first need; its id is derived from
  its public key, and every attestation carries the public key.
- **When**: creating a vault enrolls version 1 with its key check and attestation, before anything is stored. Opening
  a vault this Mac created (`adopted` false) enrolls them again, which backfills a vault enrolled before this change
  (the cloud lets the enrolling Mac fill a bare version once). An adopted vault's versions keep their original
  origin; this Mac attests only versions it creates (none yet: Desktop doesn't rotate).
- **What a server then proves**: the same rule as for a server's versions; a missing or wrong attestation is still
  `salvage_required` (the drill checks both).
- The bucket's root doesn't carry the attestation (the engine's C API takes a key check only, and its root names no
  producer vault id): the proof travels in the cloud's records, as a server's does in a kit or export.

## Not done, and what the contracts didn't give

- Keep Downloaded. The gaps listed under "Details and search". Thumbnails kept with the vault (in the bucket, or on a hosting server) for another Mac: the owner's
  third previews option, which needs a format revision ("Thumbnails" above).
- Multipart uploads are checked against the in-memory model, moto, and once against Backblaze B2 (2026-11-17, one
  6 GiB file with the app's settings: 1,230 parts of 5 MiB sent in 178 s; the completion answered in 0.41 s, far inside
  the 60 s no-progress bound, with an S3-style ETag ending `-1230` and `x-amz-version-id`; read back at its ends and
  middle, and by a fresh reader; nothing left open). Not against R2, and not at 10,000 parts (48.8 GiB and above); a
  completion that answers no version id takes the HEAD's when its ETag is the completion's. A lost completion that landed leaves an unreferenced content version (as a lost single PUT does): the
  engine's GC collects superseded segments and roots, not content objects.
- The cloud's contract on ejection: `managed-storage.md` "As built" 25 says a Mac "converts by using a key the customer
  makes in their own account", but the customer's account (and so the key) exists only after the ejection, which waits
  for the Mac's report; decision 11 settles it the server's way. Nothing tells the Mac when Backblaze hands the account
  over beyond the bucket's `ejected` state, and an ejection `refused` (an address Backblaze refuses) leaves the vault
  paused until the account holder starts it again.
- Opening a file or adding one while paused for the person's key: their bytes are in the bucket (no Keep Downloaded).
- Renewal while leaving (decision 17) is checked against the daemon by the drill's stage 5 (2026-11-17): renewed during
  the ejection, full access, no key asked after the destroy step. Two things it found, both fixed: the cloud lowered a
  renewal during an ejection to read and delete only, because billing leaves the subscription the ejection cancels
  `restricted` (vaulthalla-cloud managed-storage.md "As built" 32, "The ejection's own cancellation lowers nothing");
  and this Mac renewed on a view up to 15 minutes old, so a renewal due after the destroy step asked the cloud (answered
  409) where the view would have said `renewable_during_ejection` false (now read before every renewal, decision 17).
- The engine's C API: no paging of `vault_changes`, no list of a root's writers (the UI can't name who wrote), and
  after an adoption the old Mac stays a named writer, so purges never delete (vl-vaultfmt `docs/engine.md`, "Limits").
- vl-keykit: no export of an opened vault key (decision 3).
- The fake cloud has one installation, so the adoption test's "replacement Mac" is a fresh keychain and container on
  the same installation id.

## Tests

- `swift test --filter VHVaultTests`: SigV4 against AWS's SigV4 test suite cases; the engine through the C API on an
  in-memory B2-like bucket (the library's own C lifecycle, write conflicts, store failures, the state lock); the S3
  store's requests and answers; the engine-backed Finder replica.
- `swift test --filter Multipart`: `MemoryBucket`'s multipart model written from S3's API reference (part numbers 1 to
  10,000, MD5 part ETags, the ETag of ETags with the count, `EntityTooSmall` below the minimum part but the last,
  `InvalidPart` for a wrong or missing ETag, `InvalidPartOrder`, `MalformedXML`, `NoSuchUpload` after a completion or
  abort, ListMultipartUploads; a large file placed by its start as Backblaze orders it), with `S3Store` in front through
  `S3Wire` (the REST API as a local URLProtocol checking the key and the payload hash): the threshold (at it one PUT
  with the same request as before, above it parts, never a condition), the largest buffer and parts in flight, a part
  retried, a part failing for good aborted, a bad part ETag refused at completion, a lost completion (landed, not
  landed, a 503) unknown and aborted and never resent, a key renewed mid-upload (the parts sent kept) and refused
  mid-upload (reported, left recorded), the limits; the cleanup at `Vault.open` (a stale upload of this Mac aborted, a
  fresh one, a foreign one and a completed object untouched, a provider time too recent), and a refused upload
  cleaned up once a key works; the engine writing a large file in parts, a lost completion reported as
  `store_outcome_unknown` with nothing recorded, the file written again and read back after a re-anchor.
- `swift test --filter LocalThumbnailTests`: thumbnails made from tiny images and PDFs drawn in memory (sizes, no
  metadata kept, never enlarged), decode failures and caps answered with none, the time limit and cancellation, the
  sealing through the library (another object, vault or key, a flipped byte or a cut end refused; a key rotation
  read), the bundle's strict framing, the cache (sealed bytes only, mode 0600, another file's or version's refused,
  capacity), and the replica end to end (create, edit and download make them; Finder's sizes rounded; a cancelled
  request answers nothing; a vault that isn't open answers none). Video posters aren't covered (no video is made in a
  test).
- `swift test --filter ThumbnailSettingTests`: the per-vault choice (This Mac only by default, kept in the record and
  read by another reader of the file, none for a released or unknown vault; an older record and a later build's
  unknown value load), Off deleting the kept ones (and back on starting empty), Off in the replica (every id answered
  with no data, nothing copied, made or kept for a new file or a download), a thumbnail finished as they were turned
  off deleted, and a maker started while Off clearing what was left. `DesktopVaultLifecycleTests` covers the choice
  through `DesktopVaults` and stopping holding deleting them.
- `swift test --filter DesktopVaultTreeTests`: the tree from entries made in memory (trashed, tombstoned and
  unreachable entries left out, folder totals, paths), the sidebar's facts (what the manifest records and nothing else:
  no creation time, none when it records no time, a selection counting each byte once), search (case and diacritics,
  a decomposed query, folders found and trashed entries not, shallower entries first with the total, a superseded
  search stopping and a cancelled task getting nothing, 100,000 entries), the tree read through the engine, and the
  kept previews read for the current version only.
- `swift test --filter SharedKeysTests`: the shared-group stores (the extension reads, can't write), the item
  attributes, the move (first use, a crash between write and delete, a failed read-back, an old item that differs),
  the extension unable to reach the cloud client, the refusal signal, and an expired key with the app not running.
- `swift test --filter DesktopVaultHandOverTests`: the engine handed to Finder with the key still renewed here, and a
  signalled refusal followed.
- **The drill** (`tools/vaultfmt/desktop-drill.sh`, opt-in): Desktop's real client code against the real Vaulthalla
  Cloud daemon, moto, the portal and a Vaulthalla server on `ssh dev`, which vaulthalla-cloud's `ci/milestone --only
  desktop` brings up there (its `tests/milestone/README.md`, "Desktop-only vaults, end to end"; checkouts at
  `/srv/wave4-{cloud,server,portal}` on dev by default, synced from this Mac first). `LiveDesktopDrillTests` links this
  Mac, creates the account key and has it approved, creates a vault with `DesktopVaults.create`, writes, renames,
  trashes and publishes, lives through a renewal and an expired key refused by moto, has the bucket inspected and the
  portal read it back, then delivers a server's restore and sees the vault moved. Stage 5 takes a second vault through
  the account's ejection: recorded and reported at once, renewed during it, synced on the last key until it ends, a
  wrong secret and another bucket's key refused, the person's own key (an IAM key at moto scoped to the bucket) checked
  and switched to, a fresh reader with that key, and a relaunch with the daemon stopped (vaulthalla-cloud
  `tests/milestone/README.md`, stage 5). Everything stays in a
  `MemoryAccountItemStore` and a temporary container (no keychain item, no app data); the Mac reaches dev's loopback
  only, through tunnels on the same port numbers. About 30 minutes after dev's builds.
- `swift test --filter DesktopVaultsSeamTests`: the lifecycle through its two protocols alone (a local-directory
  backing and a recovery-seed custodian of the test's own, no cloud): created, listed from this Mac's records, opened
  again, its key recovered, released; and overlapping opens sharing one session.
- `swift test --filter "OwnBucketVaultTests|S3ProviderCheckTests"`: a vault in the person's own bucket (the real
  `S3Store` in the immutable layout over the in-memory S3 wire) with a recovery kit: nothing stored before the kit is
  confirmed or the bucket checked, a kit of another seed refused, the layout (opaque objects and the versioned head,
  create-only content), and the vault recovered from the bucket and kit alone after every local file and keychain item is
  gone, then written to; the kit's document read back by `RecoveryKit`; the bucket check (usable and left empty;
  conditions refused, a refused key, a bucket with files, no versions; every page and every version listed, an earlier
  check's leftovers cleaned up). `OwnBucketCreationTests`: a creation stopped at each step finishes or is discarded
  clean, and the sheet's secrets are forgotten on every exit.
- `swift test --filter DesktopVaultLifecycleTests`: the lifecycle against `FakeDeviceCloud` (extended from the daemon's
  `Enrollment.cpp` and `KeyManager.cpp`) with a bucket that checks the bucket key.
- `swift test --filter DesktopVaultLabelTests`: the label sealed on creation and a rename and opened with the real
  vl-keykit, never sent in the clear, sent again only for a new generation or a vault from before labels; other
  installations' labels opened; the cloud's refusals; names cut as a server cuts them (`FakeDeviceCloud` extended from
  Deployments.cpp's label route and `GET /v1/vaults`).
- `swift test --filter DesktopVaultEjectionTests`: the ejection against `FakeDeviceCloud` (extended from ManagedStorage
  `eject`, `ejection`, `reportConverted` and Jobs.cpp `ejectAccount`) and the B2-like bucket behind a provider that
  checks keys: converted in place and reported at once (the ejection finishes before its deadline), syncing until the
  cloud's key ends, paused with nothing deleted, the person's key refused (malformed, refused, another vault's bucket, an
  empty one) with nothing written, the switch after one read, no cloud key ever asked for again across a relaunch, a Mac
  away for the whole ejection reporting late, a refused own key pausing again, a relaunch with the cloud unreachable,
  answering unlinked or no longer knowing the vault (still waiting for the person's key, with the bucket's location, and
  taking it, through `DeviceAccess` and through `DesktopVaults.useOwnKey`), a key item from before the record
  decoding as managed, renewal while `ejecting` (a later end, a transient failure retried, the first 409 ending it for
  good across a relaunch), the key view's `renewable_during_ejection` false and the bucket `ejected` each ending it without a request, and no key asked once the
  person's own key is in use.
- `LiveLargeUploadTests` (opt-in, `VH_LIVE_S3_LARGE_GIB`; never in CI, and against a real provider only on the
  maintainer's go for that run): one file of that many GiB through the engine and the store's multipart path with the
  app's settings; it prints the provider's completion time, its ETag and whether the completion named the version, and
  reads back the file's ends and middle. Rehearsed against moto with
  `VH_LIVE_FILTER=LiveLargeUploadTests VH_LIVE_S3_LARGE_GIB=1 tools/vaultfmt/live-s3.sh <vaulthalla-cloud checkout>`.
- `tools/vaultfmt/live-s3.sh <vaulthalla-cloud checkout>`: opt-in, against moto on `ssh dev` (vaulthalla-cloud's
  `tests/live/s3dev-moto.sh`, credentials and signatures checked): a versioned bucket and a key scoped to it, a whole
  vault lifecycle through VHVault, a wrong secret refused; a multipart upload through the engine in a second bucket (the
  threshold lowered to 8 MiB, the library's 5 MiB parts, which moto's minimum part enforces: 26 MiB in six parts, the
  ETag's part count, read back by version and after a re-anchor, nothing left open); and `LiveS3EjectionTests`: a second bucket with two scoped
  keys standing in for the cloud's key and the customer's own, the whole ejection through `DesktopVaults` with the real
  `S3Store`, a wrong secret and the first bucket's key refused, the switch, and a fresh reader with the customer's key. The administrator key never leaves dev's container; the Mac
  reaches moto through an SSH tunnel to dev's loopback for the run only.
