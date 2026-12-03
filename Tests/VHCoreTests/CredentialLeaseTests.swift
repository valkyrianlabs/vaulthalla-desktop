import Foundation
import Synchronization
import Testing
@testable import VHCore

/// The credential owner lease (design/architecture.md §3, "Credential ownership"): one holder at a time across handles
/// and processes, released when the holder exits or crashes and then taken over, and the registry read-only without
/// it. The lease's own logic runs in this process on a temporary lease file (a non-blocking `flock`, which can't wait)
/// and, for the timed takeover, an instant clock; only the one check that needs another process to die is gated.
@Suite struct CredentialLeaseTests {
    /// Opt-in switch for the one test whose whole worth is another real process.
    enum Integration {
        static let enabled = ProcessInfo.processInfo.environment["VH_INTEGRATION_TESTS"] == "1"
    }

    private let directory: URL
    private let registryURL: URL

    init() {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "CredentialLeaseTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        registryURL = directory.appending(path: "nodes.json")
    }

    private func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func node(_ name: String) -> Node {
        Node(id: NodeID(rawValue: "id-\(name)"), displayName: name, endpoint: NodeEndpoint(host: "\(name).local"))
    }

    // MARK: One holder

    /// Worth: two owners at once (two handles both holding, or the loser not told who holds it), re-acquire not
    /// idempotent, or a released lease still naming its holder. Two handles in one process conflict only because the
    /// lock is `flock` (per open file), which a fake would hide.
    @Test func twoHandlesCannotBothHoldTheLease() throws {
        defer { cleanUp() }
        let first = CredentialLease(forRegistry: registryURL, holder: "app")
        let second = CredentialLease(forRegistry: registryURL, holder: "agent")
        #expect(first.fileURL == directory.appending(path: CredentialLease.fileName))
        try first.acquire()
        try first.acquire()  // already held by this handle: nothing changes
        #expect(first.isHeld && first.role == .owner)

        #expect {
            try second.acquire()
        } throws: { error in
            guard case CredentialOwnershipError.held(let holder?) = error else { return false }
            return holder.name == "app" && holder.pid == getpid()
        }
        #expect(!second.isHeld && second.role == .consumer)

        // Released: the other handle takes it over, and the first can't take it back.
        first.release()
        #expect(!first.isHeld)
        try second.acquire()
        #expect(second.currentHolder()?.name == "agent")
        #expect(throws: CredentialOwnershipError.self) { try first.acquire() }
        second.release()
        #expect(second.currentHolder() == nil, "a released lease names no holder")
    }

    /// Worth: a holder that goes away without calling release (deallocated) keeping the lease forever.
    @Test func aDeallocatedHolderReleasesTheLease() throws {
        defer { cleanUp() }
        var holder: CredentialLease? = CredentialLease(forRegistry: registryURL, holder: "app")
        try holder?.acquire()
        let waiting = CredentialLease(forRegistry: registryURL, holder: "agent")
        #expect(throws: CredentialOwnershipError.self) { try waiting.acquire() }
        holder = nil
        try waiting.acquire()
        #expect(waiting.isHeld)
    }

    /// Worth: a takeover that steals the lease from a running holder, gives up before (or long after) its deadline,
    /// or misses the holder letting go.
    @Test func aTakeoverWaitsForTheHolderAndNeverSteals() async throws {
        defer { cleanUp() }
        let holder = CredentialLease(forRegistry: registryURL, holder: "app")
        try holder.acquire()
        let waiting = CredentialLease(forRegistry: registryURL, holder: "agent")

        // A running holder keeps it: the wait ends at its deadline, naming who holds it.
        let patient = InstantClock()
        await #expect {
            try await waiting.acquire(waitingUpTo: .milliseconds(300), checkingEvery: .milliseconds(20), clock: patient)
        } throws: { error in
            guard case CredentialOwnershipError.held(let named?) = error else { return false }
            return named.name == "app"
        }
        #expect(holder.isHeld && !waiting.isHeld)
        #expect(patient.elapsed == .milliseconds(300))
        #expect(patient.sleeps == 15)

        // The holder lets go during the wait (after the third check): the next check takes it.
        let clock = InstantClock { sleeps in if sleeps == 3 { holder.release() } }
        try await waiting.acquire(waitingUpTo: .seconds(5), checkingEvery: .milliseconds(20), clock: clock)
        #expect(waiting.isHeld && !holder.isHeld)
        #expect(clock.elapsed == .milliseconds(60))
        #expect(waiting.currentHolder()?.name == "agent")

        // Already held by this handle: no wait at all.
        let idle = InstantClock()
        try await waiting.acquire(waitingUpTo: .seconds(5), checkingEvery: .milliseconds(20), clock: idle)
        #expect(idle.sleeps == 0)
    }

    // MARK: Across processes

    /// Worth: the real boundary: the lock this process takes excludes another process, and a lease held by another
    /// process is released by the kernel when that process dies (SIGKILL: no cleanup of its own) and is then taken
    /// over. `lockf(1)` takes the same BSD `flock` on the lease file, as another owner would. Every child runs in its
    /// own process group with no inherited descriptors (so nothing can hold this runner's output), the group is killed
    /// whole, and every wait is bounded.
    @Test(.enabled(if: Integration.enabled, "set VH_INTEGRATION_TESTS=1"),
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/lockf"), "needs /usr/bin/lockf"),
          .timeLimit(.minutes(1)))
    func anotherProcessHoldsTheLeaseUntilItDies() async throws {
        defer { cleanUp() }
        let lease = CredentialLease(forRegistry: registryURL, holder: "app")
        let path = lease.fileURL.path(percentEncoded: false)

        // This process holds it: another can't take it (lockf exits EX_TEMPFAIL without running its command).
        try lease.acquire()
        let refused = try OtherProcess(["/usr/bin/lockf", "-k", "-s", "-t", "0", path, "/usr/bin/true"])
        #expect(refused.exitStatus(within: .seconds(5)) == 75, "lockf exits EX_TEMPFAIL when it can't take the lock")
        refused.kill()
        lease.release()

        // Another process holds it; its command says so once lockf has the lock.
        let holder = try OtherProcess(
            ["/usr/bin/lockf", "-k", "-s", path, "/bin/sh", "-c", "echo locked; exec /bin/sleep 60"], readable: true)
        defer { holder.kill() }
        #expect(holder.readLine(within: .seconds(5)) == "locked")
        #expect(throws: CredentialOwnershipError.self) { try lease.acquire() }
        #expect(NodeStore(fileURL: registryURL, lease: lease).role == .consumer)

        // It dies without cleanup: the kernel drops the lock and the lease is taken over.
        #expect(holder.kill() != nil, "the holder was not reaped")
        try await lease.acquire(waitingUpTo: .seconds(5), checkingEvery: .milliseconds(20))
        #expect(lease.isHeld)
    }

    // MARK: The registry follows the lease

    /// Worth: a consumer writing the registry, not seeing the owner's changes, or an owner that let go still writing.
    @Test func theRegistryIsReadOnlyWithoutTheLease() throws {
        defer { cleanUp() }
        let lease = CredentialLease(forRegistry: registryURL, holder: "app")
        try lease.acquire()
        let owner = NodeStore(fileURL: registryURL, lease: lease)
        #expect(owner.role == .owner)
        try owner.add(node("a"))

        // A consumer reads what the owner wrote and can't change it.
        let consumer = NodeStore(fileURL: registryURL)
        #expect(consumer.role == .consumer)
        #expect(try consumer.load().map(\.displayName) == ["a"])
        let saved = try Data(contentsOf: registryURL)
        #expect(throws: NodeStore.Failure.notOwner) { try consumer.add(node("b")) }
        #expect(throws: NodeStore.Failure.notOwner) { try consumer.update(node("a")) }
        #expect(throws: NodeStore.Failure.notOwner) { try consumer.remove(NodeID(rawValue: "id-a")) }
        #expect(throws: NodeStore.Failure.notOwner) { try consumer.reorder([]) }
        #expect(throws: NodeStore.Failure.notOwner) { try consumer.move(NodeID(rawValue: "id-a"), to: 0) }
        #expect(try Data(contentsOf: registryURL) == saved)

        // It sees the owner's later changes on reload.
        try owner.add(node("c"))
        #expect(try consumer.reload().map(\.displayName) == ["a", "c"])

        // An owner that lets go stops writing at once.
        lease.release()
        #expect(owner.role == .consumer)
        #expect(throws: NodeStore.Failure.notOwner) { try owner.add(node("d")) }
    }

    /// Worth: a lease taken for one registry authorizing writes to another.
    @Test func aLeaseOnlyOpensItsOwnRegistry() throws {
        defer { cleanUp() }
        let elsewhere = CredentialLease(forRegistry: directory.appending(path: "other/nodes.json"), holder: "app")
        try elsewhere.acquire()
        #expect(!elsewhere.covers(registry: registryURL))
        let store = NodeStore(fileURL: registryURL, lease: elsewhere)
        #expect(store.role == .consumer)
        #expect(throws: NodeStore.Failure.notOwner) { try store.add(node("a")) }
        #expect(!FileManager.default.fileExists(atPath: registryURL.path))
    }
}

/// A clock on which no real time passes: a sleep moves `now` to its deadline at once and then runs `onSleep` with the
/// number of sleeps so far, so a test can change the world between checks.
private final class InstantClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private let state = Mutex((now: Duration.zero, sleeps: 0))
    private let onSleep: @Sendable (Int) -> Void

    init(onSleep: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.onSleep = onSleep
    }

    var now: Instant { Instant(offset: state.withLock { $0.now }) }
    var minimumResolution: Duration { .zero }
    var elapsed: Duration { state.withLock { $0.now } }
    var sleeps: Int { state.withLock { $0.sleeps } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let count = state.withLock { state -> Int in
            state.now = max(state.now, deadline.offset)
            state.sleeps += 1
            return state.sleeps
        }
        onSleep(count)
    }
}

/// Another process for the gated test: spawned in its own process group with stdin and stderr on /dev/null and no
/// other inherited descriptor (stdout is /dev/null too, or a pipe only this test reads), so nothing it starts can hold
/// this runner's output. ``kill()`` kills the whole group and reaps the child; every wait is bounded.
private final class OtherProcess {
    let pid: pid_t
    private let readEnd: Int32
    private var status: Int32?

    init(_ argv: [String], readable: Bool = false) throws {
        var ends: [Int32] = [-1, -1]
        if readable, pipe(&ends) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        if readable {
            posix_spawn_file_actions_adddup2(&actions, ends[1], 1)
        } else {
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        }
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A new process group led by the child (so it is killed whole), and every descriptor not named above closed.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)
        let arguments: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        let environment: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { (arguments + environment).forEach { free($0) } }
        var child: pid_t = 0
        let code = posix_spawn(&child, argv[0], &actions, &attributes, arguments, environment)
        if readable { close(ends[1]) }
        guard code == 0 else {
            if readable { close(ends[0]) }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EINVAL)
        }
        pid = child
        readEnd = readable ? ends[0] : -1
    }

    deinit {
        kill()
        if readEnd >= 0 { close(readEnd) }
    }

    /// SIGKILL to the whole group (the child leads it), then reaps the child. Returns its status; idempotent.
    @discardableResult
    func kill() -> Int32? {
        if let status { return status }
        killpg(pid, SIGKILL)
        return exitStatus(within: .seconds(5))
    }

    /// The child's exit status (128 + the signal if one ended it), or nil if it hasn't ended within `limit`.
    func exitStatus(within limit: Duration) -> Int32? {
        if let status { return status }
        var raw: Int32 = 0
        for _ in 0 ..< max(1, Int(limit / .milliseconds(10))) {
            let result = waitpid(pid, &raw, WNOHANG)
            if result == pid {
                let decoded = raw & 0x7F == 0 ? (raw >> 8) & 0xFF : 128 + (raw & 0x7F)
                status = decoded
                return decoded
            }
            if result < 0 { return nil }
            usleep(10_000)
        }
        return nil
    }

    /// The first line the child writes, or nil if none comes within `limit`.
    func readLine(within limit: Duration) -> String? {
        guard readEnd >= 0 else { return nil }
        var line = Data()
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            var descriptor = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
            let remaining = max(1, Int32((deadline - ContinuousClock.now) / .milliseconds(1)))
            guard poll(&descriptor, 1, remaining) > 0 else { continue }
            var byte: UInt8 = 0
            guard read(readEnd, &byte, 1) == 1 else { return nil }
            if byte == UInt8(ascii: "\n") { return String(decoding: line, as: UTF8.self) }
            line.append(byte)
        }
        return nil
    }
}
