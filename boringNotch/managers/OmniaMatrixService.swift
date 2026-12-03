//
//  OmniaMatrixService.swift
//  boringNotch
//
//  Minimal native Matrix client-server API client for the omnia integration:
//  login, /sync, account data, sending, receipts, media and the omnia device relay.
//
//  Security: access tokens only ever travel in the Authorization header, and neither
//  tokens nor message text are logged or put into error descriptions.
//

import Foundation
import UniformTypeIdentifiers

// MARK: - Errors

enum OmniaMatrixError: LocalizedError, Sendable {
    case invalidURL
    case unauthorized
    case forbidden(String)
    case httpStatus(Int, String)
    case network(String)
    case invalidResponse(String)
    case fileTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid homeserver URL"
        case .unauthorized:
            return "omnia session expired (401)"
        case .forbidden(let detail):
            return detail.isEmpty ? "Access denied (403)" : "Access denied: \(detail)"
        case .httpStatus(let code, let detail):
            return detail.isEmpty ? "Homeserver HTTP \(code)" : "Homeserver HTTP \(code): \(detail)"
        case .network(let detail):
            return detail
        case .invalidResponse(let detail):
            return "Invalid homeserver response: \(detail)"
        case .fileTooLarge:
            return "File is larger than 25 MB"
        }
    }
}

// MARK: - Sendable JSON

/// A JSON value that is safe to pass across concurrency domains (unlike `[String: Any]`).
enum SendableJSONValue: Sendable, Equatable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case array([SendableJSONValue])
    case object([String: SendableJSONValue])
    case null

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// Integers, and doubles that are whole numbers.
    var int64Value: Int64? {
        switch self {
        case .int(let value):
            return value
        case .double(let value):
            guard value.isFinite, value == value.rounded(), abs(value) < 9.0e18 else { return nil }
            return Int64(value)
        default:
            return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [SendableJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: SendableJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    subscript(key: String) -> SendableJSONValue? {
        objectValue?[key]
    }

    /// Converts a Foundation JSON value (from `JSONSerialization`, or plain Swift values) to a `SendableJSONValue`.
    nonisolated static func from(_ any: Any) -> SendableJSONValue {
        if let value = any as? SendableJSONValue { return value }

        if any is NSNull { return .null }
        if let string = any as? String { return .string(string) }

        if let number = any as? NSNumber {
            #if canImport(Darwin)
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            #else
            if String(cString: number.objCType) == "c" {
                return .bool(number.boolValue)
            }
            #endif
            let objCType = String(cString: number.objCType)
            if objCType == "d" || objCType == "f" {
                return .double(number.doubleValue)
            }
            return .int(number.int64Value)
        }

        // Plain Swift values (not bridged through NSNumber, e.g. on Linux).
        if let value = any as? Bool { return .bool(value) }
        if let value = any as? Int64 { return .int(value) }
        if let value = any as? Int { return .int(Int64(value)) }
        if let value = any as? Double { return .double(value) }

        if let array = any as? [Any] {
            return .array(array.map { element in SendableJSONValue.from(element) })
        }
        if let dictionary = any as? [String: Any] {
            return .object(dictionary.mapValues { element in SendableJSONValue.from(element) })
        }
        return .null
    }

    /// Foundation representation suitable for `JSONSerialization`.
    nonisolated func toFoundation() -> Any {
        switch self {
        case .string(let value):
            return value
        case .int(let value):
            return value
        case .double(let value):
            return value.isFinite ? value : NSNull()
        case .bool(let value):
            return value
        case .array(let values):
            return values.map { element in element.toFoundation() }
        case .object(let values):
            return values.mapValues { element in element.toFoundation() }
        case .null:
            return NSNull()
        }
    }
}

extension SendableJSONValue: Codable {
    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([SendableJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: SendableJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            if value.isFinite {
                try container.encode(value)
            } else {
                try container.encodeNil()
            }
        case .bool(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }
}

// MARK: - Sync models

struct MatrixRawEvent: Codable, Sendable {
    let eventID: String?
    let type: String
    let sender: String?
    let stateKey: String?
    let originServerTs: Int64?
    let redacts: String?
    let transactionID: String?
    let content: [String: SendableJSONValue]

    nonisolated init(
        eventID: String?,
        type: String,
        sender: String?,
        stateKey: String?,
        originServerTs: Int64?,
        redacts: String?,
        transactionID: String? = nil,
        content: [String: SendableJSONValue]
    ) {
        self.eventID = eventID
        self.type = type
        self.sender = sender
        self.stateKey = stateKey
        self.originServerTs = originServerTs
        self.redacts = redacts
        self.transactionID = transactionID
        self.content = content
    }
}

struct MatrixJoinedRoomSync: Sendable {
    let roomID: String
    let stateEvents: [MatrixRawEvent]
    let timelineEvents: [MatrixRawEvent]
    let prevBatch: String?
    let ephemeralEvents: [MatrixRawEvent]
    let accountDataEvents: [MatrixRawEvent]
    let notificationCount: Int?
    let highlightCount: Int?
    let heroes: [String]
    let joinedMemberCount: Int?
    let invitedMemberCount: Int?

    nonisolated init(
        roomID: String,
        stateEvents: [MatrixRawEvent],
        timelineEvents: [MatrixRawEvent],
        prevBatch: String?,
        ephemeralEvents: [MatrixRawEvent],
        accountDataEvents: [MatrixRawEvent],
        notificationCount: Int?,
        highlightCount: Int?,
        heroes: [String],
        joinedMemberCount: Int?,
        invitedMemberCount: Int?
    ) {
        self.roomID = roomID
        self.stateEvents = stateEvents
        self.timelineEvents = timelineEvents
        self.prevBatch = prevBatch
        self.ephemeralEvents = ephemeralEvents
        self.accountDataEvents = accountDataEvents
        self.notificationCount = notificationCount
        self.highlightCount = highlightCount
        self.heroes = heroes
        self.joinedMemberCount = joinedMemberCount
        self.invitedMemberCount = invitedMemberCount
    }
}

struct MatrixSyncResponse: Sendable {
    let nextBatch: String
    let joinedRooms: [MatrixJoinedRoomSync]
    let leftRoomIDs: [String]
    let globalAccountData: [MatrixRawEvent]
    let toDeviceEvents: [MatrixRawEvent]

    nonisolated init(
        nextBatch: String,
        joinedRooms: [MatrixJoinedRoomSync],
        leftRoomIDs: [String],
        globalAccountData: [MatrixRawEvent],
        toDeviceEvents: [MatrixRawEvent]
    ) {
        self.nextBatch = nextBatch
        self.joinedRooms = joinedRooms
        self.leftRoomIDs = leftRoomIDs
        self.globalAccountData = globalAccountData
        self.toDeviceEvents = toDeviceEvents
    }
}

// MARK: - Service

enum OmniaMatrixService {
    /// Maximum file size accepted by `uploadAndSendFile` (25 MiB).
    nonisolated static let maxUploadBytes = 25 * 1024 * 1024

    /// Short requests (everything except /sync and uploads).
    private nonisolated static let apiSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    /// Long-poll `/sync?timeout=30000`.
    private nonisolated static let syncSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 50
        config.timeoutIntervalForResource = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    /// File uploads need more room than `apiSession` allows (up to 25 MiB).
    private nonisolated static let uploadSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    // MARK: Session management

    nonisolated static func login(
        homeserverURL: String,
        username: String,
        password: String
    ) async throws -> OmniaCredentials {
        let base = try normalizedBase(homeserverURL)
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty else {
            throw OmniaMatrixError.forbidden("Missing username or password")
        }

        let body: [String: Any] = [
            "type": "m.login.password",
            "identifier": ["type": "m.id.user", "user": user],
            "password": password,
            "initial_device_display_name": "boring.notch"
        ]
        let url = try makeURL(base, path: "/_matrix/client/v3/login")
        let result = try await send(
            session: apiSession,
            method: "POST",
            url: url,
            accessToken: nil,
            jsonBody: try encodeJSON(body)
        )
        let json = try parseObject(result.data)
        guard let token = json["access_token"] as? String, !token.isEmpty,
              let userID = json["user_id"] as? String, !userID.isEmpty else {
            throw OmniaMatrixError.invalidResponse("login")
        }
        let deviceID = (json["device_id"] as? String) ?? ""
        return OmniaCredentials(
            homeserverURL: base,
            userID: userID,
            deviceID: deviceID,
            accessToken: token
        )
    }

    nonisolated static func whoami(
        homeserverURL: String,
        accessToken: String
    ) async throws -> OmniaCredentials {
        let base = try normalizedBase(homeserverURL)
        let url = try makeURL(base, path: "/_matrix/client/v3/account/whoami")
        let result = try await send(session: apiSession, method: "GET", url: url, accessToken: accessToken)
        let json = try parseObject(result.data)
        guard let userID = json["user_id"] as? String, !userID.isEmpty else {
            throw OmniaMatrixError.invalidResponse("whoami")
        }
        let deviceID = (json["device_id"] as? String) ?? ""
        return OmniaCredentials(
            homeserverURL: base,
            userID: userID,
            deviceID: deviceID,
            accessToken: accessToken
        )
    }

    /// Best-effort: invalidates the access token on the homeserver, ignoring failures.
    nonisolated static func logout(credentials: OmniaCredentials) async {
        guard let base = try? normalizedBase(credentials.homeserverURL),
              let url = try? makeURL(base, path: "/_matrix/client/v3/logout"),
              let body = try? encodeJSON([:]) else { return }
        _ = try? await send(
            session: apiSession,
            method: "POST",
            url: url,
            accessToken: credentials.accessToken,
            jsonBody: body
        )
    }

    // MARK: Sync

    /// Bump whenever the sync filter definition changes so clients recreate their persisted filter.
    nonisolated static let syncFilterVersion = 2

    nonisolated static func createSyncFilter(credentials: OmniaCredentials) async throws -> String {
        let base = try normalizedBase(credentials.homeserverURL)
        let path = "/_matrix/client/v3/user/\(encodePathSegment(credentials.userID))/filter"
        let url = try makeURL(base, path: path)

        let filter: [String: Any] = [
            "room": [
                "timeline": [
                    "limit": 3,
                    "types": [
                        "m.room.message",
                        "m.sticker",
                        "m.reaction",
                        "m.room.redaction",
                        "m.room.encrypted",
                        "m.room.name",
                        "m.room.avatar",
                        "m.room.member",
                        "m.bridge",
                        "m.room.encryption"
                    ]
                ] as [String: Any],
                "state": [
                    "lazy_load_members": true,
                    "types": ["m.room.name", "m.room.avatar", "m.room.create", "m.room.member", "m.bridge", "m.room.encryption"]
                ] as [String: Any],
                "ephemeral": [
                    "types": ["m.typing"]
                ] as [String: Any],
                "account_data": [
                    "types": ["m.tag", "m.fully_read", "m.marked_unread"]
                ] as [String: Any]
            ] as [String: Any],
            "account_data": [
                "types": ["m.direct", "au.dominicrichards.omnia.*"]
            ] as [String: Any],
            "presence": [
                "types": [String]()
            ] as [String: Any]
        ]

        let result = try await send(
            session: apiSession,
            method: "POST",
            url: url,
            accessToken: credentials.accessToken,
            jsonBody: try encodeJSON(filter)
        )
        let json = try parseObject(result.data)
        guard let filterID = json["filter_id"] as? String, !filterID.isEmpty else {
            throw OmniaMatrixError.invalidResponse("filter_id")
        }
        return filterID
    }

    nonisolated static func sync(
        credentials: OmniaCredentials,
        since: String?,
        filterID: String?,
        timeoutMs: Int = 30000
    ) async throws -> MatrixSyncResponse {
        let base = try normalizedBase(credentials.homeserverURL)
        var query: [(String, String)] = []
        // The initial sync must answer immediately.
        let hasSince = (since?.isEmpty == false)
        query.append(("timeout", String(hasSince ? max(0, timeoutMs) : 0)))
        if let since, !since.isEmpty {
            query.append(("since", since))
        }
        if let filterID, !filterID.isEmpty {
            query.append(("filter", filterID))
        }
        query.append(("set_presence", "offline"))

        let url = try makeURL(base, path: "/_matrix/client/v3/sync", query: query)
        let result = try await send(
            session: syncSession,
            method: "GET",
            url: url,
            accessToken: credentials.accessToken
        )
        return try parseSync(result.data)
    }

    // MARK: Account data

    /// Returns `nil` when the event doesn't exist (404).
    nonisolated static func fetchAccountData(
        credentials: OmniaCredentials,
        type: String
    ) async throws -> [String: SendableJSONValue]? {
        let base = try normalizedBase(credentials.homeserverURL)
        let path = "/_matrix/client/v3/user/\(encodePathSegment(credentials.userID))/account_data/\(encodePathSegment(type))"
        let url = try makeURL(base, path: path)
        let result = try await send(
            session: apiSession,
            method: "GET",
            url: url,
            accessToken: credentials.accessToken,
            acceptStatuses: [404]
        )
        if result.status == 404 { return nil }
        let json = try parseObject(result.data)
        return json.mapValues { value in SendableJSONValue.from(value) }
    }

    nonisolated static func putAccountData(
        credentials: OmniaCredentials,
        type: String,
        content: [String: SendableJSONValue]
    ) async throws {
        let base = try normalizedBase(credentials.homeserverURL)
        let path = "/_matrix/client/v3/user/\(encodePathSegment(credentials.userID))/account_data/\(encodePathSegment(type))"
        let url = try makeURL(base, path: path)
        let body = try encodeJSON(content.mapValues { value in value.toFoundation() })
        _ = try await send(
            session: apiSession,
            method: "PUT",
            url: url,
            accessToken: credentials.accessToken,
            jsonBody: body
        )
    }

    // MARK: Sending

    nonisolated static func sendTextMessage(
        credentials: OmniaCredentials,
        roomID: String,
        body: String,
        txnID: String
    ) async throws -> String {
        try await putRoomEvent(
            credentials: credentials,
            roomID: roomID,
            eventType: "m.room.message",
            txnID: txnID,
            content: ["msgtype": "m.text", "body": body]
        )
    }

    nonisolated static func sendReaction(
        credentials: OmniaCredentials,
        roomID: String,
        targetEventID: String,
        emoji: String,
        txnID: String
    ) async throws -> String {
        let content: [String: Any] = [
            "m.relates_to": [
                "rel_type": "m.annotation",
                "event_id": targetEventID,
                "key": emoji
            ] as [String: Any]
        ]
        return try await putRoomEvent(
            credentials: credentials,
            roomID: roomID,
            eventType: "m.reaction",
            txnID: txnID,
            content: content
        )
    }

    nonisolated static func redactEvent(
        credentials: OmniaCredentials,
        roomID: String,
        eventID: String,
        txnID: String
    ) async throws {
        let base = try normalizedBase(credentials.homeserverURL)
        let path = "/_matrix/client/v3/rooms/\(encodePathSegment(roomID))/redact/\(encodePathSegment(eventID))/\(encodePathSegment(txnID))"
        let url = try makeURL(base, path: path)
        _ = try await send(
            session: apiSession,
            method: "PUT",
            url: url,
            accessToken: credentials.accessToken,
            jsonBody: try encodeJSON([:])
        )
    }

    /// Sets the fully-read marker and read receipt when `eventID` is present, and always clears `m.marked_unread`.
    nonisolated static func markAsRead(
        credentials: OmniaCredentials,
        roomID: String,
        eventID: String?
    ) async throws {
        let base = try normalizedBase(credentials.homeserverURL)
        let encodedRoom = encodePathSegment(roomID)

        if let eventID, !eventID.isEmpty {
            let markersURL = try makeURL(base, path: "/_matrix/client/v3/rooms/\(encodedRoom)/read_markers")
            _ = try await send(
                session: apiSession,
                method: "POST",
                url: markersURL,
                accessToken: credentials.accessToken,
                jsonBody: try encodeJSON(["m.fully_read": eventID, "m.read": eventID])
            )
        }

        // Room account data lives under /user/{userId}/rooms/{roomId}/account_data/{type}.
        let unreadPath = "/_matrix/client/v3/user/\(encodePathSegment(credentials.userID))/rooms/\(encodedRoom)/account_data/m.marked_unread"
        let unreadURL = try makeURL(base, path: unreadPath)
        _ = try await send(
            session: apiSession,
            method: "PUT",
            url: unreadURL,
            accessToken: credentials.accessToken,
            jsonBody: try encodeJSON(["unread": false])
        )
    }

    /// Best-effort typing notification.
    nonisolated static func setTyping(
        credentials: OmniaCredentials,
        roomID: String,
        typing: Bool,
        timeoutMs: Int = 15000
    ) async {
        guard let base = try? normalizedBase(credentials.homeserverURL) else { return }
        let path = "/_matrix/client/v3/rooms/\(encodePathSegment(roomID))/typing/\(encodePathSegment(credentials.userID))"
        guard let url = try? makeURL(base, path: path) else { return }
        var body: [String: Any] = ["typing": typing]
        if typing { body["timeout"] = max(1000, timeoutMs) }
        guard let data = try? encodeJSON(body) else { return }
        _ = try? await send(
            session: apiSession,
            method: "PUT",
            url: url,
            accessToken: credentials.accessToken,
            jsonBody: data
        )
    }

    /// Newest-first (`dir=b`), as returned by the server.
    nonisolated static func fetchRecentMessages(
        credentials: OmniaCredentials,
        roomID: String,
        limit: Int = 20
    ) async throws -> [MatrixRawEvent] {
        let base = try normalizedBase(credentials.homeserverURL)
        let path = "/_matrix/client/v3/rooms/\(encodePathSegment(roomID))/messages"
        let url = try makeURL(
            base,
            path: path,
            query: [("dir", "b"), ("limit", String(min(max(limit, 1), 100)))]
        )
        let result = try await send(
            session: apiSession,
            method: "GET",
            url: url,
            accessToken: credentials.accessToken
        )
        let json = try parseObject(result.data)
        return parseEvents(json["chunk"])
    }

    // MARK: Media

    nonisolated static func mimeType(for fileURL: URL) -> String {
        let ext = fileURL.pathExtension
        if !ext.isEmpty, let detected = UTType(filenameExtension: ext)?.preferredMIMEType {
            return detected
        }
        return "application/octet-stream"
    }

    nonisolated static func msgtype(forMIME mime: String) -> String {
        if mime.hasPrefix("image/") { return "m.image" }
        if mime.hasPrefix("video/") { return "m.video" }
        if mime.hasPrefix("audio/") { return "m.audio" }
        return "m.file"
    }

    nonisolated static func uploadAndSendFile(
        credentials: OmniaCredentials,
        roomID: String,
        fileURL: URL,
        txnID: String = UUID().uuidString
    ) async throws -> String {
        let base = try normalizedBase(credentials.homeserverURL)

        let didAccess = fileURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { fileURL.stopAccessingSecurityScopedResource() }
        }

        guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else {
            throw OmniaMatrixError.network("Can't read the file")
        }
        guard size <= maxUploadBytes else { throw OmniaMatrixError.fileTooLarge }

        let fileName = fileURL.lastPathComponent
        let mime = mimeType(for: fileURL)

        let uploadURL = try makeURL(
            base,
            path: "/_matrix/media/v3/upload",
            query: [("filename", fileName)]
        )
        let uploadResult = try await send(
            session: uploadSession,
            method: "POST",
            url: uploadURL,
            accessToken: credentials.accessToken,
            contentType: mime,
            uploadFile: fileURL
        )
        let uploadJSON = try parseObject(uploadResult.data)
        guard let contentURI = uploadJSON["content_uri"] as? String, contentURI.hasPrefix("mxc://") else {
            throw OmniaMatrixError.invalidResponse("content_uri")
        }

        let content: [String: Any] = [
            "msgtype": msgtype(forMIME: mime),
            "body": fileName,
            "filename": fileName,
            "url": contentURI,
            "info": ["mimetype": mime, "size": size] as [String: Any]
        ]
        return try await putRoomEvent(
            credentials: credentials,
            roomID: roomID,
            eventType: "m.room.message",
            txnID: txnID,
            content: content
        )
    }

    /// Fetches a thumbnail (`crop` for square avatars, `scale` for media previews).
    /// Tries authenticated media (v1) first, then legacy v3.
    nonisolated static func fetchThumbnailData(
        credentials: OmniaCredentials,
        mxcURL: String,
        width: Int = 64,
        height: Int = 64,
        method: String = "crop"
    ) async -> Data? {
        guard let (server, mediaID) = parseMXC(mxcURL),
              let base = try? normalizedBase(credentials.homeserverURL) else { return nil }

        let query: [(String, String)] = [
            ("width", String(min(max(width, 1), 1024))),
            ("height", String(min(max(height, 1), 1024))),
            ("method", method)
        ]
        let suffix = "\(encodePathSegment(server))/\(encodePathSegment(mediaID))"
        let paths = [
            "/_matrix/client/v1/media/thumbnail/\(suffix)",
            "/_matrix/media/v3/thumbnail/\(suffix)"
        ]

        for path in paths {
            guard let url = try? makeURL(base, path: path, query: query) else { continue }
            if let result = try? await send(
                session: apiSession,
                method: "GET",
                url: url,
                accessToken: credentials.accessToken,
                accept: "*/*"
            ), !result.data.isEmpty {
                return result.data
            }
        }
        return nil
    }

    // MARK: omnia device relay

    /// Returns `nil` once the item expired or belongs to another user (404).
    nonisolated static func fetchRelayItem(
        credentials: OmniaCredentials,
        id: String
    ) async throws -> [String: SendableJSONValue]? {
        let base = try normalizedBase(credentials.homeserverURL)
        let url = try makeURL(base, path: "/_omnia/provision/relay/\(encodePathSegment(id))")
        let result = try await send(
            session: apiSession,
            method: "GET",
            url: url,
            accessToken: credentials.accessToken,
            acceptStatuses: [404]
        )
        if result.status == 404 { return nil }
        let json = try parseObject(result.data)
        return json.mapValues { value in SendableJSONValue.from(value) }
    }

    // MARK: - Private: room events

    private nonisolated static func putRoomEvent(
        credentials: OmniaCredentials,
        roomID: String,
        eventType: String,
        txnID: String,
        content: [String: Any]
    ) async throws -> String {
        let base = try normalizedBase(credentials.homeserverURL)
        let path = "/_matrix/client/v3/rooms/\(encodePathSegment(roomID))/send/\(encodePathSegment(eventType))/\(encodePathSegment(txnID))"
        let url = try makeURL(base, path: path)
        let result = try await send(
            session: apiSession,
            method: "PUT",
            url: url,
            accessToken: credentials.accessToken,
            jsonBody: try encodeJSON(content)
        )
        let json = try parseObject(result.data)
        guard let eventID = json["event_id"] as? String, !eventID.isEmpty else {
            throw OmniaMatrixError.invalidResponse("event_id")
        }
        return eventID
    }

    // MARK: - Private: HTTP

    private nonisolated static func send(
        session: URLSession,
        method: String,
        url: URL,
        accessToken: String?,
        jsonBody: Data? = nil,
        contentType: String? = nil,
        uploadFile: URL? = nil,
        accept: String = "application/json",
        acceptStatuses: Set<Int> = []
    ) async throws -> (data: Data, status: Int) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let accessToken, !accessToken.isEmpty {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        } else if jsonBody != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let jsonBody, uploadFile == nil {
            request.httpBody = jsonBody
        }

        do {
            let pair: (Data, URLResponse)
            if let uploadFile {
                pair = try await session.upload(for: request, fromFile: uploadFile)
            } else {
                pair = try await session.data(for: request)
            }
            let data = pair.0
            let response = pair.1

            guard let http = response as? HTTPURLResponse else {
                throw OmniaMatrixError.invalidResponse("No HTTP response")
            }
            let status = http.statusCode
            if (200...299).contains(status) || acceptStatuses.contains(status) {
                return (data, status)
            }

            let detail = matrixErrorDetail(data)
            switch status {
            case 401:
                throw OmniaMatrixError.unauthorized
            case 403:
                throw OmniaMatrixError.forbidden(detail)
            default:
                throw OmniaMatrixError.httpStatus(status, detail)
            }
        } catch let error as OmniaMatrixError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw OmniaMatrixError.network(error.localizedDescription)
        }
    }

    /// The homeserver's own `error` text (never the request body), trimmed.
    private nonisolated static func matrixErrorDetail(_ data: Data) -> String {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return "" }
        let message = (json["error"] as? String) ?? (json["errcode"] as? String) ?? ""
        return String(message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
    }

    private nonisolated static func parseObject(_ data: Data) throws -> [String: Any] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw OmniaMatrixError.invalidResponse("Expected a JSON object")
        }
        return json
    }

    private nonisolated static func encodeJSON(_ object: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else {
            throw OmniaMatrixError.invalidResponse("Could not encode request")
        }
        return data
    }

    // MARK: - Private: URLs

    /// Trims, drops trailing slashes, defaults to https, and validates the scheme and host.
    nonisolated static func normalizedBase(_ raw: String) throws -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        guard !value.isEmpty else { throw OmniaMatrixError.invalidURL }
        if !value.contains("://") { value = "https://" + value }
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw OmniaMatrixError.invalidURL
        }
        return value
    }

    /// `path` must already have its segments encoded with `encodePathSegment`.
    private nonisolated static func makeURL(
        _ base: String,
        path: String,
        query: [(String, String)] = []
    ) throws -> URL {
        var string = base + path
        if !query.isEmpty {
            let pairs = query.map { pair in
                "\(encodeQueryComponent(pair.0))=\(encodeQueryComponent(pair.1))"
            }
            string += "?" + pairs.joined(separator: "&")
        }
        guard let url = URL(string: string) else { throw OmniaMatrixError.invalidURL }
        return url
    }

    /// RFC 3986 unreserved characters only: everything else (`!`, `:`, `$`, `/`, `@`, `#`, `?`, `+`, ...) is escaped.
    private nonisolated static let unreservedCharacters: CharacterSet = {
        CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    }()

    nonisolated static func encodePathSegment(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedCharacters) ?? ""
    }

    private nonisolated static func encodeQueryComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedCharacters) ?? ""
    }

    private nonisolated static func parseMXC(_ mxc: String) -> (server: String, mediaID: String)? {
        guard mxc.hasPrefix("mxc://") else { return nil }
        let rest = mxc.dropFirst("mxc://".count)
        let parts = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, !parts[1].contains("/") else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    // MARK: - Private: sync parsing

    private nonisolated static func parseSync(_ data: Data) throws -> MatrixSyncResponse {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let nextBatch = root["next_batch"] as? String else {
            throw OmniaMatrixError.invalidResponse("sync")
        }

        let rooms = root["rooms"] as? [String: Any]
        let join = rooms?["join"] as? [String: Any] ?? [:]
        let leave = rooms?["leave"] as? [String: Any] ?? [:]

        var joined: [MatrixJoinedRoomSync] = []
        joined.reserveCapacity(join.count)
        for (roomID, value) in join {
            guard let room = value as? [String: Any] else { continue }
            let timeline = room["timeline"] as? [String: Any]
            let unread = room["unread_notifications"] as? [String: Any]
            let summary = room["summary"] as? [String: Any]

            let heroes = (summary?["m.heroes"] as? [Any])?.compactMap { $0 as? String } ?? []

            joined.append(
                MatrixJoinedRoomSync(
                    roomID: roomID,
                    stateEvents: parseEvents((room["state"] as? [String: Any])?["events"]),
                    timelineEvents: parseEvents(timeline?["events"]),
                    prevBatch: timeline?["prev_batch"] as? String,
                    ephemeralEvents: parseEvents((room["ephemeral"] as? [String: Any])?["events"]),
                    accountDataEvents: parseEvents((room["account_data"] as? [String: Any])?["events"]),
                    notificationCount: intValue(unread?["notification_count"]),
                    highlightCount: intValue(unread?["highlight_count"]),
                    heroes: heroes,
                    joinedMemberCount: intValue(summary?["m.joined_member_count"]),
                    invitedMemberCount: intValue(summary?["m.invited_member_count"])
                )
            )
        }

        return MatrixSyncResponse(
            nextBatch: nextBatch,
            joinedRooms: joined,
            leftRoomIDs: Array(leave.keys),
            globalAccountData: parseEvents((root["account_data"] as? [String: Any])?["events"]),
            toDeviceEvents: parseEvents((root["to_device"] as? [String: Any])?["events"])
        )
    }

    private nonisolated static func intValue(_ any: Any?) -> Int? {
        guard let any, let value = SendableJSONValue.from(any).int64Value else { return nil }
        return Int(clamping: value)
    }

    private nonisolated static func parseEvents(_ any: Any?) -> [MatrixRawEvent] {
        guard let array = any as? [Any] else { return [] }
        return array.compactMap { element in parseEvent(element) }
    }

    private nonisolated static func parseEvent(_ any: Any) -> MatrixRawEvent? {
        guard let dict = any as? [String: Any], let type = dict["type"] as? String else { return nil }

        let rawContent = dict["content"] as? [String: Any] ?? [:]
        let content = rawContent.mapValues { value in SendableJSONValue.from(value) }

        // `redacts` is top-level up to room v10, and inside `content` from v11.
        let redacts = (dict["redacts"] as? String) ?? (rawContent["redacts"] as? String)

        let timestamp: Int64? = dict["origin_server_ts"].flatMap { value in
            SendableJSONValue.from(value).int64Value
        }

        let unsigned = dict["unsigned"] as? [String: Any]
        let transactionID = unsigned?["transaction_id"] as? String

        return MatrixRawEvent(
            eventID: dict["event_id"] as? String,
            type: type,
            sender: dict["sender"] as? String,
            stateKey: dict["state_key"] as? String,
            originServerTs: timestamp,
            redacts: redacts,
            transactionID: transactionID,
            content: content
        )
    }
}

// MARK: - Account data parser

/// Parses omnia's `au.dominicrichards.omnia.*` global account data (spec version 1,
/// `omnia-server/docs/ACCOUNT_DATA.md`) into `OmniaAccountDataState`.
///
/// Every event replaces the whole value of its type (the spec has no merging), and parsing is
/// lenient: a malformed event reads as empty and a malformed entry is skipped.
///
/// Expected `OmniaAccountDataState` members (settable):
///   roomMap: [String: OmniaRoomMapEntry]            // rooms
///   hiddenRoomIDs: Set<String>                      // hidden
///   hiddenFolderIDs: Set<String>                    // hidden
///   folders: [OmniaFolder]                          // folders
///   archivedRooms: [String: Int64]                  // archived (room -> archived-at ms)
///   mergedChats: [[String]]                         // merged_chats (first room = main room)
///   chatOverrides: [String: OmniaChatOverride]      // chat_overrides
///   mutedUntil: [String: Int64]                     // muted_until (room -> end ms)
///   networkNotifications: [String: String]          // network_notifications ("mentions" | "off")
///   favouriteReactions: [String]                    // reactions
///   reminders: [String: OmniaReminder]              // reminders
///   noteToSelfRoomID: String?, noteToSelfSetUp: Bool        // note_to_self
///   bridgeIssues: [OmniaBridgeIssue], statusCheckedAt: Int64?   // status
///   appearanceAccent / appearanceMyBubble / appearanceOtherBubble /
///   appearanceDarkBackground / appearanceLightBackground: String?   // "#AARRGGBB"
///   appearanceShowMessageTimes: Bool, appearanceMode: String?, appearanceChangedAt: Int64
enum OmniaAccountDataParser {
    nonisolated static let typePrefix = "au.dominicrichards.omnia."

    nonisolated static let defaultFavouriteReactions = ["👍", "❤️", "😂", "😮", "😢", "🙏"]

    nonisolated static func apply(events: [MatrixRawEvent], to state: inout OmniaAccountDataState) {
        for event in events {
            apply(event: event, to: &state)
        }
    }

    nonisolated static func apply(event: MatrixRawEvent, to state: inout OmniaAccountDataState) {
        guard event.type.hasPrefix(typePrefix) else { return }
        let content = event.content
        let name = String(event.type.dropFirst(typePrefix.count))

        switch name {
        case "rooms":
            state.roomMap = parseRoomMap(content)
        case "hidden":
            state.hiddenRoomIDs = Set(stringList(content["rooms"]))
            state.hiddenFolderIDs = Set(stringList(content["folders"]))
        case "folders":
            state.folders = parseFolders(content)
        case "archived":
            state.archivedRooms = parseRoomTimestamps(content)
        case "merged_chats":
            state.mergedChats = parseMergedChats(content)
        case "chat_overrides":
            state.chatOverrides = parseChatOverrides(content)
        case "muted_until":
            state.mutedUntil = parseRoomTimestamps(content)
        case "network_notifications":
            state.networkNotifications = parseNetworkNotifications(content)
        case "reactions":
            if let favourites = content["favourites"]?.arrayValue {
                state.favouriteReactions = favourites.compactMap { $0.stringValue }
            } else {
                state.favouriteReactions = defaultFavouriteReactions
            }
        case "reminders":
            state.reminders = parseReminders(content)
        case "note_to_self":
            state.noteToSelfRoomID = nonBlank(content["room"]?.stringValue)
            state.noteToSelfSetUp = content["set_up"]?.boolValue ?? false
        case "status":
            parseStatus(content, into: &state)
        case "appearance":
            state.appearanceAccent = argbHex(content["accent"])
            state.appearanceMyBubble = argbHex(content["my_bubble"])
            state.appearanceOtherBubble = argbHex(content["other_bubble"])
            state.appearanceDarkBackground = argbHex(content["dark_background"])
            state.appearanceLightBackground = argbHex(content["light_background"])
            state.appearanceShowMessageTimes = content["show_message_times"]?.boolValue ?? false
            state.appearanceMode = parseAppearanceMode(content["mode"])
            state.appearanceChangedAt = content["changed_at"]?.int64Value ?? 0
        default:
            break
        }
    }

    // MARK: Per-type parsing

    private nonisolated static func parseRoomMap(_ content: [String: SendableJSONValue]) -> [String: OmniaRoomMapEntry] {
        guard let rooms = content["rooms"]?.objectValue else { return [:] }
        var result: [String: OmniaRoomMapEntry] = [:]
        for (roomID, value) in rooms {
            guard let entry = value.objectValue else { continue }
            result[roomID] = OmniaRoomMapEntry(
                network: nonBlank(entry["n"]?.stringValue),
                lastMessageAt: entry["t"]?.int64Value
            )
        }
        return result
    }

    private nonisolated static func parseFolders(_ content: [String: SendableJSONValue]) -> [OmniaFolder] {
        guard let items = content["folders"]?.arrayValue else { return [] }
        var result: [OmniaFolder] = []
        var seenIDs = Set<String>()
        var seenRooms = Set<String>()
        for item in items {
            guard let object = item.objectValue,
                  let id = nonBlank(object["id"]?.stringValue),
                  seenIDs.insert(id).inserted else { continue }
            // A room belongs to at most one folder: later copies are dropped.
            var rooms: [String] = []
            for roomID in stringList(object["rooms"]) where seenRooms.insert(roomID).inserted {
                rooms.append(roomID)
            }
            result.append(
                OmniaFolder(
                    id: id,
                    name: object["name"]?.stringValue ?? "",
                    roomIDs: rooms,
                    muted: object["muted"]?.boolValue ?? false,
                    pinned: object["pinned"]?.boolValue ?? false
                )
            )
        }
        return result
    }

    /// `{"rooms": {"<roomID>": <ms>}}` (archived, muted_until).
    private nonisolated static func parseRoomTimestamps(_ content: [String: SendableJSONValue]) -> [String: Int64] {
        guard let rooms = content["rooms"]?.objectValue else { return [:] }
        var result: [String: Int64] = [:]
        for (roomID, value) in rooms {
            if let timestamp = value.int64Value {
                result[roomID] = timestamp
            }
        }
        return result
    }

    private nonisolated static func parseMergedChats(_ content: [String: SendableJSONValue]) -> [[String]] {
        guard let chats = content["chats"]?.arrayValue else { return [] }
        var result: [[String]] = []
        var seenRooms = Set<String>()
        for chat in chats {
            guard let object = chat.objectValue else { continue }
            // A chat needs at least two distinct rooms; a room belongs to at most one chat.
            var rooms: [String] = []
            for roomID in stringList(object["rooms"]) where seenRooms.insert(roomID).inserted {
                rooms.append(roomID)
            }
            if rooms.count >= 2 {
                result.append(rooms)
            }
        }
        return result
    }

    private nonisolated static func parseChatOverrides(_ content: [String: SendableJSONValue]) -> [String: OmniaChatOverride] {
        guard let rooms = content["rooms"]?.objectValue else { return [:] }
        var result: [String: OmniaChatOverride] = [:]
        for (roomID, value) in rooms {
            guard let entry = value.objectValue else { continue }
            let name = textValue(entry["name"])
            let avatar = textValue(entry["avatar"])
            // An entry with neither is dropped.
            if name == nil && avatar == nil { continue }
            result[roomID] = OmniaChatOverride(name: name, avatar: avatar)
        }
        return result
    }

    private nonisolated static func parseNetworkNotifications(_ content: [String: SendableJSONValue]) -> [String: String] {
        guard let networks = content["networks"]?.objectValue else { return [:] }
        var result: [String: String] = [:]
        for (network, value) in networks {
            // "all" (and anything unknown) means the same as a missing key.
            guard let level = value.stringValue?.lowercased(),
                  level == "mentions" || level == "off" else { continue }
            result[network] = level
        }
        return result
    }

    private nonisolated static func parseReminders(_ content: [String: SendableJSONValue]) -> [String: OmniaReminder] {
        guard let reminders = content["reminders"]?.objectValue else { return [:] }
        var result: [String: OmniaReminder] = [:]
        for (roomID, value) in reminders {
            guard let entry = value.objectValue, let at = entry["at"]?.int64Value else { continue }
            result[roomID] = OmniaReminder(
                roomID: roomID,
                at: at,
                name: textValue(entry["name"]),
                snoozedAt: entry["snoozed_at"]?.int64Value,
                returned: entry["returned"]?.boolValue ?? false
            )
        }
        return result
    }

    private nonisolated static func parseStatus(
        _ content: [String: SendableJSONValue],
        into state: inout OmniaAccountDataState
    ) {
        let bridges = content["bridges"]?.objectValue ?? [:]
        let networks = content["networks"]?.objectValue ?? [:]
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        // Reconnecting-but-working states still need the phone for these bridge error codes.
        let phoneCodes: Set<String> = ["wa-phone-offline", "gm-phone-not-responding", "gm-not-default-sms-app"]

        var issues: [OmniaBridgeIssue] = []

        // The bridge service itself being down outranks the network's own state.
        var bridgeDown = Set<String>()
        for (bridge, value) in bridges {
            if value.objectValue?["up"]?.boolValue == false {
                bridgeDown.insert(bridge)
                issues.append(OmniaBridgeIssue(network: bridge, state: "BRIDGE_DOWN", message: nil, needsPhone: false))
            }
        }

        for (network, value) in networks where !bridgeDown.contains(network) {
            guard let entry = value.objectValue else { continue }
            var stateName = (entry["state"]?.stringValue ?? "").uppercased()
            let message = nonBlank(entry["message"]?.stringValue)

            // UNKNOWN_ERROR is shown as TRANSIENT_DISCONNECT for its first 10 minutes.
            if stateName == "UNKNOWN_ERROR",
               let since = entry["since"]?.int64Value,
               nowMs - since < 10 * 60 * 1000 {
                stateName = "TRANSIENT_DISCONNECT"
            }

            switch stateName {
            case "NO_LOGIN", "CONNECTED", "BACKFILLING":
                continue
            case "TRANSIENT_DISCONNECT", "CONNECTING", "BAD_CREDENTIALS", "LOGGED_OUT", "UNKNOWN_ERROR":
                issues.append(
                    OmniaBridgeIssue(network: network, state: stateName, message: message, needsPhone: false)
                )
            default:
                // Any other state counts as unknown.
                issues.append(
                    OmniaBridgeIssue(
                        network: network,
                        state: stateName.isEmpty ? "UNKNOWN" : stateName,
                        message: message,
                        needsPhone: false
                    )
                )
            }
        }

        // A working login that needs the phone soon (connected or reconnecting).
        for (network, value) in networks where !bridgeDown.contains(network) {
            guard let entry = value.objectValue,
                  let code = entry["error"]?.stringValue, phoneCodes.contains(code) else { continue }
            let stateName = (entry["state"]?.stringValue ?? "").uppercased()
            guard stateName == "CONNECTED" || stateName == "BACKFILLING"
                    || stateName == "TRANSIENT_DISCONNECT" || stateName == "CONNECTING" else { continue }
            issues.removeAll { $0.network == network }
            issues.append(
                OmniaBridgeIssue(
                    network: network,
                    state: stateName,
                    message: nonBlank(entry["message"]?.stringValue),
                    needsPhone: true
                )
            )
        }

        state.bridgeIssues = issues.sorted { $0.network < $1.network }
        state.statusCheckedAt = content["checked"]?.int64Value
    }

    private nonisolated static func parseAppearanceMode(_ value: SendableJSONValue?) -> String? {
        guard let mode = value?.stringValue?.lowercased() else { return nil }
        return (mode == "system" || mode == "light" || mode == "dark") ? mode : nil
    }

    // MARK: Helpers

    /// Strings of a JSON array; non-strings are skipped.
    private nonisolated static func stringList(_ value: SendableJSONValue?) -> [String] {
        guard let array = value?.arrayValue else { return [] }
        return array.compactMap { $0.stringValue }
    }

    private nonisolated static func nonBlank(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    /// A string, or a number read as its text (as omnia-android does). Blank counts as missing.
    private nonisolated static func textValue(_ value: SendableJSONValue?) -> String? {
        switch value {
        case .string(let string)?:
            return nonBlank(string)
        case .int(let number)?:
            return String(number)
        case .double(let number)?:
            if let whole = SendableJSONValue.double(number).int64Value { return String(whole) }
            return number.isFinite ? String(number) : nil
        default:
            return nil
        }
    }

    /// `#AARRGGBB` (8 hex digits), uppercased. Invalid means omnia's default.
    private nonisolated static func argbHex(_ value: SendableJSONValue?) -> String? {
        guard let raw = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.count == 9, raw.hasPrefix("#"),
              raw.dropFirst().allSatisfy({ $0.isHexDigit }) else { return nil }
        return raw.uppercased()
    }
}
