import AppKit
import ApplicationServices
import CoreGraphics
import Carbon
import Darwin
import Foundation
import MaccerCore
import MaccerUserActions

/// An event-local AX query, for native matching. No cached or inferred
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
              let name = role as? String, RuleContext.validFocusRole(name) else { return nil }
        // Check the subrole even for AXTextField. A secure field must not
        // return an ordinary editable role to a variable-based rule.
        var editable = !RuleContext.nonTextFocusRole(name)
        do {
            guard prepare(element) else { return nil }
            var subrole: CFTypeRef?
            let subroleResult = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
            if subroleResult == .success {
                guard let subrole = subrole as? String else { return nil }
                guard subrole != "AXSecureTextField" else { return nil }
                editable = editable || subrole.hasPrefix("AXText") || subrole == "AXSearchField"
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
              (action.kind == "shell" && action.value != FinderDeletionPolicy.importedCommand),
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
