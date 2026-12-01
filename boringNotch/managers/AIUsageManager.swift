//
//  AIUsageManager.swift
//  boringNotch
//

import AppKit
import Combine
import Defaults
import Foundation

@MainActor
final class AIUsageManager: ObservableObject {
    static let shared = AIUsageManager()

    @Published var providers: [AIProviderUsage] = []
    @Published var isLoading: Bool = false
    @Published var lastUpdated: Date?
    @Published var detectedCLIPath: String?
    @Published var errorMessage: String?
    @Published var cliProxyStatus: String?
    @Published var cliProxyError: String?

    private var refreshTimerTask: Task<Void, Never>?
    private var fetchTask: Task<Void, Never>?
    private var defaultsCancellables = Set<AnyCancellable>()

    @Published var isCodexBarAppInstalled: Bool = false

    var isCLIProxyConfigured: Bool {
        Defaults[.enableCLIProxy]
            && !Defaults[.cliProxyBaseURL].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !Defaults[.cliProxyManagementKey].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasAnyConfiguredSource: Bool {
        isCLIProxyConfigured || detectedCLIPath != nil
    }

    var validProviders: [AIProviderUsage] {
        providers.filter { $0.criticalWindow != nil && $0.errorMessage == nil }
    }

    var highlightedProvider: AIProviderUsage? {
        let pinned = Defaults[.aiUsagePinnedProvider]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let valid = validProviders
        if !pinned.isEmpty,
           let match = valid.first(where: { $0.id.lowercased() == pinned || $0.kind.canonicalID == pinned }) {
            return match
        }
        return valid.max(by: { $0.criticalUsedPercent < $1.criticalUsedPercent })
    }

    var closedNotchProvider: AIProviderUsage? {
        guard let provider = highlightedProvider else { return nil }
        let minPercent = Defaults[.aiUsageClosedNotchMinPercent]
        if provider.criticalUsedPercent >= minPercent {
            return provider
        }
        return validProviders
            .filter { $0.criticalUsedPercent >= minPercent }
            .max(by: { $0.criticalUsedPercent < $1.criticalUsedPercent })
    }

    var closedNotchProviders: [AIProviderUsage] {
        guard closedNotchProvider != nil else { return [] }
        return validProviders
    }

    /// Up to two distinct provider kinds for the closed-notch wings (e.g. Claude on left, Antigravity on right).
    var closedNotchWingProviders: [AIProviderUsage] {
        let valid = validProviders
        guard !valid.isEmpty else { return [] }
        let minPercent = Defaults[.aiUsageClosedNotchMinPercent]
        guard valid.contains(where: { $0.criticalUsedPercent >= minPercent }) else { return [] }

        let pinned = Defaults[.aiUsagePinnedProvider]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // Pick one representative per provider kind: prefer the specifically pinned account if it matches,
        // otherwise the highest-usage account of that kind.
        var byKind: [AIProviderKind: AIProviderUsage] = [:]
        for item in valid {
            let isPinnedMatch = !pinned.isEmpty
                && (item.id.lowercased() == pinned || item.kind.canonicalID == pinned)
            if let existing = byKind[item.kind] {
                let existingPinned = !pinned.isEmpty
                    && (existing.id.lowercased() == pinned || existing.kind.canonicalID == pinned)
                if isPinnedMatch && !existingPinned {
                    byKind[item.kind] = item
                } else if isPinnedMatch == existingPinned && item.criticalUsedPercent > existing.criticalUsedPercent {
                    byKind[item.kind] = item
                }
            } else {
                byKind[item.kind] = item
            }
        }

        let candidates = Array(byKind.values)
        guard candidates.count > 2 else {
            return candidates.sorted { $0.kind.sortOrder < $1.kind.sortOrder }
        }

        // If 3+ distinct provider kinds exist, keep pinned (if any) + highest usage, then order by kind.sortOrder
        // so left/right sides stay visually consistent.
        var chosen: [AIProviderUsage] = []
        if !pinned.isEmpty,
           let pinnedRep = candidates.first(where: { $0.id.lowercased() == pinned || $0.kind.canonicalID == pinned }) {
            chosen.append(pinnedRep)
        }
        let remaining = candidates
            .filter { cand in !chosen.contains(where: { $0.kind == cand.kind }) }
            .sorted { lhs, rhs in
                if lhs.criticalUsedPercent != rhs.criticalUsedPercent {
                    return lhs.criticalUsedPercent > rhs.criticalUsedPercent
                }
                return lhs.kind.sortOrder < rhs.kind.sortOrder
            }
        chosen.append(contentsOf: remaining.prefix(max(0, 2 - chosen.count)))
        return chosen.sorted { $0.kind.sortOrder < $1.kind.sortOrder }
    }

    private static func detectCodexBarAppInstalled() -> Bool {
        FileManager.default.fileExists(atPath: "/Applications/CodexBar.app")
            || FileManager.default.fileExists(atPath: NSString(string: "~/Applications/CodexBar.app").expandingTildeInPath)
    }

    private init() {
        detectedCLIPath = Self.resolveCLIPath(customPath: Defaults[.aiUsageCustomCLIPath])
        isCodexBarAppInstalled = Self.detectCodexBarAppInstalled()

        Defaults.publisher(.enableAIUsage)
            .sink { [weak self] change in
                Task { @MainActor in
                    guard let self else { return }
                    if change.newValue {
                        self.startAutoRefresh()
                        self.refresh()
                    } else {
                        self.stopAutoRefresh()
                        if BoringViewCoordinator.shared.currentView == .aiUsage {
                            BoringViewCoordinator.shared.currentView = .home
                        }
                    }
                }
            }
            .store(in: &defaultsCancellables)

        Defaults.publisher(.aiUsageRefreshInterval)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if Defaults[.enableAIUsage] {
                        self.startAutoRefresh()
                    }
                }
            }
            .store(in: &defaultsCancellables)

        Defaults.publisher(.aiUsageCustomCLIPath)
            .debounce(for: .milliseconds(600), scheduler: DispatchQueue.main)
            .sink { [weak self] change in
                Task { @MainActor in
                    guard let self else { return }
                    self.detectedCLIPath = Self.resolveCLIPath(customPath: change.newValue)
                    if Defaults[.enableAIUsage] {
                        self.refresh()
                    }
                }
            }
            .store(in: &defaultsCancellables)

        Defaults.publisher(.aiUsagePinnedProvider)
            .sink { [weak self] _ in
                Task { @MainActor in self?.objectWillChange.send() }
            }
            .store(in: &defaultsCancellables)

        Defaults.publisher(.aiUsageClosedNotchMinPercent)
            .sink { [weak self] _ in
                Task { @MainActor in self?.objectWillChange.send() }
            }
            .store(in: &defaultsCancellables)

        Defaults.publisher(.aiUsageClosedNotchStyle)
            .sink { [weak self] _ in
                Task { @MainActor in self?.objectWillChange.send() }
            }
            .store(in: &defaultsCancellables)

        Defaults.publisher(.enableCLIProxy)
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, Defaults[.enableAIUsage] else { return }
                    self.refresh()
                }
            }
            .store(in: &defaultsCancellables)

        Defaults.publisher(.cliProxyBaseURL)
            .dropFirst()
            .debounce(for: .milliseconds(600), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, Defaults[.enableAIUsage] else { return }
                    self.refresh()
                }
            }
            .store(in: &defaultsCancellables)

        Defaults.publisher(.cliProxyManagementKey)
            .dropFirst()
            .debounce(for: .milliseconds(600), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, Defaults[.enableAIUsage] else { return }
                    self.refresh()
                }
            }
            .store(in: &defaultsCancellables)

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard Defaults[.enableAIUsage] else { return }
                    try? await Task.sleep(for: .seconds(2))
                    self?.refresh()
                }
            }
            .store(in: &defaultsCancellables)

        if Defaults[.enableAIUsage] {
            startAutoRefresh()
            refresh()
        }
    }

    func startAutoRefresh() {
        refreshTimerTask?.cancel()
        let interval = max(30, Defaults[.aiUsageRefreshInterval])
        refreshTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.refresh()
                }
            }
        }
    }

    func stopAutoRefresh() {
        refreshTimerTask?.cancel()
        refreshTimerTask = nil
    }

    func refresh() {
        let resolvedPath = Self.resolveCLIPath(customPath: Defaults[.aiUsageCustomCLIPath])
        detectedCLIPath = resolvedPath
        isCodexBarAppInstalled = Self.detectCodexBarAppInstalled()

        let cliProxyEnabled = Defaults[.enableCLIProxy]
        let cliProxyURL = Defaults[.cliProxyBaseURL].trimmingCharacters(in: .whitespacesAndNewlines)
        let cliProxyKey = Defaults[.cliProxyManagementKey].trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldFetchCLIProxy = cliProxyEnabled && !cliProxyURL.isEmpty && !cliProxyKey.isEmpty

        if !shouldFetchCLIProxy {
            cliProxyStatus = cliProxyEnabled ? "Not configured" : "Disabled"
            cliProxyError = nil
        }

        guard shouldFetchCLIProxy || resolvedPath != nil else {
            providers = []
            errorMessage = "Configure CLIProxy or install codexbar"
            isLoading = false
            return
        }

        isLoading = true
        errorMessage = nil

        fetchTask?.cancel()
        fetchTask = Task { [weak self] in
            async let cliProxyResult = Self.fetchCLIProxyIfNeeded(
                enabled: shouldFetchCLIProxy,
                baseURL: cliProxyURL,
                key: cliProxyKey
            )
            async let codexBarResult = Self.fetchCodexBarIfNeeded(at: resolvedPath)

            let (proxyRes, codexRes) = await (cliProxyResult, codexBarResult)
            guard let self, !Task.isCancelled else { return }

            self.isLoading = false

            var proxyItems: [AIProviderUsage] = []
            var codexItems: [AIProviderUsage] = []
            var errors: [String] = []
            var anySuccess = false

            if let proxyRes {
                switch proxyRes {
                case .success(let items):
                    proxyItems = items
                    anySuccess = true
                    self.cliProxyError = nil
                    self.cliProxyStatus = items.isEmpty
                        ? "Connected · 0 active accounts"
                        : "Connected · \(items.count) account\(items.count == 1 ? "" : "s")"
                case .failure(let error):
                    let msg = error.localizedDescription
                    self.cliProxyError = msg
                    self.cliProxyStatus = msg
                    errors.append("CLIProxy: \(msg)")
                }
            }

            if let codexRes {
                switch codexRes {
                case .success(let items):
                    codexItems = items
                    anySuccess = true
                case .failure(let error):
                    errors.append(error.localizedDescription)
                }
            }

            let merged = Self.mergeProviders(cliProxy: proxyItems, codexBar: codexItems)
            if anySuccess {
                self.providers = merged
                self.lastUpdated = Date()
                self.errorMessage = errors.isEmpty ? nil : errors.joined(separator: " · ")
            } else {
                self.errorMessage = errors.joined(separator: " · ")
            }
        }
    }

    private nonisolated static func fetchCLIProxyIfNeeded(
        enabled: Bool,
        baseURL: String,
        key: String
    ) async -> Result<[AIProviderUsage], CLIProxyError>? {
        guard enabled else { return nil }
        return await CLIProxyUsageService.fetchUsage(baseURL: baseURL, managementKey: key)
    }

    private nonisolated static func fetchCodexBarIfNeeded(
        at path: String?
    ) async -> Result<[AIProviderUsage], FetchError>? {
        guard let path else { return nil }
        return await runCodexBarCLI(at: path)
    }

    private nonisolated static func mergeProviders(
        cliProxy: [AIProviderUsage],
        codexBar: [AIProviderUsage]
    ) -> [AIProviderUsage] {
        guard !cliProxy.isEmpty else { return codexBar }
        guard !codexBar.isEmpty else { return cliProxy }

        let proxyKinds = Set(cliProxy.map(\.kind))
        let proxyEmailsByKind: [AIProviderKind: Set<String>] = cliProxy.reduce(into: [:]) { acc, item in
            if let email = item.accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !email.isEmpty {
                acc[item.kind, default: []].insert(email)
            }
        }

        let filteredCodex = codexBar.filter { item in
            guard proxyKinds.contains(item.kind) else { return true }
            let email = item.accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if email.isEmpty {
                // CLIProxy already covers this provider; skip duplicate nameless CodexBar entry
                return false
            }
            if let proxyEmails = proxyEmailsByKind[item.kind], proxyEmails.contains(email) {
                return false
            }
            return true
        }

        return (cliProxy + filteredCodex).sorted { lhs, rhs in
            if lhs.kind.sortOrder != rhs.kind.sortOrder {
                return lhs.kind.sortOrder < rhs.kind.sortOrder
            }
            let lKey = (lhs.accountEmail ?? lhs.id).lowercased()
            let rKey = (rhs.accountEmail ?? rhs.id).lowercased()
            if lKey != rKey {
                return lKey < rKey
            }
            return lhs.id < rhs.id
        }
    }

    nonisolated static func resolveCLIPath(customPath: String) -> String? {
        let fm = FileManager.default
        let trimmedCustom = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCustom.isEmpty {
            let expanded = NSString(string: trimmedCustom).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }

        let candidates = [
            "/opt/homebrew/bin/codexbar",
            "/usr/local/bin/codexbar",
            "/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI",
            NSString(string: "~/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI").expandingTildeInPath,
            NSString(string: "~/.local/bin/codexbar").expandingTildeInPath
        ]

        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }

        return nil
    }

    private enum FetchError: LocalizedError {
        case nonZeroExit(Int32, String)
        case emptyOutput
        case invalidJSON(String)
        case launchFailed(String)
        case timedOut

        var errorDescription: String? {
            switch self {
            case .nonZeroExit(let code, let detail):
                return detail.isEmpty ? "codexbar exited with code \(code)" : detail
            case .emptyOutput:
                return "codexbar returned empty output"
            case .invalidJSON(let detail):
                return "Invalid JSON from codexbar: \(detail)"
            case .launchFailed(let detail):
                return detail
            case .timedOut:
                return "codexbar timed out"
            }
        }
    }

    private nonisolated static func runCodexBarCLI(at executablePath: String) async -> Result<[AIProviderUsage], FetchError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = ["usage", "--format", "json", "--json-only"]

                var env = ProcessInfo.processInfo.environment
                let extraPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
                if let existing = env["PATH"], !existing.isEmpty {
                    env["PATH"] = "\(extraPaths):\(existing)"
                } else {
                    env["PATH"] = extraPaths
                }
                process.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: .failure(.launchFailed(error.localizedDescription)))
                    return
                }

                let timeoutWorkItem = DispatchWorkItem {
                    if process.isRunning {
                        process.terminate()
                    }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20, execute: timeoutWorkItem)

                final class DataBox: @unchecked Sendable { var data = Data() }
                let outBox = DataBox()
                let errBox = DataBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.wait()
                let stdoutData = outBox.data
                let stderrData = errBox.data
                process.waitUntilExit()
                timeoutWorkItem.cancel()

                if process.terminationReason == .uncaughtSignal && stdoutData.isEmpty {
                    continuation.resume(returning: .failure(.timedOut))
                    return
                }

                guard !stdoutData.isEmpty else {
                    let errStr = String(data: stderrData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if process.terminationStatus != 0 {
                        continuation.resume(returning: .failure(.nonZeroExit(process.terminationStatus, errStr)))
                    } else {
                        continuation.resume(returning: .failure(.emptyOutput))
                    }
                    return
                }

                let decoder = JSONDecoder()
                let trimmedData = Data(
                    (String(data: stdoutData, encoding: .utf8) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines).utf8
                )

                func decodePayloads(_ data: Data) throws -> [CodexBarProviderPayload] {
                    if let array = try? decoder.decode([CodexBarProviderPayload].self, from: data) {
                        return array
                    }
                    return [try decoder.decode(CodexBarProviderPayload.self, from: data)]
                }

                do {
                    let payloads: [CodexBarProviderPayload]
                    if let direct = try? decodePayloads(trimmedData) {
                        payloads = direct
                    } else {
                        payloads = try decodePayloads(extractJSONData(from: stdoutData))
                    }

                    var counts: [String: Int] = [:]
                    for payload in payloads {
                        counts[payload.provider.lowercased(), default: 0] += 1
                    }
                    var seenIDs = Set<String>()

                    let mapped: [AIProviderUsage] = payloads
                        .enumerated()
                        .map { idx, payload in
                            let kind = AIProviderKind(rawID: payload.provider)
                            let identity = payload.usage?.identity ?? payload.identity
                            let baseID = payload.provider.lowercased()
                            var id = baseID
                            if (counts[baseID] ?? 0) > 1 {
                                if let email = identity?.accountEmail, !email.isEmpty {
                                    id = "\(baseID)-\(email.lowercased())"
                                } else {
                                    id = "\(baseID)-\(idx)"
                                }
                            }
                            if seenIDs.contains(id) {
                                id = "\(id)-\(idx)"
                            }
                            seenIDs.insert(id)
                            return AIProviderUsage(
                                id: id,
                                kind: kind,
                                primary: payload.usage?.primary?.toDomain(),
                                secondary: payload.usage?.secondary?.toDomain(),
                                tertiary: payload.usage?.tertiary?.toDomain(),
                                cost: payload.usage?.providerCost?.toDomain(),
                                planLabel: identity?.loginMethod,
                                accountEmail: identity?.accountEmail,
                                errorMessage: payload.error?.message,
                                source: "codexbar"
                            )
                        }
                        .filter { $0.primary != nil || $0.secondary != nil || $0.tertiary != nil || $0.cost != nil || $0.errorMessage != nil }
                        .sorted { lhs, rhs in
                            if lhs.kind.sortOrder != rhs.kind.sortOrder {
                                return lhs.kind.sortOrder < rhs.kind.sortOrder
                            }
                            return lhs.id < rhs.id
                        }

                    continuation.resume(returning: .success(mapped))
                } catch {
                    continuation.resume(returning: .failure(.invalidJSON(error.localizedDescription)))
                }
            }
        }
    }

    private nonisolated static func extractJSONData(from data: Data) -> Data {
        guard let str = String(data: data, encoding: .utf8) else { return data }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstArray = trimmed.firstIndex(of: "[")
        let firstObj = trimmed.firstIndex(of: "{")
        let start: String.Index?
        let closer: Character
        switch (firstArray, firstObj) {
        case let (a?, o?):
            if a < o { start = a; closer = "]" } else { start = o; closer = "}" }
        case let (a?, nil):
            start = a; closer = "]"
        case let (nil, o?):
            start = o; closer = "}"
        default:
            return data
        }
        if let start, let end = trimmed.lastIndex(of: closer), start < end {
            return Data(String(trimmed[start...end]).utf8)
        }
        return data
    }
}
