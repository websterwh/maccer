import CryptoKit
import Darwin
import Foundation
import MaccerCore

// Standalone, unprivileged smoke test; intentionally not part of the normal
// MaccerCore XCTest target, because HIDSessionPermit belongs to the GUI app.
// Build with HIDBackendLock.swift + HIDSessionPermit.swift and MaccerCore.
@main
struct PermitLifecycleSmoke {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }

    static func main() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("maccer-permit-smoke-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let rules = scratch.appendingPathComponent("rules.json")
        let bytes = Data("{\"rules\":[]}".utf8)
        try bytes.write(to: rules)

        let permit = try HIDSessionPermit(
            registryIDs: [789, 123], rulesURL: rules,
            scope: ApplicationScope(systemWide: false, identifiers: ["com.apple.finder"]))
        defer { permit.revoke() }
        let tokenPath = HIDBackendLock.url.deletingLastPathComponent()
            .appendingPathComponent("hid-session-\(permit.token).lock")
        require(permit.registryIDs == Set([123, 789]), "selected devices changed")
        require(permit.rulesData == bytes, "not the exact immutable rules snapshot")
        require(!permit.wasClaimed && !permit.isClaimed && !permit.authenticatedHelperAlive,
                "unclaimed permit reported active")

        let fd = open(tokenPath.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        require(fd >= 0, "could not inspect disposable permit")
        defer { close(fd) }
        var info = stat()
        require(fstat(fd, &info) == 0 && info.st_size > 100 && info.st_size < 512,
                "permit record size invalid")
        let pidOffset = off_t(info.st_size - 11)
        let marker: UInt8 = 49  // '1'
        require(withUnsafeBytes(of: marker) { pwrite(fd, $0.baseAddress, 1, 0) } == 1,
                "could not write synthetic marker")
        require(!permit.wasClaimed, "uninitialized helper PID counted as a claim")
        let pidString = String(format: "%010d", getpid())
        require(pidString.withCString { pwrite(fd, $0, 10, pidOffset) } == 10,
                "could not write synthetic helper PID")
        require(permit.wasClaimed, "valid-looking consumed marker not seen for recovery")
        require(!permit.isClaimed && !permit.authenticatedHelperAlive,
                "unprivileged synthetic helper was authorized")

        var pair: [Int32] = [0, 0]
        require(pair.withUnsafeMutableBufferPointer {
            socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress!)
        } == 0, "socketpair failed")
        defer { pair.forEach { close($0) } }
        require(permit.authenticatedPeerToken(fd: pair[0]) == nil,
                "unprivileged socket peer was authorized")

        require(chmod(tokenPath.path, 0o644) == 0, "could not change disposable permit mode")
        require(!permit.wasClaimed, "permission downgrade not detected")
        require(chmod(tokenPath.path, 0o600) == 0, "could not restore permit mode")
        require(permit.wasClaimed, "valid mode change was not recovered")

        let moved = tokenPath.deletingLastPathComponent()
            .appendingPathComponent("hid-session-synthetic-\(UUID().uuidString).lock")
        require(rename(tokenPath.path, moved.path) == 0, "could not move disposable token")
        defer { _ = rename(moved.path, tokenPath.path) }
        // A new 0600 path with identical bytes is not the original locked FD.
        var record = [UInt8](repeating: 0, count: Int(info.st_size))
        require(record.withUnsafeMutableBytes {
            pread(fd, $0.baseAddress, $0.count, 0)
        } == info.st_size, "could not read synthetic record")
        let substitute = open(tokenPath.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        require(substitute >= 0, "could not create synthetic replacement")
        require(record.withUnsafeBytes { write(substitute, $0.baseAddress, $0.count) } == record.count,
                "could not write synthetic replacement")
        close(substitute)
        require(!permit.wasClaimed, "same-content replacement inode was accepted")
        require(unlink(tokenPath.path) == 0, "could not remove synthetic replacement")
        require(rename(moved.path, tokenPath.path) == 0, "could not restore original token")
        require(permit.wasClaimed, "original retained descriptor no longer recognized")

        permit.revoke()
        require(!permit.wasClaimed && !permit.isClaimed && !permit.authenticatedHelperAlive,
                "revoked permit remained live")
        require(!FileManager.default.fileExists(atPath: tokenPath.path), "permit path not revoked")
        print("PASS: retained-FD claim, fake peer rejected, mode/path replacement rejected, revocation")
    }
}
