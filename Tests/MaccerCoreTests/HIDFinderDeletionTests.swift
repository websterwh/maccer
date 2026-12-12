import Darwin
import Foundation
import XCTest
@testable import MaccerCore
@testable import MaccerUserActions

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
        for role in ["0", "", "AXUnknown", "AXTextField", "AXTextEditable", "AXSecureTextField", "AXComboBox", "AXSearchField", "AX", "AXOutline\n"] {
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

    func testLiveTransactionRefusesBeforeStagingWithoutIdentityBoundRemoval() throws {
        try fixture { root in
            let item = root.appendingPathComponent("sentinel")
            try Data([42]).write(to: item)
            XCTAssertThrowsError(try FinderDeletionTransaction(selection: [item]))
            XCTAssertEqual(try Data(contentsOf: item), Data([42]))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["sentinel"])
        }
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
    private func inode(_ url: URL) -> ino_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_ino : nil
    }
    /// Disposable fixture rewrite that deliberately defeats only size+mtime
    /// comparison, while retaining the original inode and exact mtime.
    private func rewriteRestoringMTime(_ replacement: String, at url: URL) throws {
        var before = stat(), after = stat()
        guard lstat(url.path, &before) == 0,
              replacement.utf8.count == before.st_size else {
            throw CocoaError(.fileReadUnknown)
        }
        let times = [before.st_atimespec, before.st_mtimespec]
        usleep(20_000) // APFS ctime samples must be independently observable.
        try write(replacement, url)
        let restored = times.withUnsafeBufferPointer {
            utimensat(AT_FDCWD, url.path, $0.baseAddress, 0)
        }
        guard restored == 0, lstat(url.path, &after) == 0,
              before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec != after.st_ctimespec.tv_sec ||
                before.st_ctimespec.tv_nsec != after.st_ctimespec.tv_nsec else {
            throw CocoaError(.fileReadUnknown)
        }
    }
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
            let transaction = try FinderDeletionTransaction(fixtureSelection: [selected, second])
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
            XCTAssertThrowsError(try FinderDeletionTransaction(fixtureSelection: [root], home: root))
            XCTAssertThrowsError(try FinderDeletionTransaction(fixtureSelection: [item, item]))
            XCTAssertThrowsError(try FinderDeletionTransaction(fixtureSelection: [root, item]))
            let link = root.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: item)
            XCTAssertThrowsError(try FinderDeletionTransaction(fixtureSelection: [link]))
            let transaction = try FinderDeletionTransaction(fixtureSelection: [item])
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
            let transaction = try FinderDeletionTransaction(fixtureSelection: [item])
            let moved = root.appendingPathComponent("renamed-parent")
            try FileManager.default.moveItem(at: folder, to: moved)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try write("replacement", item)
            XCTAssertFalse(transaction.stillMatchesSelection([item]))
            XCTAssertFalse(transaction.execute { true }.completed)
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "replacement")
            XCTAssertEqual(try String(contentsOf: moved.appendingPathComponent("item"), encoding: .utf8), "original")

            let cancelled = try FinderDeletionTransaction(fixtureSelection: [item])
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
            let transaction = try FinderDeletionTransaction(fixtureSelection: [item])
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
            let transaction = try FinderDeletionTransaction(fixtureSelection: [item])
            let result = transaction.execute(preStageAuthorized: { false }) { true }
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "original")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testFreshPrePurgeDenialRestoresEveryStagedItem() throws {
        try fixture { root in
            let first = root.appendingPathComponent("first")
            let second = root.appendingPathComponent("second")
            try write("one", first)
            try write("two", second)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [first, second])
            var reauthorized = false
            let result = transaction.execute(preStageAuthorized: { true }, prePurgeAuthorized: {
                XCTAssertFalse(self.exists(first))
                XCTAssertFalse(self.exists(second))
                XCTAssertEqual(self.stages(root).count, 2)
                reauthorized = true
                return false
            }) { true }
            XCTAssertTrue(reauthorized)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertTrue(result.recoveryDirectories.isEmpty)
            XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "one")
            XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "two")
            XCTAssertTrue(self.stages(root).isEmpty)
        }
    }

    func testStagedSubtreeMutationAbortsBeforeAnyPurge() throws {
        try fixture { root in
            let dir = root.appendingPathComponent("selected", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let item = dir.appendingPathComponent("original")
            try write("original", item)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [dir])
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

    func testCancellationDuringDirectoryEnumerationKeepsAllFixtureFiles() throws {
        try fixture { root in
            let directory = root.appendingPathComponent("selected", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            for index in 0..<120 {
                try write("contents \(index)", directory.appendingPathComponent(String(format: "entry-%03d", index)))
            }
            let transaction = try FinderDeletionTransaction(fixtureSelection: [directory])
            var checks = 0
            let result = transaction.execute {
                checks += 1
                // The cancellation happens before a large enumeration ends,
                // even when its current directory has not changed.
                return checks < 40
            }
            XCTAssertGreaterThanOrEqual(checks, 40)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertTrue(stages(root).isEmpty)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 120)
        }
    }

    func testCancellationAtFinalPreUnlinkCheckpointRestoresStagedFile() throws {
        try fixture { root in
            let file = root.appendingPathComponent("selected")
            try write("original", file)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [file])
            var stagedChecks = 0
            let result = transaction.execute {
                if !self.stages(root).isEmpty {
                    stagedChecks += 1
                    // A single-file purge reaches two final permission
                    // checkpoints after comparing the staged inode.
                    if stagedChecks == 7 { return false }
                }
                return true
            }
            XCTAssertGreaterThanOrEqual(stagedChecks, 7)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testReplacementAtFinalPreUnlinkCheckpointIsNeverPurged() throws {
        try fixture { root in
            let file = root.appendingPathComponent("selected")
            let saved = root.appendingPathComponent("original saved outside staging")
            try write("original", file)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [file])
            var stagedChecks = 0
            var changed = false
            let result = transaction.execute {
                if let stage = self.stages(root).first {
                    stagedChecks += 1
                    if stagedChecks == 7 {
                        let staged = stage.appendingPathComponent("selected")
                        do {
                            try FileManager.default.moveItem(at: staged, to: saved)
                            try self.write("replacement", staged)
                            changed = true
                        } catch { return false }
                    }
                }
                return true
            }
            XCTAssertTrue(changed)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "original")
            XCTAssertFalse(exists(file), "Never place an unpinned replacement at the original selection URL")
            XCTAssertEqual(result.recoveryDirectories.count, 1)
            XCTAssertEqual(try String(contentsOf: result.recoveryDirectories[0]
                .appendingPathComponent("selected"), encoding: .utf8), "replacement")
            XCTAssertEqual(stages(root).count, 1, "Uncertain staged data must remain for manual recovery")
        }
    }

    func testPrivateStagePermissionBroadeningAbortsBeforePurge() throws {
        try fixture { root in
            let selected = root.appendingPathComponent("selected")
            try write("original", selected)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [selected])
            var broadened = false
            let result = transaction.execute {
                if !broadened, let stage = self.stages(root).first {
                    broadened = chmod(stage.path, 0o755) == 0
                }
                return true
            }
            XCTAssertTrue(broadened)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertFalse(exists(selected))
            XCTAssertEqual(result.recoveryDirectories.count, 1)
            XCTAssertEqual(try String(contentsOf: result.recoveryDirectories[0]
                .appendingPathComponent("selected"), encoding: .utf8), "original")
        }
    }

    func testSameInodeEditedAfterScanIsPreservedByRollback() throws {
        try fixture { root in
            let item = root.appendingPathComponent("selected")
            try write("initial", item)
            let before = try XCTUnwrap(inode(item))
            let transaction = try FinderDeletionTransaction(fixtureSelection: [item])
            var edited = false
            let result = transaction.execute(preStageAuthorized: {
                do {
                    try self.write("changed while still the selected inode", item)
                    edited = true
                    return true
                } catch { return false }
            }) { true }
            XCTAssertTrue(edited)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(inode(item), before, "The fixture must edit bytes in the pinned inode")
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8),
                           "changed while still the selected inode")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testSameSizeSameMTimeEditBeforeStagingIsRejectedByCtime() throws {
        try fixture { root in
            let item = root.appendingPathComponent("selected")
            try write("alpha", item)
            let pinned = try XCTUnwrap(inode(item))
            let transaction = try FinderDeletionTransaction(fixtureSelection: [item])
            var changed = false
            let result = transaction.execute(preStageAuthorized: {
                do {
                    try self.rewriteRestoringMTime("bravo", at: item)
                    changed = true
                    return true
                } catch { return false }
            }) { true }
            XCTAssertTrue(changed)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(inode(item), pinned)
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "bravo")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testSameSizeSameMTimeEditAfterStagingIsRejectedByCtime() throws {
        try fixture { root in
            let item = root.appendingPathComponent("selected")
            try write("alpha", item)
            let pinned = try XCTUnwrap(inode(item))
            let transaction = try FinderDeletionTransaction(fixtureSelection: [item])
            var changed = false
            let result = transaction.execute {
                if !changed, let stage = self.stages(root).first {
                    do {
                        try self.rewriteRestoringMTime("bravo", at: stage.appendingPathComponent("selected"))
                        changed = true
                    } catch { return false }
                }
                return true
            }
            XCTAssertTrue(changed)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(inode(item), pinned)
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "bravo")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testSameSizeSameMTimeEditNestedInStagedDirectoryIsRejectedByCtime() throws {
        try fixture { root in
            let directory = root.appendingPathComponent("selected", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let child = directory.appendingPathComponent("child")
            try write("alpha", child)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [directory])
            var changed = false
            let result = transaction.execute {
                if !changed, let stage = self.stages(root).first {
                    do {
                        try self.rewriteRestoringMTime(
                            "bravo", at: stage.appendingPathComponent("selected/child"))
                        changed = true
                    } catch { return false }
                }
                return true
            }
            XCTAssertTrue(changed)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: child, encoding: .utf8), "bravo")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testSameInodeEditedImmediatelyBeforeUnlinkIsNotDeleted() throws {
        try fixture { root in
            let item = root.appendingPathComponent("selected")
            try write("initial", item)
            let before = try XCTUnwrap(inode(item))
            let transaction = try FinderDeletionTransaction(fixtureSelection: [item])
            var stagedChecks = 0
            var edited = false
            let result = transaction.execute {
                if let stage = self.stages(root).first {
                    stagedChecks += 1
                    if stagedChecks == 7 {
                        do {
                            try self.write("edited on the same inode immediately before unlink",
                                           stage.appendingPathComponent("selected"))
                            edited = true
                        } catch { return false }
                    }
                }
                return true
            }
            XCTAssertTrue(edited)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(inode(item), before, "The staged file must retain its original inode")
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8),
                           "edited on the same inode immediately before unlink")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testPartialPurgeCancellationRollsBackSurvivingFixtureChildren() throws {
        try fixture { root in
            let directory = root.appendingPathComponent("selected", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            for name in ["a", "b", "c"] {
                try write(name, directory.appendingPathComponent(name))
            }
            let transaction = try FinderDeletionTransaction(fixtureSelection: [directory])
            var cancelled = false
            let result = transaction.execute {
                if let stage = self.stages(root).first {
                    let staged = stage.appendingPathComponent("selected", isDirectory: true)
                    if !self.exists(staged.appendingPathComponent("a")) &&
                       self.exists(staged.appendingPathComponent("b")) {
                        cancelled = true
                        return false
                    }
                }
                return true
            }
            XCTAssertTrue(cancelled)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("b"), encoding: .utf8), "b")
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("c"), encoding: .utf8), "c")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testSymlinkIntroducedAfterScanCannotRedirectFixturePurge() throws {
        try fixture { root in
            let directory = root.appendingPathComponent("selected", isDirectory: true)
            let protected = root.appendingPathComponent("unselected")
            try write("keep", protected)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let child = directory.appendingPathComponent("child")
            try write("initial", child)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [directory])
            let result = transaction.execute(preStageAuthorized: {
                do {
                    try FileManager.default.removeItem(at: child)
                    try FileManager.default.createSymbolicLink(at: child, withDestinationURL: protected)
                    return true
                } catch { return false }
            }) { true }
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: protected, encoding: .utf8), "keep")
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: child.path), protected.path)
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testParentReplacementAfterScanRejectsStalePinnedDirectory() throws {
        try fixture { root in
            let parent = root.appendingPathComponent("parent", isDirectory: true)
            let renamed = root.appendingPathComponent("original parent", isDirectory: true)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            let item = parent.appendingPathComponent("selected")
            try write("original", item)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [item])
            let result = transaction.execute(preStageAuthorized: {
                do {
                    try FileManager.default.moveItem(at: parent, to: renamed)
                    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
                    try self.write("replacement", item)
                    return true
                } catch { return false }
            }) { true }
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "replacement")
            XCTAssertEqual(try String(contentsOf: renamed.appendingPathComponent("selected"), encoding: .utf8), "original")
            XCTAssertTrue(stages(parent).isEmpty)
            XCTAssertTrue(stages(renamed).isEmpty)
        }
    }

    func testParentRenamedAfterStagingAbortsBeforePurge() throws {
        try fixture { root in
            let parent = root.appendingPathComponent("parent", isDirectory: true)
            let moved = root.appendingPathComponent("moved-parent", isDirectory: true)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            let selected = parent.appendingPathComponent("selected")
            try write("pinned original", selected)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [selected])
            var stagedChecks = 0
            var renamed = false
            let result = transaction.execute {
                if !self.stages(parent).isEmpty && !renamed {
                    stagedChecks += 1
                    if stagedChecks == 3 {
                        do {
                            try FileManager.default.moveItem(at: parent, to: moved)
                            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
                            try self.write("unrelated replacement", selected)
                            renamed = true
                        } catch { return false }
                    }
                }
                return true
            }
            XCTAssertTrue(renamed)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: selected, encoding: .utf8), "unrelated replacement")
            XCTAssertEqual(try String(contentsOf: moved.appendingPathComponent("selected"), encoding: .utf8),
                           "pinned original")
            XCTAssertTrue(stages(parent).isEmpty)
            XCTAssertTrue(stages(moved).isEmpty)
        }
    }

    func testParentReplacedDuringPartialPurgeStopsFurtherUnlinks() throws {
        try fixture { root in
            let parent = root.appendingPathComponent("parent", isDirectory: true)
            let relocated = root.appendingPathComponent("parent-relocated", isDirectory: true)
            let selected = parent.appendingPathComponent("selected", isDirectory: true)
            try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
            for name in ["a", "b", "c"] { try write(name, selected.appendingPathComponent(name)) }
            let transaction = try FinderDeletionTransaction(fixtureSelection: [selected])
            var moved = false
            let result = transaction.execute {
                if !moved, let stage = self.stages(parent).first {
                    let staged = stage.appendingPathComponent("selected", isDirectory: true)
                    if !self.exists(staged.appendingPathComponent("a")) &&
                       self.exists(staged.appendingPathComponent("b")) {
                        do {
                            try FileManager.default.moveItem(at: parent, to: relocated)
                            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
                            try self.write("unselected arrival", parent.appendingPathComponent("keep"))
                            moved = true
                        } catch { return false }
                    }
                }
                return true
            }
            XCTAssertTrue(moved)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: parent.appendingPathComponent("keep"), encoding: .utf8),
                           "unselected arrival")
            let restored = relocated.appendingPathComponent("selected", isDirectory: true)
            XCTAssertEqual(try String(contentsOf: restored.appendingPathComponent("b"), encoding: .utf8), "b")
            XCTAssertEqual(try String(contentsOf: restored.appendingPathComponent("c"), encoding: .utf8), "c")
            XCTAssertTrue(stages(parent).isEmpty)
            XCTAssertTrue(stages(relocated).isEmpty)
        }
    }

    func testCancellationAfterFirstOfTwoStagesRollsBothBack() throws {
        try fixture { root in
            let a = root.appendingPathComponent("a")
            let b = root.appendingPathComponent("b")
            try write("original a", a)
            try write("original b", b)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [a, b])
            var cancelled = false
            let result = transaction.execute {
                if self.stages(root).count == 1 && !self.exists(a) && self.exists(b) {
                    cancelled = true
                    return false
                }
                return true
            }
            XCTAssertTrue(cancelled)
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "original a")
            XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "original b")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testDirectoryDepthLimitRejectsBeforeStaging() throws {
        try fixture { root in
            let selected = root.appendingPathComponent("selected", isDirectory: true)
            try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
            var current = selected
            for _ in 0..<66 {
                current.appendPathComponent("d", isDirectory: true)
                try FileManager.default.createDirectory(at: current, withIntermediateDirectories: false)
            }
            let last = current.appendingPathComponent("leaf")
            try write("safe", last)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [selected])
            let result = transaction.execute { true }
            XCTAssertFalse(result.completed)
            XCTAssertEqual(result.removed, 0)
            XCTAssertEqual(try String(contentsOf: last, encoding: .utf8), "safe")
            XCTAssertTrue(stages(root).isEmpty)
        }
    }

    func testOnlyOneConcurrentExecutionCanConsumeTransaction() throws {
        try fixture { root in
            let item = root.appendingPathComponent("selected")
            try write("fixture", item)
            let transaction = try FinderDeletionTransaction(fixtureSelection: [item])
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
                XCTAssertThrowsError(try FinderDeletionTransaction(fixtureSelection: [caseAlias], home: home))
            }
            XCTAssertThrowsError(try FinderDeletionTransaction(fixtureSelection: [root], home: home))
            let item = root.appendingPathComponent("original")
            let alias = root.appendingPathComponent("hardlink")
            try write("fixture", item)
            try FileManager.default.linkItem(at: item, to: alias)
            XCTAssertThrowsError(try FinderDeletionTransaction(fixtureSelection: [item, alias], home: home))
            XCTAssertEqual(try String(contentsOf: item, encoding: .utf8), "fixture")
        }
    }

}
