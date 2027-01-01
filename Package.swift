// swift-tools-version: 6.2
// VaulthallaKit: everything in Vaulthalla Desktop that isn't a view. The Xcode app target (App/) links these
// libraries; `swift test` runs their tests without the app.

import PackageDescription

let strict: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "VaulthallaKit",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "VHCore", targets: ["VHCore"]),
        .library(name: "VHContract", targets: ["VHContract"]),
        .library(name: "VHTransport", targets: ["VHTransport"]),
        .library(name: "VHIdentity", targets: ["VHIdentity"]),
        .library(name: "VHNodes", targets: ["VHNodes"]),
        .library(name: "VHReports", targets: ["VHReports"]),
        .library(name: "VHOnePassword", targets: ["VHOnePassword"]),
        .library(name: "VHKeyBackup", targets: ["VHKeyBackup"]),
        .library(name: "VHRecovery", targets: ["VHRecovery"]),
        .library(name: "VHLockbox", targets: ["VHLockbox"]),
        .library(name: "VHKeykit", targets: ["VHKeykit"]),
        .library(name: "VHCloud", targets: ["VHCloud"]),
        .library(name: "VHMCP", targets: ["VHMCP"]),
        .library(name: "VHAgents", targets: ["VHAgents"]),
        .library(name: "VHReplica", targets: ["VHReplica"]),
        .library(name: "VHFinder", targets: ["VHFinder"]),
        .library(name: "VHVaultKeys", targets: ["VHVaultKeys"]),
        .library(name: "VHVaultEngine", targets: ["VHVaultEngine"]),
        .library(name: "VHVault", targets: ["VHVault"]),
        .library(name: "VHVaultAccess", targets: ["VHVaultAccess"]),
        .library(name: "VHAgentWire", targets: ["VHAgentWire"]),
        .library(name: "VHVaultAgents", targets: ["VHVaultAgents"]),
        .library(name: "VHAppLock", targets: ["VHAppLock"]),
        .library(name: "VHHome", targets: ["VHHome"]),
        .library(name: "VHPreview", targets: ["VHPreview"]),
        .library(name: "VHFlow", targets: ["VHFlow"]),
        .executable(name: "vaulthalla-mcp", targets: ["vaulthalla-mcp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.21.0"),
    ],
    targets: [
        .target(name: "VHCore", swiftSettings: strict),
        .target(name: "VHContract", dependencies: ["VHCore"], swiftSettings: strict),
        .target(name: "VHTransport", dependencies: ["VHCore", "VHContract"], swiftSettings: strict),
        // The preview contract in Swift (design/lite-node.md): the thumbnail sizes and the info sidebar's facts and size,
        // the same for a vault on a server and one this Mac holds. The mirror of vaulthalla-server's
        // core/include/preview/contract/, replaced in this one place once that contract is a shared C library. No
        // dependencies.
        .target(name: "VHPreview", swiftSettings: strict),
        .target(name: "VHOnePassword", dependencies: ["VHCore"], swiftSettings: strict),
        .target(
            name: "VHIdentity",
            dependencies: ["VHCore", .product(name: "X509", package: "swift-certificates")],
            swiftSettings: strict
        ),
        .target(
            name: "VHNodes",
            dependencies: [
                "VHCore", "VHContract", "VHTransport", "VHIdentity", "VHLockbox", "VHVaultKeys", "VHOnePassword", "VHPreview",
            ],
            swiftSettings: strict
        ),
        // Problem reports (design/mac-experience.md §8): the vh-report/1 document, redaction (vh-redact/1) and the
        // bundle a person can read before anything is sent. No dependencies: it handles only what it is given.
        .target(name: "VHReports", swiftSettings: strict),
        // Vaulthalla's recovery formats in Swift (CryptoKit): KEV1 envelopes, the recovery seed, uids and the recovery
        // kit, byte for byte the server's and Vaulthalla Cloud's (vectors.json, vendored in its tests). #49.
        .target(name: "VHRecovery", dependencies: ["VHCore"], swiftSettings: strict),
        // Lockbox, the device opener's pure half (vaulthalla-server design/core/lockbox.md): LBX1 envelopes, the
        // template and its builder, the decrypted payload, the client link and per-lockbox P-256 keys. No UI, no
        // transport; the app stores the keys through AccountItemStore.
        .target(name: "VHLockbox", dependencies: ["VHCore"], swiftSettings: strict),
        // vl-keykit's C API (static, built from the pinned source by tools/keykit/build-vlkeykit.sh; never committed).
        .binaryTarget(name: "VLKeykit", path: "build/vlkeykit/VLKeykit.xcframework"),
        // The account recovery key's formats (statements, chains, KAK1, holder proofs, labels, policies, codes) through
        // VLKeykit: Swift marshals, the library implements every format and construction.
        .target(name: "VHKeykit", dependencies: ["VHCore", "VLKeykit"], swiftSettings: strict),
        // Vaulthalla Cloud (optional): this Mac as a linked installation (VHC1-Ed25519 signed requests, its key in the
        // keychain) and the delivering side of a cloud restore: re-wrapping a vault's keys from a recovery kit.
        // The keychain items: the account's app-only group, and the group the app shares with the File Provider extension
        // for Desktop-held vaults (vault keys, the bucket key). No cloud client: the extension links it.
        .target(name: "VHVaultKeys", dependencies: ["VHCore"], swiftSettings: strict),
        .target(name: "VHCloud", dependencies: ["VHCore", "VHRecovery", "VHKeykit", "VHVaultKeys"], swiftSettings: strict),
        // Recovery keys (design/architecture.md §6): vault key backup to 1Password, change detection and restore.
        .target(
            name: "VHKeyBackup",
            dependencies: ["VHCore", "VHContract", "VHTransport", "VHNodes", "VHOnePassword"],
            swiftSettings: strict
        ),
        // The MCP bridge (design/architecture.md §5): the library, and the stdio helper the app embeds in Contents/Helpers.
        .target(
            name: "VHMCP",
            dependencies: ["VHCore", "VHContract", "VHTransport", "VHIdentity", "VHNodes", "VHAgentWire"],
            swiftSettings: strict
        ),
        // Adding the MCP bridge to AI apps (design/architecture.md §5, "Registration"): Claude Code and Codex through their
        // CLIs (argument arrays, never a shell), the Claude desktop app through an MCP Bundle.
        .target(name: "VHAgents", dependencies: ["VHCore"], swiftSettings: strict),
        // The File Provider replica seam without nodes (design/lite-node.md): what the extension asks of any vault's
        // replica (FinderReplica), its items, versions, errors, anchors, ranged-fetch extents and per-domain database,
        // and both kinds of domain identity. Both spaces build on it: VHFinder for a vault on a server, VHVaultEngine
        // for one this Mac holds. Without the FileProvider framework, so `swift test` covers it.
        .target(name: "VHReplica", dependencies: ["VHCore"], swiftSettings: strict),
        // Finder integration for vaults on a server (design/architecture.md §7, File Provider): the node half of the
        // replica (VaultReplica over the ws contract and the lanes, conflicts, pins, thumbnails), domain naming and
        // management, and the extension's readiness, on VHReplica's seam.
        .target(
            name: "VHFinder",
            dependencies: ["VHCore", "VHContract", "VHTransport", "VHIdentity", "VHNodes", "VHPreview", "VHReplica"],
            swiftSettings: strict
        ),
        // vl-vaultfmt's C API (the vault format and the engine for Desktop-held vaults; static, built from the pinned
        // source by tools/vaultfmt/build-vlvaultfmt.sh; never committed). It holds vl-vaultfmt alone: vl-keykit and
        // libcrypto are VLKeykit's, so every target linking it links VLKeykit too.
        .binaryTarget(name: "VLVaultfmt", path: "build/vlvaultfmt/VLVaultfmt.xcframework"),
        // Desktop-held vaults (design/desktop-vaults.md): the engine's C API in Swift (the bucket over S3 with SigV4, this
        // Mac's vault keys, the state file), the vault's lifecycle with the cloud, and the engine-backed Finder replica.
        // The engine, the S3 store and the engine-backed Finder replica, with no cloud client: what the File Provider
        // extension links (it reads keys from the shared group and never talks to the cloud).
        .target(
            name: "VHVaultEngine",
            dependencies: ["VHCore", "VHRecovery", "VHReplica", "VHPreview", "VHVaultKeys", "VLVaultfmt", "VLKeykit"],
            swiftSettings: strict
        ),
        // design/lite-node.md: VHVaultEngine and VHVault are this Mac's own vault space and never depend on the node
        // space (VHNodes, VHTransport, VHContract, VHIdentity, VHFinder...): Tests/VHBoundaryTests holds them to it.
        // VHVault: the lifecycle of this Mac's vaults over two protocols, a backing and a recovery custody, and Vaulthalla
        // Cloud's implementation of each (managed storage, the account recovery key), which the app composes in.
        .target(
            name: "VHVault",
            dependencies: ["VHVaultEngine", "VHVaultKeys", "VHCore", "VHRecovery", "VHKeykit", "VHCloud", "VHPreview"],
            swiftSettings: strict
        ),
        // vl-rbac's C API (static, built from the pinned source by tools/rbac/build-vlrbac.sh; never committed): the
        // server's vault permission rules (roles, path overrides, globs, the filesystem decision). It carries its own
        // copies of fmt and nlohmann/json, private to it: only vl_rbac_* is exported.
        .binaryTarget(name: "VLRbac", path: "build/vlrbac/VLRbac.xcframework"),
        // design/lite-node.md, "Access: one owner": what AI apps may do in the vaults this Mac holds. Roles (vl-rbac's
        // presets and the owner's custom roles), grants (app x vault, path overrides), their store in the app-only
        // keychain group, and every decision through vl-rbac's evaluator. This Mac's space: no node module, no process.
        .target(name: "VHVaultAccess", dependencies: ["VHCore", "VHVaultKeys", "VLRbac"], swiftSettings: strict),
        // vl-mcp's C API (static, built from the pinned source by tools/mcp/build-vlmcp.sh; never committed): the file
        // tools AI apps get (fs_list ... fs_delete), their definitions, argument checks and result shapes, the same as
        // vaulthalla-server's. It carries its own nlohmann/json, private to it: only vl_mcp_* is exported.
        .binaryTarget(name: "VLMcp", path: "build/vlmcp/VLMcp.xcframework"),
        // The local wire between the MCP bridge and the running app (design/lite-node.md, "Access: one owner", part B):
        // its messages and frames, the socket in the App Group container, and each side's check of the other's code
        // signature. Shared: the bridge (node space) and the app's service for this Mac's vaults both link it.
        .target(name: "VHAgentWire", dependencies: ["VHCore"], swiftSettings: strict),
        // AI apps' tools on this Mac's own vaults, in the app (part B): vl-mcp's flow (VLMcp) on a host of this Mac's,
        // every permission answer AIAppGrants' through vl-rbac's tree rules (VLRbac), every change done by the vault's
        // engine (the app's, or the File Provider extension's while Finder shows the vault). This Mac's space: no node
        // module, no process.
        .target(
            name: "VHVaultAgents",
            dependencies: ["VHCore", "VHAgentWire", "VHVaultAccess", "VHVaultEngine", "VHVault", "VLMcp", "VLRbac"],
            swiftSettings: strict
        ),
        // The identity gates on this Mac (Settings ▸ Security): the app lock's state machine, the sensitive views and the
        // AI-app pause, without AppKit or LocalAuthentication (the app supplies the check, the event monitor and the
        // Mac's events). No dependencies.
        .target(name: "VHAppLock", swiftSettings: strict),
        // The app's opening page (Home): what it shows from this Mac's own vaults and the paired servers' figures, and
        // what needs attention across both, and the live map of it (values for VHFlow). App-level composition (design/lite-node.md): it sees both spaces, and
        // nothing in either space links it. Asks nothing itself.
        .target(name: "VHHome", dependencies: ["VHCore", "VHCloud", "VHContract", "VHNodes", "VHVault", "VHFlow"], swiftSettings: strict),
        // The realm, drawn on the GPU (Metal, MetalKit, Metal Performance Shaders): this Mac, its servers, their vaults and
        // buckets as a live graph whose particles follow real figures, and the backdrop of page headers. It takes plain
        // values (FlowScene, HeaderArt) and knows nothing of either space; only the app links it. Shaders/ holds the
        // compiled Metal library when tools/flow/build-shaders.sh has made one (never committed); without it the shaders
        // are compiled at first use.
        .target(name: "VHFlow", dependencies: ["VHCore"], resources: [.copy("Shaders")], swiftSettings: strict),
        // Renders VHFlow's preview scenes offscreen to PNG and MP4 and measures its frames: judging it without the app.
        .executableTarget(name: "vhflow-render", dependencies: ["VHFlow"], swiftSettings: strict),
        // Not linked by anything: the app compiles this folder of its design system itself (a synchronized folder). It
        // is built here only so `swift test` can lay out the guard that keeps a page from setting the window's minimum
        // height (issue #156) with SwiftUI, the code the app runs, without launching the app.
        .target(name: "VHPageLayout", path: "App/Vaulthalla/DesignSystem/PageLayout", swiftSettings: strict),
        .executableTarget(
            name: "vaulthalla-mcp",
            dependencies: ["VHMCP", "VHCore", "VHNodes"],
            swiftSettings: strict
        ),
        .testTarget(name: "VHCoreTests", dependencies: ["VHCore"], swiftSettings: strict),
        .testTarget(name: "VHContractTests", dependencies: ["VHContract"], swiftSettings: strict),
        .testTarget(name: "VHCloudTests", dependencies: ["VHCloud", "VHRecovery", "VHCore", "VHKeykit", "VHVault"],
                    swiftSettings: strict),
        .testTarget(
            name: "VHKeykitTests",
            dependencies: ["VHKeykit", "VHCore", "VHRecovery"],
            resources: [.copy("Resources")],
            swiftSettings: strict
        ),
        .testTarget(
            name: "VHRecoveryTests",
            dependencies: ["VHRecovery", "VHCore"],
            resources: [.copy("Resources")],
            swiftSettings: strict
        ),
        .testTarget(
            name: "VHLockboxTests",
            dependencies: ["VHLockbox", "VHCore"],
            resources: [.copy("Resources")],
            swiftSettings: strict
        ),
        .testTarget(name: "VHTransportTests", dependencies: ["VHTransport"], swiftSettings: strict),
        .testTarget(name: "VHOnePasswordTests", dependencies: ["VHOnePassword", "VHCore"], swiftSettings: strict),
        .testTarget(
            name: "VHIdentityTests",
            dependencies: ["VHIdentity", .product(name: "X509", package: "swift-certificates")],
            swiftSettings: strict
        ),
        .testTarget(name: "VHReportsTests", dependencies: ["VHReports"], swiftSettings: strict),
        // The split between this Mac's vault space and the node space (design/lite-node.md), read from Package.swift and
        // the sources: no dependencies, it only reads files.
        .testTarget(name: "VHBoundaryTests", swiftSettings: strict),
        .testTarget(
            name: "VHNodesTests",
            dependencies: [
                "VHNodes", "VHCore", "VHContract", "VHTransport", "VHIdentity", "VHLockbox", "VHVaultKeys", "VHOnePassword",
                "VHPreview",
            ],
            resources: [.copy("Resources")],
            swiftSettings: strict
        ),
        .testTarget(
            name: "VHMCPTests",
            dependencies: ["VHMCP", "VHNodes", "VHCore", "VHContract", "VHTransport", "VHIdentity", "VHAgentWire"],
            swiftSettings: strict
        ),
        .testTarget(name: "VHAppLockTests", dependencies: ["VHAppLock"], swiftSettings: strict),
        .testTarget(
            name: "VHHomeTests",
            dependencies: ["VHHome", "VHFlow", "VHNodes", "VHVault", "VHCloud", "VHCore", "VHContract"],
            swiftSettings: strict
        ),
        .testTarget(name: "VHFlowTests", dependencies: ["VHFlow"], swiftSettings: strict),
        .testTarget(name: "VHPageLayoutTests", dependencies: ["VHPageLayout"], swiftSettings: strict),
        .testTarget(name: "VHAgentsTests", dependencies: ["VHAgents", "VHCore"], swiftSettings: strict),
        .testTarget(
            name: "VHKeyBackupTests",
            dependencies: ["VHKeyBackup", "VHNodes", "VHCore", "VHContract", "VHTransport"],
            swiftSettings: strict
        ),
        .testTarget(
            name: "VHFinderTests",
            dependencies: ["VHFinder", "VHReplica", "VHCore", "VHContract", "VHTransport", "VHIdentity", "VHNodes", "VHPreview"],
            swiftSettings: strict
        ),
        // VHVault's tests; VHVaultTests/Live runs only with VH_LIVE_S3 set (tools/vaultfmt/live-s3.sh).
        .testTarget(
            name: "VHVaultTests",
            dependencies: ["VHVault", "VHVaultEngine", "VHVaultKeys", "VHCloud", "VHCore", "VHRecovery", "VHKeykit", "VHReplica", "VHPreview"],
            swiftSettings: strict
        ),
        .testTarget(name: "VHVaultAccessTests", dependencies: ["VHVaultAccess", "VHCore", "VHVaultKeys"], swiftSettings: strict),
        .testTarget(name: "VHAgentWireTests", dependencies: ["VHAgentWire", "VHCore"], swiftSettings: strict),
        .testTarget(
            name: "VHVaultAgentsTests",
            dependencies: ["VHVaultAgents", "VHAgentWire", "VHVaultAccess", "VHVaultEngine", "VHVault", "VHVaultKeys", "VHCore",
                           "VHRecovery"],
            exclude: ["Fixtures"],  // read from the source tree
            swiftSettings: strict
        ),
        // Opt-in: runs only with VH_LIVE_NODE set, against a live daemon (design/interop-testing.md).
        .testTarget(
            name: "VHNodesLiveTests",
            dependencies: ["VHNodes", "VHCore", "VHContract", "VHTransport", "VHIdentity", "VHFinder", "VHReplica"],
            swiftSettings: strict
        ),
    ]
)
