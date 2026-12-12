import Darwin
import Foundation
import XCTest
@testable import MaccerCore
import MaccerUserActions

final class HIDFinderDeletionTests: XCTestCase {
    private func rule(_ code: UInt16 = 117) -> RemapRule {
        var rule = RemapRule(title: "Delete fixture", input: Stroke(code: code, modifiers: Modifiers.shift),
                             actions: [Action(kind: "shell", value: HIDFinderDeletionPolicy.importedCommand, repeats: false)])
        rule.conditions = [
            Condition(type: "frontmost_application_if", bundles: ["^com\\.apple\\.finder$"]),
            Condition(type: "variable_unless", name: HIDUserActionPolicy.focusVariable, value: "0"),
            Condition(type: "variable_unless", name: HIDUserActionPolicy.focusVariable, value: ""),
            Condition(type: "focused_nontext")
        ]
        return rule
    }

    func testExactRuleOnlyAndSeparateActionChannel() {
        let r = rule()
        let context = HIDApplicationContext(bundle: "com.apple.finder", path: "/System/Library/CoreServices/Finder.app", processID: 99)
        XCTAssertTrue(HIDFinderDeletionPolicy.supports(r))
        XCTAssertTrue(HIDFinderDeletionPolicy.supports(rule(51)))
        XCTAssertFalse(HIDUserActionPolicy.supports(r))
        var changed = r
        changed.actions[0].value += "; echo changed"
        XCTAssertFalse(HIDFinderDeletionPolicy.supports(changed))
        changed = r; changed.conditions.removeLast()
        XCTAssertFalse(HIDFinderDeletionPolicy.supports(changed))
        changed.conditions = [r.conditions[0]]
        XCTAssertFalse(HIDUserActionPolicy.supports(changed), "Removing safeguards must never grant generic shell execution")
        changed = r; changed.optional = Modifiers.command
        XCTAssertFalse(HIDFinderDeletionPolicy.supports(changed))
        let policy = HIDUserActionPolicy(rules: [r])
        let request = HIDUserActionRequest(ruleID: r.id, context: context, issuedAt: 1, input: Stroke(code: 117, modifiers: Modifiers.shift, sides: 2), deviceID: 1, purpose: .finderDeletion)
        XCTAssertTrue(policy.authorizeFinderDeletion(request, current: context, focusRole: "AXOutline", now: 1.01))
        XCTAssertNil(policy.authorize(request, current: context, now: 1.01))
        for role in ["0", "", "AXUnknown", "AXTextField", "AXTextEditable"] {
            XCTAssertFalse(policy.authorizeFinderDeletion(request, current: context, focusRole: role, now: 1.01))
        }
        XCTAssertFalse(policy.authorizeFinderDeletion(request, current: context, focusRole: nil, now: 1.01))
        XCTAssertFalse(policy.authorizeFinderDeletion(request, current: context, focusRole: "AXOutline", now: 1.2))
        let restarted = HIDApplicationContext(bundle: context.bundle, path: context.path, processID: 100)
        XCTAssertFalse(policy.authorizeFinderDeletion(request, current: restarted, focusRole: "AXOutline", now: 1.01))
        XCTAssertFalse(HIDUserActionPolicy(rules: [r, r]).authorizeFinderDeletion(request, current: context, focusRole: "AXOutline", now: 1.01))
        var router = HIDInputRouter(rules: [r], allowUserActions: true, allowFinderDeletion: true, focusResolver: { _ in "AXOutline" })
        _ = router.process(route: .keyboard, device: 1, usage: 225, value: 1, context: context, now: 1)
        let reports = router.process(route: .keyboard, device: 1, usage: 76, value: 1, context: context, now: 1.01)
        XCTAssertEqual(reports, [.userAction(HIDUserActionRequest(ruleID: r.id, context: context, issuedAt: 1.01, input: Stroke(code: 117, modifiers: Modifiers.shift, sides: 2), deviceID: 1, purpose: .finderDeletion))])
        XCTAssertTrue(router.process(route: .keyboard, device: 1, usage: 76, value: 1, context: context, now: 1.02).isEmpty)
        _ = router.process(route: .keyboard, device: 1, usage: 76, value: 0, context: context, now: 1.03)
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 225, value: 0, context: context, now: 1.04), [.keyboard(.init())])
    }

    private func fixture(_ body: (URL) throws -> Void) throws {
        guard getuid() != 0 else { throw XCTSkip("GUI deletion code is deliberately disabled under root") }
        // Foundation intentionally preserves macOS's /var alias in some
        // URL operations. The production transaction rejects symlink
        // ancestors, so fixtures use their actual absolute directory.
        guard let real = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw CocoaError(.fileReadUnknown) }
        defer { free(real) }
        let directory = URL(fileURLWithPath: String(cString: real), isDirectory: true)
            .appendingPathComponent("MaccerDeletionFixture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    private func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private func stages(_ parent: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil))?
            .filter { $0.lastPathComponent.hasPrefix(".maccer-delete-") } ?? []
    }

    func testFixtureOnlyDeletionPreservesUnselectedAndSymlinkTarget() throws {
        try fixture { root in
            let selected = root.appendingPathComponent("selected", isDirectory: true)
            let keep = root.appendingPathComponent("unselected")
            try write("keep", keep)
            try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
            try write("child", selected.appendingPathComponent("line\nbreak"))
            try FileManager.default.createSymbolicLink(at: selected.appendingPathComponent("link"), withDestinationURL: keep)
            let second = root.appendingPathComponent("second file")
            try write("delete", second)
            let transaction = try FinderDeletionTransaction(selection: [selected, second])
            XCTAssertTrue(transaction.stillMatchesSelection([second, selected]))
            let result = transaction.execute { true }
            XCTAssertTrue(result.completed)
            XCTAssertEqual(result.removed, 2)
            XCTAssertFalse(exists(selected)); XCTAssertFalse(exists(second))
            XCTAssertEqual(try String(contentsOf: keep, encoding: .utf8), "keep")
            XCTAssertTrue(stages(root).isEmpty)
            XCTAssertFalse(transaction.execute { true }.completed, "One-shot transaction")
        }
    }

    func testRejectedPathsAndReplacementNeverDeleteOtherInode() throws {
        try fixture { root in
            let item = root.appendingPathComponent("item")
            try write("original", item)
            XCTAssertThrowsError(try FinderDeletionTransaction(selection: [root], home: root))
            XCTAssertThrowsError(try FinderDeletionTransaction(selection: [item, item]))
            XCTAssertThrowsError(try FinderDeletionTransaction(selection: [root, item]))
            let link = root.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: item)
            XCTAssertThrowsError(try FinderDeletionTransaction(selection: [link]))
            let transaction = try FinderDeletionTransaction(selection: [item])
            let moved = root.appendingPathComponent("original renamed")
            try FileManager.default.moveItem(at: item, to: moved)
            try write("replacement", item)
            XCTAssertFalse(transaction.stillMatchesSelection([item]))
            XCTAssertFalse(transaction.execute { true }.completed)
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "replacement")
            XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "original")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testParentRenameAndCancellationRollback() throws {
        try fixture { root in
            let folder = root.appendingPathComponent("parent", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let item = folder.appendingPathComponent("item")
            try write("original", item)
            let transaction = try FinderDeletionTransaction(selection: [item])
            let moved = root.appendingPathComponent("renamed-parent")
            try FileManager.default.moveItem(at: folder, to: moved)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try write("replacement", item)
            XCTAssertFalse(transaction.stillMatchesSelection([item]))
            XCTAssertFalse(transaction.execute { true }.completed)
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "replacement")
            XCTAssertEqual(try String(contentsOf: moved.appendingPathComponent("item"), encoding: .utf8), "original")

            let cancelled = try FinderDeletionTransaction(selection: [item])
            let result = cancelled.execute { self.exists(item) }
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "replacement")
            XCTAssertTrue(stages(folder).isEmpty)
        }
    }

    func testRollbackNeverOverwritesNewFile() throws {
        try fixture { root in
            let item = root.appendingPathComponent("item")
            try write("original", item)
            let transaction = try FinderDeletionTransaction(selection: [item])
            var inserted = false
            let result = transaction.execute {
                if !self.exists(item) && !inserted {
                    try? self.write("new arrival", item)
                    inserted = true
                    return false
                }
                return !inserted
            }
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(result.recoveryDirectories.count, 1)
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "new arrival")
            XCTAssertEqual(try String(contentsOf: result.recoveryDirectories[0].appendingPathComponent("item"), encoding: .utf8), "original")
        }
    }
    func testSelectionRevocationAfterScanPreventsStaging() throws {
        try fixture { root in
            let item = root.appendingPathComponent("fixture filename")
            try write("original", item)
            let transaction = try FinderDeletionTransaction(selection: [item])
            let result = transaction.execute(preStageAuthorized: { false }) { true }
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "original")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testStagedSubtreeMutationAbortsBeforeAnyPurge() throws {
        try fixture { root in
            let dir = root.appendingPathComponent("selected", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let item = dir.appendingPathComponent("original")
            try write("original", item)
            let transaction = try FinderDeletionTransaction(selection: [dir])
            var inserted = false
            let result = transaction.execute {
                if !inserted, let stage = self.stages(root).first,
                   self.exists(stage.appendingPathComponent("selected/original")) {
                    inserted = true
                    try? self.write("new", stage.appendingPathComponent("selected/new"))
                }
                return true
            }
            XCTAssertTrue(inserted)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "original")
            XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("new"), encoding: .utf8), "new")
        }
    }

    func testOnlyOneConcurrentExecutionCanConsumeTransaction() throws {
        try fixture { root in
            let item = root.appendingPathComponent("selected")
            try write("fixture", item)
            let transaction = try FinderDeletionTransaction(selection: [item])
            let lock = NSLock()
            var results: [FinderDeletionTransaction.Result] = []
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                let result = transaction.execute { true }
                lock.lock(); results.append(result); lock.unlock()
            }
            XCTAssertEqual(results.filter(\.completed).count, 1)
            XCTAssertEqual(results.map(\.removed).reduce(0,+), 1)
            XCTAssertFalse(exists(item))
        }
    }

    func testFinderPriorityAndActualCapsCondition() {
        var first = rule()
        first.optional = Modifiers.caps
        let second = rule()
        let app = HIDApplicationContext(bundle: "com.apple.finder", path: "/System/Library/CoreServices/Finder.app", capsLock: true, processID: 99)
        let stroke = Stroke(code: 117, modifiers: Modifiers.shift | Modifiers.caps, sides: 2)
        let policy = HIDUserActionPolicy(rules: [first, second])
        let r1 = HIDUserActionRequest(ruleID: first.id, context: app, issuedAt: 1, input: stroke, deviceID: 1, purpose: .finderDeletion)
        let r2 = HIDUserActionRequest(ruleID: second.id, context: app, issuedAt: 1, input: stroke, deviceID: 1, purpose: .finderDeletion)
        XCTAssertTrue(policy.authorizeFinderDeletion(r1, current: app, focusRole: "AXOutline", now: 1.01))
        XCTAssertFalse(policy.authorizeFinderDeletion(r2, current: app, focusRole: "AXOutline", now: 1.01))
        let normal = HIDApplicationContext(bundle: app.bundle, path: app.path, processID: app.processID)
        XCTAssertFalse(policy.authorizeFinderDeletion(r1, current: normal, focusRole: "AXOutline", now: 1.01))
    }

    func testHomeIdentityAndHardLinkAliasesAreRejected() throws {
        try fixture { root in
            let home = root.appendingPathComponent("MockHome", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            let caseAlias = root.appendingPathComponent("mockhome", isDirectory: true)
            if self.exists(caseAlias) {
                XCTAssertThrowsError(try FinderDeletionTransaction(selection: [caseAlias], home: home))
            }
            XCTAssertThrowsError(try FinderDeletionTransaction(selection: [root], home: home))
            let item = root.appendingPathComponent("original")
            let alias = root.appendingPathComponent("hardlink")
            try write("fixture", item)
            try FileManager.default.linkItem(at: item, to: alias)
            XCTAssertThrowsError(try FinderDeletionTransaction(selection: [item, alias], home: home))
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "fixture")
        }
    }

}
