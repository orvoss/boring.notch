//
//  OmniaManager.swift
//  boringNotch
//
//  State, Matrix /sync loop, account data, quick reply, reactions, snooze,
//  sneak peeks, call alerts and deep-linking for the omnia integration.
//
//  Security: never log access tokens or message content.
//

import AppKit
import Combine
import Defaults
import Foundation
import Network
import os
import SwiftUI

// MARK: - Inbox Filter

enum OmniaInboxFilter: String, CaseIterable, Identifiable, Sendable {
    case unread = "unread"
    case all = "all"
    case codes = "codes"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .unread: return "Unread"
        case .all: return "All"
        case .codes: return "Codes"
        }
    }
}

// MARK: - Notifications

extension Notification.Name {
    static let omniaKeyInputChanged = Notification.Name("omniaKeyInputChanged")
    static let omniaDidClickOutside = Notification.Name("omniaDidClickOutside")
    static let omniaOpenNotchToChat = Notification.Name("omniaOpenNotchToChat")
}

// MARK: - Persistent Sync Cache Types (nonisolated for background encoding/decoding)

private struct OmniaMemberInfo: Codable, Sendable {
    var displayName: String?
    var avatarMXC: String?
    var membership: String
}

private struct OmniaReactionRecord: Codable, Sendable {
    let sender: String
    let emoji: String
}

private struct OmniaEditRecord: Codable, Sendable {
    let body: String
    let ts: Int64
}

private struct OmniaCachedRoomState: Codable, Sendable {
    let roomID: String
    let name: String?
    let avatarMXC: String?
    let isSpace: Bool
    let isEncrypted: Bool
    let bridgeProtocol: String?
    let bridgeBotID: String?
    let members: [String: OmniaMemberInfo]
    let heroes: [String]
    let joinedMemberCount: Int?
    let invitedMemberCount: Int?
    let eventsByID: [String: MatrixRawEvent]
    let timelineOrder: [String]
    let redactedEventIDs: Set<String>
    let reactionsByTarget: [String: [String: OmniaReactionRecord]]
    let reactionTargetByEventID: [String: String]
    let editsByTarget: [String: OmniaEditRecord]
    let notificationCount: Int
    let highlightCount: Int
    let isMarkedUnread: Bool
    let isPinned: Bool
    let fullyReadEventID: String?
    let lastActivityTs: Int64
}

private struct OmniaSyncCacheSnapshot: Codable, Sendable {
    static let currentVersion = 1

    let version: Int
    let homeserverURL: String
    let userID: String
    let nextBatch: String
    let directRoomIDs: [String]
    let accountData: OmniaAccountDataState
    let rooms: [OmniaCachedRoomState]
}

// MARK: - Manager

@MainActor
final class OmniaManager: ObservableObject {
    static let shared = OmniaManager()

    // MARK: Published State

    @Published private(set) var isSignedIn: Bool = false
    @Published private(set) var signedInUserID: String? = nil
    @Published private(set) var homeserverURL: String = Defaults[.omniaHomeserverURL]
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var hasCompletedInitialSync: Bool = false
    @Published private(set) var connectionError: String? = nil

    @Published private(set) var chats: [OmniaChat] = []
    @Published var selectedChatID: String? = nil
    @Published private(set) var activeMessages: [OmniaMessage] = []
    @Published private(set) var isLoadingMessages: Bool = false

    @Published private(set) var totalUnreadCount: Int = 0
    @Published private(set) var unreadChatCount: Int = 0
    @Published private(set) var accountData: OmniaAccountDataState = OmniaAccountDataState()

    @Published private(set) var activeCallAlert: OmniaCallAlert? = nil
    @Published private(set) var activeSneakPeek: OmniaSneakPeekItem? = nil
    @Published private(set) var avatarImages: [String: NSImage] = [:]
    @Published private(set) var mediaImages: [String: NSImage] = [:]

    @Published var activeFilter: OmniaInboxFilter = .unread
    @Published var drafts: [String: String] = [:]
    @Published var isComposing: Bool = false {
        didSet {
            let value = isComposing
            composingLock.withLock { $0 = value }
        }
    }
    @Published private(set) var sendingRoomIDs: Set<String> = []
    @Published private(set) var sendError: String? = nil
    @Published private(set) var copiedCodeFeedback: String? = nil

    /// Thread-safe snapshot for non-`@MainActor` callers (e.g. `BoringViewModel.close()`).
    private nonisolated let composingLock = OSAllocatedUnfairLock(initialState: false)
    nonisolated var isComposingSnapshot: Bool {
        composingLock.withLock { $0 }
    }

    var isSending: Bool {
        !sendingRoomIDs.isEmpty
    }

    func isSending(in chat: OmniaChat) -> Bool {
        chat.memberRoomIDs.contains { sendingRoomIDs.contains($0) }
    }

    // MARK: Internal Types

    private struct LocalEcho {
        let txnID: String
        let roomID: String
        let body: String
        let msgtype: String
        let timestamp: Date
        var assignedEventID: String?
    }

    private struct RoomState {
        let roomID: String
        var name: String?
        var avatarMXC: String?
        var isSpace: Bool = false
        var isEncrypted: Bool = false
        var bridgeProtocol: String?
        var bridgeBotID: String?
        var members: [String: OmniaMemberInfo] = [:]
        var heroes: [String] = []
        var joinedMemberCount: Int?
        var invitedMemberCount: Int?

        var eventsByID: [String: MatrixRawEvent] = [:]
        var timelineOrder: [String] = []
        var redactedEventIDs: Set<String> = []
        var reactionsByTarget: [String: [String: OmniaReactionRecord]] = [:]
        var reactionTargetByEventID: [String: String] = [:]
        var editsByTarget: [String: OmniaEditRecord] = [:]
        var localEchoes: [LocalEcho] = []

        var notificationCount: Int = 0
        var highlightCount: Int = 0
        var isMarkedUnread: Bool = false
        var isPinned: Bool = false
        var fullyReadEventID: String?
        var typingUserIDs: [String] = []
        var lastActivityTs: Int64 = 0
        var hasFetchedHistory: Bool = false
    }

    // MARK: Private Properties

    private var credentials: OmniaCredentials?
    private var syncTask: Task<Void, Never>?
    private var nextBatch: String?
    private var syncFilterID: String?
    private var hasSyncedWithServerSinceLaunch: Bool = false

    private var rooms: [String: RoomState] = [:]
    private var directRoomIDs: Set<String> = []
    private var inFlightAvatars: Set<String> = []
    private var inFlightMedia: Set<String> = []
    private let maxCachedAvatars = 150
    private let maxCachedMedia = 60

    private var sendingCountsByRoom: [String: Int] = [:]
    private var lastTypingSentAt: [String: Date] = [:]
    private var typingStopTasks: [String: Task<Void, Never>] = [:]

    private var sneakPeekHideTask: Task<Void, Never>?
    private var callAlertExpireTask: Task<Void, Never>?
    private var copiedFeedbackTask: Task<Void, Never>?
    private var sendErrorClearTask: Task<Void, Never>?
    private var snoozeWakeTask: Task<Void, Never>?
    private var saveCacheTask: Task<Void, Never>?
    private var reconnectDebounceTask: Task<Void, Never>?

    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.theboredteam.boringNotch.omnia.network")
    private var lastNetworkPathSignature: String?

    private var globalClickMonitor: Any?
    private var cancellables: Set<AnyCancellable> = []

    private let omniaBundleID = "au.dominicrichards.omnia"
    private static let maxCachedEventsPerRoom = 60
    private static let maxPersistedEventsPerRoom = 10

    // MARK: Init

    private init() {
        activeFilter = Defaults[.omniaDefaultFilter] == .all ? .all : .unread
        observeDefaults()
        observeSystemEvents()
        restoreSessionIfPossible()
    }

    private func isCurrentSession(_ creds: OmniaCredentials) -> Bool {
        credentials == creds
    }

    private func observeDefaults() {
        Defaults.publisher(.enableOmnia)
            .dropFirst()
            .sink { [weak self] change in
                let enabled = change.newValue
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if enabled {
                        self.startNetworkMonitor()
                        if self.credentials != nil {
                            self.startSyncLoop()
                        } else {
                            self.restoreSessionIfPossible()
                        }
                    } else {
                        self.stopSyncLoop()
                        self.stopNetworkMonitor()
                        self.endComposing()
                        self.dismissSneakPeek()
                        self.dismissCallAlert()
                        if BoringViewCoordinator.shared.currentView == .omnia {
                            BoringViewCoordinator.shared.currentView = .home
                        }
                    }
                }
            }
            .store(in: &cancellables)

        Defaults.publisher(.omniaDefaultFilter)
            .dropFirst()
            .sink { [weak self] change in
                let filter = change.newValue
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.activeFilter = filter == .all ? .all : .unread
                }
            }
            .store(in: &cancellables)
    }

    private func observeSystemEvents() {
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleReconnectAfterSystemEvent(delaySeconds: 1.5)
                }
            }
            .store(in: &cancellables)

        if Defaults[.enableOmnia] {
            startNetworkMonitor()
        }
    }

    private func startNetworkMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaces = path.availableInterfaces
                .map { "\($0.type):\($0.name)" }
                .sorted()
                .joined(separator: ",")
            let signature = "\(path.status)|\(interfaces)"
            let isSatisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previous = self.lastNetworkPathSignature
                self.lastNetworkPathSignature = signature
                guard previous != nil, previous != signature, isSatisfied else { return }
                self.scheduleReconnectAfterSystemEvent(delaySeconds: 1.2)
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
    }

    private func stopNetworkMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
        lastNetworkPathSignature = nil
    }

    private func scheduleReconnectAfterSystemEvent(delaySeconds: Double) {
        guard Defaults[.enableOmnia], credentials != nil else { return }
        reconnectDebounceTask?.cancel()
        reconnectDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard let self, !Task.isCancelled else { return }
            guard Defaults[.enableOmnia], self.credentials != nil else { return }
            self.reconnect()
        }
    }

    // MARK: Computed Helpers

    var isOmniaAppInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: omniaBundleID) != nil
    }

    var selectedChat: OmniaChat? {
        guard let selectedChatID else { return nil }
        return chats.first { $0.id == selectedChatID }
    }

    var filteredChats: [OmniaChat] {
        let now = Date()
        switch activeFilter {
        case .unread:
            return chats.filter { chat in
                guard chat.isUnread else { return false }
                if let snoozedUntil = chat.snoozedUntil, snoozedUntil > now {
                    return false
                }
                return true
            }
        case .all:
            return chats
        case .codes:
            return chats.filter { $0.verificationCode != nil }
        }
    }

    var verificationCodeChatsCount: Int {
        chats.filter { $0.verificationCode != nil }.count
    }

    var favouriteReactions: [String] {
        accountData.favouriteReactions.isEmpty
            ? OmniaAccountDataParser.defaultFavouriteReactions
            : accountData.favouriteReactions
    }

    var accentColor: Color {
        OmniaBrand.color(fromHex: accountData.appearanceAccent) ?? OmniaBrand.purple
    }

    var myBubbleColor: Color {
        OmniaBrand.color(fromHex: accountData.appearanceMyBubble) ?? accentColor
    }

    var otherBubbleColor: Color {
        OmniaBrand.color(fromHex: accountData.appearanceOtherBubble) ?? Color.white.opacity(0.11)
    }

    var bridgeIssues: [OmniaBridgeIssue] {
        accountData.bridgeIssues
    }

    var hasBridgeError: Bool {
        accountData.bridgeIssues.contains { $0.severity == .error }
    }

    var noteToSelfChatID: String? {
        guard let roomID = accountData.noteToSelfRoomID else { return nil }
        if let chat = chats.first(where: { $0.id == roomID || $0.memberRoomIDs.contains(roomID) }) {
            return chat.id
        }
        return rooms[roomID] != nil ? roomID : nil
    }

    var shouldShowClosedNotchCall: Bool {
        Defaults[.enableOmnia] && Defaults[.omniaShowCallAlerts] && activeCallAlert != nil
    }

    var shouldShowClosedNotchSneakPeek: Bool {
        guard Defaults[.enableOmnia], let peek = activeSneakPeek else { return false }
        if peek.verificationCode != nil && Defaults[.omniaShow2FABanner] {
            return true
        }
        return Defaults[.omniaSneakPeekEnabled] && Defaults[.omniaClosedNotchMode] != .off
    }

    var shouldShowClosedNotchUnreadBadge: Bool {
        Defaults[.enableOmnia]
            && isSignedIn
            && Defaults[.omniaClosedNotchMode] == .unreadWhenIdle
            && totalUnreadCount > 0
    }

    // MARK: Lifecycle & Authentication

    func startIfEnabled() {
        guard Defaults[.enableOmnia] else { return }
        startNetworkMonitor()
        if credentials == nil {
            restoreSessionIfPossible()
        } else if syncTask == nil {
            startSyncLoop()
        }
    }

    func stop() {
        saveSyncCacheNow()
        stopSyncLoop()
        stopNetworkMonitor()
        endComposing()
        sneakPeekHideTask?.cancel()
        callAlertExpireTask?.cancel()
        snoozeWakeTask?.cancel()
        saveCacheTask?.cancel()
        reconnectDebounceTask?.cancel()
        for task in typingStopTasks.values { task.cancel() }
        typingStopTasks.removeAll()
        lastTypingSentAt.removeAll()
    }

    private func restoreSessionIfPossible() {
        guard let saved = OmniaKeychain.load() else {
            isSignedIn = false
            signedInUserID = nil
            return
        }
        credentials = saved
        isSignedIn = true
        signedInUserID = saved.userID
        homeserverURL = saved.homeserverURL
        Defaults[.omniaLastSignedInUser] = saved.userID
        if Defaults[.enableOmnia] {
            startNetworkMonitor()
            startSyncLoop()
        }
    }

    func signIn(homeserverURL rawURL: String, username: String, password: String) async throws {
        let creds = try await OmniaMatrixService.login(
            homeserverURL: rawURL,
            username: username,
            password: password
        )
        try applySignedInCredentials(creds)
    }

    func signInWithToken(homeserverURL rawURL: String, accessToken: String) async throws {
        let token = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw OmniaMatrixError.forbidden("Missing access token")
        }
        let creds = try await OmniaMatrixService.whoami(
            homeserverURL: rawURL,
            accessToken: token
        )
        try applySignedInCredentials(creds)
    }

    private func applySignedInCredentials(_ creds: OmniaCredentials) throws {
        try OmniaKeychain.save(creds)
        stopSyncLoop()
        OmniaKeychain.deleteSyncCache()
        if let savedFilter = Defaults[.omniaSavedSyncFilter],
           savedFilter.homeserverURL != creds.homeserverURL || savedFilter.userID != creds.userID {
            Defaults[.omniaSavedSyncFilter] = nil
        }
        resetRoomState()

        credentials = creds
        isSignedIn = true
        signedInUserID = creds.userID
        homeserverURL = creds.homeserverURL
        connectionError = nil
        Defaults[.omniaHomeserverURL] = creds.homeserverURL
        Defaults[.omniaLastSignedInUser] = creds.userID

        if Defaults[.enableOmnia] {
            startNetworkMonitor()
            startSyncLoop()
        }
    }

    func signOut() async {
        let existing = credentials
        stopSyncLoop()
        endComposing()
        dismissSneakPeek()
        dismissCallAlert()

        OmniaKeychain.delete()
        OmniaKeychain.deleteSyncCache()
        Defaults[.omniaSavedSyncFilter] = nil
        credentials = nil
        isSignedIn = false
        signedInUserID = nil
        connectionError = nil
        resetRoomState()

        if let existing {
            await OmniaMatrixService.logout(credentials: existing)
        }
    }

    private func resetRoomState() {
        nextBatch = nil
        syncFilterID = nil
        hasCompletedInitialSync = false
        hasSyncedWithServerSinceLaunch = false
        rooms.removeAll()
        directRoomIDs.removeAll()
        accountData = OmniaAccountDataState()
        chats = []
        selectedChatID = nil
        activeMessages = []
        totalUnreadCount = 0
        unreadChatCount = 0
        drafts.removeAll()
        sendingCountsByRoom.removeAll()
        sendingRoomIDs.removeAll()
        lastTypingSentAt.removeAll()
        for task in typingStopTasks.values { task.cancel() }
        typingStopTasks.removeAll()
        avatarImages.removeAll()
        mediaImages.removeAll()
        inFlightAvatars.removeAll()
        inFlightMedia.removeAll()
        sendError = nil
        snoozeWakeTask?.cancel()
        snoozeWakeTask = nil
        saveCacheTask?.cancel()
        saveCacheTask = nil
    }

    // MARK: Sync Loop

    func reconnect() {
        guard credentials != nil, Defaults[.enableOmnia] else { return }
        stopSyncLoop()
        connectionError = nil
        startSyncLoop()
    }

    private func startSyncLoop() {
        guard syncTask == nil, let initialCreds = credentials, Defaults[.enableOmnia] else { return }
        isSyncing = true
        connectionError = nil

        syncTask = Task { [weak self] in
            guard let self else { return }
            var backoffSeconds: Double = 2.0

            // Restore persisted filter ID and lightweight room cache on cold start.
            if self.nextBatch == nil && self.rooms.isEmpty {
                if let savedFilter = Defaults[.omniaSavedSyncFilter],
                   savedFilter.homeserverURL == initialCreds.homeserverURL,
                   savedFilter.userID == initialCreds.userID,
                   savedFilter.version == OmniaMatrixService.syncFilterVersion {
                    self.syncFilterID = savedFilter.filterID
                }

                let cachedSnapshot = await Task.detached(priority: .utility) { () -> OmniaSyncCacheSnapshot? in
                    guard let data = OmniaKeychain.loadSyncCacheData(),
                          let decoded = try? JSONDecoder().decode(OmniaSyncCacheSnapshot.self, from: data),
                          decoded.version == OmniaSyncCacheSnapshot.currentVersion,
                          decoded.homeserverURL == initialCreds.homeserverURL,
                          decoded.userID == initialCreds.userID,
                          !decoded.nextBatch.isEmpty else {
                        return nil
                    }
                    return decoded
                }.value

                guard !Task.isCancelled, self.isCurrentSession(initialCreds) else {
                    self.isSyncing = false
                    self.syncTask = nil
                    return
                }

                if let cachedSnapshot, self.nextBatch == nil && self.rooms.isEmpty {
                    self.applySyncCacheSnapshot(cachedSnapshot)
                }
            }

            while !Task.isCancelled {
                guard let currentCreds = self.credentials, Defaults[.enableOmnia] else { break }

                do {
                    if self.syncFilterID == nil {
                        let newFilterID = try await OmniaMatrixService.createSyncFilter(credentials: currentCreds)
                        guard !Task.isCancelled, self.isCurrentSession(currentCreds) else { break }
                        self.syncFilterID = newFilterID
                        Defaults[.omniaSavedSyncFilter] = OmniaSavedSyncFilter(
                            homeserverURL: currentCreds.homeserverURL,
                            userID: currentCreds.userID,
                            version: OmniaMatrixService.syncFilterVersion,
                            filterID: newFilterID
                        )
                    }

                    let response = try await OmniaMatrixService.sync(
                        credentials: currentCreds,
                        since: self.nextBatch,
                        filterID: self.syncFilterID,
                        timeoutMs: 30000
                    )
                    guard !Task.isCancelled, self.isCurrentSession(currentCreds) else { break }

                    backoffSeconds = 2.0
                    self.connectionError = nil
                    self.applySyncResponse(response, credentials: currentCreds)
                } catch is CancellationError {
                    break
                } catch OmniaMatrixError.unauthorized {
                    guard self.isCurrentSession(currentCreds) else { break }
                    self.connectionError = "Session expired — sign in again in Settings"
                    self.isSyncing = false
                    self.syncTask = nil
                    return
                } catch {
                    guard !Task.isCancelled, self.isCurrentSession(currentCreds) else { break }
                    // If filter or cached `since` token was rejected (e.g. 400/404), recreate next iteration
                    if case OmniaMatrixError.httpStatus(let code, _) = error, code == 400 || code == 404 {
                        self.syncFilterID = nil
                        Defaults[.omniaSavedSyncFilter] = nil
                        if !self.hasSyncedWithServerSinceLaunch && self.nextBatch != nil {
                            self.nextBatch = nil
                            self.hasCompletedInitialSync = false
                            OmniaKeychain.deleteSyncCache()
                        }
                    }
                    self.connectionError = error.localizedDescription
                    let delay = backoffSeconds
                    backoffSeconds = min(backoffSeconds * 2.0, 60.0)
                    try? await Task.sleep(for: .seconds(delay))
                }
            }

            self.isSyncing = false
            self.syncTask = nil
        }
    }

    private func stopSyncLoop() {
        syncTask?.cancel()
        syncTask = nil
        isSyncing = false
    }

    // MARK: Sync Cache Persistence

    private func applySyncCacheSnapshot(_ snapshot: OmniaSyncCacheSnapshot) {
        nextBatch = snapshot.nextBatch
        directRoomIDs = Set(snapshot.directRoomIDs)
        accountData = snapshot.accountData

        var restoredRooms: [String: RoomState] = [:]
        restoredRooms.reserveCapacity(snapshot.rooms.count)
        for cached in snapshot.rooms {
            var room = RoomState(roomID: cached.roomID)
            room.name = cached.name
            room.avatarMXC = cached.avatarMXC
            room.isSpace = cached.isSpace
            room.isEncrypted = cached.isEncrypted
            room.bridgeProtocol = cached.bridgeProtocol
            room.bridgeBotID = cached.bridgeBotID
            room.members = cached.members
            room.heroes = cached.heroes
            room.joinedMemberCount = cached.joinedMemberCount
            room.invitedMemberCount = cached.invitedMemberCount
            room.eventsByID = cached.eventsByID
            room.timelineOrder = cached.timelineOrder
            room.redactedEventIDs = cached.redactedEventIDs
            room.reactionsByTarget = cached.reactionsByTarget
            room.reactionTargetByEventID = cached.reactionTargetByEventID
            room.editsByTarget = cached.editsByTarget
            room.notificationCount = cached.notificationCount
            room.highlightCount = cached.highlightCount
            room.isMarkedUnread = cached.isMarkedUnread
            room.isPinned = cached.isPinned
            room.fullyReadEventID = cached.fullyReadEventID
            room.lastActivityTs = cached.lastActivityTs
            restoredRooms[cached.roomID] = room
        }
        rooms = restoredRooms
        hasCompletedInitialSync = true
        rebuildChatsAndSelection()
        scheduleNextSnoozeWake()
    }

    private func makeSyncCacheSnapshot() -> OmniaSyncCacheSnapshot? {
        guard let creds = credentials,
              let nextBatch, !nextBatch.isEmpty,
              hasCompletedInitialSync else { return nil }

        let cachedRooms: [OmniaCachedRoomState] = rooms.values.map { room in
            let keptOrder = Array(room.timelineOrder.suffix(Self.maxPersistedEventsPerRoom))
            var keptIDs = Set(keptOrder)
            for id in keptOrder {
                if let replyID = room.eventsByID[id]?.content["m.relates_to"]?["m.in_reply_to"]?["event_id"]?.stringValue {
                    keptIDs.insert(replyID)
                }
            }
            var keptEvents: [String: MatrixRawEvent] = [:]
            keptEvents.reserveCapacity(keptIDs.count)
            for id in keptIDs {
                if let ev = room.eventsByID[id] {
                    keptEvents[id] = ev
                }
            }

            let keptReactions = room.reactionsByTarget.filter { keptIDs.contains($0.key) }
            let keptReactionTargets = room.reactionTargetByEventID.filter { keptIDs.contains($0.value) }
            let keptEdits = room.editsByTarget.filter { keptIDs.contains($0.key) }
            let keptRedactions = room.redactedEventIDs.intersection(keptIDs)

            return OmniaCachedRoomState(
                roomID: room.roomID,
                name: room.name,
                avatarMXC: room.avatarMXC,
                isSpace: room.isSpace,
                isEncrypted: room.isEncrypted,
                bridgeProtocol: room.bridgeProtocol,
                bridgeBotID: room.bridgeBotID,
                members: room.members,
                heroes: room.heroes,
                joinedMemberCount: room.joinedMemberCount,
                invitedMemberCount: room.invitedMemberCount,
                eventsByID: keptEvents,
                timelineOrder: keptOrder,
                redactedEventIDs: keptRedactions,
                reactionsByTarget: keptReactions,
                reactionTargetByEventID: keptReactionTargets,
                editsByTarget: keptEdits,
                notificationCount: room.notificationCount,
                highlightCount: room.highlightCount,
                isMarkedUnread: room.isMarkedUnread,
                isPinned: room.isPinned,
                fullyReadEventID: room.fullyReadEventID,
                lastActivityTs: room.lastActivityTs
            )
        }

        return OmniaSyncCacheSnapshot(
            version: OmniaSyncCacheSnapshot.currentVersion,
            homeserverURL: creds.homeserverURL,
            userID: creds.userID,
            nextBatch: nextBatch,
            directRoomIDs: Array(directRoomIDs),
            accountData: accountData,
            rooms: cachedRooms
        )
    }

    private func scheduleSaveSyncCache() {
        saveCacheTask?.cancel()
        saveCacheTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.0))
            guard let self, !Task.isCancelled else { return }
            guard let snapshot = self.makeSyncCacheSnapshot() else { return }
            await Task.detached(priority: .utility) {
                if let data = try? JSONEncoder().encode(snapshot) {
                    OmniaKeychain.saveSyncCacheData(data)
                }
            }.value
        }
    }

    private func saveSyncCacheNow() {
        saveCacheTask?.cancel()
        saveCacheTask = nil
        guard let snapshot = makeSyncCacheSnapshot(),
              let data = try? JSONEncoder().encode(snapshot) else { return }
        OmniaKeychain.saveSyncCacheData(data)
    }

    // MARK: Applying Sync Responses

    private func applySyncResponse(_ response: MatrixSyncResponse, credentials creds: OmniaCredentials) {
        let wasInitialSync = !hasCompletedInitialSync
        let allowLiveSneakPeeks = !wasInitialSync && hasSyncedWithServerSinceLaunch
        let batchChanged = nextBatch != response.nextBatch
        nextBatch = response.nextBatch

        var didMutateChats = wasInitialSync
        var didMutatePersistentState = wasInitialSync || batchChanged

        // 1. Global account data
        if !response.globalAccountData.isEmpty {
            for event in response.globalAccountData {
                if event.type == "m.direct" {
                    parseDirectRooms(event.content)
                    didMutateChats = true
                    didMutatePersistentState = true
                } else if event.type.hasPrefix(OmniaAccountDataParser.typePrefix) {
                    OmniaAccountDataParser.apply(event: event, to: &accountData)
                    didMutateChats = true
                    didMutatePersistentState = true
                }
            }
        }

        // 2. Left rooms
        if !response.leftRoomIDs.isEmpty {
            for leftID in response.leftRoomIDs {
                if rooms.removeValue(forKey: leftID) != nil {
                    didMutateChats = true
                    didMutatePersistentState = true
                }
            }
        }

        // 3. Joined rooms
        var newlyReceivedMessages: [(roomID: String, event: MatrixRawEvent)] = []

        for joined in response.joinedRooms {
            let isNewRoom = rooms[joined.roomID] == nil
            var room = rooms[joined.roomID] ?? RoomState(roomID: joined.roomID)
            let myID = creds.userID
            var roomChanged = isNewRoom
            var roomPersistentChanged = isNewRoom

            // Summary
            if !joined.heroes.isEmpty && room.heroes != joined.heroes {
                room.heroes = joined.heroes
                roomChanged = true
                roomPersistentChanged = true
            }
            if let count = joined.joinedMemberCount, room.joinedMemberCount != count {
                room.joinedMemberCount = count
                roomChanged = true
                roomPersistentChanged = true
            }
            if let count = joined.invitedMemberCount, room.invitedMemberCount != count {
                room.invitedMemberCount = count
                roomChanged = true
                roomPersistentChanged = true
            }

            // Unread counts: only update when present in the sync payload (incremental sync omits unchanged counts)
            if let count = joined.notificationCount, room.notificationCount != count {
                room.notificationCount = count
                roomChanged = true
                roomPersistentChanged = true
            }
            if let count = joined.highlightCount, room.highlightCount != count {
                room.highlightCount = count
                roomChanged = true
                roomPersistentChanged = true
            }

            // State events
            if !joined.stateEvents.isEmpty {
                for event in joined.stateEvents {
                    applyStateEvent(event, to: &room)
                }
                roomChanged = true
                roomPersistentChanged = true
            }

            // Timeline events (may include state events as well as messages/reactions/redactions)
            if !joined.timelineEvents.isEmpty {
                var timelineDirty = false
                for event in joined.timelineEvents {
                    if event.stateKey != nil {
                        applyStateEvent(event, to: &room)
                    }
                    let isNewIncoming = applyTimelineEvent(
                        event,
                        to: &room,
                        myUserID: myID,
                        timelineDirty: &timelineDirty
                    )
                    if allowLiveSneakPeeks && isNewIncoming {
                        newlyReceivedMessages.append((joined.roomID, event))
                    }
                }
                if timelineDirty {
                    sortAndTrimTimeline(&room)
                }
                roomChanged = true
                roomPersistentChanged = true
            }

            // Ephemeral events
            for event in joined.ephemeralEvents {
                if event.type == "m.typing" {
                    let users = event.content["user_ids"]?.arrayValue?.compactMap { $0.stringValue } ?? []
                    let filtered = users.filter { $0 != myID }
                    if room.typingUserIDs != filtered {
                        room.typingUserIDs = filtered
                        roomChanged = true
                    }
                }
            }

            // Room account data
            if !joined.accountDataEvents.isEmpty {
                for event in joined.accountDataEvents {
                    switch event.type {
                    case "m.marked_unread":
                        room.isMarkedUnread = event.content["unread"]?.boolValue ?? false
                    case "m.tag":
                        room.isPinned = event.content["tags"]?["m.favourite"] != nil
                    case "m.fully_read":
                        room.fullyReadEventID = event.content["event_id"]?.stringValue
                    default:
                        break
                    }
                }
                roomChanged = true
                roomPersistentChanged = true
            }

            if roomChanged || roomPersistentChanged {
                rooms[joined.roomID] = room
            }
            if roomChanged {
                didMutateChats = true
            }
            if roomPersistentChanged {
                didMutatePersistentState = true
            }
        }

        // 4. Recompute chats and active messages only when chat-visible state changed
        hasCompletedInitialSync = true
        hasSyncedWithServerSinceLaunch = true
        if didMutateChats {
            rebuildChatsAndSelection()
            scheduleNextSnoozeWake()
        }

        // 5. Sneak peeks for newly arrived live incoming messages
        if allowLiveSneakPeeks, !newlyReceivedMessages.isEmpty {
            handleNewIncomingMessages(newlyReceivedMessages)
        }

        // 6. To-device events (account_data pokes & relay call alerts)
        for event in response.toDeviceEvents {
            handleToDeviceEvent(event, credentials: creds)
        }

        // 7. Persist lightweight sync cache if state or batch changed
        if didMutatePersistentState {
            scheduleSaveSyncCache()
        }
    }

    private func parseDirectRooms(_ content: [String: SendableJSONValue]) {
        var ids = Set<String>()
        for (_, value) in content {
            if let arr = value.arrayValue {
                for item in arr {
                    if let roomID = item.stringValue {
                        ids.insert(roomID)
                    }
                }
            }
        }
        directRoomIDs = ids
    }

    private func applyStateEvent(_ event: MatrixRawEvent, to room: inout RoomState) {
        switch event.type {
        case "m.room.name":
            if let name = event.content["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                room.name = name
            } else {
                room.name = nil
            }
        case "m.room.avatar":
            if let url = event.content["url"]?.stringValue, url.hasPrefix("mxc://") {
                room.avatarMXC = url
            } else {
                room.avatarMXC = nil
            }
        case "m.room.create":
            room.isSpace = event.content["type"]?.stringValue == "m.space"
        case "m.room.encryption":
            room.isEncrypted = true
        case "m.bridge":
            if let proto = event.content["protocol"]?["id"]?.stringValue {
                room.bridgeProtocol = proto
            }
            if let bot = event.content["bridgebot"]?.stringValue {
                room.bridgeBotID = bot
            }
        case "m.room.member":
            guard let userID = event.stateKey else { return }
            let membership = event.content["membership"]?.stringValue ?? "leave"
            let displayName = event.content["displayname"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let avatar = event.content["avatar_url"]?.stringValue
            room.members[userID] = OmniaMemberInfo(
                displayName: (displayName?.isEmpty == false) ? displayName : nil,
                avatarMXC: (avatar?.hasPrefix("mxc://") == true) ? avatar : nil,
                membership: membership
            )
        default:
            break
        }
    }

    private func sortAndTrimTimeline(_ room: inout RoomState) {
        room.timelineOrder.sort { lhs, rhs in
            (room.eventsByID[lhs]?.originServerTs ?? 0) < (room.eventsByID[rhs]?.originServerTs ?? 0)
        }
        if room.timelineOrder.count > Self.maxCachedEventsPerRoom {
            let overflow = room.timelineOrder.count - Self.maxCachedEventsPerRoom
            let dropped = room.timelineOrder.prefix(overflow)
            for droppedID in dropped {
                room.eventsByID.removeValue(forKey: droppedID)
            }
            room.timelineOrder.removeFirst(overflow)
        }
    }

    /// Returns `true` if `event` is a new non-edit incoming message suitable for sneak-peek consideration.
    @discardableResult
    private func applyTimelineEvent(
        _ event: MatrixRawEvent,
        to room: inout RoomState,
        myUserID: String,
        timelineDirty: inout Bool
    ) -> Bool {
        if let ts = event.originServerTs, ts > room.lastActivityTs {
            if event.type == "m.room.message" || event.type == "m.sticker" || event.type == "m.room.encrypted" {
                room.lastActivityTs = ts
            }
        }

        switch event.type {
        case "m.room.redaction":
            if let target = event.redacts {
                room.redactedEventIDs.insert(target)
                // If it redacted a reaction, remove that reaction
                if let reactionTarget = room.reactionTargetByEventID.removeValue(forKey: target) {
                    room.reactionsByTarget[reactionTarget]?.removeValue(forKey: target)
                }
            }
            return false

        case "m.reaction":
            guard let eventID = event.eventID,
                  let sender = event.sender,
                  let relatesTo = event.content["m.relates_to"],
                  relatesTo["rel_type"]?.stringValue == "m.annotation",
                  let targetEventID = relatesTo["event_id"]?.stringValue,
                  let key = relatesTo["key"]?.stringValue, !key.isEmpty else {
                return false
            }
            if !room.redactedEventIDs.contains(eventID) {
                var targetMap = room.reactionsByTarget[targetEventID] ?? [:]
                targetMap[eventID] = OmniaReactionRecord(sender: sender, emoji: key)
                room.reactionsByTarget[targetEventID] = targetMap
                room.reactionTargetByEventID[eventID] = targetEventID
            }
            return false

        case "m.room.message", "m.sticker", "m.room.encrypted":
            guard let eventID = event.eventID else { return false }

            // Handle m.replace edits
            if event.type == "m.room.message",
               let relatesTo = event.content["m.relates_to"],
               relatesTo["rel_type"]?.stringValue == "m.replace",
               let targetID = relatesTo["event_id"]?.stringValue,
               let newBody = event.content["m.new_content"]?["body"]?.stringValue {
                let ts = event.originServerTs ?? 0
                if let existing = room.editsByTarget[targetID], existing.ts > ts {
                    return false
                }
                room.editsByTarget[targetID] = OmniaEditRecord(body: newBody, ts: ts)
                return false
            }

            let alreadyKnown = room.eventsByID[eventID] != nil
            room.eventsByID[eventID] = event
            if !alreadyKnown {
                room.timelineOrder.append(eventID)
                timelineDirty = true
            }

            // Reconcile matching local echo (prefer eventID or transactionID; fallback to single firstIndex)
            if event.sender == myUserID {
                if let idx = room.localEchoes.firstIndex(where: { $0.assignedEventID == eventID }) {
                    room.localEchoes.remove(at: idx)
                } else if let txnID = event.transactionID,
                          let idx = room.localEchoes.firstIndex(where: { $0.txnID == txnID }) {
                    room.localEchoes.remove(at: idx)
                } else {
                    let body = event.content["body"]?.stringValue ?? ""
                    if let idx = room.localEchoes.firstIndex(where: { $0.assignedEventID == nil && $0.body == body }) {
                        room.localEchoes.remove(at: idx)
                    }
                }
                return false
            }

            return !alreadyKnown

        default:
            return false
        }
    }

    // MARK: To-Device Handling

    private func handleToDeviceEvent(_ event: MatrixRawEvent, credentials creds: OmniaCredentials) {
        switch event.type {
        case "au.dominicrichards.omnia.account_data":
            guard let changedType = event.content["type"]?.stringValue,
                  changedType.hasPrefix(OmniaAccountDataParser.typePrefix) else { return }
            Task { [weak self] in
                guard let self else { return }
                guard let data = try? await OmniaMatrixService.fetchAccountData(
                    credentials: creds,
                    type: changedType
                ) else { return }
                guard self.isCurrentSession(creds) else { return }
                let synthetic = MatrixRawEvent(
                    eventID: nil,
                    type: changedType,
                    sender: creds.userID,
                    stateKey: nil,
                    originServerTs: nil,
                    redacts: nil,
                    content: data
                )
                OmniaAccountDataParser.apply(event: synthetic, to: &self.accountData)
                self.rebuildChatsAndSelection()
                self.scheduleNextSnoozeWake()
                self.scheduleSaveSyncCache()
            }

        case "au.dominicrichards.omnia.relay":
            guard let relayID = event.content["id"]?.stringValue, !relayID.isEmpty else { return }
            Task { [weak self] in
                guard let self else { return }
                guard let item = try? await OmniaMatrixService.fetchRelayItem(
                    credentials: creds,
                    id: relayID
                ) else { return }
                guard self.isCurrentSession(creds) else { return }
                self.handleRelayItem(id: relayID, item: item)
            }

        default:
            break
        }
    }

    private func handleRelayItem(id: String, item: [String: SendableJSONValue]) {
        guard item["kind"]?.stringValue == "call" else { return }
        let state = (item["state"]?.stringValue ?? "").lowercased()

        switch state {
        case "ended", "idle", "missed", "rejected", "disconnected":
            dismissCallAlert()

        case "ringing", "active", "offhook", "incoming":
            guard Defaults[.enableOmnia], Defaults[.omniaShowCallAlerts] else { return }
            let normalizedState = state == "incoming" ? "ringing" : state
            let caller = nonBlank(item["caller"]?.stringValue)
                ?? nonBlank(item["name"]?.stringValue)
                ?? nonBlank(item["number"]?.stringValue)
                ?? "Incoming call"
            let alert = OmniaCallAlert(
                id: id,
                state: normalizedState,
                callerName: caller,
                number: nonBlank(item["number"]?.stringValue),
                app: nonBlank(item["app"]?.stringValue),
                deviceName: nonBlank(item["device"]?.stringValue) ?? nonBlank(item["device_name"]?.stringValue),
                receivedAt: Date()
            )
            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                activeCallAlert = alert
            }
            callAlertExpireTask?.cancel()
            let timeoutSeconds: Double = normalizedState == "ringing" ? 45 : 120
            callAlertExpireTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard let self, !Task.isCancelled else { return }
                if self.activeCallAlert?.id == id {
                    self.dismissCallAlert()
                }
            }

        default:
            break
        }
    }

    func dismissCallAlert() {
        callAlertExpireTask?.cancel()
        callAlertExpireTask = nil
        if activeCallAlert != nil {
            withAnimation(.smooth) {
                activeCallAlert = nil
            }
        }
    }

    // MARK: Building Chats & Messages

    private func rebuildChatsAndSelection() {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let myID = credentials?.userID ?? ""

        // Map rooms belonging to merged chats
        var roomToMergedIndex: [String: Int] = [:]
        for (idx, group) in accountData.mergedChats.enumerated() {
            for roomID in group {
                roomToMergedIndex[roomID] = idx
            }
        }

        var visibleSingleRoomIDs: [String] = []
        var mergedGroupsSeen: Set<Int> = []
        var builtChats: [OmniaChat] = []

        // First collect eligible room IDs
        let eligibleRoomIDs = Set(rooms.values.compactMap { room -> String? in
            guard isRoomEligible(room, myUserID: myID, nowMs: nowMs) else { return nil }
            return room.roomID
        })

        for roomID in eligibleRoomIDs {
            if let groupIndex = roomToMergedIndex[roomID] {
                if mergedGroupsSeen.insert(groupIndex).inserted {
                    let groupMembers = accountData.mergedChats[groupIndex].filter { eligibleRoomIDs.contains($0) }
                    if !groupMembers.isEmpty,
                       let chat = buildChat(memberRoomIDs: groupMembers, myUserID: myID, nowMs: nowMs) {
                        builtChats.append(chat)
                    }
                }
            } else {
                visibleSingleRoomIDs.append(roomID)
            }
        }

        for roomID in visibleSingleRoomIDs {
            if let chat = buildChat(memberRoomIDs: [roomID], myUserID: myID, nowMs: nowMs) {
                builtChats.append(chat)
            }
        }

        // Sort: pinned first, then most recent activity descending, then displayName
        builtChats.sort { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            if lhs.lastMessageTimestamp != rhs.lastMessageTimestamp {
                return lhs.lastMessageTimestamp > rhs.lastMessageTimestamp
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        chats = builtChats

        // Unread totals (non-muted, non-snoozed visible chats)
        let now = Date()
        var msgTotal = 0
        var chatTotal = 0
        for chat in builtChats where !chat.isMuted && chat.isUnread {
            if let snoozedUntil = chat.snoozedUntil, snoozedUntil > now {
                continue
            }
            chatTotal += 1
            msgTotal += max(1, chat.unreadCount)
        }
        unreadChatCount = chatTotal
        totalUnreadCount = msgTotal

        // Maintain selection or auto-select first visible chat
        if let current = selectedChatID, builtChats.contains(where: { $0.id == current }) {
            rebuildActiveMessages()
        } else {
            let nextSelection = filteredChats.first?.id ?? builtChats.first?.id
            selectedChatID = nextSelection
            rebuildActiveMessages()
        }

        // Prefetch avatars for top visible chats
        for chat in builtChats.prefix(20) {
            if let mxc = chat.avatarMXC {
                requestAvatar(for: mxc)
            }
        }
    }

    private func isRoomEligible(_ room: RoomState, myUserID: String, nowMs: Int64) -> Bool {
        if room.isSpace { return false }
        if accountData.isRoomHidden(room.roomID) { return false }

        // Skip bridge bot management DMs
        if isBridgeBotManagementRoom(room, myUserID: myUserID) {
            return false
        }

        // Check archived: hide if archived and no newer activity (and not explicitly unread)
        let effectiveActivity = max(room.lastActivityTs, accountData.roomMap[room.roomID]?.lastMessageAt ?? 0)
        if let archivedAt = accountData.archivedRooms[room.roomID] {
            let hasUnread = room.notificationCount > 0 || room.isMarkedUnread
            if effectiveActivity <= archivedAt && !hasUnread {
                return false
            }
        }

        return true
    }

    private func isBridgeBotManagementRoom(_ room: RoomState, myUserID: String) -> Bool {
        // Never filter out Note to self
        if room.roomID == accountData.noteToSelfRoomID { return false }
        // If omnia's room map explicitly lists a network for it, it's a real bridged portal
        if accountData.roomMap[room.roomID]?.omniaNetwork != nil { return false }

        let otherMembers = room.members.keys.filter { $0 != myUserID }
        let otherHeroes = room.heroes.filter { $0 != myUserID }
        let candidates = !otherHeroes.isEmpty ? otherHeroes : otherMembers
        guard !candidates.isEmpty else { return false }

        // If every other member in a 1-on-1 room is a bridge bot, it's the bot's control room
        let joinedCount = room.joinedMemberCount ?? (otherMembers.count + 1)
        if joinedCount <= 2 && candidates.allSatisfy({ OmniaNetwork.isBridgeBot($0) }) {
            return true
        }
        return false
    }

    private func buildChat(memberRoomIDs: [String], myUserID: String, nowMs: Int64) -> OmniaChat? {
        let memberStates = memberRoomIDs.compactMap { rooms[$0] }
        guard let mainRoom = memberStates.first else { return nil }

        // Networks in order (deduplicated)
        var networks: [OmniaNetwork] = []
        for state in memberStates {
            if let net = resolveNetwork(for: state, myUserID: myUserID), !networks.contains(net) {
                networks.append(net)
            }
        }

        // Display name (override -> Note to self -> room name -> hero names)
        let displayName = resolveDisplayName(for: memberStates, myUserID: myUserID)

        // Avatar (override -> main room avatar -> first available member/hero avatar)
        let avatarMXC = resolveAvatarMXC(for: memberStates, myUserID: myUserID)

        // Most recent message & effective send room
        var latestMessage: OmniaMessage? = nil
        var latestTs: Int64 = 0
        var bestSendRoomID = mainRoom.roomID

        for state in memberStates {
            let roomLastTs = max(state.lastActivityTs, accountData.roomMap[state.roomID]?.lastMessageAt ?? 0)
            if roomLastTs > latestTs {
                latestTs = roomLastTs
                bestSendRoomID = state.roomID
            }
            if let lastMsg = latestDisplayableMessage(in: state, myUserID: myUserID) {
                if latestMessage == nil || lastMsg.timestamp > latestMessage!.timestamp {
                    latestMessage = lastMsg
                    bestSendRoomID = state.roomID
                }
                let msgMs = Int64(lastMsg.timestamp.timeIntervalSince1970 * 1000)
                if msgMs > latestTs {
                    latestTs = msgMs
                }
            }
        }

        let unreadCount = memberStates.reduce(0) { $0 + $1.notificationCount }
        let highlightCount = memberStates.reduce(0) { $0 + $1.highlightCount }
        let isMarkedUnread = memberStates.contains { $0.isMarkedUnread }
        let isPinned = memberStates.contains { $0.isPinned }
        let isMuted = memberStates.allSatisfy { isRoomMuted($0, myUserID: myUserID, nowMs: nowMs) }
        let isDirect = memberStates.allSatisfy { state in
            directRoomIDs.contains(state.roomID) || (state.joinedMemberCount ?? 0) == 2
        }

        let sendRoom = rooms[bestSendRoomID] ?? mainRoom
        let isEncryptedRoom = sendRoom.isEncrypted

        // Typing users
        var typingNames: [String] = []
        for state in memberStates {
            for uid in state.typingUserIDs {
                let name = displayNameForUser(uid, in: state)
                if !typingNames.contains(name) {
                    typingNames.append(name)
                }
            }
        }

        // Snooze / reminder
        var snoozedUntil: Date? = nil
        var reminderReturned = false
        for state in memberStates {
            if let reminder = accountData.reminders[state.roomID] {
                if reminder.returned {
                    reminderReturned = true
                } else if let snoozedAt = reminder.snoozedAt, latestTs > snoozedAt {
                    // A new message arrived after the chat was snoozed — resurface it
                    reminderReturned = true
                } else {
                    let wakeDate = Date(timeIntervalSince1970: Double(reminder.at) / 1000.0)
                    if wakeDate > Date() {
                        snoozedUntil = wakeDate
                    } else {
                        // Reminder time passed — resurface
                        reminderReturned = true
                    }
                }
            }
        }
        if reminderReturned {
            snoozedUntil = nil
        }

        // Verification code on latest incoming message (if unread or recent within 30 minutes)
        var verificationCode: String? = nil
        if let last = latestMessage,
           !last.isFromMe,
           !last.isRedacted,
           !last.isEncrypted {
            let isRecent = Date().timeIntervalSince(last.timestamp) <= 30 * 60
            if isRecent || unreadCount > 0 || isMarkedUnread {
                verificationCode = OmniaVerificationCodes.code(in: last.body)
            }
        }

        let lastDate = latestTs > 0
            ? Date(timeIntervalSince1970: Double(latestTs) / 1000.0)
            : Date.distantPast

        return OmniaChat(
            id: mainRoom.roomID,
            memberRoomIDs: memberRoomIDs,
            displayName: displayName,
            avatarMXC: avatarMXC,
            networks: networks,
            lastMessage: latestMessage,
            lastMessageTimestamp: lastDate,
            unreadCount: unreadCount,
            highlightCount: highlightCount,
            isMarkedUnread: isMarkedUnread || reminderReturned,
            isMuted: isMuted,
            isPinned: isPinned,
            isDirect: isDirect,
            isEncryptedRoom: isEncryptedRoom,
            typingUsers: typingNames,
            verificationCode: verificationCode,
            snoozedUntil: snoozedUntil,
            effectiveSendRoomID: bestSendRoomID
        )
    }

    private func resolveNetwork(for room: RoomState, myUserID: String) -> OmniaNetwork? {
        if let mapped = accountData.roomMap[room.roomID]?.omniaNetwork {
            return mapped
        }
        if let proto = room.bridgeProtocol?.lowercased() {
            if let net = OmniaNetwork.fromBridge(proto) { return net }
            if proto.contains("facebook") || proto.contains("messenger") || proto == "meta" { return .meta }
            if proto.contains("google") || proto == "gmessages" { return .gmessages }
            if proto.contains("whatsapp") { return .whatsapp }
            if proto.contains("signal") { return .signal }
            if proto.contains("telegram") { return .telegram }
            if proto.contains("instagram") { return .instagram }
            if proto.contains("discord") { return .discord }
            if proto.contains("linkedin") { return .linkedin }
        }
        if let bot = room.bridgeBotID, let net = OmniaNetwork.fromUserID(bot) {
            return net
        }
        for uid in room.heroes where uid != myUserID {
            if let net = OmniaNetwork.fromUserID(uid) { return net }
        }
        for uid in room.members.keys where uid != myUserID && !OmniaNetwork.isBridgeBot(uid) {
            if let net = OmniaNetwork.fromUserID(uid) { return net }
        }
        return nil
    }

    private func resolveDisplayName(for states: [RoomState], myUserID: String) -> String {
        for state in states {
            if let overrideName = accountData.chatOverrides[state.roomID]?.name {
                return overrideName
            }
        }
        if let noteID = accountData.noteToSelfRoomID,
           states.contains(where: { $0.roomID == noteID }) {
            if let custom = states.first(where: { $0.roomID == noteID })?.name, !custom.isEmpty {
                return custom
            }
            return "Note to self"
        }
        for state in states {
            if let name = state.name, !name.isEmpty {
                return name
            }
        }
        if let main = states.first {
            let heroIDs = main.heroes.filter { $0 != myUserID && !OmniaNetwork.isBridgeBot($0) }
            if !heroIDs.isEmpty {
                let names = heroIDs.prefix(2).map { displayNameForUser($0, in: main) }
                return names.joined(separator: ", ")
            }
            let otherMembers = main.members.keys.filter { $0 != myUserID && !OmniaNetwork.isBridgeBot($0) }
            if !otherMembers.isEmpty {
                let names = otherMembers.prefix(2).map { displayNameForUser($0, in: main) }
                return names.joined(separator: ", ")
            }
        }
        return "Chat"
    }

    private func resolveAvatarMXC(for states: [RoomState], myUserID: String) -> String? {
        for state in states {
            if let overrideAvatar = accountData.chatOverrides[state.roomID]?.avatar,
               overrideAvatar.hasPrefix("mxc://") {
                return overrideAvatar
            }
        }
        for state in states {
            if let mxc = state.avatarMXC {
                return mxc
            }
        }
        for state in states {
            let heroIDs = state.heroes.filter { $0 != myUserID && !OmniaNetwork.isBridgeBot($0) }
            for uid in heroIDs {
                if let mxc = state.members[uid]?.avatarMXC {
                    return mxc
                }
            }
            if state.members.count <= 3 {
                for (uid, info) in state.members where uid != myUserID && !OmniaNetwork.isBridgeBot(uid) {
                    if let mxc = info.avatarMXC {
                        return mxc
                    }
                }
            }
        }
        return nil
    }

    private func isRoomMuted(_ room: RoomState, myUserID: String, nowMs: Int64) -> Bool {
        if let until = accountData.mutedUntil[room.roomID] {
            if until > nowMs || until == 0 {
                return true
            }
        }
        if accountData.folders.contains(where: { $0.muted && $0.roomIDs.contains(room.roomID) }) {
            return true
        }
        if let network = resolveNetwork(for: room, myUserID: myUserID),
           accountData.networkNotifications[network.rawValue] == "off" {
            return true
        }
        return false
    }

    private func displayNameForUser(_ userID: String, in room: RoomState) -> String {
        if let name = room.members[userID]?.displayName, !name.isEmpty {
            return name
        }
        var local = Substring(userID)
        if local.hasPrefix("@") { local = local.dropFirst() }
        if let colon = local.firstIndex(of: ":") { local = local[..<colon] }
        return String(local)
    }

    private func latestDisplayableMessage(in room: RoomState, myUserID: String) -> OmniaMessage? {
        if let echo = room.localEchoes.last {
            return makeMessage(from: echo, myUserID: myUserID)
        }
        for eventID in room.timelineOrder.reversed() {
            guard let event = room.eventsByID[eventID] else { continue }
            return makeMessage(from: event, in: room, myUserID: myUserID)
        }
        return nil
    }

    private func makeMessage(from event: MatrixRawEvent, in room: RoomState, myUserID: String) -> OmniaMessage {
        let eventID = event.eventID ?? UUID().uuidString
        let sender = event.sender ?? ""
        let senderName = displayNameForUser(sender, in: room)
        let isRedacted = room.redactedEventIDs.contains(eventID)
            || (event.content.isEmpty && event.type == "m.room.message")
        let isEncrypted = event.type == "m.room.encrypted"
        let msgtype = event.type == "m.sticker"
            ? "m.sticker"
            : (event.content["msgtype"]?.stringValue ?? (isEncrypted ? "m.encrypted" : "m.text"))

        let rawBody = room.editsByTarget[eventID]?.body ?? (event.content["body"]?.stringValue ?? "")
        let (cleanBody, fallbackReplyBody) = stripMatrixReplyFallback(rawBody)

        // Reply-to resolution
        var replyBody: String? = fallbackReplyBody
        var replySender: String? = nil
        if let replyID = event.content["m.relates_to"]?["m.in_reply_to"]?["event_id"]?.stringValue,
           let target = room.eventsByID[replyID] {
            let targetBody = room.editsByTarget[replyID]?.body ?? (target.content["body"]?.stringValue ?? "")
            let (strippedTarget, _) = stripMatrixReplyFallback(targetBody)
            replyBody = strippedTarget
            if let targetSender = target.sender {
                replySender = displayNameForUser(targetSender, in: room)
            }
        }

        // Media thumbnail MXC
        var thumbMXC: String? = nil
        if msgtype == "m.image" || msgtype == "m.sticker" {
            thumbMXC = event.content["info"]?["thumbnail_url"]?.stringValue
                ?? event.content["url"]?.stringValue
        } else if msgtype == "m.video" {
            thumbMXC = event.content["info"]?["thumbnail_url"]?.stringValue
        }
        if let mxc = thumbMXC, !mxc.hasPrefix("mxc://") {
            thumbMXC = nil
        }

        // Reactions aggregation
        let reactions = aggregateReactions(for: eventID, in: room, myUserID: myUserID)

        let tsMs = event.originServerTs ?? 0
        let timestamp = tsMs > 0
            ? Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
            : Date()

        return OmniaMessage(
            id: eventID,
            roomID: room.roomID,
            senderID: sender,
            senderName: senderName,
            body: cleanBody,
            msgtype: msgtype,
            timestamp: timestamp,
            isFromMe: sender == myUserID,
            isEncrypted: isEncrypted,
            isRedacted: isRedacted,
            isLocalEcho: false,
            replyToBody: replyBody,
            replyToSender: replySender,
            mediaThumbnailMXC: thumbMXC,
            reactions: reactions
        )
    }

    private func makeMessage(from echo: LocalEcho, myUserID: String) -> OmniaMessage {
        OmniaMessage(
            id: echo.assignedEventID ?? "local_\(echo.txnID)",
            roomID: echo.roomID,
            senderID: myUserID,
            senderName: "You",
            body: echo.body,
            msgtype: echo.msgtype,
            timestamp: echo.timestamp,
            isFromMe: true,
            isEncrypted: false,
            isRedacted: false,
            isLocalEcho: true,
            replyToBody: nil,
            replyToSender: nil,
            mediaThumbnailMXC: nil,
            reactions: []
        )
    }

    private func aggregateReactions(for eventID: String, in room: RoomState, myUserID: String) -> [OmniaReactionSummary] {
        guard let map = room.reactionsByTarget[eventID], !map.isEmpty else { return [] }
        var counts: [String: Int] = [:]
        var order: [String] = []
        var myEvents: [String: String] = [:]

        for (reactionEventID, record) in map {
            if counts[record.emoji] == nil {
                order.append(record.emoji)
            }
            counts[record.emoji, default: 0] += 1
            if record.sender == myUserID {
                myEvents[record.emoji] = reactionEventID
            }
        }

        return order.map { emoji in
            OmniaReactionSummary(
                emoji: emoji,
                count: counts[emoji] ?? 1,
                includesMe: myEvents[emoji] != nil,
                myEventID: myEvents[emoji]
            )
        }
    }

    /// Strips legacy Matrix rich-reply `> <@user> quote\n\nactual body` fallback lines.
    private func stripMatrixReplyFallback(_ body: String) -> (body: String, quotedFallback: String?) {
        guard body.hasPrefix("> ") else { return (body, nil) }
        let lines = body.components(separatedBy: "\n")
        var idx = 0
        var quotedLines: [String] = []
        while idx < lines.count, lines[idx].hasPrefix("> ") || lines[idx] == ">" {
            let stripped = lines[idx].hasPrefix("> ") ? String(lines[idx].dropFirst(2)) : ""
            quotedLines.append(stripped)
            idx += 1
        }
        // Skip blank separator line after fallback block
        if idx < lines.count, lines[idx].trimmingCharacters(in: .whitespaces).isEmpty {
            idx += 1
        }
        guard idx < lines.count else { return (body, nil) }
        let remainder = lines[idx...].joined(separator: "\n")
        let quotedText = quotedLines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return (remainder, quotedText.isEmpty ? nil : quotedText)
    }

    private func rebuildActiveMessages() {
        guard let chat = selectedChat else {
            activeMessages = []
            return
        }
        let myID = credentials?.userID ?? ""
        var combined: [OmniaMessage] = []

        for roomID in chat.memberRoomIDs {
            guard let room = rooms[roomID] else { continue }
            for eventID in room.timelineOrder {
                guard let event = room.eventsByID[eventID] else { continue }
                combined.append(makeMessage(from: event, in: room, myUserID: myID))
            }
            for echo in room.localEchoes {
                combined.append(makeMessage(from: echo, myUserID: myID))
            }
        }

        combined.sort { $0.timestamp < $1.timestamp }
        // Keep last 20 messages for crisp notch timeline performance
        if combined.count > 20 {
            combined = Array(combined.suffix(20))
        }
        activeMessages = combined

        // Prefetch any media thumbnails in the active timeline
        for msg in combined {
            if let mxc = msg.mediaThumbnailMXC {
                requestMediaThumbnail(for: mxc)
            }
        }
    }

    // MARK: Chat Selection & History Backfill

    func selectChat(_ chatID: String?) {
        selectedChatID = chatID
        sendError = nil
        rebuildActiveMessages()

        guard let chat = selectedChat, let creds = credentials else { return }

        // Backfill recent messages if a member room has fewer than 10 cached messages
        let roomsNeedingHistory = chat.memberRoomIDs.filter { roomID in
            guard let room = rooms[roomID] else { return false }
            return !room.hasFetchedHistory && room.timelineOrder.count < 10
        }
        guard !roomsNeedingHistory.isEmpty else { return }

        isLoadingMessages = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isLoadingMessages = false }
            var didBackfill = false
            for roomID in roomsNeedingHistory {
                guard let events = try? await OmniaMatrixService.fetchRecentMessages(
                    credentials: creds,
                    roomID: roomID,
                    limit: 20
                ) else { continue }
                guard self.isCurrentSession(creds) else { return }
                guard var room = self.rooms[roomID] else { continue }
                room.hasFetchedHistory = true
                var timelineDirty = false
                // `/messages?dir=b` is newest-first; apply oldest-first so edits/reactions resolve cleanly
                for event in events.reversed() {
                    self.applyTimelineEvent(event, to: &room, myUserID: creds.userID, timelineDirty: &timelineDirty)
                }
                if timelineDirty {
                    self.sortAndTrimTimeline(&room)
                }
                self.rooms[roomID] = room
                didBackfill = true
            }
            guard self.isCurrentSession(creds) else { return }
            if didBackfill {
                self.rebuildChatsAndSelection()
                self.scheduleSaveSyncCache()
            }
        }
    }

    // MARK: Sneak Peek Handling (Phase 3)

    private func handleNewIncomingMessages(_ incoming: [(roomID: String, event: MatrixRawEvent)]) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let myID = credentials?.userID ?? ""

        for (roomID, event) in incoming {
            guard let room = rooms[roomID],
                  isRoomEligible(room, myUserID: myID, nowMs: nowMs),
                  !isRoomMuted(room, myUserID: myID, nowMs: nowMs) else { continue }

            // Respect network_notifications == "mentions"
            if let network = resolveNetwork(for: room, myUserID: myID),
               accountData.networkNotifications[network.rawValue] == "mentions",
               room.highlightCount == 0 {
                continue
            }

            let message = makeMessage(from: event, in: room, myUserID: myID)
            guard !message.isFromMe, !message.isRedacted else { continue }

            let code = message.isEncrypted ? nil : OmniaVerificationCodes.code(in: message.body)
            let is2FA = code != nil && Defaults[.omniaShow2FABanner]
            let allowSneakPeek = Defaults[.omniaSneakPeekEnabled] && Defaults[.omniaClosedNotchMode] != .off

            guard is2FA || allowSneakPeek else { continue }

            // Find parent chat (handles merged chats)
            let chat = chats.first { $0.id == roomID || $0.memberRoomIDs.contains(roomID) }
            let chatID = chat?.id ?? roomID
            let chatName = chat?.displayName ?? resolveDisplayName(for: [room], myUserID: myID)
            let network = resolveNetwork(for: room, myUserID: myID) ?? chat?.primaryNetwork
            let avatarMXC = chat?.avatarMXC ?? resolveAvatarMXC(for: [room], myUserID: myID)
            if let avatarMXC {
                requestAvatar(for: avatarMXC)
            }

            let isGroup = !(chat?.isDirect ?? directRoomIDs.contains(roomID))
            let item = OmniaSneakPeekItem(
                id: message.id,
                roomID: chatID,
                chatName: chatName,
                senderName: isGroup ? message.senderName : nil,
                preview: message.previewText,
                network: network,
                avatarMXC: avatarMXC,
                verificationCode: code,
                timestamp: message.timestamp
            )

            presentSneakPeek(item, duration: is2FA ? 12.0 : 5.0)
        }
    }

    private func presentSneakPeek(_ item: OmniaSneakPeekItem, duration: TimeInterval) {
        sneakPeekHideTask?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
            activeSneakPeek = item
        }
        sneakPeekHideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, !Task.isCancelled else { return }
            if self.activeSneakPeek?.id == item.id {
                self.dismissSneakPeek()
            }
        }
    }

    func dismissSneakPeek() {
        sneakPeekHideTask?.cancel()
        sneakPeekHideTask = nil
        if activeSneakPeek != nil {
            withAnimation(.smooth) {
                activeSneakPeek = nil
            }
        }
    }

    // MARK: Quick Reply, Reactions, Mark Read, Snooze, Files

    func draft(for chatID: String) -> String {
        drafts[chatID] ?? ""
    }

    func setDraft(_ text: String, for chatID: String) {
        if text.isEmpty {
            drafts.removeValue(forKey: chatID)
        } else {
            drafts[chatID] = text
        }
    }

    private func beginSending(in roomID: String) {
        sendingCountsByRoom[roomID, default: 0] += 1
        sendingRoomIDs.insert(roomID)
    }

    private func endSending(in roomID: String) {
        let next = (sendingCountsByRoom[roomID] ?? 1) - 1
        if next <= 0 {
            sendingCountsByRoom.removeValue(forKey: roomID)
            sendingRoomIDs.remove(roomID)
        } else {
            sendingCountsByRoom[roomID] = next
        }
    }

    func sendReply(to chat: OmniaChat, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let creds = credentials else { return }
        guard !chat.isEncryptedRoom else {
            showSendError("Encrypted rooms can only be replied to in omnia")
            return
        }

        let targetRoomID = chat.effectiveSendRoomID
        let txnID = UUID().uuidString
        let echo = LocalEcho(
            txnID: txnID,
            roomID: targetRoomID,
            body: trimmed,
            msgtype: "m.text",
            timestamp: Date(),
            assignedEventID: nil
        )

        // Optimistic update
        drafts.removeValue(forKey: chat.id)
        sendError = nil
        beginSending(in: targetRoomID)
        defer { endSending(in: targetRoomID) }
        if var room = rooms[targetRoomID] {
            room.localEchoes.append(echo)
            rooms[targetRoomID] = room
        }
        rebuildChatsAndSelection()

        do {
            let eventID = try await OmniaMatrixService.sendTextMessage(
                credentials: creds,
                roomID: targetRoomID,
                body: trimmed,
                txnID: txnID
            )
            guard isCurrentSession(creds) else { return }
            if var room = rooms[targetRoomID],
               let idx = room.localEchoes.firstIndex(where: { $0.txnID == txnID }) {
                if room.eventsByID[eventID] != nil {
                    room.localEchoes.remove(at: idx)
                } else {
                    room.localEchoes[idx].assignedEventID = eventID
                }
                rooms[targetRoomID] = room
            }
            if Defaults[.omniaMarkReadOnReply] {
                await markAsRead(chat)
            }
            rebuildChatsAndSelection()
        } catch {
            guard isCurrentSession(creds) else { return }
            // Rollback local echo & restore draft
            if var room = rooms[targetRoomID] {
                room.localEchoes.removeAll { $0.txnID == txnID }
                rooms[targetRoomID] = room
            }
            if drafts[chat.id]?.isEmpty ?? true {
                drafts[chat.id] = trimmed
            }
            showSendError(error.localizedDescription)
            rebuildChatsAndSelection()
        }
    }

    func sendFile(to chat: OmniaChat, fileURL: URL) async {
        guard let creds = credentials else { return }
        guard !chat.isEncryptedRoom else {
            showSendError("Encrypted rooms can only receive files in omnia")
            return
        }

        let targetRoomID = chat.effectiveSendRoomID
        let txnID = UUID().uuidString
        let detectedMsgtype = OmniaMatrixService.msgtype(forMIME: OmniaMatrixService.mimeType(for: fileURL))
        let echo = LocalEcho(
            txnID: txnID,
            roomID: targetRoomID,
            body: fileURL.lastPathComponent,
            msgtype: detectedMsgtype,
            timestamp: Date(),
            assignedEventID: nil
        )

        sendError = nil
        beginSending(in: targetRoomID)
        defer { endSending(in: targetRoomID) }
        if var room = rooms[targetRoomID] {
            room.localEchoes.append(echo)
            rooms[targetRoomID] = room
        }
        rebuildChatsAndSelection()

        do {
            let eventID = try await OmniaMatrixService.uploadAndSendFile(
                credentials: creds,
                roomID: targetRoomID,
                fileURL: fileURL,
                txnID: txnID
            )
            guard isCurrentSession(creds) else { return }
            if var room = rooms[targetRoomID],
               let idx = room.localEchoes.firstIndex(where: { $0.txnID == txnID }) {
                if room.eventsByID[eventID] != nil {
                    room.localEchoes.remove(at: idx)
                } else {
                    room.localEchoes[idx].assignedEventID = eventID
                }
                rooms[targetRoomID] = room
            }
            rebuildChatsAndSelection()
        } catch {
            guard isCurrentSession(creds) else { return }
            if var room = rooms[targetRoomID] {
                room.localEchoes.removeAll { $0.txnID == txnID }
                rooms[targetRoomID] = room
            }
            showSendError(error.localizedDescription)
            rebuildChatsAndSelection()
        }
    }

    func toggleReaction(on message: OmniaMessage, emoji: String) async {
        guard let creds = credentials, !message.isLocalEcho else { return }
        let roomID = message.roomID

        if let existing = message.reactions.first(where: { $0.emoji == emoji && $0.includesMe }),
           let myEventID = existing.myEventID {
            // Snapshot for rollback if redaction fails
            let previousRecord = rooms[roomID]?.reactionsByTarget[message.id]?[myEventID]
            // Optimistically remove
            if var room = rooms[roomID] {
                room.reactionsByTarget[message.id]?.removeValue(forKey: myEventID)
                room.reactionTargetByEventID.removeValue(forKey: myEventID)
                rooms[roomID] = room
                rebuildActiveMessages()
            }
            do {
                try await OmniaMatrixService.redactEvent(
                    credentials: creds,
                    roomID: roomID,
                    eventID: myEventID,
                    txnID: UUID().uuidString
                )
            } catch {
                guard isCurrentSession(creds) else { return }
                if let previousRecord, var room = rooms[roomID] {
                    var map = room.reactionsByTarget[message.id] ?? [:]
                    map[myEventID] = previousRecord
                    room.reactionsByTarget[message.id] = map
                    room.reactionTargetByEventID[myEventID] = message.id
                    rooms[roomID] = room
                    rebuildActiveMessages()
                }
                showSendError(error.localizedDescription)
            }
        } else {
            let tempID = "local_react_\(UUID().uuidString)"
            if var room = rooms[roomID] {
                var map = room.reactionsByTarget[message.id] ?? [:]
                map[tempID] = OmniaReactionRecord(sender: creds.userID, emoji: emoji)
                room.reactionsByTarget[message.id] = map
                room.reactionTargetByEventID[tempID] = message.id
                rooms[roomID] = room
                rebuildActiveMessages()
            }
            do {
                let realID = try await OmniaMatrixService.sendReaction(
                    credentials: creds,
                    roomID: roomID,
                    targetEventID: message.id,
                    emoji: emoji,
                    txnID: UUID().uuidString
                )
                guard isCurrentSession(creds) else { return }
                if var room = rooms[roomID] {
                    room.reactionsByTarget[message.id]?.removeValue(forKey: tempID)
                    room.reactionTargetByEventID.removeValue(forKey: tempID)
                    var map = room.reactionsByTarget[message.id] ?? [:]
                    map[realID] = OmniaReactionRecord(sender: creds.userID, emoji: emoji)
                    room.reactionsByTarget[message.id] = map
                    room.reactionTargetByEventID[realID] = message.id
                    rooms[roomID] = room
                    rebuildActiveMessages()
                }
            } catch {
                guard isCurrentSession(creds) else { return }
                if var room = rooms[roomID] {
                    room.reactionsByTarget[message.id]?.removeValue(forKey: tempID)
                    room.reactionTargetByEventID.removeValue(forKey: tempID)
                    rooms[roomID] = room
                    rebuildActiveMessages()
                }
                showSendError(error.localizedDescription)
            }
        }
    }

    private func maxActivityTs(for chat: OmniaChat) -> Int64 {
        var best: Int64 = 0
        for roomID in chat.memberRoomIDs {
            if let room = rooms[roomID] {
                best = max(best, room.lastActivityTs)
            }
            if let mappedTs = accountData.roomMap[roomID]?.lastMessageAt {
                best = max(best, mappedTs)
            }
        }
        return best
    }

    func markAsRead(_ chat: OmniaChat) async {
        guard let creds = credentials else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let chatLatestTs = maxActivityTs(for: chat)

        var targets: [(roomID: String, eventID: String?)] = []
        for roomID in chat.memberRoomIDs {
            guard var room = rooms[roomID] else { continue }
            targets.append((roomID, room.timelineOrder.last))
            // Optimistic local clear
            room.notificationCount = 0
            room.highlightCount = 0
            room.isMarkedUnread = false
            rooms[roomID] = room
        }

        // Clear any returned, expired, or resurfaced reminders both locally and on the server
        var clearedReminderRoomIDs: [String] = []
        for roomID in chat.memberRoomIDs {
            guard let reminder = accountData.reminders[roomID] else { continue }
            let isResurfacedByMessage = reminder.snoozedAt.map { chatLatestTs > $0 } ?? false
            let isExpired = reminder.at <= nowMs
            if reminder.returned || isExpired || isResurfacedByMessage {
                accountData.reminders.removeValue(forKey: roomID)
                clearedReminderRoomIDs.append(roomID)
            }
        }

        rebuildChatsAndSelection()
        if !clearedReminderRoomIDs.isEmpty {
            scheduleNextSnoozeWake()
        }
        scheduleSaveSyncCache()

        for (roomID, eventID) in targets {
            try? await OmniaMatrixService.markAsRead(
                credentials: creds,
                roomID: roomID,
                eventID: eventID
            )
        }

        if !clearedReminderRoomIDs.isEmpty {
            let type = "au.dominicrichards.omnia.reminders"
            var root = (try? await OmniaMatrixService.fetchAccountData(credentials: creds, type: type)) ?? [:]
            if var remindersObj = root["reminders"]?.objectValue {
                var didRemove = false
                for roomID in clearedReminderRoomIDs {
                    if remindersObj.removeValue(forKey: roomID) != nil {
                        didRemove = true
                    }
                }
                if didRemove {
                    root["reminders"] = .object(remindersObj)
                    try? await OmniaMatrixService.putAccountData(credentials: creds, type: type, content: root)
                }
            }
        }
    }

    /// Snoozes `chat` until `until`, preserving all unknown keys in `au.dominicrichards.omnia.reminders`.
    func snoozeChat(_ chat: OmniaChat, until: Date) async {
        guard let creds = credentials else { return }
        let atMs = Int64(until.timeIntervalSince1970 * 1000)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        // Guard against slight server clock skew so existing messages never immediately unsnooze the chat.
        let snoozedAtMs = max(nowMs, maxActivityTs(for: chat))

        let previousReminder = accountData.reminders[chat.id]
        let optimistic = OmniaReminder(
            roomID: chat.id,
            at: atMs,
            name: chat.displayName,
            snoozedAt: snoozedAtMs,
            returned: false
        )

        // Optimistic update
        accountData.reminders[chat.id] = optimistic
        rebuildChatsAndSelection()
        scheduleNextSnoozeWake()

        do {
            let type = "au.dominicrichards.omnia.reminders"
            var root = (try? await OmniaMatrixService.fetchAccountData(credentials: creds, type: type)) ?? [:]
            var remindersObj = root["reminders"]?.objectValue ?? [:]
            var entry = remindersObj[chat.id]?.objectValue ?? [:]
            entry["at"] = .int(atMs)
            entry["name"] = .string(chat.displayName)
            entry["snoozed_at"] = .int(snoozedAtMs)
            entry["returned"] = .bool(false)
            remindersObj[chat.id] = .object(entry)
            root["reminders"] = .object(remindersObj)

            try await OmniaMatrixService.putAccountData(credentials: creds, type: type, content: root)
            guard isCurrentSession(creds) else { return }
            scheduleSaveSyncCache()
        } catch {
            guard isCurrentSession(creds) else { return }
            // Rollback optimistic reminder if nothing else overwrote it
            if accountData.reminders[chat.id] == optimistic {
                if let previousReminder {
                    accountData.reminders[chat.id] = previousReminder
                } else {
                    accountData.reminders.removeValue(forKey: chat.id)
                }
                rebuildChatsAndSelection()
                scheduleNextSnoozeWake()
            }
            showSendError("Couldn't save snooze: \(error.localizedDescription)")
        }
    }

    func unsnoozeChat(_ chat: OmniaChat) async {
        guard let creds = credentials else { return }
        var previousReminders: [String: OmniaReminder] = [:]
        for roomID in chat.memberRoomIDs {
            if let existing = accountData.reminders.removeValue(forKey: roomID) {
                previousReminders[roomID] = existing
            }
        }
        rebuildChatsAndSelection()
        scheduleNextSnoozeWake()

        do {
            let type = "au.dominicrichards.omnia.reminders"
            var root = (try? await OmniaMatrixService.fetchAccountData(credentials: creds, type: type)) ?? [:]
            var remindersObj = root["reminders"]?.objectValue ?? [:]
            for roomID in chat.memberRoomIDs {
                remindersObj.removeValue(forKey: roomID)
            }
            root["reminders"] = .object(remindersObj)
            try await OmniaMatrixService.putAccountData(credentials: creds, type: type, content: root)
            guard isCurrentSession(creds) else { return }
            scheduleSaveSyncCache()
        } catch {
            guard isCurrentSession(creds) else { return }
            // Rollback optimistic removal
            for (roomID, reminder) in previousReminders where accountData.reminders[roomID] == nil {
                accountData.reminders[roomID] = reminder
            }
            rebuildChatsAndSelection()
            scheduleNextSnoozeWake()
            showSendError("Couldn't clear snooze: \(error.localizedDescription)")
        }
    }

    private func scheduleNextSnoozeWake() {
        snoozeWakeTask?.cancel()
        snoozeWakeTask = nil

        let now = Date()
        let nextWake = accountData.reminders.values
            .filter { !$0.returned }
            .map { Date(timeIntervalSince1970: Double($0.at) / 1000.0) }
            .filter { $0 > now }
            .min()

        guard let nextWake else { return }
        let delay = max(1.0, nextWake.timeIntervalSince(now) + 0.5)
        // Cap single timer sleep to 6 hours; re-evaluates when it fires
        let sleepSeconds = min(delay, 6 * 3600)

        snoozeWakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(sleepSeconds))
            guard let self, !Task.isCancelled else { return }
            self.rebuildChatsAndSelection()
            self.scheduleNextSnoozeWake()
        }
    }

    // MARK: 2FA Verification Codes

    func copyVerificationCode(_ code: String, for chat: OmniaChat?) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(code, forType: .string)

        copiedFeedbackTask?.cancel()
        withAnimation(.smooth) {
            copiedCodeFeedback = code
        }
        copiedFeedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.0))
            guard let self, !Task.isCancelled else { return }
            withAnimation(.smooth) {
                self.copiedCodeFeedback = nil
            }
        }

        if activeSneakPeek?.verificationCode == code {
            let copiedID = activeSneakPeek?.id
            sneakPeekHideTask?.cancel()
            sneakPeekHideTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.0))
                guard let self, !Task.isCancelled else { return }
                if self.activeSneakPeek?.id == copiedID {
                    self.dismissSneakPeek()
                }
            }
        }

        if Defaults[.omniaMarkReadOnCopyCode], let chat {
            Task { [weak self] in
                await self?.markAsRead(chat)
            }
        }
    }

    func copyVerificationCode(_ code: String, roomID: String) {
        let chat = chats.first { $0.id == roomID || $0.memberRoomIDs.contains(roomID) }
        copyVerificationCode(code, for: chat)
    }

    // MARK: Deep-Linking to omnia Desktop App

    func openOmniaApp(roomID: String? = nil, eventID: String? = nil) {
        let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: omniaBundleID)

        if let roomID, !roomID.isEmpty {
            let idWithoutBang = roomID.hasPrefix("!") ? String(roomID.dropFirst()) : roomID
            var uri = "matrix:roomid/\(idWithoutBang)"
            if let eventID, !eventID.isEmpty {
                let evWithoutDollar = eventID.hasPrefix("$") ? String(eventID.dropFirst()) : eventID
                uri += "/e/\(evWithoutDollar)"
            }
            if let deepLink = URL(string: uri) {
                if let appURL {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    NSWorkspace.shared.open(
                        [deepLink],
                        withApplicationAt: appURL,
                        configuration: config,
                        completionHandler: nil
                    )
                } else {
                    NSWorkspace.shared.open(deepLink)
                }
                return
            }
        }

        if let appURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(
                at: appURL,
                configuration: config,
                completionHandler: nil
            )
        }
    }

    // MARK: Composing & Key Window Management (Phase 2)

    func beginComposing() {
        guard !isComposing else {
            NotificationCenter.default.post(
                name: .omniaKeyInputChanged,
                object: nil,
                userInfo: ["enabled": true, "makeKey": true]
            )
            return
        }
        isComposing = true
        NotificationCenter.default.post(
            name: .omniaKeyInputChanged,
            object: nil,
            userInfo: ["enabled": true, "makeKey": true]
        )
        installClickOutsideMonitor()
    }

    func endComposing() {
        removeClickOutsideMonitor()
        if isComposing {
            isComposing = false
        }
        NotificationCenter.default.post(
            name: .omniaKeyInputChanged,
            object: nil,
            userInfo: ["enabled": false, "resignKey": true]
        )
    }

    func notifyTyping(in chat: OmniaChat, typing: Bool) {
        guard let creds = credentials, !chat.isEncryptedRoom else { return }
        let roomID = chat.effectiveSendRoomID

        if typing {
            let now = Date()
            let shouldSend = lastTypingSentAt[roomID].map { now.timeIntervalSince($0) >= 10.0 } ?? true
            if shouldSend {
                lastTypingSentAt[roomID] = now
                Task {
                    await OmniaMatrixService.setTyping(credentials: creds, roomID: roomID, typing: true, timeoutMs: 15000)
                }
            }
            typingStopTasks[roomID]?.cancel()
            typingStopTasks[roomID] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5.0))
                guard let self, !Task.isCancelled else { return }
                self.stopTypingIfNeeded(inRoomID: roomID)
            }
        } else {
            stopTypingIfNeeded(inRoomID: roomID)
        }
    }

    func stopTypingIfNeeded(inRoomID roomID: String) {
        typingStopTasks.removeValue(forKey: roomID)?.cancel()
        guard lastTypingSentAt.removeValue(forKey: roomID) != nil,
              let creds = credentials else { return }
        Task {
            await OmniaMatrixService.setTyping(credentials: creds, roomID: roomID, typing: false)
        }
    }

    private func installClickOutsideMonitor() {
        removeClickOutsideMonitor()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isComposing else { return }
                let mouseLocation = NSEvent.mouseLocation
                let isInsideNotchWindow = NSApp.windows.contains { window in
                    (window is BoringNotchSkyLightWindow || window is BoringNotchWindow)
                        && window.isVisible
                        && window.frame.contains(mouseLocation)
                }
                if !isInsideNotchWindow {
                    self.endComposing()
                    NotificationCenter.default.post(name: .omniaDidClickOutside, object: nil)
                }
            }
        }
    }

    private func removeClickOutsideMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }

    // MARK: Avatar & Media Thumbnail Cache (off-main-thread disk I/O)

    func requestAvatar(for mxcURL: String?) {
        guard let mxcURL, mxcURL.hasPrefix("mxc://"),
              avatarImages[mxcURL] == nil,
              !inFlightAvatars.contains(mxcURL),
              let creds = credentials else { return }

        inFlightAvatars.insert(mxcURL)

        Task { [weak self] in
            guard let self else { return }
            defer { self.inFlightAvatars.remove(mxcURL) }

            let cachedData = await Task.detached(priority: .utility) {
                Self.loadCachedThumbnailDataFromDisk(mxcURL: mxcURL, subfolder: "omnia-avatars")
            }.value

            guard self.isCurrentSession(creds) else { return }
            if let cachedData, let cachedImage = NSImage(data: cachedData) {
                self.storeAvatarInMemory(cachedImage, for: mxcURL)
                return
            }

            guard let data = await OmniaMatrixService.fetchThumbnailData(
                credentials: creds,
                mxcURL: mxcURL,
                width: 64,
                height: 64,
                method: "crop"
            ) else { return }

            guard self.isCurrentSession(creds), let image = NSImage(data: data) else { return }

            Task.detached(priority: .utility) {
                Self.saveThumbnailDataToDisk(data: data, mxcURL: mxcURL, subfolder: "omnia-avatars")
            }
            self.storeAvatarInMemory(image, for: mxcURL)
        }
    }

    func requestMediaThumbnail(for mxcURL: String?) {
        guard let mxcURL, mxcURL.hasPrefix("mxc://"),
              mediaImages[mxcURL] == nil,
              !inFlightMedia.contains(mxcURL),
              let creds = credentials else { return }

        inFlightMedia.insert(mxcURL)

        Task { [weak self] in
            guard let self else { return }
            defer { self.inFlightMedia.remove(mxcURL) }

            let cachedData = await Task.detached(priority: .utility) {
                Self.loadCachedThumbnailDataFromDisk(mxcURL: mxcURL, subfolder: "omnia-media")
            }.value

            guard self.isCurrentSession(creds) else { return }
            if let cachedData, let cachedImage = NSImage(data: cachedData) {
                self.storeMediaInMemory(cachedImage, for: mxcURL)
                return
            }

            guard let data = await OmniaMatrixService.fetchThumbnailData(
                credentials: creds,
                mxcURL: mxcURL,
                width: 260,
                height: 160,
                method: "scale"
            ) else { return }

            guard self.isCurrentSession(creds), let image = NSImage(data: data) else { return }

            Task.detached(priority: .utility) {
                Self.saveThumbnailDataToDisk(data: data, mxcURL: mxcURL, subfolder: "omnia-media")
            }
            self.storeMediaInMemory(image, for: mxcURL)
        }
    }

    private func storeAvatarInMemory(_ image: NSImage, for mxcURL: String) {
        if avatarImages.count >= maxCachedAvatars, let dropKey = avatarImages.keys.first {
            avatarImages.removeValue(forKey: dropKey)
        }
        avatarImages[mxcURL] = image
    }

    private func storeMediaInMemory(_ image: NSImage, for mxcURL: String) {
        if mediaImages.count >= maxCachedMedia, let dropKey = mediaImages.keys.first {
            mediaImages.removeValue(forKey: dropKey)
        }
        mediaImages[mxcURL] = image
    }

    private nonisolated static func thumbnailDiskURL(for mxcURL: String, subfolder: String, createDir: Bool) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = caches
            .appendingPathComponent("com.theboredteam.boringNotch", isDirectory: true)
            .appendingPathComponent(subfolder, isDirectory: true)
        if createDir {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Stable FNV-1a 64-bit filename hash
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in mxcURL.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return dir.appendingPathComponent(String(format: "%016llx.img", hash))
    }

    private nonisolated static func loadCachedThumbnailDataFromDisk(mxcURL: String, subfolder: String) -> Data? {
        guard let url = thumbnailDiskURL(for: mxcURL, subfolder: subfolder, createDir: false) else { return nil }
        return try? Data(contentsOf: url)
    }

    private nonisolated static func saveThumbnailDataToDisk(data: Data, mxcURL: String, subfolder: String) {
        guard let url = thumbnailDiskURL(for: mxcURL, subfolder: subfolder, createDir: true) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Error Feedback

    private func showSendError(_ message: String) {
        sendErrorClearTask?.cancel()
        sendError = message
        sendErrorClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4.0))
            guard let self, !Task.isCancelled else { return }
            self.sendError = nil
        }
    }

    private func nonBlank(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }
}
