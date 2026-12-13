//
//  ProtonPassTests.swift
//  boringNotchTests
//
//  Unit tests for the Proton Pass module (JSON parser, TOTP generator, search engine,
//  CLI error classification).
//
//  This file works in two modes:
//
//  1. Xcode test target (default): `ProtonPassTests` below is a regular `XCTestCase`
//     that forwards to every method on `ProtonPassTestSuite`.
//  2. Standalone CLI runner: compile with `-DPROTONPASS_CLI_RUNNER` together with
//     `ProtonPassModels.swift` and `ProtonPassCLIService.swift`
//     (see `scripts/run-proton-pass-tests.sh`). `ProtonPassTestRunner` is then the
//     `@main` entry point; it runs every registered test, prints a summary and exits
//     non-zero when anything failed.
//

import Foundation

#if !PROTONPASS_CLI_RUNNER && canImport(XCTest)
import XCTest
#if canImport(Boring_Notch)
@testable import Boring_Notch
#elseif canImport(boringNotch)
@testable import boringNotch
#endif
#endif

// MARK: - Tiny assertion framework

struct ProtonPassTestFailure {
    let message: String
    let file: StaticString
    let line: UInt
}

/// Thrown by `require` after a failure has been recorded, to stop the current test early.
struct ProtonPassTestAbort: Error {}

final class ProtonPassTestRecorder {
    private(set) var failures: [ProtonPassTestFailure] = []

    func record(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
        failures.append(ProtonPassTestFailure(message: message, file: file, line: line))
    }
}

// MARK: - Fixtures

private func jsonData(_ object: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data()
}

private func rawJSON(_ text: String) -> Data {
    Data(text.utf8)
}

/// Builds a pass-cli 2.x style item object: `{"id", "share_id", "content": {"title", "note", "content": {<payloadKey>: payload}, "extra_fields"}}`.
private func makeItemJSON(
    id: String,
    shareId: String? = "share1",
    title: String?,
    payloadKey: String?,
    payload: Any? = nil,
    note: String? = nil,
    extraFields: [[String: Any]]? = nil,
    top: [String: Any] = [:]
) -> [String: Any] {
    var content: [String: Any] = [:]
    if let title { content["title"] = title }
    if let payloadKey {
        let inner: Any = payload ?? NSNull()
        content["content"] = [payloadKey: inner]
    }
    if let note { content["note"] = note }
    if let extraFields { content["extra_fields"] = extraFields }

    var obj: [String: Any] = ["id": id, "content": content]
    if let shareId { obj["share_id"] = shareId }
    for (key, value) in top { obj[key] = value }
    return obj
}

private func parseList(
    _ objects: [[String: Any]],
    vault: String = "Personal",
    shareOverride: String? = nil,
    shared: Bool = false
) throws -> (items: [ProtonPassItem], hydratedDetails: [String: ProtonPassItemDetail]) {
    try ProtonPassJSONParser.parseItemList(
        from: jsonData(objects),
        vaultName: vault,
        shareIdOverride: shareOverride,
        sharedWithMe: shared
    )
}

private func field(_ detail: ProtonPassItemDetail, _ id: String) -> ProtonPassCopyField? {
    detail.copyableFields.first { $0.id == id }
}

private let creditCardPayload: [String: Any] = [
    "cardholder_name": "Jane Doe",
    "card_type": "Visa",
    "number": "4111111111111234",
    "verification_number": "987",
    "expiration_date": "2028-04",
    "pin": "5566",
]

private let identityPayload: [String: Any] = [
    "first_name": "Ada",
    "middle_name": "",
    "last_name": "Lovelace",
    "email": "ada@home.org",
    "phone_number": "+1 555 0100",
    "street_address": "1 Analytical Way",
    "city": "London",
    "state_or_province": "LDN",
    "zip_or_postal_code": "N1 9GU",
    "country_or_region": "UK",
    "job_title": "Mathematician",
    "work_email": "ada@work.org",
    "company": "Engines Ltd",
    "social_security_number": "123-45-6789",
    "passport_number": "P1234567",
    "license_number": "DL998877",
    "extra_personal_details": [["name": "Nick", "content": ["Text": "Countess"]]],
    "extra_sections": [
        [
            "section_name": "Misc",
            "section_fields": [["name": "Locker", "content": ["Hidden": "9999-locker"]]],
        ]
    ],
]

/// Builds a `ProtonPassItem` directly (bypassing the parser) for search / ranking tests.
private func makeItem(
    _ title: String,
    shareId: String = "s1",
    type: ProtonPassItemType = .login,
    vault: String = "Personal",
    username: String? = nil,
    email: String? = nil,
    urls: [String] = [],
    hasTotp: Bool = false,
    summary: String? = nil,
    blob: String? = nil,
    pinned: Bool = false,
    shared: Bool = false
) -> ProtonPassItem {
    let parts: [String?] = [title, vault, username, email, summary]
    let defaultBlob = (parts.compactMap { $0 } + urls).joined(separator: " ").lowercased()
    return ProtonPassItem(
        shareId: shareId,
        itemId: title.lowercased().replacingOccurrences(of: " ", with: "-"),
        title: title,
        type: type,
        vaultName: vault,
        username: username,
        email: email,
        urls: urls,
        hasTotp: hasTotp,
        hasPassword: type == .login,
        hasNote: false,
        summary: summary,
        searchBlob: blob ?? defaultBlob,
        modifiedAt: nil,
        pinned: pinned,
        sharedWithMe: shared
    )
}

private func rank(
    _ items: [ProtonPassItem],
    query: String = "",
    category: ProtonPassFilterCategory = .all,
    vault: String? = nil,
    recent: [String] = [],
    app: String? = nil
) -> [ProtonPassItem] {
    ProtonPassSearchEngine.filterAndRank(
        items: items,
        query: query,
        category: category,
        vaultShareId: vault,
        recentIDs: recent,
        frontmostAppName: app
    )
}

private func errorKind(_ error: ProtonPassCLIError) -> String {
    switch error {
    case .notInstalled: return "notInstalled"
    case .notAuthenticated: return "notAuthenticated"
    case .sessionLocked: return "sessionLocked"
    case .hiddenByPolicy: return "hiddenByPolicy"
    case .keyringError: return "keyringError"
    case .networkError: return "networkError"
    case .timeout: return "timeout"
    case .invalidOutput: return "invalidOutput"
    case .commandFailed: return "commandFailed"
    case .unsupported: return "unsupported"
    }
}

// MARK: - Test suite

struct ProtonPassTestSuite {
    let recorder = ProtonPassTestRecorder()

    init() {}

    // MARK: Assertions

    func fail(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
        recorder.record(message, file: file, line: line)
    }

    func expectEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if actual != expected {
            recorder.record(
                "expectEqual failed: got \(String(describing: actual)), expected \(String(describing: expected)). \(message)",
                file: file,
                line: line
            )
        }
    }

    func expectTrue(_ condition: Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        if !condition {
            recorder.record("expectTrue failed. \(message)", file: file, line: line)
        }
    }

    func expectFalse(_ condition: Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        if condition {
            recorder.record("expectFalse failed. \(message)", file: file, line: line)
        }
    }

    func expectNotNil<T>(_ value: T?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        if value == nil {
            recorder.record("expectNotNil failed. \(message)", file: file, line: line)
        }
    }

    func expectNil<T>(_ value: T?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        if let unwrapped = value {
            recorder.record("expectNil failed: got \(String(describing: unwrapped)). \(message)", file: file, line: line)
        }
    }

    func expectClose(
        _ actual: Double?,
        _ expected: Double,
        accuracy: Double = 0.001,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let value = actual else {
            recorder.record("expectClose failed: value was nil, expected \(expected). \(message)", file: file, line: line)
            return
        }
        if abs(value - expected) > accuracy {
            recorder.record("expectClose failed: got \(value), expected \(expected) ±\(accuracy). \(message)", file: file, line: line)
        }
    }

    /// Substring check that never prints the haystack (it may contain secrets under test).
    func expectContains(_ haystack: String, _ needle: String, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        if !haystack.contains(needle) {
            recorder.record("expectContains failed: missing \"\(needle)\". \(message)", file: file, line: line)
        }
    }

    func expectNotContains(_ haystack: String, _ needle: String, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        if haystack.contains(needle) {
            recorder.record("expectNotContains failed: found \"\(needle)\". \(message)", file: file, line: line)
        }
    }

    func expectInvalidOutput(
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) {
        do {
            try body()
            recorder.record("expected ProtonPassCLIError.invalidOutput, but nothing was thrown. \(message)", file: file, line: line)
        } catch let error as ProtonPassCLIError {
            if errorKind(error) != "invalidOutput" {
                recorder.record("expected invalidOutput, got \(error). \(message)", file: file, line: line)
            }
        } catch {
            recorder.record("expected ProtonPassCLIError.invalidOutput, got \(error). \(message)", file: file, line: line)
        }
    }

    /// Records a failure and aborts the current test when `value` is nil.
    func require<T>(_ value: T?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws -> T {
        guard let unwrapped = value else {
            recorder.record("require failed: value was nil. \(message)", file: file, line: line)
            throw ProtonPassTestAbort()
        }
        return unwrapped
    }

    /// Parses a single item (must be hydrated, i.e. have `content`) via `parseItemList`.
    func parseOne(
        _ object: [String: Any],
        vault: String = "Personal",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> (item: ProtonPassItem, detail: ProtonPassItemDetail) {
        let result = try parseList([object], vault: vault)
        let item = try require(result.items.first, "parsed item missing", file: file, line: line)
        let detail = try require(result.hydratedDetails[item.id], "hydrated detail missing", file: file, line: line)
        return (item, detail)
    }

    // MARK: - Vaults & share IDs

    func testParseVaultsRawArray() throws {
        let data = rawJSON(#"""
        [
          {"share_id": "s1", "name": "Personal", "item_count": 12},
          {"shareId": "s2", "name": "Work", "itemCount": "3"},
          {"shareID": "s3", "name": "  Family  "},
          {"id": "s4", "content": {"name": "Nested"}, "items_count": 7},
          {"name": "No Share Id"},
          {"share_id": "s6"},
          {"share_id": "   ", "name": "Blank Id"},
          "not an object",
          42
        ]
        """#)
        let vaults = try ProtonPassJSONParser.parseVaults(from: data)
        expectEqual(vaults.map(\.shareId), ["s1", "s2", "s3", "s4"], "malformed entries must be skipped")
        expectEqual(vaults.map(\.name), ["Personal", "Work", "Family", "Nested"])
        expectEqual(vaults.map(\.itemCount), [12, 3, nil, 7], "item_count / itemCount (string) / missing / items_count")
        expectEqual(vaults.first?.id, "s1")
    }

    func testParseVaultsWrapperObject() throws {
        let data = rawJSON(#"""
        {"vaults": [
          {"share_id": "a", "name": "Alpha", "item_count": 0},
          {"shareId": "b", "name": "Beta", "itemsCount": 5},
          {"bogus": true}
        ]}
        """#)
        let vaults = try ProtonPassJSONParser.parseVaults(from: data)
        expectEqual(vaults.map(\.shareId), ["a", "b"])
        expectEqual(vaults.map(\.itemCount), [0, 5])

        let empty = try ProtonPassJSONParser.parseVaults(from: rawJSON(#"{"vaults": []}"#))
        expectTrue(empty.isEmpty)
    }

    func testParseVaultsInvalidOutputThrows() {
        expectInvalidOutput("garbage text") {
            _ = try ProtonPassJSONParser.parseVaults(from: rawJSON("definitely not json"))
        }
        expectInvalidOutput("object without vaults key") {
            _ = try ProtonPassJSONParser.parseVaults(from: rawJSON(#"{"foo": 1}"#))
        }
        expectInvalidOutput("scalar root") {
            _ = try ProtonPassJSONParser.parseVaults(from: rawJSON("\"hello\""))
        }
    }

    func testParseShareIDs() {
        let array = rawJSON(#"[{"id": "x1"}, {"share_id": "x2"}, {"shareId": " x3 "}, {"foo": 1}, "junk"]"#)
        expectEqual(ProtonPassJSONParser.parseShareIDs(from: array), ["x1", "x2", "x3"])

        let wrapped = rawJSON(#"{"shares": [{"id": "y1"}, {"id": "y2"}]}"#)
        expectEqual(ProtonPassJSONParser.parseShareIDs(from: wrapped), ["y1", "y2"])

        expectEqual(ProtonPassJSONParser.parseShareIDs(from: rawJSON(#"{"other": []}"#)), [])
        expectEqual(ProtonPassJSONParser.parseShareIDs(from: rawJSON("not json")), [])
    }

    // MARK: - Item list / detail

    func testParseItemListWrapperAndSkipping() throws {
        let objects: [[String: Any]] = [
            makeItemJSON(id: "ok", title: "Active", payloadKey: "Login", payload: ["username": "u"], top: ["state": "active"]),
            makeItemJSON(id: "gone", title: "Trashed", payloadKey: "Login", payload: ["username": "u"], top: ["state": "trashed"]),
            makeItemJSON(id: "gone2", title: "Trashed Upper", payloadKey: "Login", payload: ["username": "u"], top: ["state": "Trashed"]),
            makeItemJSON(id: "notitle", title: nil, payloadKey: "Login", payload: ["username": "u"]),
            makeItemJSON(id: "noshare", shareId: nil, title: "No Share", payloadKey: "Login", payload: ["username": "u"]),
        ]
        let result = try parseList(objects)
        expectEqual(result.items.map(\.title), ["Active"], "trashed, untitled and share-less items are skipped")
        expectEqual(result.hydratedDetails.count, 1)

        // Wrapper object + share ID override rescues share-less items.
        let wrapped = jsonData(["items": objects])
        let withOverride = try ProtonPassJSONParser.parseItemList(
            from: wrapped,
            vaultName: "Shared",
            shareIdOverride: "ovr",
            sharedWithMe: true
        )
        expectEqual(withOverride.items.map(\.title), ["Active", "No Share"])
        let rescued = try require(withOverride.items.last)
        expectEqual(rescued.shareId, "ovr")
        expectEqual(rescued.id, "ovr::noshare")
        expectTrue(rescued.sharedWithMe)
        expectEqual(rescued.vaultName, "Shared")

        expectInvalidOutput("not json") {
            _ = try ProtonPassJSONParser.parseItemList(from: rawJSON("nope"), vaultName: "V", shareIdOverride: nil)
        }
        expectInvalidOutput("object without items") {
            _ = try ProtonPassJSONParser.parseItemList(from: rawJSON(#"{"foo": []}"#), vaultName: "V", shareIdOverride: nil)
        }
    }

    func testParseLoginItemFullDetail() throws {
        let totpURI = "otpauth://totp/GitHub:octo?secret=JBSWY3DPEHPK3PXP&issuer=GitHub"
        let login: [String: Any] = [
            "username": "octocat",
            "email": "octo@example.com",
            "password": "  s3cr3t pw  ",
            "totp_uri": totpURI,
            "urls": ["https://www.github.com/login", ["url": "https://gist.github.com"], "   "],
            "sections": [
                [
                    "section_name": "Recovery",
                    "section_fields": [["name": "Code", "content": ["Hidden": "sectionsecret"]]],
                ]
            ],
        ]
        let extras: [[String: Any]] = [
            ["name": "PIN", "content": ["Hidden": "pin-secret-4321"]],
            ["name": "Label", "content": ["Text": "hello world"]],
            ["name": "Backup", "content": ["Totp": "JBSWY3DPEHPK3PXP"]],
            ["name": "Legacy", "type": "text", "value": "legacy value"],
            ["name": "LegacyHidden", "type": "hidden", "value": " legacyhiddenvalue "],
            ["name": "LegacyTotp", "type": "totp", "value": "JBSWY3DPEHPK3PXP"],
            ["name": "Renewal", "content": ["Timestamp": 1714566645]],
        ]
        let object = makeItemJSON(
            id: "item1",
            title: "GitHub",
            payloadKey: "Login",
            payload: login,
            note: "  my note  ",
            extraFields: extras,
            top: ["pinned": true, "modify_time": "2024-05-01T12:30:45.123Z"]
        )
        let (item, detail) = try parseOne(object)

        // Summary
        expectEqual(item.id, "share1::item1")
        expectEqual(item.type, .login)
        expectEqual(item.title, "GitHub")
        expectEqual(item.vaultName, "Personal")
        expectEqual(item.username, "octocat")
        expectEqual(item.email, "octo@example.com")
        expectEqual(item.urls, ["https://www.github.com/login", "https://gist.github.com"])
        expectTrue(item.hasTotp)
        expectTrue(item.hasPassword)
        expectTrue(item.hasNote)
        expectTrue(item.pinned)
        expectFalse(item.sharedWithMe)
        expectClose(item.modifiedAt?.timeIntervalSince1970, 1714566645.123, accuracy: 0.01)
        expectEqual(item.primaryHost, "github.com")
        expectEqual(item.primarySubtitle, "octo@example.com")

        // Detail: secrets keep their exact bytes, notes are trimmed.
        expectEqual(detail.password, "  s3cr3t pw  ", "password leading/trailing spaces must be preserved")
        expectEqual(detail.totpUri, totpURI)
        expectEqual(detail.note, "my note")
        expectEqual(detail.urls, item.urls)
        expectEqual(detail.extraFields.count, 8, "7 top-level extra fields + 1 section field")

        let byName = Dictionary(uniqueKeysWithValues: detail.extraFields.map { ($0.name, $0) })
        expectEqual(byName["PIN"]?.kind, .hidden)
        expectEqual(byName["PIN"]?.value, "pin-secret-4321")
        expectEqual(byName["Label"]?.kind, .text)
        expectEqual(byName["Label"]?.value, "hello world")
        expectEqual(byName["Backup"]?.kind, .totp)
        expectEqual(byName["Legacy"]?.kind, .text)
        expectEqual(byName["Legacy"]?.value, "legacy value")
        expectEqual(byName["LegacyHidden"]?.kind, .hidden)
        expectEqual(byName["LegacyHidden"]?.value, " legacyhiddenvalue ", "legacy hidden values keep their spaces")
        expectEqual(byName["LegacyTotp"]?.kind, .totp)
        expectEqual(byName["Renewal"]?.kind, .date)
        expectFalse(byName["Renewal"]?.value.isEmpty ?? true)
        expectEqual(byName["Code"]?.kind, .hidden)
        expectEqual(byName["Code"]?.section, "Recovery")
        expectEqual(byName["Code"]?.value, "sectionsecret")

        // Copyable fields: order, kinds, shortcuts, TOTP wiring.
        expectEqual(
            detail.copyableFields.map(\.id),
            [
                "username", "email", "password", "totp", "url-0", "url-1",
                "extra-root-PIN-0", "extra-root-Label-1", "extra-root-Backup-2", "extra-root-Legacy-3",
                "extra-root-LegacyHidden-4", "extra-root-LegacyTotp-5", "extra-root-Renewal-6",
                "extra-Recovery-Code-0", "note",
            ]
        )
        let username = try require(field(detail, "username"))
        expectEqual(username.kind, .plain)
        expectEqual(username.shortcutIndex, 1)
        expectFalse(username.isConcealed)

        let password = try require(field(detail, "password"))
        expectEqual(password.value, "  s3cr3t pw  ")
        expectEqual(password.kind, .secret)
        expectEqual(password.shortcutIndex, 3)
        expectTrue(password.isConcealed)

        let totp = try require(field(detail, "totp"))
        expectEqual(totp.kind, .totp)
        expectEqual(totp.value, totpURI)
        expectEqual(totp.totpLookupKey, "totp")
        expectNotNil(totp.totpParameters)
        expectEqual(totp.shortcutIndex, 4)

        let website2 = try require(field(detail, "url-1"))
        expectEqual(website2.label, "WEBSITE 2")
        expectEqual(website2.kind, .url)
        expectFalse(website2.isConcealed)

        let pin = try require(field(detail, "extra-root-PIN-0"))
        expectEqual(pin.kind, .secret)
        expectNil(pin.totpLookupKey)
        expectNil(pin.shortcutIndex, "only the first four copy fields get shortcuts")

        let backup = try require(field(detail, "extra-root-Backup-2"))
        expectEqual(backup.kind, .totp)
        expectEqual(backup.totpLookupKey, "Backup", "extra TOTP fields look up by field name")
        expectNotNil(backup.totpParameters)

        let legacyTotp = try require(field(detail, "extra-root-LegacyTotp-5"))
        expectEqual(legacyTotp.totpLookupKey, "LegacyTotp")

        let code = try require(field(detail, "extra-Recovery-Code-0"))
        expectTrue(code.label.hasPrefix("RECOVERY"))
        expectTrue(code.label.hasSuffix("CODE"))
        expectEqual(code.kind, .secret)

        let note = try require(field(detail, "note"))
        expectEqual(note.label, "NOTE")
        expectEqual(note.value, "my note")
        expectEqual(note.kind, .multiline)
        expectTrue(note.isConcealed)

        // Search blob: non-secret metadata and field names in; secrets, notes and field values out.
        let blob = item.searchBlob
        expectEqual(blob, blob.lowercased(), "blob is lowercased")
        for needle in ["github", "octocat", "octo@example.com", "gist.github.com", "recovery", "pin", "label", "legacy"] {
            expectContains(blob, needle)
        }
        for secret in ["s3cr3t", "pin-secret", "legacyhiddenvalue", "sectionsecret", "jbswy3dpehpk3pxp", "my note", "hello world", "legacy value"] {
            expectNotContains(blob, secret, "secret must not be indexed")
        }
    }

    func testParseItemDateFormats() throws {
        let cases: [(name: String, value: Any, expected: Double?)] = [
            ("fractional", "2024-05-01T12:30:45.123Z", 1714566645.123),
            ("standard", "2024-05-01T12:30:45Z", 1714566645),
            ("no zone", "2024-05-01T12:30:45", 1714566645),
            ("offset", "2024-05-01T14:30:45+02:00", 1714566645),
            ("epoch seconds", 1714566645, 1714566645),
            ("epoch milliseconds", 1714566645000, 1714566645),
            ("epoch fractional", 1714566645.5, 1714566645.5),
            ("garbage", "yesterday", nil),
        ]
        for testCase in cases {
            let object = makeItemJSON(
                id: "date-\(testCase.name)",
                title: "Dated",
                payloadKey: "Login",
                payload: ["username": "u"],
                top: ["modify_time": testCase.value]
            )
            let result = try parseList([object])
            let item = try require(result.items.first, testCase.name)
            if let expected = testCase.expected {
                expectClose(item.modifiedAt?.timeIntervalSince1970, expected, accuracy: 0.01, testCase.name)
            } else {
                expectNil(item.modifiedAt, testCase.name)
            }
        }

        // Alternate key spelling and absent value.
        let camel = makeItemJSON(id: "camel", title: "Camel", payloadKey: "Login", payload: ["username": "u"], top: ["modifyTime": 1714566645])
        let none = makeItemJSON(id: "none", title: "None", payloadKey: "Login", payload: ["username": "u"])
        let result = try parseList([camel, none])
        expectClose(result.items.first?.modifiedAt?.timeIntervalSince1970, 1714566645, accuracy: 0.01)
        expectNil(result.items.last?.modifiedAt)
    }

    func testParseItemDetailWrapperAndOverrides() throws {
        let inner = makeItemJSON(
            id: "d1",
            shareId: nil,
            title: "Detail",
            payloadKey: "Login",
            payload: ["username": "dave", "password": " pw "]
        )

        // {"item": {...}} wrapper, share + vault supplied by the caller.
        let wrapped = try ProtonPassJSONParser.parseItemDetail(
            from: jsonData(["item": inner]),
            vaultNameOverride: "MyVault",
            shareIdOverride: "ovr"
        )
        expectEqual(wrapped.item.shareId, "ovr")
        expectEqual(wrapped.item.vaultName, "MyVault")
        expectEqual(wrapped.password, " pw ")
        expectEqual(wrapped.id, "ovr::d1")

        // Bare object, no overrides: the vault name falls back to "Vault".
        var bare = inner
        bare["share_id"] = "own"
        let bareDetail = try ProtonPassJSONParser.parseItemDetail(
            from: jsonData(bare),
            vaultNameOverride: nil,
            shareIdOverride: nil
        )
        expectEqual(bareDetail.item.shareId, "own")
        expectEqual(bareDetail.item.vaultName, "Vault")

        // vault_name on the item is honoured when no override is given.
        var named = bare
        named["vault_name"] = "FromItem"
        let namedDetail = try ProtonPassJSONParser.parseItemDetail(
            from: jsonData(named),
            vaultNameOverride: nil,
            shareIdOverride: nil
        )
        expectEqual(namedDetail.item.vaultName, "FromItem")

        expectInvalidOutput("array root") {
            _ = try ProtonPassJSONParser.parseItemDetail(from: rawJSON("[1]"), vaultNameOverride: nil, shareIdOverride: nil)
        }
        expectInvalidOutput("object without id/title") {
            _ = try ProtonPassJSONParser.parseItemDetail(from: rawJSON(#"{"foo": "bar"}"#), vaultNameOverride: nil, shareIdOverride: nil)
        }
        expectInvalidOutput("garbage") {
            _ = try ProtonPassJSONParser.parseItemDetail(from: rawJSON("%%%"), vaultNameOverride: nil, shareIdOverride: nil)
        }
    }

    func testParseCreditCardItem() throws {
        let object = makeItemJSON(id: "c1", title: "Visa", payloadKey: "CreditCard", payload: creditCardPayload)
        let (item, detail) = try parseOne(object)

        expectEqual(item.type, .creditCard)
        expectFalse(item.hasPassword)
        expectEqual(item.summary, "•••• 1234")
        expectEqual(item.primarySubtitle, "•••• 1234")

        expectEqual(detail.typeFields["cardholderName"], "Jane Doe")
        expectEqual(detail.typeFields["cardNumber"], "4111111111111234")
        expectEqual(detail.typeFields["expirationDate"], "04/28", "YYYY-MM must become MM/YY")
        expectEqual(detail.typeFields["securityCode"], "987")
        expectEqual(detail.typeFields["pin"], "5566")

        expectEqual(
            detail.copyableFields.map(\.id),
            ["cardholderName", "cardNumber", "expirationDate", "securityCode", "pin"]
        )
        let number = try require(field(detail, "cardNumber"))
        expectEqual(number.kind, .cardNumber)
        expectTrue(number.isConcealed)
        expectEqual(number.maskedCardNumber, "•••• •••• •••• 1234")
        expectEqual(number.formattedCardNumber, "4111 1111 1111 1234")
        expectEqual(field(detail, "securityCode")?.kind, .secret)
        expectEqual(field(detail, "pin")?.kind, .secret)
        expectNil(field(detail, "pin")?.shortcutIndex)
        expectEqual(field(detail, "expirationDate")?.value, "04/28")

        let blob = item.searchBlob
        expectContains(blob, "jane doe")
        expectContains(blob, "visa")
        expectNotContains(blob, "4111", "card number must not be indexed")
        expectNotContains(blob, "987", "CVV must not be indexed")
        expectNotContains(blob, "5566", "PIN must not be indexed")

        // Unexpected expiration shapes are left untouched.
        var odd = creditCardPayload
        odd["expiration_date"] = "2028-4"
        let (_, oddDetail) = try parseOne(makeItemJSON(id: "c2", title: "Odd", payloadKey: "CreditCard", payload: odd))
        expectEqual(oddDetail.typeFields["expirationDate"], "2028-4")

        // Short numbers are fully masked.
        let short = ProtonPassCopyField(id: "n", label: "N", value: "12", kind: .cardNumber, shortcutIndex: nil)
        expectFalse(short.maskedCardNumber.isEmpty)
        expectTrue(short.maskedCardNumber.allSatisfy { $0 == "•" }, "fewer than 4 digits are fully masked")
        expectEqual(short.formattedCardNumber, "12")
    }

    func testParseSecureNoteItem() throws {
        let tail = "uniqueendmarker"
        let longNote = "Dear diary\n" + String(repeating: "lorem ipsum ", count: 40) + tail
        expectTrue(longNote.count > 300)

        let object = makeItemJSON(id: "n1", title: "Diary", payloadKey: "Note", payload: nil, note: longNote)
        let (item, detail) = try parseOne(object)

        expectEqual(item.type, .note)
        expectTrue(item.hasNote)
        expectNil(item.summary, "no part of the note body is used as a summary")
        expectNotContains(item.searchBlob, tail, "the note body must not be searchable")
        expectNotContains(item.searchBlob, "lorem")
        expectEqual(detail.note, longNote)

        expectEqual(detail.copyableFields.map(\.id), ["note"], "no duplicate NOTE entry for note items")
        let note = try require(field(detail, "note"))
        expectEqual(note.label, "SECURE NOTE")
        expectEqual(note.kind, .multiline)
        expectTrue(note.isConcealed)
        expectTrue(note.isNoteBody, "note bodies are redacted until revealed")
        expectEqual(note.value, longNote)
        expectEqual(note.shortcutIndex, 1)
    }

    func testLoginNoteIsConcealedAndNotSearchable() throws {
        let tail = "loginnoteendmarker"
        let note = String(repeating: "remember this detail ", count: 20) + tail
        expectTrue(note.count > 300)

        let object = makeItemJSON(
            id: "l1",
            title: "Forum",
            payloadKey: "Login",
            payload: ["username": "dave", "password": "pw"],
            note: note
        )
        let (item, detail) = try parseOne(object)
        expectNotContains(item.searchBlob, tail, "login notes are not indexed")
        expectTrue(item.hasNote)

        let noteField = try require(field(detail, "note"))
        expectEqual(noteField.label, "NOTE")
        expectEqual(noteField.kind, .multiline)
        expectTrue(noteField.isConcealed)
        expectEqual(noteField.value, note)
        expectEqual(detail.copyableFields.last?.id, "note", "note comes last for non-note items")

        // email equal to the username is not duplicated.
        let same = makeItemJSON(
            id: "l2",
            title: "Same",
            payloadKey: "Login",
            payload: ["username": "a@b.com", "email": "a@b.com"]
        )
        let (_, sameDetail) = try parseOne(same)
        expectEqual(sameDetail.copyableFields.map(\.id), ["username"])
    }

    func testParseIdentityItem() throws {
        let object = makeItemJSON(id: "i1", title: "Personal ID", payloadKey: "Identity", payload: identityPayload)
        let (item, detail) = try parseOne(object)

        expectEqual(item.type, .identity)
        expectEqual(detail.typeFields["fullName"], "Ada Lovelace", "synthesized from first + last (blank middle skipped)")
        expectEqual(detail.typeFields["address"], "1 Analytical Way, London, LDN, N1 9GU, UK")
        expectEqual(detail.typeFields["phoneNumber"], "+1 555 0100")
        expectEqual(detail.typeFields["jobTitle"], "Mathematician")
        expectEqual(detail.typeFields["workEmail"], "ada@work.org")
        expectEqual(detail.typeFields["socialSecurityNumber"], "123-45-6789")
        expectEqual(detail.typeFields["passportNumber"], "P1234567")
        expectEqual(detail.typeFields["licenseNumber"], "DL998877")
        expectEqual(item.summary, "Ada Lovelace")

        let blob = item.searchBlob
        for needle in [
            "ada lovelace", "1 analytical way, london, ldn, n1 9gu, uk", "+1 555 0100", "mathematician",
            "ada@work.org", "ada@home.org", "engines ltd", "personal",
        ] {
            expectContains(blob, needle)
        }
        for secret in ["123-45-6789", "p1234567", "dl998877", "9999-locker", "countess"] {
            expectNotContains(blob, secret, "identity secret must not be indexed")
        }

        // Copy fields
        expectEqual(field(detail, "fullName")?.shortcutIndex, 1)
        expectEqual(field(detail, "address")?.shortcutIndex, 4)
        for id in ["socialSecurityNumber", "passportNumber", "licenseNumber"] {
            expectEqual(field(detail, id)?.kind, .secret, id)
            expectEqual(field(detail, id)?.isConcealed, true, id)
        }
        expectEqual(field(detail, "phoneNumber")?.kind, .plain)

        let nick = try require(detail.copyableFields.first { $0.label.hasSuffix("NICK") })
        expectTrue(nick.label.hasPrefix("PERSONAL"))
        expectEqual(nick.kind, .plain)
        let locker = try require(detail.copyableFields.first { $0.label.hasSuffix("LOCKER") })
        expectTrue(locker.label.hasPrefix("MISC"))
        expectEqual(locker.kind, .secret)
    }

    func testParseWifiItem() throws {
        let wpa2 = makeItemJSON(
            id: "w1",
            title: "Home Wi-Fi",
            payloadKey: "Wifi",
            payload: ["ssid": "HomeNet", "password": "pw 1", "security": "wpa2"]
        )
        let (item, detail) = try parseOne(wpa2)
        expectEqual(item.type, .wifi)
        expectEqual(item.summary, "HomeNet")
        expectEqual(detail.typeFields["ssid"], "HomeNet")
        expectEqual(detail.typeFields["wifiPassword"], "pw 1")
        expectEqual(detail.typeFields["security"], "WPA2")
        expectContains(item.searchBlob, "homenet")
        expectNotContains(item.searchBlob, "pw 1")
        expectEqual(detail.copyableFields.map(\.id), ["ssid", "wifiPassword", "security"])
        expectEqual(field(detail, "wifiPassword")?.kind, .secret)
        expectEqual(field(detail, "ssid")?.kind, .plain)

        let numeric = makeItemJSON(id: "w2", title: "Office", payloadKey: "Wifi", payload: ["ssid": "Corp", "security": 3])
        let (_, numericDetail) = try parseOne(numeric)
        expectEqual(numericDetail.typeFields["security"], "WPA3")
    }

    func testParseSshKeyItem() throws {
        let object = makeItemJSON(
            id: "k1",
            title: "Deploy Key",
            payloadKey: "SshKey",
            payload: [
                "public_key": "ssh-ed25519 AAAAC3Nza public",
                "private_key": "-----BEGIN KEY-----\nSECRETKEYDATA\n-----END KEY-----",
            ]
        )
        let (item, detail) = try parseOne(object)
        expectEqual(item.type, .sshKey)
        expectNotContains(item.searchBlob, "secretkeydata", "private key must not be indexed")
        expectEqual(detail.copyableFields.map(\.id), ["publicKey", "privateKey"])
        let pub = try require(field(detail, "publicKey"))
        expectEqual(pub.kind, .multiline)
        expectTrue(pub.isConcealed)
        let priv = try require(field(detail, "privateKey"))
        expectEqual(priv.kind, .secret)
        expectTrue(priv.value.contains("SECRETKEYDATA"))
    }

    func testParseAliasItem() throws {
        let object = makeItemJSON(
            id: "a1",
            title: "Shopping alias",
            payloadKey: "Alias",
            payload: nil,
            top: ["alias_email": "foo.bar@passmail.net"]
        )
        let (item, detail) = try parseOne(object)
        expectEqual(item.type, .alias)
        expectEqual(item.summary, "foo.bar@passmail.net")
        expectEqual(item.primarySubtitle, "foo.bar@passmail.net")
        expectContains(item.searchBlob, "foo.bar@passmail.net")
        let alias = try require(field(detail, "aliasAddress"))
        expectEqual(alias.label, "ALIAS EMAIL")
        expectEqual(alias.value, "foo.bar@passmail.net")
        expectEqual(alias.kind, .plain)
    }

    func testParseSummaryOnlyItems() throws {
        // Without --show-secrets there is no `content` object at all.
        let summaryLogin: [String: Any] = [
            "id": "s1x",
            "share_id": "sh",
            "title": "Bank login",
            "item_type": "login",
            "username": "bob",
            "email": "bob@x.com",
            "urls": ["https://bank.com"],
            "pinned": 1,
        ]
        let summaryCard: [String: Any] = ["id": "s2x", "share_id": "sh", "title": "Card", "type": "credit_card"]
        let mystery: [String: Any] = ["id": "s3x", "share_id": "sh", "title": "Mystery"]

        let result = try parseList([summaryLogin, summaryCard, mystery])
        expectEqual(result.items.count, 3)
        expectTrue(result.hydratedDetails.isEmpty, "summary-only items have no hydrated detail")

        let login = try require(result.items.first { $0.itemId == "s1x" })
        expectEqual(login.type, .login)
        expectEqual(login.username, "bob")
        expectEqual(login.email, "bob@x.com")
        expectEqual(login.urls, ["https://bank.com"])
        expectTrue(login.pinned)
        expectFalse(login.hasPassword)
        expectEqual(login.primaryHost, "bank.com")
        expectEqual(result.items.first { $0.itemId == "s2x" }?.type, .creditCard)
        expectEqual(result.items.first { $0.itemId == "s3x" }?.type, .note, "unknown type falls back to note")

        // parseItemDetail falls back to a bare detail built from the summary.
        let detail = try ProtonPassJSONParser.parseItemDetail(
            from: jsonData(summaryLogin),
            vaultNameOverride: "Bank",
            shareIdOverride: nil
        )
        expectNil(detail.password)
        expectNil(detail.totpUri)
        expectNil(detail.note)
        expectEqual(detail.urls, ["https://bank.com"])
        expectEqual(detail.item.vaultName, "Bank")
        expectTrue(detail.extraFields.isEmpty)
    }

    // MARK: - TOTP code output

    func testParseTOTPCodes() {
        let nested = rawJSON(#"{"totps": {"totp": "123456", "Backup": " 654321 ", "empty": "  "}}"#)
        expectEqual(ProtonPassJSONParser.parseTOTPCodes(from: nested), ["totp": "123456", "Backup": "654321"])

        let flat = rawJSON(#"{"totp": "123456"}"#)
        expectEqual(ProtonPassJSONParser.parseTOTPCodes(from: flat), ["totp": "123456"])

        let numeric = rawJSON(#"{"totp": 123456}"#)
        expectEqual(ProtonPassJSONParser.parseTOTPCodes(from: numeric), [:], "non-string values are ignored")
        expectEqual(ProtonPassJSONParser.parseTOTPCodes(from: rawJSON("[1, 2]")), [:])
        expectEqual(ProtonPassJSONParser.parseTOTPCodes(from: rawJSON("garbage")), [:])
    }

    func testCopyFieldTotpParameters() {
        let valid = ProtonPassCopyField(id: "t", label: "TOTP", value: "JBSWY3DPEHPK3PXP", kind: .totp, shortcutIndex: nil)
        expectNotNil(valid.totpParameters)
        expectEqual(valid.totpParameters?.digits, 6)
        expectNil(valid.totpLookupKey, "lookup key defaults to nil")

        let uri = ProtonPassCopyField(
            id: "t2",
            label: "TOTP",
            value: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&digits=8",
            kind: .totp,
            shortcutIndex: 1,
            totpLookupKey: "totp"
        )
        expectEqual(uri.totpParameters?.digits, 8)
        expectEqual(uri.totpLookupKey, "totp")

        let invalid = ProtonPassCopyField(id: "t3", label: "TOTP", value: "not base32!!", kind: .totp, shortcutIndex: nil)
        expectNil(invalid.totpParameters)
        let empty = ProtonPassCopyField(id: "t4", label: "TOTP", value: "", kind: .totp, shortcutIndex: nil)
        expectNil(empty.totpParameters)

        // Only `.totp` fields pre-parse parameters.
        let plain = ProtonPassCopyField(id: "p", label: "X", value: "JBSWY3DPEHPK3PXP", kind: .plain, shortcutIndex: nil)
        expectNil(plain.totpParameters)
        let secret = ProtonPassCopyField(id: "s", label: "X", value: "JBSWY3DPEHPK3PXP", kind: .secret, shortcutIndex: nil)
        expectNil(secret.totpParameters)

        // A login that knows it has a TOTP (CLI supplies the code) with no extra TOTP fields gets an empty "totp" placeholder.
        let cliOnlyItem = makeItem("CLI TOTP", hasTotp: true)
        let cliOnlyDetail = ProtonPassItemDetail(
            item: cliOnlyItem,
            password: nil,
            totpUri: nil,
            urls: [],
            note: nil,
            extraFields: [],
            typeFields: [:]
        )
        let primary = field(cliOnlyDetail, "totp")
        expectEqual(primary?.value, "")
        expectEqual(primary?.totpLookupKey, "totp")
        expectNil(primary?.totpParameters)

        // When TOTP only exists on extra fields, do not duplicate an empty primary "totp" placeholder.
        let extraOnlyDetail = ProtonPassItemDetail(
            item: cliOnlyItem,
            password: nil,
            totpUri: nil,
            urls: [],
            note: nil,
            extraFields: [
                ProtonPassExtraField(id: "e1", name: "Second Factor", value: "JBSWY3DPEHPK3PXP", kind: .totp, section: nil),
                ProtonPassExtraField(id: "e2", name: "Broken", value: "!!!", kind: .totp, section: nil),
            ],
            typeFields: [:]
        )
        expectNil(field(extraOnlyDetail, "totp"))
        expectEqual(field(extraOnlyDetail, "extra-e1")?.totpLookupKey, "Second Factor")
        expectNotNil(field(extraOnlyDetail, "extra-e1")?.totpParameters)
        expectEqual(field(extraOnlyDetail, "extra-e2")?.totpLookupKey, "Broken")
        expectNil(field(extraOnlyDetail, "extra-e2")?.totpParameters)
    }

    // MARK: - TOTPGenerator

    private func rfcCode(_ secret: String, _ algorithm: TOTPGenerator.Algorithm, _ time: TimeInterval) -> String {
        let params = TOTPGenerator.Parameters(secret: Data(secret.utf8), algorithm: algorithm, digits: 8, period: 30)
        return TOTPGenerator.generate(parameters: params, at: Date(timeIntervalSince1970: time)).code
    }

    func testRFC6238SHA1Vectors() {
        let secret = "12345678901234567890"
        let vectors: [(TimeInterval, String)] = [
            (59, "94287082"),
            (1111111109, "07081804"),
            (1111111111, "14050471"),
            (1234567890, "89005924"),
            (2000000000, "69279037"),
            (20000000000, "65353130"),
        ]
        for (time, expected) in vectors {
            expectEqual(rfcCode(secret, .sha1, time), expected, "SHA-1 at \(Int(time))")
        }
    }

    func testRFC6238SHA256Vectors() {
        let secret = "12345678901234567890123456789012"
        let vectors: [(TimeInterval, String)] = [
            (59, "46119246"),
            (1111111109, "68084774"),
            (1111111111, "67062674"),
            (1234567890, "91819424"),
            (2000000000, "90698825"),
            (20000000000, "77737706"),
        ]
        for (time, expected) in vectors {
            expectEqual(rfcCode(secret, .sha256, time), expected, "SHA-256 at \(Int(time))")
        }
    }

    func testRFC6238SHA512Vectors() {
        let secret = "1234567890123456789012345678901234567890123456789012345678901234"
        let vectors: [(TimeInterval, String)] = [
            (59, "90693936"),
            (1111111109, "25091201"),
            (1111111111, "99943326"),
            (1234567890, "93441116"),
            (2000000000, "38618901"),
            (20000000000, "47863826"),
        ]
        for (time, expected) in vectors {
            expectEqual(rfcCode(secret, .sha512, time), expected, "SHA-512 at \(Int(time))")
        }
    }

    func testTenDigitTOTPDoesNotOverflow() {
        let secret = Data("12345678901234567890".utf8)
        func code(_ digits: Int, _ time: TimeInterval) -> String {
            let params = TOTPGenerator.Parameters(secret: secret, algorithm: .sha1, digits: digits, period: 30)
            return TOTPGenerator.generate(parameters: params, at: Date(timeIntervalSince1970: time)).code
        }

        for time in [59, 1111111109, 1111111111, 1234567890, 2000000000, 20000000000] as [TimeInterval] {
            let ten = code(10, time)
            let eight = code(8, time)
            let six = code(6, time)

            expectEqual(ten.count, 10, "10-digit code length at \(Int(time))")
            expectEqual(eight.count, 8)
            expectEqual(six.count, 6)
            expectTrue(ten.allSatisfy { $0.isASCII && $0.isNumber }, "10-digit code must be numeric")
            expectTrue(six.allSatisfy { $0.isASCII && $0.isNumber }, "6-digit code must be numeric")

            guard let tenValue = UInt64(ten), let eightValue = UInt64(eight), let sixValue = UInt64(six) else {
                fail("codes must parse as integers at \(Int(time))")
                continue
            }
            // The 31-bit dynamic truncation is the same number whatever the digit count.
            expectTrue(tenValue < (UInt64(1) << 31), "truncated value is 31 bits")
            expectEqual(tenValue % 100_000_000, eightValue, "10-digit code is consistent with the RFC 8-digit code")
            expectEqual(tenValue % 1_000_000, sixValue, "10-digit code is consistent with the 6-digit code")
            expectEqual(tenValue % 10_000_000_000, tenValue)
        }

        // Same through the otpauth:// parser (digits=10 is the clamp ceiling).
        let snapshot = TOTPGenerator.generate(
            uriOrSecret: "otpauth://totp/x?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&digits=10",
            at: Date(timeIntervalSince1970: 59)
        )
        expectEqual(snapshot?.code.count, 10)
        expectEqual(snapshot?.code, code(10, 59))
    }

    func testTOTPRemainingSecondsAndFormatting() throws {
        let params = TOTPGenerator.Parameters(secret: Data("12345678901234567890".utf8), algorithm: .sha1, digits: 6, period: 30)
        let at59 = TOTPGenerator.generate(parameters: params, at: Date(timeIntervalSince1970: 59))
        expectEqual(at59.remainingSeconds, 1)
        expectEqual(at59.period, 30)
        let at60 = TOTPGenerator.generate(parameters: params, at: Date(timeIntervalSince1970: 60))
        expectEqual(at60.remainingSeconds, 30)
        // Same 30-second window, same code.
        let at30 = TOTPGenerator.generate(parameters: params, at: Date(timeIntervalSince1970: 30))
        expectEqual(at30.code, at59.code)
        expectEqual(at59.code, "287082", "RFC 4226 counter 1, 6 digits")
        expectTrue(at30.code != at60.code, "next window yields a different code")

        let half = TOTPCodeSnapshot(code: "123456", remainingSeconds: 15, period: 30)
        expectClose(half.progress, 0.5)
        expectEqual(half.formattedCode, "123 456")
        expectEqual(TOTPCodeSnapshot(code: "12345678", remainingSeconds: 1, period: 30).formattedCode, "1234 5678")
        expectEqual(TOTPCodeSnapshot(code: "1234567890", remainingSeconds: 1, period: 30).formattedCode, "1234567890")
        expectClose(TOTPCodeSnapshot(code: "1", remainingSeconds: 1, period: 0).progress, 0)
    }

    func testTOTPParseOtpauthURI() throws {
        // Defaults
        let basic = try require(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/Example:alice@x.com?secret=JBSWY3DPEHPK3PXP&issuer=Example"))
        expectEqual(basic.algorithm, .sha1)
        expectEqual(basic.digits, 6)
        expectEqual(basic.period, 30)
        expectEqual(basic.secret.count, 10)
        expectEqual(Array(basic.secret.prefix(5)), Array("Hello".utf8))

        // Explicit parameters
        let sha256 = try require(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&algorithm=SHA256&digits=8&period=60"))
        expectEqual(sha256.algorithm, .sha256)
        expectEqual(sha256.digits, 8)
        expectEqual(sha256.period, 60)

        let sha512 = try require(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&algorithm=sha512"))
        expectEqual(sha512.algorithm, .sha512)
        let sha1 = try require(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&algorithm=SHA1"))
        expectEqual(sha1.algorithm, .sha1)
        let unknown = try require(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&algorithm=MD5"))
        expectEqual(unknown.algorithm, .sha1, "unknown algorithms fall back to SHA-1")

        // Clamping
        expectEqual(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&digits=12")?.digits, 10)
        expectEqual(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&digits=2")?.digits, 4)
        expectNil(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&period=0"), "a zero period is invalid (never clamped to 1s)")
        expectEqual(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&digits=abc&period=xyz")?.digits, 6)

        // Spaces, hyphens, lowercase and padding in the secret
        let reference = basic.secret
        expectEqual(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=jbsw%20y3dp-ehpk3pxp")?.secret, reference)
        expectEqual(TOTPGenerator.parse(uriOrSecret: "OTPAUTH://totp/x?SECRET=JBSWY3DPEHPK3PXP")?.secret, reference)
        expectEqual(TOTPGenerator.parse(uriOrSecret: "  otpauth://totp/x?secret=JBSWY3DPEHPK3PXP\n")?.secret, reference)
    }

    func testTOTPParseRawBase32() throws {
        let reference = try require(TOTPGenerator.parse(uriOrSecret: "JBSWY3DPEHPK3PXP"))
        expectEqual(reference.algorithm, .sha1)
        expectEqual(reference.digits, 6)
        expectEqual(reference.period, 30)
        expectEqual(reference.secret.count, 10)

        for variant in ["jbswy3dpehpk3pxp", "JBSW Y3DP EHPK 3PXP", "jbsw-y3dp-ehpk-3pxp", "  JBSWY3DPEHPK3PXP\n", "JBSWY3DPEHPK3PXP===="] {
            expectEqual(TOTPGenerator.parse(uriOrSecret: variant)?.secret, reference.secret, "variant: \(variant)")
        }

        // RFC 4648 vectors
        expectEqual(TOTPGenerator.base32Decode("MZXW6YTBOI======"), Data("foobar".utf8))
        expectEqual(TOTPGenerator.base32Decode("MY======"), Data("f".utf8))
        expectEqual(TOTPGenerator.base32Decode("mzxw6ytboi"), Data("foobar".utf8))

        // generate(uriOrSecret:) end to end
        let snapshot = TOTPGenerator.generate(uriOrSecret: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", at: Date(timeIntervalSince1970: 59))
        expectEqual(snapshot?.code.count, 6)
        expectEqual(snapshot?.remainingSeconds, 1)
    }

    func testTOTPInvalidInputReturnsNil() {
        expectNil(TOTPGenerator.parse(uriOrSecret: ""))
        expectNil(TOTPGenerator.parse(uriOrSecret: "   \n"))
        expectNil(TOTPGenerator.parse(uriOrSecret: "not base32!!"))
        expectNil(TOTPGenerator.parse(uriOrSecret: "0189"), "0, 1, 8, 9 are not Base32 characters")
        expectNil(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?issuer=NoSecret"))
        expectNil(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=11111"))
        expectNil(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret="))
        expectNil(TOTPGenerator.base32Decode(""))
        expectNil(TOTPGenerator.base32Decode("====="))
        expectNil(TOTPGenerator.base32Decode("ABC$"))
        expectNil(TOTPGenerator.generate(uriOrSecret: "!!!", at: Date(timeIntervalSince1970: 0)))
    }

    func testCachedFallbackTOTPValidity() {
        let expiry = Date(timeIntervalSince1970: 1000)
        let cached = CachedFallbackTOTP(code: "123456", expiresAt: expiry)
        expectTrue(cached.isValid(at: Date(timeIntervalSince1970: 0)))
        expectTrue(cached.isValid(at: Date(timeIntervalSince1970: 999.9)))
        expectFalse(cached.isValid(at: expiry), "valid only strictly before expiresAt")
        expectFalse(cached.isValid(at: Date(timeIntervalSince1970: 1000.1)))
        expectFalse(cached.isValid(at: Date(timeIntervalSince1970: 5000)))
        expectEqual(cached, CachedFallbackTOTP(code: "123456", expiresAt: expiry))
    }

    // MARK: - Search engine

    func testSearchTierRanking() {
        let items = [
            makeItem("A Cool Meeting"),
            makeItem("Zeta", blob: "zeta personal acme notes"),
            makeItem("Superacmeco"),
            makeItem("Unrelated"),
            makeItem("Zed", username: "acme-user"),
            makeItem("The Acmeville"),
            makeItem("Acme Corp"),
            makeItem("Portal", urls: ["https://acme"]),
            makeItem("Acme"),
        ]
        let titles = rank(items, query: "acme").map(\.title)
        expectEqual(
            titles,
            ["Acme", "Portal", "Acme Corp", "The Acmeville", "Superacmeco", "Zed", "Zeta", "A Cool Meeting"],
            "exact title/host > prefix > word prefix > substring > username > blob > fuzzy subsequence"
        )

        // Explicit scores keep the tiers honest.
        func score(_ item: ProtonPassItem) -> Int? {
            ProtonPassSearchEngine.matchScore(item: item, query: "acme", tokens: ["acme"], recentRank: nil, normalizedAppName: nil)
        }
        let exactTitle = score(makeItem("Acme"))
        let exactHost = score(makeItem("Portal", urls: ["https://www.acme/"]))
        let prefix = score(makeItem("Acme Corp"))
        let substring = score(makeItem("Superacmeco"))
        let fuzzy = score(makeItem("A Cool Meeting"))
        expectTrue((exactTitle ?? 0) > (prefix ?? .max), "exact title beats prefix")
        expectTrue((exactHost ?? 0) > (prefix ?? .max), "exact host beats prefix")
        expectTrue((prefix ?? 0) > (substring ?? .max), "prefix beats substring")
        expectTrue((substring ?? 0) > (fuzzy ?? .max), "substring beats fuzzy subsequence")
        expectNotNil(fuzzy)
        expectNil(score(makeItem("Unrelated")))

        // Boosts: pinned and recent items outrank otherwise equal matches.
        let plain = makeItem("Acme One")
        let pinned = makeItem("Acme Two", pinned: true)
        expectEqual(rank([plain, pinned], query: "acme").map(\.title), ["Acme Two", "Acme One"])
        expectEqual(rank([plain, pinned], query: "acme", recent: [plain.id]).map(\.title).first, "Acme One")
    }

    func testSearchMultiTokenAnd() throws {
        let github = makeItem(
            "GitHub",
            username: "octocat",
            email: "octo@example.com",
            urls: ["https://github.com"],
            blob: "github personal octocat octo@example.com github.com remind me to rotate keys"
        )
        let other = makeItem("Dropbox", username: "someone")
        let items = [github, other]

        expectEqual(rank(items, query: "git octocat").map(\.title), ["GitHub"], "title + username")
        expectEqual(rank(items, query: "GIT   OCTOCAT").map(\.title), ["GitHub"], "case and whitespace insensitive")
        expectEqual(rank(items, query: "git octo@example").map(\.title), ["GitHub"], "title + email")
        expectEqual(rank(items, query: "git rotate").map(\.title), ["GitHub"], "title + note text in the blob")
        expectEqual(rank(items, query: "octocat rotate").map(\.title), ["GitHub"], "username + note")
        expectEqual(rank(items, query: "git nomatchtoken").map(\.title), [], "every token must match")
        expectEqual(rank(items, query: "zzzzz").map(\.title), [])

        // Identity fields found through the parser's blob.
        let identityObject = makeItemJSON(id: "i1", title: "Personal ID", payloadKey: "Identity", payload: identityPayload)
        let (identity, _) = try parseOne(identityObject)
        let pool = [identity, github]
        expectEqual(rank(pool, query: "ada london").map(\.title), ["Personal ID"], "full name + city")
        expectEqual(rank(pool, query: "mathematician").map(\.title), ["Personal ID"], "job title")
        expectEqual(rank(pool, query: "ada@work.org").map(\.title), ["Personal ID"], "work email")
        expectEqual(rank(pool, query: "engines ltd").map(\.title), ["Personal ID"], "company")
        expectEqual(rank(pool, query: "555 0100").map(\.title), ["Personal ID"], "phone number")
        expectEqual(rank(pool, query: "analytical way").map(\.title), ["Personal ID"], "address")
    }

    func testSearchExcludesSecretsForCardAndIdentity() throws {
        let card = try parseOne(makeItemJSON(id: "c1", title: "Visa", payloadKey: "CreditCard", payload: creditCardPayload)).item
        let identity = try parseOne(makeItemJSON(id: "i1", title: "Personal ID", payloadKey: "Identity", payload: identityPayload)).item
        let pool = [card, identity]

        expectEqual(rank(pool, query: "jane").map(\.title), ["Visa"], "cardholder is searchable")
        expectEqual(rank(pool, query: "1234").map(\.title), ["Visa"], "last four digits are searchable via the summary")
        expectEqual(rank(pool, query: "4111").map(\.title), [], "full card number is not searchable")
        expectEqual(rank(pool, query: "987").map(\.title), [], "CVV is not searchable")
        expectEqual(rank(pool, query: "123-45-6789").map(\.title), [], "SSN is not searchable")
        expectEqual(rank(pool, query: "p1234567").map(\.title), [], "passport is not searchable")
        expectEqual(rank(pool, query: "dl998877").map(\.title), [], "license is not searchable")
    }

    func testSearchCategoryFiltering() {
        let login = makeItem("Login One")
        let card = makeItem("Card One", type: .creditCard)
        let note = makeItem("Note One", type: .note)
        let alias = makeItem("Alias One", type: .alias)
        let identity = makeItem("Identity One", type: .identity)
        let wifi = makeItem("Wifi One", type: .wifi)
        let ssh = makeItem("Ssh One", type: .sshKey)
        let custom = makeItem("Custom One", type: .custom)
        let all = [custom, ssh, wifi, identity, alias, note, card, login]

        expectEqual(ProtonPassSearchEngine.availableCategories(for: []), [.all])
        expectEqual(ProtonPassSearchEngine.availableCategories(for: [login, wifi]), [.all, .login, .other])
        expectEqual(ProtonPassSearchEngine.availableCategories(for: [ssh, card, login]), [.all, .login, .creditCard, .other])
        expectEqual(
            ProtonPassSearchEngine.availableCategories(for: all),
            [.all, .login, .creditCard, .note, .alias, .identity, .other]
        )
        expectEqual(ProtonPassSearchEngine.availableCategories(for: [custom]), [.all, .other])

        expectEqual(rank(all, category: .all).count, 8)
        expectEqual(rank(all, category: .login).map(\.title), ["Login One"])
        expectEqual(rank(all, category: .creditCard).map(\.title), ["Card One"])
        expectEqual(rank(all, category: .note).map(\.title), ["Note One"])
        expectEqual(rank(all, category: .alias).map(\.title), ["Alias One"])
        expectEqual(rank(all, category: .identity).map(\.title), ["Identity One"])
        expectEqual(rank(all, category: .other).map(\.title), ["Custom One", "Ssh One", "Wifi One"], ".other = wifi + sshKey + custom")
        expectEqual(rank(all, query: "one", category: .other).count, 3, "category applies to queries too")
        expectEqual(rank(all, query: "card", category: .login).count, 0)

        expectEqual(ProtonPassFilterCategory.other.matches(.wifi), true)
        expectEqual(ProtonPassFilterCategory.other.matches(.sshKey), true)
        expectEqual(ProtonPassFilterCategory.other.matches(.custom), true)
        expectEqual(ProtonPassFilterCategory.other.matches(.login), false)
        expectEqual(ProtonPassFilterCategory.all.matches(.alias), true)
    }

    func testSearchVaultFiltering() {
        let a1 = makeItem("A1", shareId: "s1")
        let a2 = makeItem("A2", shareId: "s1")
        let b1 = makeItem("B1", shareId: "s2")
        let shared = makeItem("Shared", shareId: "s9", shared: true)
        let items = [shared, b1, a2, a1]

        expectEqual(rank(items, vault: nil).count, 4)
        expectEqual(rank(items, vault: "s1").map(\.title), ["A1", "A2"])
        expectEqual(rank(items, vault: "s2").map(\.title), ["B1"])
        expectEqual(rank(items, vault: "missing").map(\.title), [])
        expectEqual(rank(items, vault: ProtonPassSearchEngine.sharedWithMeVaultID).map(\.title), ["Shared"])
        expectEqual(ProtonPassSearchEngine.sharedWithMeVaultID, "__shared_with_me__")
        expectEqual(rank(items, query: "a1", vault: "s2").map(\.title), [], "vault scope applies to queries")
        expectEqual(rank(items, query: "a1", vault: "s1").map(\.title), ["A1"])
        expectEqual(rank(items, query: "shared", vault: ProtonPassSearchEngine.sharedWithMeVaultID).map(\.title), ["Shared"])
    }

    func testSearchEmptyQueryOrdering() {
        let alpha = makeItem("Alpha")
        let bravo = makeItem("Bravo", pinned: true)
        let charlie = makeItem("Charlie")
        let delta = makeItem("Delta")
        let echo = makeItem("echo")
        let items = [echo, delta, charlie, bravo, alpha]

        // Recents (by recency rank) first, then pinned, then alphabetical (case-insensitive).
        let ordered = rank(items, recent: [delta.id, charlie.id]).map(\.title)
        expectEqual(ordered, ["Delta", "Charlie", "Bravo", "Alpha", "echo"])

        // No recents: pinned first, then alphabetical.
        expectEqual(rank(items).map(\.title), ["Bravo", "Alpha", "Charlie", "Delta", "echo"])

        // Recent beats pinned; duplicates in recents use the first (best) rank.
        expectEqual(rank(items, recent: [charlie.id, delta.id, charlie.id]).map(\.title).prefix(2).map { $0 }, ["Charlie", "Delta"])
        expectEqual(rank(items, recent: [alpha.id]).map(\.title).first, "Alpha", "a recent unpinned item still beats a pinned one")

        // Unknown recent IDs are ignored.
        expectEqual(rank(items, recent: ["nope::nope"]).map(\.title), ["Bravo", "Alpha", "Charlie", "Delta", "echo"])
    }

    private func contextItems() -> (items: [ProtonPassItem], recent: ProtonPassItem) {
        let recent = makeItem("Aardvark")
        let items = [
            recent,
            makeItem("Slack", urls: ["https://app.slack.com"]),
            makeItem("Linear", urls: ["https://linear.app"]),
            makeItem("Figma", urls: ["https://www.figma.com"]),
            makeItem("GitHub", urls: ["https://github.com"]),
            makeItem("Zulu"),
        ]
        return (items, recent)
    }

    func testFrontmostAppBoostPromotesLogin() {
        let (items, recent) = contextItems()
        let cases: [(app: String, expected: String)] = [
            ("Slack", "Slack"),
            ("Linear", "Linear"),
            ("Figma", "Figma"),
            ("GitHub Desktop", "GitHub"),
            ("  slack  ", "Slack"),
        ]
        for testCase in cases {
            let results = rank(items, recent: [recent.id], app: testCase.app)
            expectEqual(results.first?.title, testCase.expected, "frontmost app \(testCase.app)")
            expectEqual(results.count, items.count, "boosting never filters")
        }

        // Without any app context the recent item stays first.
        expectEqual(rank(items, recent: [recent.id], app: nil).first?.title, "Aardvark")

        // Domain-label match: title differs from the app, URL does not.
        let chat = makeItem("Work Chat", urls: ["https://app.slack.com"])
        expectEqual(rank([recent, chat], recent: [recent.id], app: "Slack").first?.title, "Work Chat")

        // Only logins are boosted.
        let slackNote = makeItem("Slack", type: .note)
        expectEqual(rank([recent, slackNote], recent: [recent.id], app: "Slack").first?.title, "Aardvark")
    }

    func testIgnoredAppsDoNotBoost() {
        let recent = makeItem("Aardvark")
        for name in ["Safari", "Google Chrome", "Arc", "Finder", "boringNotch"] {
            expectNil(ProtonPassSearchEngine.normalizedBoostAppName(name), "\(name) must be ignored")
            let lookalike = makeItem(name, urls: ["https://\(name.lowercased().replacingOccurrences(of: " ", with: "")).com"])
            let results = rank([lookalike, recent], recent: [recent.id], app: name)
            expectEqual(results.first?.title, "Aardvark", "\(name) must not boost a matching login")
        }

        expectNil(ProtonPassSearchEngine.normalizedBoostAppName(nil))
        expectNil(ProtonPassSearchEngine.normalizedBoostAppName(""))
        expectNil(ProtonPassSearchEngine.normalizedBoostAppName("   "))
        expectNil(ProtonPassSearchEngine.normalizedBoostAppName("x"), "single-character names are ignored")
        expectNil(ProtonPassSearchEngine.normalizedBoostAppName("boring.notch"))
        expectEqual(ProtonPassSearchEngine.normalizedBoostAppName("  Slack \n"), "slack")
        expectEqual(ProtonPassSearchEngine.normalizedBoostAppName("GitHub Desktop"), "github desktop")
    }

    func testFrontmostAppBoostTiers() {
        func boost(_ item: ProtonPassItem, _ app: String?) -> Int {
            ProtonPassSearchEngine.frontmostAppBoost(for: item, normalizedAppName: app)
        }
        expectEqual(boost(makeItem("Slack"), "slack"), 240, "exact title")
        expectEqual(boost(makeItem("Slack"), "slack desktop"), 240, "' desktop' suffix is stripped")
        expectEqual(boost(makeItem("Slack"), "slack app"), 240, "' app' suffix is stripped")
        expectEqual(boost(makeItem("Work Chat", urls: ["https://app.slack.com"]), "slack"), 240, "primary domain label")
        expectEqual(boost(makeItem("Work Chat", urls: ["https://login.example.co.uk"]), "example"), 240, "second-level TLD handling")
        expectEqual(boost(makeItem("Slack Workspace"), "slack"), 140, "title word")
        expectEqual(boost(makeItem("Messenger", urls: ["https://slackhq.com"]), "slack"), 140, "domain label prefix")
        expectEqual(boost(makeItem("Zebra"), "slack"), 0, "no relation")
        expectEqual(boost(makeItem("Slack", type: .note), "slack"), 0, "only logins")
        expectEqual(boost(makeItem("Slack"), nil), 0, "no app")
        expectEqual(boost(makeItem("Slack"), ""), 0, "empty app")
    }

    // MARK: - CLI error classification

    private let cliPath = "/opt/homebrew/bin/pass-cli"

    private func classify(_ output: String) -> ProtonPassCLIError {
        ProtonPassCLIService.classifyError(output, cliPath: cliPath)
    }

    func testClassifyErrorNotInstalledVsCommandFailed() {
        let configMissing = "Error: open /Users/me/.config/proton-pass/session: no such file or directory"
        let configResult = classify(configMissing)
        expectEqual(errorKind(configResult), "commandFailed", "a missing config/session file is not a missing binary")
        expectEqual(configResult, .commandFailed(configMissing))

        expectEqual(errorKind(classify("env: /opt/homebrew/bin/pass-cli: No such file or directory")), "notInstalled")
        expectEqual(errorKind(classify("zsh: command not found: pass-cli")), "notInstalled")
        expectEqual(errorKind(classify("pass-cli: command not found")), "notInstalled")

        expectEqual(errorKind(classify("Vault not found")), "commandFailed", "generic 'not found' without pass-cli")
        expectEqual(
            errorKind(classify("pass-cli: vault not found")),
            "commandFailed",
            "'pass-cli' plus a vault reference is not a missing binary"
        )
    }

    func testClassifyErrorCategories() {
        expectEqual(errorKind(classify("Error: operation not allowed by policy")), "hiddenByPolicy")
        expectEqual(errorKind(classify("Error: The session is locked")), "sessionLocked")
        expectEqual(errorKind(classify("Error ... Reason: SessionLocked")), "sessionLocked")
        expectEqual(errorKind(classify("Cannot get the encryption key from the keyring")), "keyringError")
        expectEqual(errorKind(classify("error creating client features")), "keyringError")

        for text in [
            "This command requires an authenticated client",
            "Not authenticated",
            "Login required",
            "Please login first",
            "You are not logged in",
            "Session has been invalidated",
            "No active session",
        ] {
            expectEqual(errorKind(classify(text)), "notAuthenticated", text)
        }

        for text in [
            "Request failed: network unreachable",
            "Request timed out",
            "operation timeout",
            "connection refused",
            "DNS lookup failed",
        ] {
            expectEqual(errorKind(classify(text)), "networkError", text)
        }

        expectEqual(classify("Something odd happened"), .commandFailed("Something odd happened"))
        expectEqual(classify("   padded   \n"), .commandFailed("padded"))
        expectEqual(classify(""), .commandFailed("pass-cli failed with an unknown error."))
        if case .commandFailed(let message) = classify(String(repeating: "x", count: 500)) {
            expectEqual(message.count, 240, "long messages are truncated")
        } else {
            fail("long unknown output must classify as commandFailed")
        }

        // Precedence: policy and lock win over the generic buckets.
        expectEqual(errorKind(classify("not allowed by policy; not authenticated")), "hiddenByPolicy")
        expectEqual(errorKind(classify("Not authenticated: session is locked")), "sessionLocked")

        // Every case has a readable description.
        expectEqual(ProtonPassCLIError.timeout("slow").errorDescription, "slow")
        expectEqual(ProtonPassCLIError.invalidOutput("bad").errorDescription, "bad")
    }

    // MARK: - Misc model helpers

    func testItemHelpers() {
        expectEqual(ProtonPassItem.extractHost(from: "https://www.example.com/path"), "example.com")
        expectEqual(ProtonPassItem.extractHost(from: "example.com"), "example.com")
        expectEqual(ProtonPassItem.extractHost(from: "sub.example.com:8080/x"), "sub.example.com")
        expectNil(ProtonPassItem.extractHost(from: ""))
        expectNil(ProtonPassItem.extractHost(from: "   "))

        expectEqual(makeItem("github").monogram, "G")
        expectEqual(makeItem("  zed").monogram, "Z")
        expectEqual(makeItem("").monogram, "?")

        let noContact = makeItem("Site", vault: "Vault X", urls: ["https://www.site.io"])
        expectEqual(noContact.primarySubtitle, "site.io")
        expectEqual(makeItem("Bare", vault: "Vault X").primarySubtitle, "Vault X")
        expectEqual(makeItem("User", username: "me").primarySubtitle, "me")
        expectEqual(makeItem("Note", type: .note, vault: "Vault X").primarySubtitle, "Vault X")
        expectEqual(makeItem("Card", type: .creditCard, summary: "•••• 9999").primarySubtitle, "•••• 9999")

        expectEqual(ProtonPassItemType.creditCard.rawValue, "credit_card")
        expectEqual(ProtonPassItemType.sshKey.rawValue, "ssh_key")
        expectEqual(ProtonPassItemType.allCases.count, 8)
    }

    // MARK: - Hardening: TOTP, URLs, UTF-8, cards, search privacy

    func testTOTPRejectsHotpAndInvalidPeriod() {
        expectNil(TOTPGenerator.parse(uriOrSecret: "otpauth://hotp/x?secret=JBSWY3DPEHPK3PXP&counter=1"), "HOTP is not supported")
        expectNil(TOTPGenerator.parse(uriOrSecret: "OTPAUTH://HOTP/x?secret=JBSWY3DPEHPK3PXP"))
        expectNil(TOTPGenerator.parse(uriOrSecret: "otpauth://steam/x?secret=JBSWY3DPEHPK3PXP"), "only the totp type is accepted")
        expectNotNil(TOTPGenerator.parse(uriOrSecret: "otpauth://TOTP/x?secret=JBSWY3DPEHPK3PXP"), "type is case-insensitive")

        expectNil(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&period=0"), "period 0 is invalid, not clamped to 1s")
        expectNil(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&period=-30"))
        expectEqual(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&period=abc")?.period, 30, "non-numeric periods default to 30")
        expectEqual(TOTPGenerator.parse(uriOrSecret: "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&period=45")?.period, 45)

        // Directly constructed parameters with a zero period must not trap.
        let zero = TOTPGenerator.Parameters(secret: Data("12345678901234567890".utf8), algorithm: .sha1, digits: 6, period: 0)
        expectEqual(TOTPGenerator.generate(parameters: zero, at: Date(timeIntervalSince1970: 59)).period, 30)
    }

    func testTOTPAlgorithmNormalization() {
        let base = "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&algorithm="
        let cases: [(String, TOTPGenerator.Algorithm)] = [
            ("SHA1", .sha1), ("SHA-1", .sha1), ("sha-1", .sha1),
            ("SHA256", .sha256), ("SHA-256", .sha256), ("sha-256", .sha256), ("Sha256", .sha256),
            ("SHA512", .sha512), ("SHA-512", .sha512), ("sha-512", .sha512),
            ("MD5", .sha1),
        ]
        for (raw, expected) in cases {
            expectEqual(TOTPGenerator.parse(uriOrSecret: base + raw)?.algorithm, expected, raw)
        }
        expectEqual(TOTPGenerator.normalizedAlgorithm(nil), .sha1)
        expectEqual(TOTPGenerator.normalizedAlgorithm(" SHA-512 "), .sha512)
    }

    func testExtractProtonLoginURLStripsTrailingPunctuation() {
        let base = "https://account.proton.me/auth?code=abc&state=xyz"
        for suffix in [")", "]", ".", ",", ";", ">", "\"", "'", ").", "),", ">.", ")."] {
            let text = "Please open the following URL: (\(base)\(suffix)\n"
            expectEqual(ProtonPassCLIService.extractProtonLoginURL(from: text), base, "suffix: \(suffix)")
        }

        // Balanced brackets are part of the URL.
        let wiki = "https://account.proton.me/path_(1)?x=[2]"
        expectEqual(ProtonPassCLIService.extractProtonLoginURL(from: "go to \(wiki)\n"), wiki)
        expectEqual(ProtonPassCLIService.extractProtonLoginURL(from: "(\(wiki))\n"), wiki)

        // A URL that may still be arriving is not returned.
        expectNil(ProtonPassCLIService.extractProtonLoginURL(from: "Open https://account.proton.me/auth?cod"))
        // Followed by whitespace on the same line counts as complete.
        expectEqual(
            ProtonPassCLIService.extractProtonLoginURL(from: "See https://account.proton.me/x?a=1 now"),
            "https://account.proton.me/x?a=1"
        )
        // Later lines are found; other hosts are ignored.
        expectEqual(
            ProtonPassCLIService.extractProtonLoginURL(from: "Starting\nhttps://evil.example/x\nhttps://account.proton.me/ok\n"),
            "https://account.proton.me/ok"
        )
        expectNil(ProtonPassCLIService.extractProtonLoginURL(from: "https://evil.example/https://account.proton.me\n"))

        expectEqual(ProtonPassCLIService.stripTrailingURLPunctuation("https://a.b/x?y=(1)"), "https://a.b/x?y=(1)")
        expectEqual(ProtonPassCLIService.stripTrailingURLPunctuation("https://a.b/x?y=1)"), "https://a.b/x?y=1")
        expectEqual(ProtonPassCLIService.stripTrailingURLPunctuation("https://a.b/x]."), "https://a.b/x")
        expectEqual(ProtonPassCLIService.stripTrailingURLPunctuation("https://a.b/x?y="), "https://a.b/x?y=")
    }

    func testDecodeUTF8ChunkKeepsSplitCharacters() {
        // 1-, 2-, 3- and 4-byte characters fed one byte at a time.
        let text = "a\u{E9}\u{20AC}\u{1F600}z"
        var pending = Data()
        var output = ""
        for byte in Array(text.utf8) {
            output += ProtonPassCLIService.decodeUTF8Chunk(pending: &pending, appending: Data([byte]), flush: false)
        }
        output += ProtonPassCLIService.decodeUTF8Chunk(pending: &pending, appending: Data(), flush: true)
        expectEqual(output, text, "no character may be dropped when split across reads")
        expectTrue(pending.isEmpty)

        // An incomplete trailing sequence is held back, then flushed lossily.
        var held = Data()
        let first = ProtonPassCLIService.decodeUTF8Chunk(pending: &held, appending: Data([0x61, 0xE2, 0x82]), flush: false)
        expectEqual(first, "a")
        expectEqual(held.count, 2)
        let completed = ProtonPassCLIService.decodeUTF8Chunk(pending: &held, appending: Data([0xAC]), flush: false)
        expectEqual(completed, "\u{20AC}")

        var truncated = Data([0xE2, 0x82])
        let flushed = ProtonPassCLIService.decodeUTF8Chunk(pending: &truncated, appending: Data(), flush: true)
        expectContains(flushed, "\u{FFFD}")
        expectTrue(truncated.isEmpty)

        // Invalid bytes in the middle do not stall the stream: once enough data follows, everything is decoded.
        var invalid = Data()
        let head = ProtonPassCLIService.decodeUTF8Chunk(pending: &invalid, appending: Data([0x61, 0xFF, 0x62]), flush: false)
        expectEqual(head, "a", "the valid prefix is delivered immediately")
        let rest = ProtonPassCLIService.decodeUTF8Chunk(pending: &invalid, appending: Data("cdef".utf8), flush: false)
        expectContains(rest, "\u{FFFD}")
        expectEqual(rest.last, "f")
        expectTrue(invalid.isEmpty, "nothing stays buffered once the bytes are known to be invalid")
    }

    func testAmexCardFormatting() throws {
        func card(_ number: String) -> ProtonPassCopyField {
            ProtonPassCopyField(id: "cardNumber", label: "N", value: number, kind: .cardNumber, shortcutIndex: nil)
        }
        expectEqual(card("378282246310005").formattedCardNumber, "3782 822463 10005", "15-digit Amex is 4-6-5")
        expectEqual(card("371449635398431").formattedCardNumber, "3714 496353 98431")
        expectEqual(card("343434343434343").formattedCardNumber, "3434 343434 34343")
        expectEqual(card("3782 8224 6310 005").formattedCardNumber, "3782 822463 10005", "any input spacing is regrouped")
        expectEqual(card("4111111111111111").formattedCardNumber, "4111 1111 1111 1111", "16-digit cards stay 4-4-4-4")
        expectEqual(card("5555 5555 5555 4444").formattedCardNumber, "5555 5555 5555 4444")
        expectEqual(card("411111111111111").formattedCardNumber, "4111 1111 1111 111", "15 digits without a 34/37 prefix stay 4-4-4-3")

        expectEqual(card("378282246310005").maskedCardNumber, "•••• •••••• •0005")
        expectEqual(card("4111111111111111").maskedCardNumber, "•••• •••• •••• 1111")

        // Through the parser.
        var payload = creditCardPayload
        payload["number"] = "378282246310005"
        let (_, detail) = try parseOne(makeItemJSON(id: "amex", title: "Amex", payloadKey: "CreditCard", payload: payload))
        expectEqual(field(detail, "cardNumber")?.formattedCardNumber, "3782 822463 10005")
    }

    func testSearchBlobNeverContainsNoteBodiesOrFreeTextValues() throws {
        let marker = "zzsecretnotebody"

        let note = "Dear diary " + marker
        let (noteItem, noteDetail) = try parseOne(makeItemJSON(id: "n1", title: "Diary", payloadKey: "Note", payload: nil, note: note))
        expectNotContains(noteItem.searchBlob, marker, "secure note bodies are never indexed")
        expectNotContains(noteItem.searchBlob, "dear diary")
        expectNil(noteItem.summary, "no snippet of a secure note is surfaced")
        expectEqual(noteItem.primarySubtitle, "Personal", "subtitle falls back to the vault name")
        expectEqual(noteDetail.note, note, "the body stays available in the lazily loaded detail")
        expectEqual(rank([noteItem], query: marker).count, 0)
        expectEqual(rank([noteItem], query: "diary").map(\.title), ["Diary"], "the title is still searchable")

        let (loginItem, _) = try parseOne(makeItemJSON(
            id: "l1",
            title: "Forum",
            payloadKey: "Login",
            payload: ["username": "Dave", "password": "pw-secret-1"],
            note: "private " + marker,
            extraFields: [
                ["name": "Question", "content": ["Text": "first pet fluffy"]],
                ["name": "Answer", "content": ["Hidden": "hiddenanswer"]],
            ]
        ))
        let blob = loginItem.searchBlob
        for needle in [marker, "fluffy", "hiddenanswer", "pw-secret-1"] {
            expectNotContains(blob, needle, "\(needle) must not be indexed")
        }
        for needle in ["forum", "dave", "question", "answer"] {
            expectContains(blob, needle, "metadata and field names are indexed")
        }
        expectTrue(loginItem.hasNote)
    }

    func testPrecomputedSearchFieldsAndMatching() {
        let item = makeItem(
            "GitHub Login",
            username: "OctoCat",
            email: "Octo@Example.com",
            urls: ["https://www.GitHub.com/login", "gist.github.com", "https://github.com"],
            summary: "Work Account"
        )
        expectEqual(item.searchTitle, "github login")
        expectEqual(item.searchTitleWords, ["github", "login"])
        expectEqual(item.searchTitleCompact, "githublogin")
        expectEqual(item.searchHosts, ["github.com", "gist.github.com"], "lowercased, www stripped, de-duplicated")
        expectEqual(item.searchPrimaryHost, "github.com")
        expectEqual(item.searchDomainLabels, ["github", "github"])
        expectEqual(item.searchSubtitleFields, ["octocat", "octo@example.com", "work account", "github.com", "gist.github.com"])

        expectEqual(rank([item], query: "OCTOCAT").count, 1, "queries are case-insensitive")
        expectEqual(rank([item], query: "octo@example").count, 1)
        expectEqual(rank([item], query: "gist.github").count, 1, "host fragments match")
        expectEqual(rank([item], query: "login github").count, 1, "token order does not matter")
        expectEqual(rank([item], query: "gitlab").count, 0)

        let noUrls = makeItem("Plain")
        expectEqual(noUrls.searchHosts, [])
        expectEqual(noUrls.searchPrimaryHost, "")
        expectEqual(makeItem("A B").searchTitleCompact, "ab")

        // Same item built twice is equal (precomputed fields are derived deterministically).
        expectEqual(makeItem("Same", urls: ["https://x.io"]), makeItem("Same", urls: ["https://x.io"]))
    }

    func testBrowserHostMatchingBoostsLogins() {
        func boost(_ item: ProtonPassItem, _ host: String?) -> Int {
            ProtonPassSearchEngine.browserHostBoost(for: item, normalizedHost: ProtonPassSearchEngine.normalizedBrowserHost(host))
        }
        let github = makeItem("Code Host", urls: ["https://github.com/login"])
        let gist = makeItem("Snippets", urls: ["https://gist.github.com"])
        let mail = makeItem("Mail", urls: ["https://mail.example.org"])
        let note = makeItem("Github notes", type: .note, urls: ["https://github.com"])
        let plain = makeItem("Aardvark")

        expectEqual(ProtonPassSearchEngine.normalizedBrowserHost("  WWW.GitHub.com "), "github.com")
        expectNil(ProtonPassSearchEngine.normalizedBrowserHost("   "))
        expectNil(ProtonPassSearchEngine.normalizedBrowserHost(nil))

        expectEqual(boost(github, "github.com"), 600, "exact host")
        expectEqual(boost(github, "www.github.com"), 600, "www is ignored")
        expectEqual(boost(gist, "github.com"), 480, "saved host is a subdomain of the tab host")
        expectEqual(boost(github, "gist.github.com"), 480, "tab host is a subdomain of the saved host")
        expectEqual(boost(github, "github.co.uk"), 260, "same registrable label")
        expectEqual(boost(mail, "github.com"), 0)
        expectEqual(boost(note, "github.com"), 0, "only logins")
        expectEqual(boost(plain, "github.com"), 0)
        expectEqual(boost(github, nil), 0)
        expectEqual(boost(github, "evilgithub.com"), 0, "a host that merely ends with the saved host is not a match")

        expectTrue(ProtonPassSearchEngine.isBrowserAppName("Safari"))
        expectTrue(ProtonPassSearchEngine.isBrowserAppName("  Google Chrome "))
        expectFalse(ProtonPassSearchEngine.isBrowserAppName("Slack"))
        expectFalse(ProtonPassSearchEngine.isBrowserAppName(nil))
        expectTrue(ProtonPassSearchEngine.ignoredContextApps.isSuperset(of: ProtonPassSearchEngine.knownBrowserNames))

        // Empty query: logins for the active tab come first, ties fall back to title order.
        let ranked = ProtonPassSearchEngine.filterAndRank(
            items: [plain, mail, gist, github],
            query: "",
            category: .all,
            vaultShareId: nil,
            recentIDs: [],
            frontmostAppName: "Safari",
            activeBrowserHost: "github.com"
        )
        expectEqual(ranked.map(\.title), ["Code Host", "Snippets", "Aardvark", "Mail"])

        // With a query, the host boost breaks ties between otherwise equal matches.
        let siteA = makeItem("Alpha Site", urls: ["https://other.example"])
        let siteB = makeItem("Alpha Zone", urls: ["https://github.com"])
        let withoutHost = ProtonPassSearchEngine.filterAndRank(
            items: [siteB, siteA], query: "alpha", category: .all, vaultShareId: nil, recentIDs: [], frontmostAppName: nil
        )
        expectEqual(withoutHost.map(\.title), ["Alpha Site", "Alpha Zone"])
        let withHost = ProtonPassSearchEngine.filterAndRank(
            items: [siteB, siteA], query: "alpha", category: .all, vaultShareId: nil, recentIDs: [], frontmostAppName: nil,
            activeBrowserHost: "github.com"
        )
        expectEqual(withHost.map(\.title), ["Alpha Zone", "Alpha Site"])
    }

    func testItemMetadataFlagsAndVaultDetails() throws {
        let object = makeItemJSON(
            id: "m1",
            title: "Meta",
            payloadKey: "Login",
            payload: ["username": "u", "passkeys": [["id": "pk1"]]],
            top: [
                "pinned": true,
                "favorite": true,
                "attachments": [["name": "a.pdf"], ["name": "b.pdf"]],
            ]
        )
        let (item, _) = try parseOne(object)
        expectTrue(item.pinned)
        expectTrue(item.isFavorite)
        expectTrue(item.hasPasskey)
        expectEqual(item.attachmentCount, 2)

        let plain = try parseOne(makeItemJSON(id: "m2", title: "Plain", payloadKey: "Login", payload: ["username": "u"])).item
        expectFalse(plain.isFavorite)
        expectFalse(plain.hasPasskey)
        expectEqual(plain.attachmentCount, 0)

        // Summary-only list output (no --show-secrets) may carry presence flags.
        let summary: [String: Any] = ["id": "s1", "share_id": "sh", "title": "Bank", "item_type": "login", "has_totp": true, "has_password": true]
        let listed = try parseList([summary]).items.first
        expectEqual(listed?.hasTotp, true)
        expectEqual(listed?.hasPassword, true)

        let rawVaults: [[String: Any]] = [
            ["share_id": "s", "name": "Work", "item_count": 3, "update_time": 1_700_000_000],
            ["share_id": "t", "name": "Home"],
        ]
        let vaults = try ProtonPassJSONParser.parseVaults(from: jsonData(rawVaults))
        expectEqual(vaults.count, 2)
        expectEqual(vaults[0].itemCount, 3)
        expectNotNil(vaults[0].lastUpdated)
        expectEqual(vaults[0].menuLabel, "Work (3)")
        expectEqual(vaults[1].menuLabel, "Home")
        expectNil(vaults[1].lastUpdated)
    }

    // MARK: - Hardening: CLI path, error text, generator

    func testResolveCLIPathRejectsDirectories() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("protonpass-cli-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // A directory is "executable" to isExecutableFile but is not a CLI.
        let directory = root.appendingPathComponent("pass-cli")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        expectFalse(ProtonPassCLIService.isUsableExecutable(atPath: directory.path), "directories are rejected")
        expectTrue(ProtonPassCLIService.resolveCLIPath(customPath: directory.path) != directory.path, "a directory is never returned")
        expectTrue(
            ProtonPassCLIService.resolveCLIPath(customPath: "\"\(directory.path)\"") != directory.path,
            "quoted directory paths are rejected too"
        )

        // A symlink to a directory is rejected as well.
        let link = root.appendingPathComponent("link-to-dir")
        try fm.createSymbolicLink(at: link, withDestinationURL: directory)
        expectFalse(ProtonPassCLIService.isUsableExecutable(atPath: link.path))

        // A regular executable file is accepted.
        let binary = root.appendingPathComponent("my-pass-cli")
        fm.createFile(atPath: binary.path, contents: Data("#!/bin/sh\nexit 0\n".utf8), attributes: [.posixPermissions: 0o755])
        expectTrue(ProtonPassCLIService.isUsableExecutable(atPath: binary.path))
        expectEqual(ProtonPassCLIService.resolveCLIPath(customPath: binary.path), binary.path)

        // A non-executable file and a missing path are rejected.
        let plain = root.appendingPathComponent("plain.txt")
        fm.createFile(atPath: plain.path, contents: Data("x".utf8), attributes: [.posixPermissions: 0o644])
        expectFalse(ProtonPassCLIService.isUsableExecutable(atPath: plain.path))
        expectFalse(ProtonPassCLIService.isUsableExecutable(atPath: root.appendingPathComponent("missing").path))
    }

    func testFailureMessagesNeverIncludeStdout() {
        let stdout = Data(#"{"password":"hunter2-secret","note":"top secret body"}"#.utf8)

        let withStderr = ProtonPassCLIService.classifyFailure(
            stderr: Data("Error: something broke\n".utf8), stdout: stdout, exitCode: 1, cliPath: cliPath
        )
        expectEqual(withStderr, .commandFailed("Error: something broke"))

        let stdoutOnly = ProtonPassCLIService.classifyFailure(stderr: Data(), stdout: stdout, exitCode: 3, cliPath: cliPath)
        expectEqual(stdoutOnly, .commandFailed("pass-cli exited with status 3."), "stdout is never shown")

        // Keywords on stdout still select the right category, without echoing stdout.
        let locked = ProtonPassCLIService.classifyFailure(
            stderr: Data(), stdout: Data("Error: the session is locked".utf8), exitCode: 1, cliPath: cliPath
        )
        expectEqual(errorKind(locked), "sessionLocked")

        // Secrets embedded in stderr are redacted.
        let leaky = Data(#"failed to parse "password": "hunter2" and token=abc123 and otpauth://totp/x?secret=ABCDEF"#.utf8)
        let redacted = ProtonPassCLIService.classifyFailure(stderr: leaky, stdout: Data(), exitCode: 1, cliPath: cliPath)
        if case .commandFailed(let message) = redacted {
            for needle in ["hunter2", "abc123", "secret=ABCDEF"] {
                expectNotContains(message, needle, "\(needle) must be redacted")
            }
            expectContains(message, "[redacted]")
            expectContains(message, "failed to parse")
        } else {
            fail("expected commandFailed")
        }

        // Raw JSON on stderr is item data, not a message.
        let json = ProtonPassCLIService.classifyFailure(stderr: stdout, stdout: Data(), exitCode: 1, cliPath: cliPath)
        expectEqual(json, .commandFailed("pass-cli returned an unexpected error."))

        expectEqual(ProtonPassCLIService.sanitizeErrorText("   "), "")
        expectEqual(ProtonPassCLIService.sanitizeErrorText("mapping: ok"), "mapping: ok", "words that merely contain 'pin' are untouched")
        expectEqual(ProtonPassCLIService.sanitizeErrorText(String(repeating: "y", count: 300)).count, 240)
    }

    func testUnsupportedSubcommandClassification() {
        for text in [
            "error: unrecognized subcommand 'pin'",
            "error: unexpected argument '--from-template' found",
            "Unknown command: item favorite",
            "error: unknown flag --prefix",
        ] {
            expectEqual(errorKind(classify(text)), "unsupported", text)
        }
        expectEqual(errorKind(classify("Vault not found")), "commandFailed")
        expectEqual(ProtonPassCLIError.unsupported("old").errorDescription, "old")
    }

    func testPasswordGeneratorHonorsOptions() throws {
        var options = ProtonPassGenerator.PasswordOptions()
        options.length = 24
        for _ in 0..<40 {
            let password = try require(ProtonPassGenerator.generatePassword(options))
            expectEqual(password.count, 24)
            expectTrue(password.contains { $0.isUppercase }, "uppercase present")
            expectTrue(password.contains { $0.isLowercase }, "lowercase present")
            expectTrue(password.contains { $0.isNumber }, "digit present")
            expectTrue(password.contains { !$0.isLetter && !$0.isNumber }, "symbol present")
        }

        var lowerOnly = ProtonPassGenerator.PasswordOptions(
            length: 16, includeUppercase: false, includeLowercase: true, includeDigits: false, includeSymbols: false
        )
        let lower = try require(ProtonPassGenerator.generatePassword(lowerOnly))
        expectEqual(lower.count, 16)
        expectTrue(lower.allSatisfy { $0.isLowercase && $0.isLetter })

        lowerOnly.includeLowercase = false
        expectNil(ProtonPassGenerator.generatePassword(lowerOnly), "no character class selected")

        var tooShort = ProtonPassGenerator.PasswordOptions()
        tooShort.length = 2
        expectEqual(ProtonPassGenerator.generatePassword(tooShort)?.count, ProtonPassGenerator.passwordLengthRange.lowerBound)
        var tooLong = ProtonPassGenerator.PasswordOptions()
        tooLong.length = 500
        expectEqual(ProtonPassGenerator.generatePassword(tooLong)?.count, 128)

        // Two generations differ (collision probability is negligible).
        expectTrue(ProtonPassGenerator.generatePassword(options) != ProtonPassGenerator.generatePassword(options))

        expectClose(ProtonPassGenerator.passwordEntropyBits(options), 24 * log2(26.0 + 26.0 + 10.0 + 25.0), accuracy: 0.01)
    }

    func testPassphraseGenerator() throws {
        let words = ProtonPassGenerator.wordList
        expectTrue(words.count >= 128)
        expectEqual(Set(words).count, words.count, "word list has no duplicates")
        expectTrue(words.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isLowercase && $0.isLetter } })

        let phrase = try require(ProtonPassGenerator.generatePassphrase(
            ProtonPassGenerator.PassphraseOptions(wordCount: 5, separator: " ", capitalize: true, appendNumber: false)
        ))
        let parts = phrase.split(separator: " ")
        expectEqual(parts.count, 5)
        expectTrue(parts.allSatisfy { $0.first?.isUppercase == true })
        expectTrue(parts.allSatisfy { words.contains($0.lowercased()) })

        let numbered = try require(ProtonPassGenerator.generatePassphrase(
            ProtonPassGenerator.PassphraseOptions(wordCount: 4, separator: "-", capitalize: false, appendNumber: true)
        ))
        let numberedParts = numbered.split(separator: "-")
        expectEqual(numberedParts.count, 5)
        expectNotNil(Int(numberedParts.last ?? ""))

        let clamped = ProtonPassGenerator.generatePassphrase(ProtonPassGenerator.PassphraseOptions(wordCount: 99))
        expectEqual(clamped?.split(separator: "-").count, ProtonPassGenerator.passphraseWordRange.upperBound)

        expectClose(
            ProtonPassGenerator.passphraseEntropyBits(ProtonPassGenerator.PassphraseOptions(wordCount: 6)),
            6 * log2(Double(words.count)),
            accuracy: 0.01
        )

        expectNil(ProtonPassGenerator.secureRandomIndex(upperBound: 0))
        expectEqual(ProtonPassGenerator.secureRandomIndex(upperBound: 1), 0)
        for _ in 0..<200 {
            let idx = ProtonPassGenerator.secureRandomIndex(upperBound: 7)
            expectTrue((0..<7).contains(idx ?? -1))
        }
    }

    func testOfflineCacheRoundTripAndNoSecrets() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("protonpass-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cacheURL = dir.appendingPathComponent("proton-pass-cache.json", isDirectory: false)

        let parsed = try parseList([
            makeItemJSON(
                id: "login-1",
                shareId: "share-a",
                title: "GitHub",
                payloadKey: "Login",
                payload: [
                    "username": "octocat",
                    "email": "octo@example.com",
                    "password": "SUPER_SECRET_PASSWORD_999",
                    "totp_uri": "otpauth://totp/GitHub:octo?secret=JBSWY3DPEHPK3PXP",
                    "urls": ["https://github.com/login"],
                ],
                note: "TOP_SECRET_LOGIN_NOTE",
                top: ["pinned": true, "favorite": true, "modify_time": 1_710_000_000]
            ),
            makeItemJSON(
                id: "card-1",
                shareId: "share-a",
                title: "Main Visa",
                payloadKey: "CreditCard",
                payload: creditCardPayload
            ),
            makeItemJSON(
                id: "note-1",
                shareId: "share-a",
                title: "Recovery Codes",
                payloadKey: "Note",
                note: "ULTRA_SECRET_RECOVERY_SEED_12345"
            ),
        ], vault: "Personal")

        let savedAt = Date(timeIntervalSince1970: 1_720_000_123)
        let vault = ProtonPassVault(
            shareId: "share-a",
            name: "Personal",
            itemCount: parsed.items.count,
            lastUpdated: Date(timeIntervalSince1970: 1_719_999_000)
        )
        let snapshot = ProtonPassOfflineCacheSnapshot(
            savedAt: savedAt,
            accountEmail: "user@proton.me",
            vaults: [vault],
            items: parsed.items
        )

        expectTrue(ProtonPassOfflineCacheStore.save(snapshot, to: cacheURL), "save should succeed")
        expectTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        // Verify 0600 file permissions.
        let attrs = try FileManager.default.attributesOfItem(atPath: cacheURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        expectEqual(perms, 0o600, "offline cache file must be 0600")

        // Verify raw file on disk contains NO decrypted secrets.
        let rawData = try Data(contentsOf: cacheURL)
        let rawText = try require(String(data: rawData, encoding: .utf8))
        expectFalse(rawText.contains("SUPER_SECRET_PASSWORD_999"), "password must never be saved to disk")
        expectFalse(rawText.contains("JBSWY3DPEHPK3PXP"), "TOTP secret must never be saved to disk")
        expectFalse(rawText.contains("TOP_SECRET_LOGIN_NOTE"), "login note must never be saved to disk")
        expectFalse(rawText.contains("4111111111111234"), "full card number must never be saved to disk")
        expectFalse(rawText.contains("ULTRA_SECRET_RECOVERY_SEED_12345"), "secure note body must never be saved to disk")

        // Round-trip load and verify search index works on restored items.
        let loaded = try require(ProtonPassOfflineCacheStore.load(from: cacheURL))
        expectEqual(loaded.version, ProtonPassOfflineCacheSnapshot.currentVersion)
        expectEqual(loaded.accountEmail, "user@proton.me")
        expectEqual(loaded.savedAt.timeIntervalSince1970, savedAt.timeIntervalSince1970)
        expectEqual(loaded.toVaults(), [vault])

        let restoredItems = loaded.toItems()
        expectEqual(restoredItems.count, 3)
        let login = try require(restoredItems.first(where: { $0.itemId == "login-1" }))
        expectEqual(login.title, "GitHub")
        expectEqual(login.username, "octocat")
        expectEqual(login.email, "octo@example.com")
        expectEqual(login.searchHosts, ["github.com"])
        expectEqual(login.searchDomainLabels, ["github"])
        expectTrue(login.pinned)
        expectTrue(login.isFavorite)
        expectTrue(login.hasTotp)

        let ranked = ProtonPassSearchEngine.filterAndRank(
            items: restoredItems,
            query: "github",
            category: .all,
            vaultShareId: nil,
            recentIDs: [],
            frontmostAppName: nil,
            activeBrowserHost: "github.com"
        )
        expectEqual(ranked.first?.itemId, "login-1")

        ProtonPassOfflineCacheStore.delete(at: cacheURL)
        expectFalse(FileManager.default.fileExists(atPath: cacheURL.path))
        expectNil(ProtonPassOfflineCacheStore.load(from: cacheURL))
    }

    func testOfflineCacheRejectsWrongVersionAndCorruptData() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("protonpass-cache-invalid-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let missingURL = dir.appendingPathComponent("does-not-exist.json")
        expectNil(ProtonPassOfflineCacheStore.load(from: missingURL))

        let corruptURL = dir.appendingPathComponent("corrupt.json")
        try Data("{not valid json".utf8).write(to: corruptURL)
        expectNil(ProtonPassOfflineCacheStore.load(from: corruptURL))

        let futureVersionURL = dir.appendingPathComponent("future.json")
        let futureSnapshot = ProtonPassOfflineCacheSnapshot(
            version: ProtonPassOfflineCacheSnapshot.currentVersion + 99,
            savedAt: Date(),
            accountEmail: "user@proton.me",
            vaults: [],
            items: []
        )
        expectTrue(ProtonPassOfflineCacheStore.save(futureSnapshot, to: futureVersionURL))
        expectNil(ProtonPassOfflineCacheStore.load(from: futureVersionURL), "mismatched version should be ignored")
    }

    func testOfflinePreviewFieldsAreNonSecretOnly() throws {
        let parsed = try parseList([
            makeItemJSON(
                id: "login-distinct",
                shareId: "s1",
                title: "GitHub",
                payloadKey: "Login",
                payload: [
                    "username": "octocat",
                    "email": "octo@example.com",
                    "password": "hidden-password",
                    "totp_uri": "otpauth://totp/GitHub?secret=JBSWY3DPEHPK3PXP",
                    "urls": ["https://github.com", "https://gist.github.com"],
                ]
            ),
            makeItemJSON(
                id: "login-same",
                shareId: "s1",
                title: "Proton",
                payloadKey: "Login",
                payload: [
                    "username": "me@proton.me",
                    "email": "me@proton.me",
                    "password": "hidden-password",
                ]
            ),
            makeItemJSON(
                id: "alias-1",
                shareId: "s1",
                title: "Shop Alias",
                payloadKey: "Alias",
                top: ["alias_email": "shop.xyz@passmail.net"]
            ),
            makeItemJSON(
                id: "wifi-1",
                shareId: "s1",
                title: "Home Wi-Fi",
                payloadKey: "Wifi",
                payload: ["ssid": "HomeNet-5G", "password": "wifi-secret-password"]
            ),
            makeItemJSON(
                id: "card-1",
                shareId: "s1",
                title: "Card",
                payloadKey: "CreditCard",
                payload: creditCardPayload
            ),
            makeItemJSON(
                id: "note-1",
                shareId: "s1",
                title: "Secret Note",
                payloadKey: "Note",
                note: "secret body"
            ),
        ])

        let distinct = try require(parsed.items.first(where: { $0.itemId == "login-distinct" }))
        expectEqual(distinct.offlinePreviewFields.map(\.id), ["username", "email", "url-0", "url-1"])
        expectTrue(distinct.offlinePreviewFields.allSatisfy { !$0.isConcealed && $0.shortcutIndex == nil })

        let same = try require(parsed.items.first(where: { $0.itemId == "login-same" }))
        expectEqual(same.offlinePreviewFields.map(\.id), ["username"])

        let alias = try require(parsed.items.first(where: { $0.itemId == "alias-1" }))
        expectEqual(alias.offlinePreviewFields.map(\.id), ["aliasAddress"])
        expectEqual(alias.offlinePreviewFields.first?.value, "shop.xyz@passmail.net")

        let wifi = try require(parsed.items.first(where: { $0.itemId == "wifi-1" }))
        expectEqual(wifi.offlinePreviewFields.map(\.id), ["ssid"])
        expectEqual(wifi.offlinePreviewFields.first?.value, "HomeNet-5G")

        let card = try require(parsed.items.first(where: { $0.itemId == "card-1" }))
        expectTrue(card.offlinePreviewFields.isEmpty)

        let note = try require(parsed.items.first(where: { $0.itemId == "note-1" }))
        expectTrue(note.offlinePreviewFields.isEmpty)
    }

    // MARK: - CLI Serialization & Cancellation Safety

    private final class AsyncOutcomeBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Value, Error>?

        func set(_ result: Result<Value, Error>) {
            lock.lock()
            self.result = result
            lock.unlock()
        }

        func get() -> Result<Value, Error>? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }

    private struct SerialFetchTestOutput: Sendable {
        let fetchResult: ProtonPassVaultFetchResult
        let email1: String?
        let email2: String?
    }

    private struct StringPairTestOutput: Sendable {
        let first: String?
        let second: String?
    }

    private func runAsync<Value: Sendable>(
        timeoutSeconds: TimeInterval = 10,
        _ operation: @escaping @Sendable () async throws -> Value
    ) throws -> Value {
        let semaphore = DispatchSemaphore(value: 0)
        let box = AsyncOutcomeBox<Value>()
        Task.detached {
            do {
                box.set(.success(try await operation()))
            } catch {
                box.set(.failure(error))
            }
            semaphore.signal()
        }
        if case .timedOut = semaphore.wait(timeout: .now() + timeoutSeconds) {
            fail("async test operation timed out")
            throw ProtonPassTestAbort()
        }
        guard let outcome = box.get() else {
            fail("async test completed without producing an outcome")
            throw ProtonPassTestAbort()
        }
        return try outcome.get()
    }

    private func writeExecutableScript(_ body: String, in directory: URL, name: String = "fake-pass-cli") throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let scriptURL = directory.appendingPathComponent(name)
        try Data(body.utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

    private func waitForFile(_ url: URL, timeoutSeconds: TimeInterval = 3.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: url.path) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func testCLICommandsRunSeriallyWithoutOverlap() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("protonpass-serial-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockDir = dir.appendingPathComponent("running.lock").path
        let overlapFile = dir.appendingPathComponent("overlap.flag").path
        let countFile = dir.appendingPathComponent("invocations.log").path

        let script = """
        #!/bin/sh
        if ! mkdir "\(lockDir)" 2>/dev/null; then
            echo "OVERLAP" > "\(overlapFile)"
            exit 1
        fi
        trap 'rmdir "\(lockDir)" 2>/dev/null || true' EXIT
        sleep 0.06
        echo "$*" >> "\(countFile)"
        case "$1" in
            info)
                printf '{"email":"serial@proton.me"}\\n'
                ;;
            vault)
                printf '[{"share_id":"s1","name":"Personal"},{"share_id":"s2","name":"Work"}]\\n'
                ;;
            share)
                printf '[]\\n'
                ;;
            item)
                case "$*" in
                    *--share-id=s1*)
                        printf '[{"id":"i1","share_id":"s1","content":{"title":"Alpha","content":{"Login":{"username":"u1","password":"p1"}}}}]\\n'
                        ;;
                    *)
                        printf '[{"id":"i2","share_id":"s2","content":{"title":"Beta","content":{"Login":{"username":"u2","password":"p2"}}}}]\\n'
                        ;;
                esac
                ;;
            *)
                printf '{}'
                ;;
        esac
        """

        let cliURL = try writeExecutableScript(script, in: dir)
        let cliPath = cliURL.path
        let service = ProtonPassCLIService()

        let output = try runAsync(timeoutSeconds: 15) {
            async let fetchTask = service.fetchAllVaultsAndItems(cliPath: cliPath, includeAccountEmail: true)
            async let infoTask1 = service.checkSession(cliPath: cliPath)
            async let infoTask2 = service.checkSession(cliPath: cliPath)
            return SerialFetchTestOutput(
                fetchResult: try await fetchTask,
                email1: try await infoTask1,
                email2: try await infoTask2
            )
        }
        let fetchResult = output.fetchResult
        let email1 = output.email1
        let email2 = output.email2

        expectFalse(
            FileManager.default.fileExists(atPath: overlapFile),
            "concurrent pass-cli invocations overlapped"
        )
        expectEqual(fetchResult.vaults.map(\.shareId), ["s1", "s2"])
        expectEqual(fetchResult.items.map(\.title), ["Alpha", "Beta"])
        expectEqual(fetchResult.accountEmail, "serial@proton.me")
        expectEqual(email1, "serial@proton.me")
        expectEqual(email2, "serial@proton.me")

        let logText = (try? String(contentsOfFile: countFile, encoding: .utf8)) ?? ""
        let lines = logText.split(whereSeparator: \.isNewline)
        expectEqual(lines.count, 7, "expected vault list + share list + info + 2 item lists + 2 checkSession calls")
    }

    func testCancellingCallerAfterLaunchDoesNotKillRunningCLIProcess() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("protonpass-cancel-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockDir = dir.appendingPathComponent("running.lock").path
        let overlapFile = dir.appendingPathComponent("overlap.flag").path
        let startedFile = dir.appendingPathComponent("started.flag").path
        let committedFile = dir.appendingPathComponent("committed.flag").path

        let script = """
        #!/bin/sh
        if ! mkdir "\(lockDir)" 2>/dev/null; then
            echo "OVERLAP" > "\(overlapFile)"
            exit 1
        fi
        trap 'rmdir "\(lockDir)" 2>/dev/null || true' EXIT
        if [ ! -f "\(committedFile)" ]; then
            echo "started" > "\(startedFile)"
            sleep 0.25
            echo "COMMITTED" > "\(committedFile)"
        fi
        printf '{"email":"survived@proton.me"}\\n'
        """

        let cliURL = try writeExecutableScript(script, in: dir)
        let cliPath = cliURL.path
        let startedURL = URL(fileURLWithPath: startedFile)
        let service = ProtonPassCLIService()

        let task1 = Task.detached {
            try await service.checkSession(cliPath: cliPath)
        }

        expectTrue(waitForFile(startedURL), "first CLI process did not start in time")

        task1.cancel()
        let task1Outcome: String = try runAsync(timeoutSeconds: 5) {
            do {
                _ = try await task1.value
                return "succeeded"
            } catch is CancellationError {
                return "cancelled"
            }
        }
        expectEqual(task1Outcome, "cancelled", "cancelled caller should immediately receive CancellationError")

        // Immediately start a second CLI call: it must wait on the serial gate until the first
        // already-launched process finishes committing and exits, without overlapping.
        let secondEmail = try runAsync(timeoutSeconds: 5) {
            try await service.checkSession(cliPath: cliPath)
        }

        expectEqual(secondEmail, "survived@proton.me")
        expectFalse(
            FileManager.default.fileExists(atPath: overlapFile),
            "second CLI process overlapped with finishing cancelled process"
        )
        let committed = (try? String(contentsOfFile: committedFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        expectEqual(committed, "COMMITTED", "already-launched CLI process must finish its write instead of being killed")
    }

    func testCancellingQueuedWaiterDoesNotLeakSerialGate() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("protonpass-queue-cancel-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let startedFile = dir.appendingPathComponent("started.flag").path
        let countFile = dir.appendingPathComponent("invocations.log").path

        let script = """
        #!/bin/sh
        echo "started" > "\(startedFile)"
        echo "run" >> "\(countFile)"
        sleep 0.18
        printf '{"email":"queued@proton.me"}\\n'
        """

        let cliURL = try writeExecutableScript(script, in: dir)
        let cliPath = cliURL.path
        let startedURL = URL(fileURLWithPath: startedFile)
        let service = ProtonPassCLIService()

        let task1 = Task.detached {
            try await service.checkSession(cliPath: cliPath)
        }
        expectTrue(waitForFile(startedURL), "holding process did not start in time")

        let queuedTask = Task.detached {
            try await service.checkSession(cliPath: cliPath)
        }
        // Give queuedTask a moment to enter the serial gate queue, then cancel it before launch.
        Thread.sleep(forTimeInterval: 0.04)
        queuedTask.cancel()

        let queuedOutcome: String = try runAsync(timeoutSeconds: 5) {
            do {
                _ = try await queuedTask.value
                return "succeeded"
            } catch is CancellationError {
                return "cancelled"
            }
        }
        expectEqual(queuedOutcome, "cancelled")

        let emails = try runAsync(timeoutSeconds: 5) {
            let first = try await task1.value
            let third = try await service.checkSession(cliPath: cliPath)
            return StringPairTestOutput(first: first, second: third)
        }
        expectEqual(emails.first, "queued@proton.me")
        expectEqual(emails.second, "queued@proton.me")

        let logText = (try? String(contentsOfFile: countFile, encoding: .utf8)) ?? ""
        let lines = logText.split(whereSeparator: \.isNewline)
        expectEqual(lines.count, 2, "cancelled queued waiter must never launch a subprocess")
    }

    // MARK: - Registry

    static var allTests: [(name: String, run: (ProtonPassTestSuite) -> () throws -> Void)] {
        [
            ("testParseVaultsRawArray", ProtonPassTestSuite.testParseVaultsRawArray),
            ("testParseVaultsWrapperObject", ProtonPassTestSuite.testParseVaultsWrapperObject),
            ("testParseVaultsInvalidOutputThrows", ProtonPassTestSuite.testParseVaultsInvalidOutputThrows),
            ("testParseShareIDs", ProtonPassTestSuite.testParseShareIDs),
            ("testParseItemListWrapperAndSkipping", ProtonPassTestSuite.testParseItemListWrapperAndSkipping),
            ("testParseLoginItemFullDetail", ProtonPassTestSuite.testParseLoginItemFullDetail),
            ("testParseItemDateFormats", ProtonPassTestSuite.testParseItemDateFormats),
            ("testParseItemDetailWrapperAndOverrides", ProtonPassTestSuite.testParseItemDetailWrapperAndOverrides),
            ("testParseCreditCardItem", ProtonPassTestSuite.testParseCreditCardItem),
            ("testParseSecureNoteItem", ProtonPassTestSuite.testParseSecureNoteItem),
            ("testLoginNoteIsConcealedAndNotSearchable", ProtonPassTestSuite.testLoginNoteIsConcealedAndNotSearchable),
            ("testParseIdentityItem", ProtonPassTestSuite.testParseIdentityItem),
            ("testParseWifiItem", ProtonPassTestSuite.testParseWifiItem),
            ("testParseSshKeyItem", ProtonPassTestSuite.testParseSshKeyItem),
            ("testParseAliasItem", ProtonPassTestSuite.testParseAliasItem),
            ("testParseSummaryOnlyItems", ProtonPassTestSuite.testParseSummaryOnlyItems),
            ("testParseTOTPCodes", ProtonPassTestSuite.testParseTOTPCodes),
            ("testCopyFieldTotpParameters", ProtonPassTestSuite.testCopyFieldTotpParameters),
            ("testRFC6238SHA1Vectors", ProtonPassTestSuite.testRFC6238SHA1Vectors),
            ("testRFC6238SHA256Vectors", ProtonPassTestSuite.testRFC6238SHA256Vectors),
            ("testRFC6238SHA512Vectors", ProtonPassTestSuite.testRFC6238SHA512Vectors),
            ("testTenDigitTOTPDoesNotOverflow", ProtonPassTestSuite.testTenDigitTOTPDoesNotOverflow),
            ("testTOTPRemainingSecondsAndFormatting", ProtonPassTestSuite.testTOTPRemainingSecondsAndFormatting),
            ("testTOTPParseOtpauthURI", ProtonPassTestSuite.testTOTPParseOtpauthURI),
            ("testTOTPParseRawBase32", ProtonPassTestSuite.testTOTPParseRawBase32),
            ("testTOTPInvalidInputReturnsNil", ProtonPassTestSuite.testTOTPInvalidInputReturnsNil),
            ("testCachedFallbackTOTPValidity", ProtonPassTestSuite.testCachedFallbackTOTPValidity),
            ("testSearchTierRanking", ProtonPassTestSuite.testSearchTierRanking),
            ("testSearchMultiTokenAnd", ProtonPassTestSuite.testSearchMultiTokenAnd),
            ("testSearchExcludesSecretsForCardAndIdentity", ProtonPassTestSuite.testSearchExcludesSecretsForCardAndIdentity),
            ("testSearchCategoryFiltering", ProtonPassTestSuite.testSearchCategoryFiltering),
            ("testSearchVaultFiltering", ProtonPassTestSuite.testSearchVaultFiltering),
            ("testSearchEmptyQueryOrdering", ProtonPassTestSuite.testSearchEmptyQueryOrdering),
            ("testFrontmostAppBoostPromotesLogin", ProtonPassTestSuite.testFrontmostAppBoostPromotesLogin),
            ("testIgnoredAppsDoNotBoost", ProtonPassTestSuite.testIgnoredAppsDoNotBoost),
            ("testFrontmostAppBoostTiers", ProtonPassTestSuite.testFrontmostAppBoostTiers),
            ("testClassifyErrorNotInstalledVsCommandFailed", ProtonPassTestSuite.testClassifyErrorNotInstalledVsCommandFailed),
            ("testClassifyErrorCategories", ProtonPassTestSuite.testClassifyErrorCategories),
            ("testItemHelpers", ProtonPassTestSuite.testItemHelpers),
            ("testTOTPRejectsHotpAndInvalidPeriod", ProtonPassTestSuite.testTOTPRejectsHotpAndInvalidPeriod),
            ("testTOTPAlgorithmNormalization", ProtonPassTestSuite.testTOTPAlgorithmNormalization),
            ("testExtractProtonLoginURLStripsTrailingPunctuation", ProtonPassTestSuite.testExtractProtonLoginURLStripsTrailingPunctuation),
            ("testDecodeUTF8ChunkKeepsSplitCharacters", ProtonPassTestSuite.testDecodeUTF8ChunkKeepsSplitCharacters),
            ("testAmexCardFormatting", ProtonPassTestSuite.testAmexCardFormatting),
            ("testSearchBlobNeverContainsNoteBodiesOrFreeTextValues", ProtonPassTestSuite.testSearchBlobNeverContainsNoteBodiesOrFreeTextValues),
            ("testPrecomputedSearchFieldsAndMatching", ProtonPassTestSuite.testPrecomputedSearchFieldsAndMatching),
            ("testBrowserHostMatchingBoostsLogins", ProtonPassTestSuite.testBrowserHostMatchingBoostsLogins),
            ("testItemMetadataFlagsAndVaultDetails", ProtonPassTestSuite.testItemMetadataFlagsAndVaultDetails),
            ("testResolveCLIPathRejectsDirectories", ProtonPassTestSuite.testResolveCLIPathRejectsDirectories),
            ("testFailureMessagesNeverIncludeStdout", ProtonPassTestSuite.testFailureMessagesNeverIncludeStdout),
            ("testUnsupportedSubcommandClassification", ProtonPassTestSuite.testUnsupportedSubcommandClassification),
            ("testPasswordGeneratorHonorsOptions", ProtonPassTestSuite.testPasswordGeneratorHonorsOptions),
            ("testPassphraseGenerator", ProtonPassTestSuite.testPassphraseGenerator),
            ("testOfflineCacheRoundTripAndNoSecrets", ProtonPassTestSuite.testOfflineCacheRoundTripAndNoSecrets),
            ("testOfflineCacheRejectsWrongVersionAndCorruptData", ProtonPassTestSuite.testOfflineCacheRejectsWrongVersionAndCorruptData),
            ("testOfflinePreviewFieldsAreNonSecretOnly", ProtonPassTestSuite.testOfflinePreviewFieldsAreNonSecretOnly),
            ("testCLICommandsRunSeriallyWithoutOverlap", ProtonPassTestSuite.testCLICommandsRunSeriallyWithoutOverlap),
            ("testCancellingCallerAfterLaunchDoesNotKillRunningCLIProcess", ProtonPassTestSuite.testCancellingCallerAfterLaunchDoesNotKillRunningCLIProcess),
            ("testCancellingQueuedWaiterDoesNotLeakSerialGate", ProtonPassTestSuite.testCancellingQueuedWaiterDoesNotLeakSerialGate),
        ]
    }

    /// Runs one test on a fresh suite and returns every recorded failure.
    static func execute(_ test: (ProtonPassTestSuite) -> () throws -> Void) -> [ProtonPassTestFailure] {
        let suite = ProtonPassTestSuite()
        do {
            try test(suite)()
        } catch is ProtonPassTestAbort {
            // Failure already recorded by `require`.
        } catch {
            suite.recorder.record("Unexpected error thrown: \(error)")
        }
        return suite.recorder.failures
    }
}

// MARK: - XCTest wrapper (Xcode test target)

#if !PROTONPASS_CLI_RUNNER && canImport(XCTest)
final class ProtonPassTests: XCTestCase {
    private func run(_ test: (ProtonPassTestSuite) -> () throws -> Void) {
        for failure in ProtonPassTestSuite.execute(test) {
            XCTFail(failure.message, file: failure.file, line: failure.line)
        }
    }

    func testParseVaultsRawArray() { run(ProtonPassTestSuite.testParseVaultsRawArray) }
    func testParseVaultsWrapperObject() { run(ProtonPassTestSuite.testParseVaultsWrapperObject) }
    func testParseVaultsInvalidOutputThrows() { run(ProtonPassTestSuite.testParseVaultsInvalidOutputThrows) }
    func testParseShareIDs() { run(ProtonPassTestSuite.testParseShareIDs) }
    func testParseItemListWrapperAndSkipping() { run(ProtonPassTestSuite.testParseItemListWrapperAndSkipping) }
    func testParseLoginItemFullDetail() { run(ProtonPassTestSuite.testParseLoginItemFullDetail) }
    func testParseItemDateFormats() { run(ProtonPassTestSuite.testParseItemDateFormats) }
    func testParseItemDetailWrapperAndOverrides() { run(ProtonPassTestSuite.testParseItemDetailWrapperAndOverrides) }
    func testParseCreditCardItem() { run(ProtonPassTestSuite.testParseCreditCardItem) }
    func testParseSecureNoteItem() { run(ProtonPassTestSuite.testParseSecureNoteItem) }
    func testLoginNoteIsConcealedAndNotSearchable() { run(ProtonPassTestSuite.testLoginNoteIsConcealedAndNotSearchable) }
    func testParseIdentityItem() { run(ProtonPassTestSuite.testParseIdentityItem) }
    func testParseWifiItem() { run(ProtonPassTestSuite.testParseWifiItem) }
    func testParseSshKeyItem() { run(ProtonPassTestSuite.testParseSshKeyItem) }
    func testParseAliasItem() { run(ProtonPassTestSuite.testParseAliasItem) }
    func testParseSummaryOnlyItems() { run(ProtonPassTestSuite.testParseSummaryOnlyItems) }
    func testParseTOTPCodes() { run(ProtonPassTestSuite.testParseTOTPCodes) }
    func testCopyFieldTotpParameters() { run(ProtonPassTestSuite.testCopyFieldTotpParameters) }
    func testRFC6238SHA1Vectors() { run(ProtonPassTestSuite.testRFC6238SHA1Vectors) }
    func testRFC6238SHA256Vectors() { run(ProtonPassTestSuite.testRFC6238SHA256Vectors) }
    func testRFC6238SHA512Vectors() { run(ProtonPassTestSuite.testRFC6238SHA512Vectors) }
    func testTenDigitTOTPDoesNotOverflow() { run(ProtonPassTestSuite.testTenDigitTOTPDoesNotOverflow) }
    func testTOTPRemainingSecondsAndFormatting() { run(ProtonPassTestSuite.testTOTPRemainingSecondsAndFormatting) }
    func testTOTPParseOtpauthURI() { run(ProtonPassTestSuite.testTOTPParseOtpauthURI) }
    func testTOTPParseRawBase32() { run(ProtonPassTestSuite.testTOTPParseRawBase32) }
    func testTOTPInvalidInputReturnsNil() { run(ProtonPassTestSuite.testTOTPInvalidInputReturnsNil) }
    func testCachedFallbackTOTPValidity() { run(ProtonPassTestSuite.testCachedFallbackTOTPValidity) }
    func testSearchTierRanking() { run(ProtonPassTestSuite.testSearchTierRanking) }
    func testSearchMultiTokenAnd() { run(ProtonPassTestSuite.testSearchMultiTokenAnd) }
    func testSearchExcludesSecretsForCardAndIdentity() { run(ProtonPassTestSuite.testSearchExcludesSecretsForCardAndIdentity) }
    func testSearchCategoryFiltering() { run(ProtonPassTestSuite.testSearchCategoryFiltering) }
    func testSearchVaultFiltering() { run(ProtonPassTestSuite.testSearchVaultFiltering) }
    func testSearchEmptyQueryOrdering() { run(ProtonPassTestSuite.testSearchEmptyQueryOrdering) }
    func testFrontmostAppBoostPromotesLogin() { run(ProtonPassTestSuite.testFrontmostAppBoostPromotesLogin) }
    func testIgnoredAppsDoNotBoost() { run(ProtonPassTestSuite.testIgnoredAppsDoNotBoost) }
    func testFrontmostAppBoostTiers() { run(ProtonPassTestSuite.testFrontmostAppBoostTiers) }
    func testClassifyErrorNotInstalledVsCommandFailed() { run(ProtonPassTestSuite.testClassifyErrorNotInstalledVsCommandFailed) }
    func testClassifyErrorCategories() { run(ProtonPassTestSuite.testClassifyErrorCategories) }
    func testItemHelpers() { run(ProtonPassTestSuite.testItemHelpers) }
    func testTOTPRejectsHotpAndInvalidPeriod() { run(ProtonPassTestSuite.testTOTPRejectsHotpAndInvalidPeriod) }
    func testTOTPAlgorithmNormalization() { run(ProtonPassTestSuite.testTOTPAlgorithmNormalization) }
    func testExtractProtonLoginURLStripsTrailingPunctuation() { run(ProtonPassTestSuite.testExtractProtonLoginURLStripsTrailingPunctuation) }
    func testDecodeUTF8ChunkKeepsSplitCharacters() { run(ProtonPassTestSuite.testDecodeUTF8ChunkKeepsSplitCharacters) }
    func testAmexCardFormatting() { run(ProtonPassTestSuite.testAmexCardFormatting) }
    func testSearchBlobNeverContainsNoteBodiesOrFreeTextValues() { run(ProtonPassTestSuite.testSearchBlobNeverContainsNoteBodiesOrFreeTextValues) }
    func testPrecomputedSearchFieldsAndMatching() { run(ProtonPassTestSuite.testPrecomputedSearchFieldsAndMatching) }
    func testBrowserHostMatchingBoostsLogins() { run(ProtonPassTestSuite.testBrowserHostMatchingBoostsLogins) }
    func testItemMetadataFlagsAndVaultDetails() { run(ProtonPassTestSuite.testItemMetadataFlagsAndVaultDetails) }
    func testResolveCLIPathRejectsDirectories() { run(ProtonPassTestSuite.testResolveCLIPathRejectsDirectories) }
    func testFailureMessagesNeverIncludeStdout() { run(ProtonPassTestSuite.testFailureMessagesNeverIncludeStdout) }
    func testUnsupportedSubcommandClassification() { run(ProtonPassTestSuite.testUnsupportedSubcommandClassification) }
    func testPasswordGeneratorHonorsOptions() { run(ProtonPassTestSuite.testPasswordGeneratorHonorsOptions) }
    func testPassphraseGenerator() { run(ProtonPassTestSuite.testPassphraseGenerator) }
    func testOfflineCacheRoundTripAndNoSecrets() { run(ProtonPassTestSuite.testOfflineCacheRoundTripAndNoSecrets) }
    func testOfflineCacheRejectsWrongVersionAndCorruptData() { run(ProtonPassTestSuite.testOfflineCacheRejectsWrongVersionAndCorruptData) }
    func testOfflinePreviewFieldsAreNonSecretOnly() { run(ProtonPassTestSuite.testOfflinePreviewFieldsAreNonSecretOnly) }
    func testCLICommandsRunSeriallyWithoutOverlap() { run(ProtonPassTestSuite.testCLICommandsRunSeriallyWithoutOverlap) }
    func testCancellingCallerAfterLaunchDoesNotKillRunningCLIProcess() { run(ProtonPassTestSuite.testCancellingCallerAfterLaunchDoesNotKillRunningCLIProcess) }
    func testCancellingQueuedWaiterDoesNotLeakSerialGate() { run(ProtonPassTestSuite.testCancellingQueuedWaiterDoesNotLeakSerialGate) }
}
#endif

// MARK: - Standalone CLI runner

#if PROTONPASS_CLI_RUNNER
@main
enum ProtonPassTestRunner {
    static func main() {
        var passed = 0
        var failedNames: [String] = []

        for test in ProtonPassTestSuite.allTests {
            let failures = ProtonPassTestSuite.execute(test.run)
            if failures.isEmpty {
                passed += 1
                print("PASS  \(test.name)")
            } else {
                failedNames.append(test.name)
                print("FAIL  \(test.name)")
                for failure in failures {
                    print("      \(failure.file):\(failure.line): \(failure.message)")
                }
            }
        }

        let total = passed + failedNames.count
        print("")
        print("Proton Pass tests: \(passed)/\(total) passed, \(failedNames.count) failed")
        if !failedNames.isEmpty {
            print("Failed: \(failedNames.joined(separator: ", "))")
            exit(1)
        }
        exit(0)
    }
}
#endif
