import Foundation
import Synchronization
import Testing
import VHCore
import VHFinder
import VHReplica

/// Desktop's idea of a vault's place in Finder against a fake system (the File Provider is never asked).
///
/// Worth: catches Desktop calling a vault linked after macOS dropped or turned off its domain, a domain removed outside
/// Desktop not offering to come back, Desktop's own removal reported as an outside one, or a failed addition hiding
/// what the system reported.
@Suite struct FinderLinkTests {
    /// The system's domain list in memory. The provider switch (`providerOn`) decides whether a new domain starts
    /// allowed, as the real consent gate does.
    final class FakeSystem: DomainRegistrar {
        struct State {
            var domains: [DomainSnapshot] = []
            var providerOn = true
            var calls: [String] = []
            var failAdds = false
            var failReads = false
            var pending: PendingChanges = .none
            var kept: URL?
        }

        let state = Mutex(State())

        init(_ domains: [DomainSnapshot] = [], providerOn: Bool = true) {
            state.withLock {
                $0.domains = domains
                $0.providerOn = providerOn
            }
        }

        var calls: [String] { state.withLock { $0.calls } }

        func domains() async throws -> [DomainSnapshot] {
            try state.withLock {
                if $0.failReads { throw CocoaError(.fileReadUnknown) }
                return $0.domains
            }
        }

        func add(_ domain: VaultDomain) async throws {
            try state.withLock {
                $0.calls.append("add \(domain.id)")
                if $0.failAdds { throw CocoaError(.fileWriteFileExists) }
                $0.domains.append(DomainSnapshot(identifier: domain.id.identifier, displayName: domain.displayName,
                                                 userEnabled: $0.providerOn))
            }
        }

        func remove(identifier: String) async throws {
            state.withLock {
                $0.calls.append("remove \(identifier)")
                $0.domains.removeAll { $0.identifier == identifier }
            }
        }

        func removeKeepingUnsyncedChanges(identifier: String) async throws -> URL? {
            state.withLock {
                $0.calls.append("remove keeping \(identifier)")
                $0.domains.removeAll { $0.identifier == identifier }
                return $0.kept
            }
        }

        func pendingChanges(identifier: String) async -> PendingChanges { state.withLock { $0.pending } }

        /// Something outside Desktop changes the list (Finder, System Settings, fileproviderctl).
        func outside(_ change: (inout [DomainSnapshot]) -> Void) { state.withLock { change(&$0.domains) } }
    }

    private static let photos = VaultDomain(id: VaultDomainID(nodeID: NodeID(rawValue: "n1"), vaultID: 1)!,
                                            displayName: "Photos · lab")
    private static let docs = VaultDomain(id: VaultDomainID(nodeID: NodeID(rawValue: "n1"), vaultID: 2)!,
                                          displayName: "Docs · lab")

    private func snapshot(_ domain: VaultDomain, enabled: Bool = true) -> DomainSnapshot {
        DomainSnapshot(identifier: domain.id.identifier, displayName: domain.displayName, userEnabled: enabled)
    }

    /// What Desktop holds between reads, as FinderVaults keeps it.
    private struct Desktop {
        var domains: [DomainSnapshot] = []
        var pending: [VaultDomain] = []
        var ledger = FinderLinkLedger()
        var problem: String?

        mutating func sync(_ system: FakeSystem, agentRemovals: [RemovedDomain] = [], now: Date = .now) async {
            let read = await FinderLinkSync.run(pending: pending, ledger: ledger, agentRemovals: agentRemovals,
                                                registrar: system, now: now)
            if let read = read.domains { domains = read }
            pending = read.pending
            ledger = read.ledger
            problem = read.problem
        }

        func status(_ domain: VaultDomain) -> FinderLinkStatus {
            FinderLinkStatus.resolve(domain.id, domains: domains, pending: pending, ledger: ledger)
        }
    }

    @Test func systemWithNoDomainMeansNotLinked() async {
        var desktop = Desktop()
        await desktop.sync(FakeSystem())
        #expect(desktop.status(Self.photos) == .notLinked)
        #expect(desktop.status(Self.photos).mark == .notLinked)
        #expect(desktop.status(Self.photos).primaryAction == .add)
        #expect(!desktop.status(Self.photos).canRemove)
    }

    @Test func enabledDomainIsLinked() async {
        var desktop = Desktop()
        await desktop.sync(FakeSystem([snapshot(Self.photos)]))
        #expect(desktop.status(Self.photos) == .linked)
        #expect(desktop.status(Self.photos).mark == .linked)
        #expect(desktop.status(Self.photos).primaryAction == .open)
        #expect(desktop.status(Self.photos).canRemove)
    }

    @Test func disabledDomainNeedsApprovalOrAddingAgain() async {
        // The provider was never on: the consent gate.
        var desktop = Desktop()
        await desktop.sync(FakeSystem([snapshot(Self.photos, enabled: false)]))
        #expect(desktop.status(Self.photos) == .needsApproval(wasOn: false))
        #expect(desktop.status(Self.photos).primaryAction == .openApprovalSettings)

        // It was on, then Vaulthalla was switched off in System Settings: every domain goes disallowed.
        let system = FakeSystem([snapshot(Self.photos)])
        desktop = Desktop()
        await desktop.sync(system)
        system.outside { $0 = [self.snapshot(Self.photos, enabled: false)] }
        await desktop.sync(system)
        #expect(desktop.status(Self.photos) == .needsApproval(wasOn: true))
        #expect(desktop.status(Self.photos).title == "Turned off in System Settings")
        #expect(desktop.status(Self.photos).mark == .attention)

        // One domain off while another is on: stuck behind the gate if it never was on, turned off if it was.
        let both = FakeSystem([snapshot(Self.photos), snapshot(Self.docs, enabled: false)])
        desktop = Desktop()
        await desktop.sync(both)
        #expect(desktop.status(Self.docs) == .stuck)
        both.outside { $0 = [self.snapshot(Self.photos, enabled: false), self.snapshot(Self.docs)] }
        await desktop.sync(both)
        #expect(desktop.status(Self.photos) == .turnedOff)
        #expect(desktop.status(Self.photos).primaryAction == .addAgain)
    }

    @Test func domainForAVaultDesktopDoesNotListIsLeftAlone() async {
        let stranger = DomainSnapshot(identifier: "n9.42", displayName: "Old · gone", userEnabled: true)
        let foreign = DomainSnapshot(identifier: "spike-domain", displayName: "Leftover", userEnabled: true)
        let system = FakeSystem([stranger, foreign])
        var desktop = Desktop()
        await desktop.sync(system)
        #expect(desktop.domains == [stranger, foreign], "the system's list is reported as it is")
        #expect(desktop.status(Self.photos) == .notLinked)
        #expect(desktop.ledger.seen.keys.sorted() == ["n9.42"], "only Desktop's own shape is remembered")
        system.outside { $0 = [] }
        await desktop.sync(system)
        #expect(desktop.ledger.removedOutside.keys.sorted() == ["n9.42"])
        #expect(system.calls.isEmpty, "a read never adds or removes")
    }

    @Test func activationRefreshSeesARemovalOutsideDesktop() async {
        let system = FakeSystem([snapshot(Self.photos), snapshot(Self.docs)])
        var desktop = Desktop()
        await desktop.sync(system)
        #expect(desktop.status(Self.photos) == .linked)

        // Removed in Finder while Desktop was in the background; the app becomes active and reads again.
        system.outside { $0.removeAll { $0.identifier == Self.photos.id.identifier } }
        #expect(desktop.status(Self.photos) == .linked, "nothing changes until Desktop reads again")
        await desktop.sync(system)
        #expect(desktop.status(Self.photos) == .removedOutside)
        #expect(desktop.status(Self.photos).primaryAction == .add)
        #expect(desktop.status(Self.photos).mark == .attention)
        #expect(desktop.status(Self.docs) == .linked)

        // Persisted: the note survives a relaunch (the ledger is Codable) and a later read.
        let decoded = try? JSONDecoder().decode(FinderLinkLedger.self, from: JSONEncoder().encode(desktop.ledger))
        #expect(decoded == desktop.ledger)
        await desktop.sync(system)
        #expect(desktop.status(Self.photos) == .removedOutside)

        // Added back outside Desktop: linked again, the note gone.
        system.outside { $0.append(self.snapshot(Self.photos)) }
        await desktop.sync(system)
        #expect(desktop.status(Self.photos) == .linked)
        #expect(desktop.ledger.removedOutside.isEmpty)
    }

    @Test func agentRemovalIsNotReportedAsOutside() async {
        let system = FakeSystem([snapshot(Self.photos)])
        var desktop = Desktop()
        let seenAt = Date(timeIntervalSince1970: 1_000)
        await desktop.sync(system, now: seenAt)
        system.outside { $0 = [] }
        let agent = RemovedDomain(identifier: Self.photos.id.identifier, displayName: Self.photos.displayName,
                                  reason: "The node no longer lists this vault.", at: seenAt.addingTimeInterval(30))
        await desktop.sync(system, agentRemovals: [agent], now: seenAt.addingTimeInterval(60))
        #expect(desktop.status(Self.photos) == .notLinked)

        // An agent record older than the last sighting explains nothing about a later removal.
        system.outside { $0 = [self.snapshot(Self.photos)] }
        await desktop.sync(system, agentRemovals: [agent], now: seenAt.addingTimeInterval(120))
        system.outside { $0 = [] }
        await desktop.sync(system, agentRemovals: [agent], now: seenAt.addingTimeInterval(180))
        #expect(desktop.status(Self.photos) == .removedOutside)
    }

    @Test func removeThenAddAgain() async throws {
        let system = FakeSystem([snapshot(Self.photos)])
        system.state.withLock { $0.kept = URL(filePath: "/tmp/Kept") }
        var desktop = Desktop()
        await desktop.sync(system)

        let kept = try await FinderLinkSync.remove(identifier: Self.photos.id.identifier, ledger: &desktop.ledger,
                                                   registrar: system)
        #expect(kept == URL(filePath: "/tmp/Kept"), "unsynced changes are kept aside and reported")
        await desktop.sync(system)
        #expect(desktop.status(Self.photos) == .notLinked, "Desktop's own removal isn't 'removed outside'")
        #expect(system.calls == ["remove keeping n1.1"])

        // Add it again: selected, admitted (the provider is on), and linked.
        desktop.pending.append(Self.photos)
        #expect(desktop.status(Self.photos) == .adding)
        await desktop.sync(system)
        #expect(desktop.status(Self.photos) == .linked)
        #expect(desktop.pending.isEmpty)
        #expect(system.calls == ["remove keeping n1.1", "add n1.1"])
    }

    @Test func addingAgainAfterAnOutsideRemovalClearsTheNote() async {
        let system = FakeSystem([snapshot(Self.photos)])
        var desktop = Desktop()
        await desktop.sync(system)
        system.outside { $0 = [] }
        await desktop.sync(system)
        #expect(desktop.status(Self.photos) == .removedOutside)
        desktop.pending.append(Self.photos)
        await desktop.sync(system)
        #expect(desktop.status(Self.photos) == .linked)
        #expect(desktop.ledger.removedOutside.isEmpty)
    }

    @Test func waitingSelectionsFollowTheConsentGate() async {
        // Provider off: the first selection is added and waits, the second stays queued behind it.
        let system = FakeSystem(providerOn: false)
        var desktop = Desktop()
        desktop.pending = [Self.photos, Self.docs]
        await desktop.sync(system)
        #expect(desktop.status(Self.photos) == .needsApproval(wasOn: false))
        #expect(desktop.status(Self.docs) == .queued)
        #expect(desktop.status(Self.docs).primaryAction == .openApprovalSettings)
        #expect(desktop.status(Self.docs).canRemove, "a queued selection can be cancelled")
        // Approved: the queued one goes in on the next read.
        system.state.withLock {
            $0.providerOn = true
            $0.domains = $0.domains.map { DomainSnapshot(identifier: $0.identifier, displayName: $0.displayName,
                                                          userEnabled: true) }
        }
        await desktop.sync(system)
        #expect(desktop.status(Self.photos) == .linked)
        #expect(desktop.status(Self.docs) == .linked)
    }

    @Test func failedAddStillReportsTheSystemsDomains() async {
        let system = FakeSystem([snapshot(Self.docs)])
        system.state.withLock { $0.failAdds = true }
        var desktop = Desktop()
        desktop.pending = [Self.photos]
        await desktop.sync(system)
        #expect(desktop.problem != nil)
        #expect(desktop.status(Self.docs) == .linked, "the read is published even though the addition failed")
        #expect(desktop.status(Self.photos) == .adding, "the selection waits for the next try")
    }

    @Test func failedReadKeepsTheLedger() async {
        let system = FakeSystem([snapshot(Self.photos)])
        var desktop = Desktop()
        await desktop.sync(system)
        system.state.withLock {
            $0.failReads = true
            $0.domains = []
        }
        let read = await FinderLinkSync.run(pending: [], ledger: desktop.ledger, registrar: system)
        #expect(read.domains == nil)
        #expect(read.problem != nil)
        #expect(read.ledger == desktop.ledger, "nothing is concluded from a failed read")
    }

    @Test func ledgerForgetsANodeAndEverything() async {
        let system = FakeSystem([snapshot(Self.photos)])
        var desktop = Desktop()
        await desktop.sync(system)
        system.outside { $0 = [] }
        await desktop.sync(system)
        #expect(desktop.ledger.isRemovedOutside(Self.photos.id))
        desktop.ledger.forget(node: NodeID(rawValue: "n2"))
        #expect(desktop.ledger.isRemovedOutside(Self.photos.id))
        desktop.ledger.forget(node: NodeID(rawValue: "n1"))
        #expect(!desktop.ledger.isRemovedOutside(Self.photos.id))
        desktop.ledger.forgetAll()
        #expect(desktop.ledger == FinderLinkLedger())
    }

    @Test func everyStatusSaysItsStateInWords() {
        let all: [FinderLinkStatus] = [.checking, .unreadable, .notLinked, .adding, .queued, .linked,
                                       .needsApproval(wasOn: false), .needsApproval(wasOn: true), .stuck, .turnedOff,
                                       .removedOutside, .disconnected, .hidden]
        for status in all {
            #expect(!status.title.isEmpty && !status.detail.isEmpty)
        }
        #expect(Set(all.map(\.title)).count == all.count, "no two states read the same")
        #expect(all.filter { $0.mark == .linked } == [.linked])
    }

    @Test func removalNoticeWarnsAboutPendingChanges() {
        let clean = FinderRemovalNotice.make(name: "Photos", pending: .none)
        #expect(!clean.warns)
        #expect(clean.confirm == "Remove from Finder")
        let waiting = FinderRemovalNotice.make(name: "Photos", pending: .some(count: 3, atLeast: false))
        #expect(waiting.warns)
        #expect(waiting.confirm == "Remove Anyway")
        #expect(waiting.message.hasPrefix("3 items haven't"))
        #expect(FinderRemovalNotice.make(name: "Photos", pending: .some(count: 1, atLeast: false)).message
            .hasPrefix("1 item hasn't"))
        #expect(FinderRemovalNotice.make(name: "Photos", pending: .some(count: 500, atLeast: true)).message
            .hasPrefix("At least 500 items"))
        let unknown = FinderRemovalNotice.make(name: "Photos", pending: .unknown)
        #expect(unknown.warns)
        #expect(unknown.message.contains("couldn't check"))
        #expect(FinderRemovalNotice.keptMessage(name: "Photos", path: "/Users/me/Kept").contains("/Users/me/Kept"))
    }
}
