import SwiftUI
import VHContract
import VHCore
import VHNodes

/// Cost ▸ Price Catalog (server #547): where this node may get storage prices from (`pricing.source.get`, changed with
/// `pricing.source.set` by super admins), whether pricing is administratively disabled, and the catalog's plain state
/// (`pricing.status`). The words are the web console's Settings ▸ Price catalog. A node without these commands has no
/// such tab (``PricingSourceLookup/unsupported``).
struct PriceCatalogView: View {
    var queries: NodeQueries
    var lookup: PricingSourceLookup

    @State private var draft: PricingChoice?
    @State private var set: NodeMutation<Ws.Pricing.Source.Set>
    private let status: NodeQuery<Ws.Pricing.Status>
    private let session: NodeQuery<Ws.Auth.IsAuthenticated>

    init(queries: NodeQueries, lookup: PricingSourceLookup) {
        self.queries = queries
        self.lookup = lookup
        status = queries.query(Ws.Pricing.Status.self)
        session = queries.query(Ws.Auth.IsAuthenticated.self)
        _set = State(initialValue: NodeMutation(Ws.Pricing.Source.Set.self, on: queries,
                                                invalidating: ["pricing", "settings", "stats.pricing"]))
    }

    /// Only a super admin may choose (the daemon refuses anyone else, and its refusal is shown as it is worded).
    private var maySet: Bool {
        session.value?.user.map { AccessActor($0).isSuperAdmin } == true
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.stackSpacing + 8) {
                Panel(title: "Pricing source", subtitle: PricingSourceCopy.legend) {
                    source
                }
                Panel(title: "Catalog state") {
                    catalog
                }
            }
            .padding(.horizontal, Theme.pagePadding)
            .padding(.bottom, Theme.pagePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .observing(status, polling: .seconds(60))
        .observing(session)
    }

    // MARK: Source

    @ViewBuilder
    private var source: some View {
        switch lookup {
        case .pending, .unsupported:
            ProgressView().controlSize(.small)
        case .unavailable(let error):
            InlineProblem(error: error, subject: "the pricing source")
        case .known(let facts):
            VStack(alignment: .leading, spacing: 12) {
                if !facts.decided {
                    Callout(tone: .warn, systemImage: "exclamationmark.triangle") {
                        Text(PricingSourceCopy.undecided)
                    }
                }
                if facts.disabled {
                    Callout(tone: .info, systemImage: "pause.circle") {
                        Text(PricingSourceCopy.disabled)
                    }
                }
                if maySet {
                    chooser(facts)
                } else {
                    DefinitionList(items: [("Source", facts.label)])
                    Text("Only a super admin can choose the pricing source.")
                        .font(.caption)
                        .foregroundStyle(.fgSubtle)
                }
                Text(PricingSourceCopy.noBudgets)
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
            }
        }
    }

    @ViewBuilder
    private func chooser(_ facts: PricingSourceFacts) -> some View {
        let selected = draft ?? facts.preselected
        let current = facts.policy.choice
        Picker(PricingSourceCopy.legend, selection: Binding(get: { selected }, set: { draft = $0 })) {
            ForEach(PricingChoice.allCases) { choice in
                VStack(alignment: .leading, spacing: 2) {
                    Text(choice.title)
                    Text(choice.hint)
                        .font(.caption)
                        .foregroundStyle(.fgSubtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .tag(choice)
            }
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
        .disabled(set.isRunning)

        if selected != current {
            HStack(spacing: 10) {
                Button(current == nil ? "Choose This Source" : "Change the Source") {
                    Task {
                        if await set.run(.init(policy: selected.setPolicy)) != nil { draft = nil }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(set.isRunning)
                if set.isRunning { ProgressView().controlSize(.small) }
            }
        }
        MutationError(error: set.error)
    }

    // MARK: Catalog

    @ViewBuilder
    private var catalog: some View {
        switch status.state {
        case .idle, .loading:
            ProgressView().controlSize(.small)
        case .failed(let error):
            // Unknown stays unknown: never "current", never a zero.
            VStack(alignment: .leading, spacing: 8) {
                StatusBadge(label: "unknown", tone: .unknown)
                InlineProblem(error: error, subject: "the price catalog's state")
            }
        case .loaded(let value, _):
            CatalogFacts(facts: PricingCatalogFacts(value.status))
        }
    }
}

/// The state with its reason, the administrative switch, the active catalog and each provider's last price check.
private struct CatalogFacts: View {
    var facts: PricingCatalogFacts

    private var tone: StatusTone {
        switch facts.state {
        case .current: .ok
        case .stale, .unavailable: .warn
        case .unknown: .unknown
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                StatusBadge(label: facts.stateWord, tone: tone)
                Text(facts.line)
                    .font(.callout)
                    .foregroundStyle(.fgMuted)
                    .textSelection(.enabled)
            }
            if facts.disabled {
                Text(PricingSourceCopy.disabled)
                    .font(.caption)
                    .foregroundStyle(.fgSubtle)
            }
            if let catalog = facts.activeCatalog {
                DefinitionList(items: items(catalog), monospacedValues: ["Publisher"])
            }
        }
    }

    private func items(_ catalog: PricingCatalogFacts.Catalog) -> [(term: String, value: String)] {
        var items: [(term: String, value: String)] = [
            ("Publisher", "\(catalog.publisherID.prefix(16))… (\(catalog.origin))"),
            ("Published", Self.when(catalog.generatedAt)),
            ("Expires", Self.when(catalog.expiresAt)),
        ]
        for provider in facts.providers {
            var line = provider.confirmedAt.map { "confirmed \(Self.when($0))" } ?? "no price check stated"
            if provider.lastCheckFailed {
                line += "; last check failed" + (provider.failingSince.map { " since \(Self.when($0))" } ?? "")
            }
            items.append((CostFormat.provider(provider.provider) ?? provider.provider, line))
        }
        return items
    }

    private static func when(_ text: String?) -> String {
        CostFormat.moment(text) ?? text ?? "not stated"
    }
}
