//
//  ProtonPassManager.swift
//  boringNotch
//

import AppKit
import Combine
import Defaults
import Foundation
import SwiftUI

extension Notification.Name {
    static let protonPassDidCopy = Notification.Name("ProtonPassDidCopy")
    static let protonPassRequestClose = Notification.Name("ProtonPassRequestClose")
    static let protonPassFocusSearch = Notification.Name("ProtonPassFocusSearch")
}

@MainActor
final class ProtonPassManager: ObservableObject {
    static let shared = ProtonPassManager()

    // MARK: - Published State

    @Published var authState: ProtonPassAuthState = .idle
    @Published var detectedCLIPath: String?
    @Published var accountEmail: String?
    @Published var vaults: [ProtonPassVault] = []
    @Published var items: [ProtonPassItem] = [] {
        didSet {
            recomputeAndSyncSelection()
        }
    }
    @Published var isLoading: Bool = false
    @Published var isLoadingDetail: Bool = false
    @Published var errorMessage: String?
    @Published var lastUpdated: Date?

    // Search & Filtering
    @Published var searchQuery: String = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            recomputeAndSyncSelection()
        }
    }
    @Published var selectedCategory: ProtonPassFilterCategory = .all {
        didSet {
            guard selectedCategory != oldValue else { return }
            recomputeAndSyncSelection()
        }
    }
    @Published var selectedVaultShareId: String? = nil {
        didSet {
            guard selectedVaultShareId != oldValue else { return }
            recomputeAndSyncSelection()
        }
    }

    // Cached derived lists (recomputed only when their inputs change)
    @Published private(set) var availableCategories: [ProtonPassFilterCategory] = [.all]
    @Published private(set) var filteredItems: [ProtonPassItem] = []
    @Published private(set) var frontmostAppName: String? = nil

    // Selection & Detail
    @Published var selectedItemId: String?
    @Published private(set) var detailsCache: [String: ProtonPassItemDetail] = [:]
    @Published private(set) var fallbackTOTPCodes: [String: CachedFallbackTOTP] = [:]
    @Published var revealedFieldIDs: Set<String> = []
    @Published var copiedFieldId: String?
    @Published var detailErrorMessage: String?

    // Stay-Open Pin After Copy (deadline-based; no per-second publishing)
    @Published private(set) var keepOpenDeadline: Date? = nil

    var isKeepingNotchOpen: Bool {
        keepOpenDeadline != nil
    }

    // MARK: - Private Tasks & State

    private let cli = ProtonPassCLIService.shared
    private var fetchTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var loginTask: Task<Void, Never>?
    private var copiedFeedbackTask: Task<Void, Never>?
    private var clipboardClearTask: Task<Void, Never>?
    private var keepOpenTask: Task<Void, Never>?
    private var closedSelectionRetentionTask: Task<Void, Never>?
    private var secretEvictionTask: Task<Void, Never>?
    private var lastCopiedChangeCount: Int?
    private var defaultsCancellables = Set<AnyCancellable>()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var recentItemIDs: [String] = []
    private var fallbackFetchesInFlight: Set<String> = []
    private var suppressDerivedRecompute: Bool = false

    /// Refresh vaults automatically if older than 5 minutes when tab opens.
    private let cacheTTL: TimeInterval = 300

    /// Cached secrets (item details, fallback TOTP codes) are dropped after the notch has been closed this long.
    private let secretEvictionDelay: TimeInterval = 120

    private init() {
        detectedCLIPath = ProtonPassCLIService.resolveCLIPath(customPath: Defaults[.protonPassCustomCLIPath])
        recentItemIDs = Defaults[.protonPassRecentItemIDs]

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            let token = workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.handleScreenLocked()
                }
            }
            workspaceObservers.append(token)
        }

        Defaults.publisher(.protonPassCustomCLIPath)
            .dropFirst()
            .sink { [weak self] change in
                Task { @MainActor in
                    guard let self else { return }
                    self.detectedCLIPath = ProtonPassCLIService.resolveCLIPath(customPath: change.newValue)
                    if self.detectedCLIPath == nil {
                        self.authState = .notInstalled
                    } else if self.authState == .notInstalled {
                        self.authState = .idle
                    }
                }
            }
            .store(in: &defaultsCancellables)

        Defaults.publisher(.enableProtonPass)
            .dropFirst()
            .sink { [weak self] change in
                Task { @MainActor in
                    guard let self else { return }
                    if !change.newValue {
                        self.cancelKeepOpen()
                        if BoringViewCoordinator.shared.currentView == .protonPass {
                            BoringViewCoordinator.shared.currentView = .home
                        }
                    }
                }
            }
            .store(in: &defaultsCancellables)
    }

    // MARK: - Derived Lists

    private func recomputeDerivedLists() {
        let categories = ProtonPassSearchEngine.availableCategories(for: items)
        if categories != availableCategories {
            availableCategories = categories
        }
        filteredItems = ProtonPassSearchEngine.filterAndRank(
            items: items,
            query: searchQuery,
            category: selectedCategory,
            vaultShareId: selectedVaultShareId,
            recentIDs: recentItemIDs,
            frontmostAppName: frontmostAppName
        )
    }

    private func recomputeAndSyncSelection() {
        guard !suppressDerivedRecompute else { return }
        recomputeDerivedLists()
        syncSelectionWithFilteredItems()
    }

    func captureFrontmostApp(_ appName: String?) {
        guard appName != frontmostAppName else { return }
        frontmostAppName = appName
        recomputeAndSyncSelection()
    }

    // MARK: - Computed Selection

    var selectedItem: ProtonPassItem? {
        guard let selectedItemId else { return filteredItems.first }
        return filteredItems.first(where: { $0.id == selectedItemId })
            ?? items.first(where: { $0.id == selectedItemId })
    }

    var selectedDetail: ProtonPassItemDetail? {
        guard let item = selectedItem else { return nil }
        return detailsCache[item.id]
    }

    // MARK: - Lifecycle Hooks

    func handleTabOpened() {
        closedSelectionRetentionTask?.cancel()
        closedSelectionRetentionTask = nil
        secretEvictionTask?.cancel()
        secretEvictionTask = nil

        if frontmostAppName == nil,
           let app = NSWorkspace.shared.frontmostApplication,
           app.bundleIdentifier != Bundle.main.bundleIdentifier {
            captureFrontmostApp(app.localizedName)
        }

        detectedCLIPath = ProtonPassCLIService.resolveCLIPath(customPath: Defaults[.protonPassCustomCLIPath])

        guard detectedCLIPath != nil else {
            authState = .notInstalled
            return
        }

        if case .loggingIn = authState {
            return
        }

        let needsFetch: Bool
        if items.isEmpty {
            needsFetch = true
        } else if let lastUpdated, Date().timeIntervalSince(lastUpdated) > cacheTTL {
            needsFetch = true
        } else {
            needsFetch = false
        }

        if needsFetch && !isLoading {
            refresh(force: false)
        } else {
            syncSelectionWithFilteredItems()
            if let item = selectedItem {
                ensureDetailLoaded(for: item)
            }
        }
    }

    func handleNotchClosed() {
        revealedFieldIDs.removeAll()
        cancelKeepOpen()

        closedSelectionRetentionTask?.cancel()
        closedSelectionRetentionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard let self, !Task.isCancelled else { return }
            self.suppressDerivedRecompute = true
            self.searchQuery = ""
            self.selectedCategory = .all
            self.selectedVaultShareId = nil
            self.frontmostAppName = nil
            self.selectedItemId = nil
            self.suppressDerivedRecompute = false
            self.recomputeDerivedLists()
        }

        secretEvictionTask?.cancel()
        let evictionDelay = secretEvictionDelay
        secretEvictionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(evictionDelay))
            guard let self, !Task.isCancelled else { return }
            self.evictSensitiveCache()
        }
    }

    /// Drops decrypted details and generated codes; item metadata stays so reopening is instant
    /// and the selected item's detail is lazily re-fetched.
    private func evictSensitiveCache() {
        detailsCache = [:]
        fallbackTOTPCodes = [:]
        revealedFieldIDs.removeAll()
    }

    func handleScreenLocked() {
        fetchTask?.cancel()
        detailTask?.cancel()
        keepOpenTask?.cancel()
        closedSelectionRetentionTask?.cancel()
        secretEvictionTask?.cancel()
        secretEvictionTask = nil

        suppressDerivedRecompute = true
        keepOpenDeadline = nil
        items = []
        vaults = []
        detailsCache = [:]
        fallbackTOTPCodes = [:]
        fallbackFetchesInFlight.removeAll()
        revealedFieldIDs.removeAll()
        selectedItemId = nil
        searchQuery = ""
        selectedCategory = .all
        selectedVaultShareId = nil
        frontmostAppName = nil
        copiedFieldId = nil
        lastUpdated = nil
        suppressDerivedRecompute = false
        recomputeDerivedLists()

        // Immediately wipe concealed secret from clipboard if we put it there
        if let expectedChangeCount = lastCopiedChangeCount,
           NSPasteboard.general.changeCount == expectedChangeCount {
            NSPasteboard.general.clearContents()
        }
        lastCopiedChangeCount = nil
        clipboardClearTask?.cancel()
    }

    // MARK: - Refresh & Auth

    func refresh(force: Bool = true) {
        if cli.isLoginInProgress {
            return
        }

        detectedCLIPath = ProtonPassCLIService.resolveCLIPath(customPath: Defaults[.protonPassCustomCLIPath])
        guard let cliPath = detectedCLIPath else {
            authState = .notInstalled
            isLoading = false
            return
        }

        fetchTask?.cancel()
        isLoading = true
        errorMessage = nil
        if items.isEmpty && authState != .authenticated {
            authState = .checking
        }

        fetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.cli.fetchAllVaultsAndItems(cliPath: cliPath)
                guard !Task.isCancelled else { return }

                // Prune details for items that no longer exist, then overlay fresh hydrated details
                let validIDs = Set(result.items.map(\.id))
                var mergedDetails = self.detailsCache.filter { validIDs.contains($0.key) }
                for (key, detail) in result.details {
                    mergedDetails[key] = detail
                }
                self.detailsCache = mergedDetails

                self.vaults = result.vaults
                if let shareId = self.selectedVaultShareId,
                   !result.vaults.contains(where: { $0.shareId == shareId }) {
                    self.selectedVaultShareId = nil
                }
                self.items = result.items
                self.authState = .authenticated
                self.lastUpdated = Date()
                if result.partialErrors.isEmpty {
                    self.errorMessage = nil
                } else {
                    self.errorMessage = result.partialErrors.count == 1
                        ? result.partialErrors[0]
                        : "\(result.partialErrors.count) vaults could not be loaded."
                }
                self.isLoading = false

                self.syncSelectionWithFilteredItems()
                if let current = self.selectedItem {
                    self.ensureDetailLoaded(for: current)
                }

                // Best-effort account email fetch for Settings display
                if self.accountEmail == nil {
                    self.accountEmail = try? await self.cli.checkSession(cliPath: cliPath)
                }
            } catch is CancellationError {
                self.isLoading = false
            } catch let cliError as ProtonPassCLIError {
                guard !Task.isCancelled else { return }
                self.isLoading = false
                switch cliError {
                case .notInstalled:
                    self.authState = .notInstalled
                case .notAuthenticated:
                    self.authState = .notAuthenticated
                    self.items = []
                    self.detailsCache = [:]
                case .sessionLocked:
                    self.authState = .sessionLocked
                default:
                    if self.items.isEmpty {
                        self.authState = .error(cliError.localizedDescription)
                    } else {
                        self.errorMessage = cliError.localizedDescription
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoading = false
                if self.items.isEmpty {
                    self.authState = .error(error.localizedDescription)
                } else {
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func startBrowserLogin() {
        detectedCLIPath = ProtonPassCLIService.resolveCLIPath(customPath: Defaults[.protonPassCustomCLIPath])
        guard let cliPath = detectedCLIPath else {
            authState = .notInstalled
            return
        }

        fetchTask?.cancel()
        loginTask?.cancel()
        errorMessage = nil
        authState = .loggingIn(url: nil, isFinishing: false)

        loginTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.cli.startBrowserLogin(
                    cliPath: cliPath,
                    onLoginURL: { [weak self] urlString in
                        Task { @MainActor in
                            guard let self else { return }
                            // pass-cli already opens the default browser; the UI offers a manual "open link" button.
                            self.authState = .loggingIn(url: urlString, isFinishing: false)
                        }
                    },
                    onFinishing: { [weak self] in
                        Task { @MainActor in
                            guard let self else { return }
                            if case .loggingIn(let url, _) = self.authState {
                                self.authState = .loggingIn(url: url, isFinishing: true)
                            }
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                self.authState = .checking
                self.refresh(force: true)
            } catch is CancellationError {
                if case .loggingIn = self.authState {
                    self.authState = .notAuthenticated
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.errorMessage = error.localizedDescription
                self.authState = .notAuthenticated
            }
        }
    }

    func cancelBrowserLogin() {
        loginTask?.cancel()
        loginTask = nil
        cli.cancelBrowserLogin()
        authState = .notAuthenticated
    }

    func unlockSession(code: String) {
        guard let cliPath = detectedCLIPath else { return }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        isLoading = true
        errorMessage = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.cli.unlockSession(cliPath: cliPath, code: trimmed)
                self.isLoading = false
                self.refresh(force: true)
            } catch {
                self.isLoading = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func logout() {
        guard let cliPath = detectedCLIPath else { return }
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.cli.logout(cliPath: cliPath, force: false)
            self.handleScreenLocked()
            self.accountEmail = nil
            self.authState = .notAuthenticated
        }
    }

    // MARK: - Selection & Detail Hydration

    func selectItem(_ item: ProtonPassItem) {
        guard selectedItemId != item.id else {
            ensureDetailLoaded(for: item)
            return
        }
        selectedItemId = item.id
        revealedFieldIDs.removeAll()
        detailErrorMessage = nil
        ensureDetailLoaded(for: item)
    }

    func selectNextItem() {
        let list = filteredItems
        guard !list.isEmpty else { return }
        if let currentId = selectedItemId,
           let idx = list.firstIndex(where: { $0.id == currentId }) {
            let nextIdx = min(idx + 1, list.count - 1)
            selectItem(list[nextIdx])
        } else {
            selectItem(list[0])
        }
    }

    func selectPreviousItem() {
        let list = filteredItems
        guard !list.isEmpty else { return }
        if let currentId = selectedItemId,
           let idx = list.firstIndex(where: { $0.id == currentId }) {
            let prevIdx = max(idx - 1, 0)
            selectItem(list[prevIdx])
        } else {
            selectItem(list[0])
        }
    }

    private func syncSelectionWithFilteredItems() {
        let list = filteredItems
        if let currentId = selectedItemId, list.contains(where: { $0.id == currentId }) {
            return
        }
        if let first = list.first {
            selectedItemId = first.id
            revealedFieldIDs.removeAll()
            detailErrorMessage = nil
            ensureDetailLoaded(for: first)
        } else {
            selectedItemId = nil
        }
    }

    func ensureDetailLoaded(for item: ProtonPassItem) {
        if let cached = detailsCache[item.id] {
            // If any TOTP field can't be generated locally, fetch fallback codes from the CLI
            if detailNeedsFallbackTOTP(cached, item: item) {
                fetchFallbackTOTP(for: item)
            }
            return
        }

        guard let cliPath = detectedCLIPath else { return }
        detailTask?.cancel()
        isLoadingDetail = true
        detailErrorMessage = nil

        let targetId = item.id
        detailTask = Task { [weak self] in
            guard let self else { return }
            do {
                let detail = try await self.cli.fetchItemDetail(
                    cliPath: cliPath,
                    shareId: item.shareId,
                    itemId: item.itemId,
                    vaultName: item.vaultName
                )
                guard !Task.isCancelled else { return }
                self.detailsCache[targetId] = detail
                self.isLoadingDetail = false
                if self.detailNeedsFallbackTOTP(detail, item: item) {
                    self.fetchFallbackTOTP(for: item)
                }
            } catch is CancellationError {
                self.isLoadingDetail = false
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoadingDetail = false
                self.detailErrorMessage = error.localizedDescription
            }
        }
    }

    private func fetchFallbackTOTP(for item: ProtonPassItem) {
        guard let cliPath = detectedCLIPath else { return }
        let targetId = item.id
        guard fallbackFetchesInFlight.insert(targetId).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            defer { self.fallbackFetchesInFlight.remove(targetId) }
            if let codes = try? await self.cli.fetchTOTPCodes(cliPath: cliPath, shareId: item.shareId, itemId: item.itemId) {
                self.storeFallbackTOTPCodes(codes, item: item)
            }
        }
    }

    func toggleReveal(fieldId: String) {
        if revealedFieldIDs.contains(fieldId) {
            revealedFieldIDs.remove(fieldId)
        } else {
            revealedFieldIDs.insert(fieldId)
        }
    }

    // MARK: - Copy, Concealed Clipboard & 60s Keep-Open

    func copyField(_ field: ProtonPassCopyField, for item: ProtonPassItem) {
        let valueToCopy: String
        switch field.kind {
        case .totp:
            if let params = field.totpParameters {
                valueToCopy = TOTPGenerator.generate(parameters: params).code
            } else if let generated = TOTPGenerator.generate(uriOrSecret: field.value) {
                valueToCopy = generated.code
            } else if let fallback = fallbackTOTP(for: item.id, fieldId: field.id) {
                valueToCopy = fallback.code
            } else {
                // Trigger async CLI fetch and copy once ready
                copyTOTPViaCLI(field: field, item: item)
                return
            }
        case .cardNumber:
            valueToCopy = field.value.filter { !$0.isWhitespace }
        default:
            valueToCopy = field.value
        }

        performCopy(value: valueToCopy, fieldId: field.id, concealed: field.isConcealed, item: item)
    }

    func copyShortcutIndex(_ index: Int) {
        guard let item = selectedItem, let detail = selectedDetail else { return }
        if let field = detail.copyableFields.first(where: { $0.shortcutIndex == index }) {
            copyField(field, for: item)
        }
    }

    func copyPrimaryAction() {
        guard let item = selectedItem, let detail = selectedDetail else { return }
        // Prefer password for logins, card number for cards, otherwise first copyable field
        if let preferred = detail.copyableFields.first(where: { $0.id == "password" || $0.id == "cardNumber" || $0.id == "aliasAddress" || $0.id == "wifiPassword" })
            ?? detail.copyableFields.first
        {
            copyField(preferred, for: item)
        }
    }

    private func copyTOTPViaCLI(field: ProtonPassCopyField, item: ProtonPassItem) {
        guard let cliPath = detectedCLIPath else { return }
        Task { [weak self] in
            guard let self else { return }
            guard let codes = try? await self.cli.fetchTOTPCodes(cliPath: cliPath, shareId: item.shareId, itemId: item.itemId) else {
                return
            }
            self.storeFallbackTOTPCodes(codes, item: item, extraField: field)
            if let cached = self.fallbackTOTP(for: item.id, fieldId: field.id) {
                self.performCopy(value: cached.code, fieldId: field.id, concealed: true, item: item)
            }
        }
    }

    // MARK: - Fallback TOTP (CLI-generated)

    private func fallbackTOTPKey(itemId: String, fieldId: String) -> String {
        "\(itemId)::\(fieldId)"
    }

    func fallbackTOTP(for itemId: String, fieldId: String) -> CachedFallbackTOTP? {
        guard let cached = fallbackTOTPCodes[fallbackTOTPKey(itemId: itemId, fieldId: fieldId)],
              cached.isValid() else {
            return nil
        }
        return cached
    }

    /// Expiry of the current 30-second TOTP window.
    private static func fallbackTOTPExpiration(from now: Date = Date()) -> Date {
        let epoch = Int(now.timeIntervalSince1970)
        let remaining = max(1, 30 - (epoch % 30))
        return now.addingTimeInterval(TimeInterval(remaining))
    }

    private static func isTOTPField(_ field: ProtonPassCopyField) -> Bool {
        if case .totp = field.kind { return true }
        return false
    }

    /// Maps CLI-returned codes onto the item's TOTP fields and caches them with their window expiry.
    private func storeFallbackTOTPCodes(
        _ codes: [String: String],
        item: ProtonPassItem,
        extraField: ProtonPassCopyField? = nil
    ) {
        var totpFields = detailsCache[item.id]?.copyableFields.filter(Self.isTOTPField) ?? []
        if let extraField, Self.isTOTPField(extraField), !totpFields.contains(where: { $0.id == extraField.id }) {
            totpFields.append(extraField)
        }
        guard !totpFields.isEmpty else { return }

        let expiresAt = Self.fallbackTOTPExpiration()
        for field in totpFields {
            var code: String?
            if field.id == "totp" {
                code = codes["totp"]
            }
            if code == nil, let key = field.totpLookupKey {
                code = codes[key]
                    ?? codes.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value
            }
            if code == nil, totpFields.count == 1 {
                code = codes["totp"] ?? codes.values.first
            }
            if let code {
                fallbackTOTPCodes[fallbackTOTPKey(itemId: item.id, fieldId: field.id)] =
                    CachedFallbackTOTP(code: code, expiresAt: expiresAt)
            }
        }
    }

    private func detailNeedsFallbackTOTP(_ detail: ProtonPassItemDetail, item: ProtonPassItem) -> Bool {
        detail.copyableFields.contains { field in
            Self.isTOTPField(field)
                && field.totpParameters == nil
                && fallbackTOTP(for: item.id, fieldId: field.id) == nil
        }
    }

    private func performCopy(value: String, fieldId: String, concealed: Bool, item: ProtonPassItem) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        let pbItem = NSPasteboardItem()
        pbItem.setString(value, forType: .string)
        if concealed {
            pbItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            pbItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        }
        pasteboard.writeObjects([pbItem])

        let changeCount = pasteboard.changeCount
        lastCopiedChangeCount = concealed ? changeCount : nil

        if Defaults[.enableHaptics] {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        }

        // Track opaque recent item ID only (never secrets)
        recordRecentItem(id: item.id)

        // Visual feedback pill on the clicked box
        withAnimation(.spring(response: 0.25, dampingFraction: 0.78)) {
            copiedFieldId = fieldId
        }
        copiedFeedbackTask?.cancel()
        copiedFeedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1400))
            guard let self, !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                if self.copiedFieldId == fieldId {
                    self.copiedFieldId = nil
                }
            }
        }

        // Schedule concealed clipboard auto-clear
        clipboardClearTask?.cancel()
        let clearSeconds = Defaults[.protonPassClipboardClearSeconds]
        if concealed && clearSeconds > 0 {
            clipboardClearTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(clearSeconds))
                guard let self, !Task.isCancelled else { return }
                if NSPasteboard.general.changeCount == changeCount {
                    NSPasteboard.general.clearContents()
                    if self.lastCopiedChangeCount == changeCount {
                        self.lastCopiedChangeCount = nil
                    }
                }
            }
        }

        // Keep notch open for configured duration (default 60s) so user can copy email -> password -> TOTP
        let keepOpenSeconds = Defaults[.protonPassKeepOpenSeconds]
        if keepOpenSeconds > 0 {
            startKeepOpenTimer(seconds: keepOpenSeconds)
        }

        // Notify ContentView to resign key focus so Cmd+V goes straight to the user's browser/app
        NotificationCenter.default.post(name: .protonPassDidCopy, object: nil)
    }

    func startKeepOpenTimer(seconds: Int) {
        keepOpenTask?.cancel()
        guard seconds > 0 else {
            keepOpenDeadline = nil
            return
        }

        keepOpenDeadline = Date().addingTimeInterval(TimeInterval(seconds))
        keepOpenTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            self.keepOpenDeadline = nil
        }
    }

    func cancelKeepOpen(andCloseNotch: Bool = false) {
        keepOpenTask?.cancel()
        keepOpenTask = nil
        keepOpenDeadline = nil
        if andCloseNotch {
            NotificationCenter.default.post(name: .protonPassRequestClose, object: nil)
        }
    }

    private func recordRecentItem(id: String) {
        var recents = recentItemIDs
        recents.removeAll(where: { $0 == id })
        recents.insert(id, at: 0)
        if recents.count > 15 {
            recents = Array(recents.prefix(15))
        }
        recentItemIDs = recents
        Defaults[.protonPassRecentItemIDs] = recents
        recomputeDerivedLists()
    }
}
