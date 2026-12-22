public import VHContract
import Foundation

/// What the provider credential sheet holds while a person fills it in, and the requests it becomes:
/// `storage.apiKey.add`, `storage.apiKey.update` with only what changed, and `aws.setup`. The secret isn't kept here:
/// the sheet hands it over with the request and forgets it. The web console's CredentialForm is the reference.
public struct CredentialDraft: Hashable, Sendable {
    public typealias Add = Ws.Storage.ApiKey.Add.Payload
    public typealias Update = Ws.Storage.ApiKey.Update.Payload

    /// The stored credential being edited; nil for a new one.
    public let original: WsModel.APIKey?

    public var name: String
    public var provider: String
    public var endpoint: String
    public var region: String
    public var accessKey: String
    /// Roles Anywhere for a new credential; an existing one opens on what it uses.
    public var signIn: AwsSignIn
    public var arns: RolesAnywhereArns
    /// The bucket the setup in AWS covers. Not part of the credential.
    public var bucket = ""
    public var createBucket = false
    /// The node has `aws.setup`, and with it `roles_anywhere`. Without it the form is the access key's alone.
    public var rolesAnywhereAvailable: Bool

    public init(editing original: WsModel.APIKey? = nil, rolesAnywhereAvailable: Bool = false) {
        self.original = original
        name = original?.name ?? ""
        provider = original?.provider ?? ""
        endpoint = original?.endpoint ?? ""
        region = original?.region ?? ""
        accessKey = original?.accessKey ?? ""
        signIn = original?.signIn ?? .rolesAnywhere
        arns = RolesAnywhereArns(original?.rolesAnywhere)
        self.rolesAnywhereAvailable = rolesAnywhereAvailable || original?.signIn == .rolesAnywhere
    }

    // MARK: State

    /// Whether to ask how to sign in at all.
    public var offersSignIn: Bool { rolesAnywhereAvailable && provider == Add.Provider.aws.rawValue }

    public var usesRolesAnywhere: Bool { offersSignIn && signIn == .rolesAnywhere }

    /// An access key's secret must be typed unless the node already holds one.
    public var needsSecret: Bool { !usesRolesAnywhere && (original == nil || original?.signIn == .rolesAnywhere) }

    public var trimmedName: String { Self.trim(name) }
    public var trimmedBucket: String { Self.trim(bucket) }

    /// With Roles Anywhere an empty endpoint follows the region.
    public var endpointValid: Bool {
        let text = Self.trim(endpoint)
        return (text.isEmpty && usesRolesAnywhere) || text.wholeMatch(of: /(?i)https?:\/\/\S+/) != nil
    }

    public func isValid(hasSecret: Bool) -> Bool {
        guard !trimmedName.isEmpty, !provider.isEmpty, endpointValid else { return false }
        if usesRolesAnywhere { return arns.isValid }
        return !Self.trim(accessKey).isEmpty && (hasSecret || !needsSecret)
    }

    public func isChanged(hasSecret: Bool) -> Bool {
        guard let original else { return true }
        return update(secret: hasSecret ? "typed" : "") != Update(id: original.apiKeyID)
    }

    // MARK: Requests

    /// Nil for a provider this build can't name.
    public func add(secret: String) -> Add? {
        guard let chosen = Add.Provider(rawValue: provider) else { return nil }
        let endpoint = Self.trim(endpoint), region = Self.trim(region)
        var payload = Add(name: trimmedName, provider: chosen, region: region.isEmpty ? nil : region)
        if !endpoint.isEmpty { payload.endpoint = .value(endpoint) }
        if usesRolesAnywhere {
            payload.rolesAnywhere = .value(arns.config(updating: nil))
        } else {
            payload.accessKey = .value(Self.trim(accessKey))
            payload.secretAccessKey = .value(secret)
        }
        return payload
    }

    /// Only what differs from the stored credential; nil when there is none.
    public func update(secret: String) -> Update? {
        guard let original else { return nil }
        let endpoint = Self.trim(endpoint), region = Self.trim(region), access = Self.trim(accessKey)
        var payload = Update(id: original.apiKeyID)
        if trimmedName != original.name { payload.name = .value(trimmedName) }
        if provider != original.provider, let chosen = Update.Provider(rawValue: provider) {
            payload.provider = .value(chosen)
        }
        if endpoint != original.endpoint { payload.endpoint = .value(endpoint) }
        if region != original.region { payload.region = .value(region) }
        if usesRolesAnywhere {
            // Converting an access key sends the ARNs and nothing about the key: the node deletes the stored secret.
            if original.signIn != .rolesAnywhere || arns.trimmed != RolesAnywhereArns(original.rolesAnywhere) {
                payload.rolesAnywhere = .value(arns.config(updating: original.rolesAnywhere))
            }
        } else {
            if access != original.accessKey { payload.accessKey = .value(access) }
            if !secret.isEmpty { payload.secretAccessKey = .value(secret) }
        }
        return payload
    }

    // MARK: Setup in AWS

    /// What `aws.setup` still needs, in words; nil when it can be asked.
    public var setupMissing: String? {
        guard original == nil else { return nil }
        if trimmedName.isEmpty { return "Give the credential a name first." }
        return trimmedBucket.isEmpty ? "Name the bucket first." : nil
    }

    public var setup: Ws.Aws.Setup.Payload {
        var payload = Ws.Aws.Setup.Payload()
        if let original { payload.id = .value(original.apiKeyID) } else { payload.name = .value(trimmedName) }
        let region = Self.trim(region)
        if !region.isEmpty, region != "auto" { payload.region = .value(region) }
        if !trimmedBucket.isEmpty {
            payload.bucket = .value(trimmedBucket)
            payload.createBucket = createBucket
        }
        return payload
    }

    private static func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}
