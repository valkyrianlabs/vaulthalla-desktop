import Foundation
public import VHContract
public import VHTransport

/// Identity checks before protected vaults open (the server's design/core/identity-gates.md): a vault, or the whole
/// node, can ask a person to prove again who they are before its contents open. One answer covers every protected
/// vault on that node for an idle period (default 10 minutes), for this Mac's whole sign-in there (its socket and its
/// HTTP lanes). This Mac answers with its approval key: `device.approval.challenge {family: identity}` (no target), the
/// payload checked byte for byte, one Touch ID, Apple Watch or password prompt, `device.approval.submit`.
///
/// Cancelling or failing never signs anything out or unpairs: the node just keeps the vault closed. Every new read here
/// tolerates a node without `auth.identity_check` (nothing is sent there, and nothing shows a gate).
public enum IdentityCheck {
    /// The step-up family.
    public static let family = "identity"
    /// What a request the person's dismissed check refused ends with (``NodeSession`` raises it as a `refused`).
    public static let cancelledCode = "identity_check_cancelled"
    /// Five wrong answers within 15 minutes pause checks for that sign-in (the node's own code).
    public static let pausedCode = "identity_check_paused"
    /// A check that couldn't run (no approval key, the node's console wanted, a payload this Mac won't sign).
    public static let failedCode = "identity_check_failed"
    /// An agent's session: the node never lets one answer (the node's own code).
    public static let personRequiredCode = "identity_check_required_person"

    /// Whether `error` is one of the identity check's own outcomes (so a view says it quietly, not as a failure).
    public static func isIdentityOutcome(_ error: WsError) -> Bool {
        switch error.code {
        case cancelledCode?, pausedCode?, failedCode?, personRequiredCode?: true
        case "step_up_required"?:
            if case .stepUpRequired(let stepUp, _) = error { stepUp.isIdentityCheck } else { false }
        default: false
        }
    }

    /// Answers one identity check with the approval key: asks for a challenge of family `identity`, checks the node
    /// named that family, no target and exactly the payload this Mac builds from what it knows, signs it (the prompt)
    /// and submits. Returns the check's end as the node said it (Unix seconds, sliding with use).
    ///
    /// Throws ``DeviceApprovalError/payloadMismatch`` before anything is signed when the challenge is for anything
    /// else; the node's `WsError` (`approval_key_unavailable`, `identity_check_paused`, ...); the signer's own error
    /// when the prompt was dismissed.
    public static func verify(signer: any ApprovalSigner, context: ApprovalContext,
                              via transport: any NodeTransport) async throws -> Int64 {
        let c = try await transport.send(Ws.Device.Approval.Challenge.self, payload: .init(family: .identity))
        guard c.family == family, c.target.isEmpty, let challenge = DeviceApproval.hex(c.challenge),
              let expected = DeviceApproval.payload(context, challenge: challenge, family: c.family, target: c.target,
                                                    expiresAt: c.expiresAt),
              Data(base64Encoded: c.payloadB64) == expected
        else { throw DeviceApprovalError.payloadMismatch }
        let signature = try signer.sign(expected)
        let answer = try await transport.send(
            Ws.Device.Approval.Submit.self,
            payload: .init(challengeID: c.challengeID, signatureB64: signature.base64EncodedString()))
        guard answer.family == family else { throw DeviceApprovalError.payloadMismatch }
        return answer.expiresAt
    }

    /// Ends this Mac's identity check on the node now (`auth.identity.lock`): every protected vault there asks again.
    /// Nothing is sent to a node without the capability; failures are ignored (the check lapses by itself).
    public static func lock(via transport: any NodeTransport) async {
        guard await transport.capabilitySupport(.identityCheck) == .yes else { return }
        _ = try? await transport.send(Ws.Auth.Identity.Lock.self, payload: WsNoPayload())
    }

    /// Tells the node the person dismissed the prompt (`auth.stepup.cancel`, audited there). Never signs anything out.
    public static func reportCancel(vaultID: Int64?, via transport: any NodeTransport) async {
        guard await transport.capabilitySupport(.identityCheck) == .yes else { return }
        _ = try? await transport.send(Ws.Auth.Stepup.Cancel.self,
                                      payload: .init(family: .identity, vaultID: vaultID.map { .value($0) }))
    }

    /// This Mac's identity check on the node; nil on a node without identity checks (or when it can't say).
    public static func status(via transport: any NodeTransport) async -> Ws.Auth.Identity.Status.Response? {
        guard await transport.capabilitySupport(.identityCheck) == .yes else { return nil }
        return try? await transport.send(Ws.Auth.Identity.Status.self, payload: WsNoPayload())
    }

    /// Whether the node has any gate this Mac's sign-in hasn't passed: the node-wide one, or a vault this account
    /// reaches that asks for one. False on a node without identity checks, on a verified sign-in, and for a session
    /// that can never answer one.
    public static func needsCheck(via transport: any NodeTransport) async -> Bool {
        guard let status = await status(via: transport), status.canVerify, !status.verified else { return false }
        if status.allVaults { return true }
        guard let list = try? await transport.send(Ws.Storage.Vault.Accessible.List.self, payload: WsNoPayload())
        else { return false }
        return list.vaults.contains { $0.identityCheck?.required == true }
    }

    /// A device lane answered 403 for `vaultID` (URLSession drops that body, so it can't say why): whether the reason
    /// is an identity check this sign-in hasn't passed, asked over the socket. False on a node without identity
    /// checks, a verified sign-in, or a vault that doesn't ask for one (a real refusal).
    public static func laneRefusalIsIdentityCheck(vaultID: Int64, via transport: any NodeTransport) async -> Bool {
        guard let status = await status(via: transport), status.canVerify, !status.verified else { return false }
        if status.allVaults { return true }
        guard let list = try? await transport.send(Ws.Storage.Vault.Accessible.List.self, payload: WsNoPayload())
        else { return false }
        return list.vaults.first { $0.id == vaultID }?.identityCheck?.required == true
    }
}

/// How one identity check went.
public enum IdentityCheckOutcome: Sendable, Equatable {
    /// The node took the answer: every protected vault there opens until `expiresAt` (Unix seconds, sliding).
    case verified(expiresAt: Int64?)
    /// The person dismissed the prompt; the node was told and nothing else changed.
    case cancelled
    /// Checks are paused after too many wrong answers, for this many seconds when the node said.
    case paused(retryAfterSeconds: Int64?)
    /// The check couldn't run, in plain words (no approval key the node takes, a payload this Mac won't sign, the
    /// app locked or not in front).
    case failed(String)

    public var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }
}

/// What answers a node's identity check for a session (``NodeSession/setIdentityResponder(_:)``).
public protocol IdentityCheckResponder: Sendable {
    /// Runs (or joins) the identity check `stepUp` asks for. Only `.verified` lets the refused request run again.
    func respond(to stepUp: WsStepUp) async -> IdentityCheckOutcome
}

/// The approval key a check signs with, as the app finds it.
public enum IdentityCheckKey: Sendable {
    case ready(signer: any ApprovalSigner, context: ApprovalContext)
    /// This Mac has no approval key for the node: one is registered inline when the node takes it without its console.
    case none
    /// This Mac can't answer the node's approvals, in plain words.
    case unavailable(String)
}

/// One node's identity checks, one prompt at a time: every refusal that arrives while a check runs joins it, and one
/// that arrives just after it finished (a request sent before the answer landed) shares its outcome, so a page that
/// sends ten requests at once asks once. A dismissed prompt is reported to the node (`auth.stepup.cancel`).
public actor IdentityCheckGate: IdentityCheckResponder {
    public struct Environment: Sendable {
        public var transport: any NodeTransport
        /// The node's approval key now.
        public var key: @Sendable () async -> IdentityCheckKey
        /// Registers a first approval key without the node's web console (stored only once the node took it).
        public var register: @Sendable () async -> ApprovalKeySetup.Outcome
        /// Whether a prompt may be shown now (the app is in front and unlocked); its sentence when not.
        public var mayPrompt: @Sendable () async -> String?
        /// Told every finished check's outcome (the app's lock states and notices).
        public var finished: @Sendable (IdentityCheckOutcome, _ vaultID: Int64?) async -> Void
        /// The node's name, for sentences.
        public var node: String

        public init(transport: any NodeTransport, node: String,
                    key: @escaping @Sendable () async -> IdentityCheckKey,
                    register: @escaping @Sendable () async -> ApprovalKeySetup.Outcome = { .consoleApprovalNeeded },
                    mayPrompt: @escaping @Sendable () async -> String? = { nil },
                    finished: @escaping @Sendable (IdentityCheckOutcome, Int64?) async -> Void = { _, _ in }) {
            self.transport = transport
            self.node = node
            self.key = key
            self.register = register
            self.mayPrompt = mayPrompt
            self.finished = finished
        }
    }

    private let environment: Environment
    /// How long a finished check's outcome answers refusals that arrive after it without asking again.
    private let reuseWindow: Duration
    private var running: Task<IdentityCheckOutcome, Never>?
    private var last: (outcome: IdentityCheckOutcome, at: ContinuousClock.Instant)?

    public init(_ environment: Environment, reuseWindow: Duration = .seconds(3)) {
        self.environment = environment
        self.reuseWindow = reuseWindow
    }

    public func respond(to stepUp: WsStepUp) async -> IdentityCheckOutcome {
        await verify(vaultID: stepUp.vaultID)
    }

    /// Runs the check, or joins the one running. `key` signs instead of the stored key's own prompt (the app lock's
    /// evaluated context, so unlocking asks once); `prompting` false skips ``Environment/mayPrompt``.
    public func verify(vaultID: Int64? = nil, key override: IdentityCheckKey? = nil,
                       prompting: Bool = true) async -> IdentityCheckOutcome {
        if let running { return await running.value }
        if let last, ContinuousClock.now - last.at < reuseWindow { return last.outcome }
        let environment = environment
        let task = Task { await Self.run(environment, vaultID: vaultID, key: override, prompting: prompting) }
        running = task
        let outcome = await task.value
        running = nil
        last = (outcome, .now)
        await environment.finished(outcome, vaultID)
        return outcome
    }

    /// Forgets the last outcome (the app locked, or the check was ended on purpose), so the next refusal asks.
    public func forget() {
        last = nil
    }

    private static func run(_ environment: Environment, vaultID: Int64?, key override: IdentityCheckKey?,
                            prompting: Bool) async -> IdentityCheckOutcome {
        if prompting, let why = await environment.mayPrompt() { return .failed(why) }
        var key: IdentityCheckKey
        if let override { key = override } else { key = await environment.key() }
        var registered = false
        while true {
            switch key {
            case .unavailable(let why):
                return .failed(why)
            case .none:
                guard !registered else { return .failed(IdentityCheckCopy.needsApprovalKey(node: environment.node)) }
                registered = true
                switch await environment.register() {
                case .registered: key = await environment.key()
                case .refused(let why): return .failed(why)
                case .notApproved, .consoleApprovalNeeded:
                    return .failed(IdentityCheckCopy.needsApprovalKey(node: environment.node))
                }
            case .ready(let signer, let context):
                switch await attempt(environment, signer: signer, context: context, vaultID: vaultID) {
                case .done(let outcome):
                    return outcome
                case .noKeyOnNode:
                    // The node has no key for this Mac any more: register one once, then try again.
                    if registered { return .failed(IdentityCheckCopy.needsApprovalKey(node: environment.node)) }
                    key = .none
                }
            }
        }
    }

    private enum Attempt {
        case done(IdentityCheckOutcome)
        /// `approval_key_unavailable`: the node holds no approval key for this Mac.
        case noKeyOnNode
    }

    private static func attempt(_ environment: Environment, signer: any ApprovalSigner, context: ApprovalContext,
                                vaultID: Int64?) async -> Attempt {
        let transport = environment.transport
        let node = environment.node
        do {
            return .done(.verified(expiresAt: try await IdentityCheck.verify(signer: signer, context: context,
                                                                             via: transport)))
        } catch let error as DeviceApprovalError {
            switch error {
            case .payloadMismatch: return .done(.failed(IdentityCheckCopy.challengeMismatch(node: node)))
            case .consoleApprovalRequired, .keyUnavailable, .notApproved:
                return .done(.failed(IdentityCheckCopy.needsApprovalKey(node: node)))
            }
        } catch let error as WsError {
            switch error.code {
            case "approval_key_unavailable"?: return .noKeyOnNode
            case IdentityCheck.pausedCode?:
                return .done(.paused(retryAfterSeconds: await IdentityCheck.status(via: transport)?.pausedFor))
            case "console_approval_required"?: return .done(.failed(IdentityCheckCopy.needsApprovalKey(node: node)))
            default: break
            }
            if case .cancelled = error { return .done(.cancelled) }
            return .done(.failed(error.message))
        } catch {
            // The signer's own error: a dismissed prompt is a cancel; any other failure to sign is said as one.
            if error is CancellationError || PresenceAwareOpener.isUserCancel(error) {
                await IdentityCheck.reportCancel(vaultID: vaultID, via: transport)
                return .done(.cancelled)
            }
            return .done(.failed(IdentityCheckCopy.couldNotSign(node: node)))
        }
    }
}

/// The identity check's sentences, in one place for the app and its tests.
public enum IdentityCheckCopy {
    public static let cancelled = "Identity check cancelled. The vault stays locked; open it again when you're ready."

    public static func paused(_ seconds: Int64?) -> String {
        guard let seconds, seconds > 0 else {
            return "Identity checks are paused after too many failed attempts. Try again in a few minutes."
        }
        let minutes = max(1, (seconds + 59) / 60)
        return "Identity checks are paused after too many failed attempts. Try again in \(minutes) minute\(minutes == 1 ? "" : "s")."
    }

    public static func needsApprovalKey(node: String) -> String {
        "\(node) needs this Mac's approval key for identity checks. " + ApprovalKeySetup.hint(node: node)
    }

    public static func challengeMismatch(node: String) -> String {
        "\(node) asked this Mac to sign something that isn't an identity check, so nothing was signed."
    }

    public static func couldNotSign(node: String) -> String {
        "This Mac couldn't sign the identity check for \(node). Try again."
    }

    public static let appLocked = "Unlock Vaulthalla to run the identity check."
    public static let notInFront = "Open Vaulthalla to run the identity check."

    /// "Unlocked for 8 more minutes" / "Unlocked for less than a minute".
    public static func unlocked(remaining seconds: Int64?) -> String {
        guard let seconds else { return "Unlocked" }
        if seconds < 60 { return "Unlocked for less than a minute" }
        let minutes = seconds / 60
        return "Unlocked for \(minutes) more minute\(minutes == 1 ? "" : "s")"
    }

    /// The S3 gateway's warning when the server sent none (an older shape): the server's sentence, word for word.
    public static let s3Warning = "The S3 gateway bypasses the identity check and is not recommended for protected vaults."
    public static let sharesWarning = "Share links bypass the identity check: anyone with a link opens what it shares without one."
}

extension NodeSession {
    /// Answers the identity check `stepUp` asks for with the session's responder (``setIdentityResponder(_:)``); throws
    /// what the refused request should end with when it didn't pass (the step-up itself without a responder).
    func answerIdentityCheck(_ stepUp: WsStepUp, message: String) async throws(WsError) {
        guard let responder = identityResponder else { throw .stepUpRequired(stepUp, message: message) }
        switch await responder.respond(to: stepUp) {
        case .verified: return
        case .cancelled: throw .refused(code: IdentityCheck.cancelledCode, message: IdentityCheckCopy.cancelled)
        case .paused(let seconds): throw .refused(code: IdentityCheck.pausedCode, message: IdentityCheckCopy.paused(seconds))
        case .failed(let why): throw .refused(code: IdentityCheck.failedCode, message: why)
        }
    }

    /// A device lane answered 403 for `vaultID`: when that is an identity check this sign-in hasn't passed, runs it
    /// (one prompt, shared) and answers whether the transfer may run again; nil when the 403 wasn't an identity check.
    /// When the check didn't pass, its sentence.
    public func identityCheckAfterLaneRefusal(vaultID: Int64) async -> Result<Void, WsError>? {
        guard identityResponder != nil,
              await IdentityCheck.laneRefusalIsIdentityCheck(vaultID: vaultID, via: self)
        else { return nil }
        do throws(WsError) {
            try await answerIdentityCheck(WsStepUp(family: IdentityCheck.family, target: nil,
                                                   methods: ["device_approval"], vaultID: vaultID), message: "")
            return .success(())
        } catch {
            return .failure(error)
        }
    }
}
