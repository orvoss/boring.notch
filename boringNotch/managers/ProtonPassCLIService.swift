//
//  ProtonPassCLIService.swift
//  boringNotch
//

import Darwin
import Foundation

struct ProtonPassVaultFetchResult: Sendable {
    let vaults: [ProtonPassVault]
    let items: [ProtonPassItem]
    let details: [String: ProtonPassItemDetail]
    let partialErrors: [String]
}

final class ProtonPassCLIService: @unchecked Sendable {
    static let shared = ProtonPassCLIService()

    private let lock = NSLock()
    private var activeLoginProcess: Process?
    private let maxConcurrentVaults = 3

    private init() {}

    // MARK: - Binary Discovery

    static func resolveCLIPath(customPath: String) -> String? {
        let fm = FileManager.default
        let trimmedCustom = customPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))

        if !trimmedCustom.isEmpty {
            let expanded = NSString(string: trimmedCustom).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }

        let home = NSHomeDirectory()
        let candidates = [
            "/opt/homebrew/bin/pass-cli",
            "/usr/local/bin/pass-cli",
            "\(home)/.local/bin/pass-cli",
            "\(home)/bin/pass-cli",
            "/usr/bin/pass-cli",
        ]

        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/pass-cli"
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }

        return nil
    }

    private static func enhancedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let existing = env["PATH"] ?? ""
        let extra = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/bin",
            "/usr/bin",
            "/bin",
        ]
        var merged: [String] = []
        for entry in existing.split(separator: ":").map(String.init) + extra {
            if !entry.isEmpty && !merged.contains(entry) {
                merged.append(entry)
            }
        }
        env["PATH"] = merged.joined(separator: ":")
        env["NO_COLOR"] = "1"
        return env
    }

    // MARK: - Login State Guard

    var isLoginInProgress: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeLoginProcess?.isRunning == true
    }

    func cancelBrowserLogin() {
        lock.lock()
        let proc = activeLoginProcess
        activeLoginProcess = nil
        lock.unlock()

        if let proc {
            Self.terminateWithKillEscalation(proc)
        }
    }

    /// Sends SIGTERM, then SIGKILL after a grace period if the process is still alive.
    private static func terminateWithKillEscalation(_ process: Process, graceSeconds: TimeInterval = 2.0) {
        let pid = process.processIdentifier
        if process.isRunning {
            process.terminate()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + graceSeconds) {
            if process.isRunning && pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }

    private static func closePipes(_ pipes: [Pipe]) {
        for pipe in pipes {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }
    }

    // MARK: - Core Subprocess Runner (Large-Output Safe)

    private struct CommandOutput {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

    private func runCLI(
        cliPath: String,
        arguments: [String],
        stdinData: Data? = nil,
        timeoutSeconds: TimeInterval = 45
    ) async throws -> Data {
        if isLoginInProgress {
            throw ProtonPassCLIError.notAuthenticated("Finish signing in in your browser first.")
        }

        guard FileManager.default.isExecutableFile(atPath: cliPath) else {
            throw ProtonPassCLIError.notInstalled("pass-cli not found at \(cliPath).")
        }

        let result = try await executeProcess(
            executablePath: cliPath,
            arguments: arguments,
            stdinData: stdinData,
            timeoutSeconds: timeoutSeconds
        )

        if result.exitCode != 0 {
            let stderrStr = String(data: result.stderr, encoding: .utf8) ?? ""
            let stdoutStr = String(data: result.stdout, encoding: .utf8) ?? ""
            let combined = [stderrStr, stdoutStr]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw Self.classifyError(combined, cliPath: cliPath)
        }

        return result.stdout
    }

    private final class ProcessExecutionState: @unchecked Sendable {
        private let lock = NSLock()
        private var didResume = false
        private var isCancelled = false
        private var didLaunch = false
        private var continuation: CheckedContinuation<CommandOutput, Error>?
        private var pendingResult: Result<CommandOutput, Error>?
        private var timeoutWork: DispatchWorkItem?
        var outData = Data()
        var errData = Data()

        /// Attaches the continuation. If a result was already produced (e.g. cancellation
        /// arrived before the continuation existed), it is delivered immediately.
        func attach(_ cont: CheckedContinuation<CommandOutput, Error>) {
            lock.lock()
            if let pending = pendingResult {
                pendingResult = nil
                didResume = true
                lock.unlock()
                cont.resume(with: pending)
                return
            }
            continuation = cont
            lock.unlock()
        }

        func resumeOnce(_ result: Result<CommandOutput, Error>) {
            lock.lock()
            guard !didResume else {
                lock.unlock()
                return
            }
            guard let cont = continuation else {
                if pendingResult == nil { pendingResult = result }
                lock.unlock()
                return
            }
            didResume = true
            continuation = nil
            lock.unlock()
            cont.resume(with: result)
        }

        func setTimeoutWork(_ work: DispatchWorkItem) {
            lock.lock()
            timeoutWork = work
            lock.unlock()
        }

        func cancelTimeout() {
            lock.lock()
            let work = timeoutWork
            lock.unlock()
            work?.cancel()
        }

        /// Returns false if cancelled before launch; otherwise records that the launch is going ahead.
        func markLaunching() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if isCancelled { return false }
            didLaunch = true
            return true
        }

        /// Records cancellation (or timeout). Returns whether the process launch had already begun.
        func markCancelled() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            isCancelled = true
            return didLaunch
        }

        var wasCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return isCancelled
        }
    }

    private func executeProcess(
        executablePath: String,
        arguments: [String],
        stdinData: Data?,
        timeoutSeconds: TimeInterval
    ) async throws -> CommandOutput {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = Self.enhancedEnvironment()

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdinPipe = Pipe()
        process.standardInput = stdinPipe

        let state = ProcessExecutionState()

        let timeoutWork = DispatchWorkItem {
            // Prevent a not-yet-launched process from starting after the timeout fired.
            _ = state.markCancelled()
            Self.terminateWithKillEscalation(process)
            state.resumeOnce(.failure(ProtonPassCLIError.timeout("pass-cli timed out. Please try again.")))
        }
        state.setTimeoutWork(timeoutWork)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CommandOutput, Error>) in
                state.attach(continuation)

                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + timeoutSeconds,
                    execute: timeoutWork
                )

                DispatchQueue.global(qos: .userInitiated).async {
                    guard state.markLaunching() else {
                        state.cancelTimeout()
                        Self.closePipes([stdinPipe, stdoutPipe, stderrPipe])
                        state.resumeOnce(.failure(CancellationError()))
                        return
                    }

                    do {
                        try process.run()
                    } catch {
                        state.cancelTimeout()
                        Self.closePipes([stdinPipe, stdoutPipe, stderrPipe])
                        state.resumeOnce(.failure(ProtonPassCLIError.notInstalled(error.localizedDescription)))
                        return
                    }

                    // Cancellation or timeout may have landed between markLaunching and run().
                    if state.wasCancelled {
                        Self.terminateWithKillEscalation(process)
                    }

                    if let stdinData {
                        try? stdinPipe.fileHandleForWriting.write(contentsOf: stdinData)
                    }
                    try? stdinPipe.fileHandleForWriting.close()

                    // Drain stdout and stderr concurrently to avoid pipe buffer deadlocks on large vaults.
                    let readGroup = DispatchGroup()

                    readGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        state.outData = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
                        readGroup.leave()
                    }

                    readGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        state.errData = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
                        readGroup.leave()
                    }

                    process.waitUntilExit()
                    readGroup.wait()
                    state.cancelTimeout()

                    state.resumeOnce(.success(CommandOutput(
                        exitCode: process.terminationStatus,
                        stdout: state.outData,
                        stderr: state.errData
                    )))
                }
            }
        } onCancel: {
            let launched = state.markCancelled()
            state.cancelTimeout()
            if launched {
                Self.terminateWithKillEscalation(process)
            }
            state.resumeOnce(.failure(CancellationError()))
        }
    }

    // MARK: - Error Classification

    static func classifyError(_ output: String, cliPath: String) -> ProtonPassCLIError {
        let lower = output.lowercased()

        if lower.contains("not allowed by policy") {
            return .hiddenByPolicy("Viewing this vault's contents is restricted by policy.")
        }
        if lower.contains("session is locked") || lower.contains("reason: sessionlocked") {
            return .sessionLocked("Your Proton Pass CLI session is locked.")
        }
        if lower.contains("cannot get the encryption key") || lower.contains("error creating client features") {
            return .keyringError("pass-cli could not access macOS Keychain. Try running 'pass-cli login' in Terminal.")
        }
        if lower.contains("requires an authenticated client")
            || lower.contains("not authenticated")
            || lower.contains("login required")
            || lower.contains("please login")
            || lower.contains("not logged in")
            || lower.contains("session has been invalidated")
            || lower.contains("no active session")
        {
            return .notAuthenticated("Not signed in to Proton Pass CLI.")
        }
        let missingBinaryPhrase = lower.contains("no such file")
            || lower.contains("not found")
            || lower.contains("command not found")
        let mentionsCLI = lower.contains(cliPath.lowercased()) || lower.contains("pass-cli")
        let mentionsOtherResource = lower.contains("session")
            || lower.contains("config")
            || lower.contains("vault")
            || lower.contains("keyring")
        if missingBinaryPhrase && mentionsCLI && !mentionsOtherResource {
            return .notInstalled("pass-cli was not found.")
        }
        if lower.contains("network")
            || lower.contains("timed out")
            || lower.contains("timeout")
            || lower.contains("connection refused")
            || lower.contains("dns")
        {
            return .networkError("Network error while reaching Proton Pass.")
        }

        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = trimmed.isEmpty
            ? "pass-cli failed with an unknown error."
            : String(trimmed.prefix(240))
        return .commandFailed(message)
    }

    // MARK: - High-Level CLI Operations

    func checkSession(cliPath: String) async throws -> String? {
        let data = try await runCLI(cliPath: cliPath, arguments: ["info", "--output", "json"], timeoutSeconds: 15)
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let email = json["email"] as? String, !email.isEmpty {
                return email
            }
            if let user = json["user_email"] as? String, !user.isEmpty {
                return user
            }
        }
        return nil
    }

    private struct ItemBatch: Sendable {
        let items: [ProtonPassItem]
        let details: [String: ProtonPassItemDetail]
    }

    private struct IndexedVault: Sendable {
        let index: Int
        let vault: ProtonPassVault
    }

    private struct VaultFetchOutcome: Sendable {
        let index: Int
        let items: [ProtonPassItem]
        let details: [String: ProtonPassItemDetail]
        let failure: Error?
    }

    /// Runs `operation` over `inputs` with at most `limit` tasks in flight (sliding window).
    /// Results come back in input order. Any thrown error cancels the remaining work and propagates.
    private func runBounded<Input: Sendable, Output: Sendable>(
        _ inputs: [Input],
        limit: Int,
        operation: @escaping @Sendable (Input) async throws -> Output
    ) async throws -> [Output] {
        guard !inputs.isEmpty else { return [] }
        let window = max(1, limit)

        return try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            var nextIndex = 0
            var results: [(Int, Output)] = []
            results.reserveCapacity(inputs.count)

            func enqueueNext() {
                guard nextIndex < inputs.count else { return }
                let index = nextIndex
                let input = inputs[index]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    return (index, try await operation(input))
                }
            }

            for _ in 0..<min(window, inputs.count) {
                enqueueNext()
            }
            while let finished = try await group.next() {
                results.append(finished)
                enqueueNext()
            }
            return results.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    private static func isGlobalFailure(_ error: Error) -> Bool {
        guard let cliError = error as? ProtonPassCLIError else { return false }
        switch cliError {
        case .notAuthenticated, .sessionLocked, .notInstalled, .keyringError:
            return true
        case .hiddenByPolicy, .networkError, .timeout, .commandFailed, .invalidOutput:
            return false
        }
    }

    func fetchAllVaultsAndItems(cliPath: String) async throws -> ProtonPassVaultFetchResult {
        let vaultData = try await runCLI(cliPath: cliPath, arguments: ["vault", "list", "--output", "json"], timeoutSeconds: 25)
        var vaults = try ProtonPassJSONParser.parseVaults(from: vaultData)

        var allItems: [ProtonPassItem] = []
        var allDetails: [String: ProtonPassItemDetail] = [:]
        var seenKeys = Set<String>()
        var partialErrors: [String] = []

        // Fetch items across vaults with bounded concurrency; one failing vault must not sink the rest.
        let indexedVaults = vaults.enumerated().map { IndexedVault(index: $0.offset, vault: $0.element) }
        let vaultOutcomes: [VaultFetchOutcome] = try await runBounded(
            indexedVaults,
            limit: maxConcurrentVaults
        ) { [self] entry in
            let index = entry.index
            let vault = entry.vault
            do {
                let batch = try await self.fetchItemsForVault(
                    cliPath: cliPath,
                    shareId: vault.shareId,
                    vaultName: vault.name,
                    sharedWithMe: false
                )
                return VaultFetchOutcome(index: index, items: batch.items, details: batch.details, failure: nil)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Self.isGlobalFailure(error) { throw error }
                return VaultFetchOutcome(index: index, items: [], details: [:], failure: error)
            }
        }

        var succeededVaultCount = 0
        var firstFailure: Error?
        for outcome in vaultOutcomes {
            if let failure = outcome.failure {
                if firstFailure == nil { firstFailure = failure }
                partialErrors.append("\(vaults[outcome.index].name): \(failure.localizedDescription)")
                continue
            }
            succeededVaultCount += 1
            for item in outcome.items where seenKeys.insert(item.id).inserted {
                allItems.append(item)
            }
            for (key, detail) in outcome.details {
                allDetails[key] = detail
            }
        }

        if !vaults.isEmpty && succeededVaultCount == 0, let firstFailure {
            throw firstFailure
        }

        // Best-effort: fetch individually shared items ("Shared with Me")
        let sharedData: Data?
        do {
            sharedData = try await runCLI(
                cliPath: cliPath,
                arguments: ["share", "list", "--only-items", "true", "--output", "json"],
                timeoutSeconds: 15
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            sharedData = nil
        }

        if let sharedData {
            let sharedIds = ProtonPassJSONParser.parseShareIDs(from: sharedData)
            let sharedBatches: [ItemBatch?] = try await runBounded(
                sharedIds,
                limit: maxConcurrentVaults
            ) { [self] shareId in
                do {
                    let batch = try await self.fetchItemsForVault(
                        cliPath: cliPath,
                        shareId: shareId,
                        vaultName: "Shared with Me",
                        sharedWithMe: true
                    )
                    return Optional(batch)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    return nil
                }
            }

            var foundShared = false
            for batch in sharedBatches.compactMap({ $0 }) {
                for item in batch.items where seenKeys.insert(item.id).inserted {
                    allItems.append(item)
                    foundShared = true
                }
                for (key, detail) in batch.details {
                    allDetails[key] = detail
                }
            }
            if foundShared {
                vaults.append(ProtonPassVault(shareId: "__shared_with_me__", name: "Shared with Me", itemCount: nil))
            }
        }

        allItems.sort { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }

        return ProtonPassVaultFetchResult(
            vaults: vaults,
            items: allItems,
            details: allDetails,
            partialErrors: partialErrors
        )
    }

    private func fetchItemsForVault(
        cliPath: String,
        shareId: String,
        vaultName: String,
        sharedWithMe: Bool
    ) async throws -> ItemBatch {
        do {
            // Use --flag=value because Proton share IDs are base64url and can begin with '-'.
            let data = try await runCLI(
                cliPath: cliPath,
                arguments: ["item", "list", "--share-id=\(shareId)", "--output", "json", "--show-secrets"],
                timeoutSeconds: 30
            )
            let parsed = try ProtonPassJSONParser.parseItemList(
                from: data,
                vaultName: vaultName,
                shareIdOverride: shareId,
                sharedWithMe: sharedWithMe
            )
            return ItemBatch(items: parsed.items, details: parsed.hydratedDetails)
        } catch let error as ProtonPassCLIError {
            if case .hiddenByPolicy = error {
                let fallback = try await runCLI(
                    cliPath: cliPath,
                    arguments: ["item", "list", "--share-id=\(shareId)", "--output", "json"],
                    timeoutSeconds: 30
                )
                let parsed = try ProtonPassJSONParser.parseItemList(
                    from: fallback,
                    vaultName: vaultName,
                    shareIdOverride: shareId,
                    sharedWithMe: sharedWithMe
                )
                return ItemBatch(items: parsed.items, details: parsed.hydratedDetails)
            }
            // Retry without --show-secrets if an older pass-cli doesn't accept --show-secrets
            if case .commandFailed(let msg) = error, msg.lowercased().contains("show-secrets") {
                let fallback = try await runCLI(
                    cliPath: cliPath,
                    arguments: ["item", "list", "--share-id=\(shareId)", "--output", "json"],
                    timeoutSeconds: 30
                )
                let parsed = try ProtonPassJSONParser.parseItemList(
                    from: fallback,
                    vaultName: vaultName,
                    shareIdOverride: shareId,
                    sharedWithMe: sharedWithMe
                )
                return ItemBatch(items: parsed.items, details: parsed.hydratedDetails)
            }
            throw error
        }
    }

    func fetchItemDetail(
        cliPath: String,
        shareId: String,
        itemId: String,
        vaultName: String
    ) async throws -> ProtonPassItemDetail {
        let data = try await runCLI(
            cliPath: cliPath,
            arguments: ["item", "view", "--share-id=\(shareId)", "--item-id=\(itemId)", "--output", "json"],
            timeoutSeconds: 20
        )
        return try ProtonPassJSONParser.parseItemDetail(
            from: data,
            vaultNameOverride: vaultName,
            shareIdOverride: shareId
        )
    }

    func fetchTOTPCodes(cliPath: String, shareId: String, itemId: String) async throws -> [String: String] {
        let data = try await runCLI(
            cliPath: cliPath,
            arguments: ["item", "totp", "--share-id=\(shareId)", "--item-id=\(itemId)", "--output", "json"],
            timeoutSeconds: 15
        )
        return ProtonPassJSONParser.parseTOTPCodes(from: data)
    }

    func unlockSession(cliPath: String, code: String) async throws {
        let payload = Data((code + "\n").utf8)
        do {
            _ = try await runCLI(
                cliPath: cliPath,
                arguments: ["session", "unlock"],
                stdinData: payload,
                timeoutSeconds: 20
            )
            return
        } catch ProtonPassCLIError.commandFailed(let msg) {
            let lower = msg.lowercased()
            let ttyHints = [
                "tty", "terminal", "ioctl", "enxio", "device not configured",
                "read password", "failed to read", "not a tty",
            ]
            guard ttyHints.contains(where: { lower.contains($0) }) else {
                throw ProtonPassCLIError.commandFailed(msg)
            }
        }

        // The CLI wants a TTY for the prompt; retry under a pseudo-terminal via script(1).
        let scriptPath = "/usr/bin/script"
        let fallbackFailure = ProtonPassCLIError.commandFailed(
            "Could not unlock session automatically. Run 'pass-cli session unlock' in Terminal, then click Retry."
        )
        guard FileManager.default.isExecutableFile(atPath: scriptPath) else {
            throw fallbackFailure
        }

        let result: CommandOutput
        do {
            result = try await executeProcess(
                executablePath: scriptPath,
                arguments: ["-q", "/dev/null", cliPath, "session", "unlock"],
                stdinData: payload,
                timeoutSeconds: 20
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw fallbackFailure
        }

        if result.exitCode != 0 {
            let combined = [result.stderr, result.stdout]
                .map { (String(data: $0, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            let classified = Self.classifyError(combined, cliPath: cliPath)
            if Self.isGlobalFailure(classified) { throw classified }
            throw fallbackFailure
        }
    }

    func logout(cliPath: String, force: Bool = false) async throws {
        let args = force ? ["logout", "--force"] : ["logout"]
        _ = try await runCLI(cliPath: cliPath, arguments: args, timeoutSeconds: 15)
    }

    // MARK: - Browser Login Flow (`pass-cli login`)

    private final class LoginStreamState: @unchecked Sendable {
        private let lock = NSLock()
        private var accumulated = ""
        private var didEmitURL = false
        private var didEmitFinishing = false
        private var didResume = false
        private var continuation: CheckedContinuation<Void, Error>?
        private let outPipe: Pipe
        private let errPipe: Pipe
        private let onLoginURL: @Sendable (String) -> Void
        private let onFinishing: @Sendable () -> Void

        init(
            continuation: CheckedContinuation<Void, Error>,
            outPipe: Pipe,
            errPipe: Pipe,
            onLoginURL: @escaping @Sendable (String) -> Void,
            onFinishing: @escaping @Sendable () -> Void
        ) {
            self.continuation = continuation
            self.outPipe = outPipe
            self.errPipe = errPipe
            self.onLoginURL = onLoginURL
            self.onFinishing = onFinishing
        }

        func resumeOnce(_ result: Result<Void, Error>) {
            lock.lock()
            guard !didResume, let cont = continuation else {
                lock.unlock()
                return
            }
            didResume = true
            continuation = nil
            lock.unlock()

            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            cont.resume(with: result)
        }

        func ingest(_ chunk: Data) {
            guard !chunk.isEmpty, let text = String(data: chunk, encoding: .utf8) else { return }

            lock.lock()
            accumulated += text
            let snapshot = accumulated
            let alreadyURL = didEmitURL
            let alreadyFinishing = didEmitFinishing
            lock.unlock()

            if !alreadyURL, let url = ProtonPassCLIService.extractProtonLoginURL(from: snapshot) {
                lock.lock()
                let shouldEmit = !didEmitURL
                didEmitURL = true
                lock.unlock()
                if shouldEmit {
                    onLoginURL(url)
                }
            }

            if !alreadyFinishing {
                let lower = snapshot.lowercased()
                if lower.contains("web authentication complete") || lower.contains("web authentication succeeded") {
                    lock.lock()
                    let shouldEmit = !didEmitFinishing
                    didEmitFinishing = true
                    lock.unlock()
                    if shouldEmit {
                        onFinishing()
                    }
                }
            }
        }

        func sanitizedFailure() -> String {
            lock.lock()
            let text = accumulated
            lock.unlock()
            return ProtonPassCLIService.sanitizeLoginFailure(text)
        }
    }

    func startBrowserLogin(
        cliPath: String,
        onLoginURL: @escaping @Sendable (String) -> Void,
        onFinishing: @escaping @Sendable () -> Void
    ) async throws {
        guard FileManager.default.isExecutableFile(atPath: cliPath) else {
            throw ProtonPassCLIError.notInstalled("pass-cli not found.")
        }

        cancelBrowserLogin()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: cliPath)
        process.arguments = ["login"]
        process.environment = Self.enhancedEnvironment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        lock.lock()
        activeLoginProcess = process
        lock.unlock()

        defer {
            lock.lock()
            if activeLoginProcess === process {
                activeLoginProcess = nil
            }
            lock.unlock()
        }

        try Task.checkCancellation()

        let control = LoginControl()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let state = LoginStreamState(
                    continuation: continuation,
                    outPipe: outPipe,
                    errPipe: errPipe,
                    onLoginURL: onLoginURL,
                    onFinishing: onFinishing
                )

                let timeoutWork = DispatchWorkItem {
                    Self.terminateWithKillEscalation(process)
                    state.resumeOnce(.failure(ProtonPassCLIError.timeout("Browser sign-in timed out. Try again.")))
                }

                guard control.register(state: state, timeoutWork: timeoutWork) else {
                    // Cancelled before the process was started.
                    state.resumeOnce(.failure(CancellationError()))
                    return
                }

                outPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                    } else {
                        state.ingest(data)
                    }
                }

                errPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                    } else {
                        state.ingest(data)
                    }
                }

                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 300, execute: timeoutWork)

                process.terminationHandler = { proc in
                    timeoutWork.cancel()
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    let tailOut = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
                    let tailErr = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
                    if !tailOut.isEmpty { state.ingest(tailOut) }
                    if !tailErr.isEmpty { state.ingest(tailErr) }

                    if proc.terminationStatus == 0 {
                        state.resumeOnce(.success(()))
                    } else {
                        let sanitized = state.sanitizedFailure()
                        state.resumeOnce(.failure(ProtonPassCLIError.commandFailed(
                            sanitized.isEmpty ? "Browser sign-in did not complete." : sanitized
                        )))
                    }
                }

                do {
                    try process.run()
                } catch {
                    timeoutWork.cancel()
                    state.resumeOnce(.failure(ProtonPassCLIError.notInstalled(error.localizedDescription)))
                    return
                }

                // Cancellation may have arrived while the process was starting.
                if control.markLaunched() {
                    timeoutWork.cancel()
                    Self.terminateWithKillEscalation(process)
                    state.resumeOnce(.failure(CancellationError()))
                }
            }
        } onCancel: {
            let (state, timeoutWork, launched) = control.cancel()
            timeoutWork?.cancel()
            if launched {
                Self.terminateWithKillEscalation(process)
            }
            state?.resumeOnce(.failure(CancellationError()))
        }
    }

    /// Coordinates task cancellation with process launch for the browser login flow.
    private final class LoginControl: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var launched = false
        private var state: LoginStreamState?
        private var timeoutWork: DispatchWorkItem?

        /// Returns false if cancellation already happened.
        func register(state: LoginStreamState, timeoutWork: DispatchWorkItem) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return false }
            self.state = state
            self.timeoutWork = timeoutWork
            return true
        }

        /// Marks the process as launched. Returns true if cancellation was requested in the meantime.
        func markLaunched() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            launched = true
            return cancelled
        }

        func cancel() -> (LoginStreamState?, DispatchWorkItem?, Bool) {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
            return (state, timeoutWork, launched)
        }
    }

    private static func extractProtonLoginURL(from text: String) -> String? {
        // Look for a complete line containing https://account.proton.me/...
        let lines = text.components(separatedBy: .newlines)
        for line in lines {
            guard let range = line.range(of: #"https://account\.proton\.me/\S+"#, options: .regularExpression) else {
                continue
            }
            // Wait until line ended with newline (or whitespace after URL) so we don't open a truncated URL
            let candidate = String(line[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,)>\"'"))
            if text.contains(candidate + "\n") || text.contains(candidate + "\r") || text.contains(candidate + " ") {
                return candidate
            }
        }
        return nil
    }

    private static func sanitizeLoginFailure(_ output: String) -> String {
        let lines = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { line in
                guard !line.isEmpty else { return false }
                let lower = line.lowercased()
                if lower.contains("http://") || lower.contains("https://") || lower.contains("payload=") {
                    return false
                }
                if lower.hasPrefix("please open the following url")
                    || lower.hasPrefix("waiting for authentication")
                    || lower.hasPrefix("web authentication")
                {
                    return false
                }
                return true
            }
        return lines.joined(separator: " ")
    }
}
