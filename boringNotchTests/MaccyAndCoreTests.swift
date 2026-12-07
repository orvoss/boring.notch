//
//  MaccyAndCoreTests.swift
//  boringNotchTests
//
//  Standalone unit tests for MaccySQLiteReader, MaccyModels, and OmniaVerificationCodes.
//

import Foundation
import SQLite3

@main
struct MaccyAndCoreTestRunner {
    private static var passed = 0
    private static var failed = 0

    static func main() {
        run("MaccySQLiteReader loads text, links, images, files, and pins") {
            try testMaccySQLiteReaderFullSchema()
        }
        run("MaccySQLiteReader supports legacy ZPINNED column") {
            try testMaccySQLiteReaderLegacyPinnedColumn()
        }
        run("MaccySQLiteReader ignores orphaned content rows") {
            try testMaccySQLiteReaderIgnoresOrphans()
        }
        run("MaccySQLiteReader throws notFound for missing file") {
            testMaccyMissingDatabase()
        }
        run("MaccySQLiteReader.resolveDatabaseLocation prefers custom, then newest") {
            try testMaccyDatabaseResolution()
        }
        run("OmniaVerificationCodes extracts valid 2FA codes and rejects promos") {
            try testOmniaVerificationCodes()
        }
        run("OrviosModels decodes snapshots, encodes commands, and formats battery alerts") {
            try testOrviosBridgeModels()
        }

        print("\nSummary: \(passed) passed, \(failed) failed")
        if failed > 0 {
            exit(1)
        }
    }

    private static func run(_ name: String, _ block: () throws -> Void) {
        do {
            try block()
            passed += 1
            print("  ✓ \(name)")
        } catch {
            failed += 1
            fputs("  ✗ \(name): \(error)\n", stderr)
        }
    }

    private struct AssertionFailure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw AssertionFailure(description: message)
        }
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw AssertionFailure(description: msg)
        }
    }

    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maccy-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Tests

    private static func testMaccySQLiteReaderFullSchema() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("Storage.sqlite")

        var db: OpaquePointer?
        try expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK, "Failed to create test SQLite DB")
        guard let db else { return }
        defer { sqlite3_close(db) }

        try exec(db, """
            CREATE TABLE ZHISTORYITEM (
                Z_PK INTEGER PRIMARY KEY,
                ZTITLE VARCHAR,
                ZAPPLICATION VARCHAR,
                ZFIRSTCOPIEDAT TIMESTAMP,
                ZLASTCOPIEDAT TIMESTAMP,
                ZPIN VARCHAR,
                ZNUMBEROFCOPIES INTEGER
            );
            CREATE TABLE ZHISTORYITEMCONTENT (
                Z_PK INTEGER PRIMARY KEY,
                ZITEM INTEGER,
                ZTYPE VARCHAR,
                ZVALUE BLOB
            );
            INSERT INTO ZHISTORYITEM VALUES (1, 'Hello world', 'com.apple.TextEdit', 700000000, 700000100, 'a', 3);
            INSERT INTO ZHISTORYITEM VALUES (2, 'https://github.com/orvoss/boring.notch', 'com.apple.Safari', 700000200, 700000200, NULL, 1);
            INSERT INTO ZHISTORYITEM VALUES (3, 'Screenshot', 'com.apple.screencaptureui', 700000300, 700000300, NULL, 1);
            INSERT INTO ZHISTORYITEM VALUES (4, 'notes.txt', 'com.apple.finder', 700000400, 700000400, NULL, 1);
            INSERT INTO ZHISTORYITEMCONTENT VALUES (10, 1, 'public.utf8-plain-text', CAST('Hello world' AS BLOB));
            INSERT INTO ZHISTORYITEMCONTENT VALUES (11, 2, 'public.utf8-plain-text', CAST('https://github.com/orvoss/boring.notch' AS BLOB));
            INSERT INTO ZHISTORYITEMCONTENT VALUES (12, 3, 'public.png', X'89504E470D0A1A0A');
            INSERT INTO ZHISTORYITEMCONTENT VALUES (13, 4, 'public.file-url', CAST('file:///tmp/notes.txt' AS BLOB));
        """)

        let items = try MaccySQLiteReader.loadItems(from: dbURL, limit: 50)
        try expect(items.count == 4, "Expected 4 items, got \(items.count)")

        // Ordered by ZLASTCOPIEDAT DESC
        try expect(items[0].id == 4 && items[0].kind == .file, "Expected item 4 (.file) first")
        try expect(items[0].fileURLs.first?.lastPathComponent == "notes.txt", "Expected file URL parsed")

        try expect(items[1].id == 3 && items[1].kind == .image, "Expected item 3 (.image) second")
        try expect(items[1].imageData?.count == 8, "Expected PNG header bytes")

        try expect(items[2].id == 2 && items[2].kind == .link, "Expected item 2 (.link) third")
        try expect(items[2].urlString == "https://github.com/orvoss/boring.notch", "Expected link URL")

        try expect(items[3].id == 1 && items[3].kind == .text, "Expected item 1 (.text) fourth")
        try expect(items[3].isPinned, "Expected item 1 to be pinned")
        try expect(items[3].numberOfCopies == 3, "Expected 3 copies")

        try expect(MaccyFilter.pinned.matches(items[3]), "Pinned filter should match item 1")
        try expect(!MaccyFilter.pinned.matches(items[2]), "Pinned filter should not match item 2")
        try expect(MaccyFilter.links.matches(items[2]), "Links filter should match item 2")
        try expect(MaccyFilter.images.matches(items[1]), "Images filter should match item 3")
        try expect(MaccyFilter.files.matches(items[0]), "Files filter should match item 4")
    }

    private static func testMaccySQLiteReaderLegacyPinnedColumn() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("Storage.sqlite")

        var db: OpaquePointer?
        try expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK, "Failed to create legacy DB")
        guard let db else { return }
        defer { sqlite3_close(db) }

        try exec(db, """
            CREATE TABLE ZHISTORYITEM (
                Z_PK INTEGER PRIMARY KEY,
                ZTITLE VARCHAR,
                ZLASTCOPIEDAT TIMESTAMP,
                ZPINNED INTEGER
            );
            CREATE TABLE ZHISTORYITEMCONTENT (
                Z_PK INTEGER PRIMARY KEY,
                ZITEM INTEGER,
                ZTYPE VARCHAR,
                ZVALUE BLOB
            );
            INSERT INTO ZHISTORYITEM VALUES (1, 'Pinned legacy', 700000100, 1);
            INSERT INTO ZHISTORYITEM VALUES (2, 'Unpinned legacy', 700000200, 0);
        """)

        let items = try MaccySQLiteReader.loadItems(from: dbURL)
        try expect(items.count == 2, "Expected 2 items")
        try expect(!items[0].isPinned, "Item 2 should not be pinned")
        try expect(items[1].isPinned, "Item 1 should be pinned")
    }

    private static func testMaccySQLiteReaderIgnoresOrphans() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("Storage.sqlite")

        var db: OpaquePointer?
        try expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK, "Failed to create DB")
        guard let db else { return }
        defer { sqlite3_close(db) }

        try exec(db, """
            CREATE TABLE ZHISTORYITEM (Z_PK INTEGER PRIMARY KEY, ZTITLE VARCHAR, ZLASTCOPIEDAT TIMESTAMP);
            CREATE TABLE ZHISTORYITEMCONTENT (Z_PK INTEGER PRIMARY KEY, ZITEM INTEGER, ZTYPE VARCHAR, ZVALUE BLOB);
            INSERT INTO ZHISTORYITEM VALUES (1, 'Kept', 700000100);
            INSERT INTO ZHISTORYITEMCONTENT VALUES (1, NULL, 'public.utf8-plain-text', CAST('orphan' AS BLOB));
            INSERT INTO ZHISTORYITEMCONTENT VALUES (2, 1, 'public.utf8-plain-text', CAST('Kept body' AS BLOB));
        """)

        let items = try MaccySQLiteReader.loadItems(from: dbURL)
        try expect(items.count == 1, "Expected 1 item")
        try expect(items[0].plainText == "Kept body", "Expected non-orphan content")
    }

    private static func testMaccyMissingDatabase() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("does-not-exist-\(UUID().uuidString).sqlite")
        do {
            _ = try MaccySQLiteReader.loadItems(from: missing)
            failed += 1
            fputs("  ✗ Expected notFound error\n", stderr)
        } catch let err as MaccyDatabaseError {
            if err != .notFound {
                failed += 1
                fputs("  ✗ Expected .notFound, got \(err)\n", stderr)
            }
        } catch {
            failed += 1
            fputs("  ✗ Unexpected error type: \(error)\n", stderr)
        }
    }

    private static func testMaccyDatabaseResolution() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        try expect(MaccySQLiteReader.resolveDatabaseLocation(customPath: nil, homeDirectory: home) == nil, "Should be nil when no DB exists")

        let masURL = MaccySQLiteReader.appStoreDatabaseURL(homeDirectory: home)
        try FileManager.default.createDirectory(at: masURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: masURL)

        let resolvedMAS = MaccySQLiteReader.resolveDatabaseLocation(customPath: nil, homeDirectory: home)
        try expect(resolvedMAS?.source == .appStore, "Expected .appStore source")

        let customURL = home.appendingPathComponent("custom.sqlite")
        try Data().write(to: customURL)
        let resolvedCustom = MaccySQLiteReader.resolveDatabaseLocation(customPath: customURL.path, homeDirectory: home)
        try expect(resolvedCustom?.source == .custom && resolvedCustom?.url.path == customURL.path, "Expected .custom override")
    }

    private static func testOmniaVerificationCodes() throws {
        try expect(OmniaVerificationCodes.code(in: "Your Google verification code is 482910") == "482910", "Expected 482910")
        try expect(OmniaVerificationCodes.code(in: "Login code: 123-456") == "123456", "Expected 123456")
        try expect(OmniaVerificationCodes.code(in: "Use promo code 502026 for 20% off!") == nil, "Promo code should be rejected")
        try expect(OmniaVerificationCodes.code(in: "Just a normal message with 2026 in it") == nil, "Plain year should be rejected")
    }

    private static func testOrviosBridgeModels() throws {
        let battery = OrviosBridgeBatteryState(
            hasBattery: true,
            isEnabled: true,
            levelPercent: 80,
            limitPercent: 80,
            resumeThresholdPercent: 75,
            isPluggedIn: true,
            isCharging: false,
            isTopUpActive: false,
            isHelperInstalled: true,
            helperNeedsUpdate: false,
            isBusyWithHelper: false,
            isFirmwareBlocked: false,
            enforcesHardwareTarget: true,
            backendDisplayName: "macOS PowerUI",
            phase: .holdingAtLimit,
            statusLine: "80% · Holding at 80% on AC",
            lastErrorMessage: nil
        )

        try expect(battery.isReadyToControl, "Expected battery to be ready to control")
        try expect(battery.shortStatusBadge == "Holding 80%", "Expected Holding 80% badge")
        try expect(
            battery.closedNotchBatteryStatusOverride(isPluggedIn: true, isCharging: false) == "Holding at 80%",
            "Expected Holding at 80% closed-notch override"
        )
        try expect(
            battery.closedNotchBatteryStatusOverride(isPluggedIn: false, isCharging: false) == nil,
            "Should not override battery status when unplugged"
        )

        var topUpBattery = battery
        topUpBattery.isTopUpActive = true
        topUpBattery.phase = .topUpOverride
        try expect(topUpBattery.shortStatusBadge == "Top up 100%", "Expected Top up 100% badge")
        try expect(
            topUpBattery.closedNotchBatteryStatusOverride(isPluggedIn: true, isCharging: true) == "Topping up to 100%",
            "Expected Topping up to 100% override"
        )

        let snapshot = OrviosBridgeSnapshot(
            schemaVersion: OrviosBridgeConstants.schemaVersion,
            pid: 9876,
            isRunning: true,
            updatedAt: Date(timeIntervalSince1970: 1_770_000_000),
            appVersion: "0.1.0",
            needsAttention: false,
            activeUtilitiesCount: 3,
            hasUpdate: false,
            updateShortSha: nil,
            utilities: [
                OrviosBridgeUtilitySummary(
                    id: "mouse-fix",
                    name: "Mouse Fix",
                    shortName: "Mouse",
                    symbolName: "computermouse",
                    isEnabled: true,
                    health: .active,
                    healthLabel: "Active",
                    statusText: "Smooth high",
                    badgeText: nil,
                    directActionLabel: nil,
                    canToggle: true,
                    isBusy: false
                )
            ],
            batteryLimit: battery,
            speedtest: nil
        )

        let encoded = try OrviosBridgeCodec.encodeToString(snapshot)
        let decoded = try OrviosBridgeCodec.decode(OrviosBridgeSnapshot.self, from: encoded)
        try expect(decoded == snapshot, "Expected snapshot round-trip equality")

        let command = OrviosBridgeCommand(action: .batterySetLimit, utilityID: "battery-charge-limit", limitPercent: 75)
        let commandJSON = try OrviosBridgeCodec.encodeToString(command)
        let decodedCommand = try OrviosBridgeCodec.decode(OrviosBridgeCommand.self, from: commandJSON)
        try expect(decodedCommand == command, "Expected command round-trip equality")

        let hudEvent = OrviosBridgeHUDEvent(
            id: "evt-1",
            utilityID: "force-click-middle-click",
            title: "Force Click",
            subtitle: "On",
            symbolName: "hand.tap",
            accent: .green,
            duration: 2.0
        )
        let hudJSON = try OrviosBridgeCodec.encodeToString(hudEvent)
        let decodedHUD = try OrviosBridgeCodec.decode(OrviosBridgeHUDEvent.self, from: hudJSON)
        try expect(decodedHUD == hudEvent, "Expected HUD event round-trip equality")
    }
}
