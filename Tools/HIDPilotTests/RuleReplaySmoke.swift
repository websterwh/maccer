import Foundation

/// Read-only synthetic replay against a supplied native rules document.
/// Neither Quartz nor IOHID is linked, and user-action requests are only
/// authorized in memory. No executable action or Finder transaction runs.
@main
struct RuleReplaySmoke {
    static let cut = "windows_keyboard_for_mac_finder_cut"
    static func literalBundle(_ regex: String) -> String? {
        guard regex.hasPrefix("^") else { return nil }
        var s = String(regex.dropFirst())
        if s.hasSuffix("$") { s.removeLast() }
        else if s.hasSuffix("\\.") { s += "fixture" }
        s = s.replacingOccurrences(of: "\\.", with: ".")
        guard !s.isEmpty, s.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }) else { return nil }
        return s
    }

    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw RuleError.invalid("Supply a native rule document") }
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let decoded = try RuleImporter.decode(data)
        guard decoded.warnings.isEmpty else { throw RuleError.invalid("Invalid rule document") }
        let rules = decoded.rules.filter(\.enabled)
        let matcher = OrderedRuleMatcher(rules)
        let policy = HIDUserActionPolicy(rules: rules)
        let bundles = Set(["com.example.MaccerFixture", "com.apple.finder", "org.mozilla.firefox",
                           "com.apple.Terminal", "net.kovidgoyal.kitty"] +
                          rules.flatMap(\.conditions).flatMap(\.bundles).compactMap(literalBundle)).sorted()
        var reachable = Set<UUID>(), simulated = Set<UUID>(), conditional = Set<UUID>()
        var failures: [Int] = []
        let indexByID = Dictionary(rules.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })

        func replay(_ rule: RemapRule, context: HIDApplicationContext, role: String, cutState: String,
                    input: Stroke, physicalBits: UInt8) -> Bool {
            var router = HIDInputRouter(rules: rules, allowUserActions: true, allowFinderDeletion: true,
                                        focusResolver: { _ in role })
            var time = 1.0
            func event(_ route: HIDReportRoute, _ device: UInt64, _ usage: UInt16, _ value: Int64) -> [HIDOutputReport] {
                time += 0.001
                return router.process(route: route, device: device, usage: usage, value: value, context: context, now: time)
            }
            if cutState == "1" {
                guard context.bundle == "com.apple.finder", role == "AXOutline" else { return false }
                _ = event(.keyboard, 1, 224, 1)
                _ = event(.keyboard, 1, 27, 1) // X
                _ = event(.keyboard, 1, 27, 0)
                _ = event(.keyboard, 1, 224, 0)
            }
            for bit in 0..<8 where physicalBits & (1 << bit) != 0 {
                _ = event(.keyboard, 1, UInt16(224 + bit), 1)
            }
            let usage: UInt16
            let route: HIDReportRoute
            if input.kind == "mouse" {
                usage = input.code + 1
                route = .button
            } else {
                guard let code = HIDKeyboardUsage.usage(input.code) else { return false }
                usage = code
                route = .keyboard
            }
            let down = event(route, 2, usage, 1)
            let up = event(route, 2, usage, 0)
            let reports = down + up
            let actions = rule.alone.isEmpty ? rule.actions : rule.alone
            var expectedStrokes: [(UInt16, UInt8, Bool, Bool)] = []
            let remaining = HIDKeyboardUsage.flags(physicalBits) &
                ~(rule.input.modifiers | Modifiers.sideBits(for: rule.input.modifiers))
            for action in actions {
                if action.kind == "variable" { continue }
                if action.kind == "stroke", let stroke = action.stroke {
                    let outputUsage: UInt16
                    if stroke.kind == "mouse" { outputUsage = stroke.code + 1 }
                    else {
                        guard let code = stroke.code == input.code && route == .keyboard ? usage : HIDKeyboardUsage.usage(stroke.code) else { return false }
                        outputUsage = code
                    }
                    let bits = HIDKeyboardUsage.bits(remaining | stroke.modifiers | (stroke.sides ?? 0), preferring: physicalBits)
                    expectedStrokes.append((outputUsage, bits, stroke.modifiers & Modifiers.fn != 0, stroke.kind == "mouse"))
                } else {
                    let requests = reports.compactMap { report -> HIDUserActionRequest? in
                        if case .userAction(let request) = report { return request }
                        return nil
                    }
                    guard requests.count == 1, let request = requests.first, request.ruleID == rule.id else { return false }
                    if HIDFinderDeletionPolicy.supports(rule) {
                        guard policy.authorizeFinderDeletion(request, current: context, focusRole: role, now: request.issuedAt) else { return false }
                    } else {
                        guard policy.authorize(request, current: context, now: request.issuedAt) == action else { return false }
                    }
                }
            }
            var expectedIndex = 0
            var flags = physicalBits
            var fn = false
            var keys = Set<UInt16>()
            var buttons: UInt32 = 0
            for report in reports {
                switch report {
                case .keyboard(let report):
                    flags = report.modifiers; fn = report.fn
                    let pressed = Set(report.keys).subtracting(keys)
                    keys = Set(report.keys)
                    for key in pressed.sorted() {
                        guard expectedIndex < expectedStrokes.count else { return false }
                        let expected = expectedStrokes[expectedIndex]
                        guard !expected.3, expected.0 == key, expected.1 == flags, expected.2 == fn else { return false }
                        expectedIndex += 1
                    }
                case .auxiliary(.pointer(let report)):
                    let pressed = report.buttons & ~buttons
                    buttons = report.buttons
                    for bit in 0..<32 where pressed & (1 << bit) != 0 {
                        guard expectedIndex < expectedStrokes.count else { return false }
                        let expected = expectedStrokes[expectedIndex]
                        guard expected.3, expected.0 == UInt16(bit + 1), expected.1 == flags else { return false }
                        expectedIndex += 1
                    }
                default: break
                }
            }
            for bit in 0..<8 where physicalBits & (1 << bit) != 0 {
                _ = event(.keyboard, 1, UInt16(224 + bit), 0)
            }
            let ok = !router.failed && expectedIndex == expectedStrokes.count && keys.isEmpty && buttons == 0
            _ = router.terminate()
            return ok
        }

        // Opt-in expectations for the original Windows Keyboard for Mac profile.
        // Use real left/right modifier usages and two simulated devices.
        if ProcessInfo.processInfo.environment["MACCER_CHECK_SHORTCUTS"] == "1" {
            let firefox = "org.mozilla.firefox"
            func check(_ bundle: String, _ code: UInt16, _ bits: UInt8, mouse: Bool = false,
                       expected: UInt16? = nil, shell: Bool = false) throws {
                let flags = HIDKeyboardUsage.flags(bits)
                let input = Stroke(kind: mouse ? "mouse" : "key", code: code,
                                   modifiers: flags & Modifiers.all, sides: flags & Modifiers.sideMask)
                let app = HIDApplicationContext(bundle: bundle, path: "/Applications/Fixture.app", processID: 42)
                let result = matcher.resolve(input, bundle: bundle, path: app.path, variable: { _ in "0" })
                let failure = RuleError.invalid("Unexpected shortcut decision for \(bundle), code \(code), bits \(bits)")
                if expected != nil || shell {
                    guard case .matched(let rule) = result,
                          replay(rule, context: app, role: "AXTextField", cutState: "0", input: input, physicalBits: bits)
                    else { throw failure }
                    let actions = rule.alone.isEmpty ? rule.actions : rule.alone
                    if shell {
                        guard actions.count == 1, actions.first?.kind == "shell" else { throw failure }
                    } else {
                        guard let stroke = actions.first?.stroke, stroke.code == expected,
                              stroke.modifiers == Modifiers.command else { throw failure }
                    }
                } else {
                    guard case .noMatch = result else { throw failure }
                    var router = HIDInputRouter(rules: rules, allowUserActions: true)
                    let bit = bits.trailingZeroBitCount
                    _ = router.process(route: .keyboard, device: 1, usage: UInt16(224 + bit), value: 1, context: app, now: 1)
                    let usage = mouse ? code + 1 : HIDKeyboardUsage.usage(code)!
                    let down = router.process(route: mouse ? .button : .keyboard, device: 2, usage: usage, value: 1, context: app, now: 1.01)
                    guard !router.failed, down.count == 1 else { throw failure }
                    switch down[0] {
                    case .keyboard(let k) where !mouse && k.modifiers == bits && k.keys == [usage]: break
                    case .auxiliary(.pointer(let p)) where mouse && p.buttons == 1: break
                    default: throw failure
                    }
                }
            }
            for bits: UInt8 in [1, 16] {
                for code: UInt16 in [0, 14, 9] { try check(firefox, code, bits, expected: code) }
                for bundle in ["com.apple.Terminal", "net.kovidgoyal.kitty"] {
                    for code: UInt16 in [0, 14] { try check(bundle, code, bits) }
                }
            }
            for bits: UInt8 in [4, 64] { try check("com.apple.Terminal", 0, bits, mouse: true) }
            try check("net.kovidgoyal.kitty", 17, 4, shell: true)
            for code: UInt16 in [54, 55] { try check(firefox, code, 0, expected: 49) }
            print("PASS: Firefox Ctrl+A/E/V, Terminal and Kitty Ctrl+A/E, Terminal Option-click, Kitty Option+T and both Command taps")
        }

        for rule in rules {
            // The imported document uses literal bundle patterns and local
            // Finder-cut state. Unreachable means no witness in this finite
            // synthetic matrix, not proof of general regex unreachability.
            let candidateBits = HIDKeyboardUsage.bits(rule.input.modifiers | (rule.input.sides ?? 0))
            let bitOptions = Set([candidateBits, candidateBits | (rule.optional & Modifiers.shift != 0 ? 2 : 0)])
            witness: for bundle in bundles {
                for role in ["AXOutline", "AXTextField"] {
                    for cutState in (bundle == "com.apple.finder" && role == "AXOutline" ? ["0", "1"] : ["0"]) {
                        for bits in bitOptions.sorted() {
                            let flags = HIDKeyboardUsage.flags(bits)
                            for caps in (rule.optional & Modifiers.caps != 0 ? [false, true] : [false]) {
                                let input = Stroke(kind: rule.input.kind, code: rule.input.code,
                                                   modifiers: (flags & Modifiers.all) | (caps ? Modifiers.caps : 0),
                                                   sides: flags & Modifiers.sideMask)
                                let result = matcher.resolve(input, bundle: bundle, path: "/Applications/Fixture.app", variable: {
                                    $0 == HIDUserActionPolicy.focusVariable ? role : $0 == cut ? cutState : "0"
                                })
                                guard case .matched(let matched) = result, matched.id == rule.id else { continue }
                                reachable.insert(rule.id)
                                let context = HIDApplicationContext(bundle: bundle, path: "/Applications/Fixture.app", capsLock: caps, processID: 42)
                                if replay(rule, context: context, role: role, cutState: cutState, input: input, physicalBits: bits) {
                                    if HIDFinderDeletionPolicy.supports(rule) { conditional.insert(rule.id) }
                                    else { simulated.insert(rule.id) }
                                } else { failures.append(indexByID[rule.id] ?? -1) }
                                break witness
                            }
                        }
                    }
                }
            }
        }
        print("Enabled rules: \(rules.count)")
        print("First-match witnesses: \(reachable.count); synthetic output/action matches: \(simulated.count); conditional Finder requests: \(conditional.count)")
        print("No first-match witness in matrix: \(rules.count - reachable.count); mismatches: \(failures.count)")
        let unwitnessed = rules.enumerated().compactMap { reachable.contains($0.element.id) ? nil : $0.offset }
        if !unwitnessed.isEmpty { print("Unwitnessed rule indices (zero-based): \(unwitnessed)") }
        if !failures.isEmpty { print("Mismatch rule indices (zero-based): \(failures.sorted())") }
        print("No input opened, no actual action executed. Synthetic witnesses only; not physical compatibility.")
        if !failures.isEmpty { exit(1) }
    }
}
