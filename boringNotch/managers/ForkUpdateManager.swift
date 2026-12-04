//
//  ForkUpdateManager.swift
//  boringNotch
//

import AppKit
import Combine
import CryptoKit
import Defaults
import Foundation

struct ForkReleaseManifest: Codable, Equatable, Sendable {
    let sha: String
    let shortSha: String
    let buildNumber: Int?
    let title: String
    let notes: String?
    let builtAt: String?
    let downloadURL: String
    let sha256: String
    let sizeBytes: Int64?
    let runURL: String?

    var formattedSize: String? {
        guard let sizeBytes, sizeBytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    var noteLines: [String] {
        guard let notes, !notes.isEmpty else { return [] }
        return notes
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

@MainActor
final class ForkUpdateManager: ObservableObject {
    static let shared = ForkUpdateManager()

    static let repo = "orvoss/boring.notch"
    static let releaseTag = "fork-latest"
    static let manifestBaseURL = "https://github.com/orvoss/boring.notch/releases/download/fork-latest/release.json"

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case updateAvailable
        case downloading(progress: Double)
        case installing
        case failed(String)
    }

    @Published var status: Status = .idle
    @Published var latestRelease: ForkReleaseManifest?
    @Published var lastChecked: Date?

    private var timerTask: Task<Void, Never>?
    private var checkTask: Task<Void, Never>?
    private var installTask: Task<Void, Never>?
    private var activeDownloadTask: URLSessionDownloadTask?
    private var defaultsCancellable: AnyCancellable?

    // Installed build metadata stamped into Info.plist by fork_build.yml
    var currentCommit: String? {
        guard let value = Bundle.main.infoDictionary?["ForkBuildCommit"] as? String,
              !value.isEmpty
        else { return nil }
        return value
    }

    var currentShortCommit: String? {
        if let short = Bundle.main.infoDictionary?["ForkBuildShortCommit"] as? String,
           !short.isEmpty {
            return short
        }
        return currentCommit.map { String($0.prefix(7)) }
    }

    var currentBuildNumber: Int? {
        if let num = Bundle.main.infoDictionary?["ForkBuildNumber"] as? Int {
            return num
        }
        if let str = Bundle.main.infoDictionary?["ForkBuildNumber"] as? String {
            return Int(str)
        }
        return nil
    }

    var currentBuildDate: String? {
        guard let value = Bundle.main.infoDictionary?["ForkBuildDate"] as? String,
              !value.isEmpty
        else { return nil }
        return value
    }

    var installedBuildLabel: String {
        if let short = currentShortCommit {
            if let num = currentBuildNumber {
                return "\(short) (#\(num))"
            }
            return short
        }
        return "Local build"
    }

    var isRunningFromDerivedData: Bool {
        Bundle.main.bundlePath.contains("/DerivedData/")
    }

    var hasUpdate: Bool {
        guard let latest = latestRelease else { return false }
        if let current = currentCommit {
            if latest.sha.caseInsensitiveCompare(current) == .orderedSame {
                return false
            }
            if let curNum = currentBuildNumber, let latestNum = latest.buildNumber, latestNum < curNum {
                return false
            }
            return true
        }
        return !isRunningFromDerivedData
    }

    var isChecking: Bool {
        if case .checking = status { return true }
        return false
    }

    var isDownloading: Bool {
        if case .downloading = status { return true }
        return false
    }

    var isInstalling: Bool {
        if case .installing = status { return true }
        return false
    }

    var isBusy: Bool {
        isDownloading || isInstalling
    }

    var downloadProgress: Double {
        if case .downloading(let progress) = status { return progress }
        return 0
    }

    var errorMessage: String? {
        if case .failed(let msg) = status { return msg }
        return nil
    }

    private init() {
        // Defaults.publisher emits the current value immediately; drop it so the
        // launch-time check below is the only one.
        defaultsCancellable = Defaults.publisher(.enableForkAutoUpdates)
            .dropFirst()
            .sink { [weak self] change in
                Task { @MainActor in
                    guard let self else { return }
                    if change.newValue {
                        self.startPeriodicChecks()
                        self.checkForUpdates(userInitiated: false)
                    } else {
                        self.stopPeriodicChecks()
                    }
                }
            }

        if Defaults[.enableForkAutoUpdates] {
            startPeriodicChecks()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                self?.checkForUpdates(userInitiated: false)
            }
        }
    }

    func startPeriodicChecks() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                // Check every 30 minutes (served via GitHub Releases CDN, no API rate limit)
                try? await Task.sleep(for: .seconds(30 * 60))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, !self.isBusy else { return }
                    self.checkForUpdates(userInitiated: false)
                }
            }
        }
    }

    func stopPeriodicChecks() {
        timerTask?.cancel()
        timerTask = nil
    }

    func checkForUpdates(userInitiated: Bool = false) {
        guard !isBusy else { return }
        checkTask?.cancel()
        status = .checking

        checkTask = Task { [weak self] in
            guard let self else { return }
            do {
                let manifest = try await Self.fetchManifest()
                guard !Task.isCancelled else { return }

                self.latestRelease = manifest
                self.lastChecked = Date()

                if self.hasUpdate {
                    self.status = .updateAvailable
                } else {
                    self.status = .upToDate
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                if userInitiated {
                    self.status = .failed(error.localizedDescription)
                } else {
                    self.status = self.hasUpdate ? .updateAvailable : .idle
                }
            }
        }
    }

    func cancelUpdate() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        installTask?.cancel()
        installTask = nil
        status = hasUpdate ? .updateAvailable : .idle
    }

    func openLatestRunInBrowser() {
        let urlString = latestRelease?.runURL ?? "https://github.com/\(Self.repo)/releases/tag/\(Self.releaseTag)"
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    func downloadAndInstallUpdate() {
        guard !isBusy, let manifest = latestRelease else { return }

        let targetAppPath = Bundle.main.bundlePath
        if let locationError = Self.validateInstallTarget(targetAppPath) {
            status = .failed(locationError)
            return
        }

        guard let downloadURL = ForkDownloadPolicy.validatedDownloadURL(manifest.downloadURL) else {
            status = .failed("Update download URL is not a trusted GitHub release URL")
            return
        }

        status = .downloading(progress: 0)

        installTask = Task { [weak self] in
            guard let self else { return }
            let stagingDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("boringNotch-update-\(UUID().uuidString)", isDirectory: true)
            let zipURL = stagingDir.appendingPathComponent("boringNotch.app.zip")
            let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)

            do {
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

                // 1. Download with live progress
                try await self.downloadFile(from: downloadURL, to: zipURL)
                try Task.checkCancellation()

                // 2. Verify SHA-256 & extract off the main actor
                self.status = .installing
                let expectedBundleID = Bundle.main.bundleIdentifier
                let expectedSHA256 = manifest.sha256
                let expectedSize = manifest.sizeBytes

                let extractWork = Task.detached(priority: .userInitiated) { () throws -> URL in
                    if let expectedSize, expectedSize > 0 {
                        let attrs = try FileManager.default.attributesOfItem(atPath: zipURL.path)
                        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? -1
                        guard actualSize == expectedSize else {
                            throw ForkUpdateError.sizeMismatch(expected: expectedSize, actual: actualSize)
                        }
                    }

                    let actualHash = try Self.sha256Hex(of: zipURL)
                    guard actualHash.caseInsensitiveCompare(expectedSHA256) == .orderedSame else {
                        throw ForkUpdateError.checksumMismatch
                    }

                    try Self.runProcess("/usr/bin/ditto", arguments: ["-x", "-k", zipURL.path, extractDir.path])

                    let contents = try FileManager.default.contentsOfDirectory(
                        at: extractDir,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    )
                    guard let appURL = contents.first(where: { $0.pathExtension == "app" }) else {
                        throw ForkUpdateError.missingAppBundle
                    }

                    guard let extractedBundle = Bundle(url: appURL),
                          let execURL = extractedBundle.executableURL,
                          FileManager.default.isExecutableFile(atPath: execURL.path)
                    else {
                        throw ForkUpdateError.invalidAppBundle
                    }

                    if let expectedBundleID,
                       let extractedBundleID = extractedBundle.bundleIdentifier,
                       extractedBundleID != expectedBundleID {
                        throw ForkUpdateError.bundleIdentifierMismatch(expected: expectedBundleID, actual: extractedBundleID)
                    }

                    // Best-effort clear quarantine on extracted bundle
                    _ = try? Self.runProcess("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", appURL.path])
                    return appURL
                }
                // Detached tasks don't inherit cancellation; forward it so runProcess can terminate ditto.
                let extractedAppURL = try await withTaskCancellationHandler {
                    try await extractWork.value
                } onCancel: {
                    extractWork.cancel()
                }

                try Task.checkCancellation()

                // 3. Spawn detached swap-and-relaunch helper, then terminate
                try Self.launchSwapHelper(
                    newAppPath: extractedAppURL.path,
                    targetAppPath: targetAppPath,
                    stagingDirPath: stagingDir.path
                )

                try? await Task.sleep(for: .milliseconds(150))
                NSApplication.shared.terminate(nil)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: stagingDir)
                self.activeDownloadTask = nil
                self.status = self.hasUpdate ? .updateAvailable : .idle
            } catch {
                try? FileManager.default.removeItem(at: stagingDir)
                self.activeDownloadTask = nil
                self.status = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Helpers

    private nonisolated static func validateInstallTarget(_ appPath: String) -> String? {
        guard appPath.hasSuffix(".app") else {
            return "App bundle path is not a .app directory."
        }
        if appPath.hasPrefix("/Volumes/") || appPath.contains("/AppTranslocation/") {
            return "Move Boring Notch.app to /Applications before installing updates."
        }
        let parentDir = (appPath as NSString).deletingLastPathComponent
        guard FileManager.default.isWritableFile(atPath: parentDir) else {
            return "Cannot write to \(parentDir). Move Boring Notch.app to a writable Applications folder."
        }
        return nil
    }

    private nonisolated static func fetchManifest() async throws -> ForkReleaseManifest {
        let timestamp = Int(Date().timeIntervalSince1970)
        guard let url = URL(string: "\(manifestBaseURL)?t=\(timestamp)") else {
            throw ForkUpdateError.invalidURL
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.setValue("boring.notch-fork-updater", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ForkUpdateError.networkError("Invalid server response")
        }
        if http.statusCode == 404 {
            throw ForkUpdateError.networkError("No published fork release found yet")
        }
        guard (200...299).contains(http.statusCode) else {
            throw ForkUpdateError.networkError("HTTP \(http.statusCode)")
        }

        return try JSONDecoder().decode(ForkReleaseManifest.self, from: data)
    }

    private func downloadFile(from url: URL, to destinationURL: URL) async throws {
        let delegate = ForkDownloadDelegate(destinationURL: destinationURL) { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.isDownloading else { return }
                self.status = .downloading(progress: progress)
            }
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.setValue("boring.notch-fork-updater", forHTTPHeaderField: "User-Agent")

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.setContinuation(continuation)
                let task = session.downloadTask(with: request)
                Task { @MainActor [weak self] in
                    self?.activeDownloadTask = task
                }
                task.resume()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.activeDownloadTask?.cancel()
                self?.activeDownloadTask = nil
            }
        }

        activeDownloadTask = nil
    }

    private nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024)
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    private nonisolated static func runProcess(_ launchPath: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // Drain both pipes concurrently while the process runs so a full pipe
        // buffer (~64KB) can never block the child and deadlock waitUntilExit.
        let stderrBuffer = LockedDataBuffer()
        let drainGroup = DispatchGroup()
        for (pipe, buffer) in [(stdoutPipe, nil), (stderrPipe, stderrBuffer)] as [(Pipe, LockedDataBuffer?)] {
            drainGroup.enter()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    drainGroup.leave()
                } else {
                    buffer?.append(data)
                }
            }
        }

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exitSemaphore.signal() }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            throw error
        }

        var wasCancelled = false
        while exitSemaphore.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            if Task.isCancelled, !wasCancelled {
                wasCancelled = true
                process.terminate()
            }
        }

        // Give the pipes a moment to hit EOF; a stray grandchild holding them open must not hang us.
        if drainGroup.wait(timeout: .now() + 2) == .timedOut {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
        }

        if wasCancelled || Task.isCancelled {
            throw CancellationError()
        }

        let stderrText = String(data: stderrBuffer.snapshot(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard process.terminationStatus == 0 else {
            throw ForkUpdateError.processFailed(
                command: (launchPath as NSString).lastPathComponent,
                status: process.terminationStatus,
                stderr: stderrText
            )
        }
        return stderrText
    }

    private nonisolated static func launchSwapHelper(
        newAppPath: String,
        targetAppPath: String,
        stagingDirPath: String
    ) throws {
        let script = """
        #!/bin/sh
        PID="$1"
        NEW_APP="$2"
        TARGET_APP="$3"
        STAGING_DIR="$4"
        BACKUP_APP="${TARGET_APP}.backup-$$"

        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 75 ]; do
          sleep 0.2
          i=$((i + 1))
        done

        # Never swap the bundle out from under a still-running app.
        if kill -0 "$PID" 2>/dev/null; then
          echo "apply_update: old process $PID still running after timeout; aborting update" >&2
          rm -rf "$STAGING_DIR"
          exit 2
        fi

        if [ -e "$TARGET_APP" ]; then
          if ! mv "$TARGET_APP" "$BACKUP_APP"; then
            echo "apply_update: could not move $TARGET_APP aside" >&2
            rm -rf "$STAGING_DIR"
            exit 1
          fi
        fi

        if mv "$NEW_APP" "$TARGET_APP"; then
          rm -rf "$BACKUP_APP"
        else
          echo "apply_update: could not move new app into place; restoring backup" >&2
          if [ -e "$BACKUP_APP" ]; then
            mv "$BACKUP_APP" "$TARGET_APP"
          fi
          rm -rf "$STAGING_DIR"
          exit 1
        fi

        /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
        /usr/bin/open -n "$TARGET_APP"
        rm -rf "$STAGING_DIR"
        """

        let scriptURL = URL(fileURLWithPath: stagingDirPath).appendingPathComponent("apply_update.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            scriptURL.path,
            String(ProcessInfo.processInfo.processIdentifier),
            newAppPath,
            targetAppPath,
            stagingDirPath
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        // Keep helper diagnostics (outside the staging dir, which the script removes).
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("boringNotch-apply-update.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        if let logHandle = try? FileHandle(forWritingTo: logURL) {
            _ = try? logHandle.seekToEnd()
            process.standardError = logHandle
        } else {
            process.standardError = FileHandle.nullDevice
        }

        try process.run()
    }
}

/// Thread-safe accumulator for process output drained from a pipe.
private final class LockedDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// Restricts update downloads to HTTPS GitHub release hosts for this fork.
private enum ForkDownloadPolicy {
    static let trustedHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com"
    ]

    /// Returns the URL only if it is https, on a trusted host, and (for github.com) under the fork repo.
    static func validatedDownloadURL(_ string: String) -> URL? {
        guard let url = URL(string: string),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              trustedHosts.contains(host)
        else { return nil }

        if host == "github.com" {
            let repoPrefix = "/orvoss/boring.notch/"  // must match ForkUpdateManager.repo
            guard url.path.lowercased().hasPrefix(repoPrefix) else { return nil }
        }
        return url
    }

    /// Redirect targets (e.g. objects.githubusercontent.com signed URLs) must stay on trusted HTTPS hosts.
    static func isTrustedRedirectTarget(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased()
        else { return false }
        return trustedHosts.contains(host)
    }
}

private enum ForkUpdateError: LocalizedError {
    case invalidURL
    case networkError(String)
    case checksumMismatch
    case sizeMismatch(expected: Int64, actual: Int64)
    case untrustedRedirect(String)
    case missingAppBundle
    case invalidAppBundle
    case bundleIdentifierMismatch(expected: String, actual: String)
    case processFailed(command: String, status: Int32, stderr: String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid update URL"
        case .networkError(let detail):
            return detail
        case .checksumMismatch:
            return "Downloaded update failed SHA-256 verification"
        case .sizeMismatch(let expected, let actual):
            return "Downloaded update size mismatch (expected \(expected) bytes, got \(actual))"
        case .untrustedRedirect(let host):
            return "Update download was redirected to an untrusted host (\(host))"
        case .missingAppBundle:
            return "Update archive did not contain an app bundle"
        case .invalidAppBundle:
            return "Extracted app bundle is missing its executable"
        case .bundleIdentifierMismatch(let expected, let actual):
            return "Bundle ID mismatch (expected \(expected), got \(actual))"
        case .processFailed(let command, let status, let stderr):
            return stderr.isEmpty ? "\(command) exited with status \(status)" : "\(command): \(stderr)"
        }
    }
}

private final class ForkDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var didMoveFile = false
    private var moveError: Error?
    private var lastReportedFraction: Double = -1
    private var lastReportedAt: Date = .distantPast
    private var _redirectError: Error?
    var redirectError: Error? {
        get { lock.lock(); defer { lock.unlock() }; return _redirectError }
        set { lock.lock(); _redirectError = newValue; lock.unlock() }
    }

    init(destinationURL: URL, onProgress: @escaping @Sendable (Double) -> Void) {
        self.destinationURL = destinationURL
        self.onProgress = onProgress
    }

    func setContinuation(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    private func finish(with result: Result<Void, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()

        switch result {
        case .success:
            cont?.resume()
        case .failure(let error):
            cont?.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        let isComplete = totalBytesWritten >= totalBytesExpectedToWrite

        // Throttle: publish only on >= 1% change, >= 100ms elapsed, or completion.
        let now = Date()
        lock.lock()
        let shouldReport = isComplete
            || fraction - lastReportedFraction >= 0.01
            || now.timeIntervalSince(lastReportedAt) >= 0.1
        if shouldReport {
            lastReportedFraction = fraction
            lastReportedAt = now
        }
        lock.unlock()

        if shouldReport {
            onProgress(fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Only follow redirects that stay on trusted HTTPS GitHub hosts.
        guard let url = request.url, ForkDownloadPolicy.isTrustedRedirectTarget(url) else {
            redirectError = ForkUpdateError.untrustedRedirect(request.url?.host ?? "unknown")
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: location, to: destinationURL)
            lock.lock()
            didMoveFile = true
            lock.unlock()
        } catch {
            lock.lock()
            moveError = error
            lock.unlock()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let redirectError {
            finish(with: .failure(redirectError))
            return
        }

        if let error {
            finish(with: .failure(error))
            return
        }

        if let http = task.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(with: .failure(ForkUpdateError.networkError("Download failed (HTTP \(http.statusCode))")))
            return
        }

        lock.lock()
        let moved = didMoveFile
        let moveErr = moveError
        lock.unlock()

        if let moveErr {
            finish(with: .failure(moveErr))
        } else if moved {
            onProgress(1.0)
            finish(with: .success(()))
        } else {
            finish(with: .failure(ForkUpdateError.networkError("Download did not produce a file")))
        }
    }
}
