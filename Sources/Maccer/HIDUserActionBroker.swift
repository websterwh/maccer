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
    private var deletionInFlight: UUID?
    private var cancelledDeletion: UUID?
    private let deletionQueue = DispatchQueue(label: "com.websterwh.maccer.finder-deletion", qos: .userInitiated)
    // Owned by the serial listener queue. Each new connection must supply
    // exactly the next sequence from the same kernel-authenticated helper.
    private var wireSession = HIDActionSession()

    private var isActive: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return active
    }

    private func beginDeletion() -> UUID? {
        stateLock.lock(); defer { stateLock.unlock() }
        guard active, deletionInFlight == nil else { return nil }
        let id = UUID()
        deletionInFlight = id
        cancelledDeletion = nil
        return id
    }

    private func cancelDeletion() {
        stateLock.lock(); defer { stateLock.unlock() }
        cancelledDeletion = deletionInFlight
    }

    private func canContinueDeletion(_ id: UUID) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return active && deletionInFlight == id && cancelledDeletion != id
    }

    private func endDeletion(_ id: UUID) {
        stateLock.lock(); defer { stateLock.unlock() }
        if deletionInFlight == id { deletionInFlight = nil; cancelledDeletion = nil }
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
              permit.authenticatedPeerToken(fd: fd) != nil,
              let frame = HIDActionSocket.receiveFrame(fd: fd, deadline: ProcessInfo.processInfo.systemUptime + HIDActionSocket.timeout),
              wireSession.accept(frame, now: ProcessInfo.processInfo.systemUptime),
              permit.authenticatedHelperAlive else { return }
        let deadline = frame.issuedAt + HIDActionSocket.timeout
        switch frame.kind {
        case .startup:
            guard !IsSecureEventInputEnabled(), AXIsProcessTrusted() else { return }
            _ = HIDActionSocket.write(fd, bytes: [1], deadline: deadline)
        case .cancel:
            cancelDeletion()
            _ = HIDActionSocket.write(fd, bytes: [1], deadline: deadline)
        case .request:
            guard let request = frame.request else { return }
            handle(request, fd: fd)
        }
    }

    private func handle(_ request: HIDUserActionRequest, fd: Int32) {
        let deadline = request.issuedAt + HIDActionSocket.timeout
        func deny() { _ = HIDActionSocket.write(fd, bytes: [0], deadline: deadline) }
        guard isActive, permit.authenticatedHelperAlive, !IsSecureEventInputEnabled(),
              AXIsProcessTrusted(), permit.registryIDs.contains(request.deviceID),
              let foreground = NSWorkspace.shared.frontmostApplication,
              let bundle = foreground.bundleIdentifier, request.processID == foreground.processIdentifier
        else { deny(); return }
        let context = HIDApplicationContext(bundle: bundle, path: foreground.bundleURL?.path ?? "",
                                            capsLock: CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift),
                                            processID: foreground.processIdentifier)
        if request.purpose == .focus {
            guard policy.authorizeFocus(request, current: context),
                  let role = FocusedElementRole.read(processID: foreground.processIdentifier, deadline: deadline - 0.008),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground.processIdentifier,
                  isActive, permit.authenticatedHelperAlive, !IsSecureEventInputEnabled() else { deny(); return }
            _ = HIDActionSocket.sendFocusRole(role, fd: fd, deadline: deadline)
            return
        }
        if request.purpose == .finderDeletion {
            handleFinderDeletion(request, context: context, fd: fd, deadline: deadline)
            return
        }
        guard let action = policy.authorize(request, current: context),
              isActive, permit.authenticatedHelperAlive, !IsSecureEventInputEnabled(),
              HIDActionSocket.write(fd, bytes: [1], deadline: deadline) else { deny(); return }
        // Only an acknowledged, current, fully scoped request reaches the
        // same unprivileged action executor used by the native backend.
        UserSessionActionExecutor.execute(action, valid: { [weak self] in
            guard let self else { return false }
            return self.isActive && self.permit.authenticatedHelperAlive && !IsSecureEventInputEnabled() &&
                NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground.processIdentifier &&
                ProcessInfo.processInfo.systemUptime < deadline
        })
    }

    private func handleFinderDeletion(_ request: HIDUserActionRequest, context: HIDApplicationContext,
                                      fd: Int32, deadline: TimeInterval) {
        func deny() { _ = HIDActionSocket.write(fd, bytes: [0], deadline: deadline) }
        guard context.bundle == "com.apple.finder", let finderPID = context.processID,
              let deletion = beginDeletion() else { deny(); return }
        var queued = false
        defer { if !queued { endDeletion(deletion) } }
        guard let first = FinderSelectionAuthority.capture(processID: finderPID, deadline: deadline),
              policy.authorizeFinderDeletion(request, current: context, focusRole: first.role),
              let transaction = try? FinderDeletionTransaction(selection: first.urls),
              transaction.stillMatchesSelection(first.urls),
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
            guard let self else { return }
            defer { self.endDeletion(deletion) }
            let startDeadline = deadline + 0.160
            guard self.canContinueDeletion(deletion), self.permit.authenticatedHelperAlive, !IsSecureEventInputEnabled(),
                  let latest = FinderSelectionAuthority.capture(processID: finderPID, deadline: startDeadline),
                  first.matches(latest), transaction.stillMatchesSelection(latest.urls),
                  ProcessInfo.processInfo.systemUptime < startDeadline else { return }
            let operationDeadline = ProcessInfo.processInfo.systemUptime + 2
            var lastCheck: TimeInterval = -.infinity
            var allowed = false
            let result = transaction.execute(preStageAuthorized: {
                let freshDeadline = min(operationDeadline, ProcessInfo.processInfo.systemUptime + HIDActionSocket.timeout)
                guard self.canContinueDeletion(deletion), self.permit.authenticatedHelperAlive,
                      !IsSecureEventInputEnabled(),
                      let fresh = FinderSelectionAuthority.capture(processID: finderPID, deadline: freshDeadline),
                      latest.matches(fresh), transaction.stillMatchesSelection(fresh.urls) else { return false }
                return self.canContinueDeletion(deletion) && self.permit.authenticatedHelperAlive
            }) {
                let now = ProcessInfo.processInfo.systemUptime
                guard self.canContinueDeletion(deletion), now < operationDeadline else { return false }
                // The manifest may contain many entries; avoid thousands
                // of process/console IPC queries. Revocation is checked on
                // every entry, foreground and process identity every 20ms.
                if now - lastCheck >= 0.020 {
                    lastCheck = now
                    allowed = self.permit.authenticatedHelperAlive && !IsSecureEventInputEnabled() && AXIsProcessTrusted() &&
                        NSWorkspace.shared.frontmostApplication?.processIdentifier == finderPID
                }
                return allowed
            }
            if !result.recoveryDirectories.isEmpty {
                // Only show this exceptional recovery notice if surviving
                // data could not be restored without overwriting new files.
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "Finder deletion stopped"
                    alert.informativeText = "Some surviving items could not be restored to their original names. Recover them from:\n" +
                        result.recoveryDirectories.map(\.path).joined(separator: "\n")
                    alert.runModal()
                }
            }
        }
    }

    func revoke() {
        stateLock.lock()
        guard active else { stateLock.unlock(); return }
        active = false
        cancelledDeletion = deletionInFlight
        stateLock.unlock()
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
    static func execute(_ action: Action, valid: @escaping () -> Bool = { true }) {
        guard getuid() != 0, geteuid() == getuid() else { return }
        if action.kind == "open" {
            let id = action.value
            DispatchQueue.main.async {
                guard valid() else { return }
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            }
        } else if action.kind == "displaySleep" || action.kind == "missionControl" {
            let sleep = action.kind == "displaySleep"
            runProcess(executable: sleep ? "/usr/bin/pmset" : "/usr/bin/open",
                       arguments: sleep ? ["displaysleepnow"] : ["-a", "/System/Applications/Mission Control.app"], valid: valid)
        } else if action.kind == "shell" {
            runProcess(executable: "/bin/sh", arguments: ["-c", action.value], valid: valid)
        }
    }

    private static func runProcess(executable: String, arguments: [String], valid: @escaping () -> Bool) {
        DispatchQueue.global(qos: .utility).async {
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
}
