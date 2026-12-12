import Foundation
import Darwin
import CryptoKit
import MaccerCore

/// Live nonprivileged integration of the real GUI permit and broker.
/// No IOHID access, no application launch, no Automation prompt. All
/// configuration mutations target a unique disposable fixture.
@main struct AuthorizationSmoke {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }

    static func main() throws {
        guard getuid() != 0, geteuid() == getuid() else { exit(3) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("maccer-auth-fixture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("rules.json")
        let original = RemapRule(title: "Authorization fixture",
            input: Stroke(code: 14, modifiers: Modifiers.command),
            actions: [Action(kind: "open", value: "com.example.maccer-never-launch", repeats: false)])
        let data = try JSONEncoder().encode([original])
        try data.write(to: url)
        let permit = try HIDSessionPermit(registryIDs: [123, 789], rulesURL: url,
            scope: ApplicationScope(systemWide: false, identifiers: ["com.apple.finder"]))
        defer { permit.revoke() }
        let broker = try HIDUserActionBroker(permit: permit)
        defer { broker.revoke() }
        let directory = HIDActionSocket.directory(uid: getuid(), token: permit.token)!
        let socket = directory + "/actions.sock"
        let lock = HIDBackendLock.url.deletingLastPathComponent().appendingPathComponent("hid-session-" + permit.token + ".lock")
        let app = HIDApplicationContext(bundle: "com.apple.finder", processID: getpid())
        let input = Stroke(code: 14, modifiers: Modifiers.command, sides: 8)
        func rejected(_ frame: HIDActionFrame) -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + 0.4
            let fd = HIDActionSocket.connect(path: socket, uid: getuid(), pid: getpid(), deadline: deadline)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            _ = HIDActionSocket.sendFrame(frame, fd: fd, deadline: deadline)
            // The real broker must close the socket, not acknowledge a
            // same-user request as though it came from the root helper.
            return HIDActionSocket.read(fd, count: 1, deadline: deadline) == nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        require(rejected(.init(kind: .startup, sequence: 1, issuedAt: now)), "unclaimed same-user startup acknowledged")
        require(permit.rulesData == data && permit.registryIDs == Set([123, 789]), "snapshot or device scope changed")
        var changed = original
        changed.actions = [Action(kind: "open", value: "com.example.maccer-changed", repeats: false)]
        try JSONEncoder().encode([changed]).write(to: url)
        require(permit.rulesData == data, "live fixture mutation changed snapshot")
        let policy = HIDUserActionPolicy(rules: try RuleImporter.decode(permit.rulesData).rules)
        let proof = HIDUserActionRequest(ruleID: original.id, context: app, issuedAt: now,
                                         input: input, deviceID: 123)
        require(policy.authorize(proof, current: app, now: now)?.value == original.actions.first?.value, "snapshot rule was replaced")
        // Only mutate the disposable permit created by this process. Even
        // a forged committed claim naming this PID must not authenticate.
        let fd = Darwin.open(lock.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        require(fd >= 0, "fixture permit unavailable")
        var info = stat()
        require(fstat(fd, &info) == 0 && info.st_size > 11, "invalid fixture record")
        let fakePID = String(format: "%010d", getpid())
        require(fakePID.withCString { pwrite(fd, $0, 10, info.st_size - 11) } == 10, "cannot write fixture claim PID")
        require(pwrite(fd, "1", 1, 0) == 1, "cannot write fixture claim marker")
        close(fd)
        require(permit.claimedHelperPID == nil && !permit.authenticatedHelperAlive, "nonroot claim accepted")
        let time = ProcessInfo.processInfo.systemUptime
        require(rejected(.init(kind: .startup, sequence: 1, issuedAt: time)), "forged startup acknowledged")
        let issued = ProcessInfo.processInfo.systemUptime
        let request = HIDUserActionRequest(ruleID: original.id, context: app, issuedAt: issued,
                                           input: input, deviceID: 999)
        require(rejected(.init(kind: .request, sequence: 2, issuedAt: issued, request: request)), "out-of-scope request acknowledged")
        broker.revoke()
        permit.revoke()
        require(!permit.authenticatedHelperAlive && !FileManager.default.fileExists(atPath: lock.path), "revoked permit remains usable")
        print("PASS: real broker rejected nonroot startup, forged claim and out-of-scope request; immutable rule snapshot and revocation verified.")
    }
}
