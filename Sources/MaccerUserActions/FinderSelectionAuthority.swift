import AppKit
import ApplicationServices
import Carbon
import Foundation
import MaccerCore

/// Read-only authority for the current Finder file view. Evidence is
/// collected twice around the Apple event; any ambiguity fails closed.
public enum FinderSelectionAuthority {
    public struct Snapshot {
        public let processID: pid_t
        public let role: String
        public let urls: [URL]
        fileprivate let evidence: Evidence<LiveNode>

        public func matches(_ other: Snapshot) -> Bool {
            processID == other.processID &&
                FinderSelectionAuthority.sameEvidence(evidence, other.evidence)
        }
    }

    /// The same bounded traversal is used with actual AX objects and with
    /// disposable, in-memory Finder hierarchy fixtures in the unit tests.
    enum Field<Value> {
        case unavailable
        case value(Value)
        case failure
    }

    protocol Reader {
        associatedtype Node: Hashable
        var processID: pid_t { get }
        func valid() -> Bool
        func belongsToFinder(_ item: Node) -> Bool
        func focused() -> Node?
        func focusedWindow() -> Node?
        func role(_ item: Node) -> String?
        func subrole(_ item: Node) -> Field<String>
        func identifier(_ item: Node) -> Field<String>
        func selectedTextWritable(_ item: Node) -> Bool?
        func parent(_ item: Node) -> Node?
        func children(_ item: Node) -> Field<[Node]>
        func selectedRows(_ item: Node) -> Field<[Node]>
        func selectedChildren(_ item: Node) -> Field<[Node]>
        func url(_ item: Node) -> Field<URL>
    }

    struct SelectionProof<Node: Hashable> {
        let element: Node
        let url: URL
        /// Complete selected-item ancestry up to the selected content view.
        let containerPath: [Node]
        /// Records which descendant(s) exposed an AXURL. A replacement
        /// exposing the same filename, or a moved URL owner, must invalidate
        /// the second snapshot even if the selected row stays identical.
        let ownerPaths: [Node: [Node]]
        var owners: Set<Node> { Set(ownerPaths.keys) }
    }

    struct Evidence<Node: Hashable> {
        let focus: Node
        let window: Node
        let container: Node
        let focusPath: [Node]
        let role: String
        let rows: [SelectionProof<Node>]?
        let children: [SelectionProof<Node>]?
        let urls: [URL]
    }

    private static let contentRoles: Set<String> = [
        "AXList", "AXOutline", "AXTable", "AXGrid", "AXBrowser",
        "AXGroup", "AXScrollArea", "AXLayoutArea"
    ]
    private static let structuralRoles: Set<String> = contentRoles.union([
        "AXWindow", "AXSplitGroup", "AXRow", "AXCell", "AXColumn",
        "AXImage", "AXStaticText", "AXLink", "AXListItem", "AXIcon", "AXLayoutItem"
    ])
    private static let deniedRoles: Set<String> = [
        "AXToolbar", "AXSheet", "AXDialog", "AXMenu", "AXMenuBar",
        "AXButton", "AXPopUpButton", "AXSearchField", "AXComboBox",
        "AXSecureTextField", "AXUnknown", "AXSidebar", "AXSourceList"
    ]
    private static let maxSelection = 64
    private static let maxAncestry = 12
    private static let maxSubtreeDepth = 4
    private static let maxSubtreeNodes = 24

    /// AX array attributes are retrieved only after a count query. Never
    /// materialize unbounded AXSelectedRows/AXSelectedChildren/AXChildren
    /// arrays from another process, even if the subsequent traversal is capped.
    static func boundedAttributeCount(_ count: Int, children: Bool) -> Bool {
        count >= 0 && count <= (children ? maxSubtreeNodes : maxSelection)
    }

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func active(_ deadline: TimeInterval) -> Bool {
        now() < deadline && !IsSecureEventInputEnabled()
    }

    static func safeStructuralRole(_ name: String, subrole: String?, identifier: String?) -> Bool {
        guard structuralRoles.contains(name), HIDUserActionPolicy.validFocusRole(name),
              !name.hasPrefix("AXText"), !deniedRoles.contains(name) else { return false }
        if let subrole, subrole.localizedCaseInsensitiveContains("source") ||
            subrole.localizedCaseInsensitiveContains("sidebar") || subrole == "AXUnknown" { return false }
        if let identifier, identifier.localizedCaseInsensitiveContains("sidebar") { return false }
        return true
    }

    /// Use exact UTF-8 path bytes and reject ambiguous URL spellings before a
    /// filesystem operation can interpret them differently from Finder.
    static func localPathBytes(_ url: URL) -> Data? {
        guard url.isFileURL, (url.host ?? "").isEmpty, url.user == nil, url.password == nil,
              url.port == nil, url.query == nil, url.fragment == nil else { return nil }
        let path = url.path
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
              path.utf8.count < Int(MAXPATHLEN), parts.first == "",
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let reconstructed = URL(fileURLWithPath: path, isDirectory: url.hasDirectoryPath)
        guard reconstructed.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) else { return nil }
        return Data(path.utf8)
    }

    static func singleAuthoritativeURL(_ exposed: [URL]) -> URL? {
        guard let first = exposed.first, let bytes = localPathBytes(first),
              exposed.count <= maxSubtreeNodes,
              exposed.allSatisfy({ localPathBytes($0) == bytes }) else { return nil }
        return first
    }

    static func sameFileURLs(_ lhs: [URL], _ rhs: [URL]) -> Bool {
        guard lhs.count == rhs.count, (1...maxSelection).contains(lhs.count) else { return false }
        let a = lhs.compactMap(localPathBytes)
        let b = rhs.compactMap(localPathBytes)
        return a.count == lhs.count && b.count == rhs.count &&
            Set(a).count == a.count && Set(b).count == b.count && Set(a) == Set(b)
    }

    static func selectionsAgree(finder: [URL], rows: [URL]?, children: [URL]?) -> Bool {
        guard rows != nil || children != nil, let selected = rows ?? children,
              sameFileURLs(finder, selected) else { return false }
        if let rows, !sameFileURLs(finder, rows) { return false }
        if let children, !sameFileURLs(finder, children) { return false }
        return true
    }

    private static func sameProofs<Node: Hashable>(
        _ first: [SelectionProof<Node>]?, _ second: [SelectionProof<Node>]?
    ) -> Bool {
        guard let first else { return second == nil }
        guard let second, first.count == second.count else { return false }
        var byElement: [Node: SelectionProof<Node>] = [:]
        for proof in second {
            guard byElement.updateValue(proof, forKey: proof.element) == nil else { return false }
        }
        for proof in first {
            guard let other = byElement.removeValue(forKey: proof.element),
                  localPathBytes(proof.url) == localPathBytes(other.url),
                  proof.containerPath == other.containerPath,
                  proof.ownerPaths == other.ownerPaths else { return false }
        }
        return byElement.isEmpty
    }

    static func sameEvidence<Node: Hashable>(_ first: Evidence<Node>, _ second: Evidence<Node>) -> Bool {
        first.focus == second.focus && first.window == second.window &&
            first.container == second.container && first.role == second.role &&
            first.focusPath == second.focusPath &&
            sameProofs(first.rows, second.rows) && sameProofs(first.children, second.children) &&
            sameFileURLs(first.urls, second.urls)
    }

    /// Caches PID/role/subrole/identifier, parents and descendant attributes
    /// for the duration of one read. Rebuilding the cache after the Apple
    /// event ensures changes to the focused AX tree cannot be hidden.
    private final class ReadCache<R: Reader> {
        let reader: R
        private var roles: [R.Node: String] = [:]
        private var parents: [R.Node: R.Node] = [:]
        private var urls: [R.Node: Field<URL>] = [:]
        private var children: [R.Node: Field<[R.Node]>] = [:]

        init(_ reader: R) { self.reader = reader }

        func role(_ node: R.Node) -> String? {
            if let cached = roles[node] { return reader.valid() ? cached : nil }
            guard reader.valid(), reader.belongsToFinder(node),
                  let name = reader.role(node),
                  safeStructuralRole(name, subrole: nil, identifier: nil) else { return nil }
            let subrole: String?
            switch reader.subrole(node) {
            case .failure: return nil
            case .unavailable: subrole = nil
            case .value(let value): subrole = value
            }
            let identifier: String?
            switch reader.identifier(node) {
            case .failure: return nil
            case .unavailable: identifier = nil
            case .value(let value): identifier = value
            }
            guard reader.valid(),
                  safeStructuralRole(name, subrole: subrole, identifier: identifier) else { return nil }
            roles[node] = name
            return name
        }

        func parent(_ node: R.Node) -> R.Node? {
            if let cached = parents[node] { return reader.valid() ? cached : nil }
            guard reader.valid(), let parent = reader.parent(node), reader.valid() else { return nil }
            parents[node] = parent
            return parent
        }

        func url(_ node: R.Node) -> Field<URL> {
            if let cached = urls[node] { return reader.valid() ? cached : .failure }
            guard reader.valid() else { return .failure }
            let value = reader.url(node)
            guard reader.valid() else { return .failure }
            urls[node] = value
            return value
        }

        func children(_ node: R.Node) -> Field<[R.Node]> {
            if let cached = children[node] { return reader.valid() ? cached : .failure }
            guard reader.valid() else { return .failure }
            let value = reader.children(node)
            guard reader.valid() else { return .failure }
            children[node] = value
            return value
        }

        func ancestry(_ child: R.Node, to ancestor: R.Node) -> [R.Node]? {
            var node = child
            var seen = Set<R.Node>()
            var path: [R.Node] = []
            for _ in 0..<maxAncestry {
                guard reader.valid(), seen.insert(node).inserted,
                      role(node) != nil else { return nil }
                path.append(node)
                if node == ancestor { return path }
                guard let parent = parent(node), parent != node else { return nil }
                node = parent
            }
            return nil
        }

        func reaches(_ child: R.Node, ancestor: R.Node) -> Bool {
            ancestry(child, to: ancestor) != nil
        }

        func descendant(_ selected: R.Node, containerPath: [R.Node]) -> SelectionProof<R.Node>? {
            var pending: [(node: R.Node, depth: Int, path: [R.Node])] = [(selected, 0, [selected])]
            var seen = Set<R.Node>()
            var fileURLs: [URL] = []
            var owners: [R.Node: [R.Node]] = [:]
            while let (node, depth, path) = pending.popLast() {
                guard reader.valid(), seen.count < maxSubtreeNodes,
                      seen.insert(node).inserted,
                      let role = role(node) else { return nil }
                // Text attributes are never read, even from child labels.
                if role == "AXStaticText" { continue }
                switch url(node) {
                case .failure: return nil
                case .unavailable: break
                case .value(let found):
                    guard localPathBytes(found) != nil else { return nil }
                    fileURLs.append(found)
                    owners[node] = path
                }
                switch children(node) {
                case .failure: return nil
                case .unavailable: break
                case .value(let descendants):
                    guard descendants.count + seen.count + pending.count <= maxSubtreeNodes,
                          descendants.isEmpty || depth < maxSubtreeDepth else { return nil }
                    for child in descendants.reversed() {
                        guard reader.valid(), parent(child) == node else { return nil }
                        pending.append((child, depth + 1, path + [child]))
                    }
                }
            }
            guard let url = singleAuthoritativeURL(fileURLs) else { return nil }
            return SelectionProof(element: selected, url: url,
                                  containerPath: containerPath, ownerPaths: owners)
        }

        func extract(_ selected: [R.Node]?, under container: R.Node) -> [SelectionProof<R.Node>]? {
            guard let selected else { return nil }
            guard (1...maxSelection).contains(selected.count),
                  Set(selected).count == selected.count else { return nil }
            var proofs: [SelectionProof<R.Node>] = []
            for item in selected {
                guard let path = ancestry(item, to: container),
                      let proof = descendant(item, containerPath: path) else { return nil }
                proofs.append(proof)
            }
            return proofs
        }

        func rowsAndChildrenRelate(_ rows: [SelectionProof<R.Node>],
                                   _ children: [SelectionProof<R.Node>]) -> Bool {
            guard rows.count == children.count else { return false }
            var byPath: [Data: SelectionProof<R.Node>] = [:]
            for child in children {
                guard let key = localPathBytes(child.url),
                      byPath.updateValue(child, forKey: key) == nil else { return false }
            }
            for row in rows {
                guard let key = localPathBytes(row.url), let child = byPath.removeValue(forKey: key) else { return false }
                if row.element == child.element { continue }
                guard reaches(row.element, ancestor: child.element) ||
                      reaches(child.element, ancestor: row.element) else { return false }
            }
            return byPath.isEmpty
        }
    }

    /// This is the actual authority algorithm. Fixture readers exercise the
    /// same focus, ancestry, identity, URL and timeout checks as macOS AX.
    static func readEvidence<R: Reader>(using reader: R) -> Evidence<R.Node>? {
        guard reader.valid(), let focus = reader.focused(),
              let window = reader.focusedWindow() else { return nil }
        let cache = ReadCache(reader)
        guard cache.role(window) == "AXWindow",
              let focusRole = cache.role(focus),
              focusRole != "AXStaticText", reader.selectedTextWritable(focus) == false else { return nil }

        // Walk the focus-to-window chain once. The same cached roles and
        // parents are reused when verifying every selected row/child.
        var chain: [R.Node] = []
        var current = focus
        var seen = Set<R.Node>()
        var reachedWindow = false
        for _ in 0..<maxAncestry {
            guard reader.valid(), seen.insert(current).inserted,
                  cache.role(current) != nil else { return nil }
            chain.append(current)
            if current == window { reachedWindow = true; break }
            guard let next = cache.parent(current), next != current else { return nil }
            current = next
        }
        guard reachedWindow else { return nil }

        for container in chain where container != window {
            guard let role = cache.role(container), contentRoles.contains(role) else { continue }
            let rowsField = reader.selectedRows(container)
            let childrenField = reader.selectedChildren(container)
            guard reader.valid() else { return nil }
            let rows: [R.Node]?
            switch rowsField {
            case .unavailable: rows = nil
            case .failure: return nil
            case .value(let selection): rows = selection
            }
            let children: [R.Node]?
            switch childrenField {
            case .unavailable: children = nil
            case .failure: return nil
            case .value(let selection): children = selection
            }
            guard rows != nil || children != nil else { continue }
            guard rows?.isEmpty != true, children?.isEmpty != true else { return nil }
            let rowProofs = cache.extract(rows, under: container)
            let childProofs = cache.extract(children, under: container)
            guard (rows == nil || rowProofs != nil), (children == nil || childProofs != nil),
                  let selected = rowProofs ?? childProofs else { return nil }
            let urls = selected.map(\.url)
            guard selectionsAgree(finder: urls, rows: rowProofs?.map(\.url),
                                  children: childProofs?.map(\.url)) else { return nil }
            if let rowProofs, let childProofs,
               !cache.rowsAndChildrenRelate(rowProofs, childProofs) { return nil }
            guard reader.valid() else { return nil }
            return Evidence(focus: focus, window: window, container: container, focusPath: chain,
                            role: focusRole,
                            rows: rowProofs, children: childProofs, urls: urls)
        }
        return nil
    }

    /// The Finder read happens between two completely independent AX passes.
    /// A focused row that changed but points at the same URL still fails.
    static func validatedEvidence<R: Reader>(
        using reader: R, finderURLs: () -> [URL]?
    ) -> Evidence<R.Node>? {
        guard reader.valid(), let before = readEvidence(using: reader),
              reader.valid(), let finder = finderURLs(), reader.valid(),
              sameFileURLs(before.urls, finder),
              let after = readEvidence(using: reader),
              sameEvidence(before, after), sameFileURLs(finder, after.urls),
              reader.valid() else { return nil }
        return after
    }

    fileprivate struct LiveNode: Hashable {
        let ax: AXUIElement
        static func == (lhs: LiveNode, rhs: LiveNode) -> Bool { CFEqual(lhs.ax, rhs.ax) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(ax)) }
    }

    private struct LiveReader: Reader {
        typealias Node = LiveNode
        let processID: pid_t
        let deadline: TimeInterval
        let application: AXUIElement

        init(processID: pid_t, deadline: TimeInterval) {
            self.processID = processID
            self.deadline = deadline
            self.application = AXUIElementCreateApplication(processID)
        }

        func valid() -> Bool { active(deadline) }

        func belongsToFinder(_ item: LiveNode) -> Bool {
            var pid: pid_t = -1
            return AXUIElementGetPid(item.ax, &pid) == .success && pid == processID
        }

        private func attribute(_ item: AXUIElement, _ name: String) -> Field<CFTypeRef> {
            let remaining = deadline - now()
            guard remaining > 0, remaining.isFinite else { return .failure }
            AXUIElementSetMessagingTimeout(item, Float(min(0.008, remaining)))
            var raw: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(item, name as CFString, &raw)
            guard valid() else { return .failure }
            if status == .attributeUnsupported || status == .noValue { return .unavailable }
            guard status == .success, let raw else { return .failure }
            return .value(raw)
        }

        private func typed<T>(_ item: AXUIElement, _ name: String, as: T.Type = T.self) -> Field<T> {
            switch attribute(item, name) {
            case .failure: return .failure
            case .unavailable: return .unavailable
            case .value(let raw):
                guard let value = raw as? T else { return .failure }
                return .value(value)
            }
        }

        private func element(_ raw: CFTypeRef) -> LiveNode? {
            guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            return LiveNode(ax: unsafeBitCast(raw, to: AXUIElement.self))
        }

        private func node(_ item: AXUIElement, _ name: String) -> LiveNode? {
            guard case .value(let value) = attribute(item, name) else { return nil }
            return element(value)
        }

        private func nodes(_ item: AXUIElement, _ name: String) -> Field<[LiveNode]> {
            let remaining = deadline - now()
            guard remaining > 0, remaining.isFinite else { return .failure }
            AXUIElementSetMessagingTimeout(item, Float(min(0.008, remaining)))
            var count: CFIndex = 0
            let status = AXUIElementGetAttributeValueCount(item, name as CFString, &count)
            guard valid() else { return .failure }
            if status == .attributeUnsupported || status == .noValue { return .unavailable }
            guard status == .success,
                  boundedAttributeCount(Int(count), children: name == kAXChildrenAttribute as String) else { return .failure }
            if count == 0 { return .value([]) }
            let budget = deadline - now()
            guard budget > 0, budget.isFinite else { return .failure }
            AXUIElementSetMessagingTimeout(item, Float(min(0.008, budget)))
            var raw: CFArray?
            guard AXUIElementCopyAttributeValues(item, name as CFString, 0, count, &raw) == .success,
                  valid(), let raw, CFArrayGetCount(raw) == count else { return .failure }
            var result: [LiveNode] = []
            result.reserveCapacity(Int(count))
            for index in 0..<Int(count) {
                let item = CFArrayGetValueAtIndex(raw, index)
                guard let node = element(unsafeBitCast(item, to: CFTypeRef.self)) else { return .failure }
                result.append(node)
            }
            return .value(result)
        }

        func focused() -> LiveNode? {
            node(application, kAXFocusedUIElementAttribute as String)
        }

        func focusedWindow() -> LiveNode? {
            node(application, kAXFocusedWindowAttribute as String)
        }

        func role(_ item: LiveNode) -> String? {
            guard case .value(let result) = typed(item.ax, kAXRoleAttribute as String, as: String.self) else { return nil }
            return result
        }

        func subrole(_ item: LiveNode) -> Field<String> {
            typed(item.ax, kAXSubroleAttribute as String)
        }

        func identifier(_ item: LiveNode) -> Field<String> {
            typed(item.ax, kAXIdentifierAttribute as String)
        }

        func selectedTextWritable(_ item: LiveNode) -> Bool? {
            let remaining = deadline - now()
            guard remaining > 0, remaining.isFinite else { return nil }
            AXUIElementSetMessagingTimeout(item.ax, Float(min(0.008, remaining)))
            var writable: DarwinBoolean = false
            let status = AXUIElementIsAttributeSettable(item.ax, kAXSelectedTextAttribute as CFString, &writable)
            guard valid() else { return nil }
            if status == .attributeUnsupported || status == .noValue { return false }
            guard status == .success else { return nil }
            return writable.boolValue
        }

        func parent(_ item: LiveNode) -> LiveNode? {
            node(item.ax, kAXParentAttribute as String)
        }

        func children(_ item: LiveNode) -> Field<[LiveNode]> {
            nodes(item.ax, kAXChildrenAttribute as String)
        }

        func selectedRows(_ item: LiveNode) -> Field<[LiveNode]> {
            nodes(item.ax, kAXSelectedRowsAttribute as String)
        }

        func selectedChildren(_ item: LiveNode) -> Field<[LiveNode]> {
            nodes(item.ax, kAXSelectedChildrenAttribute as String)
        }

        func url(_ item: LiveNode) -> Field<URL> {
            switch attribute(item.ax, kAXURLAttribute as String) {
            case .failure: return .failure
            case .unavailable: return .unavailable
            case .value(let raw):
                if let direct = raw as? URL { return .value(direct) }
                if let text = raw as? String, let parsed = URL(string: text) { return .value(parsed) }
                return .failure
            }
        }
    }

    private static func currentFinder(_ pid: pid_t) -> Bool {
        guard pid > 0, let app = NSWorkspace.shared.frontmostApplication else { return false }
        return app.processIdentifier == pid && app.bundleIdentifier == "com.apple.finder" &&
            app.bundleURL?.path == "/System/Library/CoreServices/Finder.app"
    }

    private static func automationTarget() -> NSAppleEventDescriptor? {
        guard getuid() != 0, geteuid() == getuid(), !IsSecureEventInputEnabled() else { return nil }
        let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").filter {
            $0.processIdentifier > 0 && $0.bundleURL?.path == "/System/Library/CoreServices/Finder.app"
        }
        guard candidates.count == 1, let pid = candidates.first?.processIdentifier else { return nil }
        return NSAppleEventDescriptor(processIdentifier: pid)
    }

    /// Query Automation permission without prompting; unavailable means deny.
    public static func automationStatus() -> OSStatus {
        guard let desc = automationTarget()?.aeDesc else { return OSStatus(procNotFound) }
        return AEDeterminePermissionToAutomateTarget(desc, AEEventClass(kAECoreSuite),
                                                     AEEventID(kAEGetData), false)
    }

    /// Call only from an explicit, user-initiated menu action. Never called
    /// from capture, a timer, or an input callback.
    @discardableResult
    public static func requestAutomationConsent() -> OSStatus {
        guard let desc = automationTarget()?.aeDesc else { return OSStatus(procNotFound) }
        return AEDeterminePermissionToAutomateTarget(desc, AEEventClass(kAECoreSuite),
                                                     AEEventID(kAEGetData), true)
    }

    /// Finder's dictionary identifies 'sele' (front-window selection) and
    /// 'pURL' (item URL). Never launch Finder or solicit Automation consent.
    private static func finderURLs(pid: pid_t, deadline: TimeInterval) -> [URL]? {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        guard let desc = target.aeDesc, currentFinder(pid), active(deadline),
              AEDeterminePermissionToAutomateTarget(desc, AEEventClass(kAECoreSuite),
                                                    AEEventID(kAEGetData), false) == noErr else { return nil }
        func property(_ code: OSType, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
            let spec = NSAppleEventDescriptor.record()
            spec.setDescriptor(NSAppleEventDescriptor(typeCode: OSType(cProperty)), forKeyword: AEKeyword(keyAEDesiredClass))
            spec.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
            spec.setDescriptor(NSAppleEventDescriptor(typeCode: code), forKeyword: AEKeyword(keyAEKeyData))
            spec.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
            return spec.coerce(toDescriptorType: DescType(typeObjectSpecifier))
        }
        guard let selection = property(0x73656c65, of: NSAppleEventDescriptor.null()),
              let urlSpec = property(0x7055524c, of: selection) else { return nil }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData),
                                           targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(urlSpec, forKeyword: AEKeyword(keyDirectObject))
        let remaining = deadline - now()
        guard remaining > 0,
              let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract, .dontRecord],
                                               timeout: min(remaining, 0.04)),
              active(deadline), currentFinder(pid),
              reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? 0 == 0,
              let data = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
              data.descriptorType == DescType(typeAEList),
              (1...maxSelection).contains(data.numberOfItems) else { return nil }
        var urls: [URL] = []
        for index in 1...data.numberOfItems {
            guard active(deadline), let item = data.atIndex(index),
                  let string = item.stringValue,
                  let url = URL(string: string), localPathBytes(url) != nil else { return nil }
            urls.append(url)
        }
        return urls
    }

    /// Capture two agreeing AX views around Finder's independent selection
    /// read. A reused filename cannot hide a changed row, focus or AXURL owner.
    public static func capture(processID: pid_t, deadline: TimeInterval) -> Snapshot? {
        guard getuid() != 0, geteuid() == getuid(), AXIsProcessTrusted(),
              currentFinder(processID), active(deadline) else { return nil }
        let reader = LiveReader(processID: processID, deadline: deadline)
        var finderSelection: [URL]?
        guard let result = validatedEvidence(using: reader, finderURLs: {
            let read = finderURLs(pid: processID, deadline: deadline)
            finderSelection = read
            return read
        }), let finderSelection, currentFinder(processID), active(deadline) else { return nil }
        return Snapshot(processID: processID, role: result.role, urls: finderSelection, evidence: result)
    }
}
