# Maccer

A lightweight native macOS input remapper with no third-party runtime dependencies or privileged drivers. macOS 13+; universal Apple Silicon and Intel builds.

## Install

Download the Maccer-macOS-universal artifact from a successful GitHub Actions run, extract both ZIP layers, and move Maccer.app into Applications. Launch it and grant Accessibility access. If the event tap is unavailable, check Input Monitoring and reopen the app. The app is ad-hoc signed, not notarized; rebuilding may require renewing permission. The menu hides the permission request when it is granted.

Build locally using Apple's Swift toolchain:

```sh
./scripts/build-app.sh
open dist/Maccer.app
```

Set MACCER_NATIVE_ONLY=1 for a native-only build. The build generates a native ICNS icon and signs the bundle.

## Settings

Open the menu bar icon → Settings. Create a rule by selecting a key/button or recording a shortcut in the capture area. Select one or more output actions and optional conditions. A rule with no conditions applies system-wide. Use the application picker to include or exclude apps. Dragging is not needed: use the up/down buttons to reorder. First matching enabled rule wins.

The existing Ctrl-click → Cmd-click shortcut and its independently configured application scope remain available from the menu bar. Custom rules take precedence over that shortcut. The menu's Enable remapping toggle pauses both.

Launch at login uses SMAppService. If macOS refuses registration, an explicitly approved per-user LaunchAgent can open the installed app at the next login. Disable via the same menu. The fallback stores the app's current path, so disable/re-enable after moving the app.

## Import and export

Import one or more Karabiner complex-modification JSON files, or a Maccer native JSON rule array. Imported entries are disabled initially; inspect them, adjust their order, then enable individually or in bulk. Shell actions require confirmation before enabling. Import reports skipped unsupported entries and never executes commands. Native export is a JSON array; the same data lives at ~/Library/Application Support/Maccer/rules.json. No user configuration is sent anywhere.

Supported:
- Basic keyboard and mouse button shortcuts, required/optional modifiers, multiple output actions, and key repeat.
- Frontmost app include/exclude regex conditions on bundle ID or path.
- Variables, Finder focused-element role checks, and the specific non-text expression used by Windows Keyboard for Mac.
- Application opening, shell commands, and command-key tap-alone actions.
- Spotlight and Mission Control use Command+Space and Control+Up respectively (requires those macOS shortcuts to be enabled).
- Print Screen is treated as F13 (the usual macOS event translation; hardware varies).

Limitations: Core Graphics is not a HID driver. Physical left/right modifiers in combinations are normalized to their generic equivalents; command tap-alone is tracked by side, but lazy modifier behavior is not emulated. Media keys, hardware power keys, arbitrary Karabiner expressions, device-specific rules, and modifier-only replacements are not supported. F-key handling depends on which events macOS delivers; some reserved shortcuts and Secure Input may bypass the event tap. Application scoping uses the frontmost app, not window hit testing. The Maccer editor itself is excluded from remapping for safe editing. Do not run overlapping keyboard rules in both Maccer and Karabiner during testing.

Imported rule sets may overlap. In particular, Windows-style shortcut packs can conflict with each other, and a direct Cmd+V rule can conflict with other mappings. Review priority rather than enabling every pack blindly. Generated output does not recursively trigger rules.

## Verification

Run swift test. CI compiles, tests, verifies architectures and signs the app before uploading a ZIP. Manual checks on Sonoma: physical and tap-to-click, Ctrl+Shift+click, regular and secondary clicks, app scopes, keyboard copy/paste and repeats, recording, Finder text vs file focus, command tap, launch at login, and coexistence with Karabiner.
