import Foundation
import XCTest
@testable import MaccerCore

final class ActionAdmissionTests: XCTestCase {
    func testCancellationNeverAllowsOverlappingRollback() throws {
        let gate = ActionAdmission()
        let native = UUID(), hid = UUID()
        let first = try XCTUnwrap(gate.begin(owner: native))
        XCTAssertTrue(gate.isCurrent(first))
        XCTAssertNil(gate.begin(owner: hid))
        gate.cancel(owner: hid)
        XCTAssertTrue(gate.isCurrent(first))
        gate.cancel(owner: native)
        XCTAssertFalse(gate.isCurrent(first))
        XCTAssertNil(gate.begin(owner: hid))
        gate.finish(first)
        let second = try XCTUnwrap(gate.begin(owner: hid))
        gate.finish(first)
        gate.cancel(owner: native)
        XCTAssertTrue(gate.isCurrent(second))
        gate.finish(second)
        XCTAssertFalse(gate.isCurrent(second))
    }

    func testOnlyOneRacingOwnerIsAdmitted() {
        let gate = ActionAdmission()
        let lock = NSLock()
        var admitted: [UUID] = []
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            if let id = gate.begin(owner: UUID()) {
                lock.lock(); admitted.append(id); lock.unlock()
            }
        }
        XCTAssertEqual(admitted.count, 1)
        admitted.forEach { gate.finish($0) }
    }

    private func finderRule() -> RemapRule {
        var r = RemapRule(title: "Guarded fixture", input: Stroke(code: 117, modifiers: Modifiers.shift),
                          actions: [Action(kind: "shell", value: HIDFinderDeletionPolicy.importedCommand, repeats: false)])
        r.conditions = [
            Condition(type: "frontmost_application_if", bundles: [#"^com\.apple\.finder$"#]),
            Condition(type: "variable_unless", name: HIDUserActionPolicy.focusVariable, value: "0"),
            Condition(type: "variable_unless", name: HIDUserActionPolicy.focusVariable, value: ""),
            Condition(type: "focused_nontext")
        ]
        return r
    }

    func testNativeGuardedSelectionCannotUseEarlierCachedRole() {
        let deletion = finderRule()
        XCTAssertTrue(HIDFinderDeletionPolicy.supports(deletion))
        var earlier = RemapRule(title: "Earlier", input: deletion.input, actions: [Action(stroke: Stroke(code: 0))])
        earlier.conditions = [Condition(type: "variable_if", name: HIDUserActionPolicy.focusVariable, value: "AXButton")]
        let fallback = RemapRule(title: "Fallback", input: deletion.input, actions: [Action(stroke: Stroke(code: 51))])
        let matcher = OrderedRuleMatcher([earlier, deletion, fallback])
        var guards = 0
        let denied = matcher.resolve(deletion.input, bundle: "com.apple.finder", path: "", guardedFocus: { r in
            XCTAssertEqual(r.id, deletion.id)
            guards += 1
            return nil
        }, variable: { _ in "AXOutline" })
        if case .unavailable = denied {} else { XCTFail("selection authority failure must shadow fallback") }
        XCTAssertEqual(guards, 1)
        let accepted = matcher.resolve(deletion.input, bundle: "com.apple.finder", path: "", guardedFocus: { _ in "AXOutline" },
                                       variable: { _ in "AXOutline" })
        if case .matched(let r) = accepted { XCTAssertEqual(r.id, deletion.id) } else { XCTFail("guarded rule should match") }
        let browser = matcher.resolve(deletion.input, bundle: "org.mozilla.firefox", path: "", guardedFocus: { _ in
            XCTFail("must not query Finder from another application"); return nil
        }, variable: { _ in "AXOutline" })
        if case .matched(let r) = browser { XCTAssertEqual(r.id, fallback.id) } else { XCTFail("expected browser fallback") }
    }

    func testFinderFocusProofBindsEveryPhysicalRequestField() {
        let rule = finderRule()
        let context = HIDApplicationContext(bundle: "com.apple.finder", path: "/Finder.app", processID: 42)
        let input = Stroke(code: 117, modifiers: Modifiers.shift, sides: 2)
        let proof = HIDUserActionRequest(ruleID: rule.id, context: context, issuedAt: 1, input: input, deviceID: 7, purpose: .focus)
        func request(id: UUID = rule.id, app: HIDApplicationContext = context, time: TimeInterval = 1,
                     stroke: Stroke = input, device: UInt64 = 7,
                     purpose: HIDUserActionRequest.Purpose = .finderDeletion) -> HIDUserActionRequest {
            HIDUserActionRequest(ruleID: id, context: app, issuedAt: time, input: stroke, deviceID: device, purpose: purpose)
        }
        XCTAssertTrue(proof.isFinderFocusProof(for: request()))
        XCTAssertFalse(proof.isFinderFocusProof(for: request(id: UUID())))
        XCTAssertFalse(proof.isFinderFocusProof(for: request(time: 1.001)))
        XCTAssertFalse(proof.isFinderFocusProof(for: request(device: 8)))
        XCTAssertFalse(proof.isFinderFocusProof(for: request(stroke: Stroke(code: 51, modifiers: Modifiers.shift, sides: 2))))
        XCTAssertFalse(proof.isFinderFocusProof(for: request(app: .init(bundle: context.bundle, path: context.path, processID: 43))))
        XCTAssertFalse(proof.isFinderFocusProof(for: request(app: .init(bundle: context.bundle, path: "/other", processID: 42))))
        XCTAssertFalse(proof.isFinderFocusProof(for: request(purpose: .action)))
        XCTAssertFalse(request().isFinderFocusProof(for: proof))
    }
}
