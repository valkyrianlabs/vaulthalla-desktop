extension FlowScene {
    private static let mac = FlowNode(id: "mac", name: "This Mac", detail: "2 vaults", kind: .thisMac)

    /// Everything connected, nothing moving but one small sync.
    public static let previewCalm = FlowScene(
        nodes: [
            mac,
            FlowNode(id: "northstar", name: "Northstar", detail: "1.10 TB", kind: .server),
            FlowNode(id: "studio", name: "Studio", detail: "6.44 GB", kind: .server),
            FlowNode(id: "atlas", name: "Atlas", detail: "62.4 GB", kind: .server),
            FlowNode(id: "ns-archive", name: "Archive", detail: "812 GB", kind: .vault, home: "northstar"),
            FlowNode(id: "ns-photos", name: "Photos", detail: "214 GB", kind: .vault, home: "northstar"),
            FlowNode(id: "ns-family", name: "Family tapes", detail: "96 GB", kind: .vault, home: "northstar"),
            FlowNode(id: "ns-more", name: "15 more vaults", kind: .vault, state: .idle, home: "northstar", count: 15),
            FlowNode(id: "st-design", name: "Design", detail: "5.1 GB", kind: .vault, home: "studio"),
            FlowNode(id: "st-notes", name: "Notes", detail: "38 MB", kind: .vault, state: .idle, home: "studio"),
            FlowNode(id: "at-backups", name: "Backups", detail: "48 GB", kind: .vault, home: "atlas"),
            FlowNode(id: "at-sites", name: "Sites", detail: "14.4 GB", kind: .vault, home: "atlas"),
            FlowNode(id: "own-documents", name: "Documents", detail: "2.8 GB", kind: .vault, home: "mac"),
            FlowNode(id: "own-ledger", name: "Ledger", detail: "310 MB", kind: .vault, state: .idle, home: "mac"),
            FlowNode(id: "b2-archive", name: "vh-archive", detail: "Backblaze B2", kind: .bucket),
            FlowNode(id: "aws-photos", name: "photos-east", detail: "Amazon S3", kind: .bucket),
            FlowNode(id: "r2-design", name: "design-assets", detail: "Cloudflare R2", kind: .bucket),
            FlowNode(id: "b2-backups", name: "atlas-backups", detail: "Backblaze B2", kind: .bucket),
            FlowNode(id: "cloud", name: "Vaulthalla Cloud", detail: "Encrypted", kind: .bucket),
        ],
        links: [
            FlowLink(from: "mac", to: "northstar"),
            FlowLink(from: "mac", to: "studio"),
            FlowLink(from: "mac", to: "atlas"),
            FlowLink(from: "ns-archive", to: "b2-archive"),
            FlowLink(from: "ns-family", to: "b2-archive"),
            FlowLink(from: "ns-photos", to: "aws-photos", flows: [.init(.syncing, bytesPerSecond: 240_000)]),
            FlowLink(from: "st-design", to: "r2-design"),
            FlowLink(from: "at-backups", to: "b2-backups"),
            FlowLink(from: "own-documents", to: "cloud"),
        ])

    /// Several transfers at once, each kind of activity among them.
    public static let previewBusy: FlowScene = {
        var scene = previewCalm
        scene.set("mac→northstar", [.init(.uploading, bytesPerSecond: 86_000_000), .init(.downloading, bytesPerSecond: 9_400_000)])
        scene.set("mac→studio", [.init(.downloading, bytesPerSecond: 31_000_000)])
        scene.set("ns-archive→b2-archive", [.init(.uploading, bytesPerSecond: 64_000_000)])
        scene.set("ns-photos→aws-photos", [.init(.syncing, bytesPerSecond: 12_500_000)])
        scene.set("st-design→r2-design", [.init(.syncing, bytesPerSecond: 2_300_000)])
        scene.set("at-backups→b2-backups", [.init(.uploading, bytesPerSecond: 640_000)])
        scene.set("own-documents→cloud", [.init(.uploading, bytesPerSecond: 4_800_000)])
        scene.links.append(FlowLink(from: "northstar", to: "atlas", flows: [.init(.mirroring, bytesPerSecond: 42_000_000)]))
        return scene
    }()

    /// A stalled upload, a failing sync, a warning and a server that is offline, while one transfer still runs.
    public static let previewTrouble: FlowScene = {
        var scene = previewCalm
        scene.set("mac→northstar", [.init(.uploading, bytesPerSecond: 22_000_000)])
        scene.set("ns-photos→aws-photos", [])
        scene.update(link: "ns-archive→b2-archive") { $0.state = .stalled; $0.waiting = 148; $0.note = "Stalled 4 min" }
        scene.update(link: "st-design→r2-design") { $0.state = .failing; $0.note = "Access denied" }
        scene.update(node: "ns-archive") { $0.state = .warning; $0.detail = "148 files waiting" }
        scene.update(node: "st-design") { $0.state = .error; $0.detail = "Sync failed 3 times" }
        scene.update(node: "studio") { $0.state = .warning; $0.detail = "1 warning" }
        for id in ["atlas", "at-backups", "at-sites"] { scene.update(node: id) { $0.state = .offline } }
        scene.update(node: "atlas") { $0.detail = "Offline since 14:02" }
        scene.update(link: "mac→atlas") { $0.state = .down }
        scene.update(link: "at-backups→b2-backups") { $0.state = .down }
        return scene
    }()

    private mutating func set(_ id: String, _ flows: [FlowLink.Flow]) { update(link: id) { $0.flows = flows } }

    private mutating func update(link id: String, _ change: (inout FlowLink) -> Void) {
        if let i = links.firstIndex(where: { $0.id == id }) { change(&links[i]) }
    }

    private mutating func update(node id: String, _ change: (inout FlowNode) -> Void) {
        if let i = nodes.firstIndex(where: { $0.id == id }) { change(&nodes[i]) }
    }
}
