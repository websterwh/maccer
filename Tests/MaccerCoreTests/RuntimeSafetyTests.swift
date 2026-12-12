import Darwin
import Foundation
import XCTest
@testable import MaccerCore

final class RuntimeSafetyTests: XCTestCase {
    func testPhysicalOwnershipNeverRemapsOrphanRepeat() {
        var state = NativePhysicalOwnership()
        let a = Stroke(code: 0)
        let click = Stroke(kind: "mouse", code: 0)
        XCTAssertFalse(state.down(a, repeat: true))
        XCTAssertFalse(state.isNeutral)
        XCTAssertFalse(state.down(a))
        XCTAssertTrue(state.down(click))
        XCTAssertTrue(state.up(a))
        XCTAssertFalse(state.isNeutral)
        XCTAssertTrue(state.up(click))
        XCTAssertTrue(state.isNeutral)
        XCTAssertTrue(state.down(a))
        state.reset()
        XCTAssertTrue(state.isNeutral)
    }

    func testTwoCommandSidesAndDuplicateFlagsDoNotStartSecondTap() {
        let left = Modifiers.command | 8, both = left | 16
        XCTAssertEqual(NativePhysicalOwnership.commandTransition(code: 55, previous: 0, current: left), .down)
        XCTAssertEqual(NativePhysicalOwnership.commandTransition(code: 55, previous: left, current: left), .duplicate)
        XCTAssertEqual(NativePhysicalOwnership.commandTransition(code: 54, previous: left, current: both), .down)
        XCTAssertTrue(NativePhysicalOwnership.mayDeferCommand(code: 55, flags: left, neutral: true))
        XCTAssertFalse(NativePhysicalOwnership.mayDeferCommand(code: 54, flags: both, neutral: true))
        XCTAssertFalse(NativePhysicalOwnership.mayDeferCommand(code: 55, flags: left, neutral: false))
        XCTAssertEqual(NativePhysicalOwnership.commandTransition(code: 54, previous: both, current: left), .up)
        XCTAssertEqual(NativePhysicalOwnership.commandTransition(code: 55, previous: left, current: 0), .up)
    }

    func testHealthGateCoalescesAndDiscardsOldAuthorization() {
        var gate = LatestQueryGate()
        let first = gate.request()!
        for _ in 0..<10000 { XCTAssertNil(gate.request()) }
        let next: UInt64
        if case .superseded(let token) = gate.complete(first) { next = token }
        else { XCTFail("stale result accepted"); return }
        XCTAssertEqual(gate.complete(first), .ignored)
        XCTAssertEqual(gate.complete(next), .accepted)
        let later = gate.request()!
        XCTAssertEqual(gate.complete(later), .accepted)
    }

    func testLockedConsoleCannotAuthorizeEvenWhenLoginRemainsActive() {
        var session: [String: Any] = ["kCGSSessionUserIDKey": 501,
           "kCGSSessionOnConsoleKey": true, "kCGSessionLoginDoneKey": true]
        XCTAssertFalse(ConsoleSession.accepts(nil, uid: 501))
        XCTAssertFalse(ConsoleSession.accepts(session as NSDictionary, uid: 502))
        XCTAssertTrue(ConsoleSession.accepts(session as NSDictionary, uid: 501))
        for malformed in [true, "no", 0, NSNull()] as [Any] {
            session["CGSSessionScreenIsLocked"] = malformed
            XCTAssertFalse(ConsoleSession.accepts(session as NSDictionary, uid: 501))
        }
        session["CGSSessionScreenIsLocked"] = false
        XCTAssertTrue(ConsoleSession.accepts(session as NSDictionary, uid: 501))
        session["kCGSSessionAuditIDKey"] = 42
        let active = session as NSDictionary
        XCTAssertTrue(ConsoleSession.acceptsInput([active], uid: 501, audit: 42))
        XCTAssertFalse(ConsoleSession.acceptsInput([active], uid: 501, audit: 41))
        XCTAssertFalse(ConsoleSession.acceptsInput([active, active], uid: 501, audit: 42))
        session["kCGSSessionOnConsoleKey"] = false
        XCTAssertTrue(ConsoleSession.acceptsInput([session as NSDictionary, active], uid: 501, audit: 42))
        XCTAssertFalse(ConsoleSession.acceptsInput([session as NSDictionary], uid: 501, audit: 42))
        XCTAssertFalse(ConsoleSession.accepts(session as NSDictionary, uid: 501))
    }

    func testTimingBoundsIncludeSubMillisecondMedianAndOutliers() {
        var d = LatencyDistribution()
        for _ in 0..<51 { d.record(6_500) }
        for _ in 0..<44 { d.record(30_000) }
        for _ in 0..<4 { d.record(140_479_000) }
        d.record(636_000_000)
        XCTAssertEqual(d.percentileUpperBound(0.50), 8_000)
        XCTAssertEqual(d.percentileUpperBound(0.95), 32_000)
        XCTAssertEqual(d.percentileUpperBound(0.99), 150_000_000)
        XCTAssertEqual(d.overBudget, 5)
        XCTAssertEqual(d.peak, 636_000_000)
    }

    func testProtectedRoleCannotExposeFallback() {
        let input = Stroke(code: 14)
        var first = RemapRule(title: "Focus", input: input, actions: [Action(stroke: Stroke(code: 9))])
        first.conditions = [Condition(type: "focused_nontext")]
        let fallback = RemapRule(title: "Fallback", input: input, actions: [Action(stroke: Stroke(code: 0))])
        let matcher = OrderedRuleMatcher([first, fallback])
        for role in ["AXSecureTextField", "AXUnknown", "AX", "AXTextField\n"] {
            if case .unavailable = matcher.resolve(input, bundle: "org.mozilla.firefox", path: "", variable: { _ in role }) {}
            else { XCTFail("Unsafe focus authorized") }
            var router = HIDInputRouter(rules: [first, fallback], focusResolver: { _ in role })
            let reports = router.process(route: .keyboard, device: 1, usage: 8, value: 1,
                context: HIDApplicationContext(bundle: "org.mozilla.firefox", processID: 42))
            XCTAssertEqual(reports, [.keyboard(.init(keys: [8]))])
        }
    }

    func testLatencyHistogramBoundsAndOverflowBucket() {
        var distribution = LatencyDistribution()
        XCTAssertNil(distribution.percentileUpperBound(0.95))
        for _ in 0..<95 { distribution.record(400_000) }
        for _ in 0..<4 { distribution.record(8_100_000) }
        distribution.record(1_500_000_000)
        XCTAssertEqual(distribution.count, 100)
        XCTAssertEqual(distribution.percentileUpperBound(0.95), 500_000)
        XCTAssertEqual(distribution.percentileUpperBound(0.99), 12_000_000)
        XCTAssertEqual(distribution.percentileUpperBound(1), 1_500_000_000)
        XCTAssertEqual(distribution.overBudget, 1)
        XCTAssertNil(distribution.percentileUpperBound(.nan))
    }

    func testLaunchReservationsAreBoundedSingleUseAndCancellable() {
        let queue = ActionLaunchQueue(label: "test.action-launch", capacity: 2)
        let epoch = ActionEpoch()
        let ticket = epoch.capture()
        let first = queue.reserve()!
        var abandoned = queue.reserve()
        XCTAssertNotNil(abandoned)
        XCTAssertNil(queue.reserve())
        abandoned = nil
        let second = queue.reserve()!
        XCTAssertNil(queue.reserve())
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        XCTAssertTrue(first.start {
            entered.signal()
            _ = release.wait(timeout: .now() + 2)
        })
        XCTAssertFalse(first.start { XCTFail("reservation used twice") })
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        XCTAssertTrue(second.start {
            XCTAssertFalse(epoch.isCurrent(ticket))
            finished.signal()
        })
        epoch.invalidate()
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 1), .success)
        XCTAssertTrue(epoch.isCurrent(epoch.capture()))
    }

    private func fixture(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("maccer-rule-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    func testStableSnapshotRejectsSymlinkWritableAndReplacedPath() throws {
        try fixture { root in
            let rules = root.appendingPathComponent("rules.json")
            let link = root.appendingPathComponent("link")
            let content = Data(repeating: 65, count: 150000)
            try content.write(to: rules)
            XCTAssertEqual(try StableRuleSnapshot.read(path: rules.path, owner: getuid()), content)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: rules)
            XCTAssertThrowsError(try StableRuleSnapshot.read(path: link.path, owner: getuid()))
            XCTAssertEqual(chmod(rules.path, 0o666), 0)
            XCTAssertThrowsError(try StableRuleSnapshot.read(path: rules.path, owner: getuid()))
            XCTAssertEqual(chmod(rules.path, 0o600), 0)
            var replaced = false
            XCTAssertThrowsError(try StableRuleSnapshot.read(path: rules.path, owner: getuid(), afterChunk: {
                guard !replaced else { return }
                replaced = true
                try? content.write(to: rules, options: .atomic)
            }))
            XCTAssertTrue(replaced)
        }
    }

    func testStableSnapshotRejectsSameSizeInPlaceMutation() throws {
        try fixture { root in
            let rules = root.appendingPathComponent("rules.json")
            try Data(repeating: 65, count: 150000).write(to: rules)
            var changed = false
            XCTAssertThrowsError(try StableRuleSnapshot.read(path: rules.path, owner: getuid(), afterChunk: {
                guard !changed else { return }
                changed = true
                usleep(2000)
                if let handle = try? FileHandle(forWritingTo: rules) {
                    handle.seek(toFileOffset: 100000)
                    handle.write(Data([66]))
                    try? handle.close()
                }
            }))
            XCTAssertTrue(changed)
        }
    }

    func testLiteralPatternFastPathMatchesICUIncludingNewlines() throws {
        let patterns = ["^org\\.mozilla\\.firefox$", "^com[.]apple[.]Terminal$", "^com\\.microsoft\\.rdc\\.",
                        "^foo.*bar$", "^foo-bar$", "^foo\\$", "unanchored", "^é$", "^abc$"]
        let values = ["org.mozilla.firefox", "org.mozilla.firefox\n", "org.mozilla.firefox.beta",
                      "com.apple.Terminal", "com.microsoft.rdc.fixture", "com.microsoft.rdc",
                      "foo-bar", "foo$","xxunanchoredxx", "é", "e\u{301}", "abc\r\n", "", "ABC"]
        let input = Stroke(code: 0)
        for pattern in patterns {
            let regex = try NSRegularExpression(pattern: pattern)
            var rule = RemapRule(title: "fixture", input: input, actions: [Action(stroke: Stroke(code: 11))])
            rule.conditions = [Condition(type: "frontmost_application_if", bundles: [pattern])]
            let compiled = CompiledRule(rule)
            for value in values {
                let expected = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
                XCTAssertEqual(compiled.matches(input, bundle: value, path: "", variable: { _ in "0" }), expected)
            }
        }
    }

    func testInvalidNegativeRegexShadowsRatherThanAuthorizesFallback() {
        let input = Stroke(code: 0)
        var invalid = RemapRule(title: "Invalid", input: input, actions: [Action(stroke: Stroke(code: 11))])
        invalid.conditions = [Condition(type: "frontmost_application_unless", bundles: ["["])]
        let fallback = RemapRule(title: "Fallback", input: input, actions: [Action(stroke: Stroke(code: 8))])
        XCTAssertFalse(CompiledRule(invalid).matches(input, bundle: "fixture", path: "", variable: { _ in "0" }))
        if case .unavailable = OrderedRuleMatcher([invalid, fallback]).resolve(input, bundle: "fixture", path: "", variable: { _ in "0" }) {} else {
            XCTFail("invalid exclusion exposed later rule")
        }
        var router = HIDInputRouter(rules: [invalid, fallback])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 4, value: 1, context: .init(bundle: "fixture")),
                       [.keyboard(.init(keys: [4]))])
    }

    func testAuthorizedDeviceBoundaryRejectsForeignAndRemovedInput() {
        let context = HIDApplicationContext(bundle: "fixture")
        var router = HIDInputRouter(rules: [], authorizedDevices: [1, 2])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 4, value: 1, context: context),
                       [.keyboard(.init(keys: [4]))])
        XCTAssertTrue(router.process(route: .keyboard, device: 3, usage: 5, value: 1, context: context).isEmpty)
        XCTAssertTrue(router.failed)
        XCTAssertEqual(router.terminate(), [.auxiliary(.pointer(.init())), .keyboard(.init()),
                                           .auxiliary(.consumer([])), .auxiliary(.system([]))])
        router = HIDInputRouter(rules: [], authorizedDevices: [1, 2])
        _ = router.removeDevice(1)
        XCTAssertTrue(router.failed)
        XCTAssertTrue(router.process(route: .keyboard, device: 1, usage: 4, value: 1, context: context).isEmpty)
    }

    func testCapsChangeAndDisableReleaseMappedKeyBeforeRestore() {
        let rule = RemapRule(title: "Ctrl+A", input: Stroke(code: 0, modifiers: Modifiers.control),
                            actions: [Action(stroke: Stroke(code: 0, modifiers: Modifiers.command))])
        let app = HIDApplicationContext(bundle: "fixture")
        let caps = HIDApplicationContext(bundle: "fixture", capsLock: true)
        var engine = HIDKeyboardEngine(rules: [rule])
        _ = engine.process(usage: 224, down: true, context: app, device: 1)
        _ = engine.process(usage: 4, down: true, context: app, device: 2)
        XCTAssertEqual(engine.advance(context: caps), [.init(modifiers: 8), .init(modifiers: 1)])
        XCTAssertTrue(engine.process(usage: 4, down: false, context: caps, device: 2).isEmpty)
        _ = engine.process(usage: 4, down: true, context: app, device: 2)
        engine.enabled = false
        XCTAssertEqual(engine.advance(context: app), [.init(modifiers: 8), .init(modifiers: 1)])
    }
}
