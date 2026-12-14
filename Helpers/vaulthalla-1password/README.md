# vaulthalla-1password

The helper Vaulthalla Desktop runs to back up vault keys to 1Password (architecture §6, decisions D5–D7). It is a
small Go program on [1Password's official Go SDK](https://github.com/1Password/onepassword-sdk-go) **v0.4.1**
with **desktop-app authorization**: it talks to the running 1Password app, the user approves with Touch ID, and no
service-account token or `op` CLI is involved. The app talks to it over JSON lines on stdin/stdout
(`Sources/VHOnePassword`).

## Build

```sh
./build.sh          # bin/vaulthalla-1password       (release; arm64, CGO, -trimpath, version stamp)
./build.sh --fake   # bin/vaulthalla-1password-fake  (test build: VH_OP_FAKE=1 selects an in-memory 1Password)
go test ./... && go vet ./... && go vet -tags fake ./...
```

`bin/` is gitignored. The version is `VERSION` + the commit (`+<sha>[.dirty]`), set with `-X main.version`.

## How desktop authorization works (verified in the SDK source at v0.4.1)

- `onepassword.NewClient(ctx, onepassword.WithDesktopAppIntegration(account), onepassword.WithIntegrationInfo("Vaulthalla Desktop", version))`.
  `account` is the name shown at the top of 1Password's sidebar, or the account's UUID.
- **CGO is required.** `client_builder_cgo.go` (`//go:build cgo || windows`) provides the option; without CGO,
  `client_builder_no_cgo.go` returns "WithDesktopAppIntegration requires CGO". build.sh sets `CGO_ENABLED=1`.
- The SDK **dlopen()s 1Password's IPC library** (`internal/shared_lib_core.go`, `shared_lib_core_unix.go`):
  `/Applications/1Password.app/Contents/Frameworks/libop_sdk_ipc_client.dylib`, else the same path under
  `~/Applications`, and calls its `op_sdk_ipc_send_message` / `op_sdk_ipc_free_response`. That dylib is signed by
  AgileBits (team `2BUA8C4S2C`) with the hardened-runtime flag.
- **The helper checks that library's signature first** (`internal/opsdk/library.go`). Before the SDK is called, every
  copy at those paths that exists (the one the SDK picks and the one it would fall back to) must pass
  `SecStaticCodeCheckValidity` (strict, all architectures) against a Developer ID Application requirement for team
  `2BUA8C4S2C`. Any failure refuses the connection with `library_blocked`, the path in `hint` and the Security
  framework's reason in `detail`. Keep the path list in step with the SDK's `find1PasswordLibPath` when upgrading it.
- The library is bound to the **first account name** the process uses (`GetSharedLibCore` caches it), so one
  helper process serves one account; `account.check` with a different account fails with `account_switch` and the
  app restarts the helper.
- Errors the SDK defines for this path: return code -3 "desktop app connection channel is closed … Integrate with
  other apps" (→ `integration_disabled`), -7 "connection was unexpectedly dropped" (→ `app_not_running`),
  "1Password desktop application not found" (→ `app_not_installed`), "failed to open library" (→
  `library_blocked`), `DesktopSessionExpired` (the SDK re-initializes once itself; → `session_expired`),
  `RateLimitExceeded` (→ `rate_limited`). "Locked" and "denied" come from the 1Password app in wording the SDK
  doesn't publish; they're matched on keywords (`locked`, `denied`/`declined`/`cancelled`/`not authorized`) and
  anything unrecognized stays `onepassword_error` with the (redacted) text in `detail`. Run the self-test with
  1Password locked, and once declining the prompt, to confirm the wording.
- The SDK module also embeds its 9.5 MB WebAssembly core (used for service accounts), so the binary is ~22 MB.

## Signing and entitlements (the app build)

The helper ships in `Vaulthalla.app/Contents/Helpers/vaulthalla-1password`, signed with the app's team ID. The Xcode
project's `vaulthalla-1password` aggregate target (the app depends on it) runs `build.sh --output
$BUILT_PRODUCTS_DIR/vaulthalla-1password` and signs the result ad hoc with the hardened runtime and
`helper.entitlements`; the app's "Embed 1Password Helper" phase copies it into `Contents/Helpers` and re-signs it with
the app's identity, keeping those (`--preserve-metadata=identifier,entitlements,flags`), before the app itself is
signed. A build without Go fails with an error that says so. With `CODE_SIGNING_ALLOWED=NO` (CI) the helper is still
embedded, with only the Go linker's ad-hoc signature.

- **Hardened runtime** (`codesign --options runtime`), required for notarization.
- **`com.apple.security.cs.disable-library-validation` = true** on the helper. With the hardened runtime, library
  validation only admits libraries signed by Apple or the helper's own team; 1Password's dylib is signed by
  another team, so without this entitlement dlopen fails and the helper reports `library_blocked`. Because the
  entitlement also admits any other team's library, the helper checks 1Password's signature itself before the SDK
  loads it (above).
- No `com.apple.security.cs.allow-jit`/`allow-unsigned-executable-memory`: desktop mode doesn't run the wasm core.
  (If a service-account mode is ever added, check whether wazero then needs JIT entitlements.)
- Not sandboxed (direct distribution, D8). The app must sign the helper before signing the app (inside-out), and
  must not use `--deep`.

## Protocol

One JSON object per line on stdin, one response line per request on stdout, in order; requests are handled one at
a time. The helper exits when stdin closes. Lines are limited to 1 MiB; a longer line, or one that isn't a valid
request, is answered with `"id": null` and the stream continues.

```
→ {"id": 1, "op": "<op>", "params": {...}}          id: a number or a short string
← {"id": 1, "ok": true,  "result": {...}}
← {"id": 1, "ok": false, "error": {"code": "...", "message": "...", "hint": "...", "detail": "..."}}
```

| op | params | result |
|---|---|---|
| `account.check` | `account` | `account, connected, vault_count`. Opens the session (approval prompt); required before the others |
| `vault.ensure` | `title` | `vault_id, title, created`. Finds the vault by exact title or creates it; two with that title → `ambiguous_vault` |
| `items.list` | `vault_id` | `items: [{item_id, vault_id, title, node_id, node_name, vault_uuid, vault_name, current_version, key_check, versions: [{version, key_check, state, attestation?}], updated_at, backed_up_at, issues, placements: [{node_id, node_name, vault_uuid, current_version, key_check, needed, versions, backed_up_at, issues}]}]`. Never key values |
| `item.upsert` | `vault_id, node_id, node_name, vault_uuid, vault_name, current_version, versions: [{version, key_b64, key_check, needed, attestation?: {key_id, signature}}], canonical?: {node_id, node_name, vault_uuid, vault_name}` | `item_id, vault_id, created, written, current_version, key_check, stored_versions: [{version, key_check, state}], updated_at, in_canonical`, read back from 1Password after the write. With `canonical` (another node's copy of the same vault, see "One item per vault") the result is that node's: its current version and its key checks; `in_canonical` says whether it was recorded in the core's item or stored in the node's own |
| `item.reveal` | `vault_id, item_id, versions?, node_id?, vault_uuid?` | `item_id, vault_id, node_id, vault_uuid, current_version, versions: [{version, key_check, state, attestation?, key_b64}]` (restore/export only). `node_id` + `vault_uuid` naming a placement the item records: that node's checks and attestations, each check verified against the key over that node's vault id first |
| `item.reconcile` | `vault_id, item_id, from_item_id` | `item_id, vault_id, from_item_id, written, covered, missing, reason?, node_id, vault_uuid, stored_versions, updated_at`. Records an older per-node item (`from_item_id`) in the canonical item (`item_id`) when the canonical item holds every version of it; see "One item per vault" |
| `item.attest` | `vault_id, item_id, node_id, vault_uuid, versions: [{version, key_check, attestation: {key_id, signature}}]` | `item_id, vault_id, written, stored, kept, stored_versions, updated_at`. For a placement the item records, `node_id` + `vault_uuid` name it and its record gets the attestations. Adds the node's attestations to versions the item holds, metadata only (no key in the request; keys, checks, states and `backed_up_at` unchanged, read back and verified). A version stored under another key check, a version the item lacks, or another node's or vault's item fails the whole request (`version_conflict`/`not_found`), nothing written. A well-formed stored attestation is never replaced (`kept`); a missing or malformed one is filled in (`stored`) |

| `vaults.list` | (none) | `vaults: [{vault_id, title}]`, sorted by title. 1Password's SDK doesn't report the user's own permissions in a vault listing, so read-only vaults are listed too; `item.create` into one fails with `denied` |
| `item.create` | `vault_id, title, category, fields?: [{label, type, section?, purpose?, value_b64}], websites?: [{url_b64, label?}], notes_b64?` | `item_id, vault_id, title, category`. A plain item, nothing Vaulthalla-specific (see "Plain items") |
| `kit.save` | `vault_id, vault_uid, vault_name, kit_b64` | `item_id, vault_id, created, written, saved_at`. Stores a recovery kit as its own item, read back and compared before answering (see "Recovery kits") |
| `kits.list` | `vault_id` | `kits: [{item_id, vault_id, title, vault_uid, vault_name, saved_at}]`, by vault name. Never a kit's document |
| `kit.reveal` | `vault_id, item_id` | `item_id, vault_id, vault_uid, vault_name, key_b64` (the kit document; recovering a vault only) |

`vault_id` is always the 1Password vault; `vault_uuid` is the Vaulthalla vault's numeric id as ASCII decimal (the
key check binds it). Keys are 32 bytes. Params are strict: unknown fields are `bad_request`.

**Key checks.** `key_check` = lowercase hex of BLAKE2b-128 (16-byte digest, `golang.org/x/crypto/blake2b`) keyed by
the 32 key bytes, over `"vh-key-check-v1" ‖ vault_uuid ‖ UInt32BE(version)`: the daemon's `vault/KeyCheck.hpp`, byte
for byte (vectors in `internal/backup/keycheck_test.go`). The helper computes it, never the app, so key bytes touch
as little code as possible: `item.upsert` refuses a version whose key doesn't match its check
(`key_check_mismatch`, nothing read or written), the read-back after a write recomputes every stored version's check
(`verify_failed`), `items.list` reports a stored key that doesn't match its check as an issue, and `item.reveal`
refuses to return one (`key_check_mismatch`).

Error codes: `bad_request`, `unknown_op`, `line_too_long`, `no_session`, `internal`; connection
`integration_disabled`, `app_not_running`, `app_not_installed`, `library_blocked`, `unsupported_build`, `locked`,
`denied`, `account_not_found`, `account_switch`, `session_expired`, `rate_limited`, `onepassword_error`; items
`not_found`, `ambiguous_vault`, `duplicate_item`, `version_conflict`, `concurrent_modification`, `verify_failed`,
`key_check_mismatch`.
Connection errors carry a user-facing `hint` (e.g. "In 1Password, open Settings → Developer and turn on “Integrate
with other apps”.").

## The item

One API Credential item per Vaulthalla vault in the `Vaulthalla` vault, under the identity of the node that holds it (the core, when mirrors hold it too: see "One item per vault"):

- Title `Vaulthalla · <vault> · <node>`; tags `vaulthalla`, `vaulthalla/<node-slug>`; notes with restore steps
  (written at creation, then left to the user).
- `credential` (concealed): the current key, base64.
- Section **Vaulthalla**: `vh_node_id`, `vh_node_name`, `vh_vault_id`, `vh_vault_name`, `vh_key_version`,
  `vh_key_check`, `vh_backed_up_at`, `vh_format` (`vaulthalla-key-backup/1`).
- Section **Key versions**: per version `vN` (concealed, base64 key), `vN_check`, `vN_state`
  (`current` | `needed` | `retired`), newest first; and, when the node attested the version, the non-secret text
  fields `vN_attest_key_id` (the node's signing key id, decimal) and `vN_attest_sig` (base64): the node's Ed25519
  attestation over `"vh-key-attest-v1" ‖ node_id ‖ UInt64BE(vault_id) ‖ UInt32BE(version) ‖ key_check`, as the
  daemon's `{key_id, signature}` (`key_id` a JSON number). The helper never verifies attestations (the daemon does
  on import); it stores and returns them unchanged. A hand-edited one that no longer parses, or whose key id is outside 1..2^31 - 1, reads as none; `item.upsert` refuses such a key id. A version backed up without
  one gets it on a later backup that carries it (a re-backup refreshes the attestation; the key and its check never
  change), or from `item.attest`, and an upsert without attestations keeps the stored ones. Well-formed means a
  `key_id` in 1..2^31 - 1 (the daemon's `key_attestation_keys.id` is a SERIAL) and a 64-byte signature.

Rules: the item is found by `vh_node_id` + `vh_vault_id`, never by title (renames are safe; two matches →
`duplicate_item`). An existing `vN` is never modified or removed: an incoming `vN` with different bytes or key
check fails with `version_conflict` and nothing is written. New versions are added, `credential` moves to the
current version, and versions the daemon no longer lists stay (marked `retired`). A re-upsert of the same state
writes nothing (`written: false`). Fields, tags and notes the helper doesn't own are kept. After a write the item
is read back and checked against the request (`verify_failed` otherwise), so the app confirms the export to the
daemon only on what 1Password actually holds.

## One item per vault (mirrors)

A vault that several paired nodes hold (a server and its mirror) has **one** item: its core's, found by the core's
`vh_node_id` + `vh_vault_id` as always. The app sends `canonical` (the core's node id, node name, vault id and vault
name) with a mirror's upsert only after it verified, from the nodes' own records, that the mirror is that vault's
(Desktop's `VaultLineage`: the vault uid, every version's origin naming the core vault over their link, and the mirror
relationship from both ends). The helper never decides that; it checks the keys:

- The key bytes are stored once, in **Key versions**, and **only the core's own upsert adds a version there or moves
  the item's current version**. A mirror's upsert is recorded in the core's item only when that item already holds
  every version the mirror sent, byte for byte; it then writes the mirror's section and changes nothing else in the
  item (not its versions, their states, its current version or its key check). A version the item holds with other
  bytes fails with `version_conflict`, nothing written anywhere.
- When there is no core item yet, or it lacks a version the mirror sent (the core hasn't backed up yet, or the mirror is
  ahead of it), the mirror's keys go to the **mirror's own item** (its own `vh_node_id` + `vh_vault_id`), exactly as an
  upsert without `canonical` stores them, and `in_canonical` is false. Nothing waits on the core. Once the core's item
  holds those versions, `item.reconcile` records the mirror's own item there.
- Each mirror gets a section **Mirror on *node*** (`vh_placement_<k>`): `p<k>_node_id`, `p<k>_node_name`,
  `p<k>_vault_id`, `p<k>_key_version`, `p<k>_needed` (comma-separated), `p<k>_backed_up_at`, and per version
  `p<k>_v<N>_check` (over the mirror's own vault id) and the mirror's attestation (`p<k>_v<N>_attest_key_id`,
  `p<k>_v<N>_attest_sig`). Every recorded check is recomputed from the item's key over the mirror's vault id when the
  item is read: one that doesn't match is a placement issue and is never revealed. In `items.list`, a placement's
  version states are that node's (current, needed by it, retired for it).
- Neither the item's current version nor a mirror's recorded one moves back: an older current version than recorded is
  refused (`version_conflict`). The core's own upsert never marks `retired` a version a placement still needs.
- `item.reconcile` records an older item that backs up a mirror's copy on its own (one item per node: what earlier
  versions wrote, and where a mirror's keys go while the core's item lacks them) in the canonical item, and never adds a
  key version to it. The older item's checks and attestations go into the mirror's section, and its current version
  when it is newer than the section's, only when the canonical item holds **every** version of it with identical
  bytes: `covered: true`. A version both hold with other bytes (or recorded for that node under another check) fails
  with `version_conflict`, nothing written. An older item the canonical item lacks versions of, including one that
  shares none with it, is a separate backup: nothing is written, `covered: false`, `missing` lists the versions the
  canonical item lacks. A damaged older item is left alone too (`covered: false`, `reason`). The older item is never
  changed, archived or deleted; only `covered: true` means the person may archive it in 1Password.

The format stays `vaulthalla-key-backup/1`: an item without placement sections is what earlier versions wrote, and
earlier helpers keep the sections as fields they don't own.

## Plain items (`item.create`)

For saving something the user received, such as an opened lockbox, as a regular 1Password entry. The helper adds no
tag, section, identifier or note of its own, and never reads the item back.

- `category`: `login`, `api_credential` or `secure_note` (1Password's Login, API Credential and Secure Note).
- `fields[].type`: `text`, `concealed` or `url`. `purpose` puts a field in the category's built-in slot (no section,
  1Password's own id): `username` (text) and `password` (concealed) on a login, `username` and `credential`
  (concealed) on an API credential; each at most once. Every other field is a custom field: in its `section` (sections
  are created in order of first use, ids `section_1`, `section_2`, …) or, without one, in an untitled section.
- `websites` (login only) become the item's autofill addresses, with 1Password's default behaviour.
- Values, website addresses and notes are base64 of UTF-8 text (`value_b64`, `url_b64`, `notes_b64`), decoded into
  buffers the helper wipes, like keys. Limits: 128 fields, 32 websites, 64 KiB per value, 256 KiB of notes; a website
  address is one line.

## Recovery kits (`kit.save`, `kits.list`, `kit.reveal`)

For a vault Desktop holds with no Vaulthalla Cloud account (design/lite-node.md, step 6): its recovery kit, a
`vh.recovery-kit` document holding that vault's recovery seed. One **Secure Note** per kit, in the same 1Password vault
as the backups:

- Title `Vaulthalla recovery kit · <vault>`; no tags; notes saying what the kit is and how to recover with it.
- Section **Vaulthalla recovery kit** (`vaulthalla_recovery_kit`): `vh_kit_format` (`vaulthalla-recovery-kit/1`),
  `vh_kit_vault_uid` (26 lower-case base32 symbols), `vh_kit_vault_name`, `vh_kit_saved_at`, and `vh_kit_document`
  (concealed): the document, exactly as the app sent it.

It shares nothing with a key backup (`vaulthalla-key-backup/1`): another category, its own section and field ids, its
own format. `items.list`, `item.upsert` and the other backup ops never read a kit, and the kit ops never read a backup
(`kit.reveal` of a backup item is `not_found`).

Rules: `kit_b64` must be a `vh.recovery-kit` document of version 1 naming `vault_uid` (the helper reads no further: the
app checks the seed by opening the vault's envelope with the kit read back). A kit is found by `vh_kit_vault_uid`, never
by title. It is written once and never replaced: the same document again writes nothing (`written: false`); another
document for the same vault fails with `version_conflict`, nothing written. After the write the item is read back and
compared byte for byte (`verify_failed` otherwise), and the app then reads it back itself with `kit.reveal`, so a kit
counts as saved only on what 1Password holds. Restoring reads a kit through `kits.list` and `kit.reveal` and goes the
same way as a kit file the person supplies. The document crosses the pipe as base64 into a buffer the handler wipes and
leaves only as `kit.reveal`'s `key_b64`, which the app lifts out of the line like a key; it is never logged, and both
the document and the recovery seed inside it are scrubbed from error details.

## Secrets

Key bytes, recovery kits, and the values of `item.create`, arrive only on stdin; keys and kits leave only on stdout
(`item.reveal`, `kit.reveal`): never argv,
environment, files or logs.
stderr carries op names, ids, error codes and timings; error details are scrubbed of every key value the request
touched, and of every `item.create` value, address and note of 4 characters or more (shorter ones would scrub
ordinary words out of 1Password's messages; the helper's own messages never quote a value). Request lines, decoded keys and response buffers are wiped after use (own line reader instead of bufio,
JSON aliasing instead of copies, reveal results encoded into a buffer that wipes on growth). That is best effort:
the GC may have moved a slice before it was wiped, and the SDK takes field values as Go strings, which can't be
wiped. The helper runs for a sync and exits.

## Fake mode (tests only)

`go build -tags fake` adds `VH_OP_FAKE=1`: an in-memory 1Password plus fault ops (`fake.crash`, `fake.sleep`,
`fake.stats`, `fake.noise`, `fake.key_check`, `fake.item`, `fake.vault`); accounts `fake:<code>` fail `account.check` with the SDK's message for that
condition. Release builds don't contain this code and ignore the variable (`fake_off.go`, tested).

## Manual self-test (maintainer, by hand)

Read-only: connects (1Password may ask for Touch ID), lists vaults, and if a `Vaulthalla` vault exists, prints its
backup items' metadata. It never creates a vault, never writes, never reads a key value out.

```sh
cd Helpers/vaulthalla-1password && ./build.sh
./bin/vaulthalla-1password self-test --account "<account name as shown in 1Password's sidebar>"
```

A local build is ad-hoc signed by the Go linker without the hardened runtime, so it can load 1Password's library
without the entitlement. If 1Password declines an ad-hoc-signed caller, sign the binary with your development
certificate and try again. Useful runs: normal (expect `ok` lines), with 1Password locked, with “Integrate with
other apps” off, and declining the prompt once; each failure should print its code and hint.

Mirrors (desktop#175), not yet run against a real account: with a server and its mirror paired, both signed in as a
super admin, back up both from Recovery Keys (one run backs the server up before its mirror). 1Password should hold
one item, for the server with the original, with a "Mirror on *node*" section, and both rows should read Backed up. Back up again: nothing is written (the item's
modified time doesn't change). An item an earlier Desktop made for the mirror stays untouched, and the mirror's inspector
says it is covered.

Verified 2026-10-20 on macOS 27.0.1 with 1Password 8.12.40 and SDK v0.4.1: an ad-hoc-signed local build connects
through desktop-app authorization (normal run). The locked, integration-off and declined cases are still unverified,
so their codes rest on keyword matching until someone runs them.
