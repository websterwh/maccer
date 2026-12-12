import Darwin
import XCTest
@testable import MaccerCore

final class HIDUserActionTests: XCTestCase {
    private let app = HIDApplicationContext(bundle: "com.apple.finder", path: "/System/Library/CoreServices/Finder.app")
    private func rule() -> RemapRule {
        var r = RemapRule(title: "Open fixture", input: Stroke(code: 14, modifiers: Modifiers.command),
                          actions: [Action(kind: "open", value: "com.example.fixture", repeats: false)])
        r.conditions = [Condition(type: "frontmost_application_if", bundles: ["^com[.]apple[.]finder$"])]
        return r
    }

    func testRuleIDOnlyDispatchAndDuplicateSuppression() {
        let r = rule()
        XCTAssertFalse(HIDKeyboardEngine.supports(r))
        XCTAssertTrue(HIDKeyboardEngine.supports(r, allowUserActions: true))
        var router = HIDInputRouter(rules: [r], allowUserActions: true)
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 227, value: 1, context: app, now: 1),
                       [.keyboard(.init(modifiers: 8))])
        let expected = HIDUserActionRequest(ruleID: r.id, context: app, issuedAt: 1.01, input: Stroke(code: 14, modifiers: Modifiers.command, sides: 8), deviceID: 1)
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 8, value: 1, context: app, now: 1.01), [.userAction(expected)])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 8, value: 1, context: app, now: 1.02), [])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 8, value: 0, context: app, now: 1.03), [])
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 227, value: 0, context: app, now: 1.04), [.keyboard(.init())])
        XCTAssertEqual(HIDUserActionPolicy(rules: [r]).authorize(expected, current: app, now: 1.02), r.actions[0])
    }

    func testUnsupportedFocusNeverAuthorizesAndShadowsLowerPriority() {
        var protected = rule()
        protected.actions = [Action(kind: "shell", value: "never executed", repeats: false)]
        protected.conditions += [Condition(type: "variable_unless", name: "accessibility.focused_ui_element.role_string", value: "0"),
                                 Condition(type: "focused_nontext")]
        XCTAssertFalse(HIDUserActionPolicy.supports(protected))
        let request = HIDUserActionRequest(ruleID: protected.id, context: app, issuedAt: 1, input: Stroke(code: 14, modifiers: Modifiers.command, sides: 8), deviceID: 1)
        XCTAssertNil(HIDUserActionPolicy(rules: [protected]).authorize(request, current: app, now: 1.01))
        var router = HIDInputRouter(rules: [protected, rule()], allowUserActions: true)
        _ = router.process(route: .keyboard, device: 1, usage: 227, value: 1, context: app, now: 1)
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 8, value: 1, context: app, now: 1.01),
                       [.keyboard(.init(modifiers: 8, keys: [8]))])
    }

    func testBrokerDisabledDuplicateIDOrStaleContext() {
        let r = rule()
        let request = HIDUserActionRequest(ruleID: r.id, context: app, issuedAt: 1, input: Stroke(code: 14, modifiers: Modifiers.command, sides: 8), deviceID: 1)
        let policy = HIDUserActionPolicy(rules: [r])
        XCTAssertNil(policy.authorize(request, current: app, now: 1.11))
        XCTAssertNil(policy.authorize(request, current: app, now: 0.99))
        XCTAssertNil(policy.authorize(request, current: .init(bundle: "com.apple.systempreferences"), now: 1.01))
        XCTAssertNil(policy.authorize(request, current: .init(bundle: app.bundle, path: "/wrong"), now: 1.01))
        XCTAssertNil(policy.authorize(request, current: nil, now: 1.01))
        XCTAssertNil(HIDUserActionPolicy(rules: [r, r]).authorize(request, current: app, now: 1.01))
        for routerRules in [[r], [r, r]] {
            var router = HIDInputRouter(rules: routerRules, allowUserActions: routerRules.count > 1)
            _ = router.process(route: .keyboard, device: 1, usage: 227, value: 1, context: app, now: 1)
            XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 8, value: 1, context: app, now: 1.01),
                           [.keyboard(.init(modifiers: 8, keys: [8]))])
        }
    }

    func testBoundedSocketFrameAndPeerCredentials() {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }
        XCTAssertTrue(HIDActionSocket.configure(fds[0]))
        XCTAssertTrue(HIDActionSocket.configure(fds[1]))
        let now = ProcessInfo.processInfo.systemUptime
        let request = HIDUserActionRequest(ruleID: rule().id, context: app, issuedAt: now, input: Stroke(code: 14, modifiers: Modifiers.command, sides: 8), deviceID: 1)
        XCTAssertTrue(HIDActionSocket.send(request, fd: fds[0], deadline: now + 1))
        XCTAssertEqual(HIDActionSocket.receive(fd: fds[1], deadline: now + 1), request)
        XCTAssertTrue(HIDActionSocket.write(fds[1], bytes: [1], deadline: now + 1))
        XCTAssertEqual(HIDActionSocket.read(fds[0], count: 1, deadline: now + 1), [1])
        XCTAssertTrue(HIDActionSocket.write(fds[0], bytes: [0, 0, 16, 1], deadline: now + 1))
        XCTAssertNil(HIDActionSocket.receive(fd: fds[1], deadline: now + 1))
        XCTAssertNil(HIDActionSocket.read(fds[0], count: 1, deadline: ProcessInfo.processInfo.systemUptime + 0.01))
        XCTAssertNil(HIDActionSocket.peer(fds[0], uid: getuid() == 0 ? 501 : 0))
    }

    func testSocketListenerIdentityAndDisconnectFailure() {
        let token = UUID().uuidString.lowercased()
        guard let directory = HIDActionSocket.directory(uid: getuid(), token: token) else { return XCTFail() }
        XCTAssertEqual(mkdir(directory, 0o700), 0)
        let path = directory + "/actions.sock"
        let listener = HIDActionSocket.listener(path: path)
        guard listener >= 0 else { rmdir(directory); return XCTFail() }
        defer { close(listener); unlink(path); rmdir(directory) }
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        XCTAssertEqual(HIDActionSocket.connect(path: path, uid: getuid(), pid: getpid() + 1, deadline: deadline), -1)
        let rejected = accept(listener, nil, nil)
        if rejected >= 0 { close(rejected) }
        let client = HIDActionSocket.connect(path: path, uid: getuid(), pid: getpid(), deadline: deadline)
        guard client >= 0 else { return XCTFail() }
        defer { close(client) }
        let server = accept(listener, nil, nil)
        guard server >= 0 else { return XCTFail() }
        XCTAssertEqual(HIDActionSocket.peer(server, uid: getuid(), pid: getpid()), getpid())
        XCTAssertNotNil(HIDActionSocket.peerToken(server, uid: getuid(), pid: getpid()))
        XCTAssertNil(HIDActionSocket.peerToken(server, uid: getuid(), pid: getpid() + 1))
        close(server)
        XCTAssertNil(HIDActionSocket.read(client, count: 1, deadline: deadline))
    }

    func testFreshFocusAndStatefulFinderCutMove() {
        let conditions = [
            Condition(type: "frontmost_application_if", bundles: ["^com[.]apple[.]finder$"]),
            Condition(type: "variable_unless", name: HIDUserActionPolicy.focusVariable, value: "0"),
            Condition(type: "variable_unless", name: HIDUserActionPolicy.focusVariable, value: ""),
            Condition(type: "focused_nontext")
        ]
        var cut = RemapRule(title: "Cut files", input: Stroke(code: 7, modifiers: Modifiers.control),
                            actions: [Action(stroke: Stroke(code: 8, modifiers: Modifiers.command)),
                                      Action(kind: "variable", value: "1", name: "cut", repeats: false)])
        cut.conditions = conditions
        var move = RemapRule(title: "Move files", input: Stroke(code: 9, modifiers: Modifiers.control),
                             actions: [Action(stroke: Stroke(code: 9, modifiers: Modifiers.command | Modifiers.option)),
                                       Action(kind: "variable", value: "0", name: "cut", repeats: false)])
        move.conditions = conditions + [Condition(type: "variable_if", name: "cut", value: "1")]
        var paste = RemapRule(title: "Paste files", input: move.input,
                             actions: [Action(stroke: Stroke(code: 9, modifiers: Modifiers.command))])
        paste.conditions = conditions + [Condition(type: "variable_unless", name: "cut", value: "1")]
        let generic = RemapRule(title: "Paste text", input: move.input,
                                actions: [Action(stroke: Stroke(code: 9, modifiers: Modifiers.command))])
        let rules = [cut, move, paste, generic]
        let policy = HIDUserActionPolicy(rules: rules)
        var role: String? = "AXOutline"
        var queries = 0
        var router = HIDInputRouter(rules: rules, focusResolver: { request in
            queries += 1
            XCTAssertEqual(request.purpose, .focus)
            XCTAssertTrue(policy.authorizeFocus(request, current: self.app, now: request.issuedAt))
            return role
        })
        XCTAssertFalse(HIDKeyboardEngine.supports(cut))
        XCTAssertTrue(HIDKeyboardEngine.supports(cut, allowFocus: true))
        _ = router.process(route: .keyboard, device: 1, usage: 224, value: 1, context: app, now: 1)
        let cutReports = router.process(route: .keyboard, device: 1, usage: 27, value: 1, context: app, now: 1.01)
        XCTAssertTrue(cutReports.contains(.keyboard(.init(modifiers: 8, keys: [6]))))
        _ = router.process(route: .keyboard, device: 1, usage: 27, value: 0, context: app, now: 1.02)
        let moveReports = router.process(route: .keyboard, device: 1, usage: 25, value: 1, context: app, now: 1.03)
        XCTAssertTrue(moveReports.contains(.keyboard(.init(modifiers: 12, keys: [25]))))
        _ = router.process(route: .keyboard, device: 1, usage: 25, value: 0, context: app, now: 1.04)
        let pasteReports = router.process(route: .keyboard, device: 1, usage: 25, value: 1, context: app, now: 1.05)
        XCTAssertEqual(pasteReports.last, .keyboard(.init(modifiers: 8, keys: [25])))
        _ = router.process(route: .keyboard, device: 1, usage: 25, value: 0, context: app, now: 1.06)
        XCTAssertEqual(queries, 3, "One focus query per matching event, even across competing candidates")
        role = "AXTextEditable"
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 25, value: 1, context: app, now: 1.07).last,
                       .keyboard(.init(modifiers: 8, keys: [25])))
        _ = router.process(route: .keyboard, device: 1, usage: 25, value: 0, context: app, now: 1.08)
        role = nil
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 25, value: 1, context: app, now: 1.09).last,
                       .keyboard(.init(modifiers: 1, keys: [25])))
        _ = router.process(route: .keyboard, device: 1, usage: 25, value: 0, context: app, now: 1.10)
        XCTAssertEqual(router.process(route: .keyboard, device: 1, usage: 224, value: 0, context: app, now: 1.11),
                       [.keyboard(.init())])
        XCTAssertFalse(router.failed)
    }

    func testFocusAuthorizationCannotGrantDestructiveShellAndFrame() {
        var r = rule()
        r.conditions.append(Condition(type: "focused_nontext"))
        r.actions = [Action(kind: "shell", value: "never executed", repeats: false)]
        let policy = HIDUserActionPolicy(rules: [r])
        let request = HIDUserActionRequest(ruleID: r.id, context: app, issuedAt: 1, input: Stroke(code: 14, modifiers: Modifiers.command, sides: 8), deviceID: 1, purpose: .focus)
        XCTAssertTrue(policy.authorizeFocus(request, current: app, now: 1.01))
        XCTAssertFalse(policy.authorizeFocus(request, current: app, now: 1.1))
        XCTAssertNil(policy.authorize(request, current: app, now: 1.01))
        XCTAssertFalse(HIDKeyboardEngine.supports(r, allowUserActions: true, allowFocus: true))
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        XCTAssertTrue(HIDActionSocket.sendFocusRole("AXOutline", fd: fds[0], deadline: deadline))
        XCTAssertEqual(HIDActionSocket.receiveFocusRole(fd: fds[1], deadline: deadline), "AXOutline")
        XCTAssertFalse(HIDActionSocket.sendFocusRole("AXUnknown", fd: fds[0], deadline: deadline))
    }
    func testActualInputAndOriginalPriorityAreRequired() {
        let r = rule()
        let stroke = Stroke(code: 14, modifiers: Modifiers.command, sides: 8)
        func request(_ input: Stroke, device: UInt64 = 1) -> HIDUserActionRequest {
            .init(ruleID: r.id, context: app, issuedAt: 1, input: input, deviceID: device)
        }
        let policy = HIDUserActionPolicy(rules: [r])
        XCTAssertEqual(policy.authorize(request(stroke), current: app, now: 1.01), r.actions.first)
        XCTAssertNil(policy.authorize(request(.init(code: 9, modifiers: Modifiers.command, sides: 8)), current: app, now: 1.01))
        XCTAssertNil(policy.authorize(request(.init(code: 14, modifiers: Modifiers.control, sides: 1)), current: app, now: 1.01))
        XCTAssertNil(policy.authorize(request(.init(code: 14, modifiers: Modifiers.command, sides: 1)), current: app, now: 1.01))
        XCTAssertNil(policy.authorize(request(stroke, device: 0), current: app, now: 1.01))
        var higher = RemapRule(title: "Higher priority", input: r.input, actions: [Action(stroke: .init(code: 9))])
        XCTAssertNil(HIDUserActionPolicy(rules: [higher, r]).authorize(request(stroke), current: app, now: 1.01))
        higher.conditions = [Condition(type: "frontmost_application_if", bundles: ["^other$"])]
        XCTAssertNotNil(HIDUserActionPolicy(rules: [higher, r]).authorize(request(stroke), current: app, now: 1.01))
        higher.conditions = [Condition(type: "variable_if", name: "local", value: "1")]
        XCTAssertNil(HIDUserActionPolicy(rules: [higher, r]).authorize(request(stroke), current: app, now: 1.01))
    }

    func testWireSessionRequiresStartupAndConsecutiveFrames() {
        let r = rule()
        let request = HIDUserActionRequest(ruleID: r.id, context: app, issuedAt: 1.02,
            input: Stroke(code: 14, modifiers: Modifiers.command, sides: 8), deviceID: 1)
        var session = HIDActionSession()
        let start = HIDActionFrame(kind: .startup, sequence: 1, issuedAt: 1)
        let action = HIDActionFrame(kind: .request, sequence: 2, issuedAt: 1.02, request: request)
        XCTAssertFalse(session.accept(action, now: 1.03))
        XCTAssertFalse(session.accept(start, now: 2))
        XCTAssertTrue(session.accept(start, now: 1.01))
        XCTAssertFalse(session.accept(start, now: 1.01))
        XCTAssertTrue(session.accept(action, now: 1.03))
        XCTAssertFalse(session.accept(action, now: 1.03))
        XCTAssertFalse(session.accept(.init(kind: .cancel, sequence: 4, issuedAt: 1.04), now: 1.05))
        XCTAssertFalse(session.accept(.init(kind: .request, sequence: 3, issuedAt: 1.04, request: request), now: 1.05))
        XCTAssertTrue(session.accept(.init(kind: .cancel, sequence: 3, issuedAt: 1.04), now: 1.05))
        XCTAssertFalse(session.accept(.init(kind: .startup, sequence: 4, issuedAt: 1.05), now: 1.06))
    }

    func testFrameAndExplicitFocusDenial() {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }
        let now = ProcessInfo.processInfo.systemUptime
        let frame = HIDActionFrame(kind: .startup, sequence: 1, issuedAt: now)
        XCTAssertTrue(HIDActionSocket.sendFrame(frame, fd: fds[0], deadline: now + 1))
        XCTAssertEqual(HIDActionSocket.receiveFrame(fd: fds[1], deadline: now + 1), frame)
        XCTAssertTrue(HIDActionSocket.write(fds[1], bytes: [0], deadline: now + 1))
        XCTAssertEqual(HIDActionSocket.receiveFocusReply(fd: fds[0], deadline: now + 1), .denied)
        XCTAssertEqual(HIDActionSocket.receiveFocusReply(fd: fds[0], deadline: now + 0.01), .disconnected)
    }

    func testFreshSequenceCannotReplayCompletedPhysicalEvent() {
        let r = rule()
        let input = Stroke(code: 14, modifiers: Modifiers.command, sides: 8)
        func request(_ time: TimeInterval, _ purpose: HIDUserActionRequest.Purpose, device: UInt64 = 1) -> HIDUserActionRequest {
            .init(ruleID: r.id, context: app, issuedAt: time, input: input, deviceID: device, purpose: purpose)
        }
        var session = HIDActionSession()
        XCTAssertTrue(session.accept(.init(kind: .startup, sequence: 1, issuedAt: 1), now: 1.01))
        let focus = request(1.02, .focus)
        XCTAssertTrue(session.accept(.init(kind: .request, sequence: 2, issuedAt: 1.02, request: focus), now: 1.03))
        XCTAssertFalse(session.accept(.init(kind: .request, sequence: 3, issuedAt: 1.02, request: focus), now: 1.03))
        let wrongDevice = request(1.02, .action, device: 2)
        XCTAssertFalse(session.accept(.init(kind: .request, sequence: 3, issuedAt: 1.02, request: wrongDevice), now: 1.03))
        let action = request(1.02, .action)
        XCTAssertTrue(session.accept(.init(kind: .request, sequence: 3, issuedAt: 1.02, request: action), now: 1.03))
        XCTAssertFalse(session.accept(.init(kind: .request, sequence: 4, issuedAt: 1.02, request: action), now: 1.04))
        XCTAssertFalse(session.accept(.init(kind: .request, sequence: 4, issuedAt: 1.02, request: focus), now: 1.04))
        XCTAssertTrue(session.accept(.init(kind: .cancel, sequence: 4, issuedAt: 1.04), now: 1.05))
        XCTAssertFalse(session.accept(.init(kind: .request, sequence: 5, issuedAt: 1.02, request: action), now: 1.05))
        let next = request(1.05, .action)
        XCTAssertTrue(session.accept(.init(kind: .request, sequence: 5, issuedAt: 1.05, request: next), now: 1.06))
    }

}
