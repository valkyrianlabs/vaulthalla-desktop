import Foundation
import Darwin
import notify
import Synchronization

/// The app's word that what AI apps may do here changed (a grant, the lock, a vault, the app starting or stopping to
/// serve): a Darwin notification with no payload. A bridge that hears it lists the app's tools again and tells its AI
/// app (`notifications/tools/list_changed`) when they differ. Anyone of this user may post it; all it does is make a
/// bridge ask the app again, which decides as always.
public enum AgentToolsChanged {
    public static let name = "sh.vaulthalla.app.ai-tools-changed"

    public static func post() { notify_post(name) }

    /// Each notification as a value, until the stream is dropped.
    public static func stream() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            var token: Int32 = 0
            let status = notify_register_dispatch(name, &token, DispatchQueue.global(qos: .utility)) { _ in
                continuation.yield()
            }
            guard status == UInt32(NOTIFY_STATUS_OK) else {
                continuation.finish()
                return
            }
            let held = Mutex(token)
            continuation.onTermination = { _ in notify_cancel(held.withLock { $0 }) }
        }
    }
}
