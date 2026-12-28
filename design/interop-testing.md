# Interop testing against a live daemon

`Tests/VHNodesLiveTests` drives Desktop's real client code (`PairingClient`, `NodeSession`, `WsClient`,
`DeviceHTTPClient`) against a real `vaulthalla-server` built from the server repository, over the network. It is
opt-in: without `VH_LIVE_NODE` every test in it is skipped, so `swift test` and CI never need a daemon.

## What it covers

| Test | Steps |
|---|---|
| `aDecoyCodeDeniesThePairing` | open a window (`vh device pair`), pair, approve with one of the two decoys from `vh device pending`: the client ends `denied`, the key never becomes a device, and the HTTP lanes refuse it (`DeviceHTTPError.forbidden`) |
| `pairsTalksRotatesAndIsRevoked` | 1. pair and approve with the code the client computed (it must be one of the daemon's three); the pin is the daemon's listener key. 2. `NodeSession` online with that pin; `device.server.identity`; `meta.contract.get` (`ws_hash` equals the daemon build's); `storage.vault.list` equals `vh vault list` as the same user; `fs.list` of the seeded vault. 3. `DeviceHTTPClient`: whole file and a `Range` request (206, exact bytes). 4. `/mcp`: `initialize`, `notifications/initialized` (202), `tools/list` (no key export, pairing or remote tools), `vh_run` refuses `vault keys export`, `device approve`, `device remote enable`; `vh_read` lists the vault as the device's user; `vault delete` without `confirm` returns `needs_confirmation: destructive`. 5. `rotateDeviceKey()`: the session reconnects with the new key, `vh device list` shows the new device id with no previous key, and the lanes accept the new key; a credential consumer session on the same Keychain (no lease) comes online with the rotated key and can't rotate, and `CredentialReader.check` reports the key accepted. 6. `vh device revoke`: the session reports `revoked`, keeps no connection, the lanes refuse the key, and the listener has no open connections; the consumer reports `revoked` too (refused, reloaded, refused again) without writing anything, and `check` reports the key refused |

`LiveSignInTests` covers staying signed in (desktop#7):

| Test | Steps |
|---|---|
| `pairsThroughVHStaysSignedInAndSignsOut` | 1. `LocalPairing` with the instance's `vh` as its runner: open the window, pair, approve once `vh device pending` lists this key with this Mac's code, close the window (`pending` shows none). 2. A relaunch: the keychain opened again and a new `NodeSession` from the record come online without pairing. 3. `SignOut.run`: the node revokes the device over its own session, the key is gone from the keychain, `vh device list` shows it revoked, and a session from the old record never comes online and asks for pairing |

`LiveLocalAutopairTests` covers setting up this Mac's own server with no code (`LocalNodeAutopair`, with the instance's
`vh` as this Mac's and its address in place of loopback; needs a server with `vh device pair --json`):

| Test | Steps |
|---|---|
| `setsUpTheServerWithoutACodeAndOnlyOnce` | 1. One `run` on an empty registry: paired, the record at the port `vh device pair --json` named, pinned to the listener's key, with the server's install id; the window is closed and `vh device list` has the device. 2. A second `run` finds the node by its install id: `alreadyKnown`, nothing added, the window closed again. 3. A `NodeSession` from the record comes online without pairing; the device is revoked at the end |

`LiveAgentPairingTests` covers AI apps' own pairings (design/architecture.md §3; needs a server with approval keys,
1.22 or later):

| Test | Steps |
|---|---|
| `anAIAppGetsItsOwnDeviceWorksAloneAndIsRevokedAlone` | 1. This Mac pairs with a (software) approval key in its request, approved with `vh device approve`; its Device session comes online. 2. `AgentPairing` for Claude Code: window, the real `PairingClient` for the new key pinned to the listener's key, the code matched on this Mac, the `device.trust` step-up answered with the approval key: `vh device list` has "Claude Code on Interop Mac" as a live device of the same user, nothing pending. 3. The bridge's reader for `--client claude-code` presents the app's key, the node accepts it, the HTTP lanes serve the seeded file to it. 4. `device.revoke` on this Mac's session: the app's key is refused, this Mac's still accepted |
| `anAIAppsOwnPairingIsHeldToItsScope` | (a server with `device.scope`, 1.23) Codex pairs asking read: approved read, `device.list` reports read, this Mac's own pairing isn't scoped; its own ws session gets `device_scope` for a write, its `/mcp` answers a `vh_run` write with the "read-only" error result while `vh_read` runs; widening to write without the approval key is refused, with it allowed; narrowing back needs nothing |
| `withoutAnApprovalKeyNothingIsLeftBehind` | this Mac paired without an approval key: the attempt stops with "no approval key", the new key is deleted, no request pending, the window closed, no new device |

`LiveHealthPushTests` covers health findings by push (the server's design/health/findings.md §6; a server with
`health.subscribe`, 1.28 or later):

| Test | Steps |
|---|---|
| `followsHealthByPushAndActsOnAFinding` | 1. This Mac pairs as the super admin (`vh-admin device pair`); `health.findings.list` with the catalog answers `can_manage`. 2. `NodePulse` subscribes once on connect, and a background check while subscribed asks nothing. 3. `vh-admin health ack <class>` (another session): a `health.changed` arrives and the pulse refetches on its own; the true counts stay, the unattended ones drop. 4. Desktop turns it back on, acknowledges and turns it back on again (`HealthFindings` actions): each is pushed, and the counts come back. The class is `VH_LIVE_HEALTH_CLASS`, else the first active finding; with none active only 1 and 2 run |

`LiveServerLinkTests` covers linking two servers through Desktop (design/architecture.md §3, "Linked servers"). It needs
two instances of a server with `peer.*` (1.27.0 or later; below), and runs only with `VH_LIVE_LINK_A` and
`VH_LIVE_LINK_B` set:

| Test | Steps |
|---|---|
| `linksTwoServersBothWaysAndUnlinksThem` | 1. This Mac pairs with each instance as its super admin (`vh-admin device pair`, the code compared through `vh` as `LocalPairing` does) and brings up a `NodeSession` on each. 2. `LinkedServers.availability` reports both on, with no links. 3. `ServerLinking` links them with A dialling B: `vh peer list` on both shows one live row for the other's key, connected, `compared_by: desktop`, with the other's node id; Desktop's own `peer.list` view agrees; linking again is "already linked". 4. Rename on A (A's `vh peer list` shows the new name), then `LinkedServers.unlink` on A: both sides revoked (B was told). 5. The same with A advertising a public class, so B dials A; unlink from B. 6. Neither instance has a window or a request left; both devices are revoked |
| `sharesThroughTheOtherServer` | the two linked with the Proxy Mirror ticked on both sides, as for a Mac that is super admin on both; B's address in the share form and its quota asked through A; a link just to download and one to look at, both with B's address; a visitor at B gets A's file; B's admin ends one of them, which A's list says and the form then offers no address of B for; moved home it is a new link that opens there; switched off, B's address is gone from the form |

`LiveBucketAttachTests` covers a local vault's first bucket (`vault.remote.attach`, server 1.42.0 or later; what the
app's Vault Settings › Storage does). It runs only with `VH_LIVE_S3` set, needs an S3 stand-in the daemon can reach
(below), and pairs this Mac as the instance's super admin:

| Test | Steps |
|---|---|
| `aLocalVaultMovesToAnArchiveBucket` | A vault with files and no key backup is refused with `recovery_material_missing`, and `BucketRefusal.knownBeforeAttaching` said so before. With the key exported and confirmed, a bucket that doesn't exist and one that holds an object are refused, each with its own words and no approval used. Then one approval starts it to Deep Archive; without a price it stops as `failed` with the reason `BucketOperation.unpriced` reads; accepting that resumes it to `done`. The vault is S3 in that bucket, and every file is still on the server's disk |
| `aStoppedMoveCanBeEnded` | A stopped attach is ended with `vault.remote.abort`: one approval, the vault stays local, and the bucket is empty |

`LiveEmailTests` covers a node's email settings. It runs only with `VH_LIVE_MAIL` set (below), pairs this Mac as the
instance's super admin and points the instance's SES and Resend endpoints at the stand-in:

| Test | Steps |
|---|---|
| `emailIsSetUpAndTestedFromTheMac` | On a server without the `email.settings.device` capability (1.42.0): saving ends in `EmailCommands.Outcome.needsConsole` and nothing changed. On one with it: Resend set up with a key it refuses, a good one and an unverified domain; SES with an unverified sender, a sandbox refusal and a sent test, each refusal read by `EmailTestProblem`; `aws.setup` for email answers the stack link; Roles Anywhere saved, which removes the SES key; recipients, history, and email off again. No real AWS sign-in is made |

`LiveTransferTests` covers direct transport (the server's docs/reference/transfer-protocol.md); each test pairs its own
key and revokes it at the end:

| Test | Steps |
|---|---|
| `endpointsAreAdvertisedAndSelectionVerifiesThem` | 1. `device.endpoints` on a Device session: the box's address (kind `lan`, source `interface`, the instance's port), `127.0.0.1` and `::1` (`loopback`), no link-local address or scope id, `node_id` the server's; the owner session reports `endpointsChanged`; the route is the configured address, `lan`, verified with the current pin. 2. The configured endpoint is a throwaway `openssl s_server` with a fresh P-256 key on the box (`VH_LIVE_DECOY_PORT`), the candidates the node's advertised list plus an unresolvable name: the session comes online on the advertised LAN address, the decoy is `identityMismatch`, `configuredEndpointMismatched` is false, and nothing asks for pairing again or touches the record. 3. `testRoute()` keeps that route |
| `largeResumableUploadOverTheDeviceLane` | 300 MB (over Cloudflare's 100 MB) in fixed 64 MiB parts, two at a time; the session's status polled meanwhile (ranges sorted, disjoint, on part boundaries, summing to `received_bytes`, never shrinking), `complete`/`committed` afterwards, no persisted record left, and `vh fs get` reads the same SHA-256 |
| `aDroppedRouteResumesWithOnlyTheGaps` | 300 MB in 16 MiB parts through a counting TCP relay on the Mac (TLS end to end); at 40 % on the node every connection is cut and new ones refused for 3 s; the node's status says what it kept; what the relay carried after that is at most the gap plus the parts that were in flight (resent with their digest) plus framing; the file is exact |
| `aDaemonRestartResumesWithOnlyTheGaps`, `aDaemonCrashResumesWithOnlyTheGaps` | the same with `vh-instance.sh restart` (SIGTERM) and `restart --kill` (SIGKILL) mid-file: the listener key survives, the session resumes on the restarted node with the gaps only |
| `resubmittedPartsAreIdempotentAndConflictsAreRefused` | over the wire: a part sent twice is 200 both times with the same `sha256`; other bytes for the stored range are 409 `part_conflict` and change nothing; a partial overlap is 409 `part_overlap`; a short part that isn't the last is 400. Then `ResumableUploader` takes over a record that never saw the first answer and commits the exact file; a part after the commit is 409 `file_state` |
| `conditionalSingleFileSessions` | `putContent` over the resumable threshold (the File Provider's writes): create (`if_none_match`), create again → conflict with the current version, replace with that version (`if_match`) → a new version, replace with the stale one → conflict; the bytes and the download's validator are the replace's; the relay shows the file went once, in parts |
| `calibrationLanesAndTestConnection` | `/transfer/probe` (node id, capabilities, `no-store`), `/sink` (bytes, `Server-Timing`), `/source` (exact length; over 256 MiB is 400); `testConnection()` (RTT under 200 ms, both rates between 1 MB/s and 10 GbE, within the 16 MiB budget, a suggestion inside the limits, the monitor seeded as `calibrated`); `ConnectionTests.calibrating` on a live session (route `lan`, rates, the "Uploads would start with …" note) |

`LiveTransferBenchmarks` (also needs `VH_LIVE_BENCH=1`) times 1 GiB uploads (legacy whole-file `/upload/session`,
resumable with fixed 64 MiB × 2 parts, resumable with automatic tuning cold and warm) and a download, interleaved,
`VH_LIVE_BENCH_REPS` times, plus the calibration lanes with 256 MiB bodies; every upload is checked with `vh fs get`.
Each row has the throughput, the time from the last byte sent to the commit, this process's peak resident set and
footprint, the daemon's CPU and peak RSS (sampled on the box from `/proc`, its high-water mark reset through
`clear_refs`), and the requests the daemon logged. That count needs the instance's `http` logger and console at debug
(`logging.log_levels.console_log_level` and `subsystem_levels.http` in `$RUN/config.yaml`, then `restart`); it is
`-` otherwise. Benchmark an optimized server build (`-Doptimization=3`, as the packages are), not the default `-O0`.

`tools/interop/web-resumable.py` (run on the box) drives the browser's contract (the server's
`web/src/features/files/upload/engine.ts`) against the instance's web listener: a throwaway user logs in over `/ws` for
the `refresh` cookie, then a 150 MB file goes in parts of the web cap (64 MiB), three at a time with `Content-Digest`;
a part over the cap is 413 `part_too_large`; status, finish, and `vh fs get` close it.

Keys go into the file-based keychain under a namespace unique to the run (`sh.vaulthalla.app.test.<uuid>`), and
everything under it is deleted afterwards, also on failure (as in `Tests/VHIdentityTests/TestSupport.swift`).

## The daemon: a private test instance

`tools/interop/vh-instance.sh` runs a `VH_TEST_MODE=1` instance on a Linux box. Everything it owns is private:
`/tmp/vhi_interop/` (backing store, FUSE mount, logs, config, CLI socket) and a database `vh_harness_interop_<time>`
owned by the server harness's role. The daemon refuses to start unless all of that is private
(`core/include/runtime/TestInstance.hpp`). The script never touches an installed service and stops only the pid it
started.

Prerequisites on the box: a build of the server checkout (`meson setup <build> -Dmanpage=false && meson compile -C
<build> core/vaulthalla-server core/vaulthalla-cli core/vh_usage`), and the server harness bootstrapped once
(`sudo tools/harness/bootstrap.sh`: the `vh_harness` role and the `vhh-actor-NN` accounts).

```sh
# Mac: copy the server checkout and the script to the box (here the ssh host `dev`), build there
rsync -a --delete --exclude='build*/' --exclude='node_modules/' --exclude='.git' \
    <server-checkout>/ dev:work/vaulthalla-interop/
scp tools/interop/vh-instance.sh dev:work/vh-instance.sh
ssh dev 'cd ~/work/vaulthalla-interop && meson setup build-interop -Dmanpage=false &&
         meson compile -C build-interop core/vaulthalla-server core/vaulthalla-cli core/vh_usage'

# start: private DB + run dir, seed, enable remote device connections; prints status.json
ssh dev 'sudo bash ~/work/vh-instance.sh up ~/work/vaulthalla-interop/build-interop 36982'
```

`up` takes the device port (default 36982, clear of the installed default 36972) and the actor account (default
`vhh-actor-01`). It seeds:

- the super admin mapped to the account that ran `sudo` (`vh-admin` below);
- the user `interop` (role `unprivileged`, mapped to the actor account's uid), owner of the local vault
  `interop-vault` with the vault role `manager`;
- `/hello.txt` (44 bytes) and `/docs/blob.bin` (64 KiB, byte *i* = (7*i* + 3) mod 256) in that vault, uploaded with
  `vh fs put` as `interop`;
- `vh device remote enable`: the listener moves to every interface through the daemon's own path.

`/tmp/vhi_interop/vh` runs `vh` as `interop` (the account pairing happens under), `/tmp/vhi_interop/vh-admin` as the
super admin, both non-interactive. `/tmp/vhi_interop/status.json` holds what the tests compare against: the listener's
SPKI pin, the build's `ws_hash`, the vault id.

`restart [--kill]` stops the daemon (SIGTERM, or SIGKILL as a crash) and starts it again on the same database, run
directory and port; the seeded state, open upload sessions and the listener key survive. `sudo VHI_RUN=/tmp/<name> bash
vh-instance.sh …` runs a second instance beside the default one (its own run dir, database and port; point the tests
at it with `VH_LIVE_RUN`).

## Run

```sh
VH_LIVE_NODE=<box address>:36982 swift test --scratch-path .build-interop --filter Live
```

| Variable | Default | Meaning |
|---|---|---|
| `VH_LIVE_NODE` | (unset: skip) | the device listener as this Mac reaches it |
| `VH_LIVE_SSH` | `dev` | ssh destination of the box (the tests run `vh` there for the owner's side) |
| `VH_LIVE_RUN` | `/tmp/vhi_interop` | the instance's run directory |
| `VH_LIVE_SCRIPT` | `~/work/vh-instance.sh` | the instance script on the box (the restart tests run `restart` through sudo) |
| `VH_LIVE_DECOY_PORT` | `36990` | a free port on the box for the identity-mismatch decoy |
| `VH_LIVE_BENCH` | (unset: skip) | `1` runs `LiveTransferBenchmarks` |
| `VH_LIVE_BENCH_REPS`, `VH_LIVE_BENCH_MIB` | `2`, `1024` | benchmark repetitions and file size |
| `VH_LIVE_BENCH_OUT` | (none) | also write the benchmark rows as JSON lines to this file |
| `VH_LIVE_S3` | (unset: skip) | an S3 stand-in as the daemon reaches it, for `LiveBucketAttachTests`. Never a real provider |
| `VH_LIVE_MAIL` | (unset: skip) | `tools/interop/mail-provider.py` as the daemon reaches it, for `LiveEmailTests`. Never a real provider |
| `VH_LIVE_SLOW_S3` | (unset: skip) | `<endpoint>/<bucket>` of a slow S3 stand-in that drops a connection, for `LiveSyncProgressTests`. Never a real provider |
| `VH_LIVE_LINK_A`, `VH_LIVE_LINK_B` | (unset: skip) | the two linked-servers instances' device listeners as this Mac reaches them |
| `VH_LIVE_LINK_RUN_A`, `VH_LIVE_LINK_RUN_B` | `/tmp/vhi_link_a`, `/tmp/vhi_link_b` | their run directories on the box |

A first bucket needs an S3 stand-in that takes any credential. [moto](https://github.com/getmoto/moto) does; the tests turn
versioning on in their buckets, since moto ignores `If-Match` on an upload and the server needs one or the other:

```sh
ssh dev 'podman run -d --rm --name vhi-moto -p 127.0.0.1:36993:5000 docker.io/motoserver/moto:latest'
VH_LIVE_NODE=<box>:36982 VH_LIVE_S3=http://127.0.0.1:36993 swift test --scratch-path .build-interop --filter LiveBucketAttachTests
ssh dev 'podman stop vhi-moto'
```

The email test needs the stand-in provider, which sends nothing and words its refusals as Amazon SES and Resend do:

```sh
scp tools/interop/mail-provider.py dev:work/
ssh dev 'python3 ~/work/mail-provider.py 36994'    # leave it running
VH_LIVE_NODE=<box>:36982 VH_LIVE_MAIL=http://127.0.0.1:36994 swift test --scratch-path .build-interop --filter LiveEmailTests
```

Sync progress needs a bucket slow enough to watch, one that drops a connection in the middle of a large file. The server
repository's drill brings one (6 MB/s for a connection; it stops when its standard input closes):

```sh
ssh dev 'cd <server-checkout>/tools/harness && python3 -m vhh.drill_sync serve --port 36994 --bucket vh-test-slow' < <(sleep 240) &
VH_LIVE_NODE=<box>:36982 VH_LIVE_SLOW_S3=http://127.0.0.1:36994/vh-test-slow swift test --scratch-path .build-interop --filter LiveSyncProgressTests
```

Linked servers need two instances (they may run on the same box; each dials the other's LAN address, or loopback):

```sh
ssh dev 'cd <server-checkout> && sudo VHI_RUN=/tmp/vhi_link_a bash vh-instance.sh up build-interop 36983 &&
         sleep 1 && sudo VHI_RUN=/tmp/vhi_link_b bash vh-instance.sh up build-interop 36984'
# sharing through B (`sharesThroughTheOtherServer`): a public address, which nothing asks for, and a quota
ssh dev "echo 'sharing: {public_urls: [\"https://files.example.test\"], enable_max_share_bandwidth: true, max_share_bandwidth_volume: 100GiB}' |
         sudo tee -a /tmp/vhi_link_b/config.yaml && sudo VHI_RUN=/tmp/vhi_link_b bash ~/work/vh-instance.sh restart"
VH_LIVE_LINK_A=<box>:36983 VH_LIVE_LINK_B=<box>:36984 swift test --scratch-path .build-interop --filter LiveServerLinkTests
ssh dev 'for r in a b; do sudo VHI_RUN=/tmp/vhi_link_$r bash ~/work/vh-instance.sh down; done'
```

Each run pairs fresh keys and revokes them at the end, so the suite can run repeatedly against one instance (a
pairing window allows five requests and ten per minute per address: wait a minute between rapid reruns).

## Tear down

```sh
ssh dev 'sudo bash ~/work/vh-instance.sh down'   # stop the daemon, drop the DB, remove /tmp/vhi_interop
```

## Finder (File Provider)

`tools/interop/finder-e2e.py` drives one File Provider domain through POSIX access only (`ls`, `cat`, `dd`, writes,
`mv`, `rm` in `~/Library/CloudStorage/Vaulthalla-<name>`), with the app quit, and checks every step against `vh` on the
node (design/architecture.md §7). It needs a Team-signed build (the App Group and the shared keychain group), and the
provider switched on once by a person in System Settings ▸ General ▸ Login Items & Extensions ▸ File Providers: nothing
can do that from the command line (desktop#2). Add the domains after that: a domain added while the provider was still
off can stay `needsUserApproval` after the switch, with nothing in System Settings to approve it; removing and adding it
again brings it up enabled (seen on macOS 27.0.1, design/architecture.md §7).

```sh
# Mac: one signed build, installed as the only registered copy
xcodebuild -project App/Vaulthalla.xcodeproj -scheme Vaulthalla -configuration Debug DEVELOPMENT_TEAM=<team> \
    -allowProvisioningUpdates -derivedDataPath build/SignedData.noindex build
cp -R build/SignedData.noindex/Build/Products/Debug/Vaulthalla.app ~/Applications/
APP=~/Applications/Vaulthalla.app/Contents/MacOS/Vaulthalla
ssh dev '/tmp/vhi_interop/vh device pair'                   # open the window as the seeded user
$APP --developer pair <test node>:36982 dev-interop         # prints the code; approve it on the node:
ssh dev '/tmp/vhi_interop/vh device pending'                # then: vh device approve <request> --code <code>
$APP --developer add-domain <node id> 3 interop-vault       # prints the CloudStorage root
ssh dev '/tmp/vhi_interop/vh-admin vault recovery set 3 --local-versioning on --yes'
# a 48 MiB /big.bin for the partial read (byte i = (13 i + 5) mod 251), put with `vh fs put`
tools/interop/finder-e2e.py --root ~/Library/CloudStorage/Vaulthalla-interop-vault·dev-interop \
    --domain <node id>.3 --vault 3 --vh "ssh dev /tmp/vhi_interop/vh"
```

A local node is the same with a private, non-installed test-mode daemon on 127.0.0.1 (the server repository's
`tools/macos/test-db.sh` and a `VH_TEST_MODE=1` `vaulthalla-server` from its `build-macos`, as
`tools/macos/storage_smoke.py` runs it). Never pair with an installed Vaulthalla. Afterwards: `--developer
remove-all-domains`, `vh device revoke` on each node, `--developer unpair <node id>`, stop the instances, and
`pluginkit -r` / `lsregister -u` every build copy you registered.

## Finder E2E matrix (desktop#9)

The matrix runs on a **Release** build installed the way users get it (`brew install --cask
valkyrianlabs/tap/vaulthalla-desktop`, or the DMG, into `/Applications`), never a build from `build/`. File Provider
starts no extension until a person allows the provider in System Settings, so none of this runs in CI. CI covers the
layer underneath with `swift test`: `ConsentGate`, `FreshnessPlan`, `RemovalLog`, `PinStore`, the replica store and
its mapping, and `VaultReplica` against the mock daemon.

Setup, once per Mac: sign in to the node in Desktop, show the vault in Settings ▸ Finder, allow Vaulthalla under File
Providers when asked, then quit Desktop. The background agent keeps running (`pgrep -fl 'Vaulthalla --agent'`, and
Settings ▸ Finder says it is running).

```sh
tools/interop/finder-e2e.py --root ~/Library/CloudStorage/Vaulthalla-<vault>·<node> --domain <node id>.<vault id> \
    --vault <vault id> --vh "<vh as the paired account>" --agent \
    --large 2 --restart-cmd "ssh dev 'sudo bash ~/work/vh-instance.sh restart'" \
    --stop-cmd "echo 'block drop out quick proto tcp to <node ip> port <port>' | sudo pfctl -a com.apple/vh-e2e -f - && sudo pfctl -E" \
    --start-cmd "sudo pfctl -a com.apple/vh-e2e -F rules"
# last, and destructive (pair again afterwards):
tools/interop/finder-e2e.py … --agent --revoke-cmd "<vh device revoke <device id>, as an admin>"
```

`vh-instance.sh` has `up`, `restart [--kill]` and `down` (which drops the database), no separate stop and start, so
the offline row cuts the Mac off from the node instead: a pf rule on the Mac (in an anchor under `com.apple/`, which
the stock `/etc/pf.conf` loads) drops TCP to the node's device port, and flushing the anchor reconnects. On real
hardware, turning Wi-Fi off and on does the same. The large read-back doesn't evict: `fileproviderctl evict` is gone
on macOS 27.2 (it prints its usage and exits 64), and the File Provider API's eviction needs the app's own
`NSFileProviderManager`, which a script can't get. The harness reads a file it made on the server instead, which is
dataless (`SF_DATALESS`, checked first) until that first read, as an evicted file would be.

| Case | How | Expected |
| --- | --- | --- |
| The app quit, the agent signals | `--agent` | the agent runs; a server-side file appears in Finder within its 60 s tick |
| Multi-GiB files | `--large 2` | the write reaches the server intact (streamed hash); a file made on the server is dataless in Finder, a partial read near its end matches, and the whole first read is intact |
| Server restart mid-transfer | `--restart-cmd` | that whole first read still completes intact |
| Network loss, offline edits | `--stop-cmd`, `--start-cmd` (a pf rule) | the edit made while the Mac was cut off reconciles: the server's edit stays, the Mac's is a conflict copy |
| Revocation fails closed | `--revoke-cmd` | the agent removes the domain; Settings ▸ Finder lists it under "Removed from Finder" with the reason |
| Keep Downloaded | Finder ▸ right-click ▸ Keep Downloaded on a folder | its files download without being opened (`du`); Remove Download refuses until Allow Removing Download |
| Never launched after login | restart, log in, don't open Desktop | `launchctl print gui/$(id -u)/sh.vaulthalla.app.agent` shows it running; a server change reaches Finder |
| Two macOS accounts | a second account signs in to its own node account | each sees only its own vaults; neither sees the other's domains or credentials |
| Key rotation in use | Settings ▸ node ▸ Rotate Key Now while a large read runs | the read completes; Finder keeps working (the extension and agent reload the rotated key) |
| Clean Mac (moved from desktop#10) | a Mac that never ran Desktop: install the cask, sign in, show a vault | the vault is browsable in Finder |

Record each run under "Findings" below and on desktop#9 (date, macOS, Desktop and server versions, node, results).

## Findings: Finder E2E matrix (2026-12-07, Desktop 0.12.0, macOS 27.2 VM, server main 20ace710)

Desktop 0.12.0, the notarized cask build, in a throwaway macOS 27.2 VM (Apple Virtualization, a clone of the CI runner
image), against a private test-mode node on the dev box (server main 20ace710, reports 1.35.0), driven through the
app's real UI. A VM, not hardware: no real Wi-Fi drop and no sleep and wake; network loss was a pf rule in the VM
dropping TCP to the node's port. Stopped early (desktop#9).

| Row | Result | Evidence |
| --- | --- | --- |
| Clean Mac | PASS, with defects | Vault browsable in Finder after pairing, Settings ▸ Finder, and the File Providers switch in System Settings (the domain came up enabled at once). |
| App quit, the agent signals | **FAIL as shipped** | The agent was never registered on a clean install (22/24). Started by hand: 23/24, the server-side file appeared within the interval; the remaining failure was the harness's false positive below. |
| Multi-GiB files | Partly | 2 GiB written through Finder reached the server intact. A partial read near the end of a server-side 2 GiB file matched. A whole read of that file ran at about 20-25 KiB/s and was abandoned. The harness's own read-back proved nothing (no eviction). |
| Network loss, offline edits | PASS (agent started by hand) | 34/35: the Mac's offline edit became a conflict copy, the server's edit stayed. |
| Keep Downloaded | PASS | Files downloaded without being opened; Remove Download refused until Allow Removing Download. |
| Server restart mid-transfer, revocation, never launched after login, two macOS accounts, key rotation | NOT RUN | Stopped. |

Defects, fixed rather than filed:

1. **The background agent never registered on a first install.** A never-registered `SMAppService.agent` reports
   `.notFound` (backgroundtaskmanagementd logged "record not found" for `sh.vaulthalla.app.agent.plist` on each status
   check), which `BackgroundAgent.update(hasDomains:)` ignored, so Finder got no server changes with the app quit.
   Fixed: `AgentRegistration` registers on `.notFound` too, and Settings ▸ Finder shows the agent's real state.
2. **Crash while the pairing code was on screen** when the accessibility tree was read (System Events `entire
   contents`; VoiceOver would too): a stack overflow in SwiftUI's `AccessibilityNode.accessibilityLabel()`, from the
   code being a selectable `Text` with an accessibility label. Fixed: plain text with the label.
3. **No way forward after the app died mid-pairing:** the node had approved the key, the relaunched app said "Not
   paired", and pairing again failed with "already has this Mac's key" (`conflict`), even after a revocation, until
   the node was removed and added again. Fixed: `PairingRecovery` (design/pairing.md §3, "Interrupted pairing").
4. **Whole-file reads of large dataless files are extremely slow** (about 20-25 KiB/s; partial reads are correct).
   Handled separately in the File Provider extension.

Harness problems, fixed in `finder-e2e.py`: `fileproviderctl evict` no longer exists on macOS 27.2, so the eviction
step always failed and the read-back proved nothing (the read-back now uses a file made on the server, checked
dataless first); the "Desktop app not running" check matched the File Provider extension's process
(`pgrep -fl Contents/MacOS/Vaulthalla`; now the exact executable); `vh-instance.sh` has no stop or start for the
offline row (the matrix now documents the pf rule the run used).

## Findings: linked servers (2026-11-25, server main cc41d5d4)

- `LiveServerLinkTests` passes against two instances on the dev box (`-O0` build), twice in a row: each run links A to
  B (A dials B's configured LAN address), unlinks, links B to A, unlinks, in 16-19 s including pairing this Mac with
  both. Both rows say `compared_by: desktop`; the unlinked side's peer revokes its own row at once.
- Right after the link comes up `peer.list` reports no round trip yet (`rtt_ms` null): the first `peer.ping` is 30 s
  later. Both instances report their host name ("dev") as their name, so the rows read "dev"; Rename fixes that per
  side.

## Findings: direct transport (2026-10-31, server `feat/direct-transport` 372b5bdb, Desktop `feat/direct-transport`)

- Everything above passes against the dev box (`-O0` and `-O3` builds): 11 live tests. The Mac reached the box over
  Wi-Fi 6 (802.11ax, 80 MHz, 864 Mbit/s PHY) through the router, ~3-6 ms RTT: raw TCP 53-59 MB/s up, 62-86 MB/s down.
- Interruptions: a dropped route, a SIGTERM restart and a SIGKILL crash at 40 % each resumed from the node's status;
  after the status the relay carried the gap plus at most ~0.2 MB, and 1.04-1.10× the file in all (the parts in
  flight at the interruption are lost by design).
- 1 GiB, 3 runs each (`-O3` server): legacy whole-file `/upload/session` 25-26 MB/s with ~6.9 s from the last byte to
  the commit; resumable 64 MiB × 2 51-52 MB/s, 0.3-0.4 s; automatic cold 51-55 MB/s, warm 53-57 MB/s (8 parts of
  128 MiB instead of 16); the daemon spends ~34-37 CPU-seconds per GiB in every mode, peak RSS ~100 MiB. Downloads
  55-82 MB/s.
- `testConnection()` reads upload low on this link (27 MB/s against ~52 MB/s achieved): with the 16 MiB budget the
  sink bodies grow 1 → 4 MiB and the 16 MiB step never fits, so the largest sample is a 4 MiB body. The tuner
  corrects within the first parts (cold ≈ fixed above).
- The web listener refuses a part over its 64 MiB cap from the headers (413 `part_too_large`, then closes); a client
  that writes the whole body anyway sees a reset instead of the 413. The browser engine never sends such a part.
- URLSession logs "Stream … is sending an event before being opened" once per streamed part upload (bound stream pair);
  harmless.

## Findings: Finder E2E (2026-10-24, server main 95b10f14)

- Both nodes, 21/21 each with the app quit (the remote dev-box instance, and a private test-mode daemon on this Mac).
- **Server bug (not Desktop's):** `vh fs ls` fails with `[json.exception.type_error.316] invalid UTF-8 byte` for a folder
  holding a long name with a multi-byte character (a conflict copy named after "Cooper’s Mac Studio"). The shell
  table (`core/src/protocols/shell/Table.cpp`) ellipsizes and wraps by bytes at the daemon's 80-column fallback width,
  cutting a UTF-8 sequence, and the CLI answer then can't be serialized. Reproduced with `vh fs put` alone.
  `finder-e2e.py` reads such files with `vh fs get` instead of listing them.

## Findings so far (2026-10-20, server `feat/device-pairing` 7ce0e9fa)

- **URLSession hides HTTP 403 behind `NSURLErrorClientCertificateRequired`** on a connection whose server asked for a
  client certificate, even though one was presented; the response is dropped. The daemon answers 403 for an
  unpaired or revoked key on the lanes (`device_unknown`) and for RBAC refusals. `DeviceHTTPClient` maps that error
  (after presenting its identity) to `DeviceHTTPError.forbidden`; `DeviceHTTPClientTests` pins it on loopback.
- The vendored contract (`contract/`, `ws_hash` 5e94c9e3…) predates the device branch (ece949ad…): the typed commands
  used here still decode, but refresh it (`tools/gen-contract.py`) once the branch lands.
- `storage.vault.list` (and `vh vault list`) return nothing for an `unprivileged` user, even for a vault they own and
  hold the `manager` vault role on: listing follows the admin role's vault policy, not vault roles. Their files are
  reachable by vault id (`fs.list`, `/download`). Desktop's file browser needs another way to discover such vaults.
