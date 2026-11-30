import AppKit
import CoreGraphics
import MaccerCore

/// Main-run-loop-only adapter. No keyboard monitoring, synthetic events or polling.
final class EventTap {
    var enabled = true
    var scope = ApplicationScope(systemWide: false, identifiers: [])

    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var remapper = ClickRemapper()

    var isRunning: Bool {
        guard let port else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }

    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        stop()

        let events: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDragged]
        let mask = events.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<EventTap>.fromOpaque(context).takeUnretainedValue()
            tap.handle(type, event)
            return Unmanaged.passUnretained(event)
        }

        guard let newPort = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask,
            callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }

        guard let newSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newPort, 0) else {
            CFMachPortInvalidate(newPort)
            return false
        }

        port = newPort
        source = newSource
        CFRunLoopAddSource(CFRunLoopGetMain(), newSource, .commonModes)
        CGEvent.tapEnable(tap: newPort, enable: true)
        return isRunning
    }

    func stop() {
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        source = nil
        port = nil
        remapper.reset()
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            remapper.reset()
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }

        let phase: ClickRemapper.Phase
        switch type {
        case .leftMouseDown: phase = .down
        case .leftMouseDragged: phase = .drag
        case .leftMouseUp: phase = .up
        default: return
        }

        let flags = event.flags
        // Only query the frontmost app when a potentially matching click starts.
        let inScope: Bool
        if type == .leftMouseDown && enabled && flags.contains(.maskControl) {
            inScope = scope.systemWide || scope.contains(
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            )
        } else {
            inScope = false
        }

        if remapper.shouldRemap(
            phase,
            control: flags.contains(.maskControl),
            command: flags.contains(.maskCommand),
            option: flags.contains(.maskAlternate),
            enabled: enabled,
            inScope: inScope
        ) {
            // Remove the generic and device-specific Control bits.
            // Preserve Shift, Caps Lock, and other unrelated flags.
            let deviceControlBits: UInt64 = 0x0001 | 0x2000
            event.flags = CGEventFlags(rawValue:
                (flags.rawValue & ~(CGEventFlags.maskControl.rawValue | deviceControlBits))
                | CGEventFlags.maskCommand.rawValue
            )
        }
    }
}
