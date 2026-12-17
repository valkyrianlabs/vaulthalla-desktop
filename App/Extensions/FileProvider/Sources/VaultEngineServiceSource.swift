import FileProvider
import Foundation
import os
import VHVaultEngine

/// The File Provider service a Desktop-held vault's domain vends (design/lite-node.md, "Vaults shown in Finder"):
/// while Finder shows the vault this extension holds its engine, so the app's AI-app tools send it requests the app has
/// already decided, and this runs them on that engine (``VaultEngineService/serve(_:on:)``, the code the app runs on
/// its own engine) and tells Finder what changed. It accepts only the app's connections (its code signature).
final class VaultEngineServiceSource: NSObject, NSFileProviderServiceSource, NSXPCListenerDelegate, @unchecked Sendable {
    let serviceName = NSFileProviderServiceName(VaultEngineService.name)
    private let host: ExtensionEngineHost
    private let changed: @Sendable () -> Void
    private let lock = NSLock()
    private var listener: NSXPCListener?
    private static let log = Logger(subsystem: "sh.vaulthalla.app", category: "fileprovider-engine-service")

    init(host: ExtensionEngineHost, changed: @escaping @Sendable () -> Void) {
        self.host = host
        self.changed = changed
    }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint {
        lock.withLock {
            if let listener { return listener.endpoint }
            let made = NSXPCListener.anonymous()
            made.delegate = self
            made.resume()
            listener = made
            return made.endpoint
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        if let requirement = VaultEngineService.requirement(for: VaultEngineService.appIdentifier) {
            connection.setCodeSigningRequirement(requirement)
        } else {
            #if !DEBUG
            Self.log.error("refused a connection: this build has no team to check the app by")
            return false
            #endif
        }
        connection.exportedInterface = VaultEngineService.interface()
        connection.exportedObject = Exported(host: host, changed: changed)
        connection.resume()
        return true
    }

    final class Exported: NSObject, VaultEngineXPC, @unchecked Sendable {
        let host: ExtensionEngineHost
        let changed: @Sendable () -> Void

        init(host: ExtensionEngineHost, changed: @escaping @Sendable () -> Void) {
            self.host = host
            self.changed = changed
        }

        func perform(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
            let host = host, changed = changed
            Task {
                let (data, didChange) = await VaultEngineService.serve(request, on: await host.openedVault())
                if didChange {
                    await host.noteChange()
                    changed()
                }
                reply(data)
            }
        }
    }
}
