import AppKit
import ApplicationServices
import Darwin
import Foundation
import MaccerCore

/// Lives only for an explicitly approved HID session in the logged-in GUI
/// process. The privileged device helper cannot supply executable commands.
final class HIDUserActionBroker {
    private let permit: HIDSessionPermit
    private let policy: HIDUserActionPolicy
    private let source: DispatchSourceRead
    private var active = true // main queue only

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
        // authenticate the sending process: require kernel root credentials.
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else { return }
        guard HIDActionSocket.configure(fd), HIDActionSocket.peer(fd, uid: 0) != nil,
              let request = HIDActionSocket.receive(fd: fd, deadline: ProcessInfo.processInfo.systemUptime + HIDActionSocket.timeout)
        else { close(fd); return }
        DispatchQueue.main.async { [weak self] in
            defer { close(fd) }
            guard let self else { return }
            self.handle(request, fd: fd)
        }
    }

    private func handle(_ request: HIDUserActionRequest, fd: Int32) {
        let deadline = request.issuedAt + HIDActionSocket.timeout
        guard active, permit.isClaimed, ProcessInfo.processInfo.systemUptime < deadline,
              let foreground = NSWorkspace.shared.frontmostApplication,
              let bundle = foreground.bundleIdentifier
        else { return }
        let context = HIDApplicationContext(bundle: bundle, path: foreground.bundleURL?.path ?? "")
        if request.purpose == .focus {
            guard policy.authorizeFocus(request, current: context),
                  let role = FocusedElementRole.read(app: foreground),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground.processIdentifier,
                  active, permit.isClaimed else { return }
            _ = HIDActionSocket.sendFocusRole(role, fd: fd, deadline: deadline)
            return
        }
        guard let action = policy.authorize(request, current: context),
              active, permit.isClaimed,
              HIDActionSocket.write(fd, bytes: [1], deadline: deadline) else { return }
        // Only an acknowledged, current, fully scoped request reaches the
        // same unprivileged action executor used by the native backend.
        UserSessionActionExecutor.execute(action, valid: { [permit] in
            permit.isClaimed && ProcessInfo.processInfo.systemUptime < deadline
        })
    }

    func revoke() {
        guard active else { return }
        active = false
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
