import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import MaccerCore

/// A one-use, process-owned authorization for the selected physical interfaces
/// and the exact saved rules. The root helper verifies the POSIX lock owner's
/// PID rather than accepting an arbitrary process holding a flock lease.
final class HIDSessionPermit {
    let token: String
    /// Exact, bounded bytes read from the saved rules inode at authorization.
    /// The broker consumes this snapshot, so its rules match the permit digest.
    let rulesData: Data
    let rulesDigest: String
    let scopeData: Data
    let scopeDigest: String
    let registryIDs: Set<UInt64>
    private let url: URL
    private let stateLock = NSLock()
    private var descriptor: Int32 = -1
    private var issuedRecord = Data()
    private var issuedAtWallSeconds: UInt64 = 0
    private var expiresAt: UInt64 = 0
    private var authorizedDevice: dev_t = 0
    private var authorizedInode: ino_t = 0
    private var authorizedAuditSession: au_asid_t = 0
    private struct ProcessIdentity: Equatable {
        let pid: pid_t
        let startSeconds: Int64
        let startMicroseconds: Int32
    }
    private struct AuthenticatedHelper {
        let process: ProcessIdentity
        let pidVersion: Int32
        let auditToken: Data
    }
    private var authenticatedHelper: AuthenticatedHelper?

    init(registryIDs: [UInt64], rulesURL: URL, scope: ApplicationScope? = nil) throws {
        guard (1...4).contains(registryIDs.count), registryIDs.allSatisfy({ $0 != 0 }),
              Set(registryIDs).count == registryIDs.count,
              let scope else { throw CocoaError(.fileWriteInvalidFileName) }
        self.registryIDs = Set(registryIDs)

        var audit = auditinfo_addr()
        let session = CGSessionCopyCurrentDictionary() as NSDictionary?
        guard getaudit_addr(&audit, Int32(MemoryLayout<auditinfo_addr>.size)) == 0,
              audit.ai_asid > 0,
              (session?["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value == getuid(),
              (session?["kCGSSessionOnConsoleKey"] as? Bool) == true,
              (session?["kCGSessionLoginDoneKey"] as? Bool) == true else {
            throw CocoaError(.fileWriteNoPermission)
        }

        let path = rulesURL.path
        rulesData = try StableRuleSnapshot.read(path: path, owner: getuid())
        rulesDigest = Self.digest(rulesData)
        scopeData = try HIDScopeSnapshot.encode(scope)
        scopeDigest = Self.digest(scopeData)
        let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW).addingReportingOverflow(120_000_000_000)
        guard !deadline.overflow, deadline.partialValue > 0 else { throw CocoaError(.fileWriteUnknown) }
        expiresAt = deadline.partialValue
        authorizedAuditSession = audit.ai_asid
        let ids = registryIDs.sorted().map(String.init).joined(separator: ",")
        let pathDigest = Self.digest(Data(path.utf8))
        issuedAtWallSeconds = UInt64(Date().timeIntervalSince1970)
        // Only the first byte and the ten zero digits at the end may change.
        // The helper writes its own kernel PID before committing the claim.
        // Keeping the PID field fixed-width makes both writes bounded pwrite
        // operations on the existing inode, with no replacement or truncate.
        let record = "0|maccer-hid-v3|\(getuid())|\(getpid())|\(audit.ai_asid)|\(deadline.partialValue)|\(ids)|\(pathDigest)|\(rulesDigest)|\(scopeDigest)|0000000000\n"

        token = UUID().uuidString.lowercased()
        url = HIDBackendLock.url.deletingLastPathComponent().appendingPathComponent("hid-session-" + token + ".lock")
        let fd = Darwin.open(url.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        descriptor = fd
        do {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(),
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_size == 0, (info.st_mode & 0o777) == 0o600 else {
                throw CocoaError(.fileWriteNoPermission)
            }
            authorizedDevice = info.st_dev
            authorizedInode = info.st_ino
            var ownership = flock()
            ownership.l_type = Int16(F_WRLCK)
            ownership.l_whence = Int16(SEEK_SET)
            guard fcntl(fd, F_SETLK, &ownership) == 0 else { throw CocoaError(.fileWriteUnknown) }
            let bytes = Array(record.utf8)
            let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard written == bytes.count else { throw CocoaError(.fileWriteUnknown) }
            issuedRecord = Data(bytes)
        } catch {
            revoke()
            throw error
        }
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// The record is written in two stages by the helper: first its fixed
    /// width PID, then the claim marker. Read both from our original FD.
    /// No process metadata or socket contents can replace these checks.
    // WindowServer and process metadata queries may block. Never hold
    // the permit state lock across them: revocation must be able to close
    // the kernel-owned record even while a broker query is stalled.
    private func consoleSessionValid() -> Bool {
        var currentAudit = auditinfo_addr()
        guard getaudit_addr(&currentAudit, Int32(MemoryLayout<auditinfo_addr>.size)) == 0,
              currentAudit.ai_asid == authorizedAuditSession else { return false }
        let session = CGSessionCopyCurrentDictionary() as NSDictionary?
        return (session?["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value == getuid() &&
            (session?["kCGSSessionOnConsoleKey"] as? Bool) == true &&
            (session?["kCGSessionLoginDoneKey"] as? Bool) == true
    }

    private func claimedPIDLocked() -> pid_t? {
        guard descriptor >= 0, issuedRecord.count >= 12,
              clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < expiresAt else { return nil }
        var file = stat(), named = stat()
        guard fstat(descriptor, &file) == 0, lstat(url.path, &named) == 0,
              file.st_dev == authorizedDevice, file.st_ino == authorizedInode,
              named.st_dev == authorizedDevice, named.st_ino == authorizedInode,
              file.st_uid == getuid(), file.st_nlink == 1,
              file.st_mode & S_IFMT == S_IFREG, (file.st_mode & 0o777) == 0o600,
              file.st_size == issuedRecord.count else { return nil }
        var observed = [UInt8](repeating: 0, count: issuedRecord.count)
        let count = observed.withUnsafeMutableBytes { Darwin.pread(descriptor, $0.baseAddress, $0.count, 0) }
        guard count == issuedRecord.count, observed[0] == UInt8(ascii: "1"),
              issuedRecord.last == UInt8(ascii: "\n"),
              observed.last == UInt8(ascii: "\n"),
              observed.dropFirst().dropLast(11).elementsEqual(issuedRecord.dropFirst().dropLast(11)),
              observed.count >= 12 else { return nil }
        let pidDigits = observed.dropFirst(observed.count - 11).prefix(10)
        guard pidDigits.allSatisfy({ (48...57).contains($0) }),
              let parsed = Int32(String(decoding: pidDigits, as: UTF8.self)), parsed > 0 else { return nil }
        return parsed
    }

    private func processIdentity(_ parsed: pid_t) -> ProcessIdentity? {
        // sysctl(KERN_PROC_PID) returns start time and effective UID even
        // when macOS denies proc_pidinfo for another user's root process.
        // Keeping start time (including microseconds) prevents recycled PIDs
        // from authenticating a new process on a previously consumed permit.
        var system = kinfo_proc()
        var length = MemoryLayout<kinfo_proc>.size
        var query: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, parsed]
        let lookup = query.withUnsafeMutableBufferPointer {
            sysctl($0.baseAddress, u_int($0.count), &system, &length, nil, 0)
        }
        guard lookup == 0, length == MemoryLayout<kinfo_proc>.size,
              system.kp_proc.p_pid == parsed,
              system.kp_proc.p_stat != SZOMB,
              system.kp_eproc.e_ucred.cr_uid == 0,
              system.kp_proc.p_starttime.tv_sec >= issuedAtWallSeconds,
              system.kp_proc.p_starttime.tv_sec <= UInt64(Date().timeIntervalSince1970) else { return nil }
        let identity = ProcessIdentity(pid: parsed,
                                       startSeconds: Int64(system.kp_proc.p_starttime.tv_sec),
                                       startMicroseconds: Int32(system.kp_proc.p_starttime.tv_usec))

        // BSD process details and executable paths are additional checks
        // when available; neither is guaranteed readable across UIDs. The
        // socket audit token below supplies the mandatory kernel identity.
        var process = proc_bsdinfo()
        let metadataSize = proc_pidinfo(parsed, PROC_PIDTBSDINFO, 0, &process,
                                        Int32(MemoryLayout<proc_bsdinfo>.size))
        if metadataSize == MemoryLayout<proc_bsdinfo>.size {
            guard process.pbi_pid == UInt32(parsed), process.pbi_uid == 0,
                  process.pbi_start_tvsec >= issuedAtWallSeconds,
                  process.pbi_start_tvsec == UInt64(identity.startSeconds),
                  process.pbi_start_tvusec == UInt64(identity.startMicroseconds) else { return nil }
        }
        // Darwin's PROC_PIDPATHINFO_MAXSIZE macro is not imported into Swift.
        var processPath = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(parsed, &processPath, UInt32(processPath.count)) > 0 {
            let expected = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/MaccerHIDPilot")
                .resolvingSymlinksInPath().standardizedFileURL.path
            let actual = URL(fileURLWithPath: String(cString: processPath))
                .resolvingSymlinksInPath().standardizedFileURL.path
            guard actual == expected else { return nil }
        }
        return identity
    }

    private func verifiedClaim() -> ProcessIdentity? {
        stateLock.lock()
        let pid = claimedPIDLocked()
        stateLock.unlock()
        guard let pid, let identity = processIdentity(pid), consoleSessionValid() else { return nil }
        stateLock.lock()
        defer { stateLock.unlock() }
        guard claimedPIDLocked() == pid else { return nil }
        if let authenticatedHelper, authenticatedHelper.process != identity { return nil }
        return identity
    }

    /// Current verified claim PID. For *authorization* always additionally
    /// authenticate the accepted socket with authenticatedPeerToken(fd:).
    var claimedHelperPID: pid_t? {
        verifiedClaim()?.pid
    }

    var isClaimed: Bool { claimedHelperPID != nil }
    var isRevoked: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return descriptor < 0
    }

    /// Kernel-authenticated root peer on this exact claimed permit. This
    /// avoids proc_pidinfo's cross-UID access restrictions while requiring
    /// the process generation, GUI audit session and login identity. A pinned
    /// audit token must remain byte-identical across subsequent connections.
    /// Returns nil after revocation, expiry or a changed process generation.
    func authenticatedPeerToken(fd: Int32) -> Data? {
        var uid: uid_t = 0, gid: gid_t = 0
        var peerPID: pid_t = 0
        var pidLength = socklen_t(MemoryLayout<pid_t>.size)
        var token = audit_token_t()
        var tokenLength = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == 0,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &pidLength) == 0,
              pidLength == MemoryLayout<pid_t>.size, peerPID > 0,
              let process = verifiedClaim(), peerPID == process.pid,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenLength) == 0,
              tokenLength == MemoryLayout<audit_token_t>.size,
              let credentials = Self.decodePeerToken(token),
              credentials.pid == process.pid, credentials.pidVersion > 0,
              credentials.effectiveUID == 0, credentials.auditUID == getuid(),
              credentials.session == authorizedAuditSession else { return nil }
        let data = withUnsafeBytes(of: token) { Data($0) }
        // Confirm the record again after kernel peer interrogation. A
        // concurrently revoked permit cannot pin or authorize a new peer.
        guard processIdentity(process.pid) == process else { return nil }
        stateLock.lock()
        defer { stateLock.unlock() }
        guard claimedPIDLocked() == process.pid else { return nil }
        if let authenticatedHelper {
            guard authenticatedHelper.process == process,
                  authenticatedHelper.pidVersion == credentials.pidVersion,
                  authenticatedHelper.auditToken == data else { return nil }
        } else {
            authenticatedHelper = AuthenticatedHelper(process: process,
                                                        pidVersion: credentials.pidVersion,
                                                        auditToken: data)
        }
        return data
    }

    /// Only available after a successful peer handshake. The PID's complete
    /// kernel process start time is checked again without relying on root
    /// process metadata access; no socket is reopened.
    var authenticatedHelperAlive: Bool {
        stateLock.lock()
        let pinned = authenticatedHelper
        stateLock.unlock()
        guard let pinned else { return false }
        return verifiedClaim() == pinned.process
    }

    private struct PeerCredentials {
        let pid: pid_t
        let pidVersion: Int32
        let effectiveUID: uid_t
        let auditUID: uid_t
        let session: au_asid_t
    }

    /// libbsm's token accessors are the supported way to interpret a kernel
    /// audit token. Load dynamically because the Swift executable does not
    /// otherwise link libbsm. Failure to resolve any accessor fails closed.
    private static func decodePeerToken(_ token: audit_token_t) -> PeerCredentials? {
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
        guard let getPID = BSM.pid, let getVersion = BSM.version,
              let getEUID = BSM.effectiveUID, let getAUID = BSM.auditUID,
              let getSession = BSM.session else { return nil }
        return PeerCredentials(pid: unsafeBitCast(getPID, to: PID.self)(token),
                               pidVersion: unsafeBitCast(getVersion, to: Version.self)(token),
                               effectiveUID: unsafeBitCast(getEUID, to: UID.self)(token),
                               auditUID: unsafeBitCast(getAUID, to: UID.self)(token),
                               session: unsafeBitCast(getSession, to: ASID.self)(token))
    }

    /// Recovery-only signal. Unlike claimedHelperPID this deliberately does
    /// not require a live process: a failed/exited helper may have consumed
    /// the authorization between two app polling ticks. Never use this to
    /// authorize an action; native recovery still requires a free lease.
    var wasClaimed: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        guard descriptor >= 0, issuedRecord.count >= 12 else { return false }
        // A recovery hint must still be tied to the original, exclusively
        // owned permit inode. A replaced path or edited/unlinked file must
        // not trick native recovery into interpreting a forged marker as a
        // genuine helper attempt. Unlike action authorization, a consumed
        // permit remains evidence even after the helper has exited.
        var file = stat(), named = stat()
        guard fstat(descriptor, &file) == 0, lstat(url.path, &named) == 0,
              file.st_dev == authorizedDevice, file.st_ino == authorizedInode,
              named.st_dev == authorizedDevice, named.st_ino == authorizedInode,
              file.st_uid == getuid(), file.st_nlink == 1,
              file.st_mode & S_IFMT == S_IFREG, (file.st_mode & 0o777) == 0o600,
              file.st_size == issuedRecord.count else { return false }
        var bytes = [UInt8](repeating: 0, count: issuedRecord.count)
        let count = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, 0) }
        let pid = bytes.dropFirst(max(0, bytes.count - 11)).prefix(10)
        return count == issuedRecord.count && bytes[0] == UInt8(ascii: "1") &&
            bytes.dropFirst().dropLast(11).elementsEqual(issuedRecord.dropFirst().dropLast(11)) &&
            pid.count == 10 && pid.allSatisfy({ (48...57).contains($0) }) &&
            (Int32(String(decoding: pid, as: UTF8.self)) ?? 0) > 0 &&
            bytes.last == UInt8(ascii: "\n")
    }

    func revoke() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard descriptor >= 0 else { return }
        // Preserve other people's replacement files; a revoked permit is
        // invalid as soon as the owner closes its record lock in any case.
        var file = stat(), path = stat()
        if fstat(descriptor, &file) == 0, lstat(url.path, &path) == 0,
           file.st_dev == path.st_dev, file.st_ino == path.st_ino {
            _ = Darwin.unlink(url.path)
        }
        Darwin.close(descriptor)
        descriptor = -1
        authenticatedHelper = nil
    }

    deinit { revoke() }
}
