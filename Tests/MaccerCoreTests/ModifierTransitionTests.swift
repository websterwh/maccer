import XCTest
@testable import MaccerCore

final class ModifierTransitionTests: XCTestCase {
    func testControlToCommandAndRestore() {
        let control = Modifiers.control | 1
        let command = Modifiers.command | 8
        let steps = ModifierTransition.steps(from: control, to: command)
        XCTAssertEqual(steps.map(\.code), [59,55])
        XCTAssertEqual(steps.last?.flags, command)
        XCTAssertEqual(ModifierTransition.steps(from: command, to: control).last?.flags, control)
    }
    func testHyperShortcutPreservesCommand() {
        let command = Modifiers.command | 8
        let hyper = command | Modifiers.control | Modifiers.shift | Modifiers.option | 1 | 2 | 32
        let steps = ModifierTransition.steps(from: command, to: hyper)
        XCTAssertEqual(steps.map(\.code), [59,56,58])
        XCTAssertEqual(steps.last?.flags, hyper)
        XCTAssertEqual(ModifierTransition.steps(from: hyper, to: command).last?.flags, command)
    }
    func testGenericModifierPreservesPhysicalSide() {
        let right = Modifiers.command | 16
        XCTAssertEqual(ModifierTransition.normalized(Modifiers.command, preferring: right), right)
        XCTAssertTrue(ModifierTransition.steps(from: right, to: Modifiers.command).isEmpty)
    }
    func testCommandToFnAndRestore() {
        let source = Modifiers.command | 8 | 0x100
        let target = Modifiers.fn | 0x100
        let forward = ModifierTransition.steps(from: source, to: target)
        XCTAssertEqual(forward.map(\.code), [55, 63])
        XCTAssertEqual(forward.last?.flags, target)
        let reverse = ModifierTransition.steps(from: target, to: source)
        XCTAssertEqual(reverse.map(\.code), [63, 55])
        XCTAssertEqual(reverse.last?.flags, source)
    }
    func testFnOnlyAndFnControl() {
        let target = Modifiers.fn | Modifiers.control | 1
        XCTAssertEqual(ModifierTransition.steps(from: 0, to: Modifiers.fn).map(\.code), [63])
        XCTAssertEqual(ModifierTransition.steps(from: Modifiers.fn, to: 0).last?.flags, 0)
        XCTAssertEqual(ModifierTransition.steps(from: 0, to: target).last?.flags, target)
        XCTAssertEqual(ModifierTransition.steps(from: target, to: 0).last?.flags, 0)
        XCTAssertTrue(ModifierTransition.steps(from: target, to: target).isEmpty)
    }
    func testBothSidesAndUnrelatedFlags() {
        let source = Modifiers.shift | 2 | 4 | Modifiers.caps | 0x100
        let target = Modifiers.shift | 4 | Modifiers.caps | 0x100
        let steps = ModifierTransition.steps(from: source, to: target)
        XCTAssertEqual(steps.map(\.code), [56])
        XCTAssertEqual(steps.last?.flags, target)
    }
}
