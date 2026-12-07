public import Foundation

/// The background agent's registration as macOS reports it (`SMAppService.Status` in the app, mapped one to one), kept
/// here so the decision below is a pure function the tests cover for every status.
public enum AgentServiceStatus: Sendable, Hashable {
    /// Unregistered by the app (or by an older build).
    case notRegistered
    /// Registered and allowed: launchd starts it at login, and at once on registration.
    case enabled
    /// Registered, but off under System Settings ▸ General ▸ Login Items & Extensions, or waiting for the person's
    /// approval there. Only the person can turn it on.
    case requiresApproval
    /// macOS has no record of it. A clean install reports this for an agent it has never registered
    /// (backgroundtaskmanagementd logs "record not found"), so it means "not registered", never "can't be".
    case notFound
    /// A status this build doesn't know (`@unknown default`), with its raw value for the log.
    case unknown(Int)
}

/// What the app does about the agent after reading its status.
public enum AgentRegistrationAction: Sendable, Hashable {
    case register
    case unregister
    /// Nothing to change; `reason` says why, for the log.
    case none(reason: String)
}

/// The agent runs while any vault is in Finder (design/architecture.md §7), decided from (vaults in Finder, status).
public enum AgentRegistration {
    public static func action(hasDomains: Bool, status: AgentServiceStatus) -> AgentRegistrationAction {
        switch (hasDomains, status) {
        // Vaults in Finder and macOS doesn't run the agent: register. `.notFound` is a never-registered agent on a
        // first install (0.12.0 skipped it, so Finder went stale with Desktop closed).
        case (true, .notRegistered), (true, .notFound):
            .register
        case (true, .enabled):
            .none(reason: "registered")
        // Registering again neither turns it on nor asks again: the person turns it on in System Settings, which the
        // Finder tab links to.
        case (true, .requiresApproval):
            .none(reason: "needs approval in System Settings")
        // Unregistered so it no longer shows under Login Items with nothing to do.
        case (false, .enabled), (false, .requiresApproval):
            .unregister
        case (false, .notRegistered), (false, .notFound):
            .none(reason: "not registered, no vault in Finder")
        // Unknown to this build: neither registered nor unregistered on a guess; logged with its raw value.
        case (_, .unknown(let raw)):
            .none(reason: "unknown status \(raw)")
        }
    }

    /// How long without a check-in before a registered agent no longer counts as running: three missed minutes.
    public static let heartbeatWindow: TimeInterval = 3 * 60

    /// What Settings ▸ Finder shows about the agent. `failure`: the last register or unregister error, in the
    /// system's words; `heartbeat`: when the agent last finished a check (``AgentHeartbeat``).
    public static func state(hasDomains: Bool, status: AgentServiceStatus, failure: String?, heartbeat: Date?,
                             now: Date) -> AgentState {
        if let failure { return .failed(failure) }
        switch status {
        case .enabled:
            if let heartbeat, now.timeIntervalSince(heartbeat) <= heartbeatWindow { return .running(lastCheck: heartbeat) }
            return hasDomains ? .notRunning(lastCheck: heartbeat) : .notNeeded
        case .requiresApproval:
            return hasDomains ? .needsApproval : .notNeeded
        case .notRegistered, .notFound:
            return hasDomains ? .notRegistered : .notNeeded
        case .unknown(let raw):
            return hasDomains ? .failed("macOS reports a status this version doesn't know (\(raw)).") : .notNeeded
        }
    }
}

/// The agent as Settings ▸ Finder shows it.
public enum AgentState: Sendable, Hashable {
    /// No vault in Finder, so no agent is wanted.
    case notNeeded
    /// Registered and checked in within ``AgentRegistration/heartbeatWindow``.
    case running(lastCheck: Date)
    /// Registered and allowed, but no recent check-in (just registered, or launchd hasn't started it).
    case notRunning(lastCheck: Date?)
    /// Off in System Settings or waiting for approval there.
    case needsApproval
    /// Vaults are in Finder and the agent isn't registered (the registration hasn't happened or didn't take).
    case notRegistered
    /// Registering or unregistering failed, in the system's words.
    case failed(String)
}

/// When the agent last finished a check, in the App Group's defaults: the agent writes it every tick, the Finder tab
/// reads it to say whether the agent is running.
public enum AgentHeartbeat {
    static let key = "finder.agentHeartbeat"

    public static func record(_ date: Date, to defaults: some RemovalLogDefaults) {
        defaults.set(try? JSONEncoder().encode(date), forKey: key)
    }

    public static func read(_ defaults: some RemovalLogDefaults) -> Date? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Date.self, from: $0) }
    }
}
