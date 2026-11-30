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

    private var refreshTimerTask: Task<Void, Never>?
    private var fetchTask: Task<Void, Never>?
    private var defaultsCancellables = Set<AnyCancellable>()

    @Published var isCodexBarAppInstalled: Bool = false

    var highlightedProvider: AIProviderUsage? {
        let pinned = Defaults[.aiUsagePinnedProvider]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let valid = providers.filter { $0.criticalWindow != nil && $0.errorMessage == nil }
        if !pinned.isEmpty,
           let match = valid.first(where: { $0.id == pinned || $0.kind.canonicalID == pinned }) {
            return match
        }
        return valid.max(by: { $0.criticalUsedPercent < $1.criticalUsedPercent })
    }

    var closedNotchProvider: AIProviderUsage? {
        guard let provider = highlightedProvider else { return nil }
        let minPercent = Defaults[.aiUsageClosedNotchMinPercent]
        return provider.criticalUsedPercent >= minPercent ? provider : nil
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
        guard !isLoading else { return }

        let resolvedPath = Self.resolveCLIPath(customPath: Defaults[.aiUsageCustomCLIPath])
        detectedCLIPath = resolvedPath
        isCodexBarAppInstalled = Self.detectCodexBarAppInstalled()

        guard let executablePath = resolvedPath else {
            providers = []
            errorMessage = "codexbar CLI not found"
            return
        }

        isLoading = true
        errorMessage = nil

        fetchTask?.cancel()
        fetchTask = Task { [weak self] in
            let result = await Self.runCodexBarCLI(at: executablePath)
            guard let self, !Task.isCancelled else { return }

            self.isLoading = false
            switch result {
            case .success(let items):
                self.providers = items
                self.lastUpdated = Date()
                self.errorMessage = nil
            case .failure(let error):
                self.errorMessage = error.localizedDescription
            }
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
                                errorMessage: payload.error?.message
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
