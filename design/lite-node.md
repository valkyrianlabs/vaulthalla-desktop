# Desktop as a lite server

Status: **decided by the owner, 2026-12-14.** This document supersedes every earlier sentence that calls Desktop only a
client of the daemon, says a Desktop-held vault has "no server" or "no other users" as a matter of design, or ties
Desktop-held vaults to Vaulthalla Cloud (see "What this supersedes").

## The decision

Vaulthalla Desktop becomes a **lite server**: a slimmed-down Vaulthalla node of its own that works alongside servers or
fully on its own, in userland. Its vaults are its own, and its permissions are its own RBAC model. A paired server that
agrees by the handshake may host an **opaque backing** of a Desktop vault (ciphertext only; the server holds no usable
keys), and that is the only way a server ever holds one. A server never decides whether Desktop may create, own or
administer a vault. Code is shared with the server wherever possible.

The interface keeps **a clean split between local vault space and external node-management space**: *This Mac* (its own
vaults) and *Servers* (paired nodes, and everything Desktop does on them as a client).

**The principle:** when a capability is what a server is for (a readable mirror, people working in a vault on a server,
takeover, an S3 gateway, FUSE), the answer is "put that vault on a server", not a Desktop port. Such a vault lives on a
server as its core, and Desktop sees it in the Servers space as an external node. Features like these are where the
server differs from the lite Desktop; Desktop vaults run in userland, and duplicating server features onto them is out.

## What the lite server does and does not do

Does, for the vaults this Mac holds:

- **Keys**: made and kept on this Mac (the Desktop-held vault model, [`desktop-vaults.md`](desktop-vaults.md)); recovery
  through the account recovery key's envelopes and the recovery kit (`VHRecovery`, `VHKeykit`).
- **Files**: vl-vaultfmt's engine, the same C++ engine the server uses; in Finder through the File Provider extension,
  and in the app's browser.
- **Storage and backing**, chosen per vault by this Mac: a local directory or the person's own S3 bucket (the store
  adapters of PR #176), Vaulthalla Cloud managed storage, or an opaque backing on a paired server that agrees.
- **Access**: its own users, groups and roles, by the server's permission rules linked as a shared library.
- **Previews, details and search** of its own files, by the server's preview contract linked the same way.
- **Works with no server and, as a goal, with no Vaulthalla Cloud account.** Its vaults list, open and sync with no
  cloud link and no paired server (steps 4 and 5); creating one still needs Vaulthalla Cloud, the only backing and
  recovery custody built ("Creating a vault without Vaulthalla Cloud", below).

Does not, by decision:

- An S3 gateway, FUSE, or anything that needs a system-wide, always-on daemon. It runs while the app, its per-user
  background agent or its File Provider extension runs, as the logged-in user.
- **Keyed mirrors on a server.** A server never gets a Desktop vault's keys. A vault that needs a readable mirror,
  people working in it on a server, or takeover is a server's vault (the principle above).
- Let a server, a pairing or Vaulthalla Cloud decide whether this Mac may create, own or administer a vault. Pairing by
  itself never selects a host or transfers keys.

## The two spaces

| | **This Mac** (local vault space) | **Servers** (node-management space) |
| --- | --- | --- |
| What | the vaults this Mac holds: files, access, storage and backing, recovery, previews | paired nodes and what Desktop does on them as a client |
| Sidebar | the "This Mac" section (today: Vaults) | the "Servers" section: All Nodes, Recovery Keys (node vault keys in 1Password), each node and its pages (`NodeSection`) |
| App code | `App/Vaulthalla/Features/ThisMac/` | `Features/AllNodes`, `Features/NodePage.swift` and every per-node feature folder |
| Packages | `VHVaultKeys`, `VHVaultEngine`, `VHVault` | `VHContract`, `VHTransport`, `VHIdentity`, `VHNodes`, `VHFinder`, `VHLockbox`, `VHKeyBackup`, `VHMCP` |
| Finder | `desktop-<uid>` domains | `<node id>.<vault id>` domains |

Vaulthalla Cloud stays its own sidebar section: the account (link, plan, recovery key) spans both spaces. For This Mac
it is one backing and the recovery key's custody; for Servers it is the account's view of them (Cloud ▸ Servers, each
server's managed storage).

**Home**, the opening page, is the one place that shows both spaces together (below, "Home and the sidebar"). It is
app-level composition, in neither space.

## Package layering

```
app (composes both; owns Sparkle, payments, AppKit)
 ├─ composition: VHHome (Home's rules; links both spaces, linked by neither)
 ├─ This Mac:  VHVault ─ VHVaultEngine ─ VHVaultKeys
 ├─ Servers:   VHMCP, VHKeyBackup, VHFinder ─ VHNodes ─ VHTransport, VHContract, VHIdentity, VHLockbox
 ├─ shared:    VHCore, VHRecovery, VHKeykit, VHCloud, VHReports, VHAppLock, VHPageLayout,
 │             VHReplica (the File Provider replica seam), VHPreview (the preview contract in Swift),
 │             C++: VLVaultfmt (vl-vaultfmt), VLKeykit (vl-keykit), later the permission rules and the preview contract
 └─ app-only:  VHOnePassword, VHAgents (they spawn helpers)
```

Rules:

0. **This Mac owns its vaults; a backing and a custodian serve them.** `DesktopVaults` (VHVault) takes a
   `DesktopVaultBacking` (where a vault's ciphertext is kept: `readiness`, `writerID`, `place`, `connect` to a
   `VaultStore` and a per-vault `DesktopVaultLink`, `placedHere`, `release`) and a `DesktopVaultRecoveryCustody` (who
   can recover its key without this Mac: `readiness`, `envelope`, `record`, `reattest`, `recover`, `sendName`), and
   names neither Vaulthalla Cloud nor a server. Vaulthalla Cloud is one implementation of each, `ManagedStorageBacking`
   (managed storage; `DeviceAccess` is its link; leaving it for the person's own key) and `AccountKeyCustody` (KEV1 to
   the account recovery key, enrolment with this Mac's provenance, the sealed label, the keys of a vault placed here),
   which the app composes in. They live in VHVault beside the protocols: VHCloud is shared and VHVault links it already,
   and VHCloud linking VHVault back would be a cycle.
1. This Mac and shared modules never depend on Servers or app-only modules, directly or through anything they link.
   Nor on a composition module (VHHome), which links both spaces: only the app links it.
2. Servers modules may depend on This Mac modules (a node module implements a protocol the local space declares); never
   the reverse. The app wires the two together.
3. **An opaque backing on a paired server is a store adapter the local space owns**: a `VaultStore` over the immutable
   object layout (#176), whose bytes travel through a small transport protocol declared in the local space. The node
   space only implements that transport over the paired session; it never sees a key, a name or a path, and never
   chooses the backing.
4. Shared C++ libraries plug in as binary targets built from pinned source (`tools/<library>/`, as `tools/vaultfmt/`
   and `tools/keykit/` do), wrapped by a This Mac or shared Swift module, never reached through `VHNodes`/`VHContract`.

`Tests/VHBoundaryTests/SpaceBoundaryTests.swift` enforces rule 1 and the store constraint below, from `Package.swift`
and the sources, and keeps every module placed in a space. Rule 1 holds without exceptions: the test's exception
lists (package edges and app files) are empty, and nothing is ever added to them. The graph broke rule 1 in three
edges when this document was written, removed by steps 2 and 3:

| Edge | Why it was there | Removed by |
| --- | --- | --- |
| `VHVaultEngine → VHTransport` | the thumbnail sizes (`VaultLanes.thumbnailSizes`) | step 2: `PreviewContract` in `VHPreview` |
| `VHVault → VHNodes` | `FileInfoFact` for the browser's facts (`DesktopVaultFacts`) | step 2: `FileInfoFact` and `FileInfoLayout` in `VHPreview` |
| `VHVaultEngine → VHFinder` | `EngineReplica` implemented VHFinder's replica seam; `DesktopVaultDomainID` lived there. VHFinder pulls in VHNodes, which spawns processes (`LocalPairing`) and links VHOnePassword | step 3: the seam in `VHReplica` |

The app's This Mac folder had two such files, `DesktopVaultBrowser.swift` (VHNodes, now VHPreview) and
`DesktopVaultsModel.swift` (VHFinder, now VHReplica). Step 1 removed `VHVault → VHFinder`, which nothing used.

## The store-variant constraint

Desktop stays a directly distributed, unsandboxed app that handles its own payments. A later Mac App Store or iPhone
variant would be a separate target using in-app purchase. So everything the This Mac space links (rule 1's modules and
all they reach) spawns no process, imports neither Sparkle nor AppKit, and names no path outside the app's container;
the test checks the sources for each. Payments stay in the app. This extends `cloud-storage.md`, "Structure for the
later store app".

## The app today

With `DesktopVaultsFeature` off (the default, and every release so far) this Mac's own vaults show nowhere; Home and the
Servers heading show either way, and Vaulthalla Cloud ▸ Storage lists the vaults a Mac keeps read-only, as released.
With it on:

- **The app owns this Mac's vaults** (`AppModel.thisMacVaults`, a `DesktopVaultsModel` over `DesktopVaults`), built at
  launch from Vaulthalla Cloud's backing and custody whether or not the Vaulthalla Cloud section shows, and started at
  once: every vault this Mac's records hold is opened (one that can't reach its backing yet, a managed vault while this
  Mac isn't linked, opens at a later refresh; one that left managed storage opens unlinked, as before).
- **The This Mac section shows whenever the feature is on**: with no cloud link and no paired server too.
- **This Mac ▸ Vaults** (`ThisMacVaultsView`) lists this Mac's own records (`DesktopVaultRecord`s it holds), each with
  where its files are stored (Vaulthalla Cloud managed storage, or the person's own provider account once it left), its
  state, Show in Finder, Browse…, Rename…, Previews, the person's own key once it left, and Stop Holding… (not for a
  vault that left: its storage is the person's). Vaulthalla Cloud only adds what it knows to a vault in its managed
  storage, while its section shows: the storage's state and this Mac's key. **New Vault in Managed Storage…** shows
  while the Vaulthalla Cloud section does; otherwise one line says new vaults need it for now.
- **Home's This Mac summary** and the **Recovery Keys "This Mac" group** list the same records (the group's coverage
  line is the cloud's report, or "Not checked" without it).
- **Vaulthalla Cloud ▸ Storage** keeps the account's view of the vaults this Mac doesn't hold: those another Mac holds,
  those this Mac stopped holding or lost, and a vault the account holder placed here that waits for **Sync on This
  Mac**; Home's "waits to sync" row opens it there.

## Home and the sidebar (decided by the owner, 2026-12-14)

The owner's answers to the open questions of step 10:

1. The local space is named **This Mac**.
2. The sidebar's order: **Home** first; then **This Mac**; then a **Servers** heading over All Nodes, Recovery Keys and
   the nodes (with Add Node… at its end); then **Vaulthalla Cloud**. All Nodes and Recovery Keys keep their pages.
3. The opening page is "a dashboard/metrics page that consolidates the external nodes summary with the local desktop
   vaults summary": one page over both spaces that still looks clean with nothing paired.

Built (`App/Vaulthalla/Features/Home/HomeView.swift`, its rules in `Sources/VHHome/HomeDashboard.swift`, tested in
`Tests/VHHomeTests`):

- **Home** is the first sidebar row and the page the window opens on: a fresh window, a restored window that wasn't on
  a node's page, a reset window and the fallback when the selected node is removed. A window restored on a node's page
  still opens there, and notifications, the menu bar and `vaulthalla:` links still go where they went.
- **Nothing paired and no vault on this Mac**: a greeting, not panels of zeros. One sentence on what Desktop does, **Add
  Node…**, **Pair This Mac…** for each saved node not paired yet, and **Vaults on This Mac** only while the This Mac
  section shows. While this Mac's own server is being set up, it says so instead.
- **Otherwise**: tiles (This Mac's vaults; servers online; vaults, storage used and open sync conflicts on the servers,
  "not available" until a node reported them), one **Needs attention** list over both spaces, and a **This Mac** panel
  beside a **Servers** panel. This Mac lists each vault it holds (from this Mac's own records, as step 5 makes This Mac
  ▸ Vaults do), where its files are stored (Vaulthalla Cloud or the person's own storage), whether Finder shows it, and
  its state; a vault waiting for its key, paused, refused, stopped or needing a newer Vaulthalla needs attention, as do
  vaults placed here that wait to sync (that row opens Vaulthalla Cloud ▸ Storage, where Sync on This Mac is). Servers lists each saved node with its connection, its health (the daemon's
  status and unattended counts) and the vaults, storage and open conflicts it reported; a revoked Mac, a node needing
  pairing again, an incompatible node, a node unreachable past the menu bar's grace period and each unattended error or
  warning of an online node need attention. Each row opens the page where it can be dealt with.
- With `DesktopVaultsFeature` off (the default) Home says nothing about this Mac's vaults.
- Home asks nothing itself: the servers' figures are those the fleet monitor keeps for the menu bar (health every
  minute, the slow figures every five), and ⌘R asks every online node now.

Left out: the size of this Mac's vaults and the storage they use (no existing call gives it per vault: Vaulthalla
Cloud reports the account's usage as a whole, servers' managed storage included), and any This Mac figure beyond each
vault's state. Left to All Nodes: S3 spend, and recent activity, which fans out over every vault of every node and which
the fleet monitor doesn't fetch.

## Steps left, one pull request each

1. *(Done.)* The two spaces in the docs and agent instructions; the boundary test; This Mac ▸ Vaults behind the
   feature switch.
2. *(Done.)* **The preview contract.** A shared module, `VHPreview`: `PreviewContract.thumbnailSizes` and
   `thumbnailSize(covering:)` (formerly `VaultLanes`'), the Swift mirror of the server's preview contract
   (`core/include/preview/contract/`, default sizes 128, 256 and 512), replaced in that one place once the contract is
   a shared C library (rule 4); and the info sidebar's `FileInfoFact` and `FileInfoLayout` (formerly VHNodes'), which
   both spaces' browsers use. Removed `VHVaultEngine → VHTransport` and `VHVault → VHNodes`.
3. *(Done.)* **The replica seam without nodes.** VHFinder split in two. `VHReplica` (shared, depends on VHCore only):
   `FinderReplica` and what crosses it (`FinderChanges`, `FinderPartialFetch`, `FinderTemplate`, `FinderChangeset`,
   `FinderModified`, formerly nested in `VaultReplica`), the items (`FinderItem` and its ids, versions, kinds,
   capabilities and content policy), `FinderError`'s cases, `SyncAnchor` and `EnumerationPage`, `ExtentReader`, the
   replica store (`ReplicaStore`, `ReplicaLocation`), and both kinds of domain identity (`VaultDomainID`,
   `VaultDomain`, `DesktopVaultDomainID`). `VHFinder` keeps the node half: `VaultReplica`, `NodeLink`, `FilesLink`, the
   thumbnail fetcher, pins, conflicts, domain registration and the extension's readiness, plus `FinderError`'s
   mappings of the node's refusals and `FinderItem`'s initializers from the daemon's entries. Removed
   `VHVaultEngine → VHFinder`; the File Provider extension links the two halves separately.
4. *(Done.)* **The lifecycle without the cloud.** `DesktopVaults` takes a `DesktopVaultBacking` and a
   `DesktopVaultRecoveryCustody` instead of `CloudClient`/`CloudAccount` (rule 0); Vaulthalla Cloud's implementations
   are `ManagedStorageBacking` and `AccountKeyCustody`, in VHVault (rule 0 says why not VHCloud). `AppModel` owns the
   This Mac model, so the section shows whenever the feature is on. `DesktopVaultsSeamTests` runs the lifecycle over a
   local-directory backing and a seed custodian of its own, with no cloud.
5. *(Done.)* **This Mac lists its own records.** This Mac ▸ Vaults, Home's summary and the Recovery Keys group list the
   registry's `DesktopVaultRecord`s, with the cloud's storage and key lines as a backing detail; `CloudMacVaultsPanel`
   shrinks to the account's view of the vaults this Mac doesn't hold and stays in Cloud ▸ Storage.
6. **A backing and a custodian chosen at creation**: a local directory, the person's own bucket (#176's adapters) or
   managed storage, and the recovery of a vault with no cloud account. Needs the owner's word (below).
7. **Desktop's own access.** Link the server's extracted permission rules as a binary target; a This Mac access module;
   This Mac ▸ Access.
8. **Previews and search** through the shared preview contract (the remaining gaps of desktop#153).
9. **An opaque backing on a paired server** (desktop#152): the transport protocol in the local space, its node-space
   implementation over the paired session, and the server's agreement by the handshake.
10. *(Done: "Home and the sidebar" above.)* The sidebar's final shape and the opening page.
11. **Store readiness on the node side**: `LocalPairing` and `LocalNodeAutopair` out of `VHNodes` (as `cloud-storage.md`
    plans), so a sandboxed target can link the Servers space too.

### Creating a vault without Vaulthalla Cloud (open, for the owner)

Steps 4 and 5 make a vault this Mac holds independent of the cloud once it exists; creating one still goes through
Vaulthalla Cloud because it is the only backing and the only custodian built. What exists for the rest, and why it
isn't wired:

- **Backings.** `LocalOpaqueStore` (#176) keeps the immutable object layout in a local directory, with no account;
  `S3Store` reaches the person's own bucket, immutable only after the provider is verified for create-only writes and
  native versions (`desktop-vaults.md`, "Storage and migration"). A directory inside the app's container survives
  nothing that loses this Mac; one outside it (an external disk, a NAS) breaks the store-variant constraint unless it
  is a folder the person picks (a security-scoped bookmark). The person's own bucket needs a key-entry and
  provider-check sheet like the ejection's, for a bucket with nothing in it yet.
- **Recovery without a cloud account.** No existing mechanism is wired for it: the account recovery key is the cloud's;
  `VHRecovery` reads recovery kits and seeds but Desktop writes none (a kit with a per-vault seed, its KEV1 envelope kept
  in the vault's storage beside the key, is the server's way and uses only existing formats, but Desktop would have to
  write `vh.recovery-kit` documents, through vl-keykit's `kit.hpp` or VHRecovery); 1Password key backup (`VHKeyBackup`)
  is node-space and backs up a node's vault keys, not this Mac's; and "no custodian" means the vault is lost with this
  Mac (its keys are this-device-only keychain items).
- **Recommendation:** a per-vault recovery kit as the custodian for a vault with no cloud account (a fresh recovery
  seed, KEV1 envelopes in the vault's own storage, the kit printed or saved to 1Password as servers' kits are, its
  offline copy confirmed before anything is stored, as managed storage requires of the account key), and the person's
  own bucket as the first backing without the cloud; a local folder outside the container only once the store
  variant's rule for it is decided. Each is one implementation of rule 0's protocols; nothing in `DesktopVaults`
  changes. Not built until the owner decides the default custodian and the creation sheet's choices.

Not done, by decision: keyed mirrors of a Desktop vault on a server; an S3 gateway or FUSE for Desktop vaults; any
server feature ported to Desktop vaults where "put that vault on a server" answers the need.

## What this supersedes

- `architecture.md`, the opening ("Desktop holds no business logic"): true for the Servers space only; amended in place.
- `desktop-vaults.md`: "Share links and other users: there is no server" (fixed in place: Desktop's own access, not
  built); its app paths (now `Features/ThisMac`). Its introduction's "a vault with no server" is rewritten by #176.
- `cloud.md`, "Desktop-held vaults": a vault is not defined by managed storage (fixed in place); `cloud-storage.md`,
  "Wave 4 allowance": "vaults that have no server" means no server *holds their keys*, not that Desktop is no server.
- Issue text quoted in those documents (desktop#152, #153): #152's hosting is an opaque backing only; #153's "light
  node" is this lite server's previews, details and search.
