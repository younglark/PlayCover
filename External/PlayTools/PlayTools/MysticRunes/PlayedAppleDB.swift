//
//  PlayedAppleBackend.swift
//  PlayTools
//
//  Created by Ryu-ga on 2/20/24.
//

import Foundation
import Security
import SQLite3

enum PlayKeychainInsertResult {
    case inserted(NSMutableDictionary)
    case duplicate
    case failed
}

class PlayKeychainDB: NSObject {
    public static let shared = PlayKeychainDB()

    #if !os(iOS)
    /// Optional override used by unit tests running on macOS without a full PlayTools container.
    public static var customDBURLOverride: URL?
    #endif

    private static let emptyBlobSentinel: UInt8 = 0
    private var dbLock: DispatchSemaphore = .init(value: 1)
    private var dbVersion: Int32 = 1

    private static func logDebug(_ message: String) {
        #if os(iOS)
        PlayKeychain.debugLogger(message)
        #endif
    }

    private func buildWhereClause(
        for attributes: NSDictionary,
        columns: [CFString]
    ) -> (sql: String, values: [CFTypeRef])? {
        var clauses: [String] = []
        var values: [CFTypeRef] = []

        for column in columns {
            guard let attr = attributes[column] else { continue }
            clauses.append("\(column) = ?")
            values.append(attr as CFTypeRef)
        }

        guard !clauses.isEmpty else { return nil }
        return (clauses.joined(separator: " AND "), values)
    }

    func query(_ attributes: NSDictionary) -> [NSMutableDictionary]? {
        guard let tableName = attributes[kSecClass] as? String,
              let primaryColumns = PlayedAppleDBConstants.primaries[tableName as CFString],
              let whereClause = buildWhereClause(for: attributes, columns: primaryColumns) else {
            return nil
        }

        let selectLimit = attributes[kSecMatchLimit] as? String == kSecMatchLimitOne as String ? 1 : Int.max
        let selectQuery = "SELECT * FROM \(tableName) WHERE \(whereClause.sql) LIMIT \(selectLimit)"

        return withDB { sqlite3DB -> [NSMutableDictionary]? in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(sqlite3DB, selectQuery, -1, &stmt, nil) == SQLITE_OK,
                  let stmt = stmt else {
                Self.logDebug("Failed query \(selectQuery)")
                Self.logDebug("Failed to query to db table: \(String(cString: sqlite3_errmsg(sqlite3DB)))")
                return nil
            }

            for (index, value) in whereClause.values.enumerated()
            where !encodeData(stmt: stmt, index: Int32(index + 1), value: value) {
                Self.logDebug("Failed to bind query parameter at index \(index + 1)")
                return nil
            }

            var dictArr: [NSMutableDictionary] = []
            while sqlite3_step(stmt) == SQLITE_ROW && dictArr.count < selectLimit {
                let newDict: NSMutableDictionary = [:]
                newDict[kSecClass] = tableName
                newDict[kSecAttrSynchronizable] = attributes[kSecAttrSynchronizable]
                let columns = sqlite3_column_count(stmt)
                for index in 0..<columns {
                    let name = String(cString: sqlite3_column_name(stmt, index))
                    if let value = decodeData(stmt: stmt, index: index) {
                        newDict[name] = value
                    }
                }
                dictArr.append(newDict)
            }
            return dictArr
        } ?? nil
    }

    func insertItem(_ attributes: NSDictionary) -> PlayKeychainInsertResult {
        guard let tableName = attributes[kSecClass] as? String,
              let primaryColumns = PlayedAppleDBConstants.primaries[tableName as CFString],
              let secondaryColumns = PlayedAppleDBConstants.attributes[tableName as CFString] else {
            return .failed
        }

        var columnsQuery = primaryColumns.map { "\($0)" }
        columnsQuery.append(contentsOf: secondaryColumns.compactMap {
            attributes[$0] != nil ? "\($0)" : nil
        })
        columnsQuery.append(contentsOf: PlayedAppleDBConstants.values.compactMap {
            attributes[$0] != nil ? "\($0)" : nil
        })

        let insertValues: [CFTypeRef] = columnsQuery.map { column in
            if let value = attributes[column] {
                return value as CFTypeRef
            }
            // SQLite treats NULLs as distinct inside composite PRIMARY KEYs;
            // default omitted primary columns to "" so duplicate inserts enforce uniqueness.
            return "" as CFString
        }
        let insertColumns = columnsQuery.joined(separator: ", ")
        let insertPlaceholders = Array(repeating: "?", count: insertValues.count).joined(separator: ", ")
        let insertQuery = "INSERT INTO \(tableName) (\(insertColumns)) VALUES (\(insertPlaceholders))"

        let newDict: NSMutableDictionary = [:]
        newDict[kSecClassKey] = tableName
        for column in columnsQuery {
            newDict[column] = attributes[column]
        }

        return withDB { sqlite3DB -> PlayKeychainInsertResult in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(sqlite3DB, insertQuery, -1, &stmt, nil) == SQLITE_OK,
                  let stmt = stmt else {
                let errorMessage = String(cString: sqlite3_errmsg(sqlite3DB))
                Self.logDebug("Failed query \(insertQuery)")
                Self.logDebug("Failed to make query: \(errorMessage)")
                return .failed
            }

            for (index, value) in insertValues.enumerated()
            where !encodeData(stmt: stmt, index: Int32(index + 1), value: value) {
                let errorMessage = String(cString: sqlite3_errmsg(sqlite3DB))
                Self.logDebug("Failed to insert into db: \(errorMessage)")
                return .failed
            }

            let stepResult = sqlite3_step(stmt)
            if stepResult == SQLITE_DONE {
                return .inserted(newDict)
            }
            let extCode = sqlite3_extended_errcode(sqlite3DB)
            let primaryKeyConstraint = SQLITE_CONSTRAINT | (6 << 8)
            let uniqueConstraint = SQLITE_CONSTRAINT | (8 << 8)
            if extCode == primaryKeyConstraint ||
                extCode == uniqueConstraint ||
                stepResult == SQLITE_CONSTRAINT {
                return .duplicate
            }
            let errorMessage = String(cString: sqlite3_errmsg(sqlite3DB))
            Self.logDebug("Failed step on insert (\(stepResult)): \(errorMessage)")
            return .failed
        } ?? .failed
    }

    func insert(_ attributes: NSDictionary) -> NSMutableDictionary? {
        switch insertItem(attributes) {
        case .inserted(let dict):
            return dict
        case .duplicate, .failed:
            return nil
        }
    }

    func update(_ attributes: NSDictionary) -> Bool {
        guard let tableName = attributes[kSecClass] as? String,
              let primaryColumns = PlayedAppleDBConstants.primaries[tableName as CFString],
              let secondaryColumns = PlayedAppleDBConstants.attributes[tableName as CFString],
              let whereClause = buildWhereClause(for: attributes, columns: primaryColumns) else {
            return false
        }

        var columnsQuery = primaryColumns.map { "\($0)" }
        columnsQuery.append(contentsOf: secondaryColumns.compactMap {
            attributes[$0] != nil ? "\($0)" : nil
        })
        columnsQuery.append(contentsOf: PlayedAppleDBConstants.values.compactMap {
            attributes[$0] != nil ? "\($0)" : nil
        })

        let updateValues: [CFTypeRef] = columnsQuery.map { column in
            if let value = attributes[column] {
                return value as CFTypeRef
            }
            // Match insertItem(): keep omitted primary columns as "" so SQLite preserves uniqueness.
            return "" as CFString
        }
        let updateColumns = columnsQuery.map { "\($0) = ?" }.joined(separator: ", ")
        let updateQuery = "UPDATE \(tableName) SET \(updateColumns) WHERE \(whereClause.sql)"
        let allValues = updateValues + whereClause.values

        return withDB { sqlite3DB -> Bool in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(sqlite3DB, updateQuery, -1, &stmt, nil) == SQLITE_OK,
                  let stmt = stmt else {
                let errorMessage = String(cString: sqlite3_errmsg(sqlite3DB))
                Self.logDebug("Failed query \(updateQuery)")
                Self.logDebug("Failed to make query: \(errorMessage)")
                return false
            }

            for (index, value) in allValues.enumerated()
            where !encodeData(stmt: stmt, index: Int32(index + 1), value: value) {
                let errorMessage = String(cString: sqlite3_errmsg(sqlite3DB))
                Self.logDebug("Failed to update into db: \(errorMessage)")
                return false
            }

            return sqlite3_step(stmt) == SQLITE_DONE
        } ?? false
    }

    func delete(_ attributes: NSDictionary) -> Bool {
        guard let tableName = attributes[kSecClass] as? String,
              let primaryColumns = PlayedAppleDBConstants.primaries[tableName as CFString],
              let whereClause = buildWhereClause(for: attributes, columns: primaryColumns) else {
            return false
        }

        let deleteQuery = "DELETE FROM \(tableName) WHERE \(whereClause.sql)"

        return withDB { sqlite3DB -> Bool in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(sqlite3DB, deleteQuery, -1, &stmt, nil) == SQLITE_OK,
                  let stmt = stmt else {
                let errorMessage = String(cString: sqlite3_errmsg(sqlite3DB))
                Self.logDebug("Failed query \(deleteQuery)")
                Self.logDebug("Failed to delete items from db table: \(errorMessage)")
                return false
            }

            for (index, value) in whereClause.values.enumerated()
            where !encodeData(stmt: stmt, index: Int32(index + 1), value: value) {
                let errorMessage = String(cString: sqlite3_errmsg(sqlite3DB))
                Self.logDebug("Failed to bind delete parameter: \(errorMessage)")
                return false
            }

            return sqlite3_step(stmt) == SQLITE_DONE
        } ?? false
    }

    private func currentSchemaVersion(_ sqlite3DB: OpaquePointer) -> Int32 {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(sqlite3DB, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK,
              let stmt = stmt,
              sqlite3_step(stmt) == SQLITE_ROW else {
            return 0
        }
        return sqlite3_column_int(stmt, 0)
    }

    private func structDB(_ sqlite3DB: OpaquePointer) -> Bool {
        if currentSchemaVersion(sqlite3DB) >= dbVersion {
            return true
        }

        for (key, value) in PlayedAppleDBConstants.primaries {
            var columns: [CFString] = value
            columns.append(contentsOf: PlayedAppleDBConstants.attributes[key]!)
            columns.append(contentsOf: PlayedAppleDBConstants.values)
            let columnsSetting = columns.map { "\($0) TEXT" }.joined(separator: ", ")
            let primaryKeysSetting = "PRIMARY KEY (\(value.map { "\($0)" }.joined(separator: ", ")))"
            let createTableQuery = "CREATE TABLE IF NOT EXISTS \(key) (\(columnsSetting), \(primaryKeysSetting));"
            guard sqlite3_exec(sqlite3DB, createTableQuery, nil, nil, nil) == SQLITE_OK else {
                let errorMessage = String(cString: sqlite3_errmsg(sqlite3DB))
                Self.logDebug("Failed query \(createTableQuery)")
                Self.logDebug("Failed to create db table: \(errorMessage)")
                return false
            }
        }

        sqlite3_exec(sqlite3DB, "PRAGMA user_version = \(dbVersion)", nil, nil, nil)
        return true
    }

    private func withDB<T>(_ callback: (OpaquePointer) -> T) -> T? {
        dbLock.wait()
        defer { dbLock.signal() }

        guard let sqlite3DB = connectToDB() else { return nil }
        let result = callback(sqlite3DB)
        _ = disconnectFromDB(sqlite3DB)
        return result
    }

    private func resolvedDBURL() -> URL {
        #if !os(iOS)
        if let override = Self.customDBURLOverride {
            return override
        }
        #endif
        #if os(iOS)
        return PlaySandboxContext.shared.keychainDBURL
        #else
        let bundleID = Bundle.main.infoDictionary?["CFBundleIdentifier"] as? String ?? "Shared"
        return URL(fileURLWithPath: "/Users/\(NSUserName())/Library/Containers/io.playcover.PlayCover")
            .appendingPathComponent("PlayChain")
            .appendingPathComponent("\(bundleID).db")
        #endif
    }

    private func connectToDB() -> OpaquePointer? {
        var sqlite3DB: OpaquePointer?
        let keychainDB = resolvedDBURL()

        try? FileManager.default.createDirectory(
            at: keychainDB.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        guard sqlite3_open(keychainDB.path, &sqlite3DB) == SQLITE_OK,
              let sqlite3DB = sqlite3DB else {
            Self.logDebug("Failed to connect to DB")
            if let sqlite3DB {
                _ = disconnectFromDB(sqlite3DB)
            }
            return nil
        }

        sqlite3_busy_timeout(sqlite3DB, 2000)

        guard structDB(sqlite3DB) else {
            _ = disconnectFromDB(sqlite3DB)
            return nil
        }

        return sqlite3DB
    }

    private func disconnectFromDB(_ sqlite3DB: OpaquePointer?) -> Bool {
        guard sqlite3_close(sqlite3DB) == SQLITE_OK else {
            Self.logDebug("Failed to disconnect from DB")
            return false
        }

        return true
    }

    private func encodeData(stmt: OpaquePointer, index: Int32, value: CFTypeRef) -> Bool {
        let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var result = SQLITE_FAIL
        switch CFGetTypeID(value) {
        case CFStringGetTypeID():
            let string = value as! String // swiftlint:disable:this force_cast
            result = sqlite3_bind_text(stmt, index, string, -1, sqliteTransient)
        case CFDataGetTypeID():
            let data = value as! CFData // swiftlint:disable:this force_cast
            let size = CFDataGetLength(data)
            if size == 0 {
                result = withUnsafePointer(to: Self.emptyBlobSentinel) { ptr in
                    sqlite3_bind_blob(stmt, index, ptr, 0, sqliteTransient)
                }
            } else {
                let ptr = CFDataGetBytePtr(data)
                result = sqlite3_bind_blob(stmt, index, ptr, Int32(size), sqliteTransient)
            }
        case CFBooleanGetTypeID():
            let boolVal = CFBooleanGetValue((value as! CFBoolean)) ? "1" : "0" // swiftlint:disable:this force_cast
            result = sqlite3_bind_text(stmt, index, boolVal, -1, sqliteTransient)
        case CFNumberGetTypeID():
            let number = value as! NSNumber // swiftlint:disable:this force_cast
            result = sqlite3_bind_text(stmt, index, number.stringValue, -1, sqliteTransient)
        case CFDateGetTypeID():
            let date = value as! Date // swiftlint:disable:this force_cast
            result = sqlite3_bind_text(stmt, index, String(date.timeIntervalSince1970), -1, sqliteTransient)
        case CFNullGetTypeID():
            result = sqlite3_bind_null(stmt, index)
        default:
            Self.logDebug("Cannot encode this data type: \(CFGetTypeID(value))")
            result = sqlite3_bind_null(stmt, index)
        }

        return result == SQLITE_OK
    }

    private func decodeData(stmt: OpaquePointer, index: Int32) -> CFTypeRef? {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_TEXT:
            guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
            return CFStringCreateWithCString(nil, ptr, CFStringBuiltInEncodings.UTF8.rawValue)
        case SQLITE_BLOB:
            let size = sqlite3_column_bytes(stmt, index)
            if size == 0 {
                return CFDataCreate(nil, nil, 0)
            }
            guard let ptr = sqlite3_column_blob(stmt, index) else { return nil }
            return CFDataCreate(nil, ptr, CFIndex(size))
        case SQLITE_NULL:
            return nil
        default:
            Self.logDebug("Cannot decode this data \(sqlite3_column_type(stmt, index))")
            return nil
        }
    }
}
