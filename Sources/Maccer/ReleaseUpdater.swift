import AppKit
import CryptoKit
import Foundation
import MaccerCore

/// Public GitHub releases: no credentials, CLI or third-party updater runtime.
final class ReleaseUpdater {
    private let repo = "websterwh/maccer"
    private var timer: Timer?
    private var busy = false
    private var offeredTag: String?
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

    func configure(automatic: Bool) {
        timer?.invalidate()
        timer = nil
        guard automatic else { return }
        let next = Timer(timeInterval: 86400, repeats: true) { [weak self] _ in self?.check(manual: false) }
        timer = next
        RunLoop.main.add(next, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.timer != nil else { return }
            self.check(manual: false)
        }
    }

    func check(manual: Bool) {
        guard !busy else { return }
        busy = true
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
                guard latest > installed else {
                    if manual { self.inform("Maccer is up to date", "Installed version: \(current)") }
                    return
                }
                guard manual || (self.timer != nil && self.offeredTag != release.tag_name) else { return }
                self.offeredTag = release.tag_name
                self.offer(release)
            } catch {
                if manual { self.inform("Could not check for updates", error.localizedDescription) }
            }
        }
    }

    private func offer(_ release: Release) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Maccer \(release.tag_name) is available"
        let local = (try? LocalSigning.fingerprint(Bundle.main.bundleURL)) != nil
        let signingNote = local
            ? "\n\nThis copy uses your Maccer Local Signing certificate. The updater will re-sign the verified download with that exact local identity before installing it. Keychain may request approval."
            : "\n\nAd-hoc signed builds may require renewed macOS privacy permission after an update."
        alert.informativeText = "Download the GitHub release, verify its checksum and code signature, then install and restart Maccer? Your remapping configuration stays in Application Support." + signingNote
        alert.addButton(withTitle: "Download and install")
        alert.addButton(withTitle: "Later")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let installed = Bundle.main.bundleURL.standardizedFileURL
        let pid = ProcessInfo.processInfo.processIdentifier
        // check() clears busy on returning; set it again on the next run-loop turn.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.busy else { return }
            self.busy = true
            Task { @MainActor in
                defer { self.busy = false }
                do {
                    let stage = try await self.prepare(release, installed: installed)
                    do {
                        try self.install(stage: stage, installed: installed, pid: pid)
                        NSApp.terminate(nil)
                    } catch {
                        try? FileManager.default.removeItem(at: stage)
                        throw error
                    }
                } catch { self.inform("Could not install update", error.localizedDescription) }
            }
        }
    }

    private func request(_ url: URL, current: String? = nil) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("Maccer/\(current ?? "updater")", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func latestRelease(current: String) async throws -> Release {
        do {
            let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
            var req = request(url, current: current)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: req)
            try Self.checkResponse(response, stage: "Release API")
            return try JSONDecoder().decode(Release.self, from: data)
        } catch {
            let apiError = error.localizedDescription
            // GitHub's public latest-release page redirects to the stable tag.
            // It does not need a token or the REST API's anonymous rate budget.
            do {
                let url = URL(string: "https://github.com/\(repo)/releases/latest")!
                var req = request(url, current: current)
                req.httpMethod = "HEAD"
                let (_, response) = try await session.data(for: req)
                try Self.checkResponse(response, stage: "Release page fallback")
                guard let finalURL = response.url,
                      let tag = ReleaseVersion.githubReleaseTag(finalURL, repository: repo) else {
                    throw RuleError.invalid("GitHub did not redirect to a valid stable release tag.")
                }
                let assets = ["Maccer.zip", "Maccer.zip.sha256"].map { name in
                    Release.Asset(name: name, browser_download_url: URL(string: "https://github.com/\(repo)/releases/download/\(tag)/\(name)")!)
                }
                return Release(tag_name: tag, draft: false, prerelease: false, assets: assets)
            } catch {
                throw RuleError.invalid("\(apiError)\n\nFallback: \(error.localizedDescription)")
            }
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
                if team == "not set", let fingerprint = try LocalSigning.fingerprint(installed) {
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
                    try LocalSigning.verifyContinuity(previous: installed, replacement: app, fingerprint: fingerprint)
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
        pid="$1"; stage="$2"; app="$3"
        new="$stage/extracted/Maccer.app"
        backup="$stage/previous.app"
        i=0
        while /bin/kill -0 "$pid" 2>/dev/null; do
          i=$((i+1)); [ "$i" -lt 150 ] || exit 1
          /bin/sleep 0.2
        done
        /bin/mv "$app" "$backup"
        if ! /bin/mv "$new" "$app"; then
          /bin/mv "$backup" "$app"
          /usr/bin/open -n "$app" || true
          exit 1
        fi
        if ! /usr/bin/open -n "$app"; then
          /bin/mv "$app" "$stage/failed.app"
          /bin/mv "$backup" "$app"
          /usr/bin/open -n "$app" || true
          exit 1
        fi
        /bin/rm -rf "$stage"
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "maccer-update", String(pid), stage.path, installed.path]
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
