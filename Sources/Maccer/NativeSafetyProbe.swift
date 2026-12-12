import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation
import MaccerCore

/// No permission prompt, input interception, or cross-event positive cache.
/// In particular HIToolbox can stall on its first/contended Secure Input
/// query. A late or unavailable result must not authorize a remap.
enum NativeSafetyProbe {
    private static let secureReader = BoundedFreshQuery<Bool>(
        label: "com.websterwh.maccer.secure-input", maximumWait: 0.012)
    private static let permissionReader = BoundedFreshQuery<RemappingReadiness>(
        label: "com.websterwh.maccer.permission-status", maximumWait: 0.030)
    private static let activationReader = BoundedFreshQuery<Bool>(
        label: "com.websterwh.maccer.neutral-input", maximumWait: 0.030)
    private static let foregroundReader = BoundedFreshQuery<Bool>(
        label: "com.websterwh.maccer.protected-application", maximumWait: 0.012)

    static func secureInputActiveOrUnknown(deadline: TimeInterval = ProcessInfo.processInfo.systemUptime + 0.012) -> Bool {
        secureReader.read(deadline: deadline) { _ in IsSecureEventInputEnabled() } ?? true
    }

    static func readiness() -> RemappingReadiness {
        permissionReader.read(deadline: ProcessInfo.processInfo.systemUptime + 0.030) { deadline in
            let ax = AXIsProcessTrusted()
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            let listen = CGPreflightListenEventAccess()
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            return RemappingReadiness(accessibility: ax, listening: listen, posting: CGPreflightPostEventAccess())
        } ?? RemappingReadiness(accessibility: false, listening: false, posting: false)
    }

    static func protectedApplicationOrUnknown() -> Bool {
        foregroundReader.read(deadline: ProcessInfo.processInfo.systemUptime + 0.012) { _ in
            InputSafety.excludedApplication(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        } ?? true
    }

    static func canActivate(menuTracking: Bool) -> Bool {
        guard !menuTracking else { return false }
        return activationReader.read(deadline: ProcessInfo.processInfo.systemUptime + 0.030) { deadline in
            guard !IsSecureEventInputEnabled(), ProcessInfo.processInfo.systemUptime < deadline else { return false }
            let flags = CGEventSource.flagsState(.hidSystemState).rawValue
            for index in 0..<32 {
                guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
                if let button = CGMouseButton(rawValue: UInt32(index)),
                   CGEventSource.buttonState(.hidSystemState, button: button) { return false }
            }
            for code in 0...127 where code != 57 {
                guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
                if CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code)) { return false }
            }
            return InputSafety.mayActivate(bundle: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                                           modifiers: flags, buttonDown: false, keyDown: false,
                                           secureInput: IsSecureEventInputEnabled(), menuTracking: false)
        } == true
    }
}
