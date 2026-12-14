import AppKit
import Foundation
import LocalAuthentication
import Observation
import VHCloud
import VHReports
import VHContract
import VHCore
import VHKeykit
import VHNodes
import VHTransport
import VHVault

/// The panes of the top-level "Vaulthalla Cloud" section (design/cloud-storage.md, "The Vaulthalla Cloud section").
/// Storage (usage, each vault's switch, the offer, leaving) shows servers with `cloud.storage.managed_remotes` only.
enum CloudSection: String, CaseIterable, Identifiable, Hashable, Codable {
    case account
    case servers
    case vaults
    case storage
    case recoveryKey

    var id: Self { self }

    var title: String {
        switch self {
        case .account: "Account"
        case .servers: "Servers"
        case .vaults: "Vaults"
        case .storage: "Storage"
        case .recoveryKey: "Recovery Key"
        }
    }

    var systemImage: String {
        switch self {
        case .account: "person.crop.circle"
        case .servers: "server.rack"
        case .vaults: "archivebox"
        case .storage: "externaldrive.badge.icloud"
        case .recoveryKey: "key.horizontal"
        }
    }
}

/// Vaulthalla Cloud in the app: this Mac's link, the account's servers and vaults across nodes, the account recovery
/// key and the plan. Hidden until the service opens: `defaults write sh.vaulthalla.app cloud.enabled -bool YES` shows
/// the section (as Settings ▸ Cloud did); a Mac already linked shows it too. Only the app calls the cloud, while the
/// section is visible or after a hand-off; nothing else in Desktop waits on it.
@MainActor
@Observable
final class CloudModel {
    enum Phase: Equatable {
        case unlinked
        case pending(code: String, fingerprint: String, expires: Date)
        case linked
    }

    /// What a paired node told about its link and its pin of the account key.
    struct NodeFacts: Equatable {
        var link: NodeMapping.NodeLink = .unknown
        var key: WsModel.CloudKeyStatus?
        var vaults: [NodeMapping.NodeVault] = []
        /// `cloud.storage.status`, on a node with the `cloud.storage.managed_remotes` capability.
        var storage: WsModel.CloudStorageStatus?
        var storageError: String?
    }

    /// The flow the Recovery Key pane is in.
    enum KeyFlow: Equatable {
        case idle
        /// A new key's recovery code shown once, until the person confirms an offline copy.
        case showingNewKey(code: String, groups: [Int])
        case waitingForApproval(code: String, url: URL?)
        case waitingForTransfer(code: String)
    }

    static var isEnabledByDefaults: Bool { UserDefaults.standard.bool(forKey: "cloud.enabled") }

    let environment: CloudEnvironment
    private(set) var phase: Phase = .unlinked
    var macName = Host.current().localizedName ?? "This Mac"
    private(set) var busy = false
    private(set) var message: String?
    private(set) var messageIsError = false

    private(set) var installation: CloudInstallation?
    private(set) var deployments: [CloudDeployment] = []
    private(set) var vaults: [CloudVault] = []
    private(set) var labels: [String: String] = [:]
    private(set) var coverage: [String: CloudRecoveryCoverage] = [:]
    private(set) var billing: CloudBilling?
    /// `GET /v1/storage` (nil while the cloud serves no storage routes): for vaults a Mac holds (Desktop-held vaults),
    /// who holds each and the holding Mac's key, read-only. This Mac requests no bucket key here: nothing would use
    /// one until Desktop syncs these vaults (`DeviceAccess` is ready for that).
    private(set) var storage: CloudStorage?
    private(set) var keyStatus: CloudAccount.KeyStatus?
    private(set) var unlocks: CloudKeyUnlocks?
    private(set) var holders: [CloudKeyHolder] = []
    private(set) var transfers: [CloudAccount.DeliverableTransfer] = []
    private(set) var restores: [CloudClient.Restore] = []
    private(set) var nodeFacts: [NodeID: NodeFacts] = [:]
    private(set) var keyFlow: KeyFlow = .idle
    /// A request (offline copy) the person was sent to the portal for.
    private(set) var openRequestID: String?
    private(set) var lastRefresh: Date?

    @ObservationIgnored private let items: LeasedAccountItems
    @ObservationIgnored private let client: CloudClient?
    @ObservationIgnored private let account: CloudAccount?
    @ObservationIgnored private var newKey: CloudAccount.NewKey?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored weak var app: AppModel?
    /// This Mac's approval keys: the app's own, handed in (they belong to the account's pairings, not to the cloud link).
    @ObservationIgnored let approvals: ApprovalKeys

    /// `approvals` is the app's (``AppModel/approvals``): the Cloud section signs with the same keys as everything else.
    init(lease: CredentialLease?, approvals: ApprovalKeys,
         environment: CloudEnvironment = .resolve(debug: CloudModel.isDebugBuild),
         items store: any AccountItemStore = KeychainAccountItemStore.standard(), transport: any CloudTransport = URLSessionCloudTransport()) {
        self.environment = environment
        let items = LeasedAccountItems(items: store, lease: lease)
        self.items = items
        self.approvals = approvals
        let client = try? CloudClient(endpoint: environment.api, store: AccountCloudLinkStore(items: items), transport: transport)
        self.client = client
        // Touch ID for every use of the key needs a signed build (an explicit access control); an unsigned
        // development build uses the enclave's default access instead.
        account = client.map {
            CloudAccount(client: $0, items: items,
                         holderKeys: HolderKeys(userPresence: AccountKeychain.accessGroup() != nil))
        }
        if let link = try? client?.link() {
            macName = link.name
            phase = link.state == .linked ? .linked : .unlinked
        }
    }

    static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// Whether this Mac can send a problem report: only while it is linked (design/mac-experience.md §8).
    var canSendReports: Bool { phase == .linked && client != nil }

    /// Sends one report, signed as this Mac, and returns the service's receipt.
    func sendReport(_ report: ReportDocument) async throws -> ReportReceipt {
        guard let client, phase == .linked else { throw CloudError.notLinked }
        struct Answer: Decodable { var report: ReportReceipt }
        let data = try await client.sendReport(try report.encoded())
        return try JSONDecoder().decode(Answer.self, from: data).report
    }

    /// Whether the section shows: the defaults switch, or a Mac already linked. This Mac's own vaults (those that left
    /// managed storage included) show in the This Mac section, whatever the cloud's.
    var isVisible: Bool { Self.isEnabledByDefaults || phase == .linked }
    var isOwner: Bool { items.role == .owner }

    // MARK: - messages

    private func report(_ text: String?, error: Bool = false) {
        message = text
        messageIsError = error
    }

    private func report(_ error: any Error) {
        if let e = error as? CloudError {
            report(e.message, error: true)
        } else if let e = error as? CredentialOwnershipError {
            report(e.description, error: true)
        } else if let e = error as? WsError {
            report(e.message, error: true)
        } else if let e = error as? DeviceApprovalError {
            report(Self.describe(e), error: true)
        } else if let e = error as? KeykitError {
            report("The recovery key couldn't be used (\(e.name)).", error: true)
        } else {
            report("\(error.localizedDescription)", error: true)
        }
    }

    static func describe(_ e: DeviceApprovalError) -> String {
        switch e {
        case .payloadMismatch: "The server's approval request didn't match this Mac's records. Nothing was signed."
        case .consoleApprovalRequired: "Approve this in the server's web console."
        case .notApproved(let state): "The approval was \(state)."
        case .keyUnavailable: "This Mac's approval key isn't available."
        }
    }

    private func run(_ work: () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do { try await work() } catch { report(error) }
    }

    // MARK: - linking

    func link() async {
        guard let client else { return report("This build has no Vaulthalla Cloud address.", error: true) }
        await run {
            let started = try await client.startLink(name: macName)
            phase = .pending(code: started.userCode, fingerprint: started.fingerprint, expires: started.expiresAt)
            report(nil)
            _ = openInBrowser(environment.linkApproval)
            while case .pending = phase {
                try await Task.sleep(for: .seconds(3))
                switch try await client.claimLink() {
                case .pending: continue
                case .linked:
                    phase = .linked
                    report("This Mac is linked.")
                    await refresh()
                case .denied:
                    phase = .unlinked
                    report("The link was denied.", error: true)
                case .expired:
                    phase = .unlinked
                    report("The code expired. Link again.", error: true)
                }
            }
        }
        if case .pending = phase { phase = .unlinked }
    }

    func cancelLink() {
        try? AccountCloudLinkStore(items: items).delete()
        phase = .unlinked
    }

    /// Unlinks this Mac. It keeps the recovery key's local copy only when no offline copy is confirmed and no other
    /// holder or passkey has it (design/cloud-storage.md, "Signing out": keys are never lost to a sign-out).
    func unlink() async {
        guard let client, let account else { return }
        await run {
            let status = try? await account.status()
            let others = holders.filter { $0.installationId != installation?.id }.count + (unlocks?.unlocks.count ?? 0)
            let safe = status?.held == nil || status?.offlineCopyConfirmedAt != nil || others > 0
            guard safe else {
                report("This Mac may be the only place your recovery key is. Save an offline copy first (Recovery Key ▸ Print or 1Password), then unlink.", error: true)
                return
            }
            try await client.unlink()
            // A bucket key this Mac kept for a vault it held is worthless once unlinked (the cloud revoked it).
            for v in storage?.vaults ?? [] { try? BucketKeyStore(items: items).delete(v.vaultUid) }
            try account.keys.deleteHeld()
            try? account.keys.deletePending()
            // The approval keys stay: they are this Mac's keys on its nodes, which still hold them, not the cloud's.
            phase = .unlinked
            clear()
            report("This Mac is no longer linked.")
        }
    }

    private func clear() {
        installation = nil
        deployments = []
        vaults = []
        labels = [:]
        coverage = [:]
        billing = nil
        storage = nil
        keyStatus = nil
        unlocks = nil
        holders = []
        transfers = []
        restores = []
        keyFlow = .idle
    }

    // MARK: - reading

    /// Everything the panes show: the cloud's lists, the key's state, and each paired node's answers.
    func refresh() async {
        guard phase == .linked, let client, let account else { return }
        await run {
            installation = try await client.installation()
            async let d = client.deployments()
            async let v = client.vaults()
            async let b = client.billing()
            async let k = account.status()
            deployments = try await d
            vaults = try await v
            billing = try? await b
            storage = try? await client.storage()
            keyStatus = try await k
            unlocks = try? await client.unlocks()
            holders = (try? await client.holders()) ?? []
            coverage = Dictionary(((try? await client.coverage()) ?? []).map { ($0.vaultUid, $0) }) { a, _ in a }
            transfers = (try? await account.deliverableTransfers()) ?? []
            restores = (try? await client.deliverable()) ?? []
            lastRefresh = .now
            await refreshNodes()
            if keyStatus?.pending != nil { await checkPendingKey() }
            if keyStatus?.transfer != nil { await checkTransfer() }
        }
        // This Mac's vaults that waited for the link open now; what the cloud says about creating and adopting is read.
        await desktopVaults?.refresh()
    }

    /// Asks each paired, connected node about its link, its pin and its vaults' uids.
    func refreshNodes() async {
        guard let app else { return }
        for node in app.nodes where node.pairing.isPaired {
            guard let transport = app.cloudTransport(for: node.id) else {
                nodeFacts[node.id] = NodeFacts()
                continue
            }
            var facts = NodeFacts()
            if await transport.commandSupport(.cloudLinkStatus) == .no {
                facts.link = .unsupported
            } else {
                do {
                    let s = try await transport.send(Ws.Cloud.Link.Status.self, payload: WsEmpty())
                    facts.link = s.linked ? .linked(deploymentID: s.deploymentID?.wrapped,
                                                    accountPublicID: s.accountPublicID?.wrapped) : .notLinked
                    if s.linked { facts.key = try? await transport.send(Ws.Cloud.Key.Status.self, payload: WsEmpty()) }
                } catch where error.isUnknownCommand {
                    facts.link = .unsupported
                } catch {
                    facts.link = .unknown
                }
            }
            // Server 1.23 carries vault_uid on every vault a user can see.
            if let list = try? await transport.send(Ws.Storage.Vault.Accessible.List.self, payload: WsNoPayload()) {
                facts.vaults = list.vaults.map { NodeMapping.NodeVault(id: $0.id, name: $0.name, uid: $0.vaultUid) }
            }
            if hasManagedStorage(node.id) {
                do {
                    facts.storage = try await transport.send(Ws.Cloud.Storage.Status.self, payload: WsNoPayload())
                } catch {
                    facts.storageError = error.message
                }
            }
            nodeFacts[node.id] = facts
        }
    }

    var mapping: NodeMapping.Result {
        let nodes = (app?.nodes ?? []).filter(\.pairing.isPaired).map { node in
            let facts = nodeFacts[node.id] ?? NodeFacts()
            return NodeMapping.Node(id: node.id, name: node.displayName, serverNodeID: node.serverNodeID, link: facts.link,
                                    vaults: facts.vaults)
        }
        return NodeMapping.map(deployments: deployments, vaults: vaults, nodes: nodes,
                               accountPublicID: installation?.accountPublicId ?? "")
    }

    /// Opens the vaults' names with the recovery key (one Touch ID).
    func openLabels() async {
        guard let account else { return }
        await run { labels = try await account.openLabels(vaults) }
    }

    // MARK: - billing

    func billingAction() async {
        guard let client, let billing else { return }
        await run {
            let kind = PlanWording.action(billing) == .choosePlan ? "checkout" : "portal"
            let handoff = try await client.billingHandoff(kind: kind)
            guard let url = URL(string: handoff.url), openInBrowser(url) else {
                throw CloudError.invalid("Vaulthalla Cloud sent a link that isn't the portal's. It wasn't opened.")
            }
            report("Continue in your browser. This page updates when you're done.")
            poll { [weak self] in
                guard let self, let client = self.client else { return true }
                let fresh = try await client.billing()
                defer { self.billing = fresh }
                return fresh != billing
            }
        }
    }

    /// Polls every few seconds for a few minutes (until `check` says done), then leaves Refresh to the person.
    private func poll(every interval: Duration = .seconds(4), for total: Duration = .seconds(300),
                      _ check: @escaping @MainActor () async throws -> Bool) {
        polling?.cancel()
        polling = Task { @MainActor in
            let deadline = ContinuousClock.now + total
            while !Task.isCancelled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: interval)
                if (try? await check()) == true { return }
            }
        }
    }

    @discardableResult
    func openInBrowser(_ url: URL) -> Bool {
        guard environment.mayOpen(url) else { return false }
        return NSWorkspace.shared.open(url)
    }

    // MARK: - the recovery key

    /// The recovery code typed in.
    func receive(recoveryCode: String) async {
        guard let account else { return }
        await run {
            let fingerprint = try await account.receive(recoveryCode: SecretBytes(Array(recoveryCode.utf8)))
            report("This Mac holds your recovery key (\(fingerprint.text)).")
            keyStatus = try await account.status()
        }
    }

    func requestTransfer() async {
        guard let account else { return }
        await run {
            let pending = try await account.requestTransfer()
            keyFlow = .waitingForTransfer(code: pending.code)
            report(nil)
            poll { [weak self] in
                guard let self else { return true }
                await self.checkTransfer()
                if case .waitingForTransfer = self.keyFlow { return false }
                return true
            }
        }
    }

    func checkTransfer() async {
        guard let account else { return }
        do {
            switch try await account.checkTransfer() {
            case .waiting:
                if let t = try await account.status().transfer { keyFlow = .waitingForTransfer(code: t.code) }
            case .received(let fingerprint):
                keyFlow = .idle
                report("This Mac holds your recovery key (\(fingerprint.text)).")
                keyStatus = try await account.status()
            case .closed(let status):
                keyFlow = .idle
                if status != "none" { report("The transfer was \(status). Ask again.", error: true) }
            }
        } catch {
            report(error)
        }
    }

    func cancelTransfer() async {
        guard let account else { return }
        await run {
            try await account.cancelTransfer()
            keyFlow = .idle
        }
    }

    /// Delivers a transfer after the person confirmed that the other device shows the same code.
    func deliver(_ transfer: CloudAccount.DeliverableTransfer) async {
        guard let account else { return }
        await run {
            try await account.deliver(transfer)
            report("Your recovery key was sent to \u{201C}\(transfer.transfer.requester.name)\u{201D}.")
            transfers = (try? await account.deliverableTransfers()) ?? []
        }
    }

    /// Delivers a restore with the account key after the person confirmed the restore code.
    func deliver(_ restore: CloudClient.Restore) async {
        guard let account, let client else { return }
        await run {
            let d = try await account.deliver(restore)
            let missing = d.missing.isEmpty ? "" : " Versions \(d.missing.map(String.init).joined(separator: ", ")) aren't covered by your recovery key."
            report("Delivered \(d.versions.count) key version(s) to \u{201C}\(restore.requesterName)\u{201D}.\(missing)")
            restores = (try? await client.deliverable()) ?? []
        }
    }

    /// Onboarding: a new key for an account without one, its code shown once.
    func startNewKey(rotation: Bool = false) async {
        guard let account else { return }
        await run {
            let new = rotation ? try await account.prepareRotation() : try await account.prepareFirstKey()
            let code = try new.recoveryCode()
            newKey = new
            // Shown once, to be written down: the only place the code exists as text.
            let text = code.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
            keyFlow = .showingNewKey(code: Self.grouped(text), groups: Self.checkGroups())
        }
    }

    /// The person saved the code (and typed back two of its groups): send the request and open the portal.
    func submitNewKey() async {
        guard let account, let new = newKey else { return }
        await run {
            let open = try await account.submit(new, offlineCopyConfirmed: true)
            newKey = nil
            let url = environment.keyRequest(open.request.id)
            keyFlow = .waitingForApproval(code: open.code, url: url)
            if let url { openInBrowser(url) }
            poll { [weak self] in
                guard let self else { return true }
                await self.checkPendingKey()
                if case .waitingForApproval = self.keyFlow { return false }
                return true
            }
        }
    }

    func discardNewKey() {
        newKey = nil
        keyFlow = .idle
    }

    func checkPendingKey() async {
        guard let account else { return }
        do {
            switch try await account.checkPendingKey() {
            case .waiting(let code)?:
                let id = try account.keys.pending()?.pendingRequestID
                keyFlow = .waitingForApproval(code: code, url: id.flatMap(environment.keyRequest))
            case .applied?:
                keyFlow = .idle
                keyStatus = try await account.status()
                if (keyStatus?.held?.generation ?? 1) > 1 {
                    // A rotation: each server holds the new generation pending until it is confirmed there.
                    report("Your new recovery key is set up on this Mac. Each server keeps the old key until you confirm the new one: under Servers, choose Use This Account's Recovery Key on each.")
                } else {
                    report("Your recovery key is set up on this Mac.")
                }
            case .closed(let status)?:
                keyFlow = .idle
                report("The request was \(status) in the portal.", error: true)
            case nil:
                break
            }
        } catch {
            report(error)
        }
    }

    /// Records an offline copy made after the key was created (printed, or saved to 1Password).
    func recordOfflineCopy() async {
        guard let account else { return }
        await run {
            let open = try await account.requestOfflineCopy()
            openRequestID = open.request.id
            if let url = environment.keyRequest(open.request.id) { openInBrowser(url) }
            report("Approve in your browser. Request code: \(open.code)")
        }
    }

    /// The recovery code, printed (one Touch ID). Printing is the offline copy this build offers besides writing it
    /// down; the 1Password copy waits for its helper operation.
    func printRecoveryCode() async {
        guard let account else { return }
        await run {
            let code = try await account.exportRecoveryCode()
            let text = code.withUnsafeBytes { Self.grouped(String(decoding: $0, as: UTF8.self)) }
            let fingerprint = keyStatus?.fingerprint?.text ?? ""
            RecoveryCodePrinter.print(code: text, fingerprint: fingerprint)
        }
    }

    // MARK: - servers: the pin of the account key

    /// "Use this account's recovery key on *nas*": `cloud.key.confirm` with this Mac's fingerprint, its `keys`
    /// step-up answered by the approval key. No digits are compared.
    func confirmKey(on node: Node) async {
        guard let app, let transport = app.cloudTransport(for: node.id), let fingerprint = keyStatus?.fingerprint else { return }
        await run {
            guard let context = ApprovalKeys.context(for: node) else {
                throw DeviceApprovalError.keyUnavailable
            }
            let signer = try approvals.signer(for: node.id)
            _ = try await DeviceApproval.send(Ws.Cloud.Key.Confirm.self, payload: .init(fingerprint: fingerprint.text),
                                              signer: signer, context: context, via: transport)
            report("\(node.displayName) now uses your account's recovery key.")
            await refreshNodes()
        }
    }

    /// Set Up Approvals on This Mac from the Cloud section: the same code as Devices › This Mac (``ApprovalKeys/setUp``).
    func setUpApprovals(on node: Node) async {
        guard let app, let transport = app.cloudTransport(for: node.id) else { return }
        await run {
            let outcome = try await approvals.setUp(on: node, via: transport) { waiting in report(waiting) }
            switch outcome {
            case .registered: report("Approvals are set up on \(node.displayName).")
            case .refused(let words): report("\(node.displayName) didn't take this Mac's approval key: \(words)", error: true)
            case .notApproved(let state): report("The approval was \(state). Nothing was set up.", error: true)
            case .consoleApprovalNeeded: report(ApprovalKeySetup.waiting(node: node.displayName), error: true)
            }
        }
    }

    struct RecoveryPolicyReview: Identifiable {
        struct Destination: Identifiable {
            let node: Node
            let deploymentID: String
            var id: NodeID { node.id }
        }

        let policy: SignedPolicy.Info
        let sha256: String
        let destinations: [Destination]
        var id: String { sha256 }
    }

    /// The reviewed recipients come from the signed Cloud policy verified against this Mac's account key.
    func reviewRecoveryPolicy(for id: NodeID) -> RecoveryPolicyReview? {
        guard let app, let status = keyStatus, let held = status.held?.statement,
              let accountID = installation?.accountPublicId, let signed = status.cloud?.policy,
              let signature = Base64URL.decode(signed.signature),
              let policy = try? SignedPolicy(policy: signed.policy, signature: signature).verify(against: held)
        else { return nil }
        let sha256 = policy.sha256.map { String(format: "%02x", $0) }.joined()
        let destinations = app.nodes.compactMap { node -> RecoveryPolicyReview.Destination? in
            guard let key = nodeFacts[node.id]?.key, key.accountPublicID == accountID,
                  let pending = key.waitingPolicy, pending.sha256 == sha256,
                  let deploymentID = key.deploymentID, ApprovalKeys.context(for: node) != nil,
                  app.nodeProtocols[node.id]?.capabilities?.contains("cloud.recovery_policy_confirmation") == true
            else { return nil }
            return .init(node: node, deploymentID: deploymentID)
        }
        guard destinations.contains(where: { $0.id == id }) else { return nil }
        return .init(policy: policy, sha256: sha256, destinations: destinations)
    }

    func confirmRecoveryPolicy(_ review: RecoveryPolicyReview, on selected: Set<NodeID>) async {
        let destinations = review.destinations.filter { selected.contains($0.id) }
        guard let app, !busy, !destinations.isEmpty else { return }
        await run {
            let authorization = await LocalAuthenticator().authenticate("Approve recovery policy \(review.policy.sequence)")
            guard case .passed(let authentication) = authorization else {
                if case .failed(let reason) = authorization { report(reason, error: true) }
                return
            }
            defer { authentication.invalidate() }

            var results: [String] = []
            var failures = 0
            for destination in destinations {
                try Task.checkCancellation()
                let name = destination.node.displayName
                guard let context = ApprovalKeys.context(for: destination.node),
                      let current = app.node(withID: destination.id),
                      ApprovalKeys.context(for: current) == context,
                      let transport = app.cloudTransport(for: destination.id)
                else {
                    results.append("\(name) — disconnected or pairing changed")
                    failures += 1
                    continue
                }
                do {
                    let target = "cloud.key.policy.confirm:\(destination.deploymentID):\(review.policy.sequence):\(review.sha256)"
                    let signer = try approvals.signer(for: destination.id, authenticatedBy: authentication)
                    _ = try await DeviceApproval.send(Ws.Cloud.Key.Policy.Confirm.self,
                        payload: .init(sha256: review.sha256, deploymentID: destination.deploymentID),
                        signer: signer, context: context, expecting: { $0 == target }, via: transport)
                    results.append("\(name) — applied")
                } catch {
                    failures += 1
                    if let approval = error as? DeviceApprovalError {
                        switch approval {
                        case .consoleApprovalRequired, .keyUnavailable:
                            results.append("\(name) — set up this Mac's approvals on this server")
                        default:
                            results.append("\(name) — \(Self.describe(approval))")
                        }
                    } else {
                        let message = (error as? WsError)?.message ?? error.localizedDescription
                        results.append("\(name) — \(message)")
                    }
                }
            }
            report(results.joined(separator: "\n"), error: failures > 0)
            await refreshNodes()
        }
    }

    // MARK: - managed storage (per server, `cloud.storage.*`)

    func hasManagedStorage(_ id: NodeID) -> Bool {
        app?.nodeProtocols[id]?.capabilities?.contains("cloud.storage.managed_remotes") == true
    }

    func canResolveStorageRequests(on id: NodeID) -> Bool {
        app?.nodeProtocols[id]?.capabilities?.contains("cloud.storage.enrollment_device_approval") == true
    }

    private func storageCall(_ node: Node, _ work: (any NodeTransport) async throws -> Void) async {
        guard let transport = app?.cloudTransport(for: node.id) else { return report("\(node.displayName) isn't connected.", error: true) }
        await run {
            try await work(transport)
            if let fresh = try? await transport.send(Ws.Cloud.Storage.Status.self, payload: WsNoPayload()) {
                nodeFacts[node.id, default: NodeFacts()].storage = fresh
            }
        }
    }

    private func sendStorageApproval<R: WsRequest>(_ request: R.Type, payload: R.Payload, on node: Node,
                                                  expecting: @escaping @Sendable (String) -> Bool,
                                                  via transport: any NodeTransport) async throws -> R.Response {
        let context = ApprovalKeys.context(for: node)
        let signer = try approvals.signer(for: node.id)
        do {
            return try await DeviceApproval.send(request, payload: payload, signer: signer, context: context,
                                                 expecting: expecting, via: transport)
        } catch DeviceApprovalError.consoleApprovalRequired {
            throw DeviceApprovalError.keyUnavailable
        }
    }

    func resolveStorageRequest(_ request: WsModel.CloudStorageRequest, approve: Bool, node: Node) async {
        guard canResolveStorageRequests(on: node.id), request.state == "pending" else { return }
        let object: String
        switch (request.kind, request.vaultID) {
        case ("vault", .some(let id)): object = "vault:\(id)"
        case ("new_vaults", nil): object = "new_vaults"
        default: return
        }
        let action = approve ? "approve" : "cancel"
        let target = "cloud.storage.request.\(action):\(request.id):\(object):\(request.accountKeyFingerprint)"
        await storageCall(node) { transport in
            if approve {
                _ = try await sendStorageApproval(Ws.Cloud.Storage.Request.Approve.self, payload: .init(requestID: request.id),
                                                  on: node, expecting: { $0 == target }, via: transport)
            } else {
                _ = try await sendStorageApproval(Ws.Cloud.Storage.Request.Cancel.self, payload: .init(requestID: request.id),
                                                  on: node, expecting: { $0 == target }, via: transport)
            }
            report(approve ? "Managed storage request approved." : "Managed storage request cancelled.")
        }
    }

    /// A vault's switch. Off with a bucket needs the vault's name as confirmation (the server fetches every file first).
    func setStorage(_ vault: WsModel.CloudStorageVault, on: Bool, node: Node) async {
        let payload = Ws.Cloud.Storage.Switch.Payload(vaultID: vault.vaultID, enabled: on,
                                                      confirm: on ? nil : .value(vault.vaultName))
        await storageCall(node) { t in
            if on {
                let target = "cloud.storage.switch:\(vault.vaultID)"
                _ = try await sendStorageApproval(Ws.Cloud.Storage.Switch.self, payload: payload, on: node,
                                                  expecting: { $0 == target }, via: t)
            } else {
                _ = try await t.send(Ws.Cloud.Storage.Switch.self, payload: payload)
            }
        }
    }

    func answerOffer(_ offered: [WsModel.CloudStorageVault], accept: Bool, node: Node) async {
        let ids = offered.map(\.vaultID).sorted()
        guard !ids.isEmpty else { return }
        await storageCall(node) { t in
            if accept {
                let target = "cloud.storage.offer.accept:\(ids.map(String.init).joined(separator: ","))"
                _ = try await sendStorageApproval(Ws.Cloud.Storage.Offer.Accept.self, payload: .init(vaultIDs: .value(ids)),
                                                  on: node, expecting: { $0 == target }, via: t)
            } else {
                _ = try await t.send(Ws.Cloud.Storage.Offer.Decline.self, payload: .init(vaultIDs: .value(ids)))
            }
        }
    }

    func setNewVaults(_ enabled: Bool, node: Node) async {
        let payload = Ws.Cloud.Storage.NewVaults.Payload(enabled: enabled)
        let pinned = nodeFacts[node.id]?.key?.pinned?.fingerprint
        await storageCall(node) { t in
            if enabled {
                let prefix = "cloud.storage.new_vaults:"
                _ = try await sendStorageApproval(Ws.Cloud.Storage.NewVaults.self, payload: payload, on: node,
                                                  expecting: { target in
                    guard target.hasPrefix(prefix) else { return false }
                    let fingerprint = String(target.dropFirst(prefix.count))
                    // The linked user may have permission to manage storage without access to the key status.
                    if let pinned { return fingerprint == pinned }
                    return (try? Fingerprint(text: fingerprint)) != nil
                }, via: t)
            } else {
                _ = try await t.send(Ws.Cloud.Storage.NewVaults.self, payload: payload)
            }
        }
    }

    func confirmEnded(node: Node) async {
        await storageCall(node) { t in _ = try await t.send(Ws.Cloud.Storage.Ended.Confirm.self, payload: WsNoPayload()) }
    }

    /// "Leave managed storage": the portal address the server returned (its ejection), else the portal itself;
    /// either is opened only on the portal's origin.
    func leaveManagedStorage(_ status: WsModel.CloudStorageStatus) {
        if case .string(let text)? = status.ejection?["portal_url"], let url = URL(string: text) {
            if !openInBrowser(url) { report("The server's address isn't the Vaulthalla Cloud portal's. It wasn't opened.", error: true) }
        } else {
            openInBrowser(environment.portal)
        }
    }

    // MARK: - Desktop-held vaults (a vault a Mac holds, wave 4)

    /// This Mac's own vaults (``AppModel/thisMacVaults``): the app owns them; nil unless ``DesktopVaultsFeature`` is on.
    /// The cloud's panes only add what the cloud knows to them, and list the account's vaults this Mac doesn't hold.
    var desktopVaults: DesktopVaultsModel? { app?.thisMacVaults }

    /// Vaulthalla Cloud as one backing and one recovery custody of this Mac's own vaults (design/lite-node.md, step 4):
    /// managed storage, and the account recovery key. The app composes them into ``DesktopVaultsModel``; nil without a
    /// client. `vaultItems`: the keychain group the app shares with the File Provider extension.
    func vaultServices(vaultItems: VaultItems) -> (backing: ManagedStorageBacking, custody: AccountKeyCustody)? {
        guard let client, let account else { return nil }
        return (ManagedStorageBacking(client: client, vaultItems: vaultItems), AccountKeyCustody(client: client, account: account, items: items))
    }

    /// The vaults of the account that a Mac holds, or that this Mac lost (released, taken off, given to another Mac,
    /// moved to a server: `released`, `moved_to`), as `GET /v1/storage` shows them.
    var macHeldVaults: [CloudStorage.Vault] {
        (storage?.vaults ?? []).filter { $0.desktop != nil || $0.movedTo != nil || $0.released != nil }
    }

    /// A vault's name: the one this Mac gave a Desktop-held vault it holds (its own record), else its sealed label
    /// opened with the recovery key (``openLabels()``); nil while neither is known.
    func vaultName(_ uid: String) -> String? { desktopVaults?.name(uid) ?? labels[uid] }

    /// Whether some vault has a sealed name this Mac hasn't opened yet (another installation's, or one from before).
    var hasUnopenedLabels: Bool {
        keyStatus?.holdsCurrent == true && vaults.contains { $0.label != nil && labels[$0.vaultUid] == nil }
    }

    /// The server holding `uid`, by name, from `GET /v1/vaults`' replicas.
    func serverHolding(_ uid: String) -> String? {
        guard let id = vaults.first(where: { $0.vaultUid == uid })?.replicas.first?.deploymentId else { return nil }
        return deployments.first { $0.id == id }?.name ?? "a server"
    }

    /// This Mac stops holding the vault (`DELETE /v1/vaults/{uid}/replica`): the cloud revokes its key and the vault
    /// waits, held by nobody, until the account holder places it again. Nothing on this Mac is deleted.
    func release(_ vault: CloudStorage.Vault) async {
        guard let client else { return }
        await run {
            do {
                try await client.releaseDesktopVault(vault.vaultUid)
            } catch {
                throw CloudError.invalid(DeviceAccessError.from(error).message)
            }
            try? BucketKeyStore(items: items).delete(vault.vaultUid)
            report("This Mac no longer holds the vault. The account holder can place it again in the portal.")
            storage = try? await client.storage()
        }
    }

    // MARK: - helpers

    static func grouped(_ code: String) -> String {
        stride(from: 0, to: code.count, by: 5).map { i in
            let start = code.index(code.startIndex, offsetBy: i)
            return String(code[start ..< (code.index(start, offsetBy: 5, limitedBy: code.endIndex) ?? code.endIndex)])
        }.joined(separator: "-").uppercased()
    }

    /// Two group numbers (1-based) the person types back before the key is sent.
    static func checkGroups() -> [Int] {
        Array((1 ... 6).shuffled().prefix(2)).sorted()
    }

    /// Whether `typed` matches groups `groups` of `code` (case and spacing ignored).
    static func matches(_ typed: [String], groups: [Int], of code: String) -> Bool {
        let parts = code.split(separator: "-").map { String($0).lowercased() }
        return zip(groups, typed).allSatisfy { group, text in
            group - 1 < parts.count && text.lowercased().filter { !$0.isWhitespace } == parts[group - 1]
        }
    }
}
