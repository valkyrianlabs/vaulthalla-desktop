# Vaulthalla Desktop

The native macOS cockpit for [Vaulthalla](https://github.com/vaulthalla/server) deployments: pair your Mac with
each server once, then manage every node, browse vault files, show vaults in Finder, back up vault keys to 1Password,
and give AI agents a safe MCP surface. Swift 6 and SwiftUI, macOS 27+, Apple Silicon.

The web console stays the browser surface for operators and the page share recipients see. Desktop holds no
business logic: every action is an operation the daemon authorizes.

**Documentation:** [vaulthalla.io/docs/desktop](https://vaulthalla.io/docs/desktop), written in [`docs/`](docs/) and
published from it on every release tag by the docs workflow (`.github/workflows/docs.yml`, also runnable by hand).

**Status:** released (0.x), see [releases](https://github.com/vaulthalla/desktop-releases/releases). The
architecture, the pairing protocol and the decisions are in [`design/architecture.md`](design/architecture.md).

## Menu bar

Vaulthalla lives in the menu bar. The icon shows the state of every paired node at a glance (all quiet, warnings, needs
attention, not reporting), and the panel under it has the totals, what needs attention, your nodes with favourites
first, and a way into any part of the app. Closing the window doesn't quit: Vaulthalla keeps watching your nodes and
notifies you when one becomes unreachable or reports an error, once per problem. It opens at login by default, with
no window. Settings ▸ General turns the menu bar item and "Open at login" off; Settings ▸ Notifications has a switch
per kind of notification and per node. Design and rules: [`design/mac-experience.md`](design/mac-experience.md).

## Finder

A vault's inspector in Vaults adds it to Finder or removes it, and the Vaults table marks which vaults are in Finder;
Settings ▸ Finder lists every vault of every paired node with a switch each. A vault you add
appears in Finder under Locations, like iCloud Drive: files download when you open them, and macOS removes downloaded
copies when it needs the space. Finder shows exactly what your Vaulthalla account may see, whatever the vault's
backing (local, or S3 with smart cache). The first time, macOS asks you to allow Vaulthalla under System Settings ▸
General ▸ Login Items & Extensions ▸ File Providers; the Finder tab links there. In Finder, **Keep Downloaded** keeps
a file or folder on this Mac and **Open in Vaulthalla** shows it in Desktop's Files; Settings ▸ Finder also opens a vault in Desktop and makes Finder aliases to it (drag the
vault's row into Finder).

## Layout

| Path | What |
|---|---|
| `Package.swift`, `Sources/`, `Tests/` | VaulthallaKit: `VHCore` (models, secret handling), `VHContract` (generated daemon contract), `VHTransport` (ws client, mTLS), `VHIdentity` (device keys and certificates), `VHOnePassword` (1Password helper client, backup status, plain items), `VHRecovery` (KEV1 envelopes, the recovery seed, uids and the recovery kit, against the shared golden vectors), `VHKeykit` (vl-keykit's account key formats through its C API: statements, chains, KAK1, holder proofs, labels, policies, comparison codes, sealed storage credentials; tested against the library's vectors), `VHCloud` (optional Vaulthalla Cloud link: VHC1-signed requests, linking, delivering a cloud restore from a recovery kit, a Desktop-held vault's short-lived bucket key), `VHMCP` (the MCP bridge), `VHAgents` (adding the bridge to Claude Code, Codex and Claude), `VHReplica` (the File Provider replica seam both kinds of vault use, with no node code: items, versions, errors, anchors, the per-domain database, domain identity), `VHFinder` (File Provider for vaults on a server: the node-backed replica, conflicts, domains), `VHPreview` (the preview contract's thumbnail sizes and the info sidebar's facts, for both kinds of vault), `VHVault` (Desktop-held vaults through vl-vaultfmt's engine: SigV4 and the S3 store, the lifecycle, the engine-backed Finder replica; off by default, [`design/desktop-vaults.md`](design/desktop-vaults.md)), `VHVaultAccess` (what AI apps may do in this Mac's vaults: basic and custom roles, grants with path overrides, kept in the app-only keychain group, every decision vl-rbac's), `VHAgentWire` (the local wire between the MCP bridge and the app: the socket, frames, each side's signature check), `VHVaultAgents` (this Mac's vaults as a node's tools for AI apps, decided by the grants through vl-rbac's tree rules; the file tools' flow through vl-mcp) |
| `Sources/vaulthalla-mcp/` | the stdio MCP bridge the app embeds at `Contents/Helpers/vaulthalla-mcp` (see "AI agents" below) |
| `Helpers/vaulthalla-1password/` | the Go helper that backs vault keys up to 1Password and saves opened lockboxes as plain items (desktop-app authorization); `./build.sh`, see its README |
| `App/` | the Xcode project: SwiftUI app, design system, features. Source folders are synchronized: add files on disk, no project edits |
| `App/Extensions/FileProvider/` | the File Provider extension (`sh.vaulthalla.app.fileprovider`, embedded in `Contents/PlugIns`): Finder integration: browse, read (whole and ranges), create, edit with conflict copies, rename, move, delete, thumbnails ([`design/architecture.md`](design/architecture.md) §7) |
| `contract/` | `wsContract.json` vendored from the server (`SOURCE.json` records the version) and `compat-baseline.json`, the oldest supported server's contract (1.17.0); `tools/gen-contract.py` turns them into Swift ([`design/architecture.md`](design/architecture.md) §3, "Protocol negotiation") |
| `tools/interop/` | `vh-instance.sh`: a private daemon test instance for the opt-in live suite `Tests/VHNodesLiveTests` ([`design/interop-testing.md`](design/interop-testing.md)) |
| `tools/keychain-proof/` | `run.sh <TEAM_ID>`: a team-signed proof that device identities work in the data protection keychain (Secure Enclave create, find, rotate, delete), which unsigned `swift test` and CI can't reach |
| `docs/` | the public documentation set (Payload Markdown, `docs/stack.toml`), validated in CI and synced to vaulthalla.io/docs/desktop by `pmdocs` on each release; everything in it is published |
| `ci/` | `run-ci` and `Containerfile`: the container the CI and release jobs that need no Mac run in, on the Valkyrian Labs runners (`run-ci` is the script every Valkyrian Labs repository shares, kept identical to vaulthalla-server's) |
| `design/` | engineering documents: architecture, pairing protocol, Mac experience, interop testing, cloud and Desktop-held vault designs |

## Build

Needs Xcode 27 and Go (`brew install go`): the app embeds the Go 1Password helper and builds it from source. The
account recovery key's formats come from vl-keykit's C API as `VLKeykit.xcframework`, built from the source pinned in
`tools/keykit/vlkeykit.pin` into `build/vlkeykit/` (never committed) before the package resolves; it needs
`brew install meson ninja pkg-config gnupg nlohmann-json`. The build downloads the OpenSSL 3.5 release pinned in
`tools/keykit/openssl.pin`, checks its SHA-256 and OpenPGP signature, and links libcrypto statically. The library uses an
isolated configuration directory, disables automatic configuration loading and cannot load external provider modules.
CI checks reproducibility of the archive and checks the built app for dynamic OpenSSL links. The vl-keykit source
tarball is committed under `tools/keykit/vendor/`, so no access to the private `vaulthalla/keykit` repository is needed. The vault format
and the engine for Desktop-held vaults come the same way from vl-vaultfmt as `VLVaultfmt.xcframework`
(`tools/vaultfmt/`, built into `build/vlvaultfmt/` against VLKeykit's vl-keykit source; its tarball is under
`tools/vaultfmt/vendor/`). The vault permission rules that decide what AI apps may do in this Mac's vaults come from
vl-rbac as `VLRbac.xcframework` (`tools/rbac/`, built into `build/vlrbac/` by the library's own Apple build from its
committed sources; its tarball is under `tools/rbac/vendor/`). The file tools AI apps get on this Mac's vaults (their
definitions, argument checks, the flow from a call to its result and the result shapes, shared with vaulthalla-server)
come from vl-mcp as `VLMcp.xcframework` (`tools/mcp/`, built into `build/vlmcp/` the same way, with the library's
conformance table the tests run; its tarball is under `tools/mcp/vendor/`).

```sh
tools/keykit/build-vlkeykit.sh                              # once, and after the pin changes
tools/vaultfmt/build-vlvaultfmt.sh                          # VLVaultfmt.xcframework (after VLKeykit); same tools
tools/rbac/build-vlrbac.sh                                  # VLRbac.xcframework; meson, ninja, pkg-config
tools/mcp/build-vlmcp.sh                                    # VLMcp.xcframework; the same tools
tools/flow/build-shaders.sh                                 # optional: VHFlow's shaders ahead of time; needs the Metal toolchain
swift test                                                  # VaulthallaKit
VH_LIVE_NODE=<host>:36982 swift test --filter Live         # against a live daemon (design/interop-testing.md)
open App/Vaulthalla.xcodeproj                               # or:
xcodebuild -project App/Vaulthalla.xcodeproj -scheme Vaulthalla -derivedDataPath build/DerivedData.noindex build
```

Build products go under `build/*.noindex`, which Spotlight skips. Otherwise every dev build shows up next to the
installed app. Dev builds share the shipped bundle ids (`sh.vaulthalla.app`, `.fileprovider`, `.mcp`), so launching
one can make macOS elect its File Provider extension over the installed one. Run `lsregister -u <app>` afterwards
(`/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister`). Test a
release by installing it into `/Applications`, not from the build folder.

Signed builds use the Valkyrian Labs LLC team: copy `App/Config/Signing.local.xcconfig.example` to
`App/Config/Signing.local.xcconfig` (gitignored), or pass `DEVELOPMENT_TEAM=ZG2G6V7GLC -allowProvisioningUpdates` to
`xcodebuild`. Never sign with a personal team, which would claim the bundle ids for good. A team
switches on the App Group (`<TEAM>.sh.vaulthalla.app`) and the shared keychain group, so the app and the File
Provider extension share the node registry and device keys; the registry moves into the group container on first
launch, keeping the old file as a backup. Without a team the app is signed to run locally and keeps its registry in
Application Support ([`design/architecture.md`](design/architecture.md) §3, "Signing and the shared container").

### What the tests cover

The server owns the protocol: `core/usage/protocol` defines every command, the server's contract tests keep it from
drifting, and `contract/` vendors it here with its `ws_hash`. Desktop's tests stay on what Desktop owns:

- **The contract:** `VHContractTests` round-trips the server's generated samples for every command and model.
- **Wire mechanics** against fixtures that know no commands: ws framing, answer correlation, timeouts, reconnects,
  error envelopes, SPKI pinning decisions, HTTP ranges and status mapping (the real TLS 1.3 handshake runs only in
  the integration tests below).
- **Client logic** with no network or fed scripted answers in memory: endpoint selection, the transfer tuner, upload
  part arithmetic, the query cache, the credential lease, Finder mapping, the MCP bridge.

No test re-implements a server transaction (pairing, rotation, revocation, upload sessions, conditional writes, vault
key export) in Swift. Those run against a real daemon in the opt-in live suite before a release
([`design/interop-testing.md`](design/interop-testing.md)). A bug found in real use gets a regression test at the lowest of
these levels that reproduces it.

### Writing tests: milliseconds, never a hang

The default `swift test` runs in a few seconds: every test under 100 ms, every bundle under one second.

1. Give each test a `/// Worth:` line: the product defect it catches that nothing cheaper does. No worth, no test.
2. Time comes from an injected clock; never `Task.sleep`, `Thread.sleep`, wall-clock deadlines or `.timeLimit` as the mechanism under test.
3. I/O goes through the module's protocol seams with in-memory fakes: no spawned processes, sockets, listeners, TLS,
   Keychain, File Provider or blocking locks. Missing seam: add the smallest one and keep the production default.
4. Nothing can hang: every wait ends on a signal from the fake or the clock, with a short failsafe that fails the test.
5. A real boundary (the TLS stack, the Keychain, the Go helper, `flock` across processes, `ditto`) gets at most one
   small test, gated with `.enabled(if: Integration.enabled)` and bounded so it can fail but never hang.

```sh
VH_INTEGRATION_TESTS=1 swift test --disable-xctest   # adds the real-boundary tests (touches this Mac's file keychain; needs Go)
```

The data protection keychain (Secure Enclave device keys) needs a team-signed process, so `swift test` covers it
only through the pure query tests (`KeychainQueriesTests`). After changing `Sources/VHIdentity`'s Keychain code, run
the signed proof with the LLC team (it cleans up every item it writes). Never use a personal team here: it would
register the proof's bundle id under `sh.vaulthalla.app` on that team for good.

```sh
tools/keychain-proof/run.sh ZG2G6V7GLC
```

UI regression sweep (renders every section at three window sizes from a DEBUG build; catches AppKit layout loops):

```sh
tools/ui/sweep.sh build/DerivedData.noindex/Build/Products/Debug/Vaulthalla.app
```

Refresh the contract after a server change:

```sh
python3 tools/gen-contract.py --from ../vaulthalla      # copies the server's generated contract, regenerates Swift
python3 tools/gen-contract.py --baseline-from ../vaulthalla --baseline-ref v1.17.0   # moves the compatibility baseline
python3 tools/gen-contract.py --check && python3 tools/test_gen_contract.py          # what CI runs
```

Response members newer than the baseline are generated optional, so Desktop decodes every server from the baseline
on. Raising the baseline (dropping support for older servers) also raises `WsProtocol.oldestServer`.

## Release

`.github/workflows/release.yml` builds the Developer ID release with `tools/release/build.sh`: a Release archive
signed by `tools/release/DeveloperID.xcconfig` (each target picks its Developer ID profile by bundle id), the app
notarized and stapled, then a signed DMG notarized and stapled too, and the Sparkle `appcast.xml` offering it
(the DMG's signature and the feed itself signed with the EdDSA key in `SPARKLE_ED_PRIVATE_KEY`). The app sets
`SURequireSignedFeed` and `SUVerifyUpdateBeforeExtraction` in `App/Info.plist`: Sparkle reads them from the installed copy,
so from the release that carries them on, every feed must be signed with that key and every download must pass its
EdDSA check (or, failing that, the Developer ID check of the DMG) before it is extracted. Releases before it update as
they did. Pushing a tag `v<VERSION>` publishes the DMG, its `.sha256`
and the appcast as the latest release of the public, assets-only repository
[`vaulthalla/desktop-releases`](https://github.com/vaulthalla/desktop-releases) (with
`RELEASE_FINALIZE_TOKEN`), then as this repository's latest release too, which copies up to 0.5.0 still read for
updates. The app's update feed is that repository's `releases/latest/download/appcast.xml`, so a release is never
marked prerelease. It then commits the rendered cask to `vaulthalla/homebrew-tap`
(`brew install --cask vaulthalla/tap/vaulthalla-desktop`; template `tools/release/homebrew/vaulthalla-desktop.rb.in`,
checked with `brew style` and `brew audit` in every run). That cask is the app alone. The `vaulthalla/tap/vaulthalla`
meta cask (published by vaulthalla-server) depends on it and on `vaulthalla-server`, so each upgrades to its own latest
release. A pull request that touches the release tooling rehearses everything except publishing. The build number is
the commit count. Debug builds never check for updates.

Locally, with the Developer ID identity in the keychain and both profiles installed for Xcode:

```sh
tools/release/build.sh                                      # signed DMG in build/release
VH_NOTARY_PROFILE=<notarytool profile> tools/release/build.sh   # also notarized and stapled
VH_SPARKLE_KEY_FILE=<key file> tools/release/build.sh            # also appcast.xml (generate_keys -x exports the key)
```

### Verify a download

Releases after v0.10.0 carry `SHA256SUMS` and `SHA256SUMS.minisig`, a [minisign](https://jedisct1.github.io/minisign/)
signature made with the Valkyrian Labs release-signing key (`release.toml`, `[signing]`):

```
Key ID:      8AFA8F425EA5D71E
Public key:  RWQe16VeQo/6ihg/DfxyUSrYnU+TU+s6ROD2ziso4gslzXkKksMWT9J+
```

The key is also published at <https://keys.valkyrianlabs.com/minisign/8AFA8F425EA5D71E.pub>. Take it from there or from this page,
not from the release you are checking. In a directory with the downloads:

```sh
minisign -Vm SHA256SUMS -P 'RWQe16VeQo/6ihg/DfxyUSrYnU+TU+s6ROD2ziso4gslzXkKksMWT9J+'
shasum -a 256 -c SHA256SUMS --ignore-missing
```

`minisign` must print `Signature and comment signature verified` and a trusted comment that names
`project:vaulthalla-desktop` and the release tag. `shasum` must report `OK` for every file you downloaded. The release
workflow's `sign` job makes the signature in the GitHub environment `release`, and the release is not published unless
it verifies. The DMG is also signed with the Developer ID and notarized, and updates are checked by Sparkle as before.

## Connecting to nodes

Desktop reaches each node over the best address that proves the node's pinned server key: this Mac, the local
network, a VPN, then the internet (the node advertises its addresses; Bonjour is the last resort). When a route
drops, Desktop selects again and carries transfers over to the new one. The web console's "Pair a device" dialog
offers a `vaulthalla://pair?…` link: opening it fills in Add Node with an address that answers with the server's
key, and pairing then refuses any other server. You still approve with the six-digit code. When the node runs on
this Mac, the pairing sheet can do the approving for you through `vh`, once you agree.

**This Mac's own server needs no pairing at all.** When Vaulthalla's server is installed on this Mac (the
`vaulthalla/tap/vaulthalla` cask installs both and opens Desktop once), Desktop sets it up on its own at launch, or
as soon as the server appears while it runs: your macOS account is the proof, so there's no code to compare, and the
node acts as the Vaulthalla user that account is bound to (the person who installed the server is `admin`). Remove
the node and Desktop leaves it removed; with Keep me signed in off it isn't added either.

Pairing once is enough: Desktop stays signed in across quits, restarts and reboots, separately for each macOS account.
Turn off **Keep me signed in on this Mac** (Settings ▸ General) on a Mac that isn't yours: quitting or logging out
then signs this Mac out of every node, revokes it there, deletes its keys and removes its vaults from Finder. **Sign
Out** does the same at any time. Settings ▸ Security can ask for an identity check (Touch ID, an Apple Watch or
the Mac's password) when Vaulthalla opens, locking it again on quit, when its last window closes or after an idle
period, can pause AI apps while it is locked, and can ask before Recovery Keys, Credentials and Access show. All off
by default.

**Linked servers.** Two servers running Vaulthalla 1.27 or newer can be linked: a handshake between exactly those two,
in which each records the other's key and a super admin on each side approves. Accounts are shared as identities only;
no vault is mirrored until one server offers it and the other accepts; on mirrored vaults the linked server gets only
the role chosen for it (none by default); a third server gains nothing. All Nodes always offers **Link Servers…** (an older node
shows that it needs Vaulthalla 1.27 or newer), and suggests a link quietly when two nodes aren't linked. Where this Mac
is a super admin on both, the confirm step first shows both servers, their keys and what each will hold, with the
other's default role per direction ("No role" unless chosen); Desktop then links them over its own connections,
comparing the code against the keys it already trusts. Where it is a super admin on one only, **Request a Link** has that
server ask the other, and its admin approves the code there; **Accept a Link Request** is the other side. One of the
two must be able to reach the other. All Nodes then
lists each node's linked servers and their health, with Rename and Unlink. Agents can't link servers. Design:
[`design/architecture.md`](design/architecture.md) §3, "Linked servers".

On a node that supports them (server 1.20), uploads go in resumable parts: Retry, a dropped route or quitting the app
picks an upload up where the node left it, and the part size and parts in flight adapt to the link. External-drive
uploads read directly from the source. If a drive is disconnected, reconnect the original volume to resume. The node's
Overview has a Connection panel: the route in use, its round trip, live throughput and tuning, an Automatic tuning
switch (off: fixed 67.1 MB parts, two at a time) and, when a better route wasn't used, why. Test Connection checks
every address again and, where the node serves the calibration lanes, measures throughput both ways. Design:
[`design/architecture.md`](design/architecture.md) §3, "Endpoints and route selection", "Resumable uploads and tuning"
and "Connection panel".

## AI agents (MCP)

Vaulthalla Desktop bundles `vaulthalla-mcp`, a stdio MCP server that gives an AI app the tools of every node this
Mac is paired with, through the same pairing the app uses. Each tool takes a `node` argument (the node's id or name;
the `nodes_list` tool lists them). On each node the app acts as the Vaulthalla account the Mac was paired by;
destructive commands still wait for your approval, and vault keys are never reachable over MCP.

Settings → Agents adds it in one click to **Claude Code** (the CLI and the Code tab in Claude, through `claude mcp`),
**Codex** (the CLI, Codex in ChatGPT and the IDE extension, through `codex mcp`, with a 600-second tool timeout) and
**Claude** (the desktop app's chat: Vaulthalla opens an MCP Bundle with Claude, and you click Install in Claude's
window). It shows whether each is added, repairs a registration left behind when the app moved, and removes it
(Claude's in Claude → Settings → Extensions). Move Vaulthalla to Applications first. Under "Nodes", any paired
node can be turned off for any of the three apps; nodes are available until you do, including ones paired later.
Each app can also get its own pairing with each node ("Give it its own pairing on each node", on by default): it is
then its own device on the node, named after the app and this Mac, and can be revoked alone. It still acts as the
account this Mac was paired by. On nodes running Vaulthalla 1.23 or later its own pairing can also be limited: Read
only (the default for a new app), Read and change, or Everything, chosen per app and changeable per node (narrowing at
once, widening with one approval); destructive commands still ask for your approval within it. Older nodes can't limit
it, and Settings → Agents says so. This Mac's own pairing is never limited.
It needs this Mac's approval key on the node (one Touch ID
per node); registrations made before stay on this Mac's pairing until you give them their own.

"Manual setup" there has the commands to run yourself:

```sh
claude mcp add --scope user vaulthalla-desktop -- "/Applications/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp" --client claude-code
codex mcp add vaulthalla-desktop -- "/Applications/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp" --client codex
```

or, for Codex by hand, in `~/.codex/config.toml`:

```toml
[mcp_servers.vaulthalla-desktop]
command = "/Applications/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp"
args = ["--client", "codex"]
tool_timeout_sec = 600
```

Vaulthalla can register the bridge using the CLI bundled with ChatGPT. If ChatGPT was open when you added or removed
the bridge, select Restart in ChatGPT Settings → MCP servers to apply the change.

Without `--client` the bridge serves every paired node and the switches don't apply.
A call may take up to 10 minutes (`VAULTHALLA_MCP_TIMEOUT` in seconds, `0` for no limit). A development build keeps
its device keys in the login keychain, so macOS may ask whether `vaulthalla-mcp` may use them. Design:
[`design/architecture.md`](design/architecture.md) §5.

## Cryptographic sovereignty

Vaulthalla's [Declaration of Sovereign Intent](https://github.com/vaulthalla/server/blob/main/SOVEREIGNTY.md)
(in the vaulthalla-server repository) is binding here too, for contributors and coding agents alike. The objective is
cryptographic sovereignty, not compliance with an institutional profile: independently developed, publicly analysed,
published constructions; as few dependencies on government-selected parameters and agency-designed primitives as
practical; sound mathematics kept whoever standardized it; nothing inferred without evidence; forced dependencies
recorded as exceptions; no silent downgrade. Read it before any work that touches cryptography, key custody or trust
boundaries, and never change an existing algorithm or default on your own initiative.

## Agent tooling

Xcode 27's MCP server gives coding agents builds, tests, previews and diagnostics. Turn on Xcode → Settings →
Intelligence → "Allow external agents to use Xcode tools", then `claude mcp add --transport stdio xcode -- xcrun
mcpbridge`. Keep the project open in Xcode while an agent works.
