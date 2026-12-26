import SwiftUI
import VHContract
import VHNodes
import VHTransport

/// What Files asked for: an action on the chosen items of a vault.
struct ServerSpaceRequest: Identifiable {
    let id = UUID()
    var action: ServerSpaceAction
    var items: [FileItem]
    var vaultID: Int64
    /// As the server names it: freeing files whose other copies are archived asks for it.
    var vaultName: String
}

/// The three settings and Free Server Space: first what the server says it would do, then its job with progress and Stop
/// (keeping and freeing), then what came of it. Nothing is changed before the button is pressed with the report in view.
/// Closing the sheet leaves the job running on the server and starts no further item.
struct ServerSpaceSheet: View {
    var request: ServerSpaceRequest
    var queries: NodeQueries

    @Environment(\.dismiss) private var dismiss
    @State private var run: ServerSpaceRun
    /// The last report. It stays in view while a newer one is asked for, and starts nothing then.
    @State private var plan: ServerSpacePlan?
    @State private var answered: PlanRequest?
    @State private var planError: WsError?
    /// Counts up to ask for the report again.
    @State private var attempt = 0
    @State private var archivedOk = false
    @State private var typedName = ""
    @State private var isApplying = false
    @State private var applyError: String?

    init(request: ServerSpaceRequest, queries: NodeQueries) {
        self.request = request
        self.queries = queries
        _run = State(initialValue: ServerSpaceRun(queries: queries))
    }

    private var action: ServerSpaceAction { request.action }
    private var paths: [String] { request.items.map(\.path.rawValue) }
    /// Somebody's job in this vault, while which no other can start.
    private var busy: ServerSpaceJob? { needsNoJob ? nil : queries.serverJob(vaultID: request.vaultID) }
    /// The server does the rest by itself, later.
    private var needsNoJob: Bool { action == .onlyInBucket || action == .vaultSetting }
    private var isTooMany: Bool { request.items.count > ServerSpaceAction.mostItems }

    private struct PlanRequest: Hashable {
        var attempt: Int
        var archivedOk: Bool
    }

    private var planRequest: PlanRequest { .init(attempt: attempt, archivedOk: archivedOk) }
    private var isAsking: Bool { answered != planRequest }

    var body: some View {
        MirrorActionSheet(systemImage: action.symbol, title: action.sheetTitle(request.items.map(\.name)),
                          description: action.explanation) {
            BucketSheetScroll {
                if isTooMany {
                    Callout(tone: .info, systemImage: "info.circle") { Text(ServerSpaceAction.tooMany) }
                } else if let outcomes = run.outcomes {
                    result(ServerSpaceResult(outcomes, action: action, of: request.items.count))
                } else if run.isRunning {
                    running
                } else if needsNoJob {
                    report
                } else {
                    VStack(alignment: .leading, spacing: 14) { report }
                        // What that job did changes the report.
                        .watchingServerJob(vaultID: request.vaultID, queries: queries) { attempt += 1 }
                }
            }
        } buttons: {
            buttons
        }
        .task(id: planRequest) { await loadPlan(planRequest) }
        .onDisappear { run.close() }
        .interactiveDismissDisabled(isApplying)
    }

    private func loadPlan(_ wanted: PlanRequest) async {
        guard !isTooMany, !run.isRunning, run.outcomes == nil, answered != wanted else { return }
        planError = nil
        do throws(WsError) {
            let loaded = try await ServerSpacePlan.load(action, vaultID: request.vaultID, paths: paths,
                                                        archivedOk: wanted.archivedOk, on: queries)
            guard !Task.isCancelled else { return }
            plan = loaded
        } catch {
            guard !Task.isCancelled else { return }
            plan = nil
            planError = error
        }
        answered = wanted
    }

    // MARK: Before

    @ViewBuilder
    private var report: some View {
        if let busy, plan?.takesAJob != false {
            Text("The server does one thing like this in a vault at a time. You can start once this has ended:")
                .font(.callout)
                .foregroundStyle(.fgMuted)
                .fixedSize(horizontal: false, vertical: true)
            ServerSpaceJobView(job: busy)
        }
        if let planError {
            Callout(tone: .danger, systemImage: "exclamationmark.circle") {
                Text(ServerSpaceRefusal.text(planError)).textSelection(.enabled)
                Button("Try Again") { attempt += 1 }
                    .buttonStyle(.link)
            }
        } else if let plan {
            switch plan {
            case .keep(let plan): KeepReport(plan: plan)
            case .onlyInBucket(let plan):
                BucketOnlyReport(plan: plan, vaultName: request.vaultName, typedName: $typedName)
            case .vaultSetting(let plan): ForEach(plan.notes, id: \.self) { ServerSpaceLine(text: $0) }
            case .free(let plan):
                FreeReport(plan: plan, vaultName: request.vaultName, archivedOk: archivedBinding, typedName: $typedName)
            }
        }
        if isAsking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Asking the server what this means…").font(.callout).foregroundStyle(.fgSubtle)
            }
            .accessibilityElement(children: .combine)
        }
        if let applyError {
            Callout(tone: .danger, systemImage: "exclamationmark.circle") { Text(applyError).textSelection(.enabled) }
        }
    }

    private var archivedBinding: Binding<Bool> {
        Binding(get: { archivedOk }, set: { archivedOk = $0; typedName = "" })
    }

    // MARK: During and after

    @ViewBuilder
    private var running: some View {
        if let job = run.job {
            ServerSpaceJobView(job: job, isStopping: run.isStopping, stopError: run.stopError) { Task { await run.stop() } }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Starting…").font(.callout).foregroundStyle(.fgSubtle)
            }
        }
        ServerSpaceLine(text: request.items.count > 1
            ? "Item \((run.index + 1).formatted()) of \(request.items.count.formatted()). If you close this, the server finishes this item and doesn't start the rest."
            : "You can close this: the server goes on. Vault Settings shows how far it is.")
    }

    @ViewBuilder
    private func result(_ result: ServerSpaceResult) -> some View {
        ForEach(result.lines, id: \.self) { ServerSpaceLine(text: $0) }
        if !result.problems.isEmpty {
            Callout(tone: .danger, systemImage: "exclamationmark.circle") {
                ForEach(result.problems, id: \.self) { Text($0).textSelection(.enabled) }
            }
        }
        ServerSpaceStays(stays: result.stays, title: "Still on the server")
    }

    // MARK: Buttons

    @ViewBuilder
    private var buttons: some View {
        if isTooMany || run.isRunning || run.outcomes != nil || isSetAlready {
            MirrorCloseButton(label: run.outcomes != nil || isSetAlready ? "Done" : "Close")
        } else {
            MirrorCloseButton(label: "Cancel", disabled: isApplying)
            MirrorActionButton(label: startTitle, running: isApplying, enabled: canStart, action: start)
        }
    }

    private var startTitle: String {
        switch plan {
        case .keep(let plan): plan.actionTitle
        case .free(let plan): plan.actionTitle
        case .vaultSetting: "Use the Vault's Setting"
        case .onlyInBucket, nil: action.title
        }
    }

    private var isSetAlready: Bool {
        if case .onlyInBucket(let plan) = plan { plan.isSet } else { false }
    }

    private var canStart: Bool {
        guard let plan, !isAsking, plan.canStart, !(busy != nil && plan.takesAJob) else { return false }
        if case .free(let free) = plan {
            return free.archivedOk == archivedOk && free.isConfirmed(typed: typedName, vaultName: request.vaultName)
        }
        if case .onlyInBucket(let set) = plan { return set.isConfirmed(typed: typedName, vaultName: request.vaultName) }
        return true
    }

    private func start() {
        guard canStart, let plan else { return }
        applyError = nil
        // Not the view's task: closing the sheet must not take the run's last question back.
        switch plan {
        case .keep:
            Task { await run.start(.keep, vaultID: request.vaultID, paths: paths) }
        case .free(let free):
            Task {
                await run.start(.free(archivedConfirmed: free.archivedOk ? typedName : nil), vaultID: request.vaultID,
                                paths: paths)
            }
        case .onlyInBucket(let set):
            let typed = set.needsConsent ? typedName : nil
            apply { await ServerSpaceRun.onlyInBucket(set, archivedConfirmed: typed, vaultID: request.vaultID, on: queries) }
        case .vaultSetting(let back):
            apply { await ServerSpaceRun.vaultSetting(back, vaultID: request.vaultID, on: queries) }
        }
    }

    private func apply(_ change: @escaping () async -> String?) {
        isApplying = true
        Task {
            applyError = await change()
            isApplying = false
            if applyError == nil { dismiss() } else { attempt += 1 }
        }
    }
}

struct ServerSpaceLine: View {
    var text: String

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.fgMuted)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// What keeping means: the download, from which bucket, its price, and whether it fits.
private struct KeepReport: View {
    var plan: ServerKeepPlan

    var body: some View {
        Text(plan.headline)
            .font(.callout.weight(.medium))
            .foregroundStyle(.fg)
            .fixedSize(horizontal: false, vertical: true)
        if !plan.sources.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(plan.sources) { source in
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text("From bucket “\(source.bucket)”")
                            .foregroundStyle(.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text("\(source.count.text), \(price(source))")
                            .foregroundStyle(.fgSubtle)
                            .monospacedDigit()
                            .layoutPriority(1)
                    }
                    .accessibilityElement(children: .combine)
                }
                if plan.isBilled {
                    Text("The provider bills that. List price, without any free allowance.")
                        .font(.caption)
                        .foregroundStyle(.fgSubtle)
                }
                if let unpriced = plan.unpriced {
                    Text("Why a price is missing: \(unpriced)").font(.caption).foregroundStyle(.fgSubtle)
                }
            }
            .font(.callout)
        }
        if let space = plan.spaceText {
            if plan.fits {
                ServerSpaceLine(text: space)
            } else {
                Callout(tone: .danger, systemImage: "externaldrive.badge.xmark") { Text(space) }
            }
        }
        ForEach(plan.notes, id: \.self) { note in
            Callout(tone: .warn, systemImage: "archivebox") { Text(note).textSelection(.enabled) }
        }
    }

    private func price(_ source: ServerKeepPlan.Source) -> String {
        source.cost == 0 ? "no charge" : BucketPrice.text(source.cost, plan.currency)
    }
}

/// What "Only in the Bucket" means: how much goes and what waits, and the agreement to archived copies where those are
/// all that will be left.
private struct BucketOnlyReport: View {
    var plan: ServerBucketOnlyPlan
    var vaultName: String
    @Binding var typedName: String

    var body: some View {
        if plan.isSet { ServerSpaceLine(text: "This is set already.\(agreed)") }
        Text(plan.headline)
            .font(.callout.weight(.medium))
            .foregroundStyle(.fg)
            .fixedSize(horizontal: false, vertical: true)
        ServerSpaceStays(stays: plan.stays, title: "Stays on the server for now")
        ServerSpaceLine(text: plan.afterOpening)
        if plan.needsConsent {
            Callout(tone: .warn, systemImage: "archivebox") {
                Text(ServerBucketOnlyPlan.consentTitle).fontWeight(.semibold)
                Text(ServerBucketOnlyPlan.consentText)
                ForEach(plan.archivedConditions, id: \.self) { Text($0).foregroundStyle(.fgMuted) }
            }
            MirrorTypedName(label: "Type the vault's name, \(vaultName), to agree", name: vaultName, text: $typedName)
        }
    }

    private var agreed: String {
        guard let at = plan.agreedAt else { return "" }
        let day = Format.day(iso: at).map { " on \($0)" } ?? ""
        return " \(plan.agreedBy ?? "Somebody") agreed\(day) that archived copies are enough."
    }
}

/// What freeing means: what goes, what stays and why, and the separate choice about files that are only left archived.
private struct FreeReport: View {
    var plan: ServerFreePlan
    var vaultName: String
    @Binding var archivedOk: Bool
    @Binding var typedName: String

    var body: some View {
        Text(plan.headline)
            .font(.callout.weight(.medium))
            .foregroundStyle(.fg)
            .fixedSize(horizontal: false, vertical: true)
        if plan.readBack.files > 0 {
            ServerSpaceLine(text: "To be sure, the server downloads \(plan.readBack.text) once and compares them (\(BucketPrice.text(plan.readBackCost, plan.currency))).")
        }
        ServerSpaceStays(stays: plan.stays, title: "Stays on the server")
        if plan.offersArchived {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $archivedOk) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Also free files whose other copies are all archived")
                            .foregroundStyle(.fg)
                        Text("Opening one of them then needs a restore, which takes hours and is billed.")
                            .font(.caption)
                            .foregroundStyle(.fgSubtle)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                if plan.archivedOk, plan.archivedOnly.files > 0 {
                    Callout(tone: .warn, systemImage: "archivebox") {
                        Text("\(plan.archivedOnly.text) will only be left archived.").fontWeight(.semibold)
                        ForEach(plan.archivedConditions, id: \.self) { Text($0).foregroundStyle(.fgMuted) }
                    }
                }
                if plan.archivedOk {
                    MirrorTypedName(label: "Type the vault's name, \(vaultName), to go on", name: vaultName, text: $typedName)
                }
            }
        }
    }
}
