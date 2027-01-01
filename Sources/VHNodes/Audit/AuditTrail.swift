public import Foundation
public import Observation
public import VHContract
public import VHTransport

/// A server's audit trail as somebody reads it: the newest page, then older ones as they ask for them, never all at once.
///
/// The newest page is a ``NodeQuery``, so a reconnect and ⌘R read it again. It is never polled: the server records every look at
/// the newest page (`audit.view`).
@MainActor
@Observable
public final class AuditTrail {
    public nonisolated static let pageSize: Int64 = 100

    public let queries: NodeQueries
    /// Kept here, not in the query cache alone: what the check said stays for as long as the page does.
    public let check: NodeQuery<Ws.Audit.Verify>

    public var filter = AuditFilter() {
        didSet {
            guard filter.request() != oldValue.request() else { return }
            generation += 1
            (isLoadingOlder, olderError) = (false, nil)
        }
    }

    /// What is loaded, newest first; of the filter before while the new one's first page is on its way.
    public private(set) var events: [WsModel.AuditEvent] = []
    /// What `events` answers; nil before the first answer.
    public private(set) var shown: Ws.Audit.List.Payload?
    public private(set) var isLoadingOlder = false
    /// Why the last older page didn't come. Nothing more is loaded by itself until the person asks.
    public private(set) var olderError: WsError?

    private var cursor: Int64?
    @ObservationIgnored private var read: (names: AuditNames, entries: [Int64: AuditEntry]) = (.init(), [:])
    /// Counts the filters, so a late page of an earlier one is dropped.
    @ObservationIgnored private var generation = 0

    public init(_ queries: NodeQueries) {
        self.queries = queries
        check = queries.query(Ws.Audit.Verify.self)
    }

    public var newest: NodeQuery<Ws.Audit.List> { queries.query(Ws.Audit.List.self, filter.request()) }

    /// Whether what is shown answers the filter.
    public var isCurrent: Bool { shown == filter.request() }

    /// `events` in words. An entry never changes, so each is worded once for the same names.
    public func entries(_ names: AuditNames) -> [AuditEntry] {
        if read.names != names { read = (names, [:]) }
        return events.map { event in
            if let known = read.entries[event.seq], known.hash == event.hash { return known }
            let entry = AuditEntry(event, names: names)
            read.entries[event.seq] = entry
            return entry
        }
    }

    public var hasOlder: Bool { isCurrent && cursor != nil }

    /// Takes in the newest page whenever it was read. What was loaded below it stays where the two meet; where more was recorded
    /// since than a page holds, they don't, and the list starts over rather than hide a gap.
    public func absorb() {
        guard let page = newest.value else { return }
        let request = filter.request()
        if shown == request, page.nextBefore != nil, let top = events.first?.seq, let end = page.events.last?.seq, end <= top {
            events = page.events.filter { $0.seq > top } + events
        } else {
            (events, cursor) = (page.events, page.nextBefore)
            (isLoadingOlder, olderError) = (false, nil)
            generation += 1
        }
        shown = request
    }

    /// The row with this number came on screen: the page after the last is fetched shortly before it is needed. Not while words
    /// are searched for: what doesn't match takes no room, so that would fetch the whole trail.
    public func reached(_ seq: Int64) async {
        guard filter.words.isEmpty, olderError == nil, events.suffix(25).contains(where: { $0.seq == seq }) else { return }
        await loadOlder()
    }

    public func loadOlder() async {
        guard hasOlder, !isLoadingOlder, let before = cursor else { return }
        let asked = generation
        (isLoadingOlder, olderError) = (true, nil)
        do {
            let page = try await queries.transport.send(Ws.Audit.List.self, payload: filter.request(before: before))
            guard asked == generation else { return }
            events += page.events.filter { $0.seq < before }
            cursor = page.nextBefore.flatMap { $0 < before ? $0 : nil }
        } catch {
            guard asked == generation else { return }
            olderError = error
        }
        isLoadingOlder = false
    }

    /// The trail of the chosen time as the server writes it out, to keep or to check elsewhere.
    public func export() async throws(WsError) -> Ws.Audit.Export.Response {
        try await queries.transport.send(Ws.Audit.Export.self, payload: filter.export())
    }
}
