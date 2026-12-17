# Agent instructions

## Desktop is a lite server (decided 2026-12-14, `design/lite-node.md`)

- Desktop is a lite Vaulthalla server in its own right, not only a client: the vaults this Mac holds, their keys, storage, recovery and access are Desktop's. Each vault belongs to the one macOS user whose account holds it: no users or groups, only AI apps with limited vault roles (`design/lite-node.md`, "Access: one owner"). No server, pairing or Vaulthalla Cloud decides whether it may create, own or administer a vault.
- A paired server may host a Desktop vault **only as an opaque backing** (ciphertext, no usable keys), Desktop's choice per vault. No keyed mirrors of Desktop vaults: when a capability is what a server is for (a readable mirror, people working in a vault on a server, takeover, an S3 gateway, FUSE), the answer is "put that vault on a server", never a Desktop port.
- Keep the two spaces apart: *This Mac* (`App/Vaulthalla/Features/ThisMac`, `VHVaultKeys`/`VHVaultEngine`/`VHVault`) never depends on *Servers* (`VHNodes`, `VHTransport`, `VHContract`, `VHIdentity`, `VHFinder`...), and links nothing that spawns a process, imports Sparkle or AppKit, or reaches outside the app's container. `Tests/VHBoundaryTests` enforces it, and its exception lists stay empty. Modules both spaces build on (`VHReplica`, `VHPreview`, `VHCore`...) are shared and obey the same rule.
- Home (`App/Vaulthalla/Features/Home`, its rules in `VHHome`) is app-level composition: it may see both spaces, and no module of either links it. Keep its rules in `VHHome`, tested, and the view thin.
