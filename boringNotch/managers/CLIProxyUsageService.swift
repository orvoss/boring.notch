//
//  CLIProxyUsageService.swift
//  boringNotch
//
//  Native CLIProxyAPI management client for AI Usage (Claude + Antigravity accounts).
//

import Foundation

enum CLIProxyError: LocalizedError, Sendable {
    case invalidURL
    case missingManagementKey
    case unauthorized
    case httpStatus(Int, String)
    case network(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid CLIProxy URL"
        case .missingManagementKey:
            return "Missing CLIProxy management key"
        case .unauthorized:
            return "CLIProxy key rejected (401)"
        case .httpStatus(let code, let detail):
            return detail.isEmpty ? "CLIProxy HTTP \(code)" : "CLIProxy HTTP \(code): \(detail)"
        case .network(let detail):
            return detail
        case .invalidResponse(let detail):
            return "Invalid CLIProxy response: \(detail)"
        }
    }
}

enum CLIProxyUsageService {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    nonisolated static func fetchUsage(
        baseURL rawBaseURL: String,
        managementKey rawKey: String
    ) async -> Result<[AIProviderUsage], CLIProxyError> {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .failure(.missingManagementKey) }

        let trimmedBase = rawBaseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmedBase.isEmpty,
              let baseURL = URL(string: trimmedBase),
              let scheme = baseURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .failure(.invalidURL)
        }

        let authFilesResult = await fetchAuthFiles(baseURL: baseURL, managementKey: key)
        let files: [AuthFileEntry]
        switch authFilesResult {
        case .success(let list):
            files = list
        case .failure(let error):
            return .failure(error)
        }

        let activeFiles = files.filter { file in
            guard file.disabled != true,
                  file.status?.lowercased() != "error",
                  let authIndex = file.authIndex, !authIndex.isEmpty else {
                return false
            }
            let provider = file.normalizedProvider
            return provider == "claude" || provider == "antigravity"
        }

        if activeFiles.isEmpty {
            return .success([])
        }

        let items = await withTaskGroup(of: AIProviderUsage?.self, returning: [AIProviderUsage].self) { group in
            for file in activeFiles {
                group.addTask {
                    switch file.normalizedProvider {
                    case "claude":
                        return await fetchClaudeUsage(file: file, baseURL: baseURL, managementKey: key)
                    case "antigravity":
                        return await fetchAntigravityUsage(file: file, baseURL: baseURL, managementKey: key)
                    default:
                        return nil
                    }
                }
            }

            var collected: [AIProviderUsage] = []
            for await item in group {
                if let item {
                    collected.append(item)
                }
            }
            return collected
        }

        let sorted = items.sorted { lhs, rhs in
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

        return .success(sorted)
    }

    // MARK: - Auth Files

    private nonisolated static func fetchAuthFiles(
        baseURL: URL,
        managementKey: String
    ) async -> Result<[AuthFileEntry], CLIProxyError> {
        let url = baseURL.appendingPathComponent("v0/management/auth-files")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(managementKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.invalidResponse("No HTTP response"))
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return .failure(.unauthorized)
            }
            guard (200...299).contains(http.statusCode) else {
                let bodyText = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .failure(.httpStatus(http.statusCode, String(bodyText.prefix(120))))
            }

            let decoded = try JSONDecoder().decode(AuthFilesResponse.self, from: data)
            return .success(decoded.files ?? [])
        } catch let error as CLIProxyError {
            return .failure(error)
        } catch let error as DecodingError {
            return .failure(.invalidResponse(error.localizedDescription))
        } catch {
            return .failure(.network(error.localizedDescription))
        }
    }

    // MARK: - Management Proxy API Call

    private nonisolated static func proxyAPICall(
        baseURL: URL,
        managementKey: String,
        payload: ProxyAPICallRequest
    ) async -> ProxyAPICallResponse? {
        let url = baseURL.appendingPathComponent("v0/management/api-call")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(managementKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            request.httpBody = try JSONEncoder().encode(payload)
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                return nil
            }
            return try JSONDecoder().decode(ProxyAPICallResponse.self, from: data)
        } catch {
            return nil
        }
    }

    // MARK: - Claude Usage (5h + 7d Weekly)

    private nonisolated static func fetchClaudeUsage(
        file: AuthFileEntry,
        baseURL: URL,
        managementKey: String
    ) async -> AIProviderUsage? {
        guard let authIndex = file.authIndex else { return nil }
        let accountEmail = file.resolvedEmail
        let itemID = "cliproxy-claude-\((accountEmail ?? authIndex).lowercased())"

        let proxyPayload = ProxyAPICallRequest(
            authIndex: authIndex,
            method: "GET",
            url: "https://api.anthropic.com/api/oauth/usage",
            header: [
                "Authorization": "Bearer $TOKEN$",
                "anthropic-beta": "oauth-2025-04-20",
                "User-Agent": "claude-code/2.0.32"
            ],
            data: nil
        )

        var fiveHour: AIUsageWindow?
        var sevenDay: AIUsageWindow?

        if let response = await proxyAPICall(baseURL: baseURL, managementKey: managementKey, payload: proxyPayload),
           response.statusCode == 200,
           let bodyString = response.body,
           let bodyData = bodyString.data(using: .utf8),
           let usage = try? JSONDecoder().decode(ClaudeOAuthUsageResponse.self, from: bodyData) {
            if let w5 = usage.fiveHour, let pct = w5.utilization {
                fiveHour = AIUsageWindow(
                    usedPercent: pct,
                    windowMinutes: 300,
                    resetsAt: w5.resetsAt.flatMap { AIUsageWindow.parseISO8601($0) },
                    resetDescription: nil,
                    customTag: "5h"
                )
            }
            if let w7 = usage.sevenDay, let pct = w7.utilization {
                sevenDay = AIUsageWindow(
                    usedPercent: pct,
                    windowMinutes: 10080,
                    resetsAt: w7.resetsAt.flatMap { AIUsageWindow.parseISO8601($0) },
                    resetDescription: nil,
                    customTag: "7d"
                )
            }
        }

        // Fallback to cached rate-limit signals on auth-files if live oauth/usage failed
        if fiveHour == nil && sevenDay == nil {
            let fallback = parseClaudeFallbackSignals(from: file.modelQuotas)
            fiveHour = fallback.fiveHour
            sevenDay = fallback.sevenDay
        }

        guard fiveHour != nil || sevenDay != nil else {
            return AIProviderUsage(
                id: itemID,
                kind: .claude,
                primary: nil,
                secondary: nil,
                tertiary: nil,
                cost: nil,
                planLabel: nil,
                accountEmail: accountEmail,
                errorMessage: "Quota unavailable",
                source: "cliproxy"
            )
        }

        return AIProviderUsage(
            id: itemID,
            kind: .claude,
            primary: fiveHour,
            secondary: sevenDay,
            tertiary: nil,
            cost: nil,
            planLabel: nil,
            accountEmail: accountEmail,
            errorMessage: nil,
            source: "cliproxy"
        )
    }

    private nonisolated static func parseClaudeFallbackSignals(
        from modelQuotas: [String: ModelQuotaEntry]?
    ) -> (fiveHour: AIUsageWindow?, sevenDay: AIUsageWindow?) {
        guard let modelQuotas, !modelQuotas.isEmpty else { return (nil, nil) }

        let latestSignals = modelQuotas.values
            .sorted { lhs, rhs in
                let lDate = lhs.observedAt.flatMap { AIUsageWindow.parseISO8601($0) } ?? .distantPast
                let rDate = rhs.observedAt.flatMap { AIUsageWindow.parseISO8601($0) } ?? .distantPast
                return lDate > rDate
            }
            .compactMap(\.signals)
            .first { signals in
                signals["Anthropic-Ratelimit-Unified-5h-Utilization"] != nil
                    || signals["Anthropic-Ratelimit-Unified-7d-Utilization"] != nil
            }

        guard let signals = latestSignals else { return (nil, nil) }

        func parseWindow(prefix: String, minutes: Int, tag: String) -> AIUsageWindow? {
            guard let utilStr = signals["Anthropic-Ratelimit-Unified-\(prefix)-Utilization"],
                  let fraction = Double(utilStr) else {
                return nil
            }
            let resetDate: Date? = signals["Anthropic-Ratelimit-Unified-\(prefix)-Reset"]
                .flatMap { Double($0) }
                .map { Date(timeIntervalSince1970: $0) }
            let percent = fraction <= 1.0 ? fraction * 100.0 : fraction
            return AIUsageWindow(
                usedPercent: percent,
                windowMinutes: minutes,
                resetsAt: resetDate,
                resetDescription: nil,
                customTag: tag
            )
        }

        return (
            parseWindow(prefix: "5h", minutes: 300, tag: "5h"),
            parseWindow(prefix: "7d", minutes: 10080, tag: "7d")
        )
    }

    // MARK: - Antigravity Usage (Gemini + Claude/GPT Pools)

    private nonisolated static func fetchAntigravityUsage(
        file: AuthFileEntry,
        baseURL: URL,
        managementKey: String
    ) async -> AIProviderUsage? {
        guard let authIndex = file.authIndex else { return nil }
        let accountEmail = file.resolvedEmail
        let itemID = "cliproxy-antigravity-\((accountEmail ?? authIndex).lowercased())"

        let proxyPayload = ProxyAPICallRequest(
            authIndex: authIndex,
            method: "POST",
            url: "https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels",
            header: [
                "Authorization": "Bearer $TOKEN$",
                "Content-Type": "application/json",
                "User-Agent": "antigravity/1.11.5 darwin/arm64"
            ],
            data: "{}"
        )

        guard let response = await proxyAPICall(baseURL: baseURL, managementKey: managementKey, payload: proxyPayload),
              response.statusCode == 200,
              let bodyString = response.body,
              let bodyData = bodyString.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(AntigravityModelsResponse.self, from: bodyData),
              let models = decoded.models else {
            return AIProviderUsage(
                id: itemID,
                kind: .antigravity,
                primary: nil,
                secondary: nil,
                tertiary: nil,
                cost: nil,
                planLabel: nil,
                accountEmail: accountEmail,
                errorMessage: "Quota unavailable",
                source: "cliproxy"
            )
        }

        var worstGemini: (remaining: Double, resetAt: Date?)?
        var worstClaude: (remaining: Double, resetAt: Date?)?

        func updateWorst(
            _ current: inout (remaining: Double, resetAt: Date?)?,
            remaining: Double,
            resetDate: Date?
        ) {
            guard let existing = current else {
                current = (remaining, resetDate)
                return
            }
            if remaining < existing.remaining {
                current = (remaining, resetDate)
            } else if remaining == existing.remaining, existing.resetAt == nil, resetDate != nil {
                current = (remaining, resetDate)
            }
        }

        for (modelName, entry) in models {
            let lower = modelName.lowercased()
            // Skip preview tab models which lack meaningful quota buckets
            if lower.hasPrefix("tab_") { continue }
            guard let qi = entry.quotaInfo else { continue }

            let resetDate = qi.resetTime.flatMap { str -> Date? in
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : AIUsageWindow.parseISO8601(trimmed)
            }
            // Google proto3 JSON omits remainingFraction when 0.0 (100% used) and may omit resetTime when untouched.
            guard qi.remainingFraction != nil || resetDate != nil else { continue }
            let remaining = min(max(qi.remainingFraction ?? 0.0, 0.0), 1.0)

            let isGemini = lower.hasPrefix("gemini") || entry.modelProvider == "MODEL_PROVIDER_GOOGLE"
            let isClaudeOrGPT = lower.hasPrefix("claude")
                || lower.hasPrefix("gpt")
                || entry.modelProvider == "MODEL_PROVIDER_ANTHROPIC"
                || entry.modelProvider == "MODEL_PROVIDER_OPENAI"

            if isGemini {
                updateWorst(&worstGemini, remaining: remaining, resetDate: resetDate)
            } else if isClaudeOrGPT {
                updateWorst(&worstClaude, remaining: remaining, resetDate: resetDate)
            }
        }

        let now = Date()
        func buildWindow(pool: (remaining: Double, resetAt: Date?)?, poolSuffix: String) -> AIUsageWindow? {
            guard let pool else { return nil }
            let usedPercent = min(max((1.0 - pool.remaining) * 100.0, 0), 100)
            let isWeekly: Bool = {
                guard let resetAt = pool.resetAt else { return false }
                return resetAt.timeIntervalSince(now) > 12 * 3600
            }()
            let windowMinutes = isWeekly ? 10080 : 300
            let durationTag = isWeekly ? "7d" : "5h"
            return AIUsageWindow(
                usedPercent: usedPercent,
                windowMinutes: windowMinutes,
                resetsAt: pool.resetAt,
                resetDescription: nil,
                customTag: "\(durationTag) \(poolSuffix)"
            )
        }

        let geminiWindow = buildWindow(pool: worstGemini, poolSuffix: "GEM")
        let claudeWindow = buildWindow(pool: worstClaude, poolSuffix: "CLD")

        let primary = geminiWindow ?? claudeWindow
        let secondary = geminiWindow != nil ? claudeWindow : nil

        return AIProviderUsage(
            id: itemID,
            kind: .antigravity,
            primary: primary,
            secondary: secondary,
            tertiary: nil,
            cost: nil,
            planLabel: nil,
            accountEmail: accountEmail,
            errorMessage: primary == nil ? "No quota buckets" : nil,
            source: "cliproxy"
        )
    }

    // MARK: - Wire DTOs

    private struct AuthFilesResponse: Decodable, Sendable {
        let files: [AuthFileEntry]?
    }

    private struct AuthFileEntry: Decodable, Sendable {
        let id: String?
        let name: String?
        let provider: String?
        let type: String?
        let email: String?
        let account: String?
        let label: String?
        let authIndex: String?
        let status: String?
        let statusMessage: String?
        let disabled: Bool?
        let unavailable: Bool?
        let modelQuotas: [String: ModelQuotaEntry]?

        enum CodingKeys: String, CodingKey {
            case id, name, provider, type, email, account, label, status, disabled, unavailable
            case authIndex = "auth_index"
            case statusMessage = "status_message"
            case modelQuotas = "model_quotas"
        }

        var normalizedProvider: String {
            (provider ?? type ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        }

        var resolvedEmail: String? {
            for candidate in [email, account, label, name] {
                if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                    return value
                }
            }
            return nil
        }
    }

    private struct ModelQuotaEntry: Decodable, Sendable {
        let observedAt: String?
        let signals: [String: String]?

        enum CodingKeys: String, CodingKey {
            case observedAt = "observed_at"
            case signals
        }
    }

    private struct ProxyAPICallRequest: Encodable, Sendable {
        let authIndex: String
        let method: String
        let url: String
        let header: [String: String]
        let data: String?
    }

    private struct ProxyAPICallResponse: Decodable, Sendable {
        let statusCode: Int?
        let body: String?

        enum CodingKeys: String, CodingKey {
            case statusCode = "status_code"
            case body
        }
    }

    private struct ClaudeOAuthUsageResponse: Decodable, Sendable {
        let fiveHour: ClaudeRateBucket?
        let sevenDay: ClaudeRateBucket?

        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
        }
    }

    private struct ClaudeRateBucket: Decodable, Sendable {
        let utilization: Double?
        let resetsAt: String?

        enum CodingKeys: String, CodingKey {
            case utilization
            case resetsAt = "resets_at"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let d = try? c.decode(Double.self, forKey: .utilization) {
                utilization = d
            } else if let i = try? c.decode(Int.self, forKey: .utilization) {
                utilization = Double(i)
            } else {
                utilization = nil
            }
            resetsAt = try? c.decode(String.self, forKey: .resetsAt)
        }
    }

    private struct AntigravityModelsResponse: Decodable, Sendable {
        let models: [String: AntigravityModelInfo]?
    }

    private struct AntigravityModelInfo: Decodable, Sendable {
        let quotaInfo: AntigravityQuotaInfo?
        let modelProvider: String?
    }

    private struct AntigravityQuotaInfo: Decodable, Sendable {
        let remainingFraction: Double?
        let resetTime: String?

        enum CodingKeys: String, CodingKey {
            case remainingFraction
            case resetTime
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let d = try? c.decode(Double.self, forKey: .remainingFraction) {
                remainingFraction = d
            } else if let i = try? c.decode(Int.self, forKey: .remainingFraction) {
                remainingFraction = Double(i)
            } else {
                remainingFraction = nil
            }
            resetTime = try? c.decode(String.self, forKey: .resetTime)
        }
    }
}
