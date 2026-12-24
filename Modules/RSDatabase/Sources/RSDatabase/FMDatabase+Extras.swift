//
//  FMDatabase+Extras.swift
//
//
//  Created by Brent Simmons on 3/10/24.
//

import Foundation
import RSDatabaseObjC
import SQLite3
import os

public extension FMDatabase {

	static func openAndSetUpDatabase(path: String) -> FMDatabase {
		let database = FMDatabase(path: path)!

		let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
		if !database.open(withFlags: flags) {
			database.open()
		}
		database.setMaxBusyRetryTimeInterval(2.0)
		configurePerformancePragmas(database, path: path)
		database.setShouldCacheStatements(true)

		return database
	}

	static func configurePerformancePragmas(_ database: FMDatabase, path: String) {
		let isInMemory = path.isEmpty || path == ":memory:"
		if !isInMemory {
			database.executeStatements("""
				PRAGMA journal_mode = WAL;
				PRAGMA synchronous = NORMAL;
				PRAGMA temp_store = MEMORY;
				PRAGMA mmap_size = 16777216;
				PRAGMA journal_size_limit = 4194304;
				PRAGMA wal_autocheckpoint = 1000;
			""")
		} else {
			database.executeStatements("""
				PRAGMA synchronous = NORMAL;
				PRAGMA temp_store = MEMORY;
			""")
		}
	}

	func checkpointWAL(truncate: Bool = false) {
		let mode = truncate ? "TRUNCATE" : "PASSIVE"
		executeStatements("PRAGMA wal_checkpoint(\(mode));")
	}

	func releaseMemory(checkpoint: Bool = false) {
		clearCachedStatements()
		if checkpoint {
			let path = databasePath() ?? ""
			if !path.isEmpty && path != ":memory:" && FileManager.default.fileExists(atPath: path) {
				checkpointWAL(truncate: true)
			}
		}
		if let handle = sqliteHandle() {
			sqlite3_db_release_memory(OpaquePointer(handle))
		}
	}

	/// Returns false if the update failed and the transaction was rolled back.
	@discardableResult
	func executeUpdateInTransaction(_ sql: String, withArgumentsIn parameters: [Any]? = nil) -> Bool {
		beginTransaction()
		guard executeUpdate(sql, withArgumentsIn: parameters) else {
			// Capture the error before rollback() overwrites the last-error state.
			let code = lastErrorCode()
			let message = lastErrorMessage() ?? "unknown"
			let path = databasePath() ?? "unknown"
			rollback()
			Self.logger.error("Update failed on \(path, privacy: .public) — SQLite \(code, privacy: .public): \(message, privacy: .public)")
			return false
		}
		return commit()
	}

	private static let logger = Logger(subsystem: logSubsystem, category: "FMDatabase")

	func vacuum() {
		let path = databasePath() ?? "unknown"
		let start = Date()
		executeStatements("vacuum;")
		let duration = Date().timeIntervalSince(start)
		Self.logger.debug("VACUUM \(path, privacy: .public) took \(duration, format: .fixed(precision: 4), privacy: .public) seconds")
	}

	/// Vacuum if at least `daysBetweenVacuums` have passed since last time.
	/// The last vacuum date is stored in the database.
	func vacuumIfNeeded(daysBetweenVacuums: Int = RSDatabaseInfoTable.defaultDaysBetweenVacuums) {
		RSDatabaseInfoTable.createTableIfNeeded(database: self)

		if let lastVacuumDate = RSDatabaseInfoTable.lastVacuumDate(database: self) {
			let secondsBetweenVacuums = TimeInterval(daysBetweenVacuums) * 24 * 60 * 60
			if Date().timeIntervalSince(lastVacuumDate) < secondsBetweenVacuums {
				return
			}
		}

		vacuum()
		RSDatabaseInfoTable.setLastVacuumDate(Date(), database: self)
	}

	func runCreateStatements(_ statements: String) {
		statements.enumerateLines { (line, stop) in
			if line.lowercased().hasPrefix("create") {
				self.executeStatements(line)
			}
			stop = false
		}
	}

	/// Returns false if any row failed to insert. Every row is attempted either way.
	@discardableResult
	func insertRows(_ dictionaries: [DatabaseDictionary], insertType: RSDatabaseInsertType, tableName: String) -> Bool {
		var didInsertAllRows = true
		for dictionary in dictionaries {
			if !insertRow(dictionary, insertType: insertType, tableName: tableName) {
				didInsertAllRows = false
			}
		}
		return didInsertAllRows
	}

	@discardableResult
	func insertRow(_ dictionary: DatabaseDictionary, insertType: RSDatabaseInsertType, tableName: String) -> Bool {
		rs_insertRow(with: dictionary, insertType: insertType, tableName: tableName)
	}

	func updateRowsWithValue(_ value: Any, valueKey: String, whereKey: String, equalsAnyValue values: [Any], tableName: String) {
		rs_updateRows(withValue: value, valueKey: valueKey, whereKey: whereKey, inValues: values, tableName: tableName)
	}

	func updateRowsWithValue(_ value: Any, valueKey: String, whereKey: String, equals match: Any, tableName: String) {
		updateRowsWithValue(value, valueKey: valueKey, whereKey: whereKey, equalsAnyValue: [match], tableName: tableName)
	}

	func updateRowsWithDictionary(_ dictionary: [String: Any], whereKey: String, equals value: Any, tableName: String) {
		rs_updateRows(with: dictionary, whereKey: whereKey, equalsValue: value, tableName: tableName)
	}

	func deleteRowsWhere(key: String, equalsAnyValue values: [Any], tableName: String) {
		rs_deleteRowsWhereKey(key, inValues: values, tableName: tableName)
	}

	func deleteRowsWhere(key: String, equals value: Any, tableName: String) {
		rs_deleteRowsWhereKey(key, equalsValue: value, tableName: tableName)
	}

	func selectRowsWhere(key: String, equalsAnyValue values: [Any], tableName: String) -> FMResultSet? {
		rs_selectRowsWhereKey(key, inValues: values, tableName: tableName)
	}

	func count(sql: String, parameters: [Any]?, tableName: String) -> Int? {
		guard let resultSet = executeQuery(sql, withArgumentsIn: parameters) else {
			return nil
		}

		let count = resultSet.intWithCountResult()
		return count
	}
}
