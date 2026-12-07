//
//  OrviosModels.swift
//  boringNotch
//
//  Wire contract and pure presentation helpers for integrating with orvios.
//

import Foundation

enum OrviosBridgeConstants {
    static let schemaVersion = 1
    static let orviosBundleIdentifier = "com.orvoss.orvios"

    static let stateUpdatedNotification = "com.orvoss.orvios.bridge.stateUpdated"
    static let hudEventNotification = "com.orvoss.orvios.bridge.hudEvent"
    static let commandNotification = "com.orvoss.orvios.bridge.command"

    static let applicationSupportFolderName = "orvios"
    static let snapshotFilename = "boring-notch-bridge.json"

    static let batteryPresetLimits: [Int] = [60, 70, 80, 90, 100]
    static let minBatteryLimitPercent = 50
    static let maxBatteryLimitPercent = 100

    static func defaultSnapshotURL(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent(applicationSupportFolderName, isDirectory: true)
            .appendingPathComponent(snapshotFilename, isDirectory: false)
    }
}

enum OrviosBridgeHealth: String, Codable, Equatable, Sendable {
    case active
    case disabled
    case needsPermission
    case error

    var needsAttention: Bool {
        self == .needsPermission || self == .error
    }
}

enum OrviosBridgeBatteryPhase: String, Codable, Equatable, Sendable {
    case unavailable
    case disabled
    case topUpOverride
    case holdingAtLimit
    case chargingToLimit
    case onBattery
}

enum OrviosBridgeHUDAccent: String, Codable, Equatable, Sendable {
    case accent
    case green
    case blue
    case orange
    case gray
}

struct OrviosBridgeUtilitySummary: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    var shortName: String
    var symbolName: String
    var isEnabled: Bool
    var health: OrviosBridgeHealth
    var healthLabel: String
    var statusText: String?
    var badgeText: String?
    var directActionLabel: String?
    var canToggle: Bool
    var isBusy: Bool
}

struct OrviosBridgeBatteryState: Codable, Equatable, Sendable {
    var hasBattery: Bool
    var isEnabled: Bool
    var levelPercent: Int
    var limitPercent: Int
    var resumeThresholdPercent: Int
    var isPluggedIn: Bool
    var isCharging: Bool
    var isTopUpActive: Bool
    var isHelperInstalled: Bool
    var helperNeedsUpdate: Bool
    var isBusyWithHelper: Bool
    var isFirmwareBlocked: Bool
    var enforcesHardwareTarget: Bool
    var backendDisplayName: String?
    var phase: OrviosBridgeBatteryPhase
    var statusLine: String
    var lastErrorMessage: String?

    var isReadyToControl: Bool {
        hasBattery && isHelperInstalled && !helperNeedsUpdate && !isFirmwareBlocked
    }

    var shortStatusBadge: String {
        guard hasBattery else { return "Unavailable" }
        guard isEnabled else { return "Off" }
        if isFirmwareBlocked { return "Blocked" }
        if !isHelperInstalled { return "Setup needed" }
        if helperNeedsUpdate { return "Update helper" }
        switch phase {
        case .holdingAtLimit:
            return "Holding \(limitPercent)%"
        case .topUpOverride:
            return "Top up 100%"
        case .chargingToLimit:
            return "Limit \(limitPercent)%"
        case .onBattery:
            return "Limit \(limitPercent)%"
        case .disabled:
            return "Off"
        case .unavailable:
            return "Unavailable"
        }
    }

    /// Optional closed-notch battery alert status text override when orvios is actively managing charge limits.
    func closedNotchBatteryStatusOverride(isPluggedIn: Bool, isCharging: Bool) -> String? {
        guard hasBattery, isEnabled, isPluggedIn, !isFirmwareBlocked, isHelperInstalled else {
            return nil
        }
        switch phase {
        case .holdingAtLimit:
            return "Holding at \(limitPercent)%"
        case .topUpOverride:
            return "Topping up to 100%"
        case .chargingToLimit:
            return isCharging ? "Charging to \(limitPercent)%" : "Holding at \(limitPercent)%"
        case .onBattery, .disabled, .unavailable:
            return nil
        }
    }
}

struct OrviosBridgeSpeedtestState: Codable, Equatable, Sendable {
    var isEnabled: Bool
    var isRunning: Bool
    var progress: Double?
    var currentSpeedText: String?
    var lastSpeedText: String?
    var lastLatencyMs: Double?
    var statusLine: String
}

struct OrviosBridgeSnapshot: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var pid: Int32
    var isRunning: Bool
    var updatedAt: Date
    var appVersion: String
    var needsAttention: Bool
    var activeUtilitiesCount: Int
    var hasUpdate: Bool
    var updateShortSha: String?
    var utilities: [OrviosBridgeUtilitySummary]
    var batteryLimit: OrviosBridgeBatteryState?
    var speedtest: OrviosBridgeSpeedtestState?
}

struct OrviosBridgeCommand: Codable, Equatable, Sendable {
    enum Action: String, Codable, Equatable, Sendable {
        case requestSync
        case toggleUtility
        case setUtilityEnabled
        case performDirectAction
        case batterySetLimit
        case batteryToggleTopUp
        case batteryInstallHelper
        case openUtilityBar
        case openSettings
        case installUpdate
    }

    var schemaVersion: Int
    var action: Action
    var utilityID: String?
    var enabled: Bool?
    var limitPercent: Int?

    init(
        schemaVersion: Int = OrviosBridgeConstants.schemaVersion,
        action: Action,
        utilityID: String? = nil,
        enabled: Bool? = nil,
        limitPercent: Int? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.action = action
        self.utilityID = utilityID
        self.enabled = enabled
        self.limitPercent = limitPercent
    }
}

struct OrviosBridgeHUDEvent: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var utilityID: String
    var title: String
    var subtitle: String
    var symbolName: String
    var accent: OrviosBridgeHUDAccent
    var duration: TimeInterval
}

enum OrviosBridgeCodec {
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    static func encodeToString<T: Encodable>(_ value: T) throws -> String {
        let data = try makeEncoder().encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try makeDecoder().decode(type, from: data)
    }

    static func decode<T: Decodable>(_ type: T.Type, from string: String) throws -> T {
        guard let data = string.data(using: .utf8) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: [], debugDescription: "Invalid UTF-8 string")
            )
        }
        return try decode(type, from: data)
    }
}
