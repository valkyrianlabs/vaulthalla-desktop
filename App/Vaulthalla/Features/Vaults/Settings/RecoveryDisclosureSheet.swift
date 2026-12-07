import SwiftUI
import VHContract
import VHCore
import VHNodes
import VHTransport

/// The cost disclosure shown before provider versioning is turned on (the console's DisclosureDialog):
/// `vault.recovery.disclosure` for the chosen retention, every acknowledgement it needs, then `vault.recovery.update`
/// with its token. Nothing can be skipped: Enable stays off until each acknowledgement is ticked. An expired or
/// changed disclosure is fetched again and asks again; any other question the daemon asks is put in its words.
struct RecoveryDisclosureSheet: View {
    var vaultID: Int64
    var vaultName: String
    var retention: String
    var queries: NodeQueries
    /// The rest of the recovery form's changes, sent along with the enable.
    var base: Ws.Vault.Recovery.Update.Payload
    var onEnabled: (WsModel.RecoveryStatus) -> Void

    @State private var acknowledged: Set<String> = []
    @State private var refetched = false
    @State private var update: NodeMutation<Ws.Vault.Recovery.Update>
    private let disclosure: NodeQuery<Ws.Vault.Recovery.Disclosure>
    @Environment(\.dismiss) private var dismiss

    init(vaultID: Int64, vaultName: String, retention: String, queries: NodeQueries,
         base: Ws.Vault.Recovery.Update.Payload, onEnabled: @escaping (WsModel.RecoveryStatus) -> Void) {
        self.vaultID = vaultID
        self.vaultName = vaultName
        self.retention = retention
        self.queries = queries
        self.base = base
        self.onEnabled = onEnabled
        disclosure = queries.query(Ws.Vault.Recovery.Disclosure.self,
                                   .init(vaultID: vaultID, providerRetention: .value(.string(retention))))
        _update = State(initialValue: NodeMutation(Ws.Vault.Recovery.Update.self, on: queries,
                                                   invalidating: ["vault.recovery", "recovery"]))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Provider Versioning: Estimated Monthly Cost")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.fg)
                Text("Read this before turning versioning on for “\(vaultName)”. The provider bills for every version it keeps, not Vaulthalla.")
                    .font(.callout)
                    .foregroundStyle(.fgMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch disclosure.state {
                    case .idle, .loading:
                        ProgressView("Estimating costs…")
                            .controlSize(.small)
                            .frame(maxWidth: .infinity, minHeight: 120)
                    case .failed(let error):
                        InlineProblem(error: error, subject: "the cost disclosure")
                        Button("Try Again") { Task { await disclosure.refresh() } }
                    case .loaded(let response, _):
                        content(response.disclosure)
                    }
                    MutationError(error: update.error)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            HStack {
                if update.isRunning {
                    ProgressView().controlSize(.small)
                    Text("Enabling…").font(.callout).foregroundStyle(.fgSubtle)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(update.isRunning)
                Button("Enable Provider Versioning") { Task { await enable() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!allAcknowledged || update.isRunning || disclosure.isFetching)
            }
            .padding(16)
        }
        .frame(width: 600, height: 640)
        .environment(queries)
        .task { await disclosure.refresh() }
        .onChange(of: disclosure.value?.disclosure.token) { _, _ in acknowledged = [] }
        .confirmationDialog("Continue enabling?", isPresented: asking, titleVisibility: .visible,
                            presenting: update.confirmation) { request in
            if request.isAcceptable {
                Button("Accept and Enable") {
                    Task { if let response = await update.confirm(request) { finish(response.status) } }
                }
            }
            Button(request.isAcceptable ? "Cancel" : "OK", role: .cancel) {}
        } message: { request in
            Text(request.isAcceptable ? request.message : "\(request.message)\n\n\(request.confirmation?.summary ?? "")")
        }
        .onChange(of: update.confirmation?.id) { _, _ in
            // An expired or changed disclosure: fetch it again and ask again.
            guard let request = update.confirmation, RecoveryConfirmation.answeredByDisclosure.contains(request.code)
            else { return }
            update.confirmation = nil
            Task { await refetch() }
        }
        .interactiveDismissDisabled(update.isRunning)
    }

    private var codes: [String] { disclosure.value.map { VaultRecoveryDraft.acknowledgements($0.disclosure) } ?? [] }
    private var allAcknowledged: Bool { !codes.isEmpty && codes.allSatisfy(acknowledged.contains) }

    @ViewBuilder
    private func content(_ disclosure: WsModel.RecoveryDisclosure) -> some View {
        let report = disclosure.report
        if refetched {
            Callout(tone: .info, systemImage: "arrow.clockwise") {
                Text("The disclosure expired or its figures changed, so it was fetched again. Review it and acknowledge again.")
            }
        }
        if !report.priced {
            Callout(tone: .danger, systemImage: "exclamationmark.triangle") {
                Text("Costs can't be estimated").fontWeight(.semibold)
                Text(report.unpricedReason ?? "No price catalog entry applies to this bucket.")
                Text("The provider will still bill for every version it keeps.")
            }
        }

        let headline = report.phase == "active" ? report.projectedMonthly : report.preActivationMonthly
        VStack(alignment: .leading, spacing: 4) {
            Text("Estimated additional storage per month".uppercased())
                .font(.caption2.weight(.semibold))
                .tracking(0.8)
                .foregroundStyle(.fgSubtle)
            Text(figure(headline))
                .font(.title2.weight(.semibold))
                .foregroundStyle(.fg)
            Text("Storage for replaced and deleted versions the provider keeps, with retention \(VaultRecoveryDraft.retentionTitle(retention).lowercased()).")
                .font(.caption)
                .foregroundStyle(.fgSubtle)
        }

        DefinitionList(items: [
            ("Provider", report.provider ?? "not available"),
            ("Bucket", report.bucket ?? "not available"),
            ("Region", report.region ?? "not available"),
            ("Storage class", report.storageClass ?? "not available"),
            ("Retention", VaultRecoveryDraft.retentionTitle(retention)),
            ("Stored now", "\(report.current.objects.formatted()) objects · \(Format.bytes(report.current.bytes))"),
            ("Confidence", Format.words(report.confidence)),
            ("Valid until", CostFormat.moment(disclosure.expiresAt) ?? "not available"),
        ], termWidth: 120)

        if !report.confidenceReasons.isEmpty {
            bullets("Why this confidence", report.confidenceReasons)
        }
        if !report.scenarios.isEmpty {
            bullets("Retention scenarios", report.scenarios.map { "\(VaultRecoveryDraft.retentionTitle($0.retention)): \(figure($0.monthlyCost))" })
        }
        if !report.unmodeled.isEmpty {
            bullets("Not included in these estimates", report.unmodeled)
        }
        bullets("What enabling does", disclosure.consequences.isEmpty ? Self.fallbackConsequences : disclosure.consequences)

        VStack(alignment: .leading, spacing: 8) {
            Text("Acknowledge to continue".uppercased())
                .font(.caption2.weight(.semibold))
                .tracking(0.8)
                .foregroundStyle(.fgSubtle)
            ForEach(codes, id: \.self) { code in
                Toggle(isOn: Binding(get: { acknowledged.contains(code) },
                                     set: { if $0 { acknowledged.insert(code) } else { acknowledged.remove(code) } })) {
                    Text(VaultRecoveryDraft.acknowledgementText(code))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
            }
        }
        .padding(12)
        .background(.accentSoft, in: RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.radiusControl + 2, style: .continuous).strokeBorder(.accentLine, lineWidth: 1)
        }
    }

    private func bullets(_ title: String, _ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .tracking(0.8)
                .foregroundStyle(.fgSubtle)
            ForEach(items, id: \.self) { item in
                Label(item, systemImage: "circle.fill")
                    .labelStyle(BulletLabelStyle())
                    .font(.callout)
                    .foregroundStyle(.fgMuted)
            }
        }
    }

    private static let fallbackConsequences = [
        "On AWS S3, versioning can't be turned off again once enabled; it can only be suspended. Versions already kept stay until retention or a person removes them.",
        "AWS can take up to 15 minutes before versioning applies to every write.",
        "Retention permanently deletes versions once they are older than the chosen period.",
    ]

    /// The expected amount and its range, or "not estimated" with the daemon's reason.
    private func figure(_ figure: WsModel.RecoveryCostFigure) -> String {
        guard let expected = CostFormat.money(figure.expected) else {
            return figure.reason.map { "\(CostFormat.notEstimated) (\($0))" } ?? CostFormat.notEstimated
        }
        if let low = CostFormat.money(figure.low), let high = CostFormat.money(figure.high), low != high {
            return "\(expected) (\(low)–\(high))"
        }
        return expected
    }

    // MARK: Enable

    private var asking: Binding<Bool> {
        Binding(get: {
            update.confirmation.map { !RecoveryConfirmation.answeredByDisclosure.contains($0.code) } ?? false
        }, set: { if !$0 { update.confirmation = nil } })
    }

    private func enable() async {
        guard let value = disclosure.value?.disclosure else { return }
        if let expires = CostFormat.date(value.expiresAt), expires < .now {
            await refetch()
            return
        }
        let payload = VaultRecoveryDraft.enabling(base, token: value.token, acknowledged: acknowledged)
        if let response = await update.run(payload) { finish(response.status) }
    }

    private func refetch() async {
        refetched = true
        acknowledged = []
        await disclosure.refresh()
    }

    private func finish(_ status: WsModel.RecoveryStatus) {
        onEnabled(status)
        dismiss()
    }
}

/// A list bullet: a small dot before wrapping text.
private struct BulletLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            configuration.icon.font(.system(size: 4))
            configuration.title.fixedSize(horizontal: false, vertical: true)
        }
    }
}
