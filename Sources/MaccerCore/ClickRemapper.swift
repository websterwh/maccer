/// A click is one gesture: make the same decision for down, drag and up.
/// The platform adapter is responsible for translating native event flags.
public struct ClickRemapper {
    public enum Phase {
        case down, drag, up
    }

    private var remapping = false

    public init() {}

    public mutating func shouldRemap(
        _ phase: Phase,
        control: Bool,
        command: Bool,
        option: Bool,
        enabled: Bool,
        inScope: Bool
    ) -> Bool {
        switch phase {
        case .down:
            remapping = enabled && inScope && control && !command && !option
            return remapping
        case .drag:
            return remapping
        case .up:
            let result = remapping
            remapping = false
            return result
        }
    }

    public mutating func reset() {
        remapping = false
    }
}

public enum BrowserScope {
    private static let identifiers: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly", "com.google.Chrome", "com.google.Chrome.beta",
        "com.google.Chrome.dev", "com.google.Chrome.canary",
        "com.brave.Browser", "com.brave.Browser.beta", "com.brave.Browser.nightly",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta",
        "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary",
        "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
        "company.thebrowser.Browser", "app.zen-browser.zen",
        "org.chromium.Chromium", "com.kagi.kagimacOS"
    ]

    public static func contains(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return identifiers.contains(bundleIdentifier)
    }
}
