import Foundation
import Testing
import VHCore
@testable import VHOnePassword

enum Integration {
    static let enabled = ProcessInfo.processInfo.environment["VH_INTEGRATION_TESTS"] == "1"
}

/// The one boundary the in-memory helper can't stand in for: the real Go helper, built with `-tags fake`
/// (Helpers/vaulthalla-1password/fake_on.go) and run with VH_OP_FAKE=1 (an in-memory 1Password), launched by the
/// production `HelperProcess`. Needs a Go toolchain.
@Suite(
    .enabled(if: Integration.enabled, "set VH_INTEGRATION_TESTS=1"),
    .enabled(if: GoHelperBuild.goExecutable != nil, "needs a Go toolchain to build the helper's fake mode"),
    .timeLimit(.minutes(1))
)
struct HelperIntegrationTests {
    /// Worth: proves this client and the real helper agree on the wire format (envelope, field names, base64 keys both ways, numeric ids, error codes) over real pipes, which every other test only assumes.
    @Test func roundTripWithTheRealHelper() async throws {
        let executable = try await GoHelperBuild.build(within: .seconds(45))
        let helper = OnePasswordHelper(configuration: .init(
            executableURL: executable, environment: ["VH_OP_FAKE": "1"], requestTimeout: .seconds(5)))
        do {
            try await Self.roundTrip(helper)
        } catch {
            await helper.close()
            throw error
        }
        await helper.close()
    }

    private static func roundTrip(_ helper: OnePasswordHelper) async throws {
        let account = try await helper.checkAccount("Integration")
        #expect(account.connected && account.account == "Integration")
        let vault = try await helper.ensureVault()
        #expect(vault.title == "Vaulthalla")

        let key = (0..<32).map { UInt8($0 * 7 & 0xFF) }
        let check = try await helper.testKeyCheck(key, vault: "42", version: 1)
        let outcome = try await helper.upsert(BackupUpsert(
            onePasswordVaultID: vault.id, nodeID: "node-1", nodeName: "Home Lab", vaultUUID: "42", vaultName: "Photos",
            currentVersion: 1, versions: [KeyVersion(version: 1, key: SecretBytes(key), keyCheck: check, needed: true)]))
        #expect(outcome.created && outcome.written && outcome.currentVersion == 1 && outcome.keyCheck == check)

        let revealed = try await helper.reveal(onePasswordVaultID: vault.id, itemID: outcome.itemID)
        #expect(revealed.versions.map(\.version) == [1])
        #expect(revealed.versions.first?.key.withUnsafeBytes { Array($0) } == key)

        let error = await #expect(throws: OnePasswordHelperError.self) {
            _ = try await helper.reveal(onePasswordVaultID: vault.id, itemID: outcome.itemID, versions: [9])
        }
        #expect(error?.code == .notFound, "got \(String(describing: error))")
    }
}

extension OnePasswordHelper {
    private struct Check: Decodable, Sendable { let key_check: String }

    /// The key check of a test key (the fake build's `fake.key_check`): Swift never implements BLAKE2b, so the test
    /// asks the helper, whose own vectors pin it to the daemon's.
    func testKeyCheck(_ key: [UInt8], vault: String, version: Int) async throws -> String {
        let secret = SecretBytes(key)
        return try await send(op: "fake.key_check", as: Check.self) { w in
            w.key("key_b64")
            w.base64(secret)
            w.field("vault_uuid", vault)
            w.field("version", version)
        }.key_check
    }
}

/// Builds the helper's fake mode with `go build -tags fake`, on a thread of its own (never the cooperative pool) and
/// with a deadline: a build that runs over it is killed and the test fails.
enum GoHelperBuild {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static let sourceDirectory: URL = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Helpers/vaulthalla-1password", directoryHint: .isDirectory)

    static let goExecutable: URL? = {
        let environment = ProcessInfo.processInfo.environment
        var candidates = (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/go" }
        candidates += ["/opt/homebrew/bin/go", "/usr/local/go/bin/go", "/usr/local/bin/go"]
        if let explicit = environment["GO"] { candidates.insert(explicit, at: 0) }
        return candidates.lazy.map { URL(filePath: $0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }()

    static func build(within limit: Duration) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(with: Result { try buildBlocking(within: limit) })
            }
        }
    }

    private static func buildBlocking(within limit: Duration) throws -> URL {
        guard let go = goExecutable else { throw Failure(description: "no Go toolchain") }
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "vh-op-fake-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appending(path: "vaulthalla-1password-fake")
        let log = directory.appending(path: "go-build.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: log) // a file, not a pipe: a full pipe would stall the build
        defer { try? logHandle.close() }

        let process = Process()
        process.executableURL = go
        process.arguments = ["build", "-tags", "fake", "-o", output.path, "."]
        process.currentDirectoryURL = sourceDirectory
        var environment = ProcessInfo.processInfo.environment
        environment["CGO_ENABLED"] = "0" // the fake never loads 1Password's library
        // A build cache of our own, kept across runs: the user's cache may not be writable (sandboxes, CI runners).
        if environment["GOCACHE"] == nil {
            environment["GOCACHE"] = FileManager.default.temporaryDirectory.appending(path: "vh-op-gocache").path
        }
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = logHandle
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()

        let seconds = Double(limit.components.seconds) + Double(limit.components.attoseconds) / 1e18
        if exited.wait(timeout: .now() + seconds) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 5)
            throw Failure(description: "go build took longer than \(limit)")
        }
        guard process.terminationStatus == 0 else {
            let message = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            throw Failure(description: "go build failed: \(message)")
        }
        return output
    }
}
