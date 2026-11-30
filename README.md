# Maccer

A lightweight, native macOS input remapper. The first version converts Control-click into Command-click, with no third-party runtime dependencies, root privileges, drivers, or keyboard event monitoring.

## Features

- Control + primary click → Command + primary click (including Shift).
- Supports primary clicks from both trackpads and mice; no device grabbing.
- Choose any installed applications, or apply remapping system-wide. No hard-coded browser list.
- Ordinary clicks, secondary clicks, keyboard shortcuts, and Control-Option / Control-Command clicks are untouched.
- Menu bar controls, persistent preferences, and optional launch at login.

Requires macOS 13 Ventura or later (including Sonoma). The app is built for Apple Silicon and Intel.

## Install

Download the Maccer-macOS-universal artifact from a successful GitHub Actions build, extract Maccer.zip, and move Maccer.app to Applications. Alternatively, build from source:

```sh
git clone https://github.com/websterwh/maccer.git
cd maccer
./scripts/build-app.sh
open dist/Maccer.app
```

The build requires Apple's Swift toolchain / Xcode command-line tools. For a native-only local build, use MACCER_NATIVE_ONLY=1 ./scripts/build-app.sh.

On first launch, grant Maccer access under System Settings → Privacy & Security → Accessibility. Then open its menu and select **Retry Event Tap** (or restart the app). If macOS still blocks the tap, check Input Monitoring and restart. The build is ad-hoc signed, not notarized; macOS may require explicit approval. Rebuilding can require renewing Accessibility permission.

## Application scope

Open the Maccer menu and choose **Apply to → Selected applications only** (the default), then **Add applications…** to select one or more .app bundles. Firefox, Finder, or any other application can be selected. The initial list is empty, so no clicks are remapped until you add an application or choose **System-wide**.

Use **Remove application** to edit the saved list. Switching to system-wide mode keeps the list for later; switching back restores it. Application names and bundle identifiers are stored locally in UserDefaults.

## Design

- MaccerCore: platform-independent click gesture state and application scope policy.
- Maccer: AppKit menu and a Core Graphics active session event tap. It edits the existing event instead of reposting it. Only primary mouse down, up and drag are subscribed to.
- Future remapping rules can build on this separation. Device-specific keyboard mapping, modifier-only rules, layers and virtual HID support are not part of this version. Full Karabiner parity may require a separate lower-level backend.

## Verification

Run swift test for gesture-policy tests. The macOS CI also builds and verifies the universal app bundle. Manual tests on real hardware are still required:

1. Add Firefox or Safari to the selected applications list. In that browser, Control-click a link using physical click and tap-to-click. Both should open a new tab.
2. Control-Shift-click should match Command-Shift-click behavior.
3. Release Control before releasing the primary button; the mapped gesture should stay consistent.
4. Ordinary clicks and two-finger secondary clicks should work unchanged.
5. Finder Control-click should remain unchanged unless Finder is selected.
6. Add and remove an app, switch to system-wide and back, and restart Maccer to verify that scope and selections persist.
7. Verify operation alongside Karabiner and after sleep/wake.

The selected-application decision uses the frontmost application at the start of a click, not window hit testing. An inactive application's first click may not be remapped. This version observes logical modifiers after upstream remappers; it cannot distinguish a physical Control key remapped to another modifier. If a particular system produces a secondary mouse event instead of a Control-modified primary event, Maccer intentionally leaves it alone to preserve real right-clicks.
