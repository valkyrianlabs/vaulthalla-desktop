import SwiftUI
import VHContract
import VHCore
import VHNodes

// The Proxy Mirror between two linked servers: ticking it while they are linked, the other server's question, the speed limit,
// and the notification that somebody asks. What goes through a server for others, stopping one of those links and the quota
// are in its web console.

extension AppModel {
    /// Whether the node knows the Proxy Mirror at all.
    func knowsProxyMirror(_ id: NodeID) -> Bool {
        nodeProtocol(for: id)?.commands?.contains(WsCommand.peerProxySet.rawValue) == true
    }

    /// Another server's admin switched it on there and waits for the answer of this node.
    func proxyMirrorAsked(_ asked: ProxyMirrorAsked, on id: NodeID) {
        Task { await linkedServers.refresh() }
        let isOnScreen = NSApp.isActive && MainWindow.isVisible && showsAllNodes && allNodesPage == .overview
        guard let node = node(withID: id), !preferences.isMuted(id), !isOnScreen, fleet.settings.allows(.proxyMirror) else { return }
        for ask in asked.asks {
            NotificationHub.shared.post(id: "\(id.rawValue)|\(FleetNotice.proxyMirror.rawValue)|\(asked.peer)|\(ask.rawValue)",
                                        title: ask.question(from: asked.name),
                                        body: "This is about \(node.displayName). Answer it on All Nodes, under Linked servers.",
                                        sound: FleetNotice.proxyMirror.playsSound,
                                        category: NotificationHub.fleetCategory, route: .linkedServers(id))
        }
    }
}

/// A node's own public addresses, where it hands out links of others. `content` gets nil until it has said.
struct PublicAddresses<Content: View>: View {
    var node: NodeID
    @ViewBuilder var content: ([String]?) -> Content

    @Environment(AppModel.self) private var model

    var body: some View {
        if let queries = model.queries(for: node) {
            let options = queries.query(Ws.Share.Through.Options.self, .init())
            content(options.value?.servers.first { $0.nodeID == nil }?.addresses)
                .observing(options)
        } else {
            content(nil)
        }
    }
}

/// "Relay has no public address yet", and where to give it one.
private struct NoPublicAddress: View {
    var node: NodeID

    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(model.node(withID: node)?.displayName ?? "This server") has no public address yet.")
            if let page = model.nodeProtocol(for: node)?.consolePage("/settings#sharing") {
                Link("Set One in the Web Console", destination: page)
            }
        }
    }
}

/// Ticked while two servers are linked, so that nobody has to come back for it.
struct ProxyWhileLinking: View {
    struct Line: Identifiable {
        var title: String
        /// The node that would hand out links, when it is one of this Mac's: it needs a public address.
        var serving: NodeID?
        var isOn: Binding<Bool>

        var id: String { title }
    }

    var lines: [Line]
    var note: String

    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup("Proxy Mirror: let one of them hand out the other’s links", isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(lines) { line in
                    if let serving = line.serving {
                        PublicAddresses(node: serving) { addresses in
                            toggle(line, takes: addresses?.isEmpty != true)
                            if addresses?.isEmpty == true {
                                NoPublicAddress(node: serving)
                                    .font(.secondaryText)
                                    .foregroundStyle(.fgSubtle)
                            }
                        }
                    } else {
                        toggle(line, takes: true)
                    }
                }
                Text(note)
                    .font(.secondaryText)
                    .foregroundStyle(.fgSubtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.secondaryText)
        .foregroundStyle(.fgMuted)
        #if DEBUG
        // `-VHDebugLinkProxy YES`: unfolded, for a picture.
        .onAppear { if UserDefaults.standard.bool(forKey: "VHDebugLinkProxy") { isExpanded = true } }
        #endif
    }

    private func toggle(_ line: Line, takes: Bool) -> some View {
        Toggle(line.title, isOn: line.isOn)
            .disabled(!takes && !line.isOn.wrappedValue)
    }
}

extension ProxyWhileLinking {
    /// For one server that answers for itself; the other one's admin answers there.
    init(on node: NodeID, named own: String, with name: String, choice: Binding<ProxyMirror.Choice>) {
        self.init(lines: [
            Line(title: "\(name) may hand out \(own)’s links", serving: nil, isOn: choice.allow),
            Line(title: "\(own) hands out \(name)’s links", serving: node, isOn: choice.serve),
        ], note: "The one that hands links out passes the files on and keeps nothing, but whoever runs it could read them. "
            + "The other server has to agree. You can also change it later.")
    }
}

/// The other server's admin switched the Proxy Mirror on and waits for this one's answer.
struct ProxyMirrorQuestion: View {
    var ask: ProxyMirror.Direction
    var row: LinkedServer
    var node: Node
    var isWorking: Bool
    var answer: (Bool) -> Void

    var body: some View {
        Callout(tone: .info, systemImage: "arrow.triangle.turn.up.right.circle") {
            Text(ask.question(from: row.name)).fontWeight(.semibold)
            switch ask {
            case .allow:
                let hosts = (row.proxy?.addresses ?? []).map(ShareLinkPlaces.host).joined(separator: " or ")
                Text("Links and gifts you give to it open at \(hosts.isEmpty ? "its public address" : hosts), also for people who can’t reach \(node.displayName). The files stay on \(node.displayName) and pass through it. Whoever runs \(row.name) could read what passes, and nothing else.")
                    .foregroundStyle(.fgMuted)
                buttons(canAllow: true)
            case .serve:
                PublicAddresses(node: node.id) { addresses in
                    if addresses?.isEmpty == true {
                        NoPublicAddress(node: node.id)
                            .foregroundStyle(.fgMuted)
                    } else {
                        let hosts = (addresses ?? []).map(ShareLinkPlaces.host).joined(separator: " or ")
                        Text("Links and gifts from \(row.name) would open at \(hosts.isEmpty ? "\(node.displayName)’s public address" : hosts). The files pass through \(node.displayName), which keeps nothing of them, so it takes part of its bandwidth.")
                            .foregroundStyle(.fgMuted)
                    }
                    buttons(canAllow: addresses?.isEmpty != true)
                }
            }
        }
    }

    private func buttons(canAllow: Bool) -> some View {
        HStack(spacing: 8) {
            Button("Allow") { answer(true) }
                .disabled(!canAllow)
            Button("Not Now") { answer(false) }
        }
        .controlSize(.small)
        .disabled(isWorking)
    }
}

/// How fast a node sends through a linked server, for all downloads together.
struct ProxySpeedSheet: View {
    var node: Node
    var row: LinkedServer
    /// nil: no limit.
    var save: (Int64?) -> Void

    @State private var size: SizeEntry
    @Environment(\.dismiss) private var dismiss

    init(node: Node, row: LinkedServer, save: @escaping (Int64?) -> Void) {
        self.node = node
        self.row = row
        self.save = save
        var size = SizeEntry(bytes: row.proxy?.speed)
        if size.isEmpty { size.unit = .mb }
        _size = State(initialValue: size)
    }

    private var problem: String? {
        guard let bytes = size.bytes else { return "That isn’t a speed." }
        return bytes > 0 && bytes < ProxyMirror.slowest ? "The slowest limit is \(ByteSize.rate(Double(ProxyMirror.slowest)))." : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Speed through \(row.name)")
                .font(.groupTitle)
            Text("How fast \(node.displayName) sends through \(row.name), for all downloads together, so that the rest of its connection stays free. Running downloads follow at once.")
                .font(.secondaryText)
                .foregroundStyle(.fgMuted)
                .fixedSize(horizontal: false, vertical: true)
            SizeField(title: "At most, a second", size: $size, prompt: "No limit", onSubmit: submit)
            Text(problem ?? "Leave it empty for no limit.")
                .font(.secondaryText)
                .foregroundStyle(problem == nil ? Color.fgSubtle : StatusTone.warn.color)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(problem != nil)
            }
        }
        .padding(22)
        .frame(width: 440)
    }

    private func submit() {
        guard problem == nil, let bytes = size.bytes else { return }
        if size.differs(from: SizeEntry(bytes: row.proxy?.speed)) { save(bytes > 0 ? bytes : nil) }
        dismiss()
    }
}
