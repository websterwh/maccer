import AppKit
import UniformTypeIdentifiers
import MaccerCore

/// Main-run-loop only. Nothing is persisted without explicit export.
final class Diagnostics {
    private var buffer = DiagnosticBuffer()
    private var timer: Timer?
    private var header = ""
    private(set) var sessionID = UUID()
    private(set) var includeUnmodified = false
    private var ordinaryKeysOmitted = 0
    var onChange: (() -> Void)?
    var active: Bool { buffer.isActive(at: ProcessInfo.processInfo.systemUptime) }
    var hasSession: Bool { buffer.hasSession }

    func start(header: String, includeUnmodified: Bool) {
        timer?.invalidate()
        sessionID = UUID()
        self.header = header
        self.includeUnmodified = includeUnmodified
        ordinaryKeysOmitted = 0
        buffer.start(at: ProcessInfo.processInfo.systemUptime)
        let next = Timer(timeInterval: 120, repeats: false) { [weak self] _ in self?.stop() }
        timer = next
        RunLoop.main.add(next, forMode: .common)
        onChange?()
    }
    func stop() {
        buffer.stop(at: ProcessInfo.processInfo.systemUptime)
        timer?.invalidate(); timer = nil
        onChange?()
    }
    func clear() {
        timer?.invalidate(); timer = nil
        buffer.clear()
        sessionID = UUID()
        header = ""
        ordinaryKeysOmitted = 0
        onChange?()
    }
    func log(_ message: @autoclosure () -> String) {
        guard active else { return }
        buffer.append(message(), at: ProcessInfo.processInfo.systemUptime)
    }
    func omitOrdinaryKey() {
        guard active else { return }
        ordinaryKeysOmitted += 1
    }
    var report: String {
        let duration = (buffer.stoppedAt ?? ProcessInfo.processInfo.systemUptime) - (buffer.startedAt ?? ProcessInfo.processInfo.systemUptime)
        return """
        MACCER DIAGNOSTICS / 1
        \(header)
        Duration: \(String(format: "%.1f", max(0, duration))) seconds
        Unmodified key codes: \(includeUnmodified ? "included by request" : "excluded unless relevant to a rule")
        Ordinary key events omitted: \(ordinaryKeysOmitted)
        Entries omitted after buffer limit: \(buffer.omitted)
        Times are relative to session start. No text payloads, clipboard, window titles, mouse coordinates, app paths or shell command bodies are collected. Shortcut codes, rule names and bundle IDs may be sensitive.

        --- Events ---
        """ + "\n" + buffer.lines.joined(separator: "\n") + "\n"
    }
    func previewAndSave() {
        guard hasSession else { return }
        stop()
        Self.previewAndSave(report: report, title: "Review diagnostic report", filename: "Maccer-diagnostics.txt")
    }

    static func previewAndSave(report: String, title: String, filename: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "Review before sharing. Nothing is sent automatically."
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 680, height: 380))
        scroll.hasVerticalScroller = true
        let view = NSTextView(frame: scroll.bounds)
        view.isEditable = false; view.isSelectable = true
        view.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        view.string = report
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Save report…")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = filename
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try report.write(to: url, atomically: true, encoding: .utf8) }
        catch { NSAlert(error: error).runModal() }
    }
}
