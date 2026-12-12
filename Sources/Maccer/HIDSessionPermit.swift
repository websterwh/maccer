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
    private let url: URL
    private let stateLock = NSLock()
    private var descriptor: Int32 = -1
    private var issuedRecord = Data()
    private var issuedAtWallSeconds: UInt64 = 0
    private var expiresAt: UInt64 = 0
    private var authorizedDevice: dev_t = 0
    private var authorizedInode: ino_t = 0
    private var authorizedAuditSession: au_asid_t = 0

    init(registryIDs: [UInt64], rulesURL: URL, scope: ApplicationScope? = nil) throws {
        guard (1...4).contains(registryIDs.count), registryIDs.allSatisfy({ $0 != 0 }),
              Set(registryIDs).count == registryIDs.count,
              let scope else { throw CocoaError(.fileWriteInvalidFileName) }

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
        rulesData = try Self.readRules(at: path)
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

    private static func readRules(at path: String) throws -> Data {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(fd) }
        var info = stat()
        let limit = 8 * 1024 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= limit else { throw CocoaError(.fileReadUnknown) }
        var data = Data()
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        while data.count <= limit {
            let next = try handle.read(upToCount: min(64 * 1024, limit + 1 - data.count)) ?? Data()
            if next.isEmpty { break }
            data.append(next)
        }
        guard data.count <= limit, fstat(fd, &info) == 0,
              info.st_size == data.count else { throw CocoaError(.fileReadUnknown) }
        return data
    }

    /// The verified, live privileged helper for this *exact* one-use claim.
    /// Compare this PID with the kernel LOCAL_PEERPID from each broker socket
    /// before accepting a request. Returning nil fails closed on expiry,
    /// process exit, PID reuse, session changes or file tampering.
    var claimedHelperPID: pid_t? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard descriptor >= 0, issuedRecord.count > 1,
              clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < expiresAt else { return nil }
        var currentAudit = auditinfo_addr()
        guard getaudit_addr(&currentAudit, Int32(MemoryLayout<auditinfo_addr>.size)) == 0,
              currentAudit.ai_asid == authorizedAuditSession else { return nil }
        let session = CGSessionCopyCurrentDictionary() as NSDictionary?
        guard (session?["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value == getuid(),
              (session?["kCGSSessionOnConsoleKey"] as? Bool) == true,
              (session?["kCGSessionLoginDoneKey"] as? Bool) == true else { return nil }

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

        // Cross-UID BSD process information may be denied to the GUI app.
        // When available, verify it; the broker independently requires the
        // kernel-authenticated root UID, claimed PID and peer audit token.
        var process = proc_bsdinfo()
        let metadataSize = proc_pidinfo(parsed, PROC_PIDTBSDINFO, 0, &process,
                                        Int32(MemoryLayout<proc_bsdinfo>.size))
        if metadataSize == MemoryLayout<proc_bsdinfo>.size {
            guard process.pbi_pid == UInt32(parsed), process.pbi_uid == 0,
                  process.pbi_start_tvsec >= issuedAtWallSeconds,
                  process.pbi_start_tvsec <= UInt64(Date().timeIntervalSince1970) else { return nil }
        }
        // Darwin's PROC_PIDPATHINFO_MAXSIZE macro is not imported into Swift.
        var processPath = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(parsed, &processPath, UInt32(processPath.count)) > 0 else { return nil }
        let expected = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/MaccerHIDPilot")
            .resolvingSymlinksInPath().standardizedFileURL.path
        let actual = URL(fileURLWithPath: String(cString: processPath))
            .resolvingSymlinksInPath().standardizedFileURL.path
        guard actual == expected else { return nil }
        return parsed
    }

    var isClaimed: Bool { claimedHelperPID != nil }

    /// Recovery-only signal. Unlike claimedHelperPID this deliberately does
    /// not require a live process: a failed/exited helper may have consumed
    /// the authorization between two app polling ticks. Never use this to
    /// authorize an action; native recovery still requires a free lease.
    var wasClaimed: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        guard descriptor >= 0, issuedRecord.count >= 12 else { return false }
        var bytes = [UInt8](repeating: 0, count: issuedRecord.count)
        let count = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, 0) }
        return count == issuedRecord.count && bytes[0] == UInt8(ascii: "1") &&
            bytes.dropFirst().dropLast(11).elementsEqual(issuedRecord.dropFirst().dropLast(11)) &&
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
    }

    deinit { revoke() }
}
