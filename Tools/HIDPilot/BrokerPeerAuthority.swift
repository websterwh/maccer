import Foundation
import Darwin

/// Root-side half of the bidirectional broker handshake. The unprivileged
/// Maccer broker already validates the helper's kernel audit token against
/// its retained one-use permit. The helper must symmetrically reject a
/// same-UID impostor or a recycled PID, not merely check LOCAL_PEERPID.
///
/// Only kernel peer credentials and process metadata are trusted; no peer
/// bytes, environment variable or editable file can assert an audit identity.
final class BrokerPeerAuthority {
    struct ProcessIdentity: Equatable {
        let pid: pid_t
        let effectiveUID: uid_t
        let realUID: uid_t
        let seconds: Int64
        let microseconds: Int32
    }

    private struct Credentials {
        let pid: pid_t
        let pidVersion: Int32
        let effectiveUID: uid_t
        let auditUID: uid_t
        let session: au_asid_t
    }

    let owner: uid_t
    let appPID: pid_t
    let expectedExecutable: String
    let socketPath: String
    let auditSession: au_asid_t
    let appIdentity: ProcessIdentity
    private let socketDevice: dev_t
    private let socketInode: ino_t
    private var pinnedToken: Data?

    static func processIdentity(pid: pid_t) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var process = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let result = mib.withUnsafeMutableBufferPointer {
            sysctl($0.baseAddress, u_int($0.count), &process, &size, nil, 0)
        }
        guard result == 0, size == MemoryLayout<kinfo_proc>.size,
              process.kp_proc.p_pid == pid, process.kp_proc.p_stat != SZOMB,
              process.kp_proc.p_starttime.tv_sec > 0 else { return nil }
        return ProcessIdentity(pid: pid,
                               effectiveUID: process.kp_eproc.e_ucred.cr_uid,
                               realUID: process.kp_eproc.e_pcred.p_ruid,
                               seconds: Int64(process.kp_proc.p_starttime.tv_sec),
                               microseconds: Int32(process.kp_proc.p_starttime.tv_usec))
    }

    static func processPath(pid: pid_t) -> String? {
        var result = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &result, UInt32(result.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: result))
            .resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func decode(_ token: audit_token_t) -> Credentials? {
        typealias PID = @convention(c) (audit_token_t) -> pid_t
        typealias UID = @convention(c) (audit_token_t) -> uid_t
        typealias ASID = @convention(c) (audit_token_t) -> au_asid_t
        typealias Version = @convention(c) (audit_token_t) -> Int32
        enum BSM {
            static let library = dlopen("/usr/lib/libbsm.dylib", RTLD_NOW | RTLD_LOCAL)
            static func symbol(_ name: String) -> UnsafeMutableRawPointer? {
                guard let library else { return nil }
                return name.withCString { dlsym(library, $0) }
            }
            static let pid = symbol("audit_token_to_pid")
            static let version = symbol("audit_token_to_pidversion")
            static let effectiveUID = symbol("audit_token_to_euid")
            static let auditUID = symbol("audit_token_to_auid")
            static let session = symbol("audit_token_to_asid")
        }
        guard let pid = BSM.pid, let version = BSM.version,
              let euid = BSM.effectiveUID, let auid = BSM.auditUID,
              let asid = BSM.session else { return nil }
        return Credentials(pid: unsafeBitCast(pid, to: PID.self)(token),
                           pidVersion: unsafeBitCast(version, to: Version.self)(token),
                           effectiveUID: unsafeBitCast(euid, to: UID.self)(token),
                           auditUID: unsafeBitCast(auid, to: UID.self)(token),
                           session: unsafeBitCast(asid, to: ASID.self)(token))
    }

    private static func socketIdentity(path: String, uid: uid_t) -> (dev_t, ino_t)? {
        var socket = stat(), directory = stat()
        let parent = (path as NSString).deletingLastPathComponent
        guard lstat(parent, &directory) == 0,
              directory.st_mode & S_IFMT == S_IFDIR,
              directory.st_uid == uid, (directory.st_mode & 0o777) == 0o700,
              lstat(path, &socket) == 0,
              socket.st_mode & S_IFMT == S_IFSOCK,
              socket.st_uid == uid, (socket.st_mode & 0o777) == 0o600 else { return nil }
        return (socket.st_dev, socket.st_ino)
    }

    /// Only the sibling GUI executable of the actual running bundled helper
    /// may serve the broker. Never derive this path from SUDO_USER, argv or
    /// the writable socket directory.
    static func bundledAppExecutable() -> String? {
        guard let binary = processPath(pid: getpid()) else { return nil }
        let helper = URL(fileURLWithPath: binary)
        guard helper.lastPathComponent == "MaccerHIDPilot",
              helper.deletingLastPathComponent().lastPathComponent == "Helpers",
              helper.deletingLastPathComponent().deletingLastPathComponent()
                  .lastPathComponent == "Contents" else { return nil }
        return helper.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MacOS/Maccer").standardizedFileURL.path
    }

    init?(owner: uid_t, appPID: pid_t, expectedExecutable: String, socketPath: String) {
        guard owner > 0, appPID > 0,
              let identity = Self.processIdentity(pid: appPID),
              identity.effectiveUID == owner, identity.realUID == owner,
              let actual = Self.processPath(pid: appPID),
              actual == URL(fileURLWithPath: expectedExecutable)
                  .resolvingSymlinksInPath().standardizedFileURL.path,
              let socket = Self.socketIdentity(path: socketPath, uid: owner) else { return nil }
        var audit = auditinfo_addr()
        guard getaudit_addr(&audit, Int32(MemoryLayout<auditinfo_addr>.size)) == 0,
              audit.ai_asid > 0 else { return nil }
        self.owner = owner
        self.appPID = appPID
        self.expectedExecutable = expectedExecutable
        self.socketPath = socketPath
        self.auditSession = audit.ai_asid
        self.appIdentity = identity
        socketDevice = socket.0
        socketInode = socket.1
    }

    private func originalBrokerStillLive() -> Bool {
        var current = auditinfo_addr()
        return getaudit_addr(&current, Int32(MemoryLayout<auditinfo_addr>.size)) == 0 &&
              current.ai_asid == auditSession &&
              Self.processIdentity(pid: appPID) == appIdentity &&
              Self.processPath(pid: appPID) == URL(fileURLWithPath: expectedExecutable)
                  .resolvingSymlinksInPath().standardizedFileURL.path &&
              Self.socketIdentity(path: socketPath, uid: owner)
                  .map { $0.0 == socketDevice && $0.1 == socketInode } == true
    }

    func authenticate(fd: Int32) -> Bool {
        guard originalBrokerStillLive() else { return false }
        var uid: uid_t = 0, gid: gid_t = 0
        var pid: pid_t = 0
        var pidLength = socklen_t(MemoryLayout<pid_t>.size)
        var token = audit_token_t()
        var tokenLength = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == owner,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLength) == 0,
              pidLength == MemoryLayout<pid_t>.size, pid == appPID,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenLength) == 0,
              tokenLength == MemoryLayout<audit_token_t>.size,
              let credentials = Self.decode(token),
              credentials.pid == appPID, credentials.pidVersion > 0,
              credentials.effectiveUID == owner, credentials.auditUID == owner,
              credentials.session == auditSession else { return false }
        let bytes = withUnsafeBytes(of: token) { Data($0) }
        if let pinnedToken { return pinnedToken == bytes }
        pinnedToken = bytes
        return true
    }

    /// Use after reading a reply. macOS may stop exposing LOCAL_PEERTOKEN
    /// once the broker has closed its one-request socket, even though the
    /// original process is still alive and authenticated. Re-querying the
    /// disconnected socket would incorrectly reject valid completed actions.
    /// The original full kernel token was pinned *before* the request; verify
    /// its process generation, executable and socket inode are still live.
    func stillAuthenticated() -> Bool {
        pinnedToken != nil && originalBrokerStillLive()
    }
}
