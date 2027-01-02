# Vaulthalla Desktop: architecture and implementation plan

Status: **approved** (2026-10-20). Decisions **[D#]** were settled by the maintainer the same day; see §9. Server paths are relative to the `vaulthalla/server` repository.

Vaulthalla Desktop is a native Swift 6 / SwiftUI app for macOS 27+ on Apple Silicon. It is the administrative
cockpit for every Vaulthalla deployment the operator has paired. It covers administration, filesystem browsing, MCP
for agents, and 1Password backups of vault keys. The web console stays as the browser surface and the guest/share
surface. Desktop holds no business logic: the daemon's `ops::` layer authorizes and executes everything, and
Desktop speaks the daemon's generated command contract.

**Amended 2026-12-14 by [`lite-node.md`](lite-node.md):** the paragraph above describes the *servers* space only.
Desktop is also a lite server of its own: the vaults this Mac holds, their keys, storage, recovery and access (its own
RBAC) are Desktop's, decided here and not by any server. Where this document says Desktop is only a client of the
daemon, read it as "for paired nodes".

## 1. What already exists and gets reused

| Existing piece | Where | Reuse |
|---|---|---|
| `ops::` operations: actor-authorized, typed refusals (`denied`, `not_found`, `invalid`, `conflict`, `NeedsConfirmation{code}`) | `core/{include,src}/ops/` | Every Desktop, MCP and pairing action ends in an op. No new RBAC. |
| ws command surface: about 200 handlers, envelope `{command, payload, requestId, token}` / `{status, data, error}` | `core/src/protocols/ws/` | Desktop's transport. The same envelope rides the new device listener. |
| Generated ws contract (`vh_usage --json` → `wsContract.json`: payload/response fields, auth level, timeouts, refusal codes, `ws_hash`) | `core/usage/src/contract/`, `tools/contracts/ws_contract.py` | Swift types and timeouts are generated from it. `meta.hello` reports the server's release, protocol and capabilities (§3, "Protocol negotiation"). |
| CLI usage book (184 nodes, 148 leaves, 360 examples) + `OperationSpec` catalog (33 ops: typed fields, `requires_any`, `effect`, CLI/ws bindings) | `core/usage/` | Source of the MCP tool catalog and the agent skill. |
| `shell::Router::executeLine(line, User, io, transfer)` → `CommandResult` | `core/src/protocols/shell/Router.cpp:138` | Runs any `vh` command for a given actor without a socket. Remote MCP executes through it. |
| Machine-credential → `User` precedent (S3 gateway credentials map to a principal user) | `core/src/protocols/s3/Auth.cpp` | Model for "a paired device acts as its user". |
| Sealed secrets (`crypto::secrets::KeyProvider`: TPM2 on Linux, file backend on macOS) | `core/src/crypto/secrets/` | Holds the daemon's device-listener TLS key. |
| `vh vault keys export` (JSON: base64 key, version, historical keys) + export tracking (`vault_keys.exported_version/at`, migration 106) | `core/src/protocols/shell/commands/vault/keys.cpp` | Same payload and tracking for 1Password backups. |
| Design tokens (near-black canvas `#060b11`, solid panels, one cyan accent `#22d3ee`, status tones, type scale, motion; the backend owns severity) | `web/src/app/globals.css` | Ported to a SwiftUI theme. |
| Harness "agent gateway" (tool catalog from actor-side ops, per-principal scope) | `tools/harness/vhh/gateway.py` | Prior art for the MCP tool shape. Test-only, not reused as code. |

What the audit found missing:
- The daemon never terminates TLS; nginx does. It has no X.509 code.
- There is no bearer or device credential: native clients replay the browser's `refresh` cookie, and that token is
  bound to IP + User-Agent.
- There is no server push; the only unsolicited frame is the session-timeout notice.
- The ws contract book types only 76 of about 200 commands.
- CLI usage metadata has no value types and no read/write/destructive marker.
- There is no key import or restore.
- Nothing records an event on key creation or rotation.
- An export taken mid-rotation omits the outgoing key, which still decrypts files that haven't been re-encrypted.

## 2. Changes to the daemon and the web console

All of these land in `vaulthalla/server` under its own rules: silent builds, unity hygiene, the next migration
number, `.release/*_NEXT.md`, ops parity tests, and `.claude/context` kept true.

**S1. Device listener and pairing** (the foundation; everything remote depends on it)
- **New listener** `device_server`: TLS 1.3 only, terminated by the daemon itself with OpenSSL 3 through Boost.Asio
  `ssl::stream`, on port **36972** **[D1]**. It is independent of nginx, Let's Encrypt and browser cookies. It is on
  by default on loopback; "enable remote connections" (web console or `vh device remote enable`, an
  `ops::config` write) rebinds it to all interfaces and it stays that way.
  - Server identity: an ECDSA P-256 self-signed certificate whose key is sealed through `KeyProvider`. Clients pin
    its SPKI hash.
  - Client authentication: every client presents a certificate. The verify callback accepts any certificate and then
    authorizes by SPKI SHA-256 against the `devices` table. A connection whose SPKI isn't known reaches only the
    pairing endpoints.
  - Routes: `/ws` (the existing Router, new session mode **Device**) and `/mcp` (S3). The HTTP lanes `/preview`,
    `/download` and `/upload` (the same handlers with a device actor) are needed by Desktop's file browser.
  - Implementation choice for the implementer: make `ws::Session`/`http::Session` generic over the stream type
    (preferred), or hand decrypted bytes to the existing sessions over a socketpair with the identity attached
    out-of-band.
- **Migration 112:** `devices` and `device_pairing_requests` (the next free number at implementation time).
  - `devices`: `id, user_id → users ON DELETE CASCADE, name, platform, app_version, spki_sha256 UNIQUE,
    previous_spki_sha256, approved_by, created_at, last_seen_at, last_ip, revoked_at`.
  - `device_pairing_requests`: short-lived rows with `window_owner, spki, device name, nonce, SAS, expiry`.
- **Session mode Device:** the user comes from the device row and goes through the canonical `identities::Manager`
  object, so `authorizing()` applies. There is no refresh token, and `rbac::Actor::human(user)` is used, so RBAC is
  unchanged. Audit entries carry `device_id`. The allowlist is the Human set minus `auth.login`/`auth.refresh`, plus
  the device-only commands. Revoking a device, or `revokeSessions` on its user, closes its live sessions.
- **Commands:** ws `device.pairing.open|close|pending|approve|deny`, `device.list|rename|revoke`,
  `device.identity.rotate` (Device mode only); CLI `vh device pair|approve|deny|list|revoke`. Each is an op in
  `ops::devices` with a parity test.
- **Web console:** Account → Devices (list, rename, revoke), a "Pair a device" dialog that opens the window and
  shows pending requests with their SAS code, and a super-admin view of all devices.
- **Discovery (S5, small):** Bonjour `_vaulthalla._tcp` carrying a TXT record (node id, display name, device port,
  contract version). macOS uses `dns_sd` in the daemon. Linux ships a static `/etc/avahi/services/vaulthalla.service`
  (avahi in Recommends). Manual address entry always works.

**S2. Key backup surface** (for 1Password)
- `vault.keys.status` (needs the same view permission as `vh vault keys inspect`) returns, per vault the caller may
  see:
  - `version`, `exported_version`, `exported_at`
  - `rotation_in_progress`
  - `key_check`: BLAKE2b-128 keyed by the vault key over `"vh-key-check-v1" ‖ vault_id ‖ version`. It identifies the
    key without revealing it.
  - the versions still needed (`historical`).
- `vault.keys.export` is **refused outside Device sessions**. That keeps the rule that keys never pass through the
  browser, and MCP is refused too. It needs the same export permission as the CLI and returns the CLI's JSON shape.
  It also includes every version whose rotation hasn't completed, which fixes the mid-rotation gap for the CLI as
  well.
- `vault.keys.export.confirm {vault_id, version, key_check}` marks the key exported. It succeeds only if that version
  is still current and the key check matches, so Desktop records "backed up" only after 1Password has stored the key.
- Change detection: Desktop polls `vault.keys.status` (cheap, one query). A pushed `vault.keys.changed` event comes
  later, if ws push lands for other reasons.

**S3. MCP and agent skills** (see §5)

**S4. Contract coverage.** Extend the `WsCommandUsage` book to every command Desktop uses: `fs.*`,
`storage.vault.*`, `stats.*`, `share.*`, `role.*`, `pricing.*`, `sync.*`, `s3.gateway.*`. The web gains from it too.
Add an `effect` (`read | write | destructive`) to CLI usage nodes.

**S5.** Bonjour advertisement (above). Desktop reads TXT `node_id`, `port` and `name`/`display_name`; the endpoint
selector uses Bonjour only as its last source (§3, "Endpoints and route selection").

The web console's other behavior is unchanged.

## 3. Desktop architecture

**Repository** (`vaulthalla/desktop`, versioned and released on its own):

```
Package.swift           VaulthallaKit: the app's logic as Swift packages (unit-testable with `swift test`)
  Sources/VHCore        node and endpoint models, typed errors, redaction, logging, sizes as text (ByteSize, the only place)
  Sources/VHContract    Swift generated from contract/wsContract.json (never hand-edited)
  Sources/VHTransport   ws client over Network.framework: TLS 1.3 + client identity, SPKI pinning, request map,
                        per-command timeouts, reconnect with backoff, unsolicited-frame stream
  Sources/VHIdentity    device keys (Secure Enclave P-256), self-signed X.509, Keychain identity, SAS
  Sources/VHReplica     the File Provider replica seam without nodes: items, errors, anchors, extents, the replica
                        database, domain identity (§7)
  Sources/VHFinder      File Provider for vaults on a server: the vault replica, domains, the extension's readiness
App/                    Xcode project (thin): SwiftUI scenes, feature views, design system
  Extensions/FileProvider  the File Provider extension (§7)
contract/               vendored wsContract.json (+ the server version it came from); tools/gen-contract.py
Helpers/                vaulthalla-1password (Go, §6); the Swift vaulthalla-mcp bridge (§5) is a package target
docs/                   this plan, the pairing protocol, release notes
```

**App structure**
- One `NavigationSplitView`. The sidebar lists the nodes (status dot, an incompatibility badge when the node's
  protocol range doesn't overlap this build's, pairing state). Entering one folds the others away: its row becomes the
  switcher (⇧⌘K), with its feature sections below.
  - `ServerNavigation` (VHCore) holds which node is *current* (what pages, menus, Refresh and reports mean; only a choice
    changes it, and it stays while Home shows), whether it is *entered* (one of its pages shows), and which node is
    *browsed* (its pages unfolded in the list, to look at). Nothing outside the list reads the browsed one: it causes no
    request and is never saved with the window.
  - Feature sections: Overview/Health, Files, Vaults, Mirrored vaults (only on a node whose `meta.hello` lists
    `mirror.list`), Shares, Access (users, groups, roles), Sync conflicts, Cost, S3 gateway, Recovery keys, Settings.
    They stand in the groups of `NodeSection.Group`; the order of `NodeSection` is the order of the rows and of the arrow keys.
  - "All nodes" views cover what spans deployments: overview, key backup status, devices.
  - The window opens on Home, the sidebar's first row, over this Mac's own vaults and the servers; the nodes sit under
    a "Servers" heading (design/lite-node.md, "Home and the sidebar").
  - ⌘1–9 switch nodes. A menu bar item shows the fleet's state and keeps the app running in the background
    (`design/mac-experience.md`). The ⌘K command palette planned here is not built.
- Each node is an `@Observable NodeSession` actor-backed model that owns one `WsClient` and a small query cache. The
  cache is the TanStack Query idea, minimal: keyed results, invalidate-after-mutation, polling only while a view is
  visible and the app is active. Swift 6 strict concurrency throughout.
- **Theme:**
  - A dark scheme with the web's tokens as named `Color`s and one cyan tint.
  - Native materials (Liquid Glass sidebar and toolbars) over the `#05080d` canvas.
  - Status tones only as the backend reports them; unknown is never green.
- **Contract:** a Swift `WsCommand` enum, generated `Codable` payload/response types and server models (`WsModel`),
  the auth level, timeouts and confirmations per command, the `ws_hash` and `models_hash`, and (contract_version 3)
  the daemon's protocol range and capabilities. Response members newer than the compatibility baseline are optional
  (see "Protocol negotiation" below). Desktop degrades per command and per capability, never the whole node, except
  when the protocols don't overlap at all.
- **Files:** virtualized AppKit views backed by `fs.*`, in Finder's four views (icons, list, columns, gallery; the
  choice in `UserDefaults`, `FileBrowserPreferences`). Downloads and uploads use the HTTP lanes on the device
  listener (URLSession with the same identity). Thumbnails and the gallery's large renders come from `/preview` for
  what is on screen (the gallery: the shown file and its neighbours; its slideshow, `FileSlideshow` in VHNodes on an
  injected clock, moves the gallery's selection and asks for the pictures before and after in its own order), never
  the original. Quick Look follows
  `QuickLookRoute` (VHNodes): a lone video streams in a player panel (and on the gallery stage) through an
  `AVAssetResourceLoaderDelegate` that reads bounded ranges over the lanes (`MediaRangeReader`, aligned blocks in
  memory, no temp copy): the original from `/download/content` when AVFoundation plays it, else the node's
  `/preview/derived?kind=transcode-h264-*`, polled until ready; RAW photos, large images and videos among several
  files show `/preview?size=2048`; small files (64 MiB) are downloaded whole; anything else, and every final
  failure, is a card with the file's icon. Drag-and-drop works with Finder. Trackpad gestures go through AppKit's own events (Look Up, swipe
  tracking, spring-loading), so they follow System Settings.
- **Persistence:** node records (id, name, configured endpoint, advertised endpoints and the last good one, pinned
  server SPKI, device id) in `nodes.json`: in the App Group container for signed builds, in Application Support
  otherwise (see "Signing and the shared container" below).
  Device keys live in the Keychain and Secure Enclave. Nothing secret goes in `UserDefaults` or in logs.
  - `Logger` uses `.private` for everything user-derived.
  - Key material is held in a `SecretBytes` type that zeroes on deinit and has no `description`.
- **Protocol negotiation.** Server and Desktop release independently, so every connection settles what both speak
  before any feature runs (`VHNodes.NodeProtocol`, the server's `docs/reference/ws-protocol.md`).
  - **Versions.** The ws protocol is an integer the daemon bumps only for a breaking change; protocol 1 starts with
    the first daemon that answers `meta.hello` (1.19). This build speaks `WsProtocol.minimum...maximum` (1...1), the
    one place the range is kept. Compatible changes (new commands, new response members, new capabilities) never
    bump it.
  - **Handshake.** Right after connecting, before the session reports online, `NodeSession` sends `meta.hello`
    `{client: {name: "vaulthalla-desktop", version: CFBundleShortVersionString}, protocol: {min, max}}`. The daemon
    answers `{server: {name, version}, protocol: {version, min, max}, capabilities, commands, contract}`; the session
    keeps it (`nodeProtocol`, reported as `Event.protocolNegotiated`), and every reconnect negotiates again, so an
    upgraded node is picked up. Then `device.server.identity` runs as before (skipped only when the node announces it
    lacks `device.server.identity`).
  - **Pairing.** `PairingClient` sends `meta.hello` on the pairing-only connection before `device.pair.request`. An
    incompatible server stops the attempt before anything is requested (`PairingFailure.incompatible`, the same
    message, the sheet stays open with Try Again); a legacy server, which refuses it there with `device_unknown` like
    every command but `device.pair.*`, pairs as before; a negotiated one pairs, and the sheet shows its release under
    the code.
  - **Outcomes.** *Negotiated*: a version in range; `supports(command:)` answers from `commands`,
    `supports(capability:)` from `capabilities` (yes or no). *Legacy*: a daemon ≤ 1.18.0 refuses `meta.hello` with
    "Unknown command" and no code; protocol 1 is assumed, release, capabilities and commands are unknown, and every
    support check is *unknown*: feature code then tries the command and reads "Unknown command" as before
    (`WsError.isUnknownCommand`, the only place those words are matched). *Incompatible*: `protocol_unsupported`
    (`data {code, server_min, server_max, server_version}`), or a version outside the range. The session stays
    connected so the node shows what it runs, but feature calls through it are refused here, unsent
    (`WsError.protocolUnsupported`), as are the HTTP lanes. The message names the side to update: "This node runs
    Vaulthalla X, which needs a newer Vaulthalla Desktop", or "…speaks an older protocol: update Vaulthalla on the
    node".
  - **Supported range.** The oldest daemon Desktop works with is the compatibility baseline,
    `contract/compat-baseline.json` (server 1.17.0's contract, recorded in `compat-baseline.SOURCE.json`).
    `tools/gen-contract.py` generates every response member the current contract requires but the baseline doesn't
    guarantee as optional (`WsContract.relaxedMembers`), so a newer member never breaks decoding against an older
    daemon; request types stay as the current contract says, and `--check` validates the baseline too. On a legacy
    node a decode failure (`contractMismatch`) says Desktop needs Vaulthalla 1.17 or later.
  - **Refusals.** Device sessions on a 1.19+ daemon answer an unknown command with `data.code` "unknown_command"
    (`WsError.unknownCommand`, capability `errors.unknown_command_code`). Only codes the command declares in its
    `confirmations` are `needsConfirmation`; any other code is `refused(code:message:)`, never a question.
  - **Capabilities Desktop reads** (`WsCapability`, checked against the vendored contract's list):
    `device.lanes.preview|download|upload` (a 404 on a lane the node doesn't announce is the missing lane, not a
    missing item), `device.mcp` (the MCP bridge asks it over its own `meta.hello` when `/mcp` answers 404),
    `device.server.identity`, `errors.unknown_command_code`, `fs.entry.metadata_version`, `device.endpoints` (the
    session asks for the node's addresses, "Endpoints and route selection" below), `device.lanes.transfer` and
    `http.upload.resumable` ("Resumable uploads and tuning" below). A capability the spec defines before the vendored
    contract declares it sits in `WsCapability.awaitingContract` (now `http.upload.resumable`). Command presence
    always comes from `commands`.
  - **UI.** The node overview shows "Vaulthalla 1.19.0 · protocol 1" (legacy: "Vaulthalla 1.18 or earlier") and the
    contract identity from the hello; an incompatible node gets a sidebar badge, an "Incompatible" header badge and,
    where its sections would be, the message saying which side to update.
- **Endpoints and route selection** (the server's `docs/reference/transfer-protocol.md` §1–§2, normative). A node is
  reached over the best address that proves its server key, not only the one the operator typed.
  - **Record.** `Node.endpoint` stays the configured address. `Node.endpoints` keeps the node's last
    `device.endpoints` answer (host, port, kind, source, interface), `lastGood` the endpoint the last Device session
    came up on (with time and class), `lastAdvertisedAt` when the list last changed. All optional on disk, decoded
    leniently (a malformed entry is dropped, never the record); the envelope stays version 1. Only the credential
    owner writes them: an owner session reports `NodeSession.Event.endpointsChanged`, and the app saves it without
    restarting the session (routing hints aren't part of `NodeSessions`' restart basis). The File Provider extension
    and `vaulthalla-mcp` read them and select on their own, never writing.
  - **Candidates** (`VHNodes.EndpointCandidate`), merged and de-duplicated by (host lowercased, port): `127.0.0.1` and
    `::1` at the listener's port for every node (the pin decides whether that server is this node), the configured
    endpoint, the advertised list, the last good endpoint; Bonjour results whose TXT `node_id` equals `serverNodeID`
    only after all of those failed (`BonjourServiceBrowser.endpoints(forNode:within:)`, a 1.5 s browse).
  - **Probe** (`VHTransport.TLSEndpointProber`): a TLS 1.3 handshake on a fresh connection with the device identity
    and the node's pins (current, then announced next) through the same verify path as `WsClient`, then close. TCP
    alone never counts. Outcomes: `ok` (TCP handshake RTT, address reached, interface, which pin), `refused`,
    `timeout`, `identity_mismatch`, `tls_error`, `unresolved`.
  - **Selection** (`VHNodes.EndpointSelector`): at most 4 probes in flight, started in priority order 150 ms apart (at
    once after a failure), 3 s each, 6 s overall; after the first success it waits up to 250 ms for a better probe
    still in flight. The class is that of the address actually reached (`VHTransport.EndpointClassifier`: loopback;
    lan = RFC 1918, ULA, link-local; vpn = 100.64/10 or a tunnel interface `utun*`, `wg*`, `tailscale*`, `zt*`, …;
    wan; passthrough as the server declared it), so split-horizon names work; within a class last good first, then
    server order. A key mismatch at an address other than the configured one marks only that candidate (another
    server lives there) and never asks to pair again; only a mismatch at the configured address with nothing verified
    is the old pin failure. With nothing verified the session connects to the configured address as before.
  - **When** (`RouteSchedule`): on connect, when the network path changes, after two failed reconnects in a row,
    after a lane's connection failure (`NodeSession.laneConnectionFailed()`), every 30 min while on a class worse than
    lan, and on Test Connection; never more often than every 5 s. A working connection moves only to a better class
    or off a route whose probe failed, so there are no reconnect storms. A selected endpoint that later presents
    another key is selected away from, not re-paired.
  - **Lanes** follow the route: `NodeSession.laneConfiguration` uses `activeEndpoint`; the app's `NodeFileLanes` and
    the extension's `NodeLink` key cached clients by identity and endpoint (a client whose endpoint moved is left to
    finish what it carries; a rotated identity cancels it); the MCP bridge selects per node through a read-only
    `RouteCache` (reused 5 min, dropped after a failure). The extension's and the helper's Info.plists carry
    `NSBonjourServices` and `NSLocalNetworkUsageDescription`, since they open their own LAN connections.
  - **Route changes** (§2: "requests in flight are retried on the new endpoint"). A lane's connection-class failure
    calls `NodeSession.rerouteLanes(awayFrom:)`: `laneConnectionFailed()` (a throttled re-selection), then up to 15 s
    for the lanes to move. Once they did, a download or a session-flow upload runs once more there (previews and Test
    Connection don't wait), and a resumable upload resumes its session from `GET /upload/sessions/<id>` on the new
    endpoint (session ids are the node's, not the endpoint's; at most 3 moves per upload). A request cancelled because
    its client was replaced counts as a dropped connection, never as the user's cancel. Without another route the
    usual retries apply.
  - **Advertisement.** After connecting, a node that announces the `device.endpoints` capability is asked for its
    addresses (`EndpointAdvertisementSource`); an answer naming another `node_id` is ignored, candidates are validated
    and capped at 32.
  - **Pairing links.** `vaulthalla://pair?node=&spki=&endpoints=` (registered URL scheme, §1.2) is untrusted input:
    `VHNodes.PairLink` refuses anything malformed, the Add Node sheet probes the link's endpoints (accepted when the
    server presents the link's key) and is prefilled with the best one, and `PairingClient` pins every pairing
    connection to the link's key from the start (`PairingFailure.unexpectedServerIdentity` otherwise). The code
    (design/pairing.md) stays authoritative.
- **Resumable uploads and tuning** (the server's `docs/reference/transfer-protocol.md` §3 and §4; `VHTransport`). They
  run over the route the session selected ("Endpoints and route selection" above).
  - **Gate.** A node announcing `http.upload.resumable` gets resumable uploads; otherwise (`no`, or a legacy node's
    `unknown`) the `/upload/session` flow and `PUT /upload/content` run exactly as before. `device.lanes.transfer`
    gates calibration (both in `WsCapability.used`; `http.upload.resumable` waits in `awaitingContract`).
  - **Sessions** (`ResumableUploader`). `POST /upload/sessions` with up to 500 files, each with its precondition
    (`duplicate_policy: "reject"` for the Files browser, `if_none_match` / `if_match` for the File Provider). Each file
    goes as byte ranges, `PUT /upload/sessions/<id>/files/<f>?offset=n`, carved left to right so no piece below the
    server's `part.min_bytes` is ever left in front of a stored range.
  - **Streaming.** A part is streamed from disk through a bound stream pair (`uploadTask(withStreamedRequest:)`): a
    thread `pread`s the range into one 256 KiB buffer, hashes it and writes it into the pair's 256 KiB buffer, so a
    part never sits in memory whatever its size (no temporary copy either). The SHA-256 must equal the answer's
    `sha256`; a mismatch cancels the session at once (`DELETE`, before the file's last gap can close and commit) and
    the file starts over (`TransferError.integrity` once its restarts are spent). Before a part's last chunk the
    source's identity (size, mtime, inode, device) is checked again: a file edited mid-part abandons the request
    before its body completes, so the node never records it, and the file starts over.
  - **Retries.** A failed part goes again as exactly the same range, after a backoff (800 ms doubling to 30 s) or
    `Retry-After` on 429/503, at most 5 times; a resend after a lost answer carries `Content-Digest` of the bytes sent
    the first time, and the node acknowledges identical bytes again (200). 409 `part_overlap`/`file_state` re-sync
    from `GET /upload/sessions/<id>`; `part_conflict` means the local file isn't what was sent, and it starts over.
    Errors are mapped by the JSON `{error: {code}}` (`TransferError.coded`), never by their words.
  - **Resume.** When parts run out of retries the session isn't deleted: the session-level loop backs off and resumes
    from the node's status (its `ranges` are the durable truth), sending only the gaps, up to 5 times (progress resets
    the count). A dropped connection doesn't wait for that: with another route possible the session run stops at once
    and asks for one (`VaultLanes.reroute`, see "Route changes" above), and the same session resumes from its status
    on the new endpoint. Progress is persisted per upload (`ResumableStore`: Application
    Support/Vaulthalla/Uploads/<node>/ <id>.json, 0600, at most once a second): the session id, each file's identity
    and acknowledged ranges. The Transfers panel's Retry resumes the same upload instead of starting from 0; quitting
    suspends running uploads (`UploadControl.suspend()`, nothing is deleted); opening the node's Files section on the
    next launch queues what didn't finish, and a file changed since is started over in a new session. Cancel, and
    clearing a failed upload, delete the session. `finish` is polled while it answers 202; a file the node fails
    (`already_exists`, `precondition_failed`, `key_rotated`, …) is reported per file while the others stand
    (`key_rotated` starts over).
  - **Tuning** (`TransferTuner`, pure; `TransferMonitor` shares one per node). Aggregate throughput is bytes over time
    times the time-weighted parallelism of the recent parts (an EWMA of that); answer latency (a part's last byte to
    its answer, less `Server-Timing` sync) is compared only with its own recent minimum. Part size = per-stream
    throughput × 2 s rounded to MiB, held inside soft speed bounds (slow links 8–32 MiB, typical 32–128, fast LANs
    128–512), the client's bounds, the server's `part.min_bytes`/`max_bytes` and a 1 GiB in-flight budget; it starts
    at 64 MiB, changes by ≥ 25 % and only after measured parts, never from latency alone, and only parts not yet
    started take it. Concurrency is AIMD in `[1, min(4, part.max_in_flight)]` from 2: one more part after a steady
    epoch, kept only for ≥ 10 % more throughput (a failed probe holds 30 s, doubling); halved on 429/503 and on
    bursts of timeouts or drops; one fewer when answer latency rises and the part it added doesn't pay; never more
    while `Server-Timing` shows the server's write and sync taking most of each part. Tuning can be switched off per
    node (the Connection panel's Automatic tuning switch, `TransferMonitor.setTuningEnabled(false)`: 64 MiB × 2 within
    the server's limits); the nodes with it off are kept in UserDefaults (`transfers.automaticTuningOff`, node ids
    only) and applied when the app makes the node's lanes. The File Provider extension always tunes.
  - **Estimates** (`TransferEstimateCache`, Application Support/Vaulthalla/transfer-estimates.json): the last estimate
    per node and endpoint class (loopback, lan, vpn, wan, passthrough), 24 h. The class is the selected route's
    (`TransferEndpointClass(endpoint:route:)` from `NodeRoute.transportClass`, set at lane creation and on every
    `.route` event); the literal-address heuristic `TransferEndpointClass(host:)` is only the fallback without a route
    for that endpoint. A move to another class resets the tuner and drops the estimate. A new upload starts from it.
  - **Calibration** (`TransferCalibrator`). `GET /transfer/probe` (RTT), `POST /transfer/sink` and
    `GET /transfer/source` from 1 MiB up, at most 16 MiB and 3 s each way. It runs only before an upload of 256 MiB
    or more with no fresh estimate (never on a reconnect), and the first real parts replace what it guessed.
    `VaultLanes.testConnection()` runs it on demand (Test Connection, see "Connection panel" below) and returns RTT,
    MB/s each way and the part size and concurrency uploads would start with; nothing is written on the node.
  - **Stats.** `TransferMonitor.updates()` streams `TransferTuningSnapshot` (up/down bytes/s over 3 s, part size,
    concurrency allowed and parts in flight, tuning on/off, the estimate, RTT, its source, server-bound, endpoint
    class), at most ~4 a second while something moves; `snapshot` reads it once. Downloads feed the down meter. The
    app's `TransferStatsFeed` turns them into `VHCore.TransferStats` on `TransferStatsBoard` (nil once idle) for the
    Connection panel.
  - **Proof.** `swift test` covers the uploader's own arithmetic (part carving, stored ranges, error codes, headers)
    and the tuner through simulated links. The session exchange runs against a real daemon: `LiveTransferBenchmarks`
    in the live suite ([`interop-testing.md`](interop-testing.md)).
- **Connection panel** (node Overview; `ConnectionPanel`). How this Mac reaches the node now, with nothing secret in
  it (no keys or session material): the route class (Localhost, LAN, VPN, Direct WAN, Passthrough), endpoint, address
  reached, the verified key (current or next) and the handshake RTT; throughput each way, part size, parts in flight
  of those allowed, what the tuning works from (defaults, the cached estimate, a calibration, this transfer) and
  whether the server's disk or the network limits it (`TransferStats`, "—" while nothing reports); the Automatic
  tuning switch; and why a better class wasn't used, per candidate in plain words with a technical disclosure.
  - **Test Connection** runs `AppModel.connectionTest`, `ConnectionTests.calibrating` for live sessions: a fresh
    selection (`NodeSession.testRoute()`, the connection moves if a better route answers), then, where the node
    announces `device.lanes.transfer`, the node lanes' `testConnection()` over the route it settled on. Measured
    bytes/s fill the Upload and Download tiles until transfers report, and the note says what uploads would start
    with; a calibration that fails leaves the route result with the reason in plain words. Previews run the route
    test only.
  - **Lanes.** `AppModel` owns each node's `NodeFileLanes` (made on first use, shared by Files and the panel); making
    them applies the node's tuning switch and route class and starts its `TransferStatsFeed`.
- **Credential ownership: one owner, every other process a consumer** (desktop#3). A rotation in one process would
  strand every other process presenting the old key, because the daemon clears `previous_spki_sha256` on the first
  handshake with the new key (`design/pairing.md` §4). So exactly one process on the Mac, the *owner*, creates, rotates
  and deletes device keys and writes the registry (pairing outcomes, rotated device ids, server pin announcements and
  promotions, revocations, node edits). The background agent is the intended owner; until it ships, the app is.
  - **The lease.** Ownership is an exclusive BSD `flock(2)` lease on `credential-owner.lease` next to `nodes.json`
    (`VHCore.CredentialLease`), taken without waiting. The kernel ties it to the open file, so it is released when the
    owner exits or crashes, with nothing stale to clean up; two handles conflict even within one process; the file is
    close-on-exec and never deleted. The holder writes its name and pid into the file for diagnostics only. The lease
    location is derived from the registry location, which is injected (`NodeStore(fileURL:lease:)`), so moving the
    registry to the App Group container (for the File Provider extension; see "Signing and the shared container")
    moves the lease with it, and the agent takes over by taking the same lease. Nothing is hardcoded to the app.
  - **Enforced, not conventional.** `NodeStore` and `DeviceKeys` take the lease handle and check it before every
    change: without a held lease (and, for the store, the lease of *its* registry) every mutation throws
    (`NodeStore.Failure.notOwner`, `CredentialOwnershipError.notOwner`) before touching the file or the Keychain. A
    process that never takes the lease can't reach the rotation or registry-mutation paths.
  - **Roles.** `NodeSession.role` / `NodeSessions.role` is `.owner` while the session's `DeviceKeys` hold the lease,
    else `.consumer`. A consumer session presents the identity the owner saved, never rotates (`rotateDeviceKey()`
    throws), never resumes, completes or cancels the owner's rotation, and reports no `recordChanged` (an announced or
    promoted server key stays in its memory). `NodeSessions.sync` restarts sessions whose role changed, so a takeover
    needs no rebuild.
  - **Consumers reload, then fail closed** (`VHNodes.CredentialReader`, generalized from the MCP bridge's retry and
    shared by the app as consumer, the File Provider extension and `vaulthalla-mcp`). When a node refuses the key a
    consumer presented (`device_unknown` on the ws, 403 on the lanes or `/mcp`), it re-reads the registry and the
    Keychain and retries once with the newest identity that isn't the refused one: the owner's rotated key, or the
    pending replacement of a rotation whose answer was lost (the owner's reconnect with it already ended the old key's
    grace). A refusal that survives the reload is a revocation: `NodeSession` reports `.revoked`,
    `CredentialReader.withCredentials` throws `CredentialFailure.revoked`, the bridge reports the node revoked and
    drops its tools. A lane 403 can also be an RBAC refusal, so `withCredentials` asks the node directly first
    (`check`: one ws `device.server.identity` with that key). A record the owner marked revoked ends every consumer at
    once. The owner records the revocation (`recordChanged(.revoked)`); consumers only report it.
  - **The app.** `VaulthallaApp` takes the lease at launch. If another process holds it (a second app instance today,
    the agent later), the app runs as a consumer: the sidebar says read-only and who owns, edits are refused with a
    message, pairing, Rotate Key Now and Unpair This Mac are disabled, sessions are consumers, and it re-reads the
    registry every 2 s and takes the lease over as soon as the owner lets go. When the agent ships, the app stops
    taking the lease and talks to the agent instead (an XPC client), and the agent becomes the only owner; a handoff
    between a running app and a starting agent is part of that work.
  - `vaulthalla-mcp` never takes the lease: its registry and keys are read-only by construction.
  - Desktop still holds no business logic, and neither the pairing protocol nor the server changed.
- **Staying signed in** (desktop#7). Pairing is the sign-in; there is no password or token to keep.
  - **Across quits, restarts and reboots.** The device key (Secure Enclave, `AfterFirstUnlockThisDeviceOnly`) and the
    registry record outlive the process, so a relaunch, a reboot or a macOS login reconnects with no prompt. The
    live suite proves it with a second keychain handle and session from the saved record (`LiveSignInTests`).
  - **Per macOS account.** Keys live in that account's data protection keychain and the registry in its App Group
    container, so two accounts on one Mac each have their own nodes and keys and can't see each other's. Which
    Vaulthalla user a device acts as is decided by whoever approved it on the node; Desktop never takes an account
    name or uid as proof of anything.
  - **"Keep me signed in on this Mac"** (Settings ▸ General and the pairing sheet; on by default, `signIn.keepSignedIn`).
    Off, quitting Vaulthalla or logging out of macOS (which quits it) signs out: `applicationShouldTerminate` waits
    for `VHNodes.SignOut`. A launch that finds paired nodes with the switch off means that sign-out never ran (force
    quit, crash, power loss), so it runs then. Only the credential owner signs out.
  - **Sign-out fails closed** (`VHNodes.SignOut`; also Settings ▸ General ▸ Sign Out). Each paired node is asked to
    revoke this Mac (`device.revoke`, in parallel, 5 s each, best effort); Finder's domains are removed
    (`FileProviderDomains.removeAll`, downloaded copies and unsynced edits with them) with the selections still behind
    the consent gate; then every node's key is deleted and its record returns to unpaired. A node that couldn't be
    told keeps a device row nobody can use (the key is gone) and is named so it can be revoked from the web console.
    The records stay, so signing back in is pairing again.
  - **Identity gates on this Mac** (Settings ▸ Security, all off by default; `VHAppLock.AppLock`, the app's
    `IdentityGates`). One model, three switches, each an `LAPolicy.deviceOwnerAuthentication` check:
    - *The app lock* ("Require an identity check when Vaulthalla opens"): the app starts locked; every window and the
      menu bar panel show a lock screen until one check passes (a window coming forward asks once). It locks again on
      quit, when the last window closes, after an idle period without keyboard or pointer events in the app (default
      10 minutes; 1, 5, 10, 15, 30, 60 or never), on screen lock, sleep and user switch, and on Lock Vaulthalla
      (⌃⌘L). Turning it on or off takes a check. Cancelling or failing leaves it locked; it never quits, signs out or
      unpairs.
    - *Sensitive views*: Recovery Keys, Credentials, Lockboxes and Access ask before they show and lock again on the
      Mac's own events; while the app lock is on and unlocked they don't ask again. Turning it off asks unless they
      are open.
    - *Pause AI apps while locked*: the app writes `app-lock.json` beside the registry (`VHCore.AppLockShare`: a
      boolean and a timestamp) and the bundled bridge refuses every tool while it says paused; a file it can't read
      means not paused.
    They gate views and the AI-app bridge only: sessions, key backups, the File Provider extension and the background
    agent never wait for them. The seam for node identity checks: `AppLock.onUnlock` receives the evaluated
    `LAContext` after every unlock (so approval-key signatures can reuse that authentication), `onLock` is called when
    the unlocked app locks.
  - **Pairing with this Mac's own server.** When a node's address is this Mac and `vh` is installed, the pairing
    sheet offers "Pair Using Vaulthalla on This Mac…" (`VHNodes.LocalPairing`, `design/pairing.md` §3, "Pairing
    through `vh`"). After the person agrees, Desktop runs `vh` as them: it opens the window, approves this Mac's
    request with its code once the daemon lists it, and closes the window.
  - **This Mac's own server, set up without asking** (`VHNodes.LocalNodeAutopair`, the app's `LocalNodeSetup`). The
    macOS account is an authenticated space, so for the server on this Mac the consent above is implied: at launch,
    when `vh` appears while the app runs, and after a failure every ten minutes, the credential owner pairs with it
    through the same `vh` path. `vh device pair --json` (server 1.21+; an older `vh` only opens the window and the
    defaults apply) names the listener's port, the server's install id and its key; the node is saved at
    `127.0.0.1:<port>` and the pairing connection is pinned to that key, so another server is refused before anything
    is sent; approval is number matching through `vh` as above. Anything short of approval removes the node and its
    key again. It runs only from the registry's say-so: never when a saved node's address is this Mac (whatever its
    state) or the server's install id is already saved, never after the person removed this Mac's server
    (`localNode.autopairDeclined`), and never with Keep me signed in off. The `vaulthalla` meta cask opens Desktop
    once on its first install (Homebrew sandboxes install steps away from the home folder, so the app does this
    itself), which is how `brew install --cask vaulthalla/tap/vaulthalla` ends with the server already in Desktop.
- **AI apps' own pairings** (desktop#69 follow-up). Each AI app the bridge is added to (Claude Code, Claude, Codex)
  can have its own pairing with each node: a device of its own, listed by name ("Claude Code on Cooper's Mac Studio")
  and revocable alone. It is a device of the **same account** this Mac was paired by, with the same permissions: it
  separates and names, it restricts nothing. It carries no approval key, so it can never answer a step-up, and the
  node's MCP refuses device management anyway (`device approve`, `remote enable`).
  - **The exchange** (`VHNodes.AgentPairing`, the server as released, docs/reference/device-approvals.md "Approving a
    new device from a paired one"): on this Mac's Device session `device.pairing.open`; a new key (under the lease,
    `DeviceKeys.identityForPairing`) runs the device side with `PairingClient` over a pairing-only connection pinned
    from the first byte to the node's known key (`expectedServerSPKI`), with no approval key; `device.pairing.pending`
    on this Mac's session must list a request with the new key's device id and no approval key, and the code the new
    key computed must be one of the node's three choices (a relay on either leg gives another code: the request is
    denied); `device.pairing.approve {request_id, code}` answers `step_up_required` (`device.trust`, bound to the
    request, key and code), which this Mac's approval key answers (`device.approval.challenge`/`submit`: one Touch ID
    or the Mac's password, nothing typed); the new key's `device.pair.status` must then report that key, that node
    id and that pin; the window is closed. It needs an approval key registered for this Mac on the node (once, a web
    console approval, as for cloud keys); without one the node answers `console_approval_required` or
    `approval_key_unavailable` and the attempt stops with "set up approvals first". The whole exchange has a 180 s
    deadline. Any failure leaves nothing: a pending request is denied, a device the node already approved is
    revoked, the window is closed, the new key is deleted.
  - **Where it lives.** The key: a device key like this Mac's, in the same keychain group (Secure Enclave in signed
    builds, the bridge reads it), tag `<node id>.agent.<client>` (`AgentIdentity.keyTag`). The record: the node's
    `agentIdentities[<client>]` in `nodes.json` (`deviceID`, `deviceName`, `certificate`, the `serverSPKISHA256` it
    paired under, `pairedAt`, `refusedAt`), and `pendingAgentRevocations`. Both members are left out while empty, so
    a record without AI app pairings is byte for byte what the previous version wrote, and records it wrote decode
    unchanged. Only the credential owner creates, deletes and records them (`VHNodes.AgentPairings`); the bridge reads.
  - **Which identity an app presents** (`VHCore.AgentIdentityChoice`, used by the bridge and by
    `CredentialReader(client:access:)`): its own pairing where it has one; else this Mac's only where the person
    chose it, which is the state every registration was in before (no `pairing` entry in `agent-access.json` for the
    app); else none, and the node is unavailable to the app with the reason in `nodes_list`. Never this Mac's because
    the app's own was refused or revoked: a refused own pairing (`refusedAt`, or a 403/`device_unknown` that survives
    the consumer's reload) makes the node unavailable to the app until the person pairs it again.
  - **Choosing.** Adding an AI app offers "Give it its own pairing on each node", on by default; with it on, Add
    walks the paired nodes one by one (one approval each) and reports per node; a node that can't (no approval key,
    an older server, a refusal, offline) shows the reason with Try Again and Use This Mac's Pairing. A node paired
    later shows the same on its Devices page and in Settings → Agents. Existing registrations show "This Mac's
    pairing" with Give It Its Own.
  - **Removing.** Removing an AI app, or switching a node off for it, revokes its device (`device.revoke` on this
    Mac's session, else on the app's own one-shot session: a device may revoke itself) and deletes its key now; if the
    node can't be reached the revocation is queued in the record and retried when the node's session comes online and
    whenever Settings → Agents opens, and the UI says it is pending. Removing a node revokes its apps' devices the same
    way first; any the node couldn't be told about are named, to be revoked in the node's web console.
  - **This Mac's identity and the apps'.** They are separate device rows on the node:
    - this Mac's key rotation changes nothing for them;
    - this Mac revoked on the node: the apps' pairings keep their own pins and keys and keep working; the app can no
      longer revoke them on this Mac's session, so it revokes each on its own key; a revocation queued after its key
      was deleted can then only be done in the node's web console, and the pending note says so;
    - this Mac paired again after that: a new device for this Mac; the apps' pairings are untouched;
    - this Mac's keys lost (the keychain reset): the apps' keys go with them; each app's node is unavailable to it
      ("its key is missing"), never this Mac's instead; the old devices stay on the node until revoked there (they are
      listed by name);
    - the node's server key changes: everything pairs again, as for this Mac.
  - **Noticing a revocation on the node.** The owner asks each node about each app's key whenever Settings → Agents
    opens (one connection per key, `CredentialReader.check`) and records a refusal as `refusedAt`; the bridge, which
    writes nothing, fails closed on its own (refused, reloaded, refused again).
  - **Scopes** (server 1.23, capability `device.scope`, vaulthalla-server#464). A node can hold a device to a scope,
    `read` < `write` < `destructive`: a ceiling over its user's permissions, enforced on every ws command (each declares
    an `effect`), the HTTP lanes and `/mcp`. It never adds a permission, and destructive commands still ask for
    confirmation within it. `destructive` is what every pairing could do before. Desktop uses it for AI apps' own
    pairings only: **this Mac's own pairing is never scoped** (it pairs as before, asking none).
    - Asking (`AgentPairing.pair(…, scope:)`): only of a node that announced `device.scope`, the new key's
      `device.pair.request` carries `scope`, the pending row's `requested_scope` must be it, and
      `device.pairing.approve` carries the same scope, which the node binds into the `device.trust` step-up's target
      (the approval key signs for exactly that scope). The approved device must report it, else the pairing is undone
      ("the node didn't limit it as asked"). A node without the capability is sent nothing about scopes (an older
      daemon refuses members it doesn't know): the pairing is unscoped and the row says the node can't limit it.
    - The choice per app (Settings → Agents, "Its own pairings can do": Read only, Read and change, Everything) is
      stored with the app's pairing choice in `agent-access.json` (`pairing.<client>.scope`); a new app asks for
      Read only.
    - Showing: each row shows what the node reports in `device.list` on this Mac's session (`AgentScopes.report`),
      never what was asked; a scope this build doesn't know reads as Everything, so no limit is claimed that can't be
      named. Existing unscoped pairings on a node with scopes show Everything with "Limit to …" in one click.
    - Changing (`AgentScopes.set`, `device.scope.set` on this Mac's session only; the node refuses it from a scoped
      device and from the device itself): narrowing needs nothing; widening answers the step-up (target
      `device.scope.set:<row>:<scope>`) with this Mac's approval key, one Touch ID or password; without one the row
      says to set up approvals. The node closes the device's sessions, so the bridge reconnects under the new scope.
    - The bridge: a node's `/mcp` lists only the tools within the device's scope and answers a call above it with an
      error result naming the limit ("This connection is read-only, … nothing was run"); the bridge passes it to the AI
      app verbatim and never retries it, with this Mac's identity or any. On ws it is `device_scope {scope, effect}`.
    - The vendored contract is the unmerged server commit 20097378 (`contract/SOURCE.json`); every scope member is
      optional and gated on the capability, and the compatibility baseline (1.22.2) is unchanged, so older servers
      keep working. Regenerating it surfaced a model member named `self` (`ManifestReplica`), which
      `tools/gen-contract.py` now names `selfValue`.
  - **Not in this change.** Apps' keys aren't rotated (the Mac's own 90-day rotation doesn't apply to them).
  - **Decisions** (each with its undo):
    1. Key tag `<node id>.agent.<client>`. Undo: change `AgentIdentity.keyTag` (keys under the old tag are orphaned;
       pair again).
    2. The identity lives in the node's record, certificate included. Undo: drop `agentIdentities` (identities are
       forgotten; pair again).
    3. Each identity keeps its own pin, so it doesn't depend on this Mac's record staying paired. Undo: read the pin
       from `node.pairing` in `CredentialReader.presented`.
    4. No `pairing` entry means this Mac's pairing, so existing registrations keep working. Undo: treat a missing
       entry as own (existing registrations then need pairing first).
    5. `agent-access.json` is version 2 whenever it carries a choice, so an older bridge refuses it rather than
       presenting this Mac's key. Undo: always write version 1.
    6. The approval key is required; a console approval isn't offered as a fallback. Undo: on
       `consoleApprovalRequired` in `AgentPairing`, send `device.approval.request` and poll `device.approval.status`.
    7. A request that carries an approval key is refused. Undo: drop that guard in `AgentPairing.exchange`.
    8. A 180 s deadline for the whole exchange, cleanup after it. Undo: change `AgentPairing.timeout`.
    9. Revoke on this Mac's session, then on the app's own. Undo: drop `ownSession` in `AgentRevocation.revoke`.
    10. Queued revocations retry on the node's session coming online and on opening Settings → Agents; no timer.
        Undo: add a timer in `AppModel`.
    11. Node refusals are noticed by the owner's check on opening Settings → Agents. Undo: remove
        `AgentPairingCoordinator.check()` from the view's task.
    12. Apps' keys aren't rotated. Undo: none needed; rotation would add a one-shot Device session with
        `device.identity.rotate`.
    13. "Give it its own pairing" is on by default for a new Add. Undo: start `ownPairingOnAdd` empty.
    14. `AppModel` edits start from the registry's current record, so an edit can't drop identities written beside
        it. Undo: use `node(withID:)` again in `AppModel.record`.
    15. `PairingClient.Configuration.approvalKeySPKI` (the live test pairs its Mac with one). Undo: remove it.
    16. `nodes_list` adds `identity` (`own`/`mac`) and `available`. Undo: drop both fields.
    17. AI apps' own pairings ask for a scope, Read only by default. Undo: `AgentAccess.defaultScope = .destructive`.
    18. Scopes are sent only to nodes announcing `device.scope`; others pair unscoped and say they can't limit it.
        Undo: drop the capability check in `AgentPairing.pair` (older daemons then refuse the pairing outright).
    19. A node that approves without applying the asked scope is undone. Undo: drop the `scopeNotApplied` check in
        `AgentPairing.exchange`.
    20. Rows show the node's `device.list` report, not the record's `scope` (kept only as what was confirmed at
        pairing). Undo: show `AgentIdentity.scope` in `AgentNodePairings.scopeLine`.
    21. Scope changes go only over this Mac's session; widening needs the approval key, with no console fallback.
        Undo: add `device.approval.request` polling on `needsApprovalKey` in `AgentScopes.set`.
    22. An unknown reported scope reads as Everything. Undo: map it to `.unknown` in `AgentScopes.report`.
    23. This Mac's own pairing is never scoped. Undo: none intended; it would mean passing `scope` in `PairingFlow`.
    24. The generator renames members Swift can't store (`self`, `Self`, `init`, `Type`) with a `Value` suffix. Undo:
        drop `UNUSABLE_MEMBERS` in `tools/gen-contract.py` (the contract then doesn't compile).
- **Linked servers** (the server's design/peers/link.md; Vaulthalla 1.27.0 and newer, on for everyone). Two
  Vaulthalla servers can be linked: a long-lived, mutually pinned connection between them, the trusted connection
  mirrored vaults travel over (it carries nothing else). A node links servers when its advertised command set
  (`meta.hello`) has `peer.list` (`LinkedServers.supportsLinking`); a legacy node without `meta.hello` is asked, and
  "Unknown command" means the same. An older node shows "needs Vaulthalla 1.27 or newer" in All Nodes and the Link
  Servers sheet, never an error, and Link Servers is always offered. Desktop brokers the link between two servers it
  is paired with, so nothing trusts a key on first use and no number is shown to anyone.
  - **Who.** A person, in the app, on this Mac's own full-access, directly connected Device session, as a super admin
    on both servers. The servers decide it on RBAC alone (no step-up for such a device, decision 2 of link.md; refused
    during the account's recovery cooldown, `recovery_cooldown`). Agents, scoped AI app pairings and relayed sessions
    are refused by the server (`peer_forbidden`), and the bridge offers no way to try (§5).
  - **Preconditions** (`ServerLinking.check`, before anything is opened): both nodes paired, different servers
    (pins and server ids), and `peer.list` answering on each. Its refusals are exactly the server's linking checks, in
    order: `denied` (not a super admin), `peer_forbidden` (not a full-access, direct device); no `peer.*` commands
    (`meta.hello`, else "Unknown command") is an older server ("needs Vaulthalla 1.27 or newer"); offline is
    offline. Each failure names the node. A link
    both already record is "already linked"; one only one side records is offered for unlinking (below).
  - **The exchange** (`VHNodes.ServerLinking`, link.md "Desktop-brokered, in full"): `peer.pairing.open` on the
    accepting server (its answer's key and node id must be this Mac's pin and record for it); `peer.link.start` on the
    dialling one with the accepting server's endpoints and `expect_spki` = this Mac's pin for it; `peer.link.status`
    until it shows its code (the peer it reached must carry that pin and node id); `peer.pairing.pending` on the
    accepting server must list a request from this Mac's pin for the dialling server (a request in its name from
    another key is denied: `wrongKey`) whose three `code_choices` include the dialling server's code (else denied:
    `codeMismatch`); `peer.pairing.approve {request_id, code, expect_spki}` with that pin (the server checks the key
    before the code); `peer.link.status` until `linked`; `peer.pairing.close`. Both rows record `compared_by: desktop`.
    A 300 s deadline covers everything.
  - **Which server dials.** The accepting server must be reachable from the dialling one. The one advertising the more
    reachable address class (`Node.endpoints`, loopback never counts) accepts first; on a tie the first picked dials.
    The endpoints passed are this Mac's configured address for the accepting server (unless it is this Mac), then
    everything it advertises (`peer.pairing.open`'s `endpoints` and the saved `device.endpoints`), same network first
    and loopback last (it only helps when both run on one host), at most 32. A dial that reaches nothing ends `failed`
    with no `address`: that direction is undone (attempt finished, window closed) and the other is tried; if neither
    reaches, "they need a route to each other: the same network, a VPN, or a forwarded port on one of them", with the
    dialling servers' reasons. A dial that reached the other server and failed there is a failure, not a direction.
  - **Undoing.** Every failure, timeout and cancellation (the caller's task) runs the clean-up outside the cancelled
    task: the dial cancelled (`peer.link.cancel`) unless it was approved, a seen request denied, the window closed
    (which expires any request this Mac never saw). After an approval the dial is never cancelled: the clean-up waits
    up to 10 s for the dialling server to record the link (then it is linked after all) or to fail; if it failed, the
    accepting server holds a row the other lacks (the server documents this), returned as `halfLinked` for the sheet to
    offer Unlink there. `LinkedServers.oneSided` finds the same from both nodes' `peer.list` for All Nodes.
  - **The handshake, stated** (`VHNodes.LinkHandshake`). Trust never spreads by itself: Desktop makes a link easy to
    find and quick to do, and the two servers still shake hands, with the boundary stated before anyone confirms.
    Desktop relies on the servers' own refusals (every linking command needs a super admin there; agents, scoped and
    relayed devices get `peer_forbidden`) and never works around one. What the sheet offers follows where this Mac's
    account may link servers (`LinkedServers.plan`, by each node's `peer.list` answer):
    - **Both** (`handshake`): one screen. Before Link is enabled it shows both servers by name and address, the key
      this Mac pins for each (short form, as Overview's "Server key"), and per direction what the other server will
      hold there: accounts shared as identities only; no vault mirrored until one side offers and the other accepts;
      and its default role on vaults mirrored with it, a picker per direction that defaults to "No role"
      (`LinkRoles.options`: `roles.vault.list` without `implicit_deny`, which the server refuses as a link default).
      After the link, a chosen role is set on that side (`peer.policy.set`, the peer named by its pinned key); "No
      role" sends nothing. A refusal (it needs `vault.roles.assign` on every vault) leaves the link as it is, and the
      sheet says which role wasn't set on which server and why.
    - **One side only, or a server not paired here** (`request`): no one-screen link. Request a Link: the person
      gives the other server's address (pre-filled from this Mac's record when it is paired), and the server where
      this Mac is a super admin dials it (`peer.link.start`, with `expect_spki` = this Mac's pin for the other server
      when it has one). The sheet shows the code and that server's full key to read to the other admin, who opens
      Accept a link there (the console's Linked servers, or Desktop's Accept a Link Request) and approves; it follows
      `peer.link.status` while waiting and offers Cancel (`peer.link.cancel`; closing the sheet cancels too). The other
      server's `no_pairing_window` (it reaches the dialling server as its words) becomes "B has no window open for
      linking. Ask its admin to open Accept a link there first, then request again."
    - **Neither**: nothing can be started from this Mac, said in a sentence.
    - **Accepting** (`LinkAcceptance`): Accept a Link Request on a node where this Mac may link servers opens its
      window (`peer.pairing.open`; another open window is said plainly), shows that server's key, addresses and when
      the window closes, lists `peer.pairing.pending` with each requesting server's key, and approves one with the code
      the person picks among its three (`peer.pairing.approve` with `expect_spki` = the key shown; a wrong code declines
      it) or denies it (`peer.pairing.deny`). Closing the sheet closes the window (`peer.pairing.close`).
  - **UI** (All Nodes; `LinkedServersModel`, `LinkedServersPanel`, `LinkServersSheet`, `AcceptLinkSheet`). Nothing
    shows while no node reports the feature on (`LinkedServers.availability`: on, or on but not permitted; off, older
    and unreachable nodes show nothing), polled every 15 s while All Nodes shows. With one or more: a "Linked servers"
    panel, per such node its links (connected or not and since when, which side dialled, round trip, version, who
    compared the code) with Rename… (that node's name for it only) and Unlink… (confirmed; the other side is told and
    unlinks too), any one-sided link with Unlink, and per node where this Mac may link servers Accept a Link Request…
    and Link… (pre-filled). Two paired nodes that link servers and that neither readable side records as linked
    (`LinkedServers.suggestions`; at least one side must be one this Mac may act on) get a quiet row "A and B are not
    linked" with Link…, which only opens the sheet with both picked. Link Servers… in the header is always offered.
    The sheet picks the first server and the second (another node, or "Another server, by address"), then shows the
    plan above, progress, and the result or the reason.
  - **Preview** (`AllNodesPreviewData`, DEBUG, with `-VHDebugPreviewData YES`): Home lab may link servers, Studio
    answers as an account that isn't a super admin. `-VHDebugLinkServers YES|pair|address|accept` opens the sheet (or
    Accept a Link Request), `-VHDebugLinkStart YES` presses its button, `-VHDebugLinkBoth YES` makes Studio a super
    admin too (the handshake then completes between the two preview transports), `-VHDebugLinkRole <name>` picks a
    role, `-VHDebugLinkRoleRefused YES` has Studio refuse it, `-VHDebugLinkRequest waiting|nowindow|linked|denied`
    ends a request, `-VHDebugLinkAccept busy` takes Home lab's window, and `-VHDebugSnapshotDelay <s>` waits before
    the capture.
  - **Contract.** Vendored from server main cc41d5d4 (1.26.2): it adds the `peer.*` family with two auth levels,
    `peer_pairing` and `peer` (server-to-server only; `WsAuth.peerPairing`, `.peer`), which the generator now names in
    Swift style. The compatibility baseline is unchanged.
  - **Pairing code.** Desktop never computes the server pairing code (it has neither side's nonce): it compares the
    dialling server's code with the accepting server's three choices and lets the accepting server check it again, so
    the published vector (`core/test-assets/peer/pairing-vectors.json`) has no Desktop counterpart.
  - **Decisions** (each with its undo):
    1. The more reachable server (by advertised class) accepts first. Undo: always let the first picked dial in
       `ServerLinking.bothWays`.
    2. Only a dial that never connected (`failed` without `address`, including the wrong key at an address) counts as
       unreachable and tries the other direction. Undo: retry on every `failed` in `ServerLinking.direction`.
    3. This Mac's configured address for the accepting server goes first in the endpoints. Undo: drop it in
       `ServerLinking.endpoints`.
    4. A request in the dialling server's name from another key fails the whole attempt (denied), rather than waiting
       for the right one. Undo: keep polling in `findRequest`.
    5. After an approval the dial is never cancelled; a late record still counts as linked. Undo: cancel in `undo`
       regardless of `approved`.
    6. Availability is polled every 15 s while All Nodes shows. Undo: change `LinkedServersModel.watch`.
    7. The feature is hidden on a node that is off, older or unreachable; shown (with the reason) when the account
       may not link there. Undo: `ServerLinkAvailability.isOn`.
    8. The sheet's wording replaces link.md's "Each will be able to receive the vaults you mirror to it" with what the
       link is today. Undo: the text in `LinkServersSheet.choose`.
- **Mirrored vaults** (the server's design/peers/mirror.md; Vaulthalla 1.27 and newer). A node page beside Vaults,
  listed only when the node's command set (`meta.hello`) has `mirror.list` (`AppModel.sections(for:)`; a legacy node
  never shows it). Read-only in this version: it matches the web console's Linked servers › Mirrored vaults, whose
  rules and wording are ported, not reinvented.
  - **Model** (`Sources/VHNodes/Mirrors/`, pure, `MirrorModelTests` ported from the console's `model.test.ts`):
    `MirroredVault` (one `mirror.list` / `mirror.get` row, with `advice`, `pending_changes`, `first_copy`, `link_up`,
    `confirmed_at`, `settings`; unknown roles and states stay `.other`), `MirrorModel` (the console's `model.ts`:
    role and state in words, advice, position, which `MirrorAction`s apply to a role and state, their labels) and
    `MirrorCopy` (the console's `copy.ts`). A state the server didn't send reads Unknown, the link is unknown without
    a linked server and down once it is unlinked: nothing reads healthy by guess.
  - **Views** (`App/Vaulthalla/Features/Mirrors/`): `MirroredVaultsView` (the list: vault, other server, this server's
    role, state, pending changes, last confirmed, link; polled every 15 s; the empty state says whether a server is
    linked, from `peer.list`), `MirrorDetailView` (state and reason, first copy, advice, details, per-link settings
    read-only; `mirror.detach.preview` on a held copy for copies compared, missing files and held changes; polled
    every 5 s while something runs), and `VaultMirrorLine` ("Mirrored with <server>" in the vault inspector, opening
    the detail through `AppModel.openMirror`).
  - **Actions** go in `MirrorActionsBar.swift` only: it lists `MirrorModel.actions(_:)` with the console's labels as
    disabled buttons today; each action piece wires its button there and adds its own sheet beside it.
  - **Relink** (`mirror.relink.*`, `MirrorRelink` from the console's `relink.ts`): `MirrorRelinkSheet` (Reconnect…) requests, waits, compares, plans, applies (name typed);
    `MirrorRelinkRequestsPanel` (list page) accepts, declines or approves (name typed) only on its own server, by a click.
  - **Preview data** (`MirrorsPreviewData`): every role and state, a link down, pending changes, a first copy, a core
    deleting its vault, a take over, starts, a detached copy; `-VHDebugMirrorsEmpty YES` empties the list and
    `-VHDebugMirror <vault id>` opens a detail for snapshots.
  - **Opaque copies** (`mirror.opaque.*`, server #554, the release after 1.37.0): a vault offered to a linked server
    that holds it as ciphertext only. `OpaqueCopies`/`OpaqueCopy` (`Sources/VHNodes/Mirrors/OpaqueCopies.swift`, the
    console's `opaque/model.ts` and `links.ts`, tests `OpaqueCopiesTests` ported from its `model.test.ts`) and
    `OpaqueMirrorCopy` (its `copy.ts`, word for word, plus one sentence for an older node). On the Mirrored Vaults
    page, only where `meta.hello` lists `mirror.opaque.list`: **Offer an opaque copy** in the header
    (`OfferOpaqueCopySheet`: own vaults only, unavailable servers with the reason from `peer.list` health features,
    optional retention, the boundary in two lists), `OpaqueCopiesPanel` `.waiting` under the mirror offers (Accept,
    Decline) and `.copies` under the table (Cancel offer, Sync now, End copy through `OpaqueEndCopySheet` with no
    default choice, Remove copy; publish state, reason, next attempt, what is restorable). Typed refusals in the
    console's words; a step-up reads as every mirror action's ("This Mac can't give that approval."): no approval
    flow of Desktop's own. Recovering from a copy and claiming a kept one stay on the server's command line. The AI
    bridge refuses `mirror.opaque.*` with the rest of `mirror.*`. Preview data: `OpaqueCopiesPreviewData`.
- **A vault's several buckets** (`vault.remote.list|add|set|remove`, the server's design/storage/several-buckets.md; the
  release after 1.40.0). Shown only where `meta.hello` lists `vault.remote.list` (`NodeQueries.showsBuckets`); any other
  node, and one that hasn't said, keeps the one-bucket Storage tab unchanged.
  - **Rules** (`Sources/VHNodes/Buckets/`, pure, `VaultBucketsTests`; the console's `bucketRules.ts` is the reference):
    `VaultBuckets` (state, share held, last sync, access, read order, tiers, naming a vault's buckets), `BucketAdding`
    (the form, the estimate and its total or "unknown"), `BucketRemoval` (the report's problems, a running or stopped
    removal), `BucketRefusal` (words for every refusal code; a test reads the vendored contract, so a new code without
    words fails it). A figure the server doesn't give stays unknown.
  - **Approvals** (`BucketCommands`): only these send `start`, `confirm` or `vault.remote.abort`. The `keys` step-up is
    answered by `DeviceApproval.send`, and only for the target of this command and this vault. Estimates and reports go
    through `NodeQueries` and ask for nothing. What starts is exactly what was estimated or reported.
  - **Views** (`App/Vaulthalla/Features/Vaults/Buckets/`): `VaultBucketsTab` in Vault Settings (the list every 30 s, every
    5 s while a bucket fills or goes; the status every 3 s while a removal runs), its Add, Settings, Remove and Keep
    sheets, and `VaultBucketsSummary` in the inspector. A stopped removal is resumed through the Remove sheet, with its
    report and the vault's name typed again.
  - **Preview data** (`VaultBucketsPreviewData`): `-VHDebugBuckets one|filling|limited|removing|stopped` and
    `-VHDebugBucketSheet add|settings|remove|keep`.
- **What stays on the server's disk** (`fs.keep.*`, `fs.free`, `fs.local.*`, the server's design/storage/several-buckets.md
  §5; the release after 1.40.0). Shown only where `meta.hello` lists `fs.local.job.get` (`NodeQueries.managesServerSpace`),
  and only for items the listing gives `kept`. It is the server's disk; Finder's kept items are this Mac's.
  - **Rules** (`Sources/VHNodes/ServerSpace/`, pure, `ServerSpaceTests`; the console's `localSpace.ts` is the reference): what
    is offered, the marks, the reports added up for several items (`ServerSpacePlan.load` never sends `apply`), words for
    every reason and refusal code (a test reads the vendored contract), the limit, `FileWhereabouts`, and `ServerSpaceRun`,
    the only sender of `apply`: item after item, a dropped connection keeps asking, another job's answer is never its own.
  - **Hybrid vaults** (`fs.store.set`; `NodeQueries.hasHybridVaults`, server 1.44): an item with `store` in the listing offers
    `disk` and `cloud` instead, only at the vault's top (`FileItem.isAtTop`); `ServerCloudPlan` says it once, and archived
    copies are agreed to per item the server asked about. `HybridSpace` is the settings' part. The same server has the one rule
    for a vault and its bucket: `NewVaultDraft` and the Sync tab then show the conflict setting only for buckets with readable
    names. Changing an existing vault to hybrid is the console's and `vh`'s.
  - **Views**: `App/Vaulthalla/Features/Files/ServerSpace/` (the sheet and the parts it shares with Vault Settings),
    `ServerSpaceSettings` (the Server Space tab), the sidebar's "Where it is".
  - **Reading a file that is only in the buckets** (`VaultLanes+OnServer`, only on a node with the command above).
    The server sends nothing until it has the whole file, and its own download goes on when the request ends. So a GET that
    got no answer in time is followed by `HEAD /download` (`X-Vaulthalla-On-Server: yes|arriving|no`) every 3 s until
    `yes`, then read again; `no` starts the download again, four times at most. A folder with such files gets a request
    time of an hour. `content_archived`, `fetch_no_space` and `fetch_budget` are final and have words.
    Files asks above 100 MB (`BucketFetch`); Finder can't ask, it only waits.
  - **Looking never fetches** (`ThumbnailStep`). `/preview/batch` answers for the size the node has. Any other size, a poster, a
    probe or a video stream would make the node get the original. So for such a file only a ready picture at the
    size the batch names is fetched, in Files, the sidebar and Finder; the gallery's video waits for **Get It and Play**; Quick Look
    gets a file only when it was opened on that file alone.
  - **Preview data** (`ServerSpacePreviewData`, vault 3): `-VHDebugServerSpace unmet|unlimited|cannot|busy` and
    `-VHDebugServerSpaceSheet keep|stopKeeping|free`.
- **Signing and the shared container** (desktop#4; evidence from the desktop#2 spike). The File Provider extension
  is sandboxed and must read the same registry and device keys as the app, so signed builds share an App Group and a
  keychain access group.
  - **Signing variants.** Signed builds use the Valkyrian Labs LLC team (`ZG2G6V7GLC`): `App/Config/Signing.local.xcconfig` (gitignored) or
    `DEVELOPMENT_TEAM=ZG2G6V7GLC -allowProvisioningUpdates`. Never sign with a personal team: automatic signing
    registers the bundle ids on whichever team builds first, and a free team then keeps them (that is how
    `sh.vaulthalla.desktop` was lost). Builds without the LLC team are Unsigned.
    `Base.xcconfig` derives `VH_SIGNING` from `DEVELOPMENT_TEAM`: **Team** when it is set, **Unsigned** otherwise. The
    targets use `Vaulthalla.$(VH_SIGNING).entitlements` and `FileProvider.$(VH_SIGNING).entitlements`. Team signs with
    Apple Development; Unsigned signs ad hoc (or not at all in CI, `CODE_SIGNING_ALLOWED=NO`) and names no group,
    because the group entitlements need a team.

    | Bundle | Id | Team entitlements | Unsigned |
    |---|---|---|---|
    | app | `sh.vaulthalla.app` | `application-groups` `$(TeamIdentifierPrefix)sh.vaulthalla.app`, `keychain-access-groups` `$(AppIdentifierPrefix)sh.vaulthalla.app`; **unsandboxed** (1Password IPC, D5), hardened runtime | none |
    | File Provider extension | `sh.vaulthalla.app.fileprovider` | `app-sandbox`, `network.client`, the same App Group and keychain group | `app-sandbox`, `network.client` |
    | `vaulthalla-mcp.app` (minimal bundle, §5) | `sh.vaulthalla.app.mcp` | the app's: the same App Group and keychain group | none |

    All three App IDs are registered on the LLC team, each with a Developer ID profile for release. Their profiles carry only
    `keychain-access-groups = <TEAM>.*`. The team-prefixed App Group (macOS style, not `group.`) needs no portal
    registration or profile entry, and File Provider needs no capability (desktop#2 E2, E3). The extension's
    `NSExtensionFileProviderDocumentGroup` is the same group (`VH_APP_GROUP`). At run time a process learns its group
    from its own signature (`VHCore.AppGroup.entitledIdentifier()`, `SecTaskCopyValueForEntitlement`), so nothing is
    configured twice.
  - **Container layout.**

    ```
    ~/Library/Group Containers/<TEAM>.sh.vaulthalla.app/   signed builds
      nodes.json                  the registry (the owner writes, everyone else reads)
      credential-owner.lease      the owner's flock lease, next to the registry
      File Provider Storage/      fileproviderd's own (not Desktop's)
      (desktop#4) the per-domain databases
    ~/Library/Application Support/Vaulthalla/                 before the move, and builds without a team
      nodes.json                  the registry of builds without the App Group
      nodes.json.migrated         after the move: the old registry, byte for byte (backup; removed in a later release)
      nodes.json.moved            after the move: the marker {registry, appGroup, sha256, migratedAt}
      credential-owner.lease      the old lease; the owner holds it after the move
    ```
  - **Migration** (`VHCore.RegistryMigration`, run by `RegistryOwnership.open` when the owner starts). The owner takes
    the App Group registry's lease, which makes it the only migrator. It then takes the Application Support lease too,
    so no other process can write either file meanwhile. If an older Desktop owns the old location, the migration
    waits for a later launch and the app opens the old registry read-only, as before. The steps are copy, verify, then
    switch, and nothing is ever deleted:
    1. write `nodes.json.migrating` in the group (`F_FULLFSYNC`, then an atomic rename) and read it back (bytes and
       nodes);
    2. move it to `nodes.json` without replacing anything (`RENAME_EXCL`), and read that back;
    3. write the marker (the switch);
    4. rename the old file to `nodes.json.migrated`, then keep holding the old lease, so an older build started
       alongside stays read-only.

    Each crash point resumes. An interrupted copy is redone. A group registry identical to the old one, with no
    marker, gets the marker. A marker with the old file still in place (the same hash) gets the rename. Running it
    again changes nothing. It refuses instead of guessing in three cases, and the old file is never touched: an
    unreadable or newer-format registry (`failed`: the app keeps the old location and reports the file as before),
    two registries that differ with no marker (`conflict`: the group's started fresh and wins), and a marker naming
    another team's container (`pointsElsewhere`: a team change; keys don't cross teams either, so nodes are paired
    again).
  - **Who reads which registry** (`RegistryLocation`). The owner: what `RegistryOwnership.open` returns. Consumers
    (`vaulthalla-mcp`, a second app instance): `resolve`. With the group, the group's registry, unless an unmigrated
    one still sits in Application Support. Without the group, wherever the marker points, else Application Support.
    So an unsigned build or the plain `vaulthalla-mcp` binary follows a migration and uses the same registry and
    lease as the signed app. The extension: only the group's registry (`RegistryLocation.appGroup`), since the sandbox
    can't see Application Support.
  - **Proof.** `swift test` covers every step and crash point (`RegistryMigrationTests`). The signed check
    (desktop#4 PR) migrated an existing `nodes.json` byte for byte. Both the signed and the plain `vaulthalla-mcp`
    then served the group's registry, and the sandboxed extension read it and found an app-created Secure Enclave key.

## 4. Pairing protocol (summary; the normative spec is `design/pairing.md`)

1. **Device identity.** Desktop creates one P-256 key per node in the Secure Enclave (`SecKeyCreateRandomKey`,
   `kSecAttrTokenIDSecureEnclave`, `.privateKeyUsage`, so no prompt per handshake). It wraps the key in a
   self-signed certificate, giving a Keychain `SecIdentity`. The device id is the SPKI SHA-256.
2. **Open a window.** In the web console ("Pair a device") or with `vh device pair`, a signed-in user opens a pairing
   window. It lasts 10 minutes and belongs to that user.
3. **Request.** Desktop connects over TLS to `host:36972` with its certificate and sends `device.pair.request`
   with its name, platform, version and a *commitment* to its nonce. It records the server's SPKI (not trusted
   yet). The daemon refuses while no window is open and answers with its own nonce; Desktop then reveals its nonce
   (`device.pair.confirm`). Committing first stops a man in the middle from grinding the 6-digit code.
4. **Compare.** Both sides derive the code from both SPKIs and both nonces. Desktop shows "Approve on <node>:
   **482 913**". The approval UI shows the device name, platform and source IP with three candidate codes; a man
   in the middle holds a different key on each leg, so his codes can't match.
5. **Approve with one click.** The window owner clicks the code the Mac shows (number matching; `vh device approve
   <id>` asks for it). A wrong pick denies the request. The device row is created, bound to that user; Desktop's
   pending request resolves with the node id and name, and it pins the server SPKI.
6. **Reconnect.** Every later connection is mutual TLS with pinned SPKIs, with no password, token or cookie. Desktop
   reconnects across network changes, because nothing is bound to IP.
7. **Rotation.**
   - Desktop rotates its key every 90 days, or on demand, through `device.identity.rotate` on an authenticated
     session. The old key signs a proof endorsing the new SPKI, and the old SPKI stays valid until the new one is
     first used.
   - The daemon rotates its server key by announcing the next SPKI ahead of the switch.
8. **Revocation.** Revoke in the web console, CLI or Desktop. The daemon closes the device's live sessions and
   refuses its SPKI. Desktop shows "This Mac was unpaired from <node>" and offers to pair again.

Approval follows ordinary account semantics **[D3]**:
- A device acts as the user who approved it, with that user's RBAC.
- Any user may pair devices to their own account.
- Super admins may list and revoke every device.

There is no device-scoped permission system.

## 5. MCP design

**One catalog, two transports, one execution engine.**
- **Catalog.** `mcp::Catalog` in `core/usage` (the library both `vaulthalla-cli` and the daemon link), built from
  the usage book plus the `OperationSpec` catalog. Compiled in, not fetched: `tools/list` works with the daemon down,
  and version skew fails closed because an older daemon rejects options it doesn't know.
  - Typed tools come from operations with a CLI binding (23 of 33 today; every new op adds one). Annotations come
    from `effect`.
  - `vh_help {path}` browses the usage book and its examples.
  - `vh_read {command}` runs read-only CLI leaves (`readOnlyHint`, so clients may auto-approve);
    `vh_run {command}` runs any other leaf (`destructiveHint`). Every CLI leaf declares `effect: read | write |
    destructive`, and a test enforces it.
  - Never exposed (`mcp::exclusions()`, pinned by a test): key and secret export, `secrets update`,
    `setup`/`teardown` (incl. `set-super-admin-password`), and `fs get|put` (until there is a byte-safe design).
- **Local.** `vh mcp` runs the MCP server over stdio inside `vaulthalla-cli` and executes non-interactive CLI frames,
  so authorization is the existing peer-UID mapping.
- **Remote.** `/mcp` (Streamable HTTP) on the device listener, authenticated by the device certificate, executes
  the same catalog through `Router::executeLine(line, deviceUser)`.
- **Confirmations.** A tool never prompts and never passes bypass flags on its own.
  - A refusal for want of confirmation returns `{needs_confirmation, message, how_to_confirm}`; the agent re-calls
    with an explicit `confirm` argument, which the skill says needs the human's approval first.
  - Any destructive leaf additionally needs `confirm.destructive`, enforced in the MCP layer whatever the command's
    own prompt does.
  - Clients that support MCP elicitation may get the prompt directly later.
- **External clients and future embedded agents.** Most MCP clients can't present a client certificate. Desktop
  therefore ships a `vaulthalla-mcp` stdio bridge at `Vaulthalla.app/Contents/Helpers/vaulthalla-mcp` (as built:
  `Sources/VHMCP` + `Sources/vaulthalla-mcp`). The Xcode target of the same name builds a minimal background-only
  bundle, `Contents/Helpers/vaulthalla-mcp.app`, which the app's "Embed MCP Bridge" phase copies and signs; "Link MCP
  Bridge" then points `Contents/Helpers/vaulthalla-mcp` at its executable, the path clients are given.
  - **Trust.** It reads the node registry (`nodes.json`, wherever the app keeps it: `RegistryLocation.resolve`, §3
    "Signing and the shared container") and presents the device identity the app created for each node
    (`DeviceKeys`), pinning the server SPKI from the record, exactly like the app's HTTP lanes. It is a
    credential consumer (§3, "Credential ownership"): it never takes the lease, so it creates, rotates, deletes and
    writes nothing. A Secure Enclave key lives in the data protection keychain, so the helper must be
    signed by the same team with the app's `keychain-access-groups` (`$(AppIdentifierPrefix)sh.vaulthalla.app`).
    That entitlement is restricted on macOS and a bare executable can't carry a provisioning profile (AMFI kills it),
    which is why the bridge is a bundle: it embeds its own profile (Developer ID "Vaulthalla Desktop MCP" in release)
    and carries the app's App Group too, so it reads the same registry without a cross-app data prompt. Unsigned
    and development builds use the file-keychain software key, whose access list names the app: the Keychain may
    ask whether `vaulthalla-mcp` may use it (an ad hoc signature changes with every build).
  - **The logo.** To a client on MCP 2025-11-25 or later the bridge's `serverInfo` carries `icons` (the app icon at
    64 and 128 pixels as PNG `data:` URIs, `Sources/VHMCP/BridgeIcon.swift`, checked against the asset files by a
    test), a `description` and `websiteUrl`; a client that asked for an older revision gets none of the three. The
    Claude desktop bundle carries the app icon as `icon.png`. Whether an AI app shows a server's icon is its choice.
  - **One server for every paired node.** `tools/list` returns `nodes_list` (id, name, host, port, pairing state,
    reachable now?) and each reachable node's tools from its `/mcp`, each with an added required `node` argument
    (the node id or display name). Annotations pass through unchanged. Tools are listed once per name; when nodes on
    different versions define a name differently, the variant offered by the most nodes (ties: the first in the
    operator's order) keeps the name and the others are listed as `<name>_v2`, `_v3`, … with their own unchanged
    definitions and a note naming their nodes; a call reaches only the nodes that define it that way, so annotations
    are never merged. The bridge adds no tool besides `nodes_list`, never one the daemon doesn't offer, and drops
    (defensively; the daemon never offers them) tools named for key or secret export/import, and refuses `vh_run`
    command lines that would export or import keys. Likewise for linked servers ("Linked servers" in §3): no tool
    named for peers (`peer_*`, `peers_*`) is listed, and a `command` (`vh_run`, `vh_read`, `vh_help`) starting with
    `peer` (or `vh peer`) is refused before it reaches a node (`ToolCatalog.isServerLinking`, pinned by
    `BridgeTests.serverLinkingNeverReachesANode`); the node refuses agents with `peer_forbidden` anyway.
  - **Calls.** `tools/call` goes to the named node's `/mcp` with the arguments minus `node`; the node's result
    (`isError`, structured `needs_confirmation`) or JSON-RPC error comes back verbatim, so the destructive gate and
    confirmations work exactly as with `vh mcp`.
  - **Per node:** `initialize` lazily, once per connection; `MCP-Protocol-Version` on every later request; a 400
    (refused before anything ran) re-initializes and retries once; a 403 retries once on a fresh connection made from
    the reloaded registry record and Keychain (the owner may have rotated the key, §3), then reports the node revoked.
  - **Deadlines and cancellation.** A call is abandoned after `VAULTHALLA_MCP_TIMEOUT` seconds (default 600, `0`:
    none), the daemon's own variable and default; the node may still finish it. `notifications/cancelled` cancels the
    call's HTTP request and its answer is never sent. Calls run concurrently; `ping` is always answered.
  - **Offline nodes** lose their tools; calls to them return an `isError` result that says why. After
    `notifications/initialized` the bridge polls every 60 s and sends `notifications/tools/list_changed` when the
    list changes (it advertises `tools.listChanged`).
  - **Hygiene.** stdout carries only protocol messages; logs go to stderr (`VAULTHALLA_MCP_LOG`) and never include
    tool arguments or results.
  - **Implementation choice.** The small JSON-RPC surface (`initialize`, `notifications/initialized`, `ping`,
    `tools/list`, `tools/call`, `notifications/cancelled`) is implemented directly over `JSONValue` instead of
    `modelcontextprotocol/swift-sdk`: results must pass through as raw JSON rather than be re-encoded through the
    SDK's typed models, and the SDK's package graph brings swift-nio, swift-log, swift-system, eventsource and a
    branch-pinned docc plugin into an app that otherwise depends on swift-certificates alone.
  - **Registration: the app adds it** (`Sources/VHAgents`, Settings → Agents). One row per AI app with its state and
    one action (Add, Repair, Remove). Every external program runs with an argument array (`ProcessRunner`: never a
    shell, stdin `/dev/null`, a deadline with SIGTERM then SIGKILL, output capped and treated as data, in an empty
    working directory so no project's servers are involved). The CLIs are looked for in `~/.local/bin`,
    `~/.claude/local`, `/opt/homebrew/bin`, `/usr/local/bin`, then the login shell's PATH, asked once per launch by
    starting the user's shell (from the user database) as `-l -c` with a fixed program that prints `$PATH` behind a
    marker; nothing is interpolated into it. A missing CLI, one too old for the subcommand (it refuses it as unknown),
    one answering in an unknown form, or one that times out is a typed state (`AgentAppStatus`), and nothing is
    changed. Add is blocked while the bridge's path won't last (`BridgeLocation`: a disk image, App Translocation,
    the Trash, a temporary folder), with the existing "move it to Applications" advice for other places.
    - **Claude Code** (CLI and the Code tab of the Claude app, one user configuration): status
      `claude mcp get vaulthalla-desktop` (scope, Claude Code's own health check, command, arguments); add
      `claude mcp add-json --scope user vaulthalla-desktop {"type":"stdio","command":<bridge>,"args":["--client","claude-code"]}`,
      after `claude mcp remove --scope user` when the user scope has a stale or hand-made one; remove
      `claude mcp remove --scope user`. Local and project scopes are never touched. Desktop never writes
      `~/.claude.json`.
    - **Codex** (CLI, Codex in ChatGPT, the IDE extension, one `config.toml`): status `codex mcp get … --json`; add
      `codex mcp add vaulthalla-desktop -- <bridge> --client codex` (replaces an entry of that name); remove
      `codex mcp remove`. Desktop prefers ChatGPT's bundled CLI and falls back to a standalone CLI. The row reports
      when the saved server is disabled and directs open ChatGPT sessions to restart under MCP servers after a change.
      The CLI can't set `tool_timeout_sec`, so `CodexConfigEdit` inserts that one line into the
      server's own `[mcp_servers.vaulthalla-desktop]` table (or rewrites its existing line), atomically beside the
      file (through a symlink, beside its target; the old mode kept; nothing replaced if Codex wrote the file
      meanwhile; no backup left). Any other shape (no single such table, an inline table, dotted keys, an unclosed
      multi-line string) is refused, the timeout stays at Codex's 60 s, and the row says so.
    - **Claude (the desktop app's chat)**: Add builds an MCP Bundle (`MCPBundle`, MCPB manifest 0.3) in a new
      temporary folder and opens it with Claude (`NSWorkspace.open(_:withApplicationAt:)`); Claude's own install
      sheet finishes the job and the row offers Check Again. The bundle holds `manifest.json` (`name`
      `vaulthalla-desktop`, `server.type` `binary`, `entry_point` and `mcp_config.command`
      `${__dirname}/server/vaulthalla-mcp`, `tools_generated`, `compatibility.platforms` `darwin`, author Valkyrian
      Labs LLC, AGPL-3.0-or-later, the app icon) and a three-line sh launcher that execs the bridge inside the app
      at its single-quoted path with `--client claude-desktop`. MANIFEST.md describes the server as bundled and says
      nothing about a command outside the bundle, hence the launcher; the bridge itself stays in the app, signed and
      with the keychain group, and the launcher holds nothing secret. Whether it is installed is read, read-only and
      best effort, from Claude's undocumented `Claude Extensions/<id>/` folders (a `manifest.json` named
      `vaulthalla-desktop` whose launcher is the one this app would write); removal happens in Claude (Settings →
      Extensions).
  - **`--client` and the per-node switch.** Every registration starts the bridge with `--client claude-code`,
    `claude-desktop` or `codex` (`AgentClient`); an unknown value or any other argument is refused at startup
    (stderr, exit 64), and a bridge started without one serves every paired node as before, so registrations made by
    hand keep working (the row calls them "added by hand" and offers Repair). Settings → Agents shows each paired node
    with an "available to" switch per AI app, stored as exclusions only in `agent-access.json` beside `nodes.json`
    (`AgentAccess`, `{"version":1,"excluded":{"<client>":["<node id>"]}}`, written atomically by the app), so every
    node, including one paired later, is available until switched off. The bridge re-reads it with the registry on
    every refresh: a switched-off node is left out of `nodes_list` and `tools/list`, never contacted, and a
    `tools/call` naming it (id, server id or name) is refused with a plain message before anything else. If the file
    can't be read, or a newer version wrote it, a bridge with a client fails closed: no node, and `nodes_list` says
    why. The bridge stays read-only. The value names the app, and through it the identity: the app's own pairing with
    a node where it has one (§3, "AI apps' own pairings"), this Mac's only where the person chose it (every
    registration made before), otherwise none: `nodes_list` lists such a node with `available: false` and the reason,
    and a call naming it is refused. Each listed node says which identity is in use (`identity`: `own` or `mac`).
  - **Manual setup** (a disclosure in Settings → Agents): the same commands with `--client`, and the Codex TOML stanza
    with `args` and `tool_timeout_sec = 600`.
  - **This Mac as a node.** Where the person gave an app access to vaults this Mac holds, `nodes_list` lists This Mac
    (id `this-mac`) and its tools (`vaults_accessible_list` and the `fs_*` file tools) join the catalog as a node's do.
    The bridge carries them to the running app over a Unix socket in the App Group container (`VHAgentWire`; each side
    checks the other's code signature by its audit token) and holds no vault key, engine or grant; the app decides
    every request with the grants (design/lite-node.md, "This Mac is a node to AI apps").
  - Desktop's own future agent uses the same library (`VHMCP`) in process.
- **Agent skills.** `vh skill install --agent <claude|codex> [--scope user|project]` runs on the client side and
  needs no daemon.
  - It writes a `vaulthalla` skill: hand-written safety guidance plus references generated from the catalog.
  - Locations: Claude Code `~/.claude/skills/vaulthalla` (project: `.claude/skills/`); Codex
    `~/.agents/skills/vaulthalla` (project: `.agents/skills/`).
  - It registers the MCP server through the agent's own CLI when one is present (`claude mcp add …`,
    `codex mcp add …`), and otherwise prints the command (or the Codex TOML stanza).
  - The guidance covers: read before you write, never bypass confirmations without the human, prefer typed tools,
    and keys are never handled by agents.
- **Spec target.** MCP 2025-11-25, the version `modelcontextprotocol/swift-sdk` 0.12.x implements. The daemon side is
  a small JSON-RPC handler in C++: `initialize`, `tools/list`, `tools/call`, `ping`, plus elicitation. 2026-07-28
  (stateless) follows once the SDKs do.

## 6. 1Password strategy

**Approach: a bundled helper on 1Password's official Go SDK with desktop-app authentication** **[D5]**.
- There is no Swift SDK. Desktop-app auth (Go SDK ≥ 0.4) talks to the running 1Password app over its IPC. The user
  approves with Touch ID, and no service-account token or CLI install is involved. Vault create/list and item
  create/update with tags and sections are all supported.
- The user turns on 1Password → Settings → Developer → "Integrate with other apps" once. Desktop detects when it is
  off and explains.
- `vaulthalla-1password` (Go, signed with our team ID, in `Contents/Helpers`, hardened runtime plus
  `disable-library-validation` to load 1Password's IPC dylib) speaks JSON lines on stdin/stdout. It exposes:
  - `account.check {account}`
  - `vault.ensure {title: "Vaulthalla"}`
  - `items.list {vault_id}`, returning metadata fields only
  - `item.upsert`, returning what 1Password holds after the write (read back)
  - `item.reveal {vault_id, item_id, versions?}`, for restore only
  - `item.attest`, adding the node's attestations to versions an item holds (metadata only, no key)
  - `vaults.list` and `item.create`, for Lockboxes' "Save to 1Password…": a plain Login, API Credential or Secure Note
    in a vault the user picks, with nothing of Vaulthalla's in it; values cross the pipe as base64, like keys
  - As built: `Helpers/vaulthalla-1password/README.md` (protocol, item layout, signing) and `Sources/VHOnePassword`.
- Key bytes cross the pipe only: never argv, environment, disk or logs. The helper is launched for a sync and exits.
- Rejected alternatives:
  - The `op` CLI: an extra install, a second setting, and text parsing.
  - Python/JS SDKs: they need a bundled runtime.
  - Calling 1Password's IPC dylib from Swift: undocumented.
  - Service accounts: they can't reach personal vaults and have low write limits.
- **Items.** One item per (node, vault) **[D6]**, category API Credential, in the dedicated `Vaulthalla` vault
  (created on first sync, or the user picks one).
  - Title `Vaulthalla · <vault> · <node>`.
  - `credential` = the current key (base64).
  - Section "Vaulthalla": vault id, vault name, node name and id, key version, key check, backed-up time.
  - Section "Key versions": one concealed field per version (`v3`, `v2`, …) with its key check and, when the node
    recorded one, its attestation (`vN_attest_key_id`, `vN_attest_sig`: the daemon's `{key_id, signature}`, public
    metadata stored and returned unchanged). A rotation adds the new version and moves `credential` to it; a version
    is never overwritten, and none is removed while the daemon still reports it as needed. Attestations the node
    reports in `vault.keys.status` and the item lacks (backups from before the server recorded attestations) are
    added by the next sync (`item.attest`, no key moves) when the node's key check equals the item's, and after a
    restore for the versions the node just verified. Backing up again is needed only when the node has no
    attestation for a version either (it never unsealed it on a release that records them).
  - Tags `vaulthalla`, `vaulthalla/<node>`.
  - Notes: how to restore.
  - The item is found by its stable identifiers (node id + vault id fields), never by title, so renames are safe.
  - **One item per vault across nodes (desktop#175).** A verified mirror is recorded in its core's item instead of an
    item of its own: the keys once, plus a "Mirror on *node*" section with that node's vault id, key checks over it and
    attestations, each check verified against the stored key. Only the core's own backup adds keys to its item or moves
    its current version; a mirror is recorded there only for versions the item already holds byte for byte, and its
    keys the item lacks go to its own item as before. A run backs cores up before their mirrors. Mirrors are linked
    only on the nodes' own records (vault uid, every version's origin naming the core vault, the mirror relationship
    from both ends, live or paused on each; `VaultLineage`), and an export that isn't what the link was checked for is
    stored as standing alone; anything else keeps its own item and says why. Per-node items are recorded in the core's
    item (`item.reconcile`, by matching key bytes) once it holds all their versions, and never changed or removed. A
    node's status and restore read every item that records its copy, the freshest that agrees with the node first.
    Helper README, "One item per vault".
- **Status per vault:** `backed up` (1Password's version and key check equal the daemon's), `needs backup` (never or
  stale after a rotation), `rotating` (waits for the rotation to complete, and keeps the old key in the item
  meanwhile), `mismatch` (key check differs), `unknown` (node offline). A macOS notification fires when vaults need
  backup. One "Sync all" button covers every node.
- **Restore [D7]:** in milestones.
  1. Verify: re-check the stored key against the daemon's key check.
  2. Export: write the CLI-format export JSON to a file the user chooses (native save panel; no clipboard).
  3. Import: Desktop sends the stored versions, with their attestations, to the daemon's `vault.keys.import` (S6)
     over the paired connection, the same operation as `vh vault keys import`. Recover (the default) restores only
     versions the vault had, proven by the node's own attestation, never a key of the caller's own; a version it
     can't prove comes back `needs_salvage` with nothing written, one the vault never had `refused`. Salvage
     (`mode: "salvage"`, its own confirmation) is a separate, explicit step: the node re-encrypts the files the key
     opens under a new key it creates, reports the files it couldn't open, and never stores the backed-up key.
     A version 1Password holds without a well-formed attestation is sent with the node's own record of it
     (`needed_versions[].attestation`, top-level `attestation`, matched on vault and version; 1Password's is
     preferred and never replaced), so backups made before the node recorded attestations need no redoing: the
     daemon recomputes the key check from the key sent and verifies the signature itself. The restore sheet says
     which versions use which, and the attestations the node verified are then stored in the item.
     The server's design of record is `.claude/context/key-backup.md` in the vaulthalla repository.
- **Hygiene:** keys never enter MCP results or agent context (the export is refused for MCP at the daemon), logs or
  caches. The 1Password item id is the only thing Desktop stores per vault.

## 7. Finder integration (File Provider)

Epic desktop#1 (Stages A to D). The MVP is desktop#4. Spike findings are on desktop#2.

- **Shape.** One `NSFileProviderReplicatedExtension` (`App/Extensions/FileProvider`, `sh.vaulthalla.app.fileprovider`,
  embedded in `Contents/PlugIns`). It serves one domain per vault the operator selects, with
  `supportsSyncingTrash = false` (deletes go to the server's trash and recovery). The extension holds the device
  identity itself, as a read-only consumer (§3), so Finder keeps working with the app quit (desktop#2 E7, E8).
- **Domains** (`Sources/VHReplica` for the identifiers and names, `Sources/VHFinder` for the rest; pure and tested by
  `swift test`).
  - The identifier is `<node id>.<vault id>` (`VaultDomainID`). It survives renames and never contains `/` or `:`.
    Node ids are limited to ASCII letters, digits, `-` and `_`, which every id Desktop makes satisfies.
  - The display name is `<vault> · <node label>` (`VaultDomain`). Finder drops spaces from the folder name:
    `~/Library/CloudStorage/Vaulthalla-<name>`.
  - `DomainPlan.reconcile` turns the existing domains into the wanted ones (add, remove, and rename by remove and
    add). `DomainRegistrar` is the seam: `FileProviderDomains` (`NSFileProviderManager`) in the app, a fake in tests.
    The system ties every domain to the extension embedded in the calling app, so only Vaulthalla's own executable
    can manage them.
- **Trust model** (Cooper, 2026-11-01). The macOS user account is the authenticated space. Local plaintext copies
  (the files File Provider materializes) are fine whenever that account's paired Vaulthalla user may view them, so the
  one gate is the server's RBAC: Finder lists and downloads exactly what that user can see (`fs.dir.list` Lookup
  filtering, vaulthalla/server#255, and the download lane's checks). There is no FileVault requirement, no per-vault
  opt-in and no vault policy for local copies (desktop#8 and vaulthalla/server#261 were closed as not planned). Every
  vault the user can browse can be shown, whatever its backing: a remote vault with the `cache` (smart cache) strategy
  hydrates a remote-only file from its provider when the extension asks for it (`CloudEngine::openMissingReader`).
  Files downloaded for offline use can't be revoked retroactively.
- **The consent gate.** A new domain stays `userEnabled == false`, showing nothing and starting no extension (FP
  -2011), until the operator turns Vaulthalla on under System Settings ▸ General ▸ Login Items & Extensions ▸ File
  Providers. No API does it. The testing-mode bypass needs a paid team (desktop#2 E5, E6). `DomainSnapshot.state`
  reports `needsUserApproval`, and `FileProviderSettings.fileProvidersURL` deep-links to the list
  (`x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.fileprovider-nonui`).
  - **Order matters (desktop#4, macOS 27.0.1).** The switch is per provider, and System Settings lists no domains.
    Domains added after the provider is on start enabled with no further consent. Two domains added before it was on
    were not both enabled by the switch: one came up active, the other stayed `needsUserApproval` (`fileproviderctl
    dump`: `enabled: no`) with nothing in System Settings to approve it. Removing it and adding it again brought it
    up enabled at once. Onboarding (desktop#6, #7) therefore needs an approval state per vault, adds domains only once
    the provider is on where it can, and offers "remove and add again" for a domain stuck in `needsUserApproval`
    while another domain of the provider is enabled.
  - **Link state follows the system (desktop#35, 2026-12-07).** What every Finder surface shows comes from
    `FinderLinkStatus.resolve` over the system's domain list, read again by `FinderLinkSync` when the app becomes
    active, when a Finder surface appears, on `NSFileProviderDomainDidChange` and after each of Desktop's own changes.
    A failed addition no longer hides the domains that were read. `FinderLinkLedger` (app defaults) remembers which
    vault domains Desktop saw and whether each was ever active, so a domain that disappears without Desktop or the
    agent removing it reads "Removed outside Vaulthalla" and one disallowed after it was on reads "Turned off" (both
    offer to add it again), apart from the consent gate's "Waiting for approval" and "Stuck". A vault taken out of
    Finder's sidebar keeps its domain, enabled, so it reads "In Finder": no API reports sidebar membership or adds a
    Favorites item, and the inspector says so. Desktop's "Remove from Finder" asks the domain's pending set first,
    warns when changes wait, and removes with `preserveDirtyUserData`, naming the folder unsynced changes went to.
- **As built (the MVP, desktop#4).** The extension (`App/Extensions/FileProvider`) is a thin adapter: every call goes to
  the domain's `FinderReplica`: for a server's vault its `VaultReplica` (`Sources/VHFinder` on the node-free seam of
  `Sources/VHReplica`; its mapping and store are tested by `swift test`, the whole path by
  `tools/interop/finder-e2e.py` against a real daemon), which maps and caches. The server decides; Swift holds no storage, encryption, RBAC or sealing logic.
  - **Identity.** `NodeLink` is a read-only credential consumer (§3): a consumer `NodeSession` for ws (it reloads the
    credentials after `device_unknown` and reports `.revoked` when the refusal survives), and `VaultLanes` for the
    identity that session presents, made again when it changes. A lane 403 reloads and retries once; a 403 that survives
    is checked with `CredentialReader.check`: a refused key fails closed, an accepted one is the account's access. After
    a revocation, a missing key or an unpaired record every call is `NSFileProviderError.notAuthenticated` until the
    extension starts again.
  - **Items.** The identifier is `e<FsEntry.id>` (stable across rename and move, vaulthalla/server#257); the root, the
    working set and the trash are the system's own. `itemVersion` is `{content_version, metadata_version}` for files
    (the content half is the strong ETag, quotes included, so it doubles as `If-Range` and `If-Match`) and
    `metadata_version` for both halves of folders and symlinks. Capabilities are conservative and never derived from
    RBAC: read, write, rename, reparent and delete for files and folders (symlinks: no write), no trashing
    (`supportsSyncingTrash = false`). The root carries `contentPolicy = downloadLazilyAndEvictOnRemoteUpdate`; every
    other item inherits it, files added through Finder included, unless the person keeps it (or a folder above it)
    downloaded (`downloadEagerlyAndKeepDownloaded`, `PinStore`): `FinderContentPolicy`. As in iCloud Drive, an added
    file stays materialized after its upload and the system marks it evictable once the creation completed.
  - **Replica database** (`ReplicaStore`, SQLite): `<App Group>/FileProvider/<domain>.sqlite`. Entry id, parent, name,
    path, kind, size, dates, versions, and whether the system enumerated the folder. A cache, never a source of truth:
    one it can't open is deleted and made again with a new store id. The app deletes it with its domain.
  - **Enumeration and changes.** A folder's first page lists it (`fs.dir.list`, Lookup-filtered by the server,
    vaulthalla/server#255) and marks it enumerated; later pages come from the database. The working set is every entry
    the database knows. Without a change journal (vaulthalla/server#259), `enumerateChanges` lists every enumerated
    folder again (parents first, each by its current path) and diffs: every new, changed or gone row takes the next
    revision, and the anchor is `vh1:a:<store id>:<revision>` (pages `vh1:p:<offset>`, both under 500 bytes). A folder
    that is gone or no longer listable goes with its subtree: lost visibility arrives as deletions. An anchor from
    another store expires (`syncAnchorExpired`).
  - **Contents.** `fetchContents` streams `/download/content` (resumable) into the domain's temporary directory and
    returns the item at the ETag of those bytes. `fetchPartialContents` answers through `ExtentReader` (VHReplica): a
    POSIX read of a dataless file arrives as one fetch per fault (a few pages), so the answer is an aligned extent
    instead, at least 256 KiB, ×4 per fetch while the read is sequential up to 64 MiB, the next extent read ahead;
    concurrent fetches inside an extent share its download, and each answer is an APFS clone of the extent file
    (Desktop 0.12.0 answered the faults exactly and read a 2 GiB file at ~20 KiB/s). Each extent is `Range` +
    `If-Range: <content_version>`, keyed by that version. With `strictVersioning`, a changed file is
    `versionNoLongerAvailable` (the reader sees ESTALE and asks again); otherwise the new version is fetched whole.
    A Desktop-held vault's engine replica uses the same extents up to 16 MiB, without read-ahead (the engine runs one
    operation at a time).
  - **Writes.** The upload happens inside `createItem`/`modifyItem`: the completion handler is called only after the
    server's commit (nothing is deferred, batched or left to the app or the background agent), so the system never
    treats a file as synced, or its local copy as evictable, before the server has it. The system runs up to
    `NSExtensionFileProviderUploadPipelineDepth` = 4 content uploads per domain at once (Info.plist; Apple documents
    no default). The server makes thumbnails at the commit as for a web upload (all upload lanes call
    `Filesystem::createFile`; `LiveFinderUploadTests`). Create: a file is `PUT /upload/content` with
    `If-None-Match: *` (412 or 409 is a filename collision),
    a folder `fs.dir.create` (an existing folder is the answer under `mayAlreadyExist`); symlinks and `.DS_Store` are
    excluded from sync. Modify: rename or move first (`fs.entry.rename`, or `fs.entry.move` into another folder; the
    server authorizes the destination, vaulthalla/server#256; paths below a moved folder follow), then the contents with
    `If-Match: <base content_version>`.
  - **Large writes** (a node with `http.upload.resumable`). A file over 8 MiB goes as a single-file resumable session
    (§3, "Resumable uploads and tuning") carrying the same precondition: `if_none_match: "*"` to create, `if_match`
    to replace. A precondition failing at create (412) or at commit (`precondition_failed` + `etag`) is the same
    conflict as a 412 from `PUT /upload/content`, so conflict copies work unchanged. Parts are retried within the
    operation and a dropped connection resumes from the session's status, on a new endpoint when the extension's
    session selected another route (§3, "Route changes"); a write that can't complete deletes its session. Smaller files stay one `PUT` (nothing to resume, one request instead of three), and so does everything
    on a node without the capability. The extension doesn't persist sessions across its own relaunch: the system
    retries the write, which starts a new session (an abandoned one expires on the node after 24 h idle).
  - **Conflicts: never an overwrite.** The server's version is checked before the upload, and the upload itself is
    conditional. When the server's file changed since the edit's base (the check, a 412, or a lost answer after which
    the version moved), the local edit is uploaded as `"<name> (conflict from <Mac name> <yyyy-MM-dd HHmm>)<.ext>"`
    beside it (with `If-None-Match: *`, a counter when that name is taken), the server's version stays the item, the
    system downloads it again, and the working set is signalled so the copy appears. With the system's
    `failOnConflict` option the extension answers `localVersionConflictingWithServer` instead. The extension doesn't
    declare `NSExtensionFileProviderSupportsFailingUploadOnConflict` yet, so the conflict copy is the path in use.
  - **Delete.** `fs.entry.delete`, into the server's trash and recovery (`recovery.*`). A file changed on the server
    since the base is `deletionRejected`; a non-empty folder without `.recursive` is `directoryNotEmpty`.
  - **Thumbnails.** `NSFileProviderThumbnailing` (asked by the system for dataless files; it makes its own from
    materialized ones) goes to `ThumbnailFetcher` (VHFinder), which asks like the Files tab's `ThumbnailStore` and
    through the same `VaultLanes` client: `/preview/batch` for readiness (100 files a request), then `/preview` for the
    ready ones, never the original (of a file that is only in a vault's buckets, only at the size the batch reports ready). The requested points ×2 are rounded up to one of the node's kept sizes
    (`PreviewContract.thumbnailSizes`, 128/256/512; another size is rendered per request and never reported ready). A
    render still `queued` (or a 202) is asked again after 0.25, 0.5, 1 and 2 s, since the system keeps what it gets
    until the content version changes; at most 4 image requests run at once; cancelling the returned `Progress` stops
    at once. Every file without a thumbnail (`missing`, `unsupported`, `failed`, a refusal, an unreachable node) is
    answered with nil data and no error, so Finder keeps the icon and shows no alert. No image cache in the extension:
    the system caches thumbnails, the node its renders. A Desktop-held vault has no node that can read it, so its
    engine replica makes its own (desktop#153, step 1; design/desktop-vaults.md, "Thumbnails"): from the plaintext the
    extension has in hand (a file Finder hands over to upload, a whole download), rendered in the background with
    ImageIO, Core Graphics or AVFoundation at the same sizes, sealed with the vault's own content encryption and kept
    in the App Group container beside the vault's state; Finder's request is answered from them with the same rounding
    and cancellation, nil when there is none.
  - **Errors.** `FinderError` maps refusals: `notAuthenticated`, `serverUnreachable`, `noSuchItem`,
    `filenameCollision`, `insufficientQuota`, `cannotSynchronize` (a write the server refused), a Cocoa read-permission
    error for a refused read, `deletionRejected`, `versionNoLongerAvailable`, `syncAnchorExpired`, `excludedFromSync`,
    with the POSIX code underneath. Anything else is transient and retried by the system.
  - **Finder UX** (desktop#6, Release builds since 0.4.0). Settings ▸ Finder (`FinderSettingsView`, `FinderVaults`)
    lists every paired node's vaults from `storage.vault.accessible.list` (or `storage.vault.list` on an older node),
    each with a Show in Finder switch; a vault the account can't browse, or an inactive one, can't be switched on.
    Each row shows the domain's state and opens its folder once active. Turning a vault off asks first, since its
    downloaded copies go with the domain. The consent gate is handled as "Order matters" above requires
    (`ConsentGate` in `Sources/VHFinder`): while no domain is allowed, only the first selection is added and the rest
    wait (kept in the app's defaults, per macOS user) until one is; a domain stuck in `needsUserApproval` beside an
    allowed one gets "Add Again". The tab reads the domains every 3 s while it is open, since the system reports no
    approval change. Debug builds add a developer section (registry location, raw identifiers).
  - **Finder actions and aliases** (desktop#35). Finder's context menu gets **Keep Downloaded** and **Allow Removing
    Download** (`NSExtensionFileProviderActions`, `NSFileProviderCustomAction`); Download Now and Remove Download are
    the system's own. A kept item's entry id goes to `<domain>.pins.json` beside the replica database (`PinStore`,
    apart from the cache so a rebuild keeps it, deleted with the domain), the item reports
    `downloadEagerlyAndKeepDownloaded` (what is below a kept folder inherits it) and `userInfo.keepDownloaded`, which the
    actions' activation rules read, and `ReplicaStore.touch` gives it a revision so the working set's changes carry
    the new policy. **Open in Vaulthalla** (a third action) builds a `vaulthalla://files?node=&vault=&folder=&select=…`
    link from the selected items (`FilesLink` in `Sources/VHFinder`: node and vault from the domain identifier,
    folder and names from the replica's items; nothing secret) and opens it with
    `NSWorkspace.open(_:withApplicationAt:)` on the app that contains the extension, so another copy of Vaulthalla
    never receives it. That needs no entitlement: a sandboxed process may ask Launch Services to open a URL. The app
    treats the link as untrusted and only navigates: it selects the node's Files, and once the vault list answers,
    `FilesLinkResolver` lands on the vault, the nearest existing folder (probed with `fs.dir.list`, at most
    `maxWalk` folders up) and the entries still there, with one line in Files when that isn't exactly the place named
    (an alert only when the node is gone or the link doesn't parse). A Desktop-held vault's items carry
    `userInfo.desktopVault`, which the action's rule excludes (a present key, so items enumerated before the action
    existed still offer it). In Settings ▸ Finder a vault row opens in Finder or in Desktop's file browser, and makes a Finder
    alias to its CloudStorage folder (Make Alias…, or drag the row into Finder). "Open in web console" waits for the
    server to announce its console's address: Desktop knows only the device listener.
  - **Developer commands.** `Vaulthalla.app/Contents/MacOS/Vaulthalla --developer registry|domains|add-domain|
    remove-domain|remove-all-domains|pair|unpair|signal`. `pair <host:port> [name]` pairs as the credential owner with
    the app quit and prints the code to approve; `signal <domain>` asks the extension for the working set's changes (the
    agent's job later, desktop#5). `VH_FILEPROVIDER_SELFCHECK=<domain> <appex>/Contents/MacOS/VaulthallaFileProvider`
    checks readiness in the extension's own sandbox.
  - Several builds of the extension on one Mac compete. pluginkit elects one copy of
    `sh.vaulthalla.app.fileprovider`, and domain calls from a build whose own copy isn't the elected one fail with
    -2001 (underlying -2014). Unregister stale copies (`pluginkit -r <appex>`, `lsregister -u <app>`), or check
    `pluginkit -m -v -D -i sh.vaulthalla.app.fileprovider`.
- **Background agent: packaging** (desktop#2 E11). The per-user agent is **the app's
  own main executable in a headless mode** (`Contents/MacOS/Vaulthalla` with an argument), registered with
  `SMAppService.agent` (a LaunchAgent plist whose `BundleProgram` is the app's executable) or `SMAppService.mainApp`.
  - Not a nested `Contents/Library/LoginItems/*.app`. The File Provider client framework takes the provider from
    the caller's main bundle, and a nested app embeds no extension, so `signalEnumerator` fails (-2001, underlying
    -2014) and fileproviderd logs "provider identifier shouldn't be nil".
  - Not a bare tool in `Contents/MacOS`. `keychain-access-groups` is restricted and needs a provisioning profile,
    which a bare executable can't embed: AMFI kills it (-413). Without that entitlement it can't read the device key.
  - The app's executable under launchd does both: it reads the shared key and signals the working set. The
    `--developer` commands are not the agent: they run one command and exit.
- **Background agent: as built** (desktop#5, 0.4.1). `BackgroundAgent` (`App/Vaulthalla/App/BackgroundAgent.swift`):
  `Vaulthalla --agent`, from `Contents/Library/LaunchAgents/sh.vaulthalla.app.agent.plist` (`BundleProgram`,
  `RunAtLoad`, restarted only after a crash). The app registers it with `SMAppService.agent` while any vault is in
  Finder (at launch and from the Finder tab) and unregisters it when none is; it exits once no domain is left.
  - **A consumer, like the extension.** It never takes the credential lease, rotates or writes the registry: it reads
    the App Group registry and the shared keychain and talks to each node through a `NodeLink`. Taking over ownership
    from the app (§3) is later work; nothing here needs it.
  - **Every 60 s** it asks each node with a domain for `storage.vault.accessible.list` and decides with
    `FreshnessPlan` (`Sources/VHFinder`): a domain whose vault the account may still browse gets
    `signalEnumerator(.workingSet)`, so Finder picks up remote changes with Desktop closed; a node that didn't answer
    definitely (offline, slow, an older node) changes nothing and its domains are still signalled.
  - **Fail closed** on a definite answer only: the node revoked this Mac or its record isn't paired, the node is gone
    from the registry, or the list no longer has the vault. The domain is removed with `.preserveDirtyUserData`
    (edits not yet uploaded are moved out, and the reason says where) and recorded in the App Group's defaults
    (`RemovalLog`), which the Finder tab shows under "Removed from Finder".
  - Domains outlive reboots on their own (the system keeps them); launchd starts the agent at login. The app decides
    registration from (vaults in Finder, `SMAppService` status) in `AgentRegistration.action`: it registers on
    `.notRegistered` **and `.notFound`** (what a never-registered agent reports on a clean install; 0.12.0 skipped it
    and never registered), unregisters on `.enabled`/`.requiresApproval` with no vault, and leaves
    `.requiresApproval` with vaults to the person. The agent records a heartbeat each tick in the App Group's
    defaults (`AgentHeartbeat`), and the Finder tab shows running / not running yet / off in System Settings / not
    registered / failed with the system's error (`AgentRegistration.state`), linking to Login Items.
  - Push (`fs.changed`, vaulthalla/server#260) replaces the polling once that server release exists.
- **Next.** The ownership handoff from the app to the agent (§3); "Open in web console" (desktop#35, needs the
  console's address from the server); the server's change journal and push (vaulthalla/server#259, #260).

## 8. Workstreams and order

| # | Workstream | Repo | Depends on | Parallel with |
|---|---|---|---|---|
| D1 | Foundation: package, contract codegen, transport, identity primitives, app shell + theme, node registry, Bonjour browse | desktop | none (in progress) | S1 |
| S1 | Device listener, TLS, `devices` migration, Device session mode, pairing ops/CLI/ws, web Devices UI | server + web | none (in progress) | D1 |
| D2 | Pairing client + node onboarding UX, reconnect, revocation handling | desktop | S1 protocol frozen | S4 |
| S4 | Contract coverage for Desktop's commands; CLI `effect` metadata | server | none | S1, D2 |
| D3 | Admin features per area (health, vaults, access, shares, conflicts, cost, gateway) | desktop | S4 per area | D4–D6 |
| D4 | Files browser + transfers over the device HTTP lanes | desktop + server | S1 lanes | D3 |
| S2 + D5 | Key status/export/confirm; 1Password helper and backup UI | both | S1 | D3 |
| S6 | `vh vault keys import`: restoring a vault's key from a backup (needed before full recovery support is claimed) | server | S2 | D3–D6 |
| S3 + D6 | MCP catalog, `vh mcp`, `/mcp`, `vh skill install`; Desktop MCP bridge | both | S1 (remote), S4 (effect) | D3 |
| D7 | Release: signed, notarized DMG, Sparkle updates, optional Homebrew cask `vaulthalla-desktop` | desktop + tap | Developer ID | any |

Each workstream is a self-contained brief for a subagent with disjoint files. Server workstreams go through
`/verify` and their parity tests. Desktop workstreams prove themselves with `swift test` and `xcodebuild`, plus the
Xcode MCP (`xcrun mcpbridge`) for previews and UI checks once it is enabled.

## 9. Decisions (approved 2026-10-20)

- **D1. Opt-in remote listener.** The device listener runs by default on loopback only, so a Desktop on the same
  machine pairs without setup. One action in the web console or CLI (`vh device remote enable`) binds it to all
  interfaces; it then stays enabled so trusted devices keep reconnecting. No manual configuration.
- **D2. Self-signed certificates with mutual pinning, no CA.** Generation, renewal and trust persistence are
  automatic on both sides; the matching pairing code verifies the first handshake.
- **D3. Devices inherit the approving user's RBAC.** Any authenticated user can pair their own devices. Permission
  changes, deactivation and deletion propagate to live device sessions automatically (canonical identity objects,
  `revokeSessions`).
- **D4. Key export only through paired connections or the local CLI.** Never through the browser or MCP.
- **D5. A bundled helper on 1Password's official Go SDK**, with desktop-app authorization and Touch ID. No Mac App
  Store build.
- **D6. One 1Password item per vault**, keyed by stable identifiers (node id + vault id), holding every key version
  as versioned fields. A version still needed for restoration is never overwritten or dropped.
- **D7. Real restoration.** Backup verification and export to a file (preferred over the clipboard) are the first
  milestones; full recovery support is not claimed until the daemon has `vh vault keys import` (workstream S6).
- **D8. AGPL-3.0, direct distribution:** a signed, notarized DMG with Sparkle updates and an optional Homebrew cask,
  both served from the public assets-only repository `vaulthalla/desktop-releases`, so the source
  repository may be private. Local development signing until a paid Apple Developer membership exists.
