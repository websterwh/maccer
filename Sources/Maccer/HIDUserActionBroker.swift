import AppKit
import ApplicationServices
import CoreGraphics
import Carbon
import Darwin
import Foundation
import MaccerCore
import MaccerUserActions

/// Lives only for an explicitly approved HID session in the logged-in GUI
/// process. The privileged device helper cannot supply executable commands.
final class HIDUserActionBroker {
    private let permit: HIDSessionPermit
    private let policy: HIDUserActionPolicy
    private let source: DispatchSourceRead
    private let stateLock = NSLock()
    private var active = true
    private let deletionOwner = UUID()
    private let deletionQueue = DispatchQueue(label: "com.websterwh.maccer.finder-deletion", qos: .userInitiated)
    // Owned by the serial listener queue. Each new connection must supply
    // exactly the next sequence from the same kernel-authenticated helper.
    private var wireSession = HIDActionSession()
    private struct FocusProof {
        let request: HIDUserActionRequest
        let prepared: GuardedFinderAction.Prepared
    }
    // Listener-queue only. Cleared at the next authenticated frame, even if
    // that frame is not a deletion. Never accepted for another input event.
    private var pendingFinderProof: FocusProof?
    private let permissionProbe = BoundedFreshQuery<Bool>(
        label: "com.websterwh.maccer.broker-permissions", maximumWait: 0.025)
    private let launchPermissionProbe = BoundedFreshQuery<Bool>(
        label: "com.websterwh.maccer.launch-permissions", maximumWait: 0.025)

    private func permissionsValid(deadline: TimeInterval, launch: Bool = false) -> Bool {
        (launch ? launchPermissionProbe : permissionProbe).read(deadline: deadline) { limit in
            guard !IsSecureEventInputEnabled(), ProcessInfo.processInfo.systemUptime < limit,
                  AXIsProcessTrusted(), ProcessInfo.processInfo.systemUptime < limit,
                  CGPreflightListenEventAccess(), ProcessInfo.processInfo.systemUptime < limit,
                  CGPreflightPostEventAccess(), ProcessInfo.processInfo.systemUptime < limit else { return false }
            return !IsSecureEventInputEnabled()
        } == true
    }

    private var isActive: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return active
    }

    private func beginDeletion() -> UUID? {
        stateLock.lock(); defer { stateLock.unlock() }
        guard active else { return nil }
        return GuardedFinderAction.admission.begin(owner: deletionOwner)
    }

    private func cancelDeletion() {
        GuardedFinderAction.admission.cancel(owner: deletionOwner)
    }

    private func canContinueDeletion(_ id: UUID) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return active && GuardedFinderAction.admission.isCurrent(id)
    }

    private func endDeletion(_ id: UUID) {
        GuardedFinderAction.admission.finish(id)
    }

    init(permit: HIDSessionPermit) throws {
        guard getuid() != 0, geteuid() == getuid(),
              let directory = HIDActionSocket.directory(uid: getuid(), token: permit.token)
        else { throw CocoaError(.fileWriteNoPermission) }
        let snapshot = try RuleImporter.decode(permit.rulesData)
        guard snapshot.warnings.isEmpty else { throw RuleError.invalid("Invalid authorized action snapshot") }
        self.permit = permit
        policy = HIDUserActionPolicy(rules: snapshot.rules)
        guard mkdir(directory, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let path = directory + "/actions.sock"
        let fd = HIDActionSocket.listener(path: path)
        guard fd >= 0 else {
            rmdir(directory)
            throw CocoaError(.fileWriteNoPermission)
        }
        let queue = DispatchQueue(label: "com.websterwh.maccer.hid-actions", qos: .userInitiated)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler {
            close(fd)
            unlink(path)
            rmdir(directory)
        }
        source.setEventHandler { [weak self] in self?.accept(fd) }
        source.resume()
    }

    private func accept(_ listener: Int32) {
        // Each connection handles exactly one bounded request. The socket
        // directory is private, but filesystem permissions alone do not
        // authenticate the sending process: require the exact claimed helper
        // PID and kernel root credentials, not just any root socket peer.
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard isActive, HIDActionSocket.configure(fd),
              permit.authenticatedPeerToken(fd: fd) != nil else { return }
        guard let frame = HIDActionSocket.receiveFrame(fd: fd, deadline: ProcessInfo.processInfo.systemUptime + HIDActionSocket.timeout),
              wireSession.accept(frame, now: ProcessInfo.processInfo.systemUptime),
              permit.authenticatedHelperAlive else {
            // A malformed/replayed frame from the authenticated helper is
            // terminal, not an opportunity to continue the input session.
            revoke()
            return
        }
        let deadline = frame.issuedAt + HIDActionSocket.timeout
        let previousProof = pendingFinderProof
        pendingFinderProof = nil
        switch frame.kind {
        case .startup:
            guard permissionsValid(deadline: deadline), permit.authenticatedHelperAlive,
                  HIDActionSocket.write(fd, bytes: [1], deadline: deadline) else { revoke(); return }
        case .cancel:
            cancelDeletion()
            _ = HIDActionSocket.write(fd, bytes: [1], deadline: deadline)
        case .request:
            guard let request = frame.request else { return }
            handle(request, fd: fd, previousProof: previousProof)
        }
    }

    private func handle(_ request: HIDUserActionRequest, fd: Int32, previousProof: FocusProof?) {
        let deadline = request.issuedAt + HIDActionSocket.timeout
        func deny() { _ = HIDActionSocket.write(fd, bytes: [0], deadline: deadline) }
        guard permissionsValid(deadline: deadline) else { revoke(); return }
        guard isActive, permit.authenticatedHelperAlive, !IsSecureEventInputEnabled(),
              permit.registryIDs.contains(request.deviceID),
              let foreground = NSWorkspace.shared.frontmostApplication,
              let bundle = foreground.bundleIdentifier, request.processID == foreground.processIdentifier
        else { deny(); return }
        let context = HIDApplicationContext(bundle: bundle, path: foreground.bundleURL?.path ?? "",
                                            capsLock: CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift),
                                            processID: foreground.processIdentifier)
        if request.purpose == .focus {
            guard policy.authorizeFocus(request, current: context) else { deny(); return }
            if policy.isFinderDeletionCandidate(request.ruleID) {
                // Obtain the exact selection during the focus request, so
                // the subsequent two-phase action need not repeat AX and
                // Finder IPC within the same 80ms physical input deadline.
                guard let prepared = GuardedFinderAction.prepare(processID: foreground.processIdentifier, deadline: deadline - 0.008),
                      isActive, permit.authenticatedHelperAlive, !IsSecureEventInputEnabled(),
                      HIDActionSocket.sendFocusRole(prepared.snapshot.role, fd: fd, deadline: deadline) else { deny(); return }
                pendingFinderProof = FocusProof(request: request, prepared: prepared)
                return
            }
            guard let role = FocusedElementRole.read(processID: foreground.processIdentifier, deadline: deadline - 0.008),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground.processIdentifier,
                  isActive, permit.authenticatedHelperAlive, !IsSecureEventInputEnabled() else { deny(); return }
            _ = HIDActionSocket.sendFocusRole(role, fd: fd, deadline: deadline)
            return
        }
        if request.purpose == .finderDeletion {
            let prepared = previousProof.flatMap { $0.request.isFinderFocusProof(for: request) ? $0.prepared : nil }
            handleFinderDeletion(request, context: context, fd: fd, deadline: deadline, preparedProof: prepared)
            return
        }
        guard let action = policy.authorize(request, current: context),
              isActive, permit.authenticatedHelperAlive, !IsSecureEventInputEnabled() else { deny(); return }
        // Reserve bounded launch capacity before acknowledging receipt.
        // An ACK is admission, never a claim that an action was executed.
        guard let pending = UserSessionActionExecutor.prepare(action, valid: { [weak self] in
            guard let self else { return false }
            return ProcessInfo.processInfo.systemUptime < deadline &&
                self.isActive && self.permit.authenticatedHelperAlive &&
                self.permissionsValid(deadline: deadline, launch: true) &&
                NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground.processIdentifier &&
                self.isActive && self.permit.authenticatedHelperAlive &&
                ProcessInfo.processInfo.systemUptime < deadline
        }), HIDActionSocket.write(fd, bytes: [1], deadline: deadline) else { deny(); return }
        pending.start()
    }

    private func handleFinderDeletion(_ request: HIDUserActionRequest, context: HIDApplicationContext,
                                      fd: Int32, deadline: TimeInterval, preparedProof: GuardedFinderAction.Prepared?) {
        func deny() { _ = HIDActionSocket.write(fd, bytes: [0], deadline: deadline) }
        guard context.bundle == "com.apple.finder", let finderPID = context.processID,
              let deletion = beginDeletion() else { deny(); return }
        var queued = false
        defer { if !queued { endDeletion(deletion) } }
        guard let prepared = preparedProof ?? GuardedFinderAction.prepare(processID: finderPID, deadline: deadline),
              prepared.snapshot.processID == finderPID,
              policy.authorizeFinderDeletion(request, current: context, focusRole: prepared.snapshot.role),
              isActive, permit.authenticatedHelperAlive, !IsSecureEventInputEnabled(),
              HIDActionSocket.write(fd, bytes: [2], deadline: deadline),
              HIDActionSocket.read(fd, count: 1, deadline: deadline) == [3],
              isActive, permit.authenticatedHelperAlive, !IsSecureEventInputEnabled(),
              HIDActionSocket.write(fd, bytes: [1], deadline: deadline) else { deny(); return }
        // The exact rule and selected inodes are now bound to a committed
        // request. Never invoke its original shell string. Do filesystem
        // work outside the input callback. A second full dual-source read
        // happens immediately on the deletion queue, not while input waits,
        // with an additional fresh selection check
        // before staging and cancellation on session or foreground loss.
        queued = true
        deletionQueue.async { [weak self] in
            defer { GuardedFinderAction.admission.finish(deletion) }
            guard let self else { return }
            GuardedFinderAction.execute(prepared, startDeadline: deadline + 0.160,
                                        sessionAuthorized: { self.permit.authenticatedHelperAlive }) {
                self.canContinueDeletion(deletion)
            }
        }
    }

    func revoke() {
        stateLock.lock()
        guard active else { stateLock.unlock(); return }
        active = false
        GuardedFinderAction.admission.cancel(owner: deletionOwner)
        stateLock.unlock()
        permit.revoke()
        source.cancel()
    }

    deinit { source.cancel() }
}

/// An event-local AX query, shared by both backends. No cached or inferred
/// non-text role, and no reading of the focused field's contents.
enum FocusedElementRole {
    private static let reader = BoundedFreshQuery<String>(label: "com.websterwh.maccer.focus-role", maximumWait: 0.045)

    static func read(processID: pid_t, deadline: TimeInterval) -> String? {
        reader.read(deadline: deadline) { limit in readUncached(processID: processID, deadline: limit) }
    }

    private static func readUncached(processID: pid_t, deadline: TimeInterval) -> String? {
        func prepare(_ element: AXUIElement) -> Bool {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            return remaining > 0 && AXUIElementSetMessagingTimeout(element, Float(min(0.015, remaining))) == .success
        }
        let ax = AXUIElementCreateApplication(processID)
        guard !IsSecureEventInputEnabled(), prepare(ax) else { return nil }
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeBitCast(focused, to: AXUIElement.self)
        var focusedPID: pid_t = -1
        guard AXUIElementGetPid(element, &focusedPID) == .success,
              focusedPID == processID, prepare(element) else { return nil }
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              let name = role as? String, HIDUserActionPolicy.validFocusRole(name) else { return nil }
        // Protected fields can expose AXSecureTextField as the role rather
        // than AXTextField with a secure subrole. The existing rule matcher
        // treats AXText* as editable, so normalize both representations.
        var editable = name == "AXComboBox" || name == "AXSearchField" || name == "AXSecureTextField" || name.hasPrefix("AXText")
        if !editable {
            guard prepare(element) else { return nil }
            var subrole: CFTypeRef?
            let subroleResult = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
            if subroleResult == .success {
                guard let subrole = subrole as? String else { return nil }
                editable = subrole == "AXSecureTextField" || subrole.hasPrefix("AXText")
            } else if subroleResult != .attributeUnsupported && subroleResult != .noValue {
                return nil
            }
        }
        if !editable {
            guard prepare(element) else { return nil }
            var settable: DarwinBoolean = false
            let result = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable)
            guard result == .success || result == .attributeUnsupported || result == .noValue else { return nil }
            editable = result == .success && settable.boolValue
        }
        var latest: CFTypeRef?
        guard !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == processID, prepare(ax),
              AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &latest) == .success,
              let latest, CFGetTypeID(latest) == AXUIElementGetTypeID(), CFEqual(focused, latest),
              !IsSecureEventInputEnabled(), NSWorkspace.shared.frontmostApplication?.processIdentifier == processID,
              ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        return editable ? "AXTextEditable" : name
    }
}

enum UserSessionActionExecutor {
    private static let queue = ActionLaunchQueue(label: "com.websterwh.maccer.user-actions")

    struct Pending {
        let reservation: ActionLaunchQueue.Reservation
        let work: () -> Void
        @discardableResult func start() -> Bool { reservation.start(work) }
    }

    static func prepare(_ action: Action, valid: @escaping () -> Bool) -> Pending? {
        guard getuid() != 0, geteuid() == getuid(),
              action.kind == "open" || action.kind == "displaySleep" ||
              action.kind == "missionControl" ||
              (action.kind == "shell" && action.value != HIDFinderDeletionPolicy.importedCommand),
              let reservation = queue.reserve() else { return nil }
        return Pending(reservation: reservation, work: {
            guard valid() else { return }
            if action.kind == "open" {
                // Launch Services is asynchronous. Resolve the exact same
                // bundle URL as before, off the input run loop, and recheck
                // authorization after that potentially blocking resolution.
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: action.value),
                      valid() else { return }
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            } else if action.kind == "displaySleep" || action.kind == "missionControl" {
                let sleep = action.kind == "displaySleep"
                runProcess(executable: sleep ? "/usr/bin/pmset" : "/usr/bin/open",
                           arguments: sleep ? ["displaysleepnow"] : ["-a", "/System/Applications/Mission Control.app"], valid: valid)
            } else if action.kind == "shell" {
                runProcess(executable: "/bin/sh", arguments: ["-c", action.value], valid: valid)
            }
        })
    }

    @discardableResult
    static func execute(_ action: Action, valid: @escaping () -> Bool) -> Bool {
        prepare(action, valid: valid)?.start() == true
    }

    private static func runProcess(executable: String, arguments: [String], valid: @escaping () -> Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        let defaults = ["/opt/local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let inherited = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        var seen = Set<String>()
        environment["PATH"] = (inherited + defaults).filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        environment["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        process.environment = environment
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard valid() else { return }
        try? process.run()
    }
}
