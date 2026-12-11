import AppKit
import Carbon
import CoreGraphics
import CryptoKit
import Foundation
import MaccerCore

/// Public GitHub releases: no credentials, CLI or third-party updater runtime.
final class ReleaseUpdater {
    private let repo = "websterwh/maccer"
    private var timer: Timer?
    private var busy = false
    var isBusy: Bool { busy }
    var installationAllowed: () -> Bool = { true }
    private var schedule = UpdateSchedule()
    private var automaticInstall = false
    private var progress = ""
    private let defaults = UserDefaults.standard
    private var receipt: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Maccer/update-result.txt")
    }
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }()
    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
    }

    func configure(automatic: Bool, installAutomatically: Bool = false) {
        LocalSigning.rememberInstalledIdentity(Bundle.main.bundleURL)
        consumeInstallReceipt()
        timer?.invalidate()
        timer = nil
        automaticInstall = automatic && installAutomatically
        schedule.configure(enabled: automatic, now: Date())
        guard automatic else { return }
        let next = Timer(timeInterval: 300, repeats: true) { [weak self] _ in self?.checkIfDue() }
        timer = next
        RunLoop.main.add(next, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.timer != nil else { return }
            self.checkIfDue()
        }
    }

    func checkIfDue() {
        if schedule.isDue(at: Date()) { check(manual: false) }
    }

    private func record(_ result: String) {
        defaults.set(Date(), forKey: "lastUpdateCheck")
        defaults.set(result, forKey: "lastUpdateResult")
    }

    private func consumeInstallReceipt() {
        if let result = try? String(contentsOf: receipt, encoding: .utf8) {
            defaults.set(result.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "lastUpdateInstallResult")
            try? FileManager.default.removeItem(at: receipt)
        }
    }

    func showStatus() {
        consumeInstallReceipt()
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let last = (defaults.object(forKey: "lastUpdateCheck") as? Date).map(formatter.string(from:)) ?? "Not checked yet"
        let next = schedule.nextCheck.map(formatter.string(from:)) ?? "Automatic checks off"
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        let result = busy ? progress : defaults.string(forKey: "lastUpdateResult") ?? "No result recorded"
        let installation = defaults.string(forKey: "lastUpdateInstallResult").map { "\n\nLast installation: \($0)" } ?? ""
        let signing = (try? LocalSigning.fingerprint(Bundle.main.bundleURL)) != nil
            ? "Local signing active"
            : LocalSigning.rememberedFingerprint != nil
                ? "Remembered local identity — restored on next compatible update"
                : "No local signing identity"
        inform("Maccer update status", "Installed: \(current)\nSigning: \(signing)\nLast check: \(last)\nNext check: \(next)\nAutomatic installation: \(automaticInstall ? "On" : "Off — ask before installing")\n\n\(result)" + installation)
    }

    private func idleForUpdate() -> Bool {
        !IsSecureEventInputEnabled() &&
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) >= 60 &&
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown) >= 60 &&
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .rightMouseDown) >= 60 &&
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel) >= 60
    }

    func check(manual: Bool) {
        guard !busy else {
            if manual { inform("Update already in progress", progress) }
            return
        }
        busy = true
        progress = "Checking GitHub for the latest release…"
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.busy = false }
            do {
                let release = try await self.latestRelease(current: current)
                let names = Set(release.assets.map(\.name))
                guard !release.draft, !release.prerelease,
                      let latest = ReleaseVersion(release.tag_name), let installed = ReleaseVersion(current),
                      names.contains("Maccer.zip"), names.contains("Maccer.zip.sha256") else {
                    throw RuleError.invalid("No complete stable release is available.")
                }
                self.schedule.completed(success: true, now: Date())
                guard latest > installed else {
                    self.record("Up to date — latest stable release: \(release.tag_name)")
                    if manual { self.inform("Maccer is up to date", "Installed version: \(current)") }
                    return
                }
                self.record("Update available: \(release.tag_name)")
                guard manual || (self.timer != nil && self.schedule.canOffer(tag: release.tag_name, now: Date())) else { return }
                guard self.installationAllowed() else {
                    self.record("Update available: \(release.tag_name) — waiting for the hardware session to end")
                    self.schedule.retrySoon(now: Date())
                    return
                }
                if !manual && (IsSecureEventInputEnabled() || (self.automaticInstall && !self.idleForUpdate())) {
                    self.record("Update available: \(release.tag_name) — waiting for idle input")
                    self.schedule.retrySoon(now: Date())
                    return
                }
                await self.offer(release, ask: manual || !self.automaticInstall)
            } catch {
                self.schedule.completed(success: false, now: Date())
                self.record("Check failed: \(error.localizedDescription)")
                if manual { self.inform("Could not check for updates", error.localizedDescription) }
            }
        }
    }

    @MainActor private func offer(_ release: Release, ask: Bool) async {
        if ask {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Maccer \(release.tag_name) is available"
            let local = (try? LocalSigning.fingerprint(Bundle.main.bundleURL)) != nil || LocalSigning.rememberedFingerprint != nil
            let signingNote = local
                ? "\n\nThis copy uses your Maccer Local Signing certificate. The updater will re-sign the verified download with that exact local identity before installing it. Keychain may request approval."
                : "\n\nAd-hoc signed builds may require renewed macOS privacy permission after an update."
            alert.informativeText = "Download the GitHub release, verify its checksum and code signature, then install and restart Maccer? Your remapping configuration stays in Application Support." + signingNote
            alert.addButton(withTitle: "Download and install")
            alert.addButton(withTitle: "Later")
            guard alert.runModal() == .alertFirstButtonReturn else {
                schedule.postpone(tag: release.tag_name, now: Date())
                record("Update available: \(release.tag_name) — postponed")
                return
            }
        }
        let installed = Bundle.main.bundleURL.standardizedFileURL
        let pid = ProcessInfo.processInfo.processIdentifier
        guard installationAllowed(), ask || (automaticInstall && idleForUpdate()) else {
            schedule.retrySoon(now: Date())
            return
        }
        progress = "Downloading and verifying \(release.tag_name)…"
        do {
            let stage = try await prepare(release, installed: installed)
            do {
                if !installationAllowed() || (!ask && (!automaticInstall || !idleForUpdate())) {
                    try? FileManager.default.removeItem(at: stage)
                    record("Update verified; installation deferred until idle")
                    schedule.retrySoon(now: Date())
                    return
                }
                try install(stage: stage, installed: installed, pid: pid)
                defaults.set("Installation started: \(release.tag_name)", forKey: "lastUpdateInstallResult")
                NSApp.terminate(nil)
            } catch {
                try? FileManager.default.removeItem(at: stage)
                throw error
            }
        } catch {
            defaults.set("Installation failed: \(error.localizedDescription)", forKey: "lastUpdateInstallResult")
            record("Installation failed: \(error.localizedDescription)")
            schedule.completed(success: false, now: Date())
            if ask { inform("Could not install update", error.localizedDescription) }
        }
    }

    private func request(_ url: URL, current: String? = nil) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("Maccer/\(current ?? "updater")", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func latestRelease(current: String) async throws -> Release {
        // Prefer the public stable release page, which does not consume
        // the anonymous REST API request quota. Some networks block HEAD.
        var errors: [String] = []
        for method in ["HEAD", "GET"] {
            do {
                let url = ReleaseVersion.githubLatestURL(repository: repo)
                var req = request(url, current: current)
                req.httpMethod = method
                let (_, response) = try await session.data(for: req)
                try Self.checkResponse(response, stage: "Release page (\(method))")
                guard let finalURL = response.url,
                      let tag = ReleaseVersion.githubReleaseTag(finalURL, repository: repo) else {
                    throw RuleError.invalid("GitHub did not redirect to a valid stable release tag.")
                }
                let assets = ["Maccer.zip", "Maccer.zip.sha256"].map { name in
                    Release.Asset(name: name, browser_download_url: URL(string: "https://github.com/\(repo)/releases/download/\(tag)/\(name)")!)
                }
                return Release(tag_name: tag, draft: false, prerelease: false, assets: assets)
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        do {
            let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
            var req = request(url, current: current)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: req)
            try Self.checkResponse(response, stage: "Release API fallback")
            return try JSONDecoder().decode(Release.self, from: data)
        } catch {
            errors.append(error.localizedDescription)
            throw RuleError.invalid(errors.joined(separator: "\n\n"))
        }
    }

    private static func checkResponse(_ response: URLResponse, stage: String) throws {
        guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else {
            throw RuleError.invalid("\(stage): expected an HTTPS response.")
        }
        guard (200...299).contains(http.statusCode) else {
            var detail = "\(stage): HTTP \(http.statusCode) (\(HTTPURLResponse.localizedString(forStatusCode: http.statusCode)))"
            if http.statusCode == 403 || http.statusCode == 429 {
                if http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
                    detail += ". GitHub's anonymous API rate limit was exhausted."
                } else {
                    detail += ". GitHub or a network intermediary may be limiting requests."
                }
                if let retry = http.value(forHTTPHeaderField: "Retry-After"), let seconds = Int(retry), seconds >= 0 {
                    detail += " Retry-After: \(seconds) seconds."
                }
            }
            throw RuleError.invalid(detail)
        }
    }

    private func assetURL(_ release: Release, name: String) throws -> URL {
        let expected = "https://github.com/\(repo)/releases/download/\(release.tag_name)/\(name)"
        guard let url = release.assets.first(where: { $0.name == name })?.browser_download_url,
              url.absoluteString == expected else { throw RuleError.invalid("Unexpected release asset URL.") }
        return url
    }

    private func prepare(_ release: Release, installed: URL) async throws -> URL {
        let fm = FileManager.default
        let parent = installed.deletingLastPathComponent()
        guard installed.pathExtension == "app", !installed.path.contains("/AppTranslocation/"),
              !installed.path.hasPrefix("/Volumes/"), fm.isWritableFile(atPath: parent.path) else {
            throw RuleError.invalid("Move Maccer.app to a writable Applications folder before updating.")
        }
        let stage = parent.appendingPathComponent(".maccer-update-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let checksumURL = try assetURL(release, name: "Maccer.zip.sha256")
            let (checksumData, checksumResponse) = try await session.data(for: request(checksumURL))
            try Self.checkResponse(checksumResponse, stage: "Checksum download")
            guard checksumData.count <= 1024, let checksum = String(data: checksumData, encoding: .utf8) else {
                throw RuleError.invalid("Invalid checksum file.")
            }
            let expected = checksum.split(whereSeparator: \.isWhitespace).first.map(String.init)?.lowercased() ?? ""
            guard expected.count == 64, expected.allSatisfy({ $0.isHexDigit }) else { throw RuleError.invalid("Invalid release checksum.") }
            let asset = try assetURL(release, name: "Maccer.zip")
            let (download, response) = try await session.download(for: request(asset))
            try Self.checkResponse(response, stage: "App download")
            let zip = stage.appendingPathComponent("Maccer.zip")
            try fm.moveItem(at: download, to: zip)
            // Hash, unzip, and verify off the input event tap's main run loop.
            let tag = release.tag_name
            let remembered = LocalSigning.rememberedFingerprint
            try await Task.detached(priority: .utility) {
                let file = try FileHandle(forReadingFrom: zip)
                defer { try? file.close() }
                var hash = SHA256()
                while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty { hash.update(data: bytes) }
                let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
                guard actual == expected else { throw RuleError.invalid("Release checksum mismatch.") }
                let extracted = stage.appendingPathComponent("extracted", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
                _ = try Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, extracted.path])
                let app = extracted.appendingPathComponent("Maccer.app", isDirectory: true)
                guard let bundle = Bundle(url: app), bundle.bundleIdentifier == "com.websterwh.maccer",
                      let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                      let downloaded = ReleaseVersion(version), downloaded == ReleaseVersion(tag) else {
                    throw RuleError.invalid("The downloaded app does not match the release.")
                }
                _ = try Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
                let info = try Self.run("/usr/bin/codesign", ["-dv", "--verbose=4", installed.path])
                guard let signatureInfo = String(data: info, encoding: .utf8),
                      let line = signatureInfo.split(separator: "\n").first(where: { $0.hasPrefix("TeamIdentifier=") }) else {
                    throw RuleError.invalid("Could not identify the installed app signature.")
                }
                let team = String(line.dropFirst("TeamIdentifier=".count))
                let currentLocal = try LocalSigning.fingerprint(installed)
                let isAdHoc = signatureInfo.split(separator: "\n").contains("Signature=adhoc")
                if team == "not set", let fingerprint = currentLocal ?? (isAdHoc ? remembered : nil) {
                    // Do not overwrite a publisher-signed release with a local
                    // signature. Switching to Developer ID requires a manual
                    // migration with explicit approval.
                    let releaseInfo = try Self.run("/usr/bin/codesign", ["-dv", "--verbose=4", app.path])
                    guard let description = String(data: releaseInfo, encoding: .utf8),
                          description.split(separator: "\n").contains("Signature=adhoc") else {
                        throw RuleError.invalid("This release is no longer ad-hoc signed. Install the publisher-signed release manually to migrate signing identities.")
                    }
                    // Only after the official release URL, checksum, bundle
                    // version, identifier and signature have been checked.
                    _ = try Self.run("/usr/bin/codesign", ["--force", "--sign", fingerprint, "--timestamp=none", app.path])
                    _ = try Self.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
                    if currentLocal != nil {
                        try LocalSigning.verifyContinuity(previous: installed, replacement: app, fingerprint: fingerprint)
                    } else {
                        try LocalSigning.verifyRestoration(replacement: app, fingerprint: fingerprint)
                    }
                } else if team != "not set" {
                    guard team.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else {
                        throw RuleError.invalid("Unexpected signing team.")
                    }
                    let requirement = "anchor apple generic and identifier \"com.websterwh.maccer\" and certificate leaf[subject.OU] = \"\(team)\""
                    _ = try Self.run("/usr/bin/codesign", ["--verify", "--strict", "-R", requirement, app.path])
                }
            }.value
            return stage
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }

    private func install(stage: URL, installed: URL, pid: Int32) throws {
        // Keep the old bundle until Launch Services accepts the replacement.
        // The helper waits for this process to release its input tap and lock.
        let script = """
        set -eu
        pid="$1"; stage="$2"; app="$3"; receipt="$4"
        new="$stage/extracted/Maccer.app"
        backup="$stage/previous.app"
        report_failure() {
          printf '%s\\n' "$1" > "$receipt" || true
        }
        i=0
        while /bin/kill -0 "$pid" 2>/dev/null; do
          i=$((i+1)); [ "$i" -lt 150 ] || { report_failure "Installation failed: Maccer did not exit."; exit 1; }
          /bin/sleep 0.2
        done
        if ! /bin/mv "$app" "$backup"; then
          report_failure "Installation failed: could not move the installed app."
          /usr/bin/open -n "$app" || true
          exit 1
        fi
        if ! /bin/mv "$new" "$app"; then
          report_failure "Installation failed: could not move the replacement app. Previous copy: $backup"
          /bin/mv "$backup" "$app"
          /usr/bin/open -n "$app" || true
          exit 1
        fi
        report_failure "Replacement installed; restart requested."
        if ! /usr/bin/open -n "$app"; then
          report_failure "Installation failed: Launch Services rejected the replacement. Previous copy: $backup"
          /bin/mv "$app" "$stage/failed.app"
          /bin/mv "$backup" "$app"
          /usr/bin/open -n "$app" || true
          exit 1
        fi
        /bin/rm -rf "$stage"
        """
        let process = Process()
        try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "maccer-update", String(pid), stage.path, installed.path, receipt.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private static func run(_ executable: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw RuleError.invalid("\(URL(fileURLWithPath: executable).lastPathComponent) failed (exit \(process.terminationStatus))." + (detail.isEmpty ? "" : "\n" + String(detail.suffix(1500))))
        }
        return data
    }

    private func inform(_ title: String, _ detail: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }
}
