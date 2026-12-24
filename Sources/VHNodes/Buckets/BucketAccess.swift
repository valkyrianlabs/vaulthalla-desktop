public import Foundation
public import VHContract
public import VHTransport

// A credential that doesn't get to the bucket chosen for it. An AWS credential that signs in with IAM Roles Anywhere
// has a role with a policy for one bucket (the server's aws/Setup.cpp), so using it for a second vault is refused by AWS
// until that role allows the second bucket too. Setting the credential up again in AWS doesn't do that: it makes another
// role, for the new bucket only.

/// Why the bucket couldn't be listed, from what the server says about it, and the ways out.
public struct BucketAccessProblem: Hashable, Sendable {
    public enum Reason: Hashable, Sendable {
        /// AWS refused the credential's role.
        case denied
        /// The provider knows no bucket of this name.
        case missing
    }

    public var reason: Reason
    public var bucket: String
    public var credential: WsModel.APIKey
    /// What to allow on the credential's role; nil for a credential without one, or when that wouldn't help.
    public var grant: RoleBucketGrant?

    /// Nil when the server refused for another reason, or a role has nothing to do with it: ``BucketRefusal`` has the
    /// words then.
    public init?(_ error: WsError, bucket: String, credential: WsModel.APIKey?) {
        guard error.code == "bucket_listing_failed", let credential else { return nil }
        // The server's text holds the provider's answer: "(HTTP 403 AccessDenied: …)".
        if error.message.contains("AccessDenied"), credential.signIn == .rolesAnywhere {
            reason = .denied
        } else if error.message.contains("NoSuchBucket") {
            reason = .missing
        } else {
            return nil
        }
        self.bucket = bucket
        self.credential = credential
        grant = RoleBucketGrant(credential: credential, bucket: bucket, createsBucket: reason == .missing)
    }

    public var title: String {
        switch reason {
        case .denied: "“\(credential.name)” can't use this bucket"
        case .missing: "There is no bucket named “\(bucket)”"
        }
    }

    public var text: String {
        switch reason {
        case .denied:
            "This credential signs in with a role in AWS, and that role covers other buckets only. Nothing was changed."
        case .missing:
            "Nothing was changed. Check the name, or create the bucket at \(credential.provider)."
        }
    }

    /// The credential to set up for this bucket instead; nil where AWS isn't the provider.
    public var replacement: CredentialSeed? {
        guard credential.provider == WsModel.APIKey.Provider.aws else { return nil }
        return CredentialSeed(bucket: bucket, region: credential.region, createsBucket: reason == .missing)
    }
}

/// What a new AWS credential for one bucket starts with.
public struct CredentialSeed: Hashable, Sendable, Identifiable {
    public var bucket: String
    public var region: String
    public var createsBucket: Bool

    public var id: Self { self }

    public init(bucket: String, region: String = "", createsBucket: Bool = false) {
        self.bucket = bucket
        self.region = region == "auto" ? "" : region
        self.createsBucket = createsBucket
    }
}

extension CredentialDraft {
    /// A new AWS credential for one bucket, named after it.
    public init(_ seed: CredentialSeed, rolesAnywhereAvailable: Bool) {
        self.init(rolesAnywhereAvailable: rolesAnywhereAvailable)
        name = seed.bucket
        provider = Add.Provider.aws.rawValue
        region = seed.region
        bucket = seed.bucket
        createBucket = seed.createsBucket
    }
}

/// One more bucket for a credential's role in AWS: a policy of its own beside the one the setup made. The setup's policy
/// is left alone, since writing it again would take away the bucket it names.
public struct RoleBucketGrant: Hashable, Sendable {
    public var roleName: String
    public var policyName: String
    public var bucket: String
    /// The bucket has to be made first.
    public var createsBucket: Bool
    private var partition: String
    private var region: String

    public init?(credential: WsModel.APIKey, bucket: String, createsBucket: Bool = false) {
        // Both end up in a shell command, so anything AWS wouldn't take as a name is refused here.
        guard let arn = credential.rolesAnywhere?.roleArn,
              let match = arn.wholeMatch(of: /arn:(aws[a-z\-]*):iam::[0-9]{12}:role\/(?:[!-~]+\/)?([A-Za-z0-9_+=,.@\-]+)/),
              bucket.wholeMatch(of: /[a-z0-9][a-z0-9.\-]{1,61}[a-z0-9]/) != nil
        else { return nil }
        partition = String(match.1)
        roleName = String(match.2)
        policyName = "vaulthalla-\(bucket)"
        self.bucket = bucket
        self.createsBucket = createsBucket
        region = credential.region.wholeMatch(of: /[a-z]{2}(?:-[a-z]+)+-[0-9]+/) == nil ? "us-east-1" : credential.region
    }

    private static let bucketActions = [
        "s3:ListBucket", "s3:ListBucketVersions", "s3:ListBucketMultipartUploads", "s3:GetBucketLocation",
        "s3:GetBucketVersioning", "s3:PutBucketVersioning", "s3:GetLifecycleConfiguration", "s3:PutLifecycleConfiguration",
    ]
    private static let objectActions = [
        "s3:GetObject", "s3:GetObjectVersion", "s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion",
        "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts", "s3:RestoreObject",
    ]

    /// The policy document, as the server's setup writes it for its one bucket (`aws::setup::s3Policy`).
    public var policy: String {
        func list(_ actions: [String]) -> String {
            actions.map { "        \"\($0)\"" }.joined(separator: ",\n")
        }
        let arn = "arn:\(partition):s3:::\(bucket)"
        func statement(_ actions: [String], _ resource: String) -> String {
            """
                {
                  "Effect": "Allow",
                  "Action": [
            \(list(actions))
                  ],
                  "Resource": "\(resource)"
                }
            """
        }
        return """
            {
              "Version": "2012-10-17",
              "Statement": [
            \(statement(Self.bucketActions, arn)),
            \(statement(Self.objectActions, arn + "/*"))
              ]
            }
            """
    }

    /// The same with the AWS CLI, for a shell signed in to AWS as an administrator.
    public var commands: String {
        var lines: [String] = []
        if createsBucket {
            // us-east-1 is the one region S3 refuses as a location.
            let location = region == "us-east-1" ? "" : " \\\n  --create-bucket-configuration LocationConstraint=\(region)"
            lines.append("aws s3api create-bucket --region \(region) --bucket \(bucket)\(location)")
        }
        lines.append("aws iam put-role-policy --role-name '\(roleName)' --policy-name '\(policyName)' \\\n"
            + "  --policy-document '\(policy)'")
        return lines.joined(separator: "\n")
    }

    /// The role in the AWS console; nil outside the commercial partition.
    public var console: URL? {
        guard partition == "aws", let name = roleName.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return nil }
        return AwsConsoleLink.url("https://us-east-1.console.aws.amazon.com/iam/home?region=us-east-1#/roles/details/\(name)?section=permissions")
    }

    /// What to do there, in order.
    public var steps: [String] {
        (createsBucket ? ["In AWS, create the bucket \(bucket) in \(region)."] : [])
            + ["Open the role \(roleName) in AWS. Under Permissions, choose Add permissions, then Create inline policy.",
               "Choose JSON, paste the policy below, and name it \(policyName).",
               "Come back here and go on. AWS can take a minute to apply it."]
    }
}

/// Said before anything is sent: a role that serves other vaults' buckets was made for those.
public enum SharedRoleHint {
    /// The other buckets this account sees on `credential`, when it signs in with a role and none of them is `bucket`.
    public static func otherBuckets(of credential: WsModel.APIKey?, besides bucket: String, in vaults: [WsModel.Vault])
        -> [String]
    {
        guard let credential, credential.signIn == .rolesAnywhere, !bucket.isEmpty else { return [] }
        let used = Set(vaults.flatMap { vault -> [String] in
            if let remotes = vault.remotes, !remotes.isEmpty {
                return remotes.filter { $0.apiKeyID == credential.apiKeyID }.map(\.bucket)
            }
            return vault.apiKeyID == credential.apiKeyID ? [vault.bucket].compactMap(\.self) : []
        })
        return used.contains(bucket) ? [] : used.sorted()
    }

    public static func text(_ credential: String, bucket: String, others: [String]) -> String {
        "“\(credential)” is set up for \(others.formatted(.list(type: .and))). Its role in AWS reaches \(bucket) only once you allow that there."
    }
}
