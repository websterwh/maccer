// Test-only reference model. Never linked into Maccer.
#if SWIFT_PACKAGE
@testable import MaccerCore
#endif
import Darwin
import Foundation

/// Only the matched shortcut, selected source device, rule identifier and
/// foreground identity cross the privilege boundary. Executable arguments are
/// taken exclusively from the user's immutable authorized rule snapshot.
public struct HIDUserActionRequest: Codable, Equatable {
    public enum Purpose: String, Codable, Hashable { case action, focus, finderDeletion }
    public let purpose: Purpose
    public let ruleID: UUID
    public let bundle: String
    public let path: String
    public let processID: Int32?
    public let issuedAt: TimeInterval
    public let input: Stroke
    public let deviceID: UInt64

    /// A focus proof may be consumed by exactly the immediately following
    /// deletion request for the same physical event. It is not a reusable
    /// application/focus cache, and never authorizes execution by itself.
    public func isFinderFocusProof(for request: HIDUserActionRequest) -> Bool {
        purpose == .focus && request.purpose == .finderDeletion &&
            ruleID == request.ruleID && bundle == request.bundle && path == request.path &&
            processID == request.processID && issuedAt == request.issuedAt &&
            input == request.input && deviceID == request.deviceID
    }
    public init(ruleID: UUID, context: HIDApplicationContext, issuedAt: TimeInterval, input: Stroke, deviceID: UInt64, purpose: Purpose = .action) {
        self.purpose = purpose
        self.ruleID = ruleID
        bundle = context.bundle
        path = context.path
        processID = context.processID
        self.issuedAt = issuedAt
        self.input = input
        self.deviceID = deviceID
    }
}

public struct HIDUserActionPolicy {
    private let rules: [UUID: CompiledRule]
    private let focusRules: [UUID: CompiledRule]
    private let finderDeletionRules: [UUID: CompiledRule]
    private let ordered: [UInt16: [CompiledRule]]
    private let uniqueIDs: Set<UUID>
    public static let focusVariable = "accessibility.focused_ui_element.role_string"

    public init(rules: [RemapRule]) {
        let groups = Dictionary(grouping: rules, by: \.id)
        ordered = Dictionary(grouping: rules.filter { $0.enabled && $0.input.kind == "key" }.map(CompiledRule.init), by: { $0.rule.input.code })
        uniqueIDs = Set(groups.compactMap { id, group in group.count == 1 ? id : nil })
        self.rules = groups.compactMapValues { group in
            guard group.count == 1, let rule = group.first, Self.supports(rule) else { return nil }
            return CompiledRule(rule)
        }
        finderDeletionRules = groups.compactMapValues { group in
            guard group.count == 1, let rule = group.first, FinderDeletionPolicy.supports(rule) else { return nil }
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
        case "shell": return !action.value.isEmpty && action.value != FinderDeletionPolicy.importedCommand
        case "open": return !action.value.isEmpty
        case "displaySleep", "missionControl": return true
        default: return false
        }
    }

    private func valid(_ request: HIDUserActionRequest, current: HIDApplicationContext?, now: TimeInterval) -> Bool {
        guard let current, !InputSafety.excludedApplication(current.bundle),
              request.bundle == current.bundle, request.path == current.path,
              request.processID == current.processID,
              request.issuedAt.isFinite, now.isFinite, now >= request.issuedAt,
              now - request.issuedAt <= HIDActionSocket.timeout,
              request.deviceID != 0, request.input.kind == "key",
              HIDKeyboardUsage.usage(request.input.code) != nil, !KeyCodes.isModifier(request.input.code),
              request.input.modifiers & ~Modifiers.all == 0,
              let sides = request.input.sides, sides & ~Modifiers.sideMask == 0,
              sides & ~Modifiers.sideBits(for: request.input.modifiers) == 0,
              (request.input.modifiers & Modifiers.caps != 0) == current.capsLock else { return false }
        return true
    }

    /// Independently reproduce original first-match priority for executable
    /// actions using the actual shortcut. Unknown local/system state may
    /// shadow an action, so never assume it away in the privileged boundary.
    /// The helper remains responsible for local variables on keyboard-only
    /// rules, not for supplying an authorization decision for an action.
    private func firstMatch(_ request: HIDUserActionRequest, current: HIDApplicationContext,
                            focusRole: String?) -> UUID? {
        for candidate in ordered[request.input.code] ?? [] where candidate.rule.matches(request.input) {
            let conditions = candidate.rule.conditions
            guard candidate.validPatterns, uniqueIDs.contains(candidate.rule.id) else { return nil }
            if current.path.isEmpty && conditions.contains(where: { !$0.paths.isEmpty }) { return nil }
            if !candidate.applicationMatches(bundle: current.bundle, path: current.path) { continue }
            if conditions.contains(where: { !Self.isAppCondition($0) && !Self.isFocusCondition($0) }) { return nil }
            if conditions.contains(where: Self.isFocusCondition), focusRole == nil { return nil }
            if candidate.remainingConditionsMatch(variable: { $0 == Self.focusVariable ? (focusRole ?? "0") : "0" }) {
                return candidate.rule.id
            }
        }
        return nil
    }

    public func authorize(_ request: HIDUserActionRequest, current: HIDApplicationContext?,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Action? {
        guard request.purpose == .action, valid(request, current: current, now: now),
              let current, let candidate = rules[request.ruleID],
              firstMatch(request, current: current, focusRole: nil) == request.ruleID else { return nil }
        return candidate.rule.actions.first
    }

    /// A bounded read of the current role only. It never grants action
    /// execution; the full first-match check is independent and later.
    public func authorizeFocus(_ request: HIDUserActionRequest, current: HIDApplicationContext?,
                               now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard request.purpose == .focus, valid(request, current: current, now: now),
              let current, let candidate = focusRules[request.ruleID],
              !current.path.isEmpty || !candidate.rule.conditions.contains(where: { !$0.paths.isEmpty }) else { return false }
        return candidate.matches(request.input, bundle: current.bundle, path: current.path, variable: { _ in "0" })
    }

    public func isFinderDeletionCandidate(_ ruleID: UUID) -> Bool {
        finderDeletionRules[ruleID] != nil
    }

    public func authorizeFinderDeletion(_ request: HIDUserActionRequest, current: HIDApplicationContext?,
                                        focusRole: String?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard request.purpose == .finderDeletion, valid(request, current: current, now: now),
              let current, current.bundle == "com.apple.finder",
              let focusRole, Self.nonTextFocusRole(focusRole),
              finderDeletionRules[request.ruleID] != nil else { return false }
        return firstMatch(request, current: current, focusRole: focusRole) == request.ruleID
    }

    public static func validFocusRole(_ role: String) -> Bool {
        role.hasPrefix("AX") && (3...255).contains(role.utf8.count) &&
            role != "AXUnknown" && role != "AXSecureTextField" &&
            role.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) ||
                (48...57).contains($0) || $0 == 95 }
    }

    public static func nonTextFocusRole(_ role: String) -> Bool {
        validFocusRole(role) && !role.hasPrefix("AXText") &&
            role != "AXComboBox" && role != "AXSearchField"
    }
}

/// An exclusive broker session accepts one startup frame and strictly
/// consecutive frames thereafter. No replay window that resets on timeouts.
public struct HIDActionFrame: Codable, Equatable {
    public enum Kind: String, Codable { case startup, request, cancel }
    public let kind: Kind
    public let sequence: UInt64
    public let issuedAt: TimeInterval
    public let request: HIDUserActionRequest?
    public init(kind: Kind, sequence: UInt64, issuedAt: TimeInterval, request: HIDUserActionRequest? = nil) {
        self.kind = kind; self.sequence = sequence; self.issuedAt = issuedAt; self.request = request
    }
}

public struct HIDActionSession {
    public private(set) var started = false
    private var sequence: UInt64 = 0
    private var lastIssuedAt: TimeInterval = -.infinity
    private var eventRequest: HIDUserActionRequest?
    private var eventCompleted = false
    public init() {}
    public mutating func accept(_ frame: HIDActionFrame, now: TimeInterval) -> Bool {
        guard now.isFinite, frame.issuedAt.isFinite, now >= frame.issuedAt,
              now - frame.issuedAt <= HIDActionSocket.timeout,
              sequence < 24_000, frame.sequence == sequence + 1,
              frame.issuedAt >= lastIssuedAt else { return false }
        switch frame.kind {
        case .startup:
            guard !started, frame.request == nil else { return false }
            started = true
            eventRequest = nil
            eventCompleted = true
        case .cancel:
            guard started, frame.request == nil, frame.issuedAt > lastIssuedAt else { return false }
            eventRequest = nil
            eventCompleted = true
        case .request:
            guard started, let request = frame.request, request.issuedAt == frame.issuedAt else { return false }
            if frame.issuedAt == lastIssuedAt {
                // Only the continuation of a single physical event may
                // share its issuance timestamp. A fresh wire sequence
                // cannot turn an already completed request into a new act.
                guard !eventCompleted, let previous = eventRequest,
                      previous.purpose == .focus,
                      request.purpose != .focus,
                      previous.bundle == request.bundle, previous.path == request.path,
                      previous.processID == request.processID,
                      previous.input == request.input, previous.deviceID == request.deviceID else { return false }
            }
            eventRequest = request
            eventCompleted = request.purpose != .focus
        }
        sequence = frame.sequence
        lastIssuedAt = frame.issuedAt
        return true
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

    private static func sendValue<T: Encodable>(_ value: T, fd: Int32, deadline: TimeInterval) -> Bool {
        guard let data = try? JSONEncoder().encode(value), !data.isEmpty, data.count <= maxMessage else { return false }
        let size = UInt32(data.count)
        let header = [UInt8(size >> 24), UInt8(truncatingIfNeeded: size >> 16),
                      UInt8(truncatingIfNeeded: size >> 8), UInt8(truncatingIfNeeded: size)]
        return write(fd, bytes: header + data, deadline: deadline)
    }

    private static func receiveValue<T: Decodable>(_ type: T.Type, fd: Int32, deadline: TimeInterval) -> T? {
        guard let header = read(fd, count: 4, deadline: deadline) else { return nil }
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard let data = read(fd, count: count, deadline: deadline) else { return nil }
        return try? JSONDecoder().decode(type, from: Data(data))
    }

    public static func send(_ request: HIDUserActionRequest, fd: Int32, deadline: TimeInterval) -> Bool {
        sendValue(request, fd: fd, deadline: deadline)
    }

    public static func receive(fd: Int32, deadline: TimeInterval) -> HIDUserActionRequest? {
        receiveValue(HIDUserActionRequest.self, fd: fd, deadline: deadline)
    }

    public static func sendFrame(_ frame: HIDActionFrame, fd: Int32, deadline: TimeInterval) -> Bool {
        sendValue(frame, fd: fd, deadline: deadline)
    }

    public static func receiveFrame(fd: Int32, deadline: TimeInterval) -> HIDActionFrame? {
        receiveValue(HIDActionFrame.self, fd: fd, deadline: deadline)
    }

    public static func sendFocusRole(_ role: String, fd: Int32, deadline: TimeInterval) -> Bool {
        guard HIDUserActionPolicy.validFocusRole(role) else { return false }
        let bytes = Array(role.utf8)
        return write(fd, bytes: [UInt8(bytes.count)] + bytes, deadline: deadline)
    }

    public enum FocusReply: Equatable { case role(String), denied, disconnected }

    public static func receiveFocusReply(fd: Int32, deadline: TimeInterval) -> FocusReply {
        guard let header = read(fd, count: 1, deadline: deadline) else { return .disconnected }
        if header == [0] { return .denied }
        guard let data = read(fd, count: Int(header[0]), deadline: deadline),
              let role = String(bytes: data, encoding: .utf8), HIDUserActionPolicy.validFocusRole(role) else { return .disconnected }
        return .role(role)
    }

    public static func receiveFocusRole(fd: Int32, deadline: TimeInterval) -> String? {
        if case .role(let role) = receiveFocusReply(fd: fd, deadline: deadline) { return role }
        return nil
    }
}
