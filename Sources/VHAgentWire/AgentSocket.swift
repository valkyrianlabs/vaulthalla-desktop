public import Foundation
import Darwin
public import VHCore

/// Where the app listens for the bridge: `<App Group container>/ai/v.sock`, in a folder only this user may enter
/// (0700, owned by this user, not a link). A build without the App Group (unsigned, ad hoc, `swift run`) uses
/// `~/Library/Application Support/Vaulthalla/ai/v.sock`, as it keeps the node registry there. The app and the bridge
/// compute it the same way from their own entitlement.
///
/// A Unix socket's address holds at most 103 bytes of path: a home folder whose path makes it longer can't be served,
/// and both sides say so (``AgentWireError/pathTooLong``).
public struct AgentSocketLocation: Sendable, Hashable {
    public static let directoryName = "ai"
    public static let socketName = "v.sock"

    public var directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// This process's: the App Group container when entitled, else Application Support/Vaulthalla.
    public static func current(_ environment: RegistryEnvironment = .current()) -> AgentSocketLocation {
        let base = environment.groupContainer ?? environment.legacyDirectory
        return AgentSocketLocation(directory: base.appending(path: directoryName, directoryHint: .isDirectory))
    }

    public var socketURL: URL { directory.appending(path: Self.socketName, directoryHint: .notDirectory) }
    public var socketPath: String { socketURL.path(percentEncoded: false) }
}

/// The plain socket calls both sides use: blocking descriptors with deadlines by `poll`, never a signal (``writeAll(_:_:until:)``).
/// Nothing here logs.
enum AgentSocket {
    /// A Unix socket address for `path`; refused when it doesn't fit.
    static func address(_ path: String) throws(AgentWireError) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < capacity else { throw .pathTooLong }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    static func newSocket() throws(AgentWireError) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .system("socket", errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    /// Makes `directory` this user's alone if it isn't yet: created 0700, or an existing one of this user's tightened to
    /// 0700. Refused when it is a link, not a folder, or another user's.
    static func secureDirectory(_ directory: URL) throws(AgentWireError) {
        let path = directory.path(percentEncoded: false)
        try? FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        if mkdir(path, 0o700) != 0, errno != EEXIST { throw .system("mkdir", errno) }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw errno == ELOOP || errno == ENOTDIR ? .unsafeDirectory("not a folder") : .system("open", errno)
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw .system("fstat", errno) }
        guard st.st_mode & S_IFMT == S_IFDIR else { throw .unsafeDirectory("not a folder") }
        guard st.st_uid == geteuid() else { throw .unsafeDirectory("another user's") }
        if st.st_mode & 0o077 != 0, fchmod(fd, 0o700) != 0 { throw .system("fchmod", errno) }
    }

    /// Whether `directory` is a folder of this user's that nobody else may enter (the bridge checks before connecting).
    static func isPrivateDirectory(_ directory: URL) -> Bool {
        var st = stat()
        guard lstat(directory.path(percentEncoded: false), &st) == 0 else { return false }
        return st.st_mode & S_IFMT == S_IFDIR && st.st_uid == geteuid() && st.st_mode & 0o077 == 0
    }

    /// Listens at `location`: the folder secured, a stale socket (one nothing answers on) removed, the new one 0600.
    /// Refused when another process already serves it.
    static func listen(at location: AgentSocketLocation, backlog: Int32 = 16) throws(AgentWireError) -> Int32 {
        try secureDirectory(location.directory)
        let path = location.socketPath
        var addr = try address(path)
        var st = stat()
        if lstat(path, &st) == 0 {
            guard st.st_mode & S_IFMT == S_IFSOCK, st.st_uid == geteuid() else {
                throw .unsafeDirectory("something else is at the socket's place")
            }
            if let probe = try? connect(to: location) {
                close(probe)
                throw .system("bind", EADDRINUSE)
            }
            unlink(path)
        }
        let fd = try newSocket()
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else {
            let e = errno
            close(fd)
            throw .system("bind", e)
        }
        // Nobody else can reach it through the 0700 folder anyway; the socket itself is this user's read and write only.
        guard chmod(path, 0o600) == 0, Darwin.listen(fd, backlog) == 0 else {
            let e = errno
            close(fd)
            unlink(path)
            throw .system("listen", e)
        }
        return fd
    }

    /// Connects to the app's socket; ``AgentWireError/appNotRunning`` when nothing is there or nothing listens.
    static func connect(to location: AgentSocketLocation) throws(AgentWireError) -> Int32 {
        var addr = try address(location.socketPath)
        let fd = try newSocket()
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else {
            let e = errno
            close(fd)
            if [ENOENT, ECONNREFUSED, ENOTDIR].contains(e) { throw .appNotRunning }
            throw .system("connect", e)
        }
        return fd
    }

    // MARK: frames

    /// Waits until `fd` is ready for `events` or `deadline` passes.
    static func wait(_ fd: Int32, _ events: Int16, until deadline: ContinuousClock.Instant) throws(AgentWireError) {
        while true {
            let left = deadline - .now
            guard left > .zero else { throw .timedOut }
            let ms = Int32(clamping: max(1, left.components.seconds * 1000 + left.components.attoseconds / 1_000_000_000_000_000))
            var p = pollfd(fd: fd, events: events, revents: 0)
            let n = poll(&p, 1, ms)
            if n > 0 { return }
            if n == 0 { continue }
            if errno == EINTR { continue }
            throw .system("poll", errno)
        }
    }

    static func readExactly(_ fd: Int32, _ count: Int, until deadline: ContinuousClock.Instant) throws(AgentWireError) -> Data {
        var out = Data(count: count)
        var got = 0
        while got < count {
            try wait(fd, Int16(POLLIN), until: deadline)
            let n = out.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw .system("read", errno)
            }
            if n == 0 { throw .closed }
            got += n
        }
        return out
    }

    /// A peer that is gone is ``AgentWireError/closed``, never SIGPIPE, which would end the whole process. The flag goes with
    /// every write, whoever made the socket: macOS refuses the socket's own option (SO_NOSIGPIPE) once the peer has hung up.
    static func writeAll(_ fd: Int32, _ data: Data, until deadline: ContinuousClock.Instant) throws(AgentWireError) {
        var sent = 0
        while sent < data.count {
            try wait(fd, Int16(POLLOUT), until: deadline)
            let n = data.withUnsafeBytes { send(fd, $0.baseAddress! + sent, data.count - sent, MSG_NOSIGNAL) }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw errno == EPIPE ? .closed : .system("write", errno)
            }
            sent += n
        }
    }

    /// One frame's body; its length checked against ``AgentWire/maxFrame`` before the body is read.
    static func readFrame(_ fd: Int32, until deadline: ContinuousClock.Instant) throws(AgentWireError) -> Data {
        let length = try AgentFrame.length(header: try readExactly(fd, 4, until: deadline))
        return try readExactly(fd, length, until: deadline)
    }
}
