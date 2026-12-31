import SwiftUI
import VHContract
import VHNodes
import VHTransport

/// The vault's running job, whoever started it, in the sheet and in Vault Settings. The job is the server's: closing
/// what shows it changes nothing.
struct ServerSpaceJobView: View {
    var job: ServerSpaceJob
    /// Whether the job was asked to end already.
    var isStopping = false
    var stopError: String?
    /// nil where this account can't end it.
    var onStop: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(job.title)
                    .font(.bodyText.weight(.medium))
                    .foregroundStyle(.fg)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if let onStop {
                    Button(stopping ? "Stopping…" : "Stop", action: onStop)
                        .controlSize(.small)
                        .disabled(stopping)
                        .help("Ends after the file it is at. What is done stays done.")
                        .accessibilityLabel(stopping ? "Stopping" : "Stop: \(job.title)")
                }
            }
            if let share = job.share {
                ProgressView(value: share)
                    .progressViewStyle(.linear)
                    .tint(Color.accentFill)
                    .accessibilityLabel(job.title)
                    .accessibilityValue(share.formatted(.percent.precision(.fractionLength(0))))
            } else {
                ProgressView().progressViewStyle(.linear).accessibilityLabel(job.title)
            }
            Text(detail)
                .font(.secondaryText)
                .foregroundStyle(.fgSubtle)
                .monospacedDigit()
            if let stopError {
                Text(stopError).font(.secondaryText).foregroundStyle(StatusTone.danger.color)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var stopping: Bool { isStopping || job.job.stopping }

    private var detail: String {
        let started = Format.date(iso: job.job.startedAt).map { " \(Format.relative($0))" } ?? ""
        let by = job.job.startedBy.isEmpty ? "" : " · started by \(job.job.startedBy)\(started)"
        return (job.job.done.files > 0 || job.job.total.files > 0 ? job.progressText : "Starting") + by
    }
}

extension NodeQueries {
    /// The vault's running job as last read, whoever started it. ``SwiftUI/View/watchingServerJob(vaultID:queries:onEnd:)``
    /// keeps it up to date.
    func serverJob(vaultID: Int64) -> ServerSpaceJob? {
        ServerSpaceJob(running: query(Ws.Fs.Local.Job.Get.self, .init(vaultID: vaultID)).value?.job)
    }
}

extension View {
    /// Keeps the vault's job up to date, also while none runs: anybody may start one. Once it ended, what it changed is
    /// read again.
    func watchingServerJob(vaultID: Int64, queries: NodeQueries, onEnd: @escaping () -> Void = {}) -> some View {
        let running = queries.serverJob(vaultID: vaultID)?.id
        return task(id: running != nil) {
            await queries.query(Ws.Fs.Local.Job.Get.self, .init(vaultID: vaultID))
                .observe(polling: running == nil ? .seconds(5) : .seconds(2))
        }
        .onChange(of: running) { old, new in
            guard old != nil, old != new else { return }
            queries.refreshServerSpace()
            onEnd()
        }
    }
}

/// A job that may be anybody's, with Stop where this account may end it.
struct ServerSpaceRunningJob: View {
    var job: ServerSpaceJob
    var vaultID: Int64
    var canStop: Bool

    @State private var stop: NodeMutation<Ws.Fs.Local.Job.Stop>

    init(job: ServerSpaceJob, vaultID: Int64, queries: NodeQueries, canStop: Bool) {
        self.job = job
        self.vaultID = vaultID
        self.canStop = canStop
        _stop = State(initialValue: NodeMutation(Ws.Fs.Local.Job.Stop.self, on: queries, invalidating: ["fs.local.job"]))
    }

    var body: some View {
        ServerSpaceJobView(job: job, isStopping: stop.isRunning, stopError: stop.error.flatMap(Self.problem),
                           onStop: canStop ? { Task { await stop.run(.init(vaultID: vaultID, id: job.id)) } } : nil)
            .onChange(of: job.id) { stop.reset() }
    }

    /// One that has just ended needs no word.
    private static func problem(_ error: WsError) -> String? {
        error.code == "local_job_not_running" ? nil : ServerSpaceRefusal.text(error)
    }
}

/// What stays on the server's disk and why, with how much and the first files.
struct ServerSpaceStays: View {
    var stays: [ServerSpaceStay]
    var title: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title, !stays.isEmpty {
                Text(title).font(.bodyText.weight(.medium)).foregroundStyle(.fg)
            }
            ForEach(stays) { stay in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(stay.text)
                            .font(.secondaryText)
                            .foregroundStyle(.fgMuted)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Text(stay.count.text)
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                            .monospacedDigit()
                            .layoutPriority(1)
                    }
                    ForEach(stay.paths.prefix(3), id: \.self) { path in
                        Text(path)
                            .font(.secondaryCode)
                            .foregroundStyle(.fgSubtle)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(path)
                    }
                    if stay.paths.count > 0, stay.count.files > Int64(min(stay.paths.count, 3)) {
                        Text("and \((stay.count.files - Int64(min(stay.paths.count, 3))).formatted()) more")
                            .font(.secondaryText)
                            .foregroundStyle(.fgSubtle)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
