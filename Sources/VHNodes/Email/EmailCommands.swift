public import VHContract
public import VHTransport

/// Saves email settings: the settings first, then the provider's key, which is stored with a command of its own. Settings
/// that are refused leave everything as it was, the key included.
public struct EmailCommands: Sendable {
    public enum Outcome: Hashable, Sendable {
        case saved
        /// The settings are saved, the provider's key isn't.
        case keyRefused(WsError)
        /// Nothing was changed.
        case refused(WsError)
        /// The server wants a person to confirm it in its own web console. Nothing was changed.
        case needsConsole
    }

    public let transport: any NodeTransport

    public init(_ transport: any NodeTransport) { self.transport = transport }

    public func save(_ change: EmailChange) async -> Outcome {
        if let settings = change.settings {
            do throws(WsError) {
                _ = try await transport.send(Ws.Email.Config.Update.self, payload: settings)
            } catch {
                return refused(error)
            }
        }
        if let key = change.key {
            do throws(WsError) {
                _ = try await transport.send(Ws.Email.Provider.Secret.Set.self, payload: key)
            } catch {
                return change.settings == nil ? refused(error) : .keyRefused(error)
            }
        }
        return .saved
    }

    private func refused(_ error: WsError) -> Outcome {
        if case .stepUpRequired = error { .needsConsole } else { .refused(error) }
    }
}
