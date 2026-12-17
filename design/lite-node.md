# Desktop as a lite server

Status: **decided by the owner, 2026-12-14.** This document supersedes every earlier sentence that calls Desktop only a
client of the daemon, says a Desktop-held vault has "no server" or "no other users" as a matter of design, or ties
Desktop-held vaults to Vaulthalla Cloud (see "What this supersedes").

## The decision

Vaulthalla Desktop becomes a **lite server**: a slimmed-down Vaulthalla node of its own that works alongside servers or
fully on its own, in userland. Its vaults are its own, each owned by the one macOS user whose account holds it. A paired server that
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
  through the account recovery key's envelopes (a vault in managed storage) or the vault's own recovery kit (a vault
  made with no cloud account; `VHRecovery`, `VHKeykit`).
- **Files**: vl-vaultfmt's engine, the same C++ engine the server uses; in Finder through the File Provider extension,
  and in the app's browser.
- **Storage and backing**, chosen per vault by this Mac: a local directory or the person's own S3 bucket (the store
  adapters of PR #176), Vaulthalla Cloud managed storage, or an opaque backing on a paired server that agrees.
- **Access**: one owner, the macOS user whose account holds the vault, and nobody else. An AI app may be granted limited
  permissions on a vault, judged by the server's permission rules linked as a shared library ("Access: one owner", below).
- **Previews, details and search** of its own files, by the server's preview contract linked the same way.
- **Works with no server and no Vaulthalla Cloud account.** Its vaults list, open and sync with no cloud link and no
  paired server (steps 4 and 5), and one is created and recovered with none: the person's own bucket and a per-vault
  recovery kit (step 6, "Creating a vault without Vaulthalla Cloud", below).

Does not, by decision:

- An S3 gateway, FUSE, or anything that needs a system-wide, always-on daemon. It runs while the app, its per-user
  background agent or its File Provider extension runs, as the logged-in user.
- **Users and groups.** Nobody is added to or removed from a Desktop vault. Two people on one Mac use two macOS
  accounts; a shared space is a server's vault. They can share a server and still keep their own vaults here.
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
| Packages | `VHVaultKeys`, `VHVaultEngine`, `VHVault`, `VHVaultAccess` | `VHContract`, `VHTransport`, `VHIdentity`, `VHNodes`, `VHFinder`, `VHLockbox`, `VHKeyBackup`, `VHMCP` |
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
 ├─ This Mac:  VHVault ─ VHVaultEngine ─ VHVaultKeys; VHVaultAccess (AI apps' grants) ─ VHVaultKeys, VLRbac
 ├─ Servers:   VHMCP, VHKeyBackup, VHFinder ─ VHNodes ─ VHTransport, VHContract, VHIdentity, VHLockbox
 ├─ shared:    VHCore, VHRecovery, VHKeykit, VHCloud, VHReports, VHAppLock, VHPageLayout,
 │             VHReplica (the File Provider replica seam), VHPreview (the preview contract in Swift),
 │             C++: VLVaultfmt (vl-vaultfmt), VLKeykit (vl-keykit), VLRbac (vl-rbac, the permission rules),
 │                  later the preview contract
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
  launch from two keepings, the person's own bucket with a recovery kit (always) and Vaulthalla Cloud's backing and
  custody (when the build has a cloud client, whether or not the Vaulthalla Cloud section shows), and started at once: every vault this Mac's records hold is opened (one that can't reach its backing yet, a managed vault while this
  Mac isn't linked, opens at a later refresh; one that left managed storage opens unlinked, as before).
- **The This Mac section shows whenever the feature is on**: with no cloud link and no paired server too.
- **This Mac ▸ Vaults** (`ThisMacVaultsView`) lists this Mac's own records (`DesktopVaultRecord`s it holds), each with
  where its files are stored (Vaulthalla Cloud managed storage, or the person's own provider account once it left), its
  state, Show in Finder, Browse…, Rename…, Previews, the person's own key once it left, and Stop Holding… (not for a
  vault that left: its storage is the person's). Vaulthalla Cloud only adds what it knows to a vault in its managed
  storage, while its section shows: the storage's state and this Mac's key. **New Vault…** needs no cloud link: the
  person's own bucket and a recovery kit, with Vaulthalla Cloud managed storage as a second choice while its section
  shows; **Recover a Vault…** brings one back from its bucket and kit. A vault in the person's own bucket shows the
  bucket, "Recoverable with its recovery kit" (saved in 1Password, or by you), and **Replace Key…**.
- **Home's This Mac summary** and the **Recovery Keys "This Mac" group** list the same records (the group's coverage
  line is the cloud's report, or "Not checked" without it; for a vault in the person's own bucket, "Recovery kit" and
  where it was saved ("Not covered yet" until its creation finished), and Home's row says "Your own storage · Kit in 1Password" or "Kit you keep").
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
6. *(Done, but for a local directory.)* **A backing and a custodian chosen at creation**: the person's own bucket with a
   per-vault recovery kit, or managed storage with the account recovery key ("Creating a vault without Vaulthalla
   Cloud", below). A local directory waits for the store variant's rule on folders outside the container.
7. *(Done, behind the feature switch.)* **AI apps' permissions** ("Access: one owner", below). *Part A:* vl-rbac linked
   as `VLRbac` (`tools/rbac/`), roles and grants (`VHVaultAccess`), the shared role editor and the grants' page. *Part
   B:* This Mac as a node to AI apps: the app's local service, the wire and the bridge ("This Mac is a node to AI
   apps", below), its file tools from the shared library vl-mcp (`tools/mcp/`), which servers will offer too. Nothing of
   it is seen on hardware yet.
8. **Previews and search** through the shared preview contract (the remaining gaps of desktop#153).
9. **An opaque backing on a paired server** (desktop#152): the transport protocol in the local space, its node-space
   implementation over the paired session, and the server's agreement by the handshake.
10. *(Done: "Home and the sidebar" above.)* The sidebar's final shape and the opening page.
11. **Store readiness on the node side**: `LocalPairing` and `LocalNodeAutopair` out of `VHNodes` (as `cloud-storage.md`
    plans), so a sandboxed target can link the Servers space too.

### Access: one owner (decided 2026-12-17; built)

The owner's words: "keep it restrictive as its pure userland"; a vault here is "strictly that users userland space. If
they want to have elaborate user accounts and such, that is what server is for."

- **The owner** is the macOS user. Everything the app and Finder do for them is theirs to do; no role is evaluated for
  them, and there is no user, group or admin role on Desktop.
- **AI apps** (`AgentClient`) are the only other permission holders. Each has at most one vault role per vault, in
  vl-rbac's role format, judged by vl-rbac's evaluator (`vl_rbac_decide` with only `own` set). No role, an unreadable
  one or any failure: refused. A new vault, and a newly added app, start with nothing.
- **Roles, as elsewhere.** Giving an app access to a vault starts it at Reader, the default; the owner changes it there,
  to a basic role (vl-rbac's presets: Reader, Contributor, Editor...) or to a custom one. A custom role starts from any
  role and is edited permission by permission, is saved once and can be used for any app and vault. A grant may carry
  path overrides (allow or deny, by folder or glob), as a vault assignment on a server does. The editor is the one the
  Servers space uses for vault roles, moved to shared code, not a second one.
- **Only permissions that do something here are offered.** File and folder permissions are. Role management, sync and
  sharing permissions are not: an app never gives access, and this Mac's vaults have no shares. No role reaches keys,
  recovery material, storage settings, grants, or a vault's creation and removal.
- **The tools follow the role**: list, search, describe and read; and with the permission, write, create folders, rename,
  move, copy and delete. A delete goes to the vault's trash, never further, and asks for the same confirmation a
  server's destructive tools ask for. To the AI app, this Mac is one more node ("This Mac is a node to AI apps").
- **The app enforces.** One process holds a vault's engine (the app, or the File Provider extension while the vault is
  in Finder), so `vaulthalla-mcp` asks the app over a local socket and holds no key, engine or grant. The app accepts
  only a peer running as this user and signed as Vaulthalla's own bridge. With the app closed, or locked with AI apps
  paused, the tools say so and nothing is read.
- **Grants live in the app's own keychain group**, not in a file: an AI app with a shell could edit a file and widen
  its own role.
- **What this does not stop.** The bridge is told which app it serves by its registration (`--client`), so another
  program of the same user can start it under another app's name. And a vault shown in Finder is files on this Mac: an
  app macOS lets into that folder reads them without asking Vaulthalla. A grant limits what an AI app can do through
  Vaulthalla; it isn't a sandbox around programs running as the owner. The grants' page says so.

**Built (step 7, part A).** Behind `DesktopVaultsFeature`; part B (below) serves it to AI apps.

- **vl-rbac** is linked as `VLRbac.xcframework`, built by the library's own Apple build from a pinned, committed
  source (`tools/rbac/`), exporting only `vl_rbac_*`.
- **`VHVaultAccess`** (This Mac space): `AccessPermissions` is the one rule of what an app can hold here, the 16 file
  and folder permissions (`vault.fs.files.*`, `vault.fs.directories.*`, sharing excluded). Every role is rebuilt from
  those alone before it decides (`stripped`), presets included, so role management, sync and sharing are never granted;
  a permission the catalogue adds is hidden and denied until it is placed there (its tests fail until it is). **Basic
  roles** are the presets that still differ once stripped, each the first in the library's order: Guest, Reader,
  Contributor, Editor and Manager (Power User and Full strip to Manager, Role Manager and Sync Operator to Reader,
  Implicit Deny to nothing; "None" is no grant). **Custom roles** are kept in the library's role JSON. A **grant** is app
  × vault → role, path overrides (checked by the library's tokenizer when added) and on/off; giving access starts at
  Reader. `AIAppGrants.decide` is the part B question ("may this app do this here?"), allowed or refused with the reason
  in words, and `visible` leaves out entries an app may not see (the library's Lookup per entry). Every decision is
  `vl_rbac_decide` with only `own` set. The library matches a name in either Unicode spelling, as
  a Mac stores it either way.
- **The store** is one item (`sh.vaulthalla.app.ai-access`) in the app-only keychain group (the file keychain in a build
  without the entitlement), a versioned document (`vh.ai-access`, version 1). A newer version, damage (not the format, or
  ambiguous: two grants for one app on one vault) or a keychain that doesn't answer refuses every request, says so on the
  page, and is never written over; only a damaged one can be discarded, and only on the owner's Start Over. An edit
  re-reads the item and writes only if it is unchanged.
- **The page** (This Mac ▸ Vaults ▸ AI Apps…): each AI app with whether its bridge is added (Settings' check), Give
  Access, the role picker (None, basic roles, custom roles, New Custom Role…), on/off, Folder Rules… (the shared
  override editor) and what the grant lets it do in plain words. **AI App Roles…** manages custom roles in the shared
  role editor (`Features/RoleEditing`, which the Servers space's vault roles and overrides use unchanged); saving an edit
  says how many grants it changes, and deleting a role in use asks where its grants go (another role, chosen by the
  owner, or no access). The page says how an app reaches the vault (This Mac as one of its nodes, Vaulthalla open and
  not paused), and it carries the two
  limits above. Stopping holding a vault, or discarding an unfinished one, removes its grants.

### This Mac is a node to AI apps (decided 2026-12-17; built, step 7 part B)

The owner's words: "The AI apps should function just like the nodes MCP does. Needs full rbac so certain vaults and
paths can be restricted for agents", and, for servers, "Yes, servers too. If it can be shared code lib like the rest of
the shared code that would be cool." So to an AI app this Mac is one more node, with a node's tool names, fields and
result shapes, and the file tools are shared code that servers will offer too.

- **One story.** `nodes_list` lists This Mac (id `this-mac`, reserved: registry ids are `local-<uuid>` and a daemon's
  id is a UUID; name "This Mac"; `kind: "this_mac"`; no host, port or pairing) when the feature is on and the app has an
  enabled grant on a vault held here, and says whether it is reachable (Vaulthalla open and not paused). It is a value of
  the `node` argument like any node, through the bridge's catalog, resolution and failure paths (`ToolCatalog` takes a
  `ToolTarget`, never a fake `Node`; This Mac is never in the registry, so the Servers space never sees it). A paired
  node also named "This Mac" makes the name ambiguous and stays reachable by its id.
- **The tools**, with the server's names and meaning (`core/usage/src/contract/operations.cpp`; an MCP tool is the
  operation id with `_`): `vaults_accessible_list`, defined exactly as a node defines it (pinned by a fixture from the
  server's catalog), so the bridge lists it once for nodes and This Mac; its rows keep the server's `AccessibleVault`
  field types for the fields that exist here (`name`, `vault_uid`, `browse`, `manage`, `via`, `is_active`) and add
  `role` and `in_finder`. And the file tools, vl-mcp's (`tools/mcp/`, `VLMcp.xcframework`, the library
  vaulthalla-server shares): `fs_list {vault, path, limit?, cursor?, search?}` (a file's path shows that entry, which
  needs Read on it; a folder's entries come folders first, then by name as bytes; `search` finds names below path,
  ASCII letters in either case, ordered by name, then path; pages carry the key of the last entry shown as their
  cursor), `fs_read {vault, path, offset?, length?, encoding?}`
  and `fs_write {vault, path, data, encoding?, replace_version?}` (at most 256 KiB a call; a write never creates
  missing folders; replacing needs the version last read and no human confirmation, as `vh fs put --overwrite`; the
  engine keeps both sides of a write that meets another edit, so the version is compared first and a stale one is
  `changed`), `fs_mkdir {vault, path}`, `fs_rename {vault, path, to}` (also moves, as `vh fs mv`: Rename within a
  folder, Move plus creating there into another; never replaces), `fs_copy {vault, path, to}` (Copy on every source,
  Read on source files, creating at each destination, all decided first; the engine has no copy, so each file is read
  and written again, and a copy that fails halfway goes to the vault's trash) and
  `fs_delete {vault, path, recursive?, confirm}` (destructive: the node's `needs_confirmation` until
  `confirm: {"destructive": true}`; to the vault's trash). `vault` is the `vault_uid` that `vaults_accessible_list`
  gives, or a name, ASCII letters in either case (this Mac's vaults have no number: an integer is read as a name).
  Entries carry name, path, kind (file, folder,
  link), size, modified and version. A refusal is a code and which of the request's paths it is about (not_found,
  denied, exists, changed, not_empty, read_only, busy, unsupported, too_large, is_folder, not_folder, no_space,
  into_itself, unavailable, vault_not_found, vault_ambiguous, is_link, bad_cursor, failed); the library words it, naming
  only the request's own paths. A move, rename or copy that would make anything readable that wasn't (a folder's List,
  Read or Lookup; a file's Preview, Read or Lookup) is refused, and one of a whole folder is done only if nothing in the
  vault changed since it was decided. `vh_help`, `vh_read` and `vh_run` aren't offered here (no `vh` command line), and
  say which tools to use instead.
- **One flow, the library's.** The app runs vl-mcp's prepare and its flow (`vl_mcp_run`) on every call: the bridge
  carries calls as they came and validates nothing, and one wire request kind (`tools/call`) carries them. Which vault
  was named, which refusal comes first and what it is about, hidden equals missing, taken names, the not-empty rule,
  the version compare, listing order, cursors and search are vl-mcp's, the same as vaulthalla-server's (its
  conformance table runs through the app's own entry point in `VHVaultAgentsTests`). Storage and every permission
  answer are the app's (`FileHost`): what the app sees, whether it may be told a path holds nothing, and what a
  delete, rename, move or copy of a folder carries are vl-rbac's tree rules over the vault's tree, read once per call,
  with a judge whose every answer is `AIAppGrants`'. A Linux app answers the same questions over its own storage.
- **The engine is async, the flow isn't.** Each call's flow runs on a thread of the app's own (at most 4 at once, 2 per
  AI app; more wait their turn without holding a thread), never the main thread or Swift's pool, and blocks there on
  each engine operation. A caller that goes away (the bridge's 120-second limit, the connection closed) gets its
  answer at once: a waiting call never runs, a running one stops at its next question. An engine that doesn't answer
  in 120 seconds fails the call and frees its thread; the operation is left to finish, and holds nothing of the call's.
  A copy runs as one engine task, so a copy stopped halfway still sends what it made to the vault's trash.
- **RBAC is the whole limit**: per app, per vault, a role plus folder rules, all 16 offered permissions, decided by
  `AIAppGrants` on the resolved target right before acting. A tool is listed only when some grant allows it somewhere.
  No enabled grant on a vault: that vault doesn't exist for the app, in lists, errors and counts. An entry the app may
  not look up, or one inside a folder it may not, answers exactly as a missing path does, byte for byte: `not_found`
  where the app may list the nearest folder above that it sees, `denied` elsewhere (so a path through a file is
  `denied`: a file can't be listed). Listings, searches and counts leave it out. Refusals name the action, never
  another path, a folder rule or a role. Permissions come first: creating, copying or renaming onto a taken name is
  `denied` before `exists`. Copy, move, rename and delete of a folder are refused when anything below would be refused
  for that action, or is hidden, in the words a refusal of the folder itself has. Creating where a hidden entry has
  the name is refused as "may not add" (the one thing a refusal can't hide is that something stopped it). A vault
  without an engine now is `unavailable`, and only the vault a call names is opened: a call never opens the
  others an app may use.
- **The app enforces, the bridge carries.** `vaulthalla-mcp` links none of `VHVaultEngine`, `VHVault`,
  `VHVaultAccess` (the boundary test holds it). It reaches the app over a Unix socket in the App Group container
  (`ai/v.sock`, the folder 0700, the socket 0600; `VHAgentWire`, shared), one request per connection, after checking
  the app's code signature by its audit token; the app accepts only Vaulthalla's bridge the same way (same user, same
  team, identifier `sh.vaulthalla.app.mcp`). A build without a team refuses every peer in release and accepts same-user
  peers in DEBUG. Frames are bounded (8 MiB), and so are connections (8 at once, more are told busy), reading, writing
  and the time a request may take. With the app closed the tools say Vaulthalla must be open (This Mac stays listed,
  not reachable, from the app's hint file `ai/clients.json`, which grants nothing); the app is never launched. While it
  is locked with AI apps paused, the bridge refuses first and the app refuses too. Grant, lock and vault changes post
  a Darwin notification, and bridges send `tools/list_changed`.
- **Vaults shown in Finder.** The File Provider extension holds the engine then, so the app sends it the requests it
  decided, through a File Provider service the extension vends (`VaultEngineService`, NSXPC, each side checking the
  other's signature). The extension runs them with the same `EngineOps` the app runs on its own engine, re-checking
  what the decision assumed (an entry still at its path, a name still free), and tells Finder what changed. Nothing
  reads a vault's files through their paths on this Mac, so no link is followed and nothing outside the vault is
  reached. Unproven until a signed build runs it (below).
- **Settings ▸ Agents** shows This Mac beside the nodes for each app, with what it has there ("2 vaults") and the way to
  This Mac ▸ Vaults; there is no second switch: access comes from the grants alone.

Not proven without a signed build and a person at a Mac: the code signature checks on both sides of the socket, the
File Provider service (vended, reached, its requirement honored, Finder refreshed after a change), and the whole path
from an AI app in a signed release.

### Creating a vault without Vaulthalla Cloud (decided 2026-12-15, built)

The owner's word on the default custodian: "Recovery kit as default but if we could detect 1Password availability and
prompt in those cases that might be nice cause its one less thing to worry about". So a vault created with no Vaulthalla
Cloud account is covered by **its own recovery kit**; when 1Password is set up on this Mac the app **offers** to save the
kit there, and otherwise (or if the person declines, or 1Password fails) the person saves it as a file. The account
recovery key stays the custodian of vaults in managed storage.

**Keepings.** `DesktopVaults` takes `DesktopVaultKeeping`s (an id, a backing, a custodian, and what the keeping notes in
a record) instead of one backing and one custodian; a vault's record names its keeping (`DesktopVaultRecord.keeping`),
and records that name none (all of them before this step) belong to the unnamed one, managed storage. `create` and
`adopt` take the keeping, and `create` an optional uid chosen before (the kit names the vault). Nothing else in the
lifecycle changed.

**The person's own bucket** (`OwnBucketBacking`, VHVault):

- One vault per bucket, in `S3Store`'s immutable layout (`immutableConditional`: `objects/<id>` written create-only,
  `manifests/head` with conditional native versions). Before a bucket is used, `S3ProviderCheck` (VHVaultEngine) checks
  it is empty (every page of current objects and of versions, older versions and delete markers included; only an
  interrupted earlier check's objects under `.vaulthalla/probe/` may be there, and they are deleted by version id) and
  that the provider honours `If-None-Match: *` (taken once, then 412), `If-Match` (412 when wrong, taken
  when right), keeps distinct versions newest first and reads one by id, and refuses a multipart completion with
  `If-None-Match: *` on a key that exists: the requests vaulthalla-server's bucket probe makes (its
  `design/encryption/06-publish-without-preconditions.md` §7) plus the completion, on `.vaulthalla/probe/<uid>`, every
  version deleted by id after. Desktop had no provider check before; this one is new, and writes nothing of a vault.
- The key the person made for the bucket is kept where an ejected vault's own key is (`BucketKeyStore`, `origin`
  customer, no expiry, the group shared with the File Provider extension), so Finder signs with it too; the record's
  `immutableStore` tells the extension the layout. A refused key pauses the vault (`needsOwnKey(.refused)`) until
  **Replace Key…**, checked with reads only (`VaultBucketCheck`) first, as after an ejection. The writer id is a fresh
  `mac-<uid>` per vault (no cloud installation id to borrow). Stop Holding tells nobody: the bucket is the person's.
- **Product choice made here:** the bucket must pass the create-only check, so a provider that refuses or ignores
  conditional writes is refused for a new vault, with the reason in words; managed storage's Backblaze B2 buckets
  publish as `version_log` instead, so a B2 bucket that refuses the check can't take one. Allowing the one-writer `version_log` layout there instead is the owner's call.

**The recovery kit** (`RecoveryKitCustody`, VHVault), with existing formats and primitives only:

- A fresh recovery seed per vault (`RecoverySeed.generate()`); each key version wrapped in KEV1, suite X25519, to the
  seed's recipient (`KEV1.wrap`) and kept with the vault's own storage (the engine PUTs it with the key version,
  `objects/<kid>` in the immutable layout); the kit written as a `vh.recovery-kit` document
  (`RecoveryKit.document(seed:vaults:)`, the members vl-keykit's `toJson(Kit)` writes, read back by `RecoveryKit(json:)`
  and vl-keykit's `parseKit`). No attestation keys in the kit (a kit carries none of this Mac's provenance).
- **The kit before anything is stored:** `envelope(_:version:key:)`, the first step of `create`, refuses until
  `confirm(_:readBack:savedIn:)` has read the saved kit again from where it was saved (the file, or 1Password through
  `kit.reveal`) and found that its seed opens an envelope wrapped to the draft's recipient for this vault (a throwaway
  key, KEV1 both ways). The seed lives in memory until the vault is placed and recorded, then is forgotten: this Mac
  keeps no copy. Every way out of the sheet (Cancel, choosing managed storage, closing it) and a finished creation
  forget the seed and the bucket key typed for it (`OwnBucketCreationFlow`); one that ends while a creation runs waits
  for it to return.
- **Restartable at every step.** The KEV1 envelope of key 1 (ciphertext wrapped to the kit: never the key, the seed or
  the kit) is kept in the vault's record (`pendingEnvelope`) from the moment it is made until the engine added the key
  and the envelope was read back from the bucket after the first publish; then the record drops it. An open of a vault
  whose record keeps it adds the key from it whatever the engine reports (vl-vaultfmt writes a created vault to its state
  at once, before any key, so a later open reports the state, not a creation; a key version it has already is no harm).
  A place that fails (the bucket key not kept) undoes the creation (record, key, local files), the seed still in memory,
  so Create works again with the same kit. A creation stopped after the record and before the bucket key was kept stored
  nothing, can't be finished (the seed is gone) and is offered as **Discard…** (`discardUnfinished`, refused for a vault
  whose bucket key was ever kept). A vault whose key never reached its storage with nothing on this Mac to add it is the
  state `keyMissing`, said and counted as attention, never silent. Until its envelope is confirmed in the bucket, This
  Mac, Home and Recovery Keys say the kit doesn't cover the vault yet, and Finder can't show it (the File Provider
  extension refuses to open it). `OwnBucketCreationTests` stops a creation at each step (after the kit is confirmed,
  after the record, after placing, after the engine made the vault, after the envelope's PUT failed, before the
  envelope was read back) and ends each in a vault recovered from the bucket and the kit alone, or a clean discard.
- **Recovery with this Mac gone:** **Recover a Vault…** takes the kit (a file, or one listed from 1Password) and the
  bucket's address and key; `recover(_:)` lists the vault's storage for its envelopes (in the immutable layout: objects
  of an X25519 envelope's 150 bytes whose id is the envelope's own kid and whose header names this vault and the kit's
  recipient), opens them with the kit's seed, and `adopt` re-anchors from the bucket and takes the vault over.
  `OwnBucketVaultTests` creates a vault, throws away every local file, record and keychain item, and opens it again from
  the bucket and the kit alone, then writes to it.

**Where the kit goes** (`RecoveryKitKeeper`, a protocol in VHVault the app composes; This Mac's modules link nothing that
spawns a process): 1Password through the bundled helper (`OnePasswordKitKeeper` in the app's Recovery Keys folder),
offered when Settings ▸ 1Password has an account (the setting Recovery Keys and Lockboxes use; nothing is asked of
1Password to know it). The helper's new `kit.save` stores the kit as its own Secure Note, never like a key backup and
never replaced, read back and compared before it answers (`kits.list` and `kit.reveal` serve recovery). Else a file the
person saves (SwiftUI's file exporter), re-read from where they saved it. The sheet says the file isn't encrypted and is
kept like a password; when it is on this Mac's own disk (`RecoveryKitFileLocation`: the volume this app's data is on, or
another built-in disk) it says that copy is lost with this Mac unless the folder is synced or backed up elsewhere, and
Create waits for the person to acknowledge it. No place is refused: a synced folder is on this disk too, and the app
can't tell reliably.

**What the sheet says** (New Vault…): where the vault is stored (the bucket, checked first), how it can be recovered (its
kit, and where it is saved), and plainly that if this Mac is lost and the kit is too, nobody can open the vault: its
files stay in the bucket, unreadable.

**Not built:** a local directory as a backing (the store variant's rule on a folder outside the container comes first);
an account recovery key as the custodian of a vault in the person's own bucket (own bucket always comes with a kit);
checking later that a kit still exists where it was saved (this Mac keeps no copy to compare).

Not done, by decision: keyed mirrors of a Desktop vault on a server; an S3 gateway or FUSE for Desktop vaults; any
server feature ported to Desktop vaults where "put that vault on a server" answers the need.

## What this supersedes

- `architecture.md`, the opening ("Desktop holds no business logic"): true for the Servers space only; amended in place.
- `desktop-vaults.md`: "Share links and other users: there is no server" (fixed in place: one owner per vault, AI apps' permissions not
  built); its app paths (now `Features/ThisMac`). Its introduction's "a vault with no server" is rewritten by #176.
- `cloud.md`, "Desktop-held vaults": a vault is not defined by managed storage (fixed in place); `cloud-storage.md`,
  "Wave 4 allowance": "vaults that have no server" means no server *holds their keys*, not that Desktop is no server.
- Issue text quoted in those documents (desktop#152, #153): #152's hosting is an opaque backing only; #153's "light
  node" is this lite server's previews, details and search.
