import Foundation
import Security

private var failures: [String] = []

private func check(_ condition: Bool, _ message: String, line: UInt = #line) {
    if !condition {
        failures.append("FAIL [line \(line)]: \(message)")
    }
}

private func runKeychainDBTests() {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("playcover_kc_test_\(UUID().uuidString)", isDirectory: true)
    let dbURL = tmpDir.appendingPathComponent("nested/PlayChain.db", isDirectory: false)
    defer {
        PlayKeychainDB.customDBURLOverride = nil
        try? FileManager.default.removeItem(at: tmpDir)
    }

    PlayKeychainDB.customDBURLOverride = dbURL
    let db = PlayKeychainDB.shared

    // 1. Fresh non-existent DB should create tables on first insert (regression test for !alreadyCreated bug).
    let secretText = "token-αβγ-测试'value"
    let firstAttrs: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "svc'quote;DROP TABLE genp;--",
        kSecAttrAccount as String: "acct'1",
        kSecValueData as String: Data(secretText.utf8)
    ]
    let res1 = db.insertItem(firstAttrs as NSDictionary)
    switch res1 {
    case .inserted:
        break
    default:
        check(false, "First insert into brand new DB should succeed, got \(res1)")
    }
    check(FileManager.default.fileExists(atPath: dbURL.path), "DB file should exist after first insert")

    // 2. Duplicate primary key should return .duplicate (so PlayKeychain.add can return errSecDuplicateItem).
    let resDup = db.insertItem(firstAttrs as NSDictionary)
    switch resDup {
    case .duplicate:
        break
    default:
        check(false, "Duplicate primary key insert should return .duplicate, got \(resDup)")
    }

    // 3. Query with special quotes + read UTF-8 / binary data back.
    let q1 = db.query([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "svc'quote;DROP TABLE genp;--",
        kSecAttrAccount as String: "acct'1"
    ] as NSDictionary)
    check(q1?.count == 1, "Expected 1 row for quote query, got \(String(describing: q1?.count))")
    if let data = q1?.first?[kSecValueData] as? Data {
        check(String(data: data, encoding: .utf8) == secretText, "UTF-8 payload roundtrip mismatch")
    } else {
        check(false, "Missing kSecValueData from query result")
    }

    // 4. Update with parameterized WHERE clause (omitting kSecAttrAccessGroup).
    let updatedData = Data("updated-val".utf8)
    let updated = db.update([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "svc'quote;DROP TABLE genp;--",
        kSecAttrAccount as String: "acct'1",
        kSecValueData as String: updatedData
    ] as NSDictionary)
    check(updated, "Update should succeed")

    // Re-inserting after update() must still return .duplicate (update() must not reset primary column to NULL).
    let resDupAfterUpdate = db.insertItem(firstAttrs as NSDictionary)
    switch resDupAfterUpdate {
    case .duplicate:
        break
    default:
        check(false, "Duplicate insert after update() should still return .duplicate, got \(resDupAfterUpdate)")
    }

    let qUpdated = db.query([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "svc'quote;DROP TABLE genp;--",
        kSecAttrAccount as String: "acct'1"
    ] as NSDictionary)
    check(qUpdated?.count == 1, "Expected exactly 1 row after update, got \(String(describing: qUpdated?.count))")
    check((qUpdated?.first?[kSecValueData] as? Data) == updatedData, "Updated value should persist")

    // 5. Empty 0-byte Data() roundtrip must return empty Data() rather than nil/NULL.
    let emptyDataAttrs: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "empty-service",
        kSecAttrAccount as String: "empty-acct",
        kSecValueData as String: Data()
    ]
    let emptyInsert = db.insertItem(emptyDataAttrs as NSDictionary)
    switch emptyInsert {
    case .inserted:
        break
    default:
        check(false, "Empty Data insert failed: \(emptyInsert)")
    }
    let qEmpty = db.query([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "empty-service",
        kSecAttrAccount as String: "empty-acct"
    ] as NSDictionary)
    check(qEmpty?.count == 1, "Expected 1 row for empty Data query")
    check((qEmpty?.first?[kSecValueData] as? Data) == Data(), "Empty Data should roundtrip cleanly without becoming nil")

    // 6. Non-UTF8 binary data in primary column & value (used to force-unwrap String! and crash).
    let rawBinaryKey = Data([0xFF, 0x00, 0xFE, 0x80, 0x27, 0x99])
    let rawBinaryVal = Data([0x00, 0x01, 0xAB, 0xCD])
    let binRes = db.insertItem([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "bin-service",
        kSecAttrAccount as String: rawBinaryKey,
        kSecValueData as String: rawBinaryVal
    ] as NSDictionary)
    switch binRes {
    case .inserted:
        break
    default:
        check(false, "Binary primary key insert failed: \(binRes)")
    }

    let qBin = db.query([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "bin-service",
        kSecAttrAccount as String: rawBinaryKey
    ] as NSDictionary)
    check(qBin?.count == 1, "Expected 1 row for binary Data primary key query")
    check((qBin?.first?[kSecValueData] as? Data) == rawBinaryVal, "Binary value roundtrip mismatch")

    // 7. Delete should return true (SQLITE_DONE) and remove row.
    let deleted = db.delete([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "bin-service",
        kSecAttrAccount as String: rawBinaryKey
    ] as NSDictionary)
    check(deleted, "Delete should return true on SQLITE_DONE")

    let qAfterDel = db.query([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "bin-service",
        kSecAttrAccount as String: rawBinaryKey
    ] as NSDictionary)
    check((qAfterDel?.count ?? -1) == 0, "Deleted item should not be returned by query")
}

private func runSandboxLogicTests() {
    let tmpRecDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("playcover_rec_test_\(UUID().uuidString)", isDirectory: true)
    defer {
        SessionDiscovery.recordingsDirOverride = nil
        try? FileManager.default.removeItem(at: tmpRecDir)
    }
    SessionDiscovery.recordingsDirOverride = tmpRecDir

    // 1. Canonicalization & validation
    check(SandboxValidation.canonicalizeName("P1") == .success("p1"), "Uppercase name should fold to lowercase")
    check(SandboxValidation.canonicalizeName("qa_acc-01.us") == .success("qa_acc-01.us"), "Valid name rejected")
    check(SandboxValidation.canonicalizeName("default") == .failure(.reservedDefault), "'default' must be reserved")
    check(SandboxValidation.canonicalizeName("DEFAULT") == .failure(.reservedDefault), "'DEFAULT' must be reserved")
    check(
        SandboxValidation.canonicalizeName("default", allowReservedDefault: true) == .success("default"),
        "'default' should be allowed when filtering"
    )
    for bad in ["", "../escape", "a..b", ".dotstart", "bad/slash", "has space", String(repeating: "a", count: 65)] {
        if case .success = SandboxValidation.canonicalizeName(bad) {
            check(false, "Invalid sandbox name '\(bad)' unexpectedly accepted")
        }
    }

    check(SandboxValidation.isValidBundleId("com.example.game"), "Valid bundleId rejected")
    for badBid in ["", ".", "..", ".com.example", "com.example.", "com.example/../evil", "com/example/game", "---"] {
        check(!SandboxValidation.isValidBundleId(badBid), "Invalid bundleId '\(badBid)' unexpectedly accepted")
    }

    check(
        SandboxValidation.cloneBundleId(original: "com.example.game", canonicalName: "p1")
            == "com.example.game.pcprofile.p1",
        "Clone bundle ID format mismatch"
    )

    // Container path boundary validation
    let fakeContainers = FileManager.default.temporaryDirectory.appendingPathComponent("FakeContainers", isDirectory: true)
    check(
        SandboxValidation.validateContainerPath(
            containerURL: fakeContainers.appendingPathComponent("com.example.game.pcprofile.p1"),
            containersRoot: fakeContainers,
            expectedCloneBundleId: "com.example.game.pcprofile.p1"
        ),
        "Valid clone container path rejected"
    )
    check(
        !SandboxValidation.validateContainerPath(
            containerURL: fakeContainers.appendingPathComponent("com.example.game"),
            containersRoot: fakeContainers,
            expectedCloneBundleId: "com.example.game"
        ),
        "Primary non-profile container unexpectedly accepted"
    )
    check(
        !SandboxValidation.validateContainerPath(
            containerURL: fakeContainers.appendingPathComponent("com.example.other.pcprofile.p1"),
            containersRoot: fakeContainers,
            expectedCloneBundleId: "com.example.game.pcprofile.p1"
        ),
        "Mismatched container name unexpectedly accepted"
    )

    // Executable prefix boundary check
    check(
        SandboxValidation.isExecutablePathInsideApp(
            executablePath: "/tmp/Sandboxes/com.ex/p1/App/Game.app/Hidden",
            appPrefix: "/tmp/Sandboxes/com.ex/p1/App"
        ),
        "Valid sandbox executable path rejected"
    )
    check(
        !SandboxValidation.isExecutablePathInsideApp(
            executablePath: "/tmp/Sandboxes/com.ex/p1/App2/Game.app/Hidden",
            appPrefix: "/tmp/Sandboxes/com.ex/p1/App"
        ),
        "Prefix escape .../App2 unexpectedly accepted for .../App"
    )

    // 2. Session filtering across primary + multiple sandboxes + other apps
    let records = [
        AgentSessionRecord(
            pid: 101, bundleId: "com.example.game", runtimeBundleId: "com.example.game",
            appName: "Game", port: 5001, startedAt: "2026-12-10T00:00:00Z",
            sandbox: nil, sandboxRoot: nil, launchId: nil
        ),
        AgentSessionRecord(
            pid: 102, bundleId: "com.example.game", runtimeBundleId: "com.example.game.pcprofile.p1",
            appName: "Game [p1]", port: 5002, startedAt: "2026-12-10T00:00:01Z",
            sandbox: "p1", sandboxRoot: "/tmp/p1", launchId: "L1"
        ),
        AgentSessionRecord(
            pid: 103, bundleId: "com.example.game", runtimeBundleId: "com.example.game.pcprofile.p2",
            appName: "Game [p2]", port: 5003, startedAt: "2026-12-10T00:00:02Z",
            sandbox: "p2", sandboxRoot: "/tmp/p2", launchId: "L2"
        ),
        AgentSessionRecord(
            pid: 104, bundleId: "com.other.app", runtimeBundleId: "com.other.app.pcprofile.p1",
            appName: "Other [p1]", port: 5004, startedAt: "2026-12-10T00:00:03Z",
            sandbox: "p1", sandboxRoot: "/tmp/other-p1", launchId: "L3"
        )
    ]

    let onlyDefault = SessionFilter.filter(records: records, bundleId: "com.example.game", sandbox: "default", pid: nil)
    check(onlyDefault.map(\.pid) == [101], "Expected only primary PID 101 for --sandbox default")

    let p1Game = SessionFilter.filter(records: records, bundleId: "com.example.game", sandbox: "P1", pid: nil)
    check(p1Game.map(\.pid) == [102], "Expected PID 102 for case-folded sandbox P1")

    let allP1 = SessionFilter.filter(records: records, bundleId: nil, sandbox: "p1", pid: nil)
    check(allP1.map(\.pid) == [102, 104], "Expected [102, 104] for --sandbox p1 across bundles")

    let byPid = SessionFilter.filter(records: records, bundleId: nil, sandbox: nil, pid: 103)
    check(byPid.map(\.pid) == [103], "Expected [103] for --pid 103")

    // 3. Backward-compatible decoding of legacy session JSON without sandbox fields
    let legacyJSON = """
    {
      "appName": "Legacy",
      "bundleId": "com.legacy.app",
      "pid": 888,
      "port": 41234,
      "startedAt": "2026-12-01T10:00:00Z"
    }
    """
    let decodedLegacy = try? JSONDecoder().decode(AgentSessionRecord.self, from: Data(legacyJSON.utf8))
    check(decodedLegacy?.pid == 888 && decodedLegacy?.sandbox == nil && decodedLegacy?.launchId == nil,
          "Legacy session JSON should decode cleanly with nil optional fields")

    // 4. SandboxMeta roundtrip
    let meta = SandboxMeta(
        schemaVersion: 1,
        name: "p1",
        bundleId: "com.example.game",
        cloneBundleId: "com.example.game.pcprofile.p1",
        idfvUUID: "11111111-2222-3333-4444-555555555555",
        spoofBundleId: true,
        baseAppFingerprint: "100:200:1.0:1:abcd",
        createdAt: "2026-12-10T00:00:00Z",
        lastLaunchedAt: "2026-12-10T00:00:00Z"
    )
    if let encoded = try? JSONEncoder().encode(meta),
       let decodedMeta = try? JSONDecoder().decode(SandboxMeta.self, from: encoded) {
        check(decodedMeta == meta, "SandboxMeta JSON roundtrip mismatch")
    } else {
        check(false, "SandboxMeta JSON roundtrip failed")
    }

    // 5. Concurrent pending recording outputs keyed by PID should not collide (written in temp override dir).
    let pid1: Int32 = 999101
    let pid2: Int32 = 999102
    SessionDiscovery.savePendingRecording(pid: pid1, recordingId: "r1", desiredOutput: "/tmp/out1.mp4")
    SessionDiscovery.savePendingRecording(pid: pid2, recordingId: "r2", desiredOutput: "/tmp/out2.mp4")
    check(SessionDiscovery.consumePendingOutput(pid: pid1, recordingId: "r1") == "/tmp/out1.mp4",
          "PID1 pending recording output mismatch")
    check(SessionDiscovery.consumePendingOutput(pid: pid2, recordingId: "r2") == "/tmp/out2.mp4",
          "PID2 pending recording output mismatch")
}

@main
struct SandboxUnitTestRunner {
    static func main() {
        runKeychainDBTests()
        runSandboxLogicTests()

        if failures.isEmpty {
            print("ALL_SANDBOX_UNIT_TESTS_PASSED")
        } else {
            for msg in failures {
                fputs(msg + "\n", stderr)
            }
            exit(1)
        }
    }
}
