import Darwin
import Foundation

/// Only a rule identifier and the foreground identity cross the privilege
/// boundary. Commands, application names and other executable arguments are
/// taken exclusively from the user's immutable authorized rule snapshot.
public struct HIDUserActionRequest: Codable, Equatable {
    public enum Purpose: String, Codable, Hashable { case action, focus, finderDeletion }
    public let purpose: Purpose
    public let ruleID: UUID
    public let bundle: String
    public let path: String
    public let processID: Int32?
    public let issuedAt: TimeInterval
    public init(ruleID: UUID, context: HIDApplicationContext, issuedAt: TimeInterval, purpose: Purpose = .action) {
        self.purpose = purpose
        self.ruleID = ruleID
        bundle = context.bundle
        path = context.path
        processID = context.processID
        self.issuedAt = issuedAt
    }
}

public struct HIDUserActionPolicy {
    private let rules: [UUID: CompiledRule]
    private let focusRules: [UUID: CompiledRule]
    private let finderDeletionRules: [UUID: CompiledRule]
    public static let focusVariable = "accessibility.focused_ui_element.role_string"

    public init(rules: [RemapRule]) {
        let groups = Dictionary(grouping: rules, by: \.id)
        self.rules = groups.compactMapValues { group in
            guard group.count == 1, let rule = group.first, Self.supports(rule) else { return nil }
            return CompiledRule(rule)
        }
        finderDeletionRules = groups.compactMapValues { group in
            guard group.count == 1, let rule = group.first, HIDFinderDeletionPolicy.supports(rule) else { return nil }
            return CompiledRule(rule)
        }
        focusRules = groups.compactMapValues { group in
            guard group.count == 1, let rule = group.first, rule.enabled,
                  rule.conditions.contains(where: Self.isFocusCondition),
                  rule.conditions.allSatisfy({ Self.isAppCondition($0) || Self.isFocusCondition($0) || Self.isLocalVariable($0) })
            else { return nil }
            var scoped = rule
            scoped.conditions = rule.conditions.filter(Self.isAppCondition)
            return CompiledRule(scoped)
        }
    }

    public static func isAppCondition(_ condition: Condition) -> Bool {
        condition.type == "frontmost_application_if" || condition.type == "frontmost_application_unless"
    }

    public static func isFocusCondition(_ condition: Condition) -> Bool {
        condition.type == "focused_nontext" ||
            ((condition.type == "variable_if" || condition.type == "variable_unless") && condition.name == focusVariable)
    }

    public static func isLocalVariable(_ condition: Condition) -> Bool {
        (condition.type == "variable_if" || condition.type == "variable_unless") &&
            !condition.name.isEmpty && !condition.name.hasPrefix("accessibility.") && !condition.name.hasPrefix("system.")
    }

    /// Action-only, one-shot rules with app conditions are independently
    /// verifiable in the GUI process. Never interpret a failed/unknown
    /// accessibility condition as permission to execute a file action.
    public static func supports(_ rule: RemapRule) -> Bool {
        guard rule.enabled, rule.input.kind == "key", !KeyCodes.isModifier(rule.input.code),
              HIDKeyboardUsage.usage(rule.input.code) != nil,
              rule.input.modifiers & (Modifiers.fn | Modifiers.caps) == 0,
              rule.alone.isEmpty, rule.actions.count == 1,
              let action = rule.actions.first, action.stroke == nil, action.lazy != true,
              !action.repeats, rule.conditions.allSatisfy(isAppCondition) else { return false }
        switch action.kind {
        case "shell": return !action.value.isEmpty && action.value != HIDFinderDeletionPolicy.importedCommand
        case "open": return !action.value.isEmpty
        case "displaySleep", "missionControl": return true
        default: return false
        }
    }

    public func authorize(_ request: HIDUserActionRequest, current: HIDApplicationContext?,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Action? {
        guard request.purpose == .action, let current, !InputSafety.excludedApplication(current.bundle),
              request.bundle == current.bundle, request.path == current.path, request.processID == current.processID,
              request.issuedAt.isFinite, now.isFinite,
              now >= request.issuedAt, now - request.issuedAt <= 0.100,
              let candidate = rules[request.ruleID],
              !current.path.isEmpty || !candidate.rule.conditions.contains(where: { !$0.paths.isEmpty }),
              candidate.matches(candidate.rule.input, bundle: current.bundle, path: current.path, variable: { _ in "0" })
        else { return nil }
        return candidate.rule.actions.first
    }

    /// An exact, current app-only rule check authorizes reading the role of
    /// the focused accessibility element, not its value, text or selection.
    public func authorizeFocus(_ request: HIDUserActionRequest, current: HIDApplicationContext?,
                               now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard request.purpose == .focus, let current, !InputSafety.excludedApplication(current.bundle),
              request.bundle == current.bundle, request.path == current.path, request.processID == current.processID,
              request.issuedAt.isFinite, now.isFinite, now >= request.issuedAt,
              now - request.issuedAt <= HIDActionSocket.timeout,
              let candidate = focusRules[request.ruleID],
              !current.path.isEmpty || !candidate.rule.conditions.contains(where: { !$0.paths.isEmpty })
        else { return false }
        return candidate.matches(candidate.rule.input, bundle: current.bundle, path: current.path, variable: { _ in "0" })
    }

    public func authorizeFinderDeletion(_ request: HIDUserActionRequest, current: HIDApplicationContext?,
                                        focusRole: String?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard request.purpose == .finderDeletion, let current,
              current.bundle == "com.apple.finder", request.bundle == current.bundle, request.path == current.path,
              request.processID == current.processID,
              let focusRole, Self.validFocusRole(focusRole), !focusRole.hasPrefix("AXText"),
              request.issuedAt.isFinite, now.isFinite, now >= request.issuedAt,
              now - request.issuedAt <= HIDActionSocket.timeout,
              let candidate = finderDeletionRules[request.ruleID] else { return false }
        let modifiers = candidate.rule.input.modifiers | (current.capsLock ? Modifiers.caps : 0)
        let input = Stroke(code: candidate.rule.input.code, modifiers: modifiers)
        return candidate.matches(input, bundle: current.bundle, path: current.path,
                                 variable: { $0 == Self.focusVariable ? focusRole : "0" })
    }

    public static func validFocusRole(_ role: String) -> Bool {
        role.hasPrefix("AX") && role != "AXUnknown" && role.utf8.count <= 255
    }
}

/// Local, bounded, peer-authenticated stream transport. No keyboard contents
/// or executable action data are sent. Both sides use monotonic deadlines.
public enum HIDActionSocket {
    public static let maxMessage = 4096
    public static let timeout: TimeInterval = 0.080

    public static func directory(uid: uid_t, token: String) -> String? {
        guard let id = UUID(uuidString: token), id.uuidString.lowercased() == token else { return nil }
        return "/tmp/maccer-hid-\(uid)-\(token)"
    }

    private static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            target.copyBytes(from: bytes)
        }
        return address
    }

    public static func configure(_ fd: Int32) -> Bool {
        var yes: Int32 = 1
        return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 &&
            fcntl(fd, F_SETFL, O_NONBLOCK) == 0 &&
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    public static func listener(path: String) -> Int32 {
        guard var address = address(path) else { return -1 }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        guard configure(fd) else { close(fd); return -1 }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { close(fd); return -1 }
        guard chmod(path, 0o600) == 0, listen(fd, 2) == 0 else {
            close(fd); unlink(path); return -1
        }
        return fd
    }

    public static func peer(_ fd: Int32, uid expectedUID: uid_t, pid expectedPID: pid_t? = nil) -> pid_t? {
        var uid: uid_t = 0, gid: gid_t = 0
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == expectedUID,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0,
              length == MemoryLayout<pid_t>.size, pid > 0,
              expectedPID == nil || pid == expectedPID else { return nil }
        return pid
    }

    public static func peerToken(_ fd: Int32, uid: uid_t, pid: pid_t) -> Data? {
        guard peer(fd, uid: uid, pid: pid) != nil else { return nil }
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout<audit_token_t>.size else { return nil }
        return withUnsafeBytes(of: &token) { Data($0) }
    }

    private static func wait(_ fd: Int32, event: Int16, deadline: TimeInterval) -> Bool {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, remaining.isFinite else { return false }
            var descriptor = pollfd(fd: fd, events: event, revents: 0)
            let result = poll(&descriptor, 1, Int32(max(1, min(1000, ceil(remaining * 1000)))))
            if result < 0 && errno == EINTR { continue }
            return result == 1 && descriptor.revents & event != 0
        }
    }

    public static func connect(path: String, uid: uid_t, pid: pid_t, deadline: TimeInterval) -> Int32 {
        guard var address = address(path) else { return -1 }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        guard configure(fd) else { close(fd); return -1 }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if result != 0 {
            guard errno == EINPROGRESS, wait(fd, event: Int16(POLLOUT), deadline: deadline) else { close(fd); return -1 }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { close(fd); return -1 }
        }
        guard peer(fd, uid: uid, pid: pid) != nil else { close(fd); return -1 }
        return fd
    }

    public static func write(_ fd: Int32, bytes: [UInt8], deadline: TimeInterval) -> Bool {
        var offset = 0
        return bytes.withUnsafeBytes { raw in
            while offset < raw.count {
                guard wait(fd, event: Int16(POLLOUT), deadline: deadline) else { return false }
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    public static func read(_ fd: Int32, count: Int, deadline: TimeInterval) -> [UInt8]? {
        guard count > 0, count <= maxMessage else { return nil }
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        let ok = bytes.withUnsafeMutableBytes { raw in
            while offset < raw.count {
                guard wait(fd, event: Int16(POLLIN), deadline: deadline) else { return false }
                let got = Darwin.read(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if got < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard got > 0 else { return false }
                offset += got
            }
            return true
        }
        return ok ? bytes : nil
    }

    public static func send(_ request: HIDUserActionRequest, fd: Int32, deadline: TimeInterval) -> Bool {
        guard let data = try? JSONEncoder().encode(request), !data.isEmpty, data.count <= maxMessage else { return false }
        let size = UInt32(data.count)
        let header = [UInt8(size >> 24), UInt8(truncatingIfNeeded: size >> 16),
                      UInt8(truncatingIfNeeded: size >> 8), UInt8(truncatingIfNeeded: size)]
        return write(fd, bytes: header + data, deadline: deadline)
    }

    public static func receive(fd: Int32, deadline: TimeInterval) -> HIDUserActionRequest? {
        guard let header = read(fd, count: 4, deadline: deadline) else { return nil }
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard let data = read(fd, count: count, deadline: deadline) else { return nil }
        return try? JSONDecoder().decode(HIDUserActionRequest.self, from: Data(data))
    }

    public static func sendFocusRole(_ role: String, fd: Int32, deadline: TimeInterval) -> Bool {
        guard HIDUserActionPolicy.validFocusRole(role) else { return false }
        let bytes = Array(role.utf8)
        return write(fd, bytes: [UInt8(bytes.count)] + bytes, deadline: deadline)
    }

    public static func receiveFocusRole(fd: Int32, deadline: TimeInterval) -> String? {
        guard let header = read(fd, count: 1, deadline: deadline),
              let data = read(fd, count: Int(header[0]), deadline: deadline),
              let role = String(bytes: data, encoding: .utf8), HIDUserActionPolicy.validFocusRole(role) else { return nil }
        return role
    }
}
