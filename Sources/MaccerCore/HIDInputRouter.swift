import Foundation

public enum HIDOutputReport: Equatable {
    case keyboard(HIDKeyboardReport)
    case auxiliary(HIDAuxiliaryReport)
    case userAction(HIDUserActionRequest)
}

/// Owns the virtual keyboard and pointing report stream together. Pointer
/// remapping is limited to inputs actually observed by the hardware adapter.
/// No application, shell, accessibility or device IO is performed here.
public struct HIDInputRouter {
    private struct Button: Hashable {
        var device: UInt64
        var usage: UInt16
    }
    private struct Gesture {
        var input: Button
        var output: UInt16
        var baseline: HIDKeyboardReport
        var target: HIDKeyboardReport
        var bundle: String
        var path: String
        var processID: Int32?
        var capsLock: Bool
    }
    private var keyboard: HIDKeyboardEngine
    private var auxiliary = HIDAuxiliaryEngine()
    private struct PointerCandidate {
        let full: CompiledRule
        let supported: Bool
        init(_ rule: RemapRule) {
            full = CompiledRule(rule)
            supported = HIDInputRouter.supportsPointer(rule)
        }
    }
    private let pointerRules: [UInt16: [PointerCandidate]]
    private let scope: ApplicationScope
    private let authorizedDevices: Set<UInt64>?
    private var retiredDevices: Set<UInt64> = []
    private var gesture: Gesture?
    // Physical input ownership is separate from virtual button ownership:
    // a mapped left button and a real right button on the same device may
    // produce the same output usage, but are not duplicate physical events.
    private var physicalButtons: Set<Button> = []
    private var endedGestures: Set<Button> = []
    private var invalidInput = false
    public private(set) var terminated = false
    public var failed: Bool { invalidInput || keyboard.capacityExceeded || auxiliary.failed }
    /// Plain X/Y motion cannot start an action. Only context-sensitive held
    /// state needs per-motion foreground IPC; all other routes and ticks
    /// still use a freshly checked application identity.
    public var requiresFreshMotionContext: Bool { gesture != nil || keyboard.hasContextSensitiveState }

    public init(rules: [RemapRule], allowUserActions: Bool = false, allowFinderDeletion: Bool = false,
                scope: ApplicationScope = ApplicationScope(systemWide: false, identifiers: []),
                authorizedDevices: Set<UInt64>? = nil,
                focusResolver: ((HIDUserActionRequest) -> String?)? = nil) {
        keyboard = HIDKeyboardEngine(rules: rules, allowUserActions: allowUserActions,
                                     allowFinderDeletion: allowFinderDeletion, focusResolver: focusResolver)
        self.scope = scope
        self.authorizedDevices = authorizedDevices
        if let authorizedDevices, authorizedDevices.isEmpty || authorizedDevices.count > 4 || authorizedDevices.contains(0) {
            invalidInput = true
        }
        pointerRules = Dictionary(grouping: rules.filter { $0.enabled && $0.input.kind == "mouse" }.map(PointerCandidate.init)) {
            $0.full.rule.input.code
        }
    }

    public static func supportsPointer(_ rule: RemapRule) -> Bool {
        guard rule.input.kind == "mouse", rule.input.code < 32,
              rule.input.modifiers & (Modifiers.caps | Modifiers.fn) == 0,
              rule.alone.isEmpty, rule.actions.count == 1,
              let action = rule.actions.first, action.kind == "stroke", action.repeats, action.lazy != true,
              let output = action.stroke, output.kind == "mouse", output.code < 32,
              output.modifiers & (Modifiers.caps | Modifiers.fn) == 0 else { return false }
        return rule.conditions.allSatisfy {
            $0.type == "frontmost_application_if" || $0.type == "frontmost_application_unless"
        }
    }

    private func pointerMatch(usage: UInt16, context: HIDApplicationContext?) -> (consumed: UInt64, output: Stroke)? {
        guard (1...32).contains(usage), let context, !InputSafety.excludedApplication(context.bundle) else { return nil }
        let candidates = pointerRules[usage - 1] ?? []
        let flags = HIDKeyboardUsage.flags(keyboard.physicalModifierBits) | (context.capsLock ? Modifiers.caps : 0)
        let input = Stroke(kind: "mouse", code: usage - 1, modifiers: flags & Modifiers.all, sides: flags & Modifiers.sideMask)
        for candidate in candidates where candidate.full.rule.matches(input) {
            let r = candidate.full.rule
            guard candidate.full.validPatterns else { return nil }
            if context.path.isEmpty && r.conditions.contains(where: { !$0.paths.isEmpty }) { return nil }
            guard candidate.full.applicationMatches(bundle: context.bundle, path: context.path) else { continue }
            // Preserve the priority of an unsupported but potentially
            // matching rule. App-only checks may eliminate it, but unknown
            // focus/variable conditions must not expose lower-priority rules.
            guard candidate.supported else { return nil }
            if let output = r.actions.first?.stroke { return (r.input.modifiers, output) }
        }
        // The native app's legacy Ctrl-click scope is a separate preference,
        // not an imported rule. Only consider it after explicit rule priority.
        if usage == 1, flags & Modifiers.control != 0,
           flags & (Modifiers.command | Modifiers.option) == 0, scope.contains(context.bundle) {
            return (Modifiers.control, Stroke(kind: "mouse", code: 0, modifiers: Modifiers.command))
        }
        return nil
    }

    private mutating func finishGesture(interrupted: Bool) -> [HIDOutputReport] {
        guard let g = gesture else { return [] }
        gesture = nil
        // Release the output button with its matching flags, then restore
        // keyboard flags. Keep the source button swallowed until actual up.
        var reports = auxiliary.process(route: .button, device: g.input.device, usage: g.output, value: 0).map(HIDOutputReport.auxiliary)
        if g.baseline != g.target { reports.append(.keyboard(g.baseline)) }
        if interrupted { endedGestures.insert(g.input) }
        return reports
    }

    public mutating func advance(context: HIDApplicationContext?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [HIDOutputReport] {
        guard !failed, !terminated else { return [] }
        var result: [HIDOutputReport] = []
        if let g = gesture, (g.bundle != context?.bundle || g.path != context?.path ||
                              g.processID != context?.processID || g.capsLock != context?.capsLock) {
            result += finishGesture(interrupted: true)
        }
        result += keyboard.advance(context: context, now: now).map(HIDOutputReport.keyboard)
        return result
    }

    public mutating func process(route: HIDReportRoute, device: UInt64, usage: UInt16,
                                 value: Int64, context: HIDApplicationContext?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [HIDOutputReport] {
        guard !failed, !terminated else { return [] }
        if let authorizedDevices, !authorizedDevices.contains(device) || retiredDevices.contains(device) {
            invalidInput = true
            return []
        }
        if route == .keyboard {
            guard (4...255).contains(usage), value == 0 || value == 1 else {
                invalidInput = true; return []
            }
            var result = advance(context: context, now: now)
            guard keyboard.isMeaningfulInput(usage: usage, down: value == 1, device: device) else { return result }
            // A shared modifier translation must end before new keyboard
            // input. Button-only mappings can coexist with a key, provided
            // neither mapping changes the flags of the other held input.
            if let g = gesture, g.baseline != g.target || HIDKeyboardUsage.modifierBit(usage) != nil {
                result += finishGesture(interrupted: true)
            }
            result += keyboard.process(usage: usage, down: value == 1, context: context, device: device, now: now,
                                       pointerButtonsDown: auxiliary.buttonMask != 0).map(HIDOutputReport.keyboard)
            result += keyboard.takeUserActions().map(HIDOutputReport.userAction)
            return result
        }
        if route == .button {
            guard (1...32).contains(usage), value == 0 || value == 1 else {
                invalidInput = true; return []
            }
            let input = Button(device: device, usage: usage)
            var result = advance(context: context, now: now)
            if value == 1 {
                guard physicalButtons.insert(input).inserted else { return result }
            } else {
                guard physicalButtons.remove(input) != nil else { return result }
            }
            if endedGestures.contains(input) {
                if value == 0 { endedGestures.remove(input) }
                return result
            }
            if gesture?.input == input {
                if value == 0 { result += finishGesture(interrupted: false) }
                return result
            }
            if gesture != nil {
                // Another physical button may collide with the mapped output.
                // End the mapped gesture before forwarding the new button.
                result += finishGesture(interrupted: true)
            }
            result += keyboard.interruptDeferredModifier().map(HIDOutputReport.keyboard)
            if value == 1 {
                result += keyboard.prepareForPointerInput().map(HIDOutputReport.keyboard)
            }
            if value == 1, auxiliary.buttonMask == 0,
               let mapping = pointerMatch(usage: usage, context: context) {
                let stroke = mapping.output
                let physical = HIDKeyboardUsage.flags(keyboard.physicalModifierBits)
                let remaining = physical & ~(mapping.consumed | Modifiers.sideBits(for: mapping.consumed))
                let targetBits = HIDKeyboardUsage.bits(remaining | stroke.modifiers | (stroke.sides ?? 0),
                                                       preferring: keyboard.physicalModifierBits)
                let baseline = keyboard.currentReport
                let target = HIDKeyboardReport(modifiers: targetBits, keys: baseline.keys)
                // Do not alter the flags of a keyboard chord that is still
                // held. Identical flags need no synthetic keyboard report.
                if baseline.keys.isEmpty || baseline == target {
                    gesture = Gesture(input: input, output: stroke.code + 1, baseline: baseline, target: target, bundle: context?.bundle ?? "", path: context?.path ?? "", processID: context?.processID, capsLock: context?.capsLock ?? false)
                    if baseline != target { result.append(.keyboard(target)) }
                    result += auxiliary.process(route: .button, device: device, usage: stroke.code + 1, value: 1).map(HIDOutputReport.auxiliary)
                    return result
                }
            }
            result += auxiliary.process(route: route, device: device, usage: usage, value: value).map(HIDOutputReport.auxiliary)
            return result
        }
        // Relative pointer movement must retain the current button mask.
        // Other auxiliary controls end mapped gestures before forwarding.
        var result = advance(context: context, now: now)
        if route == .consumer || route == .system {
            guard value == 0 || value == 1,
                  route == .consumer ? (1...768).contains(usage) : (0x81...0x83).contains(usage) else {
                invalidInput = true; return []
            }
            guard auxiliary.controlChanges(route: route, device: device, usage: usage, down: value == 1) else { return result }
        }
        if value != 0 && (route == .consumer || route == .system || route == .wheel || route == .pan) {
            result += keyboard.interruptDeferredModifier().map(HIDOutputReport.keyboard)
        }
        if value != 0 && (route == .consumer || route == .system) {
            result += finishGesture(interrupted: true)
            result += keyboard.prepareForPointerInput().map(HIDOutputReport.keyboard)
        } else if value != 0 && (route == .wheel || route == .pan) {
            // A translated mouse chord must not turn a physical scroll into
            // a Command/Option-modified scroll.
            if let g = gesture, g.baseline != g.target {
                result += finishGesture(interrupted: true)
            }
            result += keyboard.prepareForPointerInput().map(HIDOutputReport.keyboard)
        }
        result += auxiliary.process(route: route, device: device, usage: usage, value: value).map(HIDOutputReport.auxiliary)
        return result
    }

    public mutating func removeDevice(_ device: UInt64) -> [HIDOutputReport] {
        guard !terminated else { return [] }
        if let authorizedDevices {
            guard authorizedDevices.contains(device) else { invalidInput = true; return [] }
            retiredDevices.insert(device)
            // A selected interface disappearing invalidates the authorized
            // hardware set, even if the same registry ID later reappears.
            invalidInput = true
        }
        var result: [HIDOutputReport] = []
        if let g = gesture, g.input.device == device || g.baseline != g.target {
            result += finishGesture(interrupted: true)
        }
        physicalButtons = physicalButtons.filter { $0.device != device }
        endedGestures = endedGestures.filter { $0.device != device }
        result += auxiliary.removeDevice(device).map(HIDOutputReport.auxiliary)
        result += keyboard.removeDevice(device).map(HIDOutputReport.keyboard)
        return result
    }

    /// Terminal local neutralization, including after invalid input or
    /// transport failure. A terminated router cannot process another event
    /// or revive deferred actions. The hardware bridge separately attempts
    /// these neutral report families before resetting the DriverKit client.
    @discardableResult
    public mutating func terminate() -> [HIDOutputReport] {
        guard !terminated else { return [] }
        terminated = true
        gesture = nil
        physicalButtons.removeAll()
        endedGestures.removeAll()
        retiredDevices.removeAll()
        auxiliary.reset()
        let neutral = keyboard.reset()
        return [.auxiliary(.pointer(.init())), .keyboard(neutral),
                .auxiliary(.consumer([])), .auxiliary(.system([]))]
    }
}
