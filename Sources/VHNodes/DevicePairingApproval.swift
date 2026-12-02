public import Foundation
public import Observation
public import VHContract
public import VHCore
public import VHTransport

/// Approving another device's pairing request from this Mac (issue #96, the server's pairing.md §3 and design 8.4):
/// this Mac's Device session opens the node's pairing window (`device.pairing.open`), lists the requests that reach it
/// (`device.pairing.pending`) with each requesting device's name, platform, key fingerprint and three codes, and the
/// person approves one by picking the code the other device shows (`device.pairing.approve`), or declines it
/// (`device.pairing.deny`). Closing the sheet closes the window (`device.pairing.close`).
///
/// **RBAC.** The node decides and enforces: these commands pair a device to the account the session acts as, and need
/// what `vh device pair` needs (a person's account that may sign in: not a system-only or deactivated one); a scoped
/// device or a relayed session is refused them. ``availability(_:)`` only decides whether Desktop offers the action,
/// from what the node said about the account (`auth.isAuthenticated`) and this Mac's own device (`device.list`). A
/// refusal is shown in the node's words.
///
/// **Into another account.** A super admin may pair a new device into another account (device-approvals.md, "Into
/// another account"): the node says so with `may_pair_for_others` on `device.pairing.open` and `.pending`, and only
/// then does the sheet offer the choice. The window is opened for that account (`device.pairing.open {user_id}`), the
/// approval names it (`device.pairing.approve {…, user_id}`, the window's `owner_id`), the step-up target ends
/// `:user:<id>` (checked before this Mac signs), and the new device acts as that account, with its permissions,
/// never the approver's. Nothing changes for an account without the flag.
///
/// **The boundary.** The approval is a `device.trust` step-up bound to the request, its key, the chosen code and the
/// scope; this Mac's approval key answers it (Touch ID, Apple Watch or the password, ``ApprovalKeyPrompt``). Nothing is
/// approved without a code the person picked from the request's own choices. Never offered to an agent: the AI-apps
/// bridge refuses every pairing tool and command line (`ToolCatalog.isDevicePairing`).
public enum DevicePairingApproval {
    /// The commands the flow needs; a node lacking any of them doesn't get the action.
    public static let commands: [WsCommand] = [
        .devicePairingOpen, .devicePairingPending, .devicePairingApprove, .devicePairingDeny, .devicePairingClose,
    ]

    // MARK: - Who may

    /// The account this Mac acts as on the node, as `auth.isAuthenticated` reports it.
    public struct Account: Hashable, Sendable {
        public var id: Int64
        public var name: String
        public var isActive: Bool
        public var systemOnly: Bool

        public init(id: Int64, name: String, isActive: Bool, systemOnly: Bool) {
            self.id = id
            self.name = name
            self.isActive = isActive
            self.systemOnly = systemOnly
        }

        public init(_ user: WsModel.SessionUser) {
            self.init(id: user.id, name: user.name, isActive: user.isActive, systemOnly: user.systemOnly)
        }
    }

    /// This Mac's own device on the node, by its row in `device.list`.
    public enum ThisDevice: Hashable, Sendable {
        /// Not answered yet (or the list couldn't be read).
        case unknown
        /// No limit beyond the account's own (`destructive`, or a node from before scopes).
        case full
        /// Held to a scope, or paired through the relay: the node refuses it pairing commands.
        case limited(String)

        /// From the account's `device.list` rows: the one whose id is this Mac's.
        public init(devices: [WsModel.Device]?, deviceID: String?) {
            guard let devices, let deviceID,
                  let row = devices.first(where: { $0.deviceID.lowercased() == deviceID.lowercased() && !$0.revoked })
            else { self = .unknown; return }
            if row.pairedVia == WsModel.Device.PairedVia.relay { self = .limited("relay"); return }
            switch row.scope {
            case nil, WsModel.Device.Scope.destructive?: self = .full
            case let scope?: self = .limited(scope)
            }
        }
    }

    /// What Desktop knows when deciding whether to offer "Pair another device…".
    public struct Facts: Hashable, Sendable {
        public var isPaired: Bool
        public var isOnline: Bool
        /// What the session negotiated for each of ``commands`` (missing: unknown).
        public var commandSupport: [WsCommand: ProtocolSupport]
        /// nil until the node answered `auth.isAuthenticated`.
        public var account: Account?
        public var thisDevice: ThisDevice

        public init(isPaired: Bool, isOnline: Bool, commandSupport: [WsCommand: ProtocolSupport] = [:],
                    account: Account?, thisDevice: ThisDevice) {
            self.isPaired = isPaired
            self.isOnline = isOnline
            self.commandSupport = commandSupport
            self.account = account
            self.thisDevice = thisDevice
        }
    }

    public enum Hidden: Hashable, Sendable {
        case notPaired
        case offline
        /// The node's Vaulthalla lacks a pairing command.
        case olderNode
        /// The node hasn't said who this Mac acts as, or what this Mac's device may do, yet.
        case waitingForNode
        /// A system-only or deactivated account: the node refuses it pairing.
        case accountCannotPair
        /// This Mac's device is scoped or relayed: the node refuses it pairing.
        case limitedDevice
    }

    public enum Availability: Hashable, Sendable {
        /// Offer it, approving for this account.
        case available(account: Account)
        case hidden(Hidden)

        public var isAvailable: Bool { if case .available = self { true } else { false } }
    }

    /// Whether Desktop offers "Pair another device…". The node still enforces every rule.
    public static func availability(_ facts: Facts) -> Availability {
        guard facts.isPaired else { return .hidden(.notPaired) }
        guard facts.isOnline else { return .hidden(.offline) }
        if commands.contains(where: { facts.commandSupport[$0] == .no }) { return .hidden(.olderNode) }
        guard let account = facts.account else { return .hidden(.waitingForNode) }
        guard account.isActive, !account.systemOnly else { return .hidden(.accountCannotPair) }
        switch facts.thisDevice {
        case .unknown: return .hidden(.waitingForNode)
        case .limited: return .hidden(.limitedDevice)
        case .full: return .available(account: account)
        }
    }

    /// The facts the transport can answer (command support), with what the views read from the node.
    public static func commandSupport(via transport: any NodeTransport) async -> [WsCommand: ProtocolSupport] {
        var out: [WsCommand: ProtocolSupport] = [:]
        for command in commands { out[command] = await transport.commandSupport(command) }
        return out
    }

    // MARK: - The window

    /// The open window, and what to type on the other device.
    public struct Window: Hashable, Sendable {
        /// The node's clock, Unix seconds.
        public var expiresAt: Int64
        /// The node's clock minus this Mac's when the window was read: the countdown never trusts the local clock.
        public var skew: TimeInterval
        public var port: Int64
        /// Devices on other hosts can connect; else only a Desktop on the node itself can pair.
        public var remote: Bool
        /// Where the other device can reach the node, as it advertises itself (loopback left out unless that's all).
        public var addresses: [String]
        /// The `vaulthalla://pair` link carrying the node id, its key and those addresses (transfer protocol §1.2);
        /// nil from a node that doesn't say them.
        public var link: String?
        /// The account a device paired in this window acts as.
        public var ownerID: Int64
        /// That account's name, from a node that says it.
        public var ownerName: String?
        /// Whether this account may open a window for another account here (`may_pair_for_others`).
        public var mayPairForOthers: Bool

        public init(expiresAt: Int64, skew: TimeInterval, port: Int64, remote: Bool, addresses: [String], link: String?,
                    ownerID: Int64 = 0, ownerName: String? = nil, mayPairForOthers: Bool = false) {
            self.expiresAt = expiresAt
            self.skew = skew
            self.port = port
            self.remote = remote
            self.addresses = addresses
            self.link = link
            self.ownerID = ownerID
            self.ownerName = ownerName
            self.mayPairForOthers = mayPairForOthers
        }

        public init(_ answer: Ws.Device.Pairing.Open.Response, receivedAt: Date) {
            let candidates = answer.endpoints?.candidates ?? []
            let reachable = candidates.filter { $0.kind != Ws.Device.Pairing.Open.Response.Endpoints.Candidate.Kind.loopback }
            let shown = (reachable.isEmpty ? candidates : reachable).compactMap { candidate -> NodeEndpoint? in
                guard let port = UInt16(exactly: candidate.port), port > 0 else { return nil }
                return NodeEndpoint(host: candidate.host, port: port)
            }
            var seen = Set<NodeEndpoint>()
            let unique = shown.filter { seen.insert($0).inserted }
            let link = answer.serverSpkiSha256.flatMap { Hex.decode($0, length: 32) }.flatMap { pin in
                unique.isEmpty ? nil : PairLink(nodeID: answer.nodeID, serverSPKISHA256: pin, endpoints: unique).text
            }
            self.init(expiresAt: answer.window.expiresAt,
                      skew: TimeInterval(answer.serverTime) - receivedAt.timeIntervalSince1970,
                      port: answer.port, remote: answer.remote, addresses: unique.map(\.description), link: link,
                      ownerID: answer.window.ownerID, ownerName: answer.window.ownerName,
                      mayPairForOthers: answer.mayPairForOthers == true)
        }

        /// Seconds left at `now` (this Mac's clock), never negative.
        public func remaining(at now: Date) -> Int {
            max(0, Int(TimeInterval(expiresAt) - (now.timeIntervalSince1970 + skew)))
        }

        public func isExpired(at now: Date) -> Bool { remaining(at: now) == 0 }
    }

    // MARK: - Requests

    /// What the new device will be able to do once approved.
    public enum Access: Hashable, Sendable {
        /// No limit beyond the account's own.
        case full
        /// Held to a scope it asked for (read, or read and change).
        case scoped(DeviceScope)
        /// A web browser asking through Vaulthalla Cloud's relay: the node pairs it read-only.
        case relayReadOnly

        public init(requestedScope: String?, via: String?) {
            if via == Ws.Device.Pairing.Pending.Response.Request.Via.relay { self = .relayReadOnly; return }
            switch requestedScope.flatMap(DeviceScope.init(rawValue:)) {
            case nil, .destructive?: self = .full
            case let scope?: self = .scoped(scope)
            }
        }

        /// The scope sent with the approval, so the step-up binds exactly the access shown (nil: the node's default,
        /// which for these is what was shown).
        public var approvedScope: Ws.Device.Pairing.Approve.Payload.Scope? {
            if case .scoped(let scope) = self { Ws.Device.Pairing.Approve.Payload.Scope(rawValue: scope.rawValue) } else { nil }
        }

        public var title: String {
            switch self {
            case .full: "Full device"
            case .scoped(let scope): "Scoped device: \(scope.displayName.lowercased())"
            case .relayReadOnly: "Scoped device: read only, through Vaulthalla Cloud"
            }
        }
    }

    public struct Request: Identifiable, Hashable, Sendable {
        public var id: String
        /// The account the device would act as, from a node that says it.
        public var ownerID: Int64?
        public var name: String
        public var platform: String
        public var appVersion: String
        public var sourceIP: String
        /// The requesting device's key fingerprint (SHA-256 of its SPKI, 64 hex digits): its device id.
        public var fingerprint: String
        /// Six digits each, in the node's order: one is the code the device shows.
        public var codeChoices: [String]
        public var carriesApprovalKey: Bool
        public var access: Access
        public var expiresAt: Int64

        public init(_ r: Ws.Device.Pairing.Pending.Response.Request) {
            id = r.requestID
            ownerID = r.ownerID
            name = r.name
            platform = r.platform
            appVersion = r.appVersion
            sourceIP = r.sourceIP
            fingerprint = r.deviceID.lowercased()
            codeChoices = r.codeChoices.map(Self.digits)
            carriesApprovalKey = r.approvalKeyPresent == true
            access = Access(requestedScope: r.requestedScope, via: r.via)
            expiresAt = r.expiresAt
        }

        /// The boundary, stated before approval: who the device will act as and what it may do. `approver`, when
        /// the device is paired into another account than the approver's, is said too: the device never acts as them.
        public func boundary(account: String, node: String, approver: String? = nil) -> String {
            let device = name.isEmpty ? "This device" : "“\(name)”"
            let notYours = approver.map { $0 == account ? "" : ", not \($0)'s" } ?? ""
            let who = "\(device) will act as \(account) on \(node), with \(account)'s permissions\(notYours)"
            let what: String = switch access {
            case .full: "\(who): a full device, able to do anything \(account) can."
            case .scoped(let scope): "\(who), held to \(scope.displayName.lowercased()): \(scope.explanation)"
            case .relayReadOnly: "\(who), held to read only because it asks through Vaulthalla Cloud."
            }
            let key = carriesApprovalKey
                ? " It brings its own approval key, so it can confirm sensitive changes on its own owner's prompt."
                : " It brings no approval key: sensitive changes made from it wait for an approval in the web console."
            return what + key
        }

        static func digits(_ code: String) -> String { code.filter(\.isNumber) }
    }

    // MARK: - Flow

    public enum Decision: Hashable, Sendable {
        case paired(WsModel.Device)
        /// The code didn't match: the node declined the request.
        case wrongCode(name: String)
        case expired(name: String)
        case declined(name: String)

        public var text: String {
            switch self {
            case .paired(let device):
                "“\(device.name.isEmpty ? "The device" : device.name)” is paired with \(device.userName.isEmpty ? "your account" : device.userName)"
                    + (device.scope.map { $0 == "destructive" ? " as a full device." : ", held to \($0)." } ?? ".")
                    + " It finishes connecting on its own."
            case .wrongCode(let name):
                "That code didn't match, so the request from \(name) was declined. Start pairing again on that device."
            case .expired(let name):
                "The request from \(name) expired before it was decided. Start pairing again on that device."
            case .declined(let name): "Declined the request from \(name)."
            }
        }
    }

    public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
        case offline(String)
        /// The node refused, in its own words.
        case refused(String)
        /// The node asks for an approval this Mac's approval key can't give (none registered there yet).
        case needsApprovalKey(String)
        /// The approval wasn't given: Touch ID, the Watch or the password was cancelled, or the node's challenge didn't
        /// match this node.
        case notApproved(String)
        /// A code that isn't one of the request's choices: nothing was sent.
        case notAChoice

        public var description: String {
            switch self {
            case .offline(let name): "\(name) isn't connected."
            case .refused(let words): words
            case .needsApprovalKey(let name):
                "Approving needs this Mac's approval key on \(name). \(ApprovalKeySetup.hint(node: name)) Or approve this device in the web console."
            case .notApproved(let why): "Not approved: \(why)"
            case .notAChoice: "Pick one of the codes the request offers."
            }
        }

        static func from(_ error: WsError, name: String) -> Failure {
            switch error {
            case .disconnected, .timeout: .offline(name)
            default: .refused(error.message)
            }
        }
    }

    public enum Opened: Hashable, Sendable {
        case open(Window)
        /// Another user's window is open (only one per node), in the node's words.
        case busy(String)
    }

    /// Opens the window for the caller's own account, or with `userID` for another account (super admins).
    public static func open(via transport: any NodeTransport, name: String, userID: Int64? = nil, now: Date = .now) async
        -> Result<Opened, Failure>
    {
        do {
            let answer = try await transport.send(Ws.Device.Pairing.Open.self,
                                                  payload: .init(userID: userID.map { .value($0) }))
            return .success(.open(Window(answer, receivedAt: now)))
        } catch {
            if case .conflict(let words) = error { return .success(.busy(words)) }
            return .failure(.from(error, name: name))
        }
    }

    /// The window's expiry and its requests; nil when no window of this account's is open.
    public struct Pending: Hashable, Sendable {
        public var expiresAt: Int64
        public var skew: TimeInterval
        public var requests: [Request]
        public var ownerID: Int64 = 0
        public var ownerName: String?
        public var mayPairForOthers = false
    }

    public static func pending(via transport: any NodeTransport, name: String, now: Date = .now) async
        -> Result<Pending?, Failure>
    {
        do {
            let answer = try await transport.send(Ws.Device.Pairing.Pending.self, payload: WsNoPayload())
            guard let window = answer.window else { return .success(nil) }
            return .success(Pending(expiresAt: window.expiresAt,
                                    skew: TimeInterval(answer.serverTime) - now.timeIntervalSince1970,
                                    requests: answer.requests.map(Request.init), ownerID: window.ownerID,
                                    ownerName: window.ownerName, mayPairForOthers: answer.mayPairForOthers == true))
        } catch {
            return .failure(.from(error, name: name))
        }
    }

    /// Approves `request` with `code`, which must be one of its choices; the `device.trust` step-up is answered by
    /// `signer` (one prompt). The scope shown is the scope sent. `userID` approves it into another account (the
    /// window's `owner_id`): the step-up's target must then end `:user:<id>` before this Mac signs it.
    public static func approve(_ request: Request, code: String, userID: Int64? = nil, signer: (any ApprovalSigner)?,
                               context: ApprovalContext?, via transport: any NodeTransport, name: String) async
        -> Result<Decision, Failure>
    {
        let digits = Request.digits(code)
        guard request.codeChoices.contains(digits) else { return .failure(.notAChoice) }
        if let userID, let owner = request.ownerID, owner != userID {
            return .failure(.refused("That request would pair into another account than the one chosen."))
        }
        var expecting: (@Sendable (String) -> Bool)?
        if let userID {
            let suffix = ":user:\(userID)"
            expecting = { target in target.hasSuffix(suffix) }
        }
        do {
            let answer = try await DeviceApproval.send(
                Ws.Device.Pairing.Approve.self,
                payload: .init(requestID: request.id, code: digits, scope: request.access.approvedScope.map { .value($0) },
                               userID: userID.map { .value($0) }),
                signer: signer, context: context, expecting: expecting, via: transport)
            return .success(.paired(answer.device))
        } catch let error as DeviceApprovalError {
            switch error {
            case .consoleApprovalRequired, .keyUnavailable: return .failure(.needsApprovalKey(name))
            case .payloadMismatch: return .failure(.notApproved("the node's approval challenge didn't match \(name)."))
            case .notApproved(let state): return .failure(.notApproved(state))
            }
        } catch let error as WsError {
            if error.code == "approval_key_unavailable" { return .failure(.needsApprovalKey(name)) }
            switch error {
            case .invalid: return .success(.wrongCode(name: request.name))
            case .notFound: return .success(.expired(name: request.name))
            default: return .failure(.from(error, name: name))
            }
        } catch {
            // The signer's own error: the prompt was cancelled or failed.
            return .failure(.notApproved((error as NSError).localizedDescription))
        }
    }

    public static func deny(_ request: Request, via transport: any NodeTransport, name: String) async
        -> Result<Decision, Failure>
    {
        do {
            _ = try await transport.send(Ws.Device.Pairing.Deny.self, payload: .init(requestID: request.id))
            return .success(.declined(name: request.name))
        } catch {
            if case .notFound = error { return .success(.expired(name: request.name)) }
            return .failure(.from(error, name: name))
        }
    }

    public static func close(via transport: any NodeTransport) async {
        _ = try? await transport.send(Ws.Device.Pairing.Close.self, payload: .init())
    }
}

// MARK: - The sheet's state

/// One "Pair Another Device" sheet: opens the window, polls its requests every `interval` until it closes, and
/// settles one request at a time. The app supplies the signer (this Mac's approval key for the node) when an approval
/// needs it; a missing key is a ``DevicePairingApproval/Failure/needsApprovalKey(_:)``, never a silent failure.
@MainActor @Observable
public final class PairAnotherDevice {
    public enum State: Hashable, Sendable {
        case opening
        case open(DevicePairingApproval.Window)
        /// Another user's window is open there, in the node's words.
        case busy(String)
        /// Expired, closed elsewhere, or closed by an approval.
        case closed
        case failed(String)
    }

    public private(set) var state = State.opening
    public private(set) var requests: [DevicePairingApproval.Request] = []
    /// The request being approved or declined.
    public private(set) var working: String?
    /// The last decision, said beside the list.
    public private(set) var decision: DevicePairingApproval.Decision?
    public private(set) var problem: String?
    /// The account the window pairs into when it isn't the approver's own (a super admin's choice); nil: their own.
    public private(set) var forAccount: DevicePairingApproval.Account?
    /// Whether the node lets this account pair into another account (`may_pair_for_others`), as it last said.
    public private(set) var mayPairForOthers = false

    public let nodeName: String
    @ObservationIgnored private let transport: any NodeTransport
    @ObservationIgnored private let signer: @MainActor () -> (any ApprovalSigner)?
    @ObservationIgnored private let context: ApprovalContext?
    @ObservationIgnored private let interval: Duration
    /// What the polling interval runs on (tests: a clock of their own).
    @ObservationIgnored var clock = ClockTime(ContinuousClock())
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var owns = false
    /// Requests settled here: hidden at once, before the next poll drops them.
    @ObservationIgnored private var handled: Set<String> = []

    public init(nodeName: String, transport: any NodeTransport, context: ApprovalContext?,
                interval: Duration = .seconds(2), signer: @escaping @MainActor () -> (any ApprovalSigner)?) {
        self.nodeName = nodeName
        self.transport = transport
        self.context = context
        self.interval = interval
        self.signer = signer
    }

    public var isPaired: Bool { if case .paired? = decision { true } else { false } }

    /// Opens (or reopens, which extends) the window and watches its requests until it closes.
    public func start() {
        polling?.cancel()
        state = .opening
        problem = nil
        let transport = transport, name = nodeName, userID = forAccount?.id
        polling = Task { [weak self] in
            let opened = await DevicePairingApproval.open(via: transport, name: name, userID: userID)
            guard let self, !Task.isCancelled else { return }
            switch opened {
            case .success(.open(let window)):
                self.owns = true
                self.mayPairForOthers = window.mayPairForOthers || self.forAccount != nil
                self.state = .open(window)
            case .success(.busy(let words)):
                self.state = .busy(words)
                return
            case .failure(let failure):
                self.state = .failed(failure.description)
                return
            }
            while !Task.isCancelled {
                await self.poll()
                guard case .open = self.state else { return }
                try? await self.clock.sleep(self.interval)
            }
        }
    }

    /// One read of the window and its requests.
    public func poll() async {
        switch await DevicePairingApproval.pending(via: transport, name: nodeName) {
        case .success(let pending?):
            if case .open(var window) = state {
                window.expiresAt = pending.expiresAt
                window.skew = pending.skew
                state = .open(window)
            }
            mayPairForOthers = pending.mayPairForOthers || forAccount != nil
            requests = pending.requests.filter { !handled.contains($0.id) }
        case .success(nil):
            requests = []
            if case .open = state { state = .closed }
            owns = false
        case .failure(let failure):
            problem = failure.description
        }
    }

    public func approve(_ request: DevicePairingApproval.Request, code: String) async {
        let signer = signer()
        let userID = forAccount?.id
        await settle(request) { [transport, context, nodeName] in
            await DevicePairingApproval.approve(request, code: code, userID: userID, signer: signer, context: context,
                                                via: transport, name: nodeName)
        }
    }

    /// Pairs into `account` instead (nil: the approver's own): closes this window and opens one for it. Offered only
    /// while ``mayPairForOthers``; the node decides.
    public func pair(for account: DevicePairingApproval.Account?) async {
        guard account?.id != forAccount?.id, working == nil else { return }
        await close()
        forAccount = account
        requests = []
        decision = nil
        problem = nil
        handled = []
        start()
    }

    public func deny(_ request: DevicePairingApproval.Request) async {
        await settle(request) { [transport, nodeName] in
            await DevicePairingApproval.deny(request, via: transport, name: nodeName)
        }
    }

    private func settle(_ request: DevicePairingApproval.Request,
                        _ body: () async -> Result<DevicePairingApproval.Decision, DevicePairingApproval.Failure>) async {
        guard working == nil else { return }
        working = request.id
        problem = nil
        let result = await body()
        working = nil
        switch result {
        case .success(let decision):
            self.decision = decision
            handled.insert(request.id)
            requests.removeAll { $0.id == request.id }
            // The node closes the window when it approves one.
            if case .paired = decision {
                polling?.cancel()
                owns = false
                state = .closed
            }
        case .failure(let failure):
            problem = failure.description
        }
    }

    /// Starts over after a pairing: a new window for the next device.
    public func pairAnother() {
        decision = nil
        handled = []
        start()
    }

    /// Stops watching and closes the window this sheet opened.
    public func close() async {
        polling?.cancel()
        polling = nil
        guard owns else { return }
        owns = false
        await DevicePairingApproval.close(via: transport)
    }
}

extension PairLink {
    /// The link as text (`vaulthalla://pair?node=…&spki=…&endpoints=…`), what the web console's dialog shows.
    public var text: String? {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "pair"
        var items: [URLQueryItem] = []
        if let nodeID { items.append(URLQueryItem(name: "node", value: nodeID)) }
        if let serverSPKISHA256 { items.append(URLQueryItem(name: "spki", value: Hex.encode(serverSPKISHA256))) }
        items.append(URLQueryItem(name: "endpoints", value: endpoints.map(\.description).joined(separator: ",")))
        components.queryItems = items
        return components.string
    }
}
