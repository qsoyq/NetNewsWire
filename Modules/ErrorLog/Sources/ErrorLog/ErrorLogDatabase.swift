//
//  ErrorLogDatabase.swift
//  ErrorLog
//
//  Created by Brent Simmons on 3/11/26.
//

import Foundation
import RSCore
import RSDatabase
import RSDatabaseObjC

public actor ErrorLogDatabase {

	public nonisolated let databasePath: String

	private let database: FMDatabase

	private static let tableCreationStatements = "CREATE TABLE if not EXISTS errors (id INTEGER PRIMARY KEY AUTOINCREMENT, date REAL NOT NULL, sourceName TEXT NOT NULL, sourceID INTEGER NOT NULL, operation TEXT NOT NULL DEFAULT '', fileName TEXT NOT NULL DEFAULT '', functionName TEXT NOT NULL DEFAULT '', lineNumber INTEGER NOT NULL DEFAULT 0, errorMessage TEXT NOT NULL, level INTEGER NOT NULL DEFAULT 3);"

	private static let retentionDays: TimeInterval = 30 * 24 * 60 * 60

	public init(databasePath: String) {
		self.databasePath = databasePath
		let database = FMDatabase.openAndSetUpDatabase(path: databasePath)

		var version = 0
		if let rs = database.executeQuery("PRAGMA user_version;", withArgumentsIn: nil) {
			if rs.next() {
				version = Int(rs.int(forColumnIndex: 0))
			}
			rs.close()
		}
		if version < 1 {
			database.runCreateStatements(Self.tableCreationStatements)
			Self.migrateLevelColumnIfNeeded(database)
			database.executeStatements("PRAGMA user_version = 1;")
		}

		self.database = database

		if !Platform.isRunningUnitTests {
			NotificationCenter.default.addObserver(self, selector: #selector(handleAppDidEncounterError(_:)), name: .appDidEncounterError, object: nil)
		}
	}

	public func addEntry(sourceName: String, sourceID: Int, operation: String, fileName: String, functionName: String, lineNumber: Int, errorMessage: String, level: ErrorLogLevel = .error) {
		ErrorLogTable.insertEntry(sourceName: sourceName, sourceID: sourceID, operation: operation, fileName: fileName, functionName: functionName, lineNumber: lineNumber, errorMessage: errorMessage, level: level, database: database)
	}

	public func vacuum() {
		ErrorLogTable.pruneEntries(olderThan: Date().timeIntervalSince1970 - Self.retentionDays, database: database)
		database.vacuum()
	}

	public func vacuumIfNeeded() {
		ErrorLogTable.pruneEntries(olderThan: Date().timeIntervalSince1970 - Self.retentionDays, database: database)
		database.vacuumIfNeeded()
	}

	public func releaseMemory(checkpoint: Bool = false) {
		database.releaseMemory(checkpoint: checkpoint)
	}

	public func allEntries() -> [ErrorLogEntry] {
		ErrorLogTable.allEntries(database: database)
	}

	public func entries(limit: Int, beforeID: Int? = nil) -> [ErrorLogEntry] {
		ErrorLogTable.entries(limit: limit, beforeID: beforeID, database: database)
	}

	public func entryCount() -> Int {
		ErrorLogTable.entryCount(database: database)
	}

	public func clearEntries() {
		ErrorLogTable.deleteAllEntries(database: database)
		database.vacuum()
	}

	// MARK: - Notifications

	@objc nonisolated func handleAppDidEncounterError(_ notification: Notification) {
		guard let errorMessage = notification.userInfo?[ErrorLogUserInfoKey.errorMessage] as? String,
			  let sourceName = notification.userInfo?[ErrorLogUserInfoKey.sourceName] as? String,
			  let sourceID = notification.userInfo?[ErrorLogUserInfoKey.sourceID] as? Int else {
			return
		}

		let operation = notification.userInfo?[ErrorLogUserInfoKey.operation] as? String ?? ""
		let fileName = notification.userInfo?[ErrorLogUserInfoKey.fileName] as? String ?? ""
		let functionName = notification.userInfo?[ErrorLogUserInfoKey.functionName] as? String ?? ""
		let lineNumber = notification.userInfo?[ErrorLogUserInfoKey.lineNumber] as? Int ?? 0
		let levelRawValue = notification.userInfo?[ErrorLogUserInfoKey.level] as? Int ?? ErrorLogLevel.error.rawValue
		let level = ErrorLogLevel(rawValue: levelRawValue) ?? .error

		Task {
			await addEntry(sourceName: sourceName, sourceID: sourceID, operation: operation, fileName: fileName, functionName: functionName, lineNumber: lineNumber, errorMessage: errorMessage, level: level)
		}
	}

	private static func migrateLevelColumnIfNeeded(_ database: FMDatabase) {
		guard let resultSet = database.executeQuery("PRAGMA table_info(errors)", withArgumentsIn: nil) else {
			return
		}
		defer { resultSet.close() }

		while resultSet.next() {
			if resultSet.string(forColumn: "name") == ErrorLogEntry.DatabaseKey.level {
				return
			}
		}
		database.executeUpdateInTransaction("ALTER TABLE errors ADD COLUMN level INTEGER NOT NULL DEFAULT 3")
	}
}
