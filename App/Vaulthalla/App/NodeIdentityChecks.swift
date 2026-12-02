import AppKit
import Foundation
import LocalAuthentication
import Observation
import VHAppLock
import VHContract
import VHCore
import VHNodes
import VHTransport

/// The nodes' identity checks as the app runs them (the server's design/core/identity-gates.md): a protected vault, or
/// a node that protects every vault, opens only once this Mac's sign-in there passed a check, answered with this
/// Mac's approval key (one Touch ID, Apple Watch or password prompt per node, shared by every request refused
/// meanwhile). All of it is off unless a vault or a node turns it on.
///
/// - **On demand.** Every app session answers a `step_up_required` family `identity` through its node's
///   ``IdentityCheckGate`` and sends the refused request once more (``NodeSession``), and a device lane's 403 on a
///   protected vault does the same (`NodeFileLanes`). No prompt shows while the app lock is locked or the app isn't in
///   front: the request then fails quietly with the reason.
/// - **At unlock.** With the app lock on, unlocking Vaulthalla answers every connected node that has a gate this
///   Mac's sign-in hasn't passed, signing with the unlock's own `LAContext`, so opening the app asks once.
/// - **At lock.** The app lock locking ends the check on every node (`auth.identity.lock`).
///
/// Cancelling never signs out or unpairs: the node is told (`auth.stepup.cancel`) and the vault stays locked.
@MainActor
@Observable
final class NodeIdentityChecks {
    /// What the app knows about one node's check.
    struct NodeState: Hashable {
        /// Until when the node said this Mac's sign-in is verified (sliding with use; nil: not verified, or unknown).
        var verifiedUntil: Date?
        /// When the check was last ended here (the app locked, Lock Now); a vault answer older than it is stale.
        var lockedAt: Date?
        /// While checks are paused after too many wrong answers.
        var pausedUntil: Date?
        /// A check is running (the prompt is up).
        var checking = false
    }

    private(set) var states: [NodeID: NodeState] = [:]
    /// The last quiet notice (a dismissed prompt, a pause), by node; the views that show a locked vault show it.
    private(set) var notices: [NodeID: String] = [:]

    @ObservationIgnored weak var app: AppModel?
    @ObservationIgnored private var gates: [NodeID: IdentityCheckGate] = [:]

    // MARK: Gates

    /// The node's gate, made on first use: what its session answers identity checks with.
    func gate(for id: NodeID) -> IdentityCheckGate {
        if let existing = gates[id] { return existing }
        let transport = SessionTransport { [weak self] in self?.app?.sessions?.session(for: id) }
        let name = app?.node(withID: id)?.displayName ?? "The node"
        let made = IdentityCheckGate(.init(
            transport: transport, node: name,
            key: { [weak self] in await self?.key(for: id) ?? .unavailable(IdentityCheckCopy.notInFront) },
            register: { [weak self] in await self?.registerKey(on: id, via: transport) ?? .consoleApprovalNeeded },
            mayPrompt: { [weak self] in await self?.promptBlocker() },
            finished: { [weak self] outcome, vaultID in await self?.finished(outcome, vaultID: vaultID, on: id) }))
        gates[id] = made
        return made
    }

    private func key(for id: NodeID, authenticatedBy context: LAContext? = nil) -> IdentityCheckKey {
        guard let approvals = app?.approvals, let node = app?.node(withID: id),
              let approval = ApprovalKeys.context(for: node)
        else { return .unavailable(IdentityCheckCopy.needsApprovalKey(node: app?.node(withID: id)?.displayName ?? "The node")) }
        guard approvals.hasKey(id) else { return .none }
        do {
            let signer = try context.map { try approvals.signer(for: id, authenticatedBy: $0) }
                ?? approvals.signer(for: id)
            return .ready(signer: signer, context: approval)
        } catch {
            return .unavailable(IdentityCheckCopy.couldNotSign(node: node.displayName))
        }
    }

    private func registerKey(on id: NodeID, via transport: any NodeTransport) async -> ApprovalKeySetup.Outcome {
        guard let approvals = app?.approvals, let node = app?.node(withID: id) else { return .consoleApprovalNeeded }
        do {
            return try await approvals.setUp(on: node, via: transport, waitForConsole: false) { _ in }
        } catch {
            return .refused(error.localizedDescription)
        }
    }

    /// Why no prompt may show now: the app lock is locked, or the app isn't in front.
    private func promptBlocker() -> String? {
        if app?.lock.isLocked == true { return IdentityCheckCopy.appLocked }
        if !NSApp.isActive { return IdentityCheckCopy.notInFront }
        return nil
    }

    private func finished(_ outcome: IdentityCheckOutcome, vaultID: Int64?, on id: NodeID) {
        var state = states[id] ?? NodeState()
        state.checking = false
        switch outcome {
        case .verified(let expiresAt):
            state.verifiedUntil = expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            state.lockedAt = nil
            state.pausedUntil = nil
            notices[id] = nil
            // Finder's protected vaults on the node come back (the extension shares this Mac's sign-in there).
            if app?.sessions != nil { Task { await FileProviderDomains().signal(node: id) } }
        case .cancelled:
            notices[id] = IdentityCheckCopy.cancelled
        case .paused(let seconds):
            state.pausedUntil = seconds.map { Date.now.addingTimeInterval(TimeInterval($0)) }
            notices[id] = IdentityCheckCopy.paused(seconds)
        case .failed(let why):
            notices[id] = why
        }
        states[id] = state
        refreshVaults(on: id)
    }

    /// Vault lists and the vault pages refetch after a check or a lock, so their lock states are the node's.
    private func refreshVaults(on id: NodeID) {
        guard let queries = app?.queries(for: id) else { return }
        queries.invalidate(prefix: "storage.vault")
        queries.invalidate(prefix: "vault.")
        queries.invalidate(prefix: "fs.")
    }

    // MARK: Actions

    /// Runs the node's check now (a locked vault's Unlock…), one prompt; joins one already running.
    @discardableResult
    func verify(on id: NodeID, vaultID: Int64? = nil) async -> IdentityCheckOutcome {
        states[id, default: NodeState()].checking = true
        notices[id] = nil
        return await gate(for: id).verify(vaultID: vaultID)
    }

    /// Ends this Mac's check on the node now: every protected vault there asks again.
    func lockNow(on id: NodeID) {
        guard let transport = app?.keyTransport(for: id) else { return }
        states[id, default: NodeState()].verifiedUntil = nil
        states[id, default: NodeState()].lockedAt = .now
        let gate = gate(for: id)
        Task {
            await gate.forget()
            await IdentityCheck.lock(via: transport)
            refreshVaults(on: id)
        }
    }

    /// The app lock unlocked with `context`: every connected node with a gate this sign-in hasn't passed is answered
    /// with that one authentication (no second prompt). Nodes run side by side; none waits for another.
    func unlocked(with context: LAContext) async {
        guard let app, let sessions = app.sessions else { return }
        await withTaskGroup(of: Void.self) { group in
            for id in sessions.nodeIDs {
                guard let transport = app.keyTransport(for: id), let session = sessions.session(for: id),
                      await session.supports(capability: .identityCheck) == .yes
                else { continue }
                let key = key(for: id, authenticatedBy: context)
                if case .none = key { continue } // a key is registered on demand, never behind an unlock
                let gate = gate(for: id)
                group.addTask {
                    guard await IdentityCheck.needsCheck(via: transport) else { return }
                    _ = await gate.verify(key: key, prompting: false)
                }
            }
        }
    }

    /// The app lock locked: ends the check on every node and forgets the last outcomes, so the next refusal asks.
    func locked() {
        guard let app, let sessions = app.sessions else { return }
        for id in sessions.nodeIDs {
            states[id, default: NodeState()].verifiedUntil = nil
            states[id, default: NodeState()].lockedAt = .now
            guard let transport = app.keyTransport(for: id) else { continue }
            let gate = gate(for: id)
            Task {
                await gate.forget()
                await IdentityCheck.lock(via: transport)
            }
        }
    }

    func dismissNotice(on id: NodeID) {
        notices[id] = nil
    }

    // MARK: Reading

    /// A vault's lock state from its `identity_check` (nil from a node without identity checks) and what this app saw
    /// happen since: a check that passed here unlocks it at once; Lock Now or the app lock locks it at once.
    func lockState(_ check: WsModel.VaultIdentityCheck?, on id: NodeID, now: Date = .now) -> VaultLockState {
        guard let check, check.required else { return .unprotected }
        let state = states[id]
        if let until = state?.verifiedUntil, until > now {
            return .unlocked(remaining: Int64(until.timeIntervalSince(now)))
        }
        if state?.lockedAt != nil, state?.verifiedUntil == nil { return .locked }
        return check.verified ? .unlocked(remaining: check.expiresIn) : .locked
    }

    func isChecking(_ id: NodeID) -> Bool { states[id]?.checking == true }

    #if DEBUG
    /// PREVIEW DATA and snapshots: a node whose check passed `remaining` seconds ago, or a notice.
    func seed(_ id: NodeID, verifiedFor remaining: TimeInterval? = nil, notice: String? = nil) {
        if let remaining { states[id, default: NodeState()].verifiedUntil = Date.now.addingTimeInterval(remaining) }
        if let notice { notices[id] = notice }
    }
    #endif
}

/// How a vault stands with its identity check.
enum VaultLockState: Hashable {
    /// No identity check (or a node without them).
    case unprotected
    /// Protected; this Mac's sign-in hasn't passed a check (or it lapsed).
    case locked
    /// Protected and open, for `remaining` more seconds without use (sliding; nil: the node didn't say).
    case unlocked(remaining: Int64?)

    var isProtected: Bool { self != .unprotected }
    var isLocked: Bool { self == .locked }

    var label: String {
        switch self {
        case .unprotected: ""
        case .locked: "Locked"
        case .unlocked(let remaining): IdentityCheckCopy.unlocked(remaining: remaining)
        }
    }

    var systemImage: String {
        switch self {
        case .unprotected: ""
        case .locked: "lock.fill"
        case .unlocked: "lock.open.fill"
        }
    }
}
