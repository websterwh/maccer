import AppKit
import SwiftUI
import MaccerCore
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var store: RuleStore
    @State private var selection: Set<UUID> = []
    @State private var editing: RemapRule?
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var category: String?
    @State private var collapsed: Set<String> = []
    @State private var rename = ""
    @State private var renaming = false

    private var visibleCategories: [String] {
        store.categories.filter { category == nil || category == $0 }
    }
    private var filtered: [RemapRule] {
        store.rules.filter { rule in
            (category == nil || rule.categoryName == category) &&
                (search.isEmpty || (rule.categoryName + " " + rule.title + " " + rule.input.label + " " + rule.actions.map(\.label).joined(separator: " ")).localizedCaseInsensitiveContains(search))
        }
    }
    private var visibleIDs: Set<UUID> {
        Set(filtered.filter { !search.isEmpty || !collapsed.contains($0.categoryName) }.map(\.id))
    }
    private var selectedRule: RemapRule? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return store.rules.first { $0.id == id }
    }
    private func selectAll() {
        // Include every matching row, even if its category was collapsed.
        collapsed.subtract(visibleCategories)
        selection = Set(filtered.map(\.id))
    }
    private func deleteSelection() {
        if store.delete(selection) { selection = [] }
    }
    private func toggleCategory(_ name: String) {
        if collapsed.contains(name) { collapsed.remove(name) }
        else {
            collapsed.insert(name)
            selection.subtract(store.rules.filter { $0.categoryName == name }.map(\.id))
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Remappings").font(.largeTitle.bold())
                    Text("First matching rule wins.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Import JSON…") {
                    store.importFiles()
                }.fixedSize().disabled(store.importing)
                    .help("Choose JSON files and add their categories")
                Button("Export…") { store.exportFiles() }
                Button {
                    var rule = RemapRule(title: "New remapping", input: Stroke(code: 8, modifiers: Modifiers.control), actions: [Action(stroke: Stroke(code: 8, modifiers: Modifiers.command))])
                    rule.category = category ?? "Custom remaps"
                    editing = rule
                } label: { Label("New rule", systemImage: "plus") }.buttonStyle(.borderedProminent)
            }
            HStack {
                TextField("Search rules", text: $search).textFieldStyle(.roundedBorder).focused($searchFocused)
                Text("\(store.rules.filter(\.enabled).count) enabled / \(store.rules.count)").foregroundStyle(.secondary)
                Button("Enable all") { store.setAll(true) }.disabled(store.rules.isEmpty)
                Button("Disable all") { store.setAll(false) }.disabled(store.rules.isEmpty)
            }
            HStack(spacing: 10) {
                Picker("Category", selection: $category) {
                    Text("All categories").tag(nil as String?)
                    ForEach(store.categories, id: \.self) { name in Text(name).tag(Optional(name)) }
                }.frame(maxWidth: 390)
                if let category {
                    Button("Rename…") { rename = category; renaming = true }
                }
                Spacer()
                Button("Select all") { selectAll() }
                    .keyboardShortcut(searchFocused ? nil : KeyboardShortcut("a", modifiers: .command))
                    .disabled(filtered.isEmpty)
                if !selection.isEmpty { Button("Deselect") { selection = [] } }
            }
            List(selection: $selection) {
                ForEach(visibleCategories, id: \.self) { name in
                    let group = filtered.filter { $0.categoryName == name }
                    if !group.isEmpty {
                        Section {
                            if !collapsed.contains(name) || !search.isEmpty {
                                ForEach(group) { rule in
                                    ruleRow(rule).tag(rule.id)
                                }
                            }
                        } header: {
                            categoryHeader(name)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .overlay {
                if filtered.isEmpty {
                    Text(store.rules.isEmpty ? "Import Karabiner JSON or create a new rule." : "No matching rules").foregroundStyle(.secondary).allowsHitTesting(false)
                }
            }
            .onDeleteCommand { deleteSelection() }
            HStack(spacing: 8) {
                Text(selection.isEmpty ? "Test shortcuts outside this window." : "\(selection.count) selected").font(.caption).foregroundStyle(.secondary)
                Button { if let rule = selectedRule { store.move(rule.id, by: -1) } } label: { Image(systemName: "chevron.up") }.disabled(selectedRule == nil || !search.isEmpty).help("Increase priority")
                Button { if let rule = selectedRule { store.move(rule.id, by: 1) } } label: { Image(systemName: "chevron.down") }.disabled(selectedRule == nil || !search.isEmpty).help("Decrease priority")
                Button("Edit…") { editing = selectedRule }.disabled(selectedRule == nil)
                Spacer()
                if !selection.isEmpty {
                    Button("Enable selected") { store.setSelected(selection, enabled: true) }
                    Button("Disable selected") { store.setSelected(selection, enabled: false) }
                    Button("Delete selected", role: .destructive) { deleteSelection() }
                }
            }
        }.padding(20).frame(minWidth: 780, minHeight: 480)
            .onChange(of: category) { _ in selection = [] }
            .onChange(of: search) { _ in selection.formIntersection(visibleIDs) }
            .onChange(of: store.rules) { _ in
                selection.formIntersection(visibleIDs)
                if let category, !store.categories.contains(category) { self.category = nil }
            }
            .alert("Rename category", isPresented: $renaming) {
                TextField("Category name", text: $rename)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    if let old = category {
                        let newName = rename.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !newName.isEmpty { store.renameCategory(old, to: newName); category = newName }
                    }
                }
            }
            .sheet(item: $editing) { rule in
                RuleEditor(rule: rule) { updated in
                    if updated.enabled && store.hasShell(updated) && !store.confirmShell() { return }
                    store.upsert(updated)
                    editing = nil
                }
            }
            .alert("Maccer", isPresented: Binding(get: { store.message != nil }, set: { if !$0 { store.message = nil } })) {
                Button("OK") { store.message = nil }
            } message: { Text(store.message ?? "") }
    }

    private func ruleRow(_ rule: RemapRule) -> some View {
        // Leave the label and row background to native List selection. An
        // onTapGesture here competes with macOS Command/Shift-click selection.
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(rule.title).fontWeight(.medium).lineLimit(1)
                HStack(spacing: 6) {
                    Text(rule.input.label).font(.system(.caption, design: .monospaced))
                    Image(systemName: "arrow.right").font(.caption)
                    Text((rule.alone.isEmpty ? rule.actions : rule.alone).map(\.label).joined(separator: " → ")).font(.system(.caption, design: .monospaced)).lineLimit(1)
                }.foregroundStyle(.secondary)
            }
            Spacer()
            if let position = store.rules.firstIndex(where: { $0.id == rule.id }) {
                Text("#\(position + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).help("Global rule priority")
            }
            if store.hasShell(rule) { Image(systemName: "terminal").help("Runs a shell command") }
            Toggle("", isOn: Binding(get: { rule.enabled }, set: { store.setEnabled(rule.id, $0) }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small).buttonStyle(.borderless)
            Button { editing = rule } label: { Image(systemName: "pencil") }
                .buttonStyle(.borderless).help("Edit rule")
        }.contentShape(Rectangle())
    }

    private func categoryHeader(_ name: String) -> some View {
        let group = store.rules.filter { $0.categoryName == name }
        return HStack(spacing: 8) {
            Button { toggleCategory(name) } label: {
                HStack(spacing: 6) {
                    Image(systemName: collapsed.contains(name) ? "chevron.right" : "chevron.down")
                    Text(name).fontWeight(.semibold).lineLimit(1)
                }
            }.buttonStyle(.plain).help("Expand or collapse category")
            Spacer(minLength: 4)
            Text("\(group.filter(\.enabled).count)/\(group.count)").font(.caption).foregroundStyle(.secondary)
            Button("Enable all") { store.setCategory(name, enabled: true) }
                .buttonStyle(.borderless).controlSize(.small).disabled(group.allSatisfy(\.enabled))
            Button("Disable all") { store.setCategory(name, enabled: false) }
                .buttonStyle(.borderless).controlSize(.small).disabled(group.allSatisfy { !$0.enabled })
            Menu {
                Button("Select category rules") {
                    collapsed.remove(name)
                    selection = Set(filtered.filter { $0.categoryName == name }.map(\.id))
                }
                Button("Move category up") { store.moveCategory(name, by: -1) }
                Button("Move category down") { store.moveCategory(name, by: 1) }
                Divider()
                Button("Delete category", role: .destructive) {
                    if store.delete(Set(group.map(\.id))) { selection = [] }
                }
            } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
        }
    }
}

struct RuleEditor: View {
    @State var rule: RemapRule
    var save: (RemapRule) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit remapping").font(.title2.bold())
            TextField("Rule name", text: $rule.title).textFieldStyle(.roundedBorder)
            TextField("Category", text: Binding(get: { rule.categoryName }, set: { rule.category = $0 })).textFieldStyle(.roundedBorder)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    GroupBox("When I press") {
                        VStack(alignment: .leading) {
                            StrokeEditor(stroke: $rule.input)
                            Toggle("Allow additional modifiers", isOn: Binding(get: { rule.optional == Modifiers.all }, set: { rule.optional = $0 ? Modifiers.all : 0 }))
                            if rule.optional != 0 && rule.optional != Modifiers.all { Text("Imported optional modifier mask: \(rule.optional)").font(.caption).foregroundStyle(.secondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    GroupBox("Then do") {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(rule.actions.indices, id: \.self) { i in
                                HStack(alignment: .top) {
                                    ActionEditor(action: $rule.actions[i])
                                    Button { rule.actions.remove(at: i) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                                }
                            }
                            Button("Add action", systemImage: "plus") { rule.actions.append(Action(stroke: Stroke())) }
                            if !rule.alone.isEmpty {
                                Text("When tapped alone").font(.headline)
                                ForEach(rule.alone.indices, id: \.self) { i in ActionEditor(action: $rule.alone[i]) }
                                HStack { Text("Timeout (seconds)"); TextField("Timeout", value: $rule.aloneTimeout, format: .number).frame(width: 80) }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    GroupBox("Only when") {
                        VStack(alignment: .leading, spacing: 10) {
                            if rule.conditions.isEmpty { Text("System-wide").foregroundStyle(.secondary) }
                            ForEach(rule.conditions.indices, id: \.self) { i in
                                HStack(alignment: .top) {
                                    ConditionEditor(condition: $rule.conditions[i])
                                    Button { rule.conditions.remove(at: i) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                                }
                            }
                            Menu("Add condition") {
                                Button("Application is…") { rule.conditions.append(Condition(type: "frontmost_application_if")) }
                                Button("Application is not…") { rule.conditions.append(Condition(type: "frontmost_application_unless")) }
                                Button("Focused element is not text") { rule.conditions.append(Condition(type: "focused_nontext")) }
                                Button("Variable equals") { rule.conditions.append(Condition(type: "variable_if")) }
                                Button("Variable does not equal") { rule.conditions.append(Condition(type: "variable_unless")) }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(2)
            }
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
            HStack {
                Toggle("Enabled", isOn: $rule.enabled)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do {
                        let decoded = try RuleImporter.decode(JSONEncoder().encode([rule]))
                        if !decoded.warnings.isEmpty { throw RuleError.invalid(decoded.warnings.joined(separator: "\n")) }
                        save(rule)
                    } catch { self.error = error.localizedDescription }
                }.buttonStyle(.borderedProminent)
            }
        }.padding(20).frame(width: 650, height: 600)
    }
}

struct ActionEditor: View {
    @Binding var action: Action
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("Action", selection: $action.kind) {
                Text("Press key / click").tag("stroke")
                Text("Open application").tag("open")
                Text("Shell command").tag("shell")
                Text("Set variable").tag("variable")
                Text("Sleep display").tag("displaySleep")
                Text("Mission Control").tag("missionControl")
            }
            switch action.kind {
            case "stroke":
                StrokeEditor(stroke: Binding(get: { action.stroke ?? Stroke() }, set: { action.stroke = $0 }))
                Toggle("Repeat while held", isOn: $action.repeats)
            case "open":
                TextField("Application bundle identifier", text: $action.value)
                Button("Choose application…") {
                    if let url = chooseApps(multiple: false).first, let id = Bundle(url: url)?.bundleIdentifier { action.value = id }
                }
            case "shell":
                TextField("Shell command", text: $action.value)
            case "displaySleep": Text("Turn off the displays without putting the Mac to sleep.")
            case "missionControl": Text("Open Mission Control.")
            case "variable":
                TextField("Variable name", text: $action.name)
                TextField("Value", text: $action.value)
            default: EmptyView()
            }
        }.onChange(of: action.kind) { kind in
            if kind == "stroke" { if action.stroke == nil { action.stroke = Stroke() } }
            else { action.stroke = nil }
        }
    }
}

struct ConditionEditor: View {
    @Binding var condition: Condition
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if condition.type.hasPrefix("frontmost_application_") {
                Text(condition.type.hasSuffix("_if") ? "Application matches" : "Application does not match").font(.subheadline.weight(.medium))
                TextField("Bundle ID patterns (one per line)", text: Binding(get: { condition.bundles.joined(separator: "\n") }, set: { condition.bundles = $0.components(separatedBy: "\n").filter { !$0.isEmpty } }), axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(2...6)
                TextField("File path patterns (optional)", text: Binding(get: { condition.paths.joined(separator: "\n") }, set: { condition.paths = $0.components(separatedBy: "\n").filter { !$0.isEmpty } }), axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(1...4)
                Button("Choose applications…") {
                    for url in chooseApps(multiple: true) {
                        if let id = Bundle(url: url)?.bundleIdentifier {
                            let pattern = "^" + NSRegularExpression.escapedPattern(for: id) + "$"
                            if !condition.bundles.contains(pattern) { condition.bundles.append(pattern) }
                        }
                    }
                }
            } else if condition.type == "focused_nontext" {
                Text("Focused element is not text")
            } else {
                Text(condition.type == "variable_if" ? "Variable equals" : "Variable does not equal")
                TextField("Variable name", text: $condition.name)
                TextField("Value", text: $condition.value)
            }
        }
    }
}

private func chooseApps(multiple: Bool) -> [URL] {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.applicationBundle]
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    panel.allowsMultipleSelection = multiple
    panel.canChooseDirectories = false
    return panel.runModal() == .OK ? panel.urls : []
}

struct StrokeEditor: View {
    @Binding var stroke: Stroke
    @State private var recording = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("Input", selection: $stroke.kind) {
                    Text("Keyboard").tag("key")
                    Text("Mouse / trackpad").tag("mouse")
                }.frame(width: 190)
                if stroke.kind == "key" {
                    Picker("Key", selection: $stroke.code) {
                        ForEach(Array(Set(KeyCodes.map.values).union([stroke.code])).sorted(), id: \.self) { code in
                            Text(KeyCodes.label(code)).tag(code)
                        }
                    }.labelsHidden()
                } else {
                    Picker("Button", selection: $stroke.code) {
                        ForEach(0..<32) { i in Text(Stroke(kind: "mouse", code: UInt16(i)).label).tag(UInt16(i)) }
                    }.labelsHidden()
                }
                Button(recording ? "Cancel" : "Record…") { recording.toggle() }
            }.onChange(of: stroke.kind) { kind in if kind == "mouse" && stroke.code > 31 { stroke.code = 0 } }
            HStack {
                ForEach([Modifiers.control, Modifiers.option, Modifiers.shift, Modifiers.command, Modifiers.fn, Modifiers.caps], id: \.self) { flag in
                    Toggle([Modifiers.control:"Ctrl", Modifiers.option:"Option", Modifiers.shift:"Shift", Modifiers.command:"Cmd", Modifiers.fn:"Fn", Modifiers.caps:"Caps"][flag] ?? "", isOn: Binding(get: { stroke.modifiers & flag != 0 }, set: { if $0 { stroke.modifiers |= flag } else { stroke.modifiers &= ~flag; stroke.sides = (stroke.sides ?? 0) & ~Modifiers.sideBits(for: flag) } })).toggleStyle(.checkbox)
                }
            }
            if recording {
                CaptureBox { captured in stroke = captured; recording = false }.frame(height: 40)
            }
            if stroke.modifiers & (Modifiers.control | Modifiers.shift | Modifiers.option | Modifiers.command) != 0 {
                DisclosureGroup("Modifier sides") {
                    ForEach(["control","shift","option","command"], id: \.self) { name in
                        let flag = (try? Modifiers.mask([name])) ?? 0
                        if stroke.modifiers & flag != 0 {
                            let left = Modifiers.sides(["left_" + name]), right = Modifiers.sides(["right_" + name])
                            Picker(name.capitalized, selection: Binding(get: { (stroke.sides ?? 0) & (left | right) }, set: { value in
                                let next = ((stroke.sides ?? 0) & ~(left | right)) | value
                                stroke.sides = next == 0 ? nil : next
                            })) {
                                Text("Either").tag(UInt64(0))
                                Text("Left").tag(left)
                                Text("Right").tag(right)
                                Text("Both").tag(left | right)
                            }
                        }
                    }
                }
            }
            Text(stroke.label).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
        }
    }
}

private struct CaptureBox: NSViewRepresentable {
    let capture: (Stroke) -> Void
    func makeNSView(context: Context) -> CaptureView {
        let view = CaptureView()
        view.capture = capture
        return view
    }
    func updateNSView(_ view: CaptureView, context: Context) { view.capture = capture }
    final class CaptureView: NSView {
        var capture: ((Stroke) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in guard let self else { return }; self.window?.makeFirstResponder(self) }
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).fill()
            ("Press a shortcut or click inside this area" as NSString).draw(at: NSPoint(x: 10, y: 12), withAttributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 13)])
        }
        private var physicalFnDown = false
        override func flagsChanged(with event: NSEvent) {
            if event.keyCode == 63 { physicalFnDown = event.modifierFlags.contains(.function) }
            super.flagsChanged(with: event)
        }
        override func keyDown(with event: NSEvent) {
            let flags = KeyboardEventFlags.logical(UInt64(event.modifierFlags.rawValue), keyCode: event.keyCode, physicalFnDown: physicalFnDown)
            capture?(Stroke(code: event.keyCode, modifiers: flags & Modifiers.all))
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool { keyDown(with: event); return true }
        override func mouseDown(with event: NSEvent) { mouse(event) }
        override func rightMouseDown(with event: NSEvent) { mouse(event) }
        override func otherMouseDown(with event: NSEvent) { mouse(event) }
        private func mouse(_ event: NSEvent) { capture?(Stroke(kind: "mouse", code: UInt16(event.buttonNumber), modifiers: UInt64(event.modifierFlags.rawValue) & Modifiers.all)) }
    }
}
