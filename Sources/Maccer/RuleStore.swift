import AppKit
import SwiftUI
import MaccerCore
import UniformTypeIdentifiers

final class RuleStore: ObservableObject {
    @Published private(set) var rules: [RemapRule] = []
    @Published var message: String?
    @Published private(set) var importing = false
    var onChange: (([RemapRule]) -> Void)?
    private let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Maccer", isDirectory: true).appendingPathComponent("rules.json")

    init() {
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                let data = try Data(contentsOf: file)
                let result = try RuleImporter.decode(data)
                guard result.warnings.isEmpty else { throw RuleError.invalid(result.warnings.joined(separator: "\n")) }
                rules = result.rules
            } catch { message = "Could not load rules: \(error.localizedDescription)" }
        }
    }
    @discardableResult
    private func commit(_ next: [RemapRule]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(RuleDocument(rules: next)).write(to: file, options: .atomic)
            rules = next
            onChange?(next)
            return true
        } catch {
            message = "Could not save rules: \(error.localizedDescription)"
            return false
        }
    }
    func upsert(_ rule: RemapRule) {
        var next = rules
        if let index = next.firstIndex(where: { $0.id == rule.id }) { next[index] = rule }
        else { next.append(rule) }
        do {
            let encoded = try JSONEncoder().encode([rule])
            let result = try RuleImporter.decode(encoded)
            guard result.warnings.isEmpty else { throw RuleError.invalid(result.warnings.joined(separator: "\n")) }
            commit(next)
        } catch { message = error.localizedDescription }
    }
    @discardableResult
    func delete(_ ids: Set<UUID>) -> Bool {
        let count = rules.filter { ids.contains($0.id) }.count
        guard count > 0 else { return false }
        let alert = NSAlert()
        alert.messageText = count == 1 ? "Delete selected rule?" : "Delete \(count) selected rules?"
        alert.informativeText = "Only Maccer's remapping configuration will be changed."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        commit(rules.filter { !ids.contains($0.id) })
        return !rules.contains { ids.contains($0.id) }
    }
    func setSelected(_ ids: Set<UUID>, enabled: Bool) {
        guard !ids.isEmpty else { return }
        if enabled && rules.contains(where: { ids.contains($0.id) && !$0.enabled && hasShell($0) }) && !confirmShell() { return }
        commit(rules.map { rule in
            var copy = rule
            if ids.contains(rule.id) { copy.enabled = enabled }
            return copy
        })
    }
    func move(_ id: UUID, by offset: Int) {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { return }
        let indices = rules.indices.filter { rules[$0].categoryName == rules[i].categoryName }
        guard let position = indices.firstIndex(of: i), indices.indices.contains(position + offset) else { return }
        var next = rules
        next.swapAt(i, indices[position + offset])
        commit(next)
    }
    func setEnabled(_ id: UUID, _ enabled: Bool) {
        guard var rule = rules.first(where: { $0.id == id }) else { return }
        if enabled && hasShell(rule) && !confirmShell() { return }
        rule.enabled = enabled
        upsert(rule)
    }
    func setAll(_ enabled: Bool) {
        if enabled && rules.contains(where: { hasShell($0) }) && !confirmShell() { return }
        commit(rules.map { rule in var copy = rule; copy.enabled = enabled; return copy })
    }
    var categories: [String] {
        var seen = Set<String>()
        return rules.map(\.categoryName).filter { seen.insert($0).inserted }
    }
    func moveCategory(_ name: String, by offset: Int) {
        var order = categories
        guard let i = order.firstIndex(of: name), order.indices.contains(i + offset) else { return }
        order.swapAt(i, i + offset)
        // Explicit category reorder sets priority for all rules in the category.
        commit(order.flatMap { category in rules.filter { $0.categoryName == category } })
    }
    func setCategory(_ name: String, enabled: Bool) {
        if enabled && rules.contains(where: { $0.categoryName == name && !$0.enabled && hasShell($0) }) && !confirmShell() { return }
        commit(rules.map { rule in
            var copy = rule
            if copy.categoryName == name { copy.enabled = enabled }
            return copy
        })
    }
    func renameCategory(_ name: String, to newName: String) {
        let title = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != name else { return }
        commit(rules.map { rule in
            var copy = rule
            if copy.categoryName == name { copy.category = title }
            return copy
        })
    }
    func hasShell(_ rule: RemapRule) -> Bool { (rule.actions + rule.alone).contains { $0.kind == "shell" } }
    func confirmShell() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Enable rules that run shell commands?"
        alert.informativeText = "Shell commands execute with your account privileges. Enable only commands you have reviewed and trust."
        alert.addButton(withTitle: "Enable")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
    func importFiles(replace: Bool = false, onSuccess: @escaping () -> Void = {}) {
        guard !importing else { return }
        importing = true
        // Open after the button action returns, and attach to the settings
        // window so the picker cannot disappear behind an accessory app.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            let panel = NSOpenPanel()
            panel.title = replace ? "Replace Maccer rules" : "Import Maccer rules"
            panel.prompt = replace ? "Select files" : "Import"
            panel.message = "Choose one or more Maccer or Karabiner JSON files."
            panel.allowedContentTypes = [.json]
            panel.allowsMultipleSelection = true
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                let urls = response == .OK ? panel.urls : []
                // Allow the sheet to close before showing confirmation/results.
                DispatchQueue.main.async {
                    guard let self else { return }
                    defer { self.importing = false }
                    guard !urls.isEmpty else { return }
                    if self.importURLs(urls, replace: replace) { onSuccess() }
                }
            }
            if let window = NSApp.keyWindow, window.isVisible, window.attachedSheet == nil {
                panel.beginSheetModal(for: window, completionHandler: completion)
            } else {
                panel.begin(completionHandler: completion)
            }
        }
    }

    private func importURLs(_ urls: [URL], replace: Bool) -> Bool {
        if replace && !rules.isEmpty {
            let confirm = NSAlert()
            confirm.messageText = "Replace all existing rules?"
            confirm.informativeText = "This replaces your current configuration with the selected files. The imported rules start disabled. Export your current configuration first if you need a backup."
            confirm.addButton(withTitle: "Replace")
            confirm.addButton(withTitle: "Cancel")
            guard confirm.runModal() == .alertFirstButtonReturn else { return false }
        }
        var next = replace ? [] : rules
        var warnings: [String] = []
        var count = 0
        for url in urls.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            do {
                let result = try RuleImporter.decodeFile(Data(contentsOf: url), filename: url.deletingPathExtension().lastPathComponent)
                for var rule in result.rules {
                    rule.id = UUID()
                    rule.enabled = false
                    next.append(rule)
                    count += 1
                }
                warnings += result.warnings.map { url.lastPathComponent + ": " + $0 }
            } catch { warnings.append(url.lastPathComponent + ": " + error.localizedDescription) }
        }
        if replace && !warnings.isEmpty {
            message = "Replacement cancelled: some entries could not be imported. Existing rules were retained. " + warnings.joined(separator: "; ")
            return false
        }
        if count > 0 && !commit(next) { return false }
        let alert = NSAlert()
        alert.messageText = "Imported \(count) rules (disabled)"
        let importedNames = next.suffix(count).map(\.categoryName)
        let groupCount = Set(importedNames).count
        alert.informativeText = "Imported into \(groupCount) categories. Review the rules, order them as needed, and enable them when ready." +
            (warnings.isEmpty ? "" : "\n\nSkipped \(warnings.count) unsupported entries.")
        if !warnings.isEmpty {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 490, height: 180))
            let view = NSTextView(frame: scroll.bounds)
            view.string = warnings.joined(separator: "\n\n")
            view.isEditable = false
            view.autoresizingMask = [.width]
            scroll.documentView = view
            scroll.hasVerticalScroller = true
            alert.accessoryView = scroll
        }
        alert.runModal()
        return count > 0
    }
    func exportFiles() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "maccer-rules.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(RuleDocument(rules: rules)).write(to: url, options: .atomic)
        } catch { message = error.localizedDescription }
    }
}
