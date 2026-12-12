#if MACCER_OFFLINE_FIXTURE
import Foundation
import CoreGraphics
import MaccerCore

// Deliberately link no production broker, launcher, Finder, or backend lock.
struct HIDBackendLock {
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
        send(55, cmd, .flagsChanged)
        tap.menuTracking = true
        tap.menuTracking = false
        send(55, 0, .flagsChanged)
        require(!mapped(49, Modifiers.command), "stale tap after menu transition")
        send(55, cmd, .flagsChanged)
        tap.scope = ApplicationScope(systemWide: true, identifiers: [])
        send(55, 0, .flagsChanged)
        require(!mapped(49, Modifiers.command), "stale tap after scope transition")
        // Shared physical consumer usages remain held until the final owner releases.
        var router = HIDInputRouter(rules: rules, authorizedDevices: [11, 12])
        let app = HIDApplicationContext(bundle: "org.mozilla.firefox", processID: 42)
        func route(_ kind: HIDReportRoute, _ device: UInt64, _ usage: UInt16, _ value: Int64) -> [HIDOutputReport] {
            router.process(route: kind, device: device, usage: usage, value: value, context: app)
        }
        require(route(.consumer, 11, 233, 1) == [.auxiliary(.consumer([233]))], "consumer down")
        _ = route(.consumer, 12, 233, 1)
        _ = route(.keyboard, 11, 224, 1)
        require(route(.keyboard, 12, 4, 1).contains(.keyboard(.init(modifiers: 8, keys: [4]))), "two keyboard chord")
        require(!route(.consumer, 11, 233, 0).contains(.auxiliary(.consumer([]))), "other consumer owner")
        require(route(.consumer, 12, 233, 0).contains(.auxiliary(.consumer([]))), "final consumer up")
        _ = router.removeDevice(11)
        require(router.failed && route(.keyboard, 12, 4, 0).isEmpty, "lost device revocation")
        require(router.terminate().contains(.keyboard(.init())) && router.terminate().isEmpty, "neutral shutdown")
        send(55, cmd, .flagsChanged)
        tap.rules = []
        send(55, 0, .flagsChanged)
        require(!mapped(49, Modifiers.command), "stale tap after rule replacement")
        print("PASS: offline native event routing")
    }
}
#endif
