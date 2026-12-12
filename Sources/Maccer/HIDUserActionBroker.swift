import AppKit
import ApplicationServices
import CoreGraphics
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
    private var deletionInFlight = false
    private let deletionQueue = DispatchQueue(label: "com.websterwh.maccer.finder-deletion", qos: .userInitiated)
    private struct RequestKey: Hashable {
        let rule: UUID
        let purpose: HIDUserActionRequest.Purpose
        let issuedAt: TimeInterval
    }
    // Owned by the serial listener queue. Reject repeated requests within
    // the validity window; no key history or persistent event recording.
    private var recent: Set<RequestKey> = []
    private var claimedPeerToken: Data?

    private var isActive: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return active
    }

    private func beginDeletion() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        guard active, !deletionInFlight else { return false }
        deletionInFlight = true
        return true
    }

    private func endDeletion() {
        stateLock.lock(); defer { stateLock.unlock() }
        deletionInFlight = false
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
        guard isActive, HIDActionSocket.configure(fd), let pid = permit.claimedHelperPID,
              let token = HIDActionSocket.peerToken(fd, uid: 0, pid: pid),
              claimedPeerToken == nil || claimedPeerToken == token,
              let request = HIDActionSocket.receive(fd: fd, deadline: ProcessInfo.processInfo.systemUptime + HIDActionSocket.timeout)
        else { return }
        // AX reads and bounded socket IO run on this dedicated queue, not the
        // native event tap's main run loop. The GUI action executor still
        // dispatches actual application opening to the main queue.
        claimedPeerToken = token
        handle(request, fd: fd, peerPID: pid)
    }

    private func handle(_ request: HIDUserActionRequest, fd: Int32, peerPID: pid_t) {
        let deadline = request.issuedAt + HIDActionSocket.timeout
        let now = ProcessInfo.processInfo.systemUptime
        guard request.issuedAt.isFinite, request.issuedAt <= now, now < deadline,
              isActive, permit.claimedHelperPID == peerPID,
              let foreground = NSWorkspace.shared.frontmostApplication,
              let bundle = foreground.bundleIdentifier, request.processID == foreground.processIdentifier
        else { return }
        recent = recent.filter { now - $0.issuedAt <= HIDActionSocket.timeout }
        let key = RequestKey(rule: request.ruleID, purpose: request.purpose, issuedAt: request.issuedAt)
        guard recent.count < 128, recent.insert(key).inserted else { return }
        let context = HIDApplicationContext(bundle: bundle, path: foreground.bundleURL?.path ?? "",
                                            capsLock: CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift),
                                            processID: foreground.processIdentifier)
        func deny() { _ = HIDActionSocket.write(fd, bytes: [0], deadline: deadline) }
        if request.purpose == .focus {
            guard policy.authorizeFocus(request, current: context),
                  let role = FocusedElementRole.read(app: foreground),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground.processIdentifier,
                  isActive, permit.claimedHelperPID == peerPID else { deny(); return }
            _ = HIDActionSocket.sendFocusRole(role, fd: fd, deadline: deadline)
            return
        }
        if request.purpose == .finderDeletion {
            handleFinderDeletion(request, context: context, fd: fd, peerPID: peerPID, deadline: deadline)
            return
        }
        guard let action = policy.authorize(request, current: context),
              isActive, permit.claimedHelperPID == peerPID,
              HIDActionSocket.write(fd, bytes: [1], deadline: deadline) else { deny(); return }
        // Only an acknowledged, current, fully scoped request reaches the
        // same unprivileged action executor used by the native backend.
        UserSessionActionExecutor.execute(action, valid: { [weak self] in
            guard let self else { return false }
            return self.isActive && self.permit.claimedHelperPID == peerPID &&
                NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground.processIdentifier &&
                ProcessInfo.processInfo.systemUptime < deadline
        })
    }

    private func handleFinderDeletion(_ request: HIDUserActionRequest, context: HIDApplicationContext,
                                      fd: Int32, peerPID: pid_t, deadline: TimeInterval) {
        func deny() { _ = HIDActionSocket.write(fd, bytes: [0], deadline: deadline) }
        guard context.bundle == "com.apple.finder", let finderPID = context.processID,
              beginDeletion() else { deny(); return }
        var queued = false
        defer { if !queued { endDeletion() } }
        guard let first = FinderSelectionAuthority.capture(processID: finderPID, deadline: deadline),
              policy.authorizeFinderDeletion(request, current: context, focusRole: first.role),
              let transaction = try? FinderDeletionTransaction(selection: first.urls),
              transaction.stillMatchesSelection(first.urls),
              isActive, permit.claimedHelperPID == peerPID,
              HIDActionSocket.write(fd, bytes: [2], deadline: deadline),
              HIDActionSocket.read(fd, count: 1, deadline: deadline) == [3],
              let second = FinderSelectionAuthority.capture(processID: finderPID, deadline: deadline),
              first.matches(second), transaction.stillMatchesSelection(second.urls),
              policy.authorizeFinderDeletion(request, current: context, focusRole: second.role),
              isActive, permit.claimedHelperPID == peerPID,
              HIDActionSocket.write(fd, bytes: [1], deadline: deadline) else { deny(); return }
        // The exact rule and selected inodes are now bound to a committed
        // request. Never invoke its original shell string. Do filesystem
        // work outside the input callback, with a fresh selection check
        // before staging and cancellation on session or foreground loss.
        queued = true
        deletionQueue.async { [weak self] in
            guard let self else { return }
            defer { self.endDeletion() }
            let startDeadline = deadline + 0.080
            guard self.isActive, self.permit.claimedHelperPID == peerPID,
                  let latest = FinderSelectionAuthority.capture(processID: finderPID, deadline: startDeadline),
                  second.matches(latest), transaction.stillMatchesSelection(latest.urls),
                  ProcessInfo.processInfo.systemUptime < startDeadline else { return }
            let operationDeadline = ProcessInfo.processInfo.systemUptime + 2
            var lastCheck: TimeInterval = -.infinity
            var allowed = false
            let result = transaction.execute {
                let now = ProcessInfo.processInfo.systemUptime
                guard self.isActive, now < operationDeadline else { return false }
                // The manifest may contain many entries; avoid thousands
                // of process/console IPC queries. Revocation is checked on
                // every entry, foreground and process identity every 20ms.
                if now - lastCheck >= 0.020 {
                    lastCheck = now
                    allowed = self.permit.claimedHelperPID == peerPID &&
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
        stateLock.unlock()
        source.cancel()
    }

    deinit { source.cancel() }
}

/// An event-local AX query, shared by both backends. No cached or inferred
/// non-text role, and no reading of the focused field's contents.
enum FocusedElementRole {
    static func read(app: NSRunningApplication) -> String? {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.015)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeBitCast(focused, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.015)
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              let name = role as? String, HIDUserActionPolicy.validFocusRole(name) else { return nil }
        if name == "AXComboBox" || name == "AXSearchField" { return "AXTextEditable" }
        var settable: DarwinBoolean = false
        let result = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable)
        guard result == .success || result == .attributeUnsupported || result == .noValue else { return nil }
        return result == .success && settable.boolValue ? "AXTextEditable" : name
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
