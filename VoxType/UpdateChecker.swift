import AppKit
import Combine
import Darwin
import Foundation
import os
import SwiftUI
import UserNotifications

struct UpdateVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    var description: String { "\(major).\(minor).\(patch)" }

    init(major: Int, minor: Int = 0, patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init?(parsing raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix(UpdateChecker.tagPrefix) {
            s = String(s.dropFirst(UpdateChecker.tagPrefix.count))
        } else if s.hasPrefix("v") || s.hasPrefix("V") {
            s = String(s.dropFirst())
        }
        guard !s.isEmpty else { return nil }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(3)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                  let n = Int(part), n >= 0 else { return nil }
            nums.append(n)
        }
        major = nums[0]
        minor = nums.count > 1 ? nums[1] : 0
        patch = nums.count > 2 ? nums[2] : 0
    }

    static func < (lhs: UpdateVersion, rhs: UpdateVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

struct UpdateRelease: Equatable, Sendable {
    let version: UpdateVersion
    let tagName: String
    let title: String
    let notes: String
    let downloadURL: URL
    let assetName: String
    let assetSize: Int64
    let pageURL: URL
    let publishedAt: Date?
}

enum UpdatePhase: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    case available(UpdateRelease)
    case downloading(Double)
    case installing
    case failed(String)
}

enum UpdateError: LocalizedError, Sendable {
    case invalidResponse(Int)
    case rateLimited
    case untrustedDownloadURL
    case notWritable(String)
    case extractionFailed(String)
    case bundleNotFound
    case bundleVerificationFailed
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse(let code): "Update server returned HTTP \(code)."
        case .rateLimited: "GitHub API rate limit reached. Try again later."
        case .untrustedDownloadURL: "Release download URL is not on a trusted GitHub host."
        case .notWritable(let dir): "Cannot write to \(dir). Move Nodio.app to Applications or download manually."
        case .extractionFailed(let detail): "Could not unpack update\(detail.isEmpty ? "." : ": \(detail)")"
        case .bundleNotFound: "Downloaded update did not contain Nodio.app."
        case .bundleVerificationFailed: "Downloaded Nodio.app failed bundle verification."
        case .launchFailed(let detail): "Could not start updater helper: \(detail)"
        }
    }
}

/// Parses public releases from `its-ash/homebrew-tap` (tag prefix `nodio-v`)
/// so auto-update and direct downloads work while the Nodio source repo is private.
enum UpdateChecker {
    static let releasesAPIURL = URL(string: "https://api.github.com/repos/its-ash/homebrew-tap/releases?per_page=30")!
    static let releasesPageURL = URL(string: "https://github.com/its-ash/homebrew-tap/releases")!
    static let tagPrefix = "nodio-v"
    static let expectedBundleID = "com.nodio.app"

    private struct GHRelease: Decodable {
        let tag_name: String
        let name: String?
        let body: String?
        let html_url: String
        let draft: Bool
        let prerelease: Bool
        let published_at: String?
        let assets: [GHAsset]
    }

    private struct GHAsset: Decodable {
        let name: String
        let size: Int64
        let browser_download_url: String
    }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    static var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    static func parseVersion(fromTag tag: String, prefix: String = tagPrefix) -> UpdateVersion? {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
        let suffix = String(trimmed.dropFirst(prefix.count))
        guard !suffix.isEmpty, suffix.first?.isNumber == true else { return nil }
        return UpdateVersion(parsing: suffix)
    }

    static func isValidDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return false }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }

    static func latestRelease(from data: Data) throws -> UpdateRelease? {
        let releases = try JSONDecoder().decode([GHRelease].self, from: data)
        let iso = ISO8601DateFormatter()
        var best: UpdateRelease?

        for rel in releases {
            guard !rel.draft, !rel.prerelease else { continue }
            guard let version = parseVersion(fromTag: rel.tag_name) else { continue }
            guard let pageURL = URL(string: rel.html_url), pageURL.scheme?.lowercased() == "https" else { continue }

            let preferredDMG = "Nodio-\(version)-macos.dmg"
            let preferredZip = "Nodio-\(version)-macos.zip"
            let chosenAsset = rel.assets.first(where: { $0.name == preferredDMG })
                ?? rel.assets.first(where: { $0.name == preferredZip })
                ?? rel.assets.first(where: { $0.name.lowercased() == "nodio.dmg" })
                ?? rel.assets.first(where: {
                    let n = $0.name.lowercased()
                    return n.contains("nodio") && (n.hasSuffix(".dmg") || n.hasSuffix(".zip"))
                })
                ?? rel.assets.first(where: {
                    let n = $0.name.lowercased()
                    return n.hasSuffix(".dmg") || n.hasSuffix(".zip")
                })

            guard let asset = chosenAsset,
                  let dlURL = URL(string: asset.browser_download_url),
                  isValidDownloadURL(dlURL) else { continue }

            let title = rel.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = UpdateRelease(
                version: version,
                tagName: rel.tag_name,
                title: (title?.isEmpty == false ? title! : "Nodio \(version)"),
                notes: (rel.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                downloadURL: dlURL,
                assetName: asset.name,
                assetSize: asset.size,
                pageURL: pageURL,
                publishedAt: rel.published_at.flatMap { iso.date(from: $0) }
            )
            if best == nil || candidate.version > best!.version { best = candidate }
        }
        return best
    }

    static func availableUpdate(from data: Data, currentVersion: String = currentVersion) throws -> UpdateRelease? {
        guard let latest = try latestRelease(from: data) else { return nil }
        guard let current = UpdateVersion(parsing: currentVersion) else { return latest }
        return latest.version > current ? latest : nil
    }

    static func findAppBundle(in dir: URL, named appName: String = "Nodio.app") -> URL? {
        let direct = dir.appendingPathComponent(appName)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: direct.path, isDirectory: &isDir), isDir.boolValue {
            return direct
        }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return nil }
        for entry in entries {
            if entry.lastPathComponent == appName { return entry }
            let nested = entry.appendingPathComponent(appName)
            if FileManager.default.fileExists(atPath: nested.path, isDirectory: &isDir), isDir.boolValue {
                return nested
            }
        }
        return nil
    }

    static func verifyStagedApp(at appURL: URL, expectedBundleID: String = expectedBundleID) -> Bool {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String,
              bundleID == expectedBundleID,
              let execName = plist["CFBundleExecutable"] as? String,
              !execName.isEmpty else { return false }
        let execURL = appURL.appendingPathComponent("Contents/MacOS/\(execName)")
        return FileManager.default.isExecutableFile(atPath: execURL.path)
    }

    static func swapShellScript() -> String {
        """
        pid="$1"
        src="$2"
        dst="$3"
        work="$4"
        log="$5"
        trap '' HUP
        if [ -n "$log" ]; then exec >>"$log" 2>&1; fi
        say() { echo "$(/bin/date '+%Y-%m-%d %H:%M:%S') $*"; }
        relaunch() {
          n=0
          until /usr/bin/open "$dst"; do
            n=$((n + 1))
            if [ "$n" -ge 5 ]; then say "relaunch failed"; return 1; fi
            /bin/sleep 1
          done
          say "relaunched $dst"
        }
        say "waiting for pid $pid"
        i=0
        while kill -0 "$pid" 2>/dev/null; do
          i=$((i + 1))
          if [ "$i" -ge 300 ]; then
            say "app did not quit; update cancelled"
            /bin/rm -rf "$work"
            exit 1
          fi
          /bin/sleep 0.2
        done
        old="$dst.old.$$"
        if [ -e "$dst" ] && ! /bin/mv "$dst" "$old"; then
          say "cannot move $dst"
          /bin/rm -rf "$work"
          relaunch
          exit 1
        fi
        if /bin/mv "$src" "$dst" 2>/dev/null || /usr/bin/ditto "$src" "$dst"; then
          /bin/rm -rf "$old"
          say "installed $dst"
        else
          say "install failed; restoring previous version"
          /bin/rm -rf "$dst"
          if [ -e "$old" ]; then /bin/mv "$old" "$dst"; fi
          /bin/rm -rf "$work"
          relaunch
          exit 1
        fi
        /usr/bin/xattr -cr "$dst" 2>/dev/null || true
        /bin/rm -rf "$work"
        relaunch
        """
    }
}

private final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<URLResponse, Error>?
        var finished = false
        var lastFraction: Double = -1
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let destinationURL: URL
    private let expectedSizeFallback: Int64
    private let onProgress: @Sendable (Double) -> Void

    init(destinationURL: URL, expectedSizeFallback: Int64, onProgress: @escaping @Sendable (Double) -> Void) {
        self.destinationURL = destinationURL
        self.expectedSizeFallback = expectedSizeFallback
        self.onProgress = onProgress
    }

    func setContinuation(_ c: CheckedContinuation<URLResponse, Error>) {
        lock.withLock { $0.continuation = c }
    }

    private func finish(with result: Result<URLResponse, Error>) {
        let cont: CheckedContinuation<URLResponse, Error>? = lock.withLock { state in
            guard !state.finished else { return nil }
            state.finished = true
            let c = state.continuation
            state.continuation = nil
            return c
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData _: Int64, totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64
    ) {
        let total = expected > 0 ? expected : expectedSizeFallback
        guard total > 0 else { return }
        let frac = min(1.0, max(0.0, Double(written) / Double(total)))
        let report = lock.withLock { state -> Bool in
            if frac - state.lastFraction >= 0.015 || frac >= 1.0 {
                state.lastFraction = frac
                return true
            }
            return false
        }
        if report { onProgress(frac) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(with: .failure(UpdateError.invalidResponse(http.statusCode)))
            return
        }
        do {
            let fm = FileManager.default
            try? fm.removeItem(at: destinationURL)
            try fm.moveItem(at: location, to: destinationURL)
            guard let resp = downloadTask.response else {
                finish(with: .failure(UpdateError.invalidResponse(0)))
                return
            }
            onProgress(1.0)
            finish(with: .success(resp))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(with: .failure(error))
        } else {
            finish(with: .failure(UpdateError.invalidResponse(0)))
        }
    }
}

@MainActor
final class UpdateService: ObservableObject {
    static let shared = UpdateService()

    private static let lastCheckKey = "com.nodio.app.lastUpdateCheck"
    private static let checkIntervalSeconds: TimeInterval = 6 * 3600
    private static let initialDelaySeconds: UInt64 = 15

    @Published private(set) var phase: UpdatePhase = .idle
    @Published private(set) var availableRelease: UpdateRelease?
    @Published private(set) var lastCheckedAt: Date?

    /// Returns false while recording/transcribing so automatic installs never interrupt dictation.
    var canAutoInstallNow: () -> Bool = { true }

    private let settings = AppSettings.shared
    private let defaults = UserDefaults.standard
    private var scheduleTask: Task<Void, Never>?
    private var activeTask: Task<Void, Never>?
    private var bag = Set<AnyCancellable>()
    private var pendingAutoInstall = false
    private var notifiedVersion: String?

    var currentVersion: String { UpdateChecker.currentVersion }
    var currentBuild: String { UpdateChecker.currentBuild }

    var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .installing: true
        default: false
        }
    }

    private init() {
        let ts = defaults.double(forKey: Self.lastCheckKey)
        lastCheckedAt = ts > 0 ? Date(timeIntervalSince1970: ts) : nil

        settings.$autoUpdateCheck.dropFirst().removeDuplicates()
            .sink { [weak self] on in
                guard let self else { return }
                if on { self.scheduleBackgroundChecks() }
                else { self.scheduleTask?.cancel(); self.scheduleTask = nil }
            }
            .store(in: &bag)
    }

    func start() {
        Task.detached(priority: .utility) { UpdateService.removeStaleWorkDirs() }
        guard settings.autoUpdateCheck else { return }
        scheduleBackgroundChecks()
    }

    func stop() {
        scheduleTask?.cancel()
        scheduleTask = nil
        activeTask?.cancel()
        activeTask = nil
    }

    /// Called when an active dictation finishes so a deferred auto-update can proceed safely.
    func sessionDidEnd() {
        guard pendingAutoInstall, settings.autoInstallUpdates, availableRelease != nil, !isBusy, canAutoInstallNow() else { return }
        pendingAutoInstall = false
        installAvailableUpdate()
    }

    func openReleasePage() {
        NSWorkspace.shared.open(availableRelease?.pageURL ?? UpdateChecker.releasesPageURL)
    }

    func openDirectDownload() {
        NSWorkspace.shared.open(availableRelease?.downloadURL ?? UpdateChecker.releasesPageURL)
    }

    func checkForUpdates(userInitiated: Bool = false, showWindow: Bool = true) {
        if userInitiated && showWindow {
            UpdateWindowController.shared.show()
        }
        if isBusy { return }
        let previous = phase
        if userInitiated || availableRelease == nil { phase = .checking }

        activeTask?.cancel()
        let current = currentVersion
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await Self.fetchReleasesJSON(currentVersion: current)
                guard !Task.isCancelled else { return }
                let update = try UpdateChecker.availableUpdate(from: data, currentVersion: current)
                let now = Date()
                self.lastCheckedAt = now
                self.defaults.set(now.timeIntervalSince1970, forKey: Self.lastCheckKey)

                if let update {
                    let isNewVersion = self.availableRelease?.version != update.version
                    self.availableRelease = update
                    self.phase = .available(update)
                    if !userInitiated && self.settings.autoInstallUpdates {
                        if self.canAutoInstallNow() {
                            self.installAvailableUpdate()
                        } else {
                            self.pendingAutoInstall = true
                        }
                    } else if !userInitiated, isNewVersion, self.notifiedVersion != update.version.description {
                        self.notifiedVersion = update.version.description
                        Self.postUpdateNotification(update)
                    }
                } else {
                    self.availableRelease = nil
                    self.pendingAutoInstall = false
                    self.phase = userInitiated ? .upToDate : .idle
                }
            } catch is CancellationError {
                self.phase = previous
            } catch {
                if userInitiated {
                    self.phase = .failed(error.localizedDescription)
                } else {
                    self.phase = previous
                }
            }
        }
    }

    func installAvailableUpdate() {
        guard let release = availableRelease else { return }
        switch phase {
        case .downloading, .installing: return
        default: break
        }
        guard UpdateChecker.isValidDownloadURL(release.downloadURL) else {
            phase = .failed(UpdateError.untrustedDownloadURL.localizedDescription)
            return
        }

        let targetApp = Self.resolveTargetAppURL()
        let targetParent = targetApp.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: targetParent.path) else {
            phase = .failed(UpdateError.notWritable(targetParent.path).localizedDescription)
            return
        }

        pendingAutoInstall = false
        phase = .downloading(0)

        let current = currentVersion
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            guard let self else { return }
            let workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("Nodio-update-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
                let archiveURL = workDir.appendingPathComponent(release.assetName)
                let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)

                try await Self.downloadArchive(
                    from: release.downloadURL,
                    to: archiveURL,
                    expectedSize: release.assetSize,
                    userAgent: "Nodio/\(current)"
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if case .downloading = self.phase { self.phase = .downloading(progress) }
                    }
                }
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: workDir)
                    return
                }

                self.phase = .installing

                let stagedApp = try await Task.detached(priority: .userInitiated) { () throws -> URL in
                    try Self.extractAndVerify(archiveURL: archiveURL, extractDir: extractDir)
                }.value

                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: workDir)
                    return
                }

                guard self.canAutoInstallNow() else {
                    try? FileManager.default.removeItem(at: workDir)
                    self.pendingAutoInstall = true
                    self.phase = .available(release)
                    return
                }

                try Self.launchSwapHelper(stagedApp: stagedApp, targetApp: targetApp, workDir: workDir)
                await Self.quitForRelaunch()
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: workDir)
                self.phase = self.availableRelease.map { .available($0) } ?? .idle
            } catch {
                try? FileManager.default.removeItem(at: workDir)
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func cancelDownload() {
        activeTask?.cancel()
        activeTask = nil
        pendingAutoInstall = false
        phase = availableRelease.map { .available($0) } ?? .idle
    }

    private func scheduleBackgroundChecks() {
        scheduleTask?.cancel()
        scheduleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.initialDelaySeconds))
            while !Task.isCancelled {
                guard let self, self.settings.autoUpdateCheck else { break }
                let elapsed = Date().timeIntervalSince(self.lastCheckedAt ?? .distantPast)
                if elapsed >= Self.checkIntervalSeconds {
                    self.checkForUpdates(userInitiated: false)
                }
                try? await Task.sleep(for: .seconds(Self.checkIntervalSeconds))
            }
        }
    }

    private static func postUpdateNotification(_ release: UpdateRelease) {
        let c = UNMutableNotificationContent()
        c.title = "Nodio \(release.version) is available"
        c.body = "Open Settings or the menu bar to update and restart."
        c.sound = .default
        let req = UNNotificationRequest(identifier: "nodio.update.\(release.version)", content: c, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    private static func resolveTargetAppURL() -> URL {
        if Bundle.main.bundleURL.pathExtension == "app" { return Bundle.main.bundleURL }
        return URL(fileURLWithPath: "/Applications/Nodio.app")
    }

    private nonisolated static func fetchReleasesJSON(currentVersion: String) async throws -> Data {
        var req = URLRequest(url: UpdateChecker.releasesAPIURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Nodio/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw UpdateError.invalidResponse(0) }
        if http.statusCode == 403 || http.statusCode == 429 { throw UpdateError.rateLimited }
        guard (200..<300).contains(http.statusCode) else { throw UpdateError.invalidResponse(http.statusCode) }
        return data
    }

    private nonisolated static func downloadArchive(
        from url: URL, to destinationURL: URL, expectedSize: Int64, userAgent: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 300)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let delegate = UpdateDownloadDelegate(
            destinationURL: destinationURL, expectedSizeFallback: expectedSize, onProgress: onProgress
        )
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: req)
        defer { session.finishTasksAndInvalidate() }

        _ = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                delegate.setContinuation(cont)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func extractAndVerify(archiveURL: URL, extractDir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

        if archiveURL.pathExtension.lowercased() == "dmg" {
            try extractDMG(archiveURL, to: extractDir)
        } else {
            try runTool("/usr/bin/ditto", ["-x", "-k", archiveURL.path, extractDir.path])
        }

        guard let appURL = UpdateChecker.findAppBundle(in: extractDir) else {
            throw UpdateError.bundleNotFound
        }
        guard UpdateChecker.verifyStagedApp(at: appURL) else {
            throw UpdateError.bundleVerificationFailed
        }

        _ = try? runTool("/usr/bin/xattr", ["-cr", appURL.path])
        return appURL
    }

    private nonisolated static func extractDMG(_ dmgURL: URL, to extractDir: URL) throws {
        let mountURL = extractDir.deletingLastPathComponent().appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mountURL, withIntermediateDirectories: true)

        try runTool("/usr/bin/hdiutil", [
            "attach", dmgURL.path, "-nobrowse", "-readonly", "-noverify", "-noautoopen", "-mountpoint", mountURL.path,
        ])

        defer {
            let detach = Process()
            detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            detach.arguments = ["detach", mountURL.path, "-force"]
            detach.standardOutput = FileHandle.nullDevice
            detach.standardError = FileHandle.nullDevice
            try? detach.run()
            detach.waitUntilExit()
        }

        guard let sourceApp = UpdateChecker.findAppBundle(in: mountURL) else {
            throw UpdateError.bundleNotFound
        }
        let destApp = extractDir.appendingPathComponent("Nodio.app", isDirectory: true)
        try runTool("/usr/bin/ditto", [sourceApp.path, destApp.path])
    }

    @discardableResult
    private nonisolated static func runTool(_ path: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let errPipe = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = errPipe
        try p.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw UpdateError.extractionFailed(msg)
        }
        return ""
    }

    private static func quitForRelaunch() async -> Never {
        for window in NSApp.windows {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
        }
        try? await Task.sleep(for: .milliseconds(300))
        NSApp.terminate(nil)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        exit(0)
    }

    private nonisolated static func removeStaleWorkDirs() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil) else { return }
        for url in items where url.lastPathComponent.hasPrefix("Nodio-update-") {
            try? fm.removeItem(at: url)
        }
    }

    private nonisolated static func updateLogURL() -> URL? {
        let fm = FileManager.default
        guard let lib = fm.urls(for: .libraryDirectory, in: .userDomainMask).first else { return nil }
        let dir = lib.appendingPathComponent("Logs/Nodio", isDirectory: true)
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        let url = dir.appendingPathComponent("update.log")
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 256 * 1024 {
            try? fm.removeItem(at: url)
        }
        return url
    }

    private static func launchSwapHelper(stagedApp: URL, targetApp: URL, workDir: URL) throws {
        let args = [
            "/bin/sh", "-c", UpdateChecker.swapShellScript(), "nodio-updater",
            String(getpid()), stagedApp.path, targetApp.path, workDir.path, updateLogURL()?.path ?? "",
        ]
        let env = ProcessInfo.processInfo.environment
        let vars = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]
            + ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"].compactMap { key in env[key].map { "\(key)=\($0)" } }

        let argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = vars.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else {
            throw UpdateError.launchFailed("Out of memory")
        }

        var attr: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        guard posix_spawnattr_init(&attr) == 0 else { throw UpdateError.launchFailed("posix_spawnattr_init") }
        defer { posix_spawnattr_destroy(&attr) }
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw UpdateError.launchFailed("posix_spawn_file_actions_init") }
        defer { posix_spawn_file_actions_destroy(&actions) }

        var mask = sigset_t()
        var defaults = sigset_t()
        sigemptyset(&mask)
        sigemptyset(&defaults)
        [SIGHUP, SIGINT, SIGPIPE, SIGTERM].forEach { sigaddset(&defaults, $0) }
        let flags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        var rc = posix_spawnattr_setflags(&attr, flags)
        if rc == 0 { rc = posix_spawnattr_setsigmask(&attr, &mask) }
        if rc == 0 { rc = posix_spawnattr_setsigdefault(&attr, &defaults) }
        for fd: Int32 in 0...2 where rc == 0 {
            rc = posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
        }
        guard rc == 0 else { throw UpdateError.launchFailed(String(cString: strerror(rc))) }

        var pid: pid_t = 0
        rc = posix_spawn(&pid, "/bin/sh", &actions, &attr, argv, envp)
        guard rc == 0 else { throw UpdateError.launchFailed(String(cString: strerror(rc))) }
    }
}

// MARK: - In-App Update Window

@MainActor
final class UpdateWindowController: NSObject, NSWindowDelegate {
    static let shared = UpdateWindowController()

    private var window: NSWindow?

    func show() {
        if window == nil {
            let root = UpdateWindowView { [weak self] in self?.close() }
            let w = NSWindow(contentViewController: NSHostingController(rootView: root))
            w.title = "Software Update"
            w.styleMask = [.titled, .closable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

private struct UpdateWindowView: View {
    @ObservedObject private var updater = UpdateService.shared
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(headline).font(.headline)
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            switch updater.phase {
            case .checking, .installing:
                ProgressView()
                    .progressViewStyle(.linear)
            case .downloading(let progress):
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            default:
                EmptyView()
            }

            HStack {
                Spacer()
                actions
            }
        }
        .padding(22)
        .frame(width: 340)
    }

    private var versionLabel: String {
        updater.availableRelease?.version.description ?? ""
    }

    private var headline: String {
        switch updater.phase {
        case .checking: "Checking for Updates…"
        case .upToDate, .idle:
            updater.availableRelease != nil ? "Nodio \(versionLabel) Is Available" : "Nodio Is Up to Date"
        case .available(let rel): "Nodio \(rel.version) Is Available"
        case .downloading: "Downloading Nodio \(versionLabel)…"
        case .installing: "Installing Nodio \(versionLabel)…"
        case .failed: "Update Failed"
        }
    }

    private var subtitle: String {
        switch updater.phase {
        case .checking:
            return "Checking its-ash/homebrew-tap for newer releases."
        case .upToDate, .idle:
            if let rel = updater.availableRelease {
                return availableSubtitle(rel)
            }
            return "You have version \(updater.currentVersion), which is the latest version."
        case .available(let rel):
            return availableSubtitle(rel)
        case .downloading:
            return "Downloading directly into Nodio. The app will restart automatically once installed."
        case .installing:
            return "Replacing Nodio.app and restarting automatically…"
        case .failed(let msg):
            return msg
        }
    }

    private func availableSubtitle(_ rel: UpdateRelease) -> String {
        let size = rel.assetSize > 0
            ? " (\(ByteCountFormatter.string(fromByteCount: rel.assetSize, countStyle: .file)))"
            : ""
        return "You have version \(updater.currentVersion). Download\(size) and restart Nodio now?"
    }

    @ViewBuilder private var actions: some View {
        switch updater.phase {
        case .checking:
            Button("Close", action: onClose)
        case .downloading:
            Button("Cancel") { updater.cancelDownload() }
        case .installing:
            EmptyView()
        case .available:
            Button("Later", action: onClose)
            Button("Update & Restart") { updater.installAvailableUpdate() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        case .failed:
            Button("Close", action: onClose)
            Button("Try Again") {
                if updater.availableRelease != nil {
                    updater.installAvailableUpdate()
                } else {
                    updater.checkForUpdates(userInitiated: true, showWindow: false)
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        case .upToDate, .idle:
            if updater.availableRelease != nil {
                Button("Later", action: onClose)
                Button("Update & Restart") { updater.installAvailableUpdate() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("OK", action: onClose)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}
