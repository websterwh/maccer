#if MACCER_OFFLINE_FIXTURE
import Foundation
import CoreGraphics
import MaccerCore

// Deliberately link no production broker, launcher, Finder, or backend lock.
struct EventTapLock {
    func valid() -> Bool { false }
    func release() {}
}
enum NativeSafetyProbe {
    static func secureInputActiveOrUnknown(deadline: Double = 0) -> Bool { false }
    static func readiness() -> RemappingReadiness { .init(accessibility: false, listening: false, posting: false) }
    static func canActivate(menuTracking: Bool) -> Bool { false }
}
enum GuardedFinderAction {
    struct Prepared { let snapshot: (role: String, pid: Int32) }
}
struct NativeFinderAction {
    func prepare(processID: pid_t, deadline: Double) -> GuardedFinderAction.Prepared? { nil }
    func submit(_ prepared: GuardedFinderAction.Prepared, startedAt: Double) { fatalError() }
    func cancel() {}
}
enum FocusedElementRole {
    static func read(processID: pid_t, deadline: Double) -> String? { nil }
}

@main struct NativeRouting {
    static func main() throws {
        let tap = EventTap()
        let document = try RuleImporter.decode(StableRuleSnapshot.read(path: CommandLine.arguments[1], owner: getuid()))
        guard document.warnings.isEmpty else { exit(2) }
        let rules = document.rules.filter(\.enabled)
        tap.rules = rules
        let source = CGEventSource(stateID: .privateState)!
        let ctrl = Modifiers.control | 1, cmd = Modifiers.command | 8
        func require(_ ok: Bool, _ what: String) {
            if !ok { fputs("FAIL: " + what + "\n", stderr); exit(1) }
        }
        @discardableResult func send(_ code: UInt16, _ flags: UInt64, _ type: CGEventType = .keyDown) -> CGEvent? {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: type != .keyUp)!
            e.type = type
            e.flags = CGEventFlags(rawValue: flags)
            return tap.simulate(e)
        }
        func mapped(_ code: UInt16, _ flags: UInt64) -> Bool {
            tap.fixtureOutput.contains { $0.type == .keyDown && $0.getIntegerValueField(.keyboardEventKeycode) == code &&
                $0.flags.rawValue & Modifiers.all == flags }
        }
        for code: UInt16 in [0, 14, 9] {
            send(code, ctrl)
            require(mapped(code, Modifiers.command), "Firefox shortcut")
            send(code, ctrl, .keyUp)
        }
        for bundle in ["com.apple.Terminal", "net.kovidgoyal.kitty"] {
            tap.fixtureBundle = bundle
            for code: UInt16 in [0, 14] {
                require(send(code, ctrl)?.flags.rawValue == ctrl && tap.fixtureOutput.isEmpty, "terminal native control")
                send(code, ctrl, .keyUp)
            }
        }
        send(17, Modifiers.option | 32)
        require(tap.fixtureActions.count == 1 && tap.fixtureActions.first?.kind == "shell", "Kitty Option+T")
        send(17, 0, .keyUp)
        tap.fixtureBundle = "org.mozilla.firefox"
        tap.fixtureProtected = true
        require(send(0, ctrl) != nil && tap.fixtureOutput.isEmpty, "protected passthrough")
        send(0, ctrl, .keyUp)
        tap.fixtureProtected = false
        for (code, side) in [(UInt16(55), cmd), (54, Modifiers.command | 16)] {
            send(code, side, .flagsChanged)
            send(code, 0, .flagsChanged)
            require(mapped(49, Modifiers.command), "Spotlight tap")
        }
        for (code, result, flags) in [(UInt16(2), UInt16(103), Modifiers.fn),
                                      (123, 123, Modifiers.fn | Modifiers.control)] {
            send(55, cmd, .flagsChanged)
            send(code, cmd)
            require(mapped(result, flags), "Fn and modified navigation output")
            send(code, cmd, .keyUp)
            send(55, 0, .flagsChanged)
            require(!mapped(49, Modifiers.command), "chord must cancel tap-alone")
        }
        for (bundle, flags, target) in [("com.apple.Terminal", Modifiers.option | 32, Modifiers.option),
                                        ("org.mozilla.firefox", ctrl, Modifiers.command)] {
            tap.fixtureBundle = bundle
            for phase in [CGEventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                let event = CGEvent(mouseEventSource: source, mouseType: phase,
                                    mouseCursorPosition: CGPoint(x: 10, y: 20), mouseButton: .left)!
                event.flags = CGEventFlags(rawValue: flags)
                let result = tap.simulate(event)
                require(result?.type == phase && result?.location == event.location &&
                        (result!.flags.rawValue & Modifiers.all) == target, "pointer ownership")
            }
        }
        tap.scope = ApplicationScope(systemWide: true, identifiers: [])
        func pointer(_ type: CGEventType, _ flags: UInt64, _ button: CGMouseButton = .left) -> UInt64 {
            let event = CGEvent(mouseEventSource: source, mouseType: type,
                                mouseCursorPosition: CGPoint(x: 42, y: 53), mouseButton: button)!
            event.flags = CGEventFlags(rawValue: flags)
            event.setIntegerValueField(.mouseEventClickState, value: 2)
            let out = tap.simulate(event)
            require(out?.type == type && out?.location == CGPoint(x: 42, y: 53) &&
                    out?.getIntegerValueField(.mouseEventClickState) == 2, "pointer metadata")
            return out!.flags.rawValue
        }
        for app in ["org.mozilla.nightly", "com.example.TrackpadFixture"] {
            tap.fixtureBundle = app
            for raw: UInt64 in [Modifiers.control, ctrl, Modifiers.control | 0x2000, 0x2000] {
                for phase in [CGEventType.leftMouseDown, .leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                    let out = pointer(phase, phase == .leftMouseDown ? raw : 0)
                    require(out & (Modifiers.control | Modifiers.command | 0x2001) == Modifiers.command,
                            "cross-keyboard click or early Control release")
                }
                require(pointer(.leftMouseDown, 0) & Modifiers.all == 0, "ordinary primary click")
                _ = pointer(.leftMouseUp, 0)
                require(pointer(.rightMouseDown, raw, .right) == raw, "secondary click")
                _ = pointer(.rightMouseUp, 0, .right)
            }
        }
        tap.fixtureBundle = "org.mozilla.firefox"
        send(55, cmd, .flagsChanged)
        tap.menuTracking = true
        tap.menuTracking = false
        send(55, 0, .flagsChanged)
        require(!mapped(49, Modifiers.command), "stale tap after menu transition")
        send(55, cmd, .flagsChanged)
        tap.scope = ApplicationScope(systemWide: true, identifiers: [])
        send(55, 0, .flagsChanged)
        require(!mapped(49, Modifiers.command), "stale tap after scope transition")
        send(55, cmd, .flagsChanged)
        tap.rules = []
        send(55, 0, .flagsChanged)
        require(!mapped(49, Modifiers.command), "stale tap after rule replacement")
        print("PASS: offline native event routing")
    }
}
#endif
