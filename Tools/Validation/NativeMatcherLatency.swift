import CryptoKit
import Foundation
import CoreGraphics

/// Representative, deterministic in-memory native callback components.
/// No event is posted, no tap or device is opened, no configured action runs.
/// This measures matching/decision costs, NOT WindowServer callback latency.
@main
struct NativeMatcherLatency {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw RuleError.invalid("Supply a native rules document") }
        let decoded = try RuleImporter.decode(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        guard decoded.warnings.isEmpty else { throw RuleError.invalid("Invalid rule document") }
        let rules = decoded.rules.filter(\.enabled)
        guard !rules.isEmpty else { throw RuleError.invalid("No enabled rules") }
        let matcher = OrderedRuleMatcher(rules)
        let bundles = ["org.mozilla.firefox", "com.apple.Terminal", "net.kovidgoyal.kitty",
                       "com.apple.finder", "com.apple.Safari", "com.google.Chrome",
                       "com.microsoft.rdc.fixture", "com.example.MaccerFixture"]
        let source = CGEventSource(stateID: .privateState)
        var samples: [UInt64] = []
        var digest = SHA256()
        var matched = 0
        var state: UInt64 = 0x14f923ad
        func random() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 32
        }
        for i in 0..<22000 {
            let rule = rules[Int(random() % UInt64(rules.count))]
            let bundle = bundles[Int(random() % UInt64(bundles.count))]
            var input = rule.input
            if i % 5 == 0 { input.modifiers = 0 }
            if i % 11 == 0 { input.modifiers |= Modifiers.shift }
            let role = i % 3 == 0 ? "AXTextField" : "AXOutline"
            let started = DispatchTime.now().uptimeNanoseconds
            let decision: String
            if matcher.couldMatch(input),
               case .matched(let selected) = matcher.resolve(input, bundle: bundle, path: "/Applications/Fixture.app",
                   variable: { $0 == "accessibility.focused_ui_element.role_string" ? role : (i % 2 == 0 ? "1" : "0") }) {
                decision = selected.id.uuidString
                matched += 1
                if let stroke = selected.actions.first?.stroke, stroke.kind == "key" {
                    let flags = ModifierTransition.normalized(stroke.modifiers | (stroke.sides ?? 0), preferring: input.modifiers)
                    _ = ModifierTransition.steps(from: input.modifiers, to: flags)
                    // Construct only; deliberately never call a posting API.
                    let event = CGEvent(keyboardEventSource: source, virtualKey: stroke.code, keyDown: true)
                    event?.flags = CGEventFlags(rawValue: KeyboardEventFlags.encoded(flags, keyCode: stroke.code))
                }
            } else { decision = "-" }
            let elapsed = DispatchTime.now().uptimeNanoseconds - started
            if i >= 2000 {
                samples.append(elapsed)
                digest.update(data: Data(decision.utf8))
            }
        }
        samples.sort()
        func p(_ q: Double) -> Double {
            Double(samples[max(0, Int((Double(samples.count) * q).rounded(.up)) - 1)]) / 1000
        }
        print(String(format: "Synthetic matcher+event construction: n=%d p50=%.3fus p95=%.3fus p99=%.3fus max=%.3fus",
                     samples.count, p(0.50), p(0.95), p(0.99), p(1)))
        print("Matched including warmup: \(matched); decision SHA256: \(digest.finalize().map { String(format: "%02x", $0) }.joined())")
    }
}
