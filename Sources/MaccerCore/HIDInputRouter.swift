import Foundation

public enum HIDOutputReport: Equatable {
    case keyboard(HIDKeyboardReport)
    case auxiliary(HIDAuxiliaryReport)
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
    }
    private var keyboard: HIDKeyboardEngine
    private var auxiliary = HIDAuxiliaryEngine()
    private let pointerRules: [UInt16: [CompiledRule]]
    private var gesture: Gesture?
    private var endedGestures: Set<Button> = []
    private var invalidInput = false
    public var failed: Bool { invalidInput || keyboard.capacityExceeded || auxiliary.failed }

    public init(rules: [RemapRule]) {
        keyboard = HIDKeyboardEngine(rules: rules)
        pointerRules = Dictionary(grouping: rules.filter { $0.enabled && $0.input.kind == "mouse" }.map(CompiledRule.init)) {
            $0.rule.input.code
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

    private func pointerMatch(usage: UInt16, context: HIDApplicationContext?) -> RemapRule? {
        guard (1...32).contains(usage), let context, !InputSafety.excludedApplication(context.bundle),
              let candidates = pointerRules[usage - 1] else { return nil }
        let flags = HIDKeyboardUsage.flags(keyboard.physicalModifierBits) | (context.capsLock ? Modifiers.caps : 0)
        let input = Stroke(kind: "mouse", code: usage - 1, modifiers: flags & Modifiers.all, sides: flags & Modifiers.sideMask)
        for candidate in candidates where candidate.rule.matches(input) {
            let r = candidate.rule
            if context.path.isEmpty && r.conditions.contains(where: { !$0.paths.isEmpty }) { return nil }
            // Preserve the priority of an unsupported but potentially
            // matching rule. App-only checks may eliminate it, but unknown
            // focus/variable conditions must not expose lower-priority rules.
            if !Self.supportsPointer(r) {
                var scoped = r
                scoped.conditions = r.conditions.filter { $0.type == "frontmost_application_if" || $0.type == "frontmost_application_unless" }
                if CompiledRule(scoped).matches(input, bundle: context.bundle, path: context.path, variable: { _ in "0" }) { return nil }
                continue
            }
            if candidate.matches(input, bundle: context.bundle, path: context.path, variable: { _ in "0" }) { return r }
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

    public mutating func process(route: HIDReportRoute, device: UInt64, usage: UInt16,
                                 value: Int64, context: HIDApplicationContext?) -> [HIDOutputReport] {
        guard !failed else { return [] }
        if route == .keyboard {
            guard (4...255).contains(usage), value == 0 || value == 1 else {
                invalidInput = true; return []
            }
            // A keyboard event can change global virtual modifier flags.
            // End a mapped gesture before allowing that change.
            var result = finishGesture(interrupted: true)
            // While a physical button is down, do not replace its flags
            // with a synthetic keyboard chord. Plain physical keys pass.
            let wasEnabled = keyboard.enabled
            if auxiliary.buttonMask != 0 { keyboard.enabled = false }
            result += keyboard.process(usage: usage, down: value == 1, context: context, device: device).map(HIDOutputReport.keyboard)
            keyboard.enabled = wasEnabled
            return result
        }
        if route == .button && (value == 0 || value == 1) {
            let input = Button(device: device, usage: usage)
            if endedGestures.contains(input) {
                if value == 0 { endedGestures.remove(input) }
                return []
            }
            if gesture?.input == input {
                return value == 0 ? finishGesture(interrupted: false) : []
            }
            var result: [HIDOutputReport] = []
            if gesture != nil {
                // Another physical button may collide with the mapped output.
                // End the mapped gesture before forwarding the new button.
                result = finishGesture(interrupted: true)
            }
            let hadKey = !keyboard.currentReport.keys.isEmpty
            if value == 1 {
                result += keyboard.endMappedHolds().map(HIDOutputReport.keyboard)
            }
            if !hadKey, value == 1, auxiliary.buttonMask == 0, keyboard.currentReport.keys.isEmpty,
               let rule = pointerMatch(usage: usage, context: context),
               let stroke = rule.actions.first?.stroke {
                let physical = HIDKeyboardUsage.flags(keyboard.physicalModifierBits)
                let remaining = physical & ~(rule.input.modifiers | Modifiers.sideBits(for: rule.input.modifiers))
                let targetBits = HIDKeyboardUsage.bits(remaining | stroke.modifiers | (stroke.sides ?? 0),
                                                       preferring: keyboard.physicalModifierBits)
                let baseline = keyboard.currentReport
                let target = HIDKeyboardReport(modifiers: targetBits)
                gesture = Gesture(input: input, output: stroke.code + 1, baseline: baseline, target: target, bundle: context?.bundle ?? "", path: context?.path ?? "")
                if baseline != target { result.append(.keyboard(target)) }
                result += auxiliary.process(route: .button, device: device, usage: stroke.code + 1, value: 1).map(HIDOutputReport.auxiliary)
                return result
            }
            result += auxiliary.process(route: route, device: device, usage: usage, value: value).map(HIDOutputReport.auxiliary)
            return result
        }
        // Relative pointer movement must retain the current button mask.
        // Other auxiliary controls end mapped gestures before forwarding.
        var result: [HIDOutputReport] = []
        if let g = gesture, (g.bundle != context?.bundle || g.path != context?.path) {
            result = finishGesture(interrupted: true)
        }
        if route == .consumer || route == .system {
            result += finishGesture(interrupted: true)
            result += keyboard.endMappedHolds().map(HIDOutputReport.keyboard)
        }
        result += auxiliary.process(route: route, device: device, usage: usage, value: value).map(HIDOutputReport.auxiliary)
        return result
    }

    public mutating func removeDevice(_ device: UInt64) -> [HIDOutputReport] {
        var result = finishGesture(interrupted: true)
        endedGestures = endedGestures.filter { $0.device != device }
        result += auxiliary.removeDevice(device).map(HIDOutputReport.auxiliary)
        result += keyboard.removeDevice(device).map(HIDOutputReport.keyboard)
        return result
    }
}
