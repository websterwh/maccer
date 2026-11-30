import AppKit
import SwiftUI
import MaccerCore
import UniformTypeIdentifiers

final class RuleStore: ObservableObject {
    @Published private(set) var rules: [RemapRule] = []
    @Published var message: String?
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
    private func commit(_ next: [RemapRule]) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(next).write(to: file, options: .atomic)
            rules = next
            onChange?(next)
        } catch { message = "Could not save rules: \(error.localizedDescription)" }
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
    func delete(_ id: UUID) { commit(rules.filter { $0.id != id }) }
    func move(_ id: UUID, by offset: Int) {
        guard let i = rules.firstIndex(where: { $0.id == id }), rules.indices.contains(i + offset) else { return }
        var next = rules
        next.swapAt(i, i + offset)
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
    func hasShell(_ rule: RemapRule) -> Bool { (rule.actions + rule.alone).contains { $0.kind == "shell" } }
    func confirmShell() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Enable rules that run shell commands?"
        alert.informativeText = "Shell commands execute with your account privileges. Enable only commands you have reviewed and trust."
        alert.addButton(withTitle: "Enable")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
    func importFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        var next = rules
        var warnings: [String] = []
        var count = 0
        for url in panel.urls {
            do {
                let result = try RuleImporter.decode(Data(contentsOf: url))
                for var rule in result.rules {
                    rule.id = UUID()
                    rule.enabled = false
                    next.append(rule)
                    count += 1
                }
                warnings += result.warnings.map { url.lastPathComponent + ": " + $0 }
            } catch { warnings.append(url.lastPathComponent + ": " + error.localizedDescription) }
        }
        if count > 0 { commit(next) }
        let alert = NSAlert()
        alert.messageText = "Imported \(count) rules (disabled)"
        alert.informativeText = "Review the rules, order them as needed, and enable them when ready." +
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
    }
    func exportFiles() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "maccer-rules.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(rules).write(to: url, options: .atomic)
        } catch { message = error.localizedDescription }
    }
}
