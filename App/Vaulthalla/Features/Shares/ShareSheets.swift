import SwiftUI
import VHContract
import VHCore
import VHNodes

/// The one form for a link, as in the web console (web/src/features/shares/LinkForm.tsx): a new one, or one that exists
/// being changed. What people get, who can open it, until when, how many downloads, and through which server. The node
/// checks every permission and refuses with its own words; a link's address comes back once.
struct ShareLinkSheet: View {
    enum Purpose {
        /// A new link; `nil`: the file or folder is picked in the form.
        case new(ShareLinkDraft.Item?, vaultID: Int64?)
        case change(ShareRow)
    }

    var node: Node
    var queries: NodeQueries
    var purpose: Purpose
    var onCreated: (WsModel.ShareLink, IssuedLink) -> Void

    @State private var vaultID: Int64?
    @State private var folder = "/"
    @State private var item: ShareLinkDraft.Item?
    @State private var draft: ShareLinkDraft?
    @State private var typing = ""
    @State private var showsOptions = false
    @State private var created: (share: WsModel.ShareLink, link: IssuedLink)?
    @State private var create: NodeMutation<Ws.Share.Link.Create>
    @State private var update: NodeMutation<Ws.Share.Link.Update>
    @Environment(\.dismiss) private var dismiss

    init(node: Node, queries: NodeQueries, purpose: Purpose,
         onCreated: @escaping (WsModel.ShareLink, IssuedLink) -> Void = { _, _ in }) {
        self.node = node
        self.queries = queries
        self.purpose = purpose
        self.onCreated = onCreated
        switch purpose {
        case .new(let item, let vaultID):
            _item = State(initialValue: item)
            _vaultID = State(initialValue: item?.vaultID ?? vaultID)
        case .change(let row):
            _vaultID = State(initialValue: row.share.vaultID)
            _draft = State(initialValue: ShareLinkDraft(changing: row.share))
        }
        _create = State(initialValue: NodeMutation(Ws.Share.Link.Create.self, on: queries, invalidating: ["share.link"]))
        _update = State(initialValue: NodeMutation(Ws.Share.Link.Update.self, on: queries, invalidating: ["share.link"]))
    }

    private var policyQuery: NodeQuery<Ws.Settings.Policy.Get> { queries.query(Ws.Settings.Policy.Get.self) }
    private var throughQuery: NodeQuery<Ws.Share.Through.Options> {
        queries.query(Ws.Share.Through.Options.self, .init(vaultID: vaultID.map { .value($0) }))
    }
    /// Where the link can open; nil while the node hasn't said, and for one that doesn't say.
    private var places: ShareLinkPlaces? {
        throughQuery.value.map { .init($0, nodeName: node.displayName, current: row?.share.through) }
    }
    private var policy: SharingPolicy { SharingPolicy(policyQuery.value?.policy.sharing) }
    private var row: ShareRow? { if case .change(let row) = purpose { row } else { nil } }
    private var picksItem: Bool { if case .new(nil, _) = purpose { true } else { false } }
    private var isDirectory: Bool { row?.isDirectory ?? item?.isDirectory ?? true }
    private var abilities: ShareLinkDraft.Abilities { .init(queries.nodeProtocol) }
    private var isRunning: Bool { create.isRunning || update.isRunning }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let created {
                done(created.share, created.link)
            } else if row == nil && policy.loaded && policy.modes.isEmpty {
                sharingIsOff
            } else {
                form
            }
        }
        .frame(width: 600)
        .observing(policyQuery)
        .serverConfirmation(create, title: "Create the link?", confirmLabel: "Create")
        .serverConfirmation(update, title: "Save the change?", confirmLabel: "Save")
        .interactiveDismissDisabled(isRunning)
    }

    private var title: String {
        if let row { return "Change the link to “\(row.title)”" }
        return item.map { "Share “\($0.name)”" } ?? "New Share Link"
    }

    private var sharingIsOff: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.groupTitle)
            Callout(tone: .warn, systemImage: "link.badge.plus") {
                Text(policy.notice ?? "Sharing is turned off on this node.")
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
    }

    // MARK: Form

    private var form: some View {
        let roles = queries.query(Ws.Roles.Vault.List.self)
        let options = throughQuery
        let settled = options.value != nil || options.error != nil
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.groupTitle)
                    .lineLimit(1)
                if let row {
                    Text(row.place)
                        .font(.secondaryCode)
                        .foregroundStyle(.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("It stays the same link, so nobody needs a new one, unless you let it open at another address.")
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                }
            }
            .padding([.horizontal, .top], 22)

            Form {
                if picksItem { itemSection }
                if let draft = Binding($draft) {
                    fields(draft, roles: roles)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(minHeight: 200, idealHeight: 560)

            MutationError(error: create.error ?? update.error)
                .padding(.horizontal, 20)

            HStack(spacing: 10) {
                if isRunning { ProgressView().controlSize(.small) }
                if let missing = readyDraft?.missing, draft?.named == true {
                    Text(missing)
                        .font(.secondaryText)
                        .foregroundStyle(.fgSubtle)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(row == nil ? "Create Link" : "Save") {
                    Task { await submit(roles: roles.value?.roles) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!ready(roles: roles.value?.roles))
            }
            .padding(20)
        }
        .observing(roles)
        .observing(options)
        // The first look at the linked servers decides what a new link starts as, so a form for a known item waits for it.
        .task(id: settled) { if settled { startDraft() } }
        .onChange(of: item) { old, new in
            guard let new else { return }
            guard var next = draft else { return startDraft() }
            // What was chosen stays; what came with the item before goes with it.
            if next.trimmedLabel.isEmpty || next.label == old?.name { next.label = new.name }
            if old?.isDirectory != new.isDirectory {
                next.gives = ShareLinkDraft(for: new, starting: next.place, expires: nil).gives
            }
            draft = next
        }
    }

    private func startDraft() {
        guard draft == nil, let item else { return }
        let start = places?.start(last: SharePlaceMemory.last(on: node.id)) ?? .init()
        draft = ShareLinkDraft(for: item, starting: start, named: policy.modes.first == .emailValidated,
                               expires: ShareLinkEnd.suggested())
    }

    private var itemSection: some View {
        let list = queries.query(Ws.Storage.Vault.List.self)
        let vaults = (list.value?.vaults ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return Section("What to share") {
            Picker("Vault", selection: $vaultID) {
                if vaults.isEmpty { Text("No vaults").tag(Int64?.none) }
                ForEach(vaults, id: \.id) { vault in
                    Text(vault.name).tag(Int64?.some(vault.id))
                }
            }
            .onChange(of: vaultID) {
                folder = "/"
                item = nil
            }
            if let vaultID {
                ShareTargetBrowser(queries: queries, vaultID: vaultID, folder: $folder, target: $item)
            }
        }
        .observing(list)
        .task(id: vaults.map(\.id)) {
            if vaultID == nil || !vaults.contains(where: { $0.id == vaultID }) { vaultID = vaults.first?.id }
        }
    }

    @ViewBuilder
    private func fields(_ draft: Binding<ShareLinkDraft>, roles: NodeQuery<Ws.Roles.Vault.List>) -> some View {
        let value = draft.wrappedValue
        Section("What do they get?") {
            Picker("What do they get?", selection: draft.gives) {
                ForEach(ShareGives.allCases.filter { isDirectory || !$0.foldersOnly }) { gives in
                    ChoiceLabel(title: gives.title(isDirectory: isDirectory), summary: gives.summary(isDirectory: isDirectory),
                                systemImage: gives.systemImage)
                        .tag(gives)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
        }

        Section("Who can open it?") {
            Picker("Who can open it?", selection: draft.named) {
                if modes(value).contains(.public) {
                    ChoiceLabel(title: "Anyone with the link", summary: "Whoever has it can open it, also when somebody passes it on.",
                                systemImage: "link")
                        .tag(false)
                }
                if modes(value).contains(.emailValidated) {
                    ChoiceLabel(title: "Only people I name", summary: "One person or several. Each gets a one-time code by email.",
                                systemImage: "envelope")
                        .tag(true)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if value.named {
                RecipientsField(emails: draft.emails, typing: $typing)
                if value.keepsUnnamed { keptPeople(value) }
            }
        }

        Section {
            Toggle("Expires", isOn: draft.expires.isSet(ShareLinkEnd.suggested()))
            if value.expires != nil {
                DatePicker("Stops working", selection: draft.expires.or(ShareLinkEnd.suggested()))
            }
            if value.gives != .upload {
                Toggle("Limit the number of downloads", isOn: draft.maxDownloads.isSet(max(10, (row?.share.downloadCount ?? 0) + 1)))
                if value.maxDownloads != nil {
                    Stepper(value: draft.maxDownloads.or(10), in: 1...1_000_000) {
                        TextField("Downloads", value: draft.maxDownloads.or(10), format: .number)
                    }
                    if let used = row?.share.downloadCount, used > 0 {
                        Text("\(used.formatted()) used so far.")
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                    }
                }
            }
        }

        // Nothing is claimed about the address while the node hasn't said.
        if abilities.addresses, let places {
            ShareThroughSection(places: places, place: draft.place, gives: value.gives, bytes: value.bytes(of: item),
                                moves: readyDraft?.moves == true,
                                problem: readyDraft?.moves == true ? nil : row?.share.through?.message, queries: queries)
        }

        if abilities.downloads && value.gives != .upload {
            Section {
                Toggle("Tell me when it was downloaded, or when a download stops halfway", isOn: draft.tellMe)
            }
        }

        Section {
            DisclosureGroup("More options", isExpanded: $showsOptions) {
                TextField("Name on the page", text: draft.label)
                TextField("Note for yourself", text: draft.note, axis: .vertical)
                    .lineLimit(1...4)
                rolePicker(draft, roles: roles)
            }
        } footer: {
            Text("When somebody opens it: \(value.gives.whatTheySee(named: value.named, isDirectory: isDirectory))")
                .font(.secondaryText)
                .foregroundStyle(.fgMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func rolePicker(_ draft: Binding<ShareLinkDraft>, roles: NodeQuery<Ws.Roles.Vault.List>) -> some View {
        switch roles.state {
        case .loaded(let value, _):
            Picker("Role", selection: draft.roleID) {
                Text("Fits what you chose (\(Format.words(draft.wrappedValue.gives.roleName)))").tag(Int64?.none)
                ForEach(value.roles, id: \.id) { role in
                    Text(Format.words(role.name)).tag(Int64?.some(role.id))
                }
            }
            Text("Another one can allow less. You need every permission it grants.")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
        case .failed(let error):
            InlineProblem(error: error, subject: "the vault roles; the one that fits is used")
        case .idle, .loading:
            ProgressView().controlSize(.small)
        }
    }

    private func keptPeople(_ draft: ShareLinkDraft) -> some View {
        let who = switch draft.unnamed {
        case nil: "The people you named before"
        case 1: "One person on this older link"
        case let count?: "\(count.formatted()) people on this older link"
        }
        let why = draft.unnamed == nil ? "This node doesn’t say who they are" : "Their addresses weren’t kept"
        return Text("\(who) can open it too. \(why), so changing this list takes them off it.")
            .font(.secondaryText)
            .foregroundStyle(.fgSubtle)
    }

    /// The kinds the policy allows, and the link's own: it may stay what it is.
    private func modes(_ draft: ShareLinkDraft) -> [Ws.Share.Link.Create.Payload.AccessMode] {
        guard let current = row.flatMap({ Ws.Share.Link.Create.Payload.AccessMode(rawValue: $0.share.accessMode) }),
              !policy.modes.contains(current) else { return policy.modes }
        return policy.modes + [current]
    }

    // MARK: Sending

    /// The draft with the address still being typed, at the place the form shows as selected.
    private var readyDraft: ShareLinkDraft? {
        guard var draft else { return nil }
        if let places { draft.place = places.resolved(draft.place) }
        if draft.named { draft.emails = ShareRecipients.adding(ShareRecipients.read(typing).emails, to: draft.emails) }
        return draft
    }

    private func ready(roles: [WsModel.VaultRole]?) -> Bool {
        guard let draft = readyDraft, !isRunning, draft.missing == nil else { return false }
        if row != nil { return draft.changing(roles: roles, on: abilities) != nil }
        return item != nil && modes(draft).contains(draft.named ? .emailValidated : .public)
    }

    private func submit(roles: [WsModel.VaultRole]?) async {
        guard let draft = readyDraft else { return }
        if row != nil {
            guard let payload = draft.changing(roles: roles, on: abilities) else { return }
            guard let response = await update.run(payload) else { return }
            // Moved: it's a new link, whose address is shown once.
            guard let link = await queries.issuedLink(response, on: node.id) else { return dismiss() }
            created = (response.share, link)
            onCreated(response.share, link)
            return
        }
        guard let item, let response = await create.run(draft.creating(item, roles: roles, on: abilities)) else { return }
        if places?.hasChoice == true { SharePlaceMemory.remember(draft.place, on: node.id) }
        let link = await queries.issuedLink(response, on: node.id)
        created = (response.share, link)
        onCreated(response.share, link)
    }

    // MARK: Done

    private func done(_ share: WsModel.ShareLink, _ link: IssuedLink) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            IssuedLinkPanel(title: ShareRow.title(of: share), link: link, node: node, queries: queries)
            HStack {
                Spacer()
                if row == nil {
                    Button("Create Another") {
                        created = nil
                        draft = nil
                        typing = ""
                        create.reset()
                    }
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
    }
}

/// A choice with the sentence that says what it means.
private struct ChoiceLabel: View {
    var title: String
    var summary: String
    var systemImage: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Label(title, systemImage: systemImage)
            Text(summary)
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
        }
        .padding(.vertical, 2)
    }
}

/// The people a link is for: type or paste one address or many, take each off again.
struct RecipientsField: View {
    @Binding var emails: [String]
    @Binding var typing: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Their email addresses", text: $typing,
                      prompt: Text(emails.isEmpty ? "alex@example.com, sam@example.com" : "Add another"))
                .onSubmit { take(everything: true) }
                .onChange(of: typing) { if typing.contains(where: { ",; \n".contains($0) }) { take(everything: false) } }
            if !emails.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(emails, id: \.self) { email in
                        HStack(spacing: 4) {
                            Text(email)
                            Button {
                                emails.removeAll { $0 == email }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.fgSubtle)
                            .accessibilityLabel("Remove \(email)")
                        }
                        .font(.secondaryText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.surface2, in: Capsule())
                        .overlay { Capsule().strokeBorder(.line) }
                    }
                }
            }
            Text("You can paste several at once. They all get the same link.")
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
        }
    }

    /// Moves the finished addresses to the list. While somebody types, only what a comma or a space ended counts.
    private func take(everything: Bool) {
        let ended = everything || typing.last.map { ",; \n".contains($0) } == true
        let (found, rest) = ShareRecipients.read(typing)
        let done = ended ? found : found.filter { email in !typing.lowercased().hasSuffix(email) }
        emails = ShareRecipients.adding(done, to: emails)
        let left = rest + found.filter { !done.contains($0) }
        let text = left.joined(separator: " ")
        if text != typing.trimmingCharacters(in: .whitespacesAndNewlines) || ended && rest.isEmpty { typing = text }
    }
}

/// Through which server people open the link, and whether that works, as the node itself checked.
struct ShareThroughSection: View {
    var places: ShareLinkPlaces
    @Binding var place: ShareLinkPlaces.Place
    var gives: ShareGives
    /// What one download of it takes, where that is known.
    var bytes: Int64?
    /// An existing link that opens somewhere else from now on, which makes it a new one.
    var moves: Bool
    /// Why an existing link doesn't open where it is, in the node's words.
    var problem: String?
    var queries: NodeQueries

    @State private var allow: NodeMutation<Ws.Peer.Proxy.Set>

    init(places: ShareLinkPlaces, place: Binding<ShareLinkPlaces.Place>, gives: ShareGives, bytes: Int64?, moves: Bool,
         problem: String?, queries: NodeQueries) {
        self.places = places
        _place = place
        self.gives = gives
        self.bytes = bytes
        self.moves = moves
        self.problem = problem
        self.queries = queries
        _allow = State(initialValue: NodeMutation(Ws.Peer.Proxy.Set.self, on: queries, invalidating: ["share.through", "share.link"]))
    }

    private var selected: ShareLinkPlaces.Place { places.resolved(place) }

    /// The room for links at the linked server that is picked, where a download can be too big for it.
    private var room: NodeQuery<Ws.Share.Through.Room>? {
        guard bytes != nil, let serverID = selected.serverID else { return nil }
        return queries.query(Ws.Share.Through.Room.self, .init(nodeID: serverID))
    }

    /// Only a warning: a quota can be raised, and room comes back. Without an answer nothing is said: that server may be away.
    private var noRoom: String? {
        guard let bytes, let room, let server = places.server(of: selected) else { return nil }
        return ShareQuotaText.warning(bytes: bytes, quota: room.value?.quota, server: server.name)
    }

    var body: some View {
        Section {
            if places.hasChoice {
                Picker("Share through", selection: Binding(get: { selected }, set: { place = $0 })) {
                    ForEach(places.servers) { server in
                        Section(server.name) {
                            ForEach(server.places, id: \.self) { place in
                                Text(line(place, of: server))
                                    .tag(place)
                                    .selectionDisabled(!places.isOpen(place))
                            }
                        }
                    }
                }
                .task(id: room.map(ObjectIdentifier.init)) { await room?.observe() }
            } else {
                LabeledContent("Opens at", value: ShareLinkPlaces.title(selected))
            }
            if moves {
                Label("It gets a new link, which you send again. The one people have now stops working as soon as you save.",
                      systemImage: "exclamationmark.triangle")
                    .font(.secondaryText)
                    .foregroundStyle(StatusTone.warn.color)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.secondaryText)
                    .foregroundStyle(StatusTone.warn.color)
            } else {
                ShareAddressCheck(place: selected, queries: queries)
            }
            if let noRoom {
                Label(noRoom, systemImage: "exclamationmark.triangle")
                    .font(.secondaryText)
                    .foregroundStyle(StatusTone.warn.color)
            }
            ForEach(places.servers.filter(\.canAllow)) { server in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(server.message ?? "\(server.name) may not hand out this node’s links yet.")
                        .font(.secondaryText)
                        .foregroundStyle(.fgMuted)
                    Spacer(minLength: 0)
                    Button("Allow It") {
                        guard let peer = server.peerID else { return }
                        Task { await allow.run(.init(peer: String(peer), allow: .value(true))) }
                    }
                    .controlSize(.small)
                    .disabled(allow.isRunning)
                    .help("\(server.name) may hand out the links that are given to it. Whoever runs it could read what passes. It has to agree, too.")
                }
            }
            MutationError(error: allow.error)
        } footer: {
            if let note {
                Text(note)
                    .foregroundStyle(.fgSubtle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func line(_ place: ShareLinkPlaces.Place, of server: ShareLinkPlaces.Server) -> String {
        guard let why = server.unavailable else { return ShareLinkPlaces.title(place) }
        return place.address.map { "\(ShareLinkPlaces.host($0)) (\(why.lowercasedFirst))" } ?? why
    }

    private var note: String? {
        guard let server = places.server(of: selected), server.serverID != nil else { return nil }
        let files = gives == .upload ? "The files come to this node as they are sent" : "The files come from here while they are downloaded"
        return "\(server.name) hands the link out and keeps nothing. \(files), so this node has to be on, and whoever runs \(server.name) could read them."
    }
}

/// What the node found when it asked the address over the internet. Said before a link is copied.
struct ShareAddressCheck: View {
    private typealias State = Ws.Share.Address.Check.Response.State

    var place: ShareLinkPlaces.Place
    var queries: NodeQueries

    var body: some View {
        let check = queries.query(Ws.Share.Address.Check.self, .init(nodeID: place.serverID.map { .value($0) } ?? .null,
                                                                     address: place.address.map { .value($0) } ?? .null))
        Group {
            switch check.state {
            case .idle, .loading:
                Label("Checking that links open there…", systemImage: "hourglass")
                    .foregroundStyle(.fgSubtle)
            case .failed:
                // An older or busy node: the link is as good as it was, and nothing is claimed about it.
                EmptyView()
            case .loaded(let answer, _):
                found(answer, again: { Task { await check.refresh() } })
            }
        }
        .font(.secondaryText)
        .observing(check)
    }

    @ViewBuilder
    private func found(_ answer: Ws.Share.Address.Check.Response, again: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            switch answer.state {
            case State.opens:
                Label(answer.message, systemImage: "checkmark.circle")
                    .foregroundStyle(StatusTone.ok.color)
            case State.noAddress:
                Label("This node has no public address yet, so the link may only work in its own network.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(StatusTone.warn.color)
                Spacer(minLength: 0)
                if let page = queries.nodeProtocol?.consolePage("/settings#sharing") {
                    Link("Set One in the Web Console", destination: page)
                }
            default:
                let unsure = answer.state == State.opensInside || answer.state == State.noAnswer
                Label(answer.message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(unsure ? Color.fgMuted : StatusTone.warn.color)
                Spacer(minLength: 0)
                Button("Check Again", action: again)
                    .buttonStyle(.link)
            }
        }
    }
}

/// The place the last link was given on each node: the next one starts there.
enum SharePlaceMemory {
    private static func key(_ node: NodeID) -> String { "shares.through.\(node.rawValue)" }

    static func last(on node: NodeID) -> ShareLinkPlaces.Place? {
        UserDefaults.standard.string(forKey: key(node)).map(ShareLinkPlaces.Place.init(stored:))
    }

    static func remember(_ place: ShareLinkPlaces.Place, on node: NodeID) {
        UserDefaults.standard.set(place.stored, forKey: key(node))
    }
}

private extension Binding {
    /// Whether an optional has a value; switched on, it gets `initial`.
    func isSet<Wrapped: Sendable>(_ initial: @autoclosure @escaping () -> Wrapped) -> Binding<Bool> where Value == Wrapped? {
        Binding<Bool>(get: { wrappedValue != nil }, set: { wrappedValue = $0 ? wrappedValue ?? initial() : nil })
    }

    func or<Wrapped: Sendable>(_ fallback: @autoclosure @escaping () -> Wrapped) -> Binding<Wrapped> where Value == Wrapped? {
        Binding<Wrapped>(get: { wrappedValue ?? fallback() }, set: { wrappedValue = $0 })
    }
}

private extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
