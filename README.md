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
- Spotlight uses Command+Space (requires that shortcut to be enabled); Mission Control opens the system application.
- Control+Shift+Power output is translated to display sleep via pmset displaysleepnow, without hardware power-key injection.
- Left/right modifiers use the device-dependent event flag bits; lazy command tap-alone defers the modifier-down until another input occurs.
- Print Screen is treated as F13 (the usual macOS event translation; hardware varies).

Limitations: Core Graphics is not a HID driver. Standalone modifier replacement, raw media/power key injection, arbitrary Karabiner expressions and device-specific rules still require a HID-level backend. The supplied display-sleep shortcut has a native equivalent. Function-key rules handle F1–F12 keyboard events and read the global standard-function-key setting; macOS may consume hardware media events before a session event tap sees them. To make the physical top row send F1–F12, enable standard function keys in macOS Keyboard settings. Reserved shortcuts and Secure Input can bypass the event tap. Application scoping uses the frontmost app, not window hit testing. The Maccer editor itself is excluded from remapping for safe editing. Do not run overlapping keyboard rules in both Maccer and Karabiner during testing.

Imported rule sets may overlap. In particular, Windows-style shortcut packs can conflict with each other, and a direct Cmd+V rule can conflict with other mappings. Review priority rather than enabling every pack blindly. Generated output does not recursively trigger rules.

## Verification

Run swift test. CI compiles, tests, verifies architectures and signs the app before uploading a ZIP. Native matching compiles app conditions ahead of event-local focus/variable checks. Potentially blocking foreground, permission and focus queries run on bounded single-flight workers; a late or unavailable result cannot authorize a remap. No focus or application result is reused across input events. Before consuming a new shortcut, the native backend rechecks the foreground process; a lightweight health timer recovers neutral native input after Secure Input ends without requiring an application change. Secure Input and system-variable queries are also bounded, with fail-closed timeout behavior. Aggregate diagnostic timings distinguish incoming delivery age from callback execution; the event tap itself and operating system scheduling can still contribute latency. Manual checks on Sonoma: physical and tap-to-click, Ctrl+Shift+click, regular and secondary clicks, app scopes, keyboard copy/paste and repeats, recording, Finder text vs file focus, command tap, launch at login, and coexistence with Karabiner.

## Grouped rules and permission recovery

Native configuration now uses a versioned `categories` array. Each category has a title and ordered rules; legacy flat arrays still load. Karabiner file titles become category names, and grouped Karabiner imports may use `categories` containing `title` and `rules`. Enable/disable entire categories, collapse them, or rename them in Settings. Rules retain their original global priority order even if a category appears more than once in storage. Existing flat rules are shown as Ungrouped because source categories were not retained by older versions.

If the permission entry is visible despite an enabled switch in System Settings, the current executable may not be authorized. Quit Maccer, remove the old entry, add the installed copy from /Applications and enable it; check Input Monitoring as needed, then reopen. Maccer retries permission/tap setup while awaiting authorization (up to two minutes), and on app activation or wake. Once the active event tap is available, permission actions disappear. No permanent permission polling. Ad-hoc signed builds may need reauthorization after an update; no app can grant itself macOS privacy permissions.

Category order can be changed through each category's menu; individual up/down buttons move rules within the selected category. Global priority numbers show the actual evaluation order. The app also inspects its installed event mask when possible to avoid declaring a mouse-only tap ready for keyboard remapping.

Standalone JSON imports now explicitly form one category per file (using its title/description, or the filename for legacy arrays). Multi-category Maccer backups preserve their categories. Files are imported in natural filename order. To remove earlier imports, select the old rules or their category and delete them before importing. The rule list supports standard macOS multi-selection (Command-click, Shift-click), Select all / Deselect, and bulk enable, disable and delete. Category headers expose enable/disable directly and the category menu offers deletion.

The Import JSON button opens a file picker directly and adds the selected files without replacing existing rules. Cancelling leaves existing rules intact.

### Testing keyboard shortcuts

Disable overlapping Karabiner complex modifications (quitting its settings window alone does not stop its background remapping). Maccer receives logical events after upstream keyboard transformations; it cannot recover an original Ctrl+C if another remapper already turned it into Cmd+C. Test outside Maccer's Settings window, which intentionally bypasses remaps. The menu exposes Input Monitoring and event-posting access separately, even if the event tap is running. The engine now sends explicit modifier transitions around remapped keyboard output, restores the original flags, and posts multi-action sequences downstream of its own event tap. A matching rule is not proof that the destination app accepted the generated hotkey.

### Pause, quit, and keyboard testing

Pause remapping releases the event tap and clears pending remap state. Closing Settings leaves the menu-bar app running; Quit Maccer terminates it and releases the event tap. A per-user instance lock prevents duplicate copies of this version from processing the same input. Maccer cannot change shortcuts already transformed by the keyboard, macOS modifier settings or another remapper. Shell actions use the user's home directory and include common MacPorts/Homebrew binary directories in PATH; stdout and stderr are discarded to protect privacy. Finder's editable controls are excluded more conservatively.

## Releases and updates

Stable releases are automatically published to GitHub Releases after a successful main-branch build, with a universal ZIP and SHA-256 checksum. Increment the bundle version before publishing a new release. Existing tags/releases are not overwritten.

Menu bar → Updates → Check for updates prefers GitHub's public latest-release page, with the REST API as a fallback. Automatic checks run after startup, hourly, and after wake when due; temporary failures retry after 15 minutes. Update status shows the last result, next check, and installation result. Installation asks for approval by default. Optionally enable automatic installation in the Updates menu; it waits for idle input and skips Secure Input sessions. No GitHub token, gh CLI, or account is required. Downloads are checksum-verified, the app bundle identifier/version and code signature are checked, and Developer ID installs require an update signed by the same Apple team. The installer replaces the installed app after Maccer exits, preserves Application Support, and restores the previous bundle if replacement or Launch Services opening fails. Install in a writable Applications folder. Ad-hoc builds are not independently publisher-signed; the updater trusts the official HTTPS repository release and its checksum.

### Persistent macOS permissions

The bundle identifier remains com.websterwh.maccer. Ad-hoc builds can lose TCC authorization whenever the executable changes. For a stable publisher identity, configure GitHub Actions secrets MACCER_CERTIFICATE_P12 (base64-encoded Developer ID Application certificate and private key), MACCER_CERTIFICATE_PASSWORD and MACCER_SIGN_IDENTITY. Optional notarization uses MACCER_APPLE_ID, MACCER_APPLE_TEAM_ID and MACCER_APPLE_APP_PASSWORD. Do not commit credentials. The first switch from an ad-hoc to Developer ID build can require reauthorization; consistent subsequent signing should normally preserve permission, subject to macOS. Until credentials are configured, releases are ad-hoc signed and not notarized.

### Free local signing (optional, personal Macs)

Developer ID signing is preferred for public distribution. For a personal Mac, v0.4.4+ can preserve a dedicated local code-signing identity across automatic updates. This is not notarization and does not bypass macOS permission controls. It may avoid repeated consent requests, but verify on your own macOS version.

1. Update to v0.4.4 or newer first. Quit Maccer from its menu bar.
2. Open Keychain Access, select the login keychain, then Keychain Access → Certificate Assistant → Create a Certificate.
3. Name it exactly **Maccer Local Signing**, select **Self Signed Root** as identity type and **Code Signing** as certificate type. Choose a suitable validity period. Keep the key in your login keychain; do not share or upload it. If signing reports an untrusted certificate, review its Code Signing trust setting in Keychain Access; don't enable unrelated trust policies.
4. In Terminal, run:
   ```sh
   codesign --force --sign "Maccer Local Signing" --timestamp=none /Applications/Maccer.app
   codesign --verify --strict /Applications/Maccer.app
   codesign -d -r- /Applications/Maccer.app
   ```
   Allow the system codesign tool to use your dedicated private key if asked.
5. Open Maccer from Applications and grant Accessibility/Input Monitoring again if needed. This is the one-time change of signing identity.

Future updater installations of verified ad-hoc GitHub releases use the installed certificate's exact fingerprint, and verify that the old and replacement designated requirements match mutually before replacing the app. If signing fails or the certificate is unavailable, the existing app stays installed. Keychain may ask for access to the signing key. Do not delete the certificate, and do not replace it with a new certificate with the same name: the identity is the key/certificate, not its label. If an official Developer ID release becomes available, migrate manually rather than stripping the publisher signature. A manually downloaded ad-hoc ZIP must be re-signed before replacing a locally signed install.

This feature is opt-in by signing the installed copy. It never edits TCC, creates signing keys, changes trust settings, or exports credentials.

Update checks bypass local HTTP caches and use a fresh query on the official latest-release lookup URL to avoid stale intermediate-cache redirects. Maccer resolves that page to a validated stable tag before using the anonymous REST API quota. The fresh query does not change or relax release asset URL, checksum, ZIP, signature or local signing continuity checks. Errors identify the request stage and HTTP status.

Permission status, repair links and retry are grouped in a single Permissions submenu between separators. Maccer starts its event tap only after Accessibility, Input Monitoring and event-posting preflights all succeed, its entire event mask is authorized, and no keys, buttons or protected system UI are active. It defers activation while the menu is open and stops before sleep. It suspends its tap in System Settings, authorization applications, inactive sessions and Secure Input, and waits for neutral input before resuming. Before consuming a matched shortcut it rechecks authorization and rejects a callback whose lookup already exceeded its 80 ms budget. It does not automatically re-enable an unexpectedly disabled tap. If macOS disables the event tap, Maccer stops instead of automatically re-enabling it; use Retry Event Tap or pause/resume to restart it. Maccer does not display its own permission dialogs or automatically open System Settings. The repair actions open the appropriate macOS privacy pane after the menu closes. macOS may still require consent.

Maccer remembers the fingerprint of an already opted-in, validated local signing identity. If a manually installed ad-hoc copy replaced it, subsequent verified ad-hoc updates restore that exact identity instead of silently abandoning it. The Updates status shows whether local signing is active. If intentionally switching to ad-hoc signing, use the Forget remembered local signing identity action in Updates when available. The manually replaced copy itself may need reauthorization until the original identity is restored.


## Hardware compatibility (optional)

Native Maccer remains the default, driverless Core Graphics remapper. macOS Secure Input can prevent its keyboard event tap from receiving shortcuts, including in password fields. Maccer does not disable Secure Input or attempt to read protected input.

If you already use an approved external HID remapper such as Karabiner-Elements, choose **Input backend → Use external HID remapper…**. Maccer stops its own event tap entirely and remembers this choice across restarts. Use your existing external profile; Maccer does not start services, seize devices, install drivers, or change external profiles. Native rule edits are not automatically synchronized. Before returning to native Maccer, disable overlapping external remaps.

**Export enabled rules for Karabiner…** saves an optional complex-modifications asset for manual review and import. Rules using the native editable-field safety check are omitted and listed explicitly rather than weakening their safeguards. Shell commands are included as configured; review before enabling. This is interoperability with an existing hardware remapper, not an independent Maccer HID implementation.

### Independent HID development preview

An experimental [independent HID pilot](Tools/HIDPilot/README.md) shares Maccer's native rules and uses the standalone approved virtual HID daemon directly, without Karabiner-Elements' rule engine. Choose Input backend → Independent HID preview to select up to four compatible external keyboard/pointer interfaces and copy the explicit administrator command. The bundled helper is a bounded test tool, not a production backend. Native remapping returns after the helper releases its interlock or the two-minute authorization window expires. Recovery on app restart never activates the native backend while the helper owns the interlock. The helper supports keyboard sequences, local variables, tap-alone identity modifiers, virtual Fn output, standard consumer/system-control and pointing reports, and basic modifier-aware pointer remaps. A scoped local broker resolves supported one-shot application/system/shell actions in the GUI user session and fresh AX focus checks for keyboard rules; privileged execution is never supported. Both native and independent HID backends route the three exact recognized Finder permanent-delete rules through one shared unprivileged guarded selection transaction instead of their shell commands. A timed-out or ambiguous selection is refused, and the original rule document remains unchanged. They require fresh agreement between Accessibility and Finder, existing Automation consent (requested only via Permissions → Allow Finder Automation…), and pinned filesystem identity; ambiguous selections or unsafe objects are refused. Unsupported vendor input interfaces are rejected. The administrator command is bound to a one-use live permit for the exact devices, rule snapshot and application scope; a kernel-authenticated startup handshake must succeed before opening input; quitting, sleep, changing rules/scope or ending the session revokes it. Updates defer during an independent HID session. The default native backend does not seize physical devices or start a privileged helper.
