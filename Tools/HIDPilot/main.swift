import Foundation
import Darwin
import CryptoKit

@_cdecl("maccer_hid_classify")
func classifyHID(_ page: UInt32, _ usage: UInt32, _ relative: Bool,
                 _ minimum: Int64, _ maximum: Int64) -> Int32 {
    HIDReportRoute.classify(page: page, usage: usage, relative: relative, minimum: minimum, maximum: maximum).rawValue
}

/// The device callback is the only caller. A sequence is never reused,
/// including when a request fails; transport failure ends capture.
private final class BrokerTransport {
    let socketPath: String
    let owner: uid_t
    let appPID: pid_t
    private let peerAuthority: BrokerPeerAuthority
    private var sequence: UInt64 = 0
    private(set) var failed = false
    private var pendingDeletionUntil: TimeInterval = 0

    init?(socketPath: String, owner: uid_t, appPID: pid_t) {
        guard let executable = BrokerPeerAuthority.bundledAppExecutable(),
              let authority = BrokerPeerAuthority(
                  owner: owner, appPID: appPID, expectedExecutable: executable,
                  socketPath: socketPath) else { return nil }
        self.socketPath = socketPath; self.owner = owner; self.appPID = appPID
        peerAuthority = authority
    }

    private func confirmed(_ fd: Int32) -> Bool {
        guard peerAuthority.authenticate(fd: fd) else { failed = true; return false }
        return true
    }
    private func continued() -> Bool {
        guard peerAuthority.stillAuthenticated() else { failed = true; return false }
        return true
    }

    private func connect(_ kind: HIDActionFrame.Kind, request: HIDUserActionRequest? = nil) -> (Int32, TimeInterval)? {
        guard !failed, sequence < 24_000 else { failed = true; return nil }
        sequence += 1
        let issuedAt = request?.issuedAt ?? ProcessInfo.processInfo.systemUptime
        let deadline = issuedAt + HIDActionSocket.timeout
        let fd = HIDActionSocket.connect(path: socketPath, uid: owner, pid: appPID, deadline: deadline)
        guard fd >= 0 else { failed = true; return nil }
        guard confirmed(fd) else { close(fd); return nil }
        let frame = HIDActionFrame(kind: kind, sequence: sequence, issuedAt: issuedAt, request: request)
        guard HIDActionSocket.sendFrame(frame, fd: fd, deadline: deadline) else {
            close(fd); failed = true; return nil
        }
        return (fd, deadline)
    }

    func startup() -> Bool {
        guard let (fd, deadline) = connect(.startup) else { return false }
        defer { close(fd) }
        let ok = HIDActionSocket.read(fd, count: 1, deadline: deadline) == [1] && continued()
        if !ok { failed = true }
        return ok
    }

    func focus(_ request: HIDUserActionRequest) -> String? {
        guard let (fd, deadline) = connect(.request, request: request) else { return nil }
        defer { close(fd) }
        let reply = HIDActionSocket.receiveFocusReply(fd: fd, deadline: deadline)
        guard continued() else { return nil }
        switch reply {
        case .role(let role): return role
        case .denied: return nil
        case .disconnected: failed = true; return nil
        }
    }

    func send(_ request: HIDUserActionRequest) -> Bool {
        guard let (fd, deadline) = connect(.request, request: request) else { return false }
        defer { close(fd) }
        guard var reply = HIDActionSocket.read(fd, count: 1, deadline: deadline) else { failed = true; return false }
        if request.purpose == .finderDeletion && reply == [2] {
            guard continued() else { return false }
            guard HIDActionSocket.write(fd, bytes: [3], deadline: deadline),
                  let committed = HIDActionSocket.read(fd, count: 1, deadline: deadline) else {
                failed = true; return false
            }
            reply = committed
        }
        guard continued() else { return false }
        guard reply == [1] || reply == [0] else { failed = true; return false }
        if request.purpose == .finderDeletion && reply == [1] {
            pendingDeletionUntil = ProcessInfo.processInfo.systemUptime + 3
        }
        return true
    }

    /// New meaningful input from an authorized interface cancels an older
    /// deletion transaction before it can proceed. Releases and ordinary
    /// pointer motion do not cancel the initiating shortcut.
    func cancelPendingDeletion(route: HIDReportRoute, value: Int64) -> Bool {
        guard ProcessInfo.processInfo.systemUptime < pendingDeletionUntil else { return true }
        guard value != 0, route != .x, route != .y else { return true }
        pendingDeletionUntil = 0
        guard let (fd, deadline) = connect(.cancel) else { return false }
        defer { close(fd) }
        let ok = HIDActionSocket.read(fd, count: 1, deadline: deadline) == [1] && continued()
        if !ok { failed = true }
        return ok
    }
}

private final class Pilot {
    var router: HIDInputRouter
    let transport: BrokerTransport
    init?(rules: [RemapRule], scope: ApplicationScope, socketPath: String, owner: uid_t, appPID: pid_t) {
        guard let transport = BrokerTransport(
            socketPath: socketPath, owner: owner, appPID: appPID) else { return nil }
        self.transport = transport
        router = HIDInputRouter(rules: rules, allowUserActions: true, allowFinderDeletion: true, scope: scope,
                                focusResolver: { transport.focus($0) })
    }

    func emit(_ reports: [HIDOutputReport]) {
        guard !router.failed, !transport.failed else { maccer_hid_abort(); return }
        for output in reports {
            let ok: Bool
            switch output {
            case .keyboard(let report):
                ok = report.keys.withUnsafeBufferPointer { maccer_hid_post(report.modifiers, $0.baseAddress, $0.count, report.fn) }
            case .auxiliary(.consumer(let keys)):
                ok = keys.withUnsafeBufferPointer { maccer_hid_post_aux(HIDReportRoute.consumer.rawValue, $0.baseAddress, $0.count) }
            case .auxiliary(.system(let keys)):
                ok = keys.withUnsafeBufferPointer { maccer_hid_post_aux(HIDReportRoute.system.rawValue, $0.baseAddress, $0.count) }
            case .auxiliary(.pointer(let report)):
                ok = maccer_hid_post_pointer(report.buttons, report.x, report.y, report.wheel, report.pan)
            case .userAction(let request):
                ok = transport.send(request)
            }
            if !ok { maccer_hid_abort(); return }
        }
    }
}

private func loadRules(_ path: String, owner: uid_t) throws -> (rules: [RemapRule], digest: String) {
    // The approved helper may run as root. Never follow a rules-file
    // symlink, block opening a FIFO, or read an unbounded/special file.
    let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw RuleError.invalid("Cannot open rules") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    let limit = 8 * 1024 * 1024
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == owner, info.st_nlink == 1,
          info.st_size >= 0, info.st_size <= limit else {
        throw RuleError.invalid("Rules must be a regular, user-owned file")
    }
    var data = Data()
    while data.count <= limit {
        let count = min(64 * 1024, limit + 1 - data.count)
        guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { break }
        data.append(chunk)
    }
    guard data.count <= limit else { throw RuleError.invalid("Rules too large") }
    guard data.count <= limit, fstat(fd, &info) == 0, info.st_size == data.count else { throw RuleError.invalid("Rules changed during read") }
    let result = try RuleImporter.decode(data)
    guard result.warnings.isEmpty else { throw RuleError.invalid("Invalid rules") }
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return (result.rules, digest)
}

private let args = CommandLine.arguments
if args.count == 2 && args[1] == "--list" {
    exit(maccer_hid_list())
}
if args.count == 3 && args[1] == "--check-rules" {
    do {
        let rules = try loadRules(args[2], owner: getuid()).rules.filter(\.enabled)
        let supported = rules.filter { HIDKeyboardEngine.supports($0, allowUserActions: true, allowFocus: true) || HIDInputRouter.supportsPointer($0) }.count
        let guardedDeletion = rules.filter(HIDFinderDeletionPolicy.supports).count
        print("Enabled rules: \(rules.count); structurally supported: \(supported); not supported: \(rules.count - supported)")
        print("Additional guarded Finder deletion candidates: \(guardedDeletion) (require validated live Finder selection and permissions)")
        print("Structural compatibility only. No input devices opened and no actions executed.")
        exit(0)
    } catch {
        fputs("Could not load a valid native rule file.\n", stderr)
        exit(2)
    }
}

private let ids = args.count == 6 ? args[2].split(separator: ",", omittingEmptySubsequences: false).compactMap { UInt64($0) } : []
guard args.count == 6, args[1] == "--pilot", (1...4).contains(ids.count),
      ids.count == args[2].split(separator: ",", omittingEmptySubsequences: false).count,
      ids.allSatisfy({ $0 != 0 }), Set(ids).count == ids.count, UUID(uuidString: args[4]) != nil else {
    fputs("Usage: MaccerHIDPilot --list OR --check-rules <rules.json> OR --pilot <registry-id[,registry-id...]> <rules.json> <session-token> <scope-base64>\n", stderr)
    exit(2)
}
guard geteuid() == 0,
      let rawOwner = ProcessInfo.processInfo.environment["SUDO_UID"],
      let owner = uid_t(rawOwner), owner != 0 else {
    fputs("The hardware pilot requires explicit administrator authorization. No input was opened.\n", stderr)
    exit(3)
}
do {
    guard args[5].utf8.count <= 12000,
          let scopeData = Data(base64Encoded: args[5]), scopeData.base64EncodedString() == args[5] else {
        throw RuleError.invalid("Invalid scope")
    }
    let scope = try HIDScopeSnapshot.decode(scopeData)
    let scopeDigest = SHA256.hash(data: scopeData).map { String(format: "%02x", $0) }.joined()
    let loaded = try loadRules(args[3], owner: owner)
    let pathDigest = SHA256.hash(data: Data(args[3].utf8)).map { String(format: "%02x", $0) }.joined()
    let appPID = ids.withUnsafeBufferPointer { selected in
        maccer_hid_permit_owner_pid(selected.baseAddress, selected.count, args[4], pathDigest, loaded.digest, scopeDigest)
    }
    guard appPID > 0, let directory = HIDActionSocket.directory(uid: owner, token: args[4]) else {
        fputs("No live scoped application authorization. No input was opened.\n", stderr)
        exit(4)
    }
    let socketPath = directory + "/actions.sock"
    guard let pilot = Pilot(rules: loaded.rules, scope: scope, socketPath: socketPath,
                            owner: owner, appPID: appPID) else {
        fputs("Broker identity could not be verified. No input was opened.\n", stderr)
        exit(4)
    }
    let result = ids.withUnsafeBufferPointer { selected in
        maccer_hid_run(selected.baseAddress, selected.count, args[4], pathDigest, loaded.digest, scopeDigest, Unmanaged.passUnretained(pilot).toOpaque(), { context, device, rawRoute, usage, value, bundle, path, capsLock, pid in
            guard let context else { maccer_hid_abort(); return }
            let p = Unmanaged<Pilot>.fromOpaque(context).takeUnretainedValue()
            let app = bundle.map { HIDApplicationContext(bundle: String(cString: $0), path: path.map { String(cString: $0) } ?? "", capsLock: capsLock, processID: pid) }
            guard let route = HIDReportRoute(rawValue: rawRoute) else { maccer_hid_abort(); return }
            guard p.transport.cancelPendingDeletion(route: route, value: value) else { maccer_hid_abort(); return }
            let reports = p.router.process(route: route, device: device, usage: usage, value: value, context: app)
            p.emit(reports)
        }, { context, bundle, path, capsLock, pid in
            guard let context else { maccer_hid_abort(); return }
            let p = Unmanaged<Pilot>.fromOpaque(context).takeUnretainedValue()
            let app = bundle.map { HIDApplicationContext(bundle: String(cString: $0), path: path.map { String(cString: $0) } ?? "", capsLock: capsLock, processID: pid) }
            let reports = p.router.advance(context: app)
            p.emit(reports)
        }, { context in
            guard let context else { return true }
            return Unmanaged<Pilot>.fromOpaque(context).takeUnretainedValue().router.requiresFreshMotionContext
        }, { context in
            guard let context else { return false }
            return Unmanaged<Pilot>.fromOpaque(context).takeUnretainedValue().transport.startup()
        })
    }
    // The C++ bridge has already released physical devices and attempted
    // neutral driver reports. Clear all local owners and pending actions
    // without attempting any additional transport after teardown.
    pilot.router.terminate()
    withExtendedLifetime(pilot) {}
    exit(result)
} catch {
    // Do not print configuration contents, key state or input data.
    fputs("Could not load a valid native rule file. No input was opened.\n", stderr)
    exit(2)
}
