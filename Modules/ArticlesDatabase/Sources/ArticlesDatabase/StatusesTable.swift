//
//  StatusesTable.swift
//  NetNewsWire
//
//  Created by Brent Simmons on 5/8/16.
//  Copyright © 2016 Ranchero Software, LLC. All rights reserved.
//

import Foundation
import os
import RSCore
import RSDatabase
import RSDatabaseObjC
import Articles

// Article->ArticleStatus is a to-one relationship.
//
// CREATE TABLE if not EXISTS statuses (articleID TEXT NOT NULL PRIMARY KEY, read BOOL NOT NULL DEFAULT 0, starred BOOL NOT NULL DEFAULT 0, dateArrived DATE NOT NULL DEFAULT 0);

final class StatusesTable: DatabaseTable, Sendable {
	let name = DatabaseTableName.statuses
	private let cache = StatusCache()
	private let queue: DatabaseQueue

	private static let logger = Logger(subsystem: Logger.nnwSubsystem, category: "StatusesTable")

	init(queue: DatabaseQueue) {
		self.queue = queue
	}

	// MARK: - Creating/Updating

	@discardableResult
	func ensureStatusesForArticleIDs(_ articleIDs: Set<String>, _ read: Bool, _ database: FMDatabase) -> ([String: ArticleStatus], Set<String>) {

		#if DEBUG
		// Check for missing statuses  — this asserts that all the passed-in articleIDs exist in the statuses table.
		defer {
			var fetchedArticleIDs = Set<String>()
			let allIDs = Array(articleIDs)
			for chunkStart in stride(from: 0, to: allIDs.count, by: 500) {
				let chunk = Array(allIDs[chunkStart..<min(chunkStart + 500, allIDs.count)])
				if let resultSet = self.selectRowsWhere(key: DatabaseKey.articleID, inValues: chunk, in: database) {
					let fetchedStatuses = resultSet.mapToSet(statusWithRow)
					fetchedArticleIDs.formUnion(fetchedStatuses.map { $0.articleID })
				}
			}
			assert(fetchedArticleIDs == articleIDs)
		}
		#endif

		// Hold strong references for the duration of this call because StatusCache stores weak references.
		var resolvedStatuses = statusesDictionary(articleIDs)
		let articleIDsMissingCachedStatus = articleIDs.filter { resolvedStatuses[$0] == nil }
		if articleIDsMissingCachedStatus.isEmpty {
			return (resolvedStatuses, Set<String>())
		}

		// Check database.
		let fetchedStatuses = fetchAndCacheStatusesForArticleIDs(Set(articleIDsMissingCachedStatus), database)
		for (articleID, status) in fetchedStatuses {
			resolvedStatuses[articleID] = status
		}

		let articleIDsNeedingStatus = Set(articleIDsMissingCachedStatus.filter { resolvedStatuses[$0] == nil })
		if !articleIDsNeedingStatus.isEmpty {
			// Create new statuses.
			let createdStatuses = createAndSaveStatusesForArticleIDs(articleIDsNeedingStatus, read, database)
			for (articleID, status) in createdStatuses {
				resolvedStatuses[articleID] = status
			}
		}

		return (resolvedStatuses, articleIDsNeedingStatus)
	}

	// MARK: - Marking

	@discardableResult
	func mark(_ statuses: Set<ArticleStatus>, _ statusKey: ArticleStatus.Key, _ flag: Bool, _ database: FMDatabase) -> Set<ArticleStatus>? {
		// Sets flag in both memory and in database.

		var updatedStatuses = Set<ArticleStatus>()

		for status in statuses {
			if status.boolStatus(forKey: statusKey) == flag {
				continue
			}
			status.setBoolStatus(flag, forKey: statusKey)
			updatedStatuses.insert(status)
		}

		if statuses.isEmpty {
			return nil
		}

		// Update all requested articleIDs, not just the ones that changed in memory, just to be sure.
		// (Doesn’t actually write to the database where it already matches.)
		markArticleIDs(statuses.articleIDs(), statusKey, flag, database)

		return updatedStatuses.isEmpty ? nil : updatedStatuses
	}

	func markAndFetchNew(_ articleIDs: Set<String>, _ statusKey: ArticleStatus.Key, _ flag: Bool, _ database: FMDatabase) -> Set<String> {
		let (statusesDictionary, newStatusIDs) = ensureStatusesForArticleIDs(articleIDs, flag, database)
		let statuses = Set(statusesDictionary.values)
		mark(statuses, statusKey, flag, database)
		return newStatusIDs
	}

	/// Mark statuses for articleIDs in both memory and database. Returns the articleIDs whose status actually changed.
	func mark(_ articleIDs: Set<String>, _ statusKey: ArticleStatus.Key, _ flag: Bool, _ database: FMDatabase) -> Set<String> {
		let (statusesDictionary, _) = ensureStatusesForArticleIDs(articleIDs, flag, database)
		let updatedStatuses = mark(Set(statusesDictionary.values), statusKey, flag, database)
		return updatedStatuses?.articleIDs() ?? Set<String>()
	}

	// MARK: - Repairing

	/// Repair status rows that disagree with their in-memory statuses — the
	/// in-memory status is the newer side when a database write was lost.
	/// Only cached statuses can disagree, so they're the ones to check.
	func repairStatuses(_ database: FMDatabase) {
		let cachedStatuses = Array(cache.allStatuses)
		guard !cachedStatuses.isEmpty else {
			return
		}

		// Stay well under SQLite's bind-variable limit.
		let chunkSize = 500

		var statusesNeedingRepair = Set<ArticleStatus>()
		for chunkStartIndex in stride(from: 0, to: cachedStatuses.count, by: chunkSize) {
			let chunk = Array(cachedStatuses[chunkStartIndex..<min(chunkStartIndex + chunkSize, cachedStatuses.count)])
			statusesNeedingRepair.formUnion(staleStatuses(in: chunk, database))
		}

		if !statusesNeedingRepair.isEmpty {
			Self.logger.info("StatusesTable: repairing \(statusesNeedingRepair.count, privacy: .public) stale statuses")
			saveStatusFlags(statusesNeedingRepair, database)
		}
	}

	// MARK: - Fetching

	func fetchUnreadArticleIDs() -> Set<String> {
		fetchArticleIDs("select articleID from statuses where read=0;")
	}

	func fetchStarredArticleIDs() -> Set<String> {
		fetchArticleIDs("select articleID from statuses where starred=1;")
	}

	func fetchArticleIDsAsync(_ statusKey: ArticleStatus.Key, _ value: Bool, _ completion: @escaping ArticleIDsCompletionBlock) {
		queue.runInDatabase { database in
			var sql = "select articleID from statuses where \(statusKey.rawValue)="
			sql += value ? "1" : "0"
			sql += ";"

			guard let resultSet = database.executeQuery(sql, withArgumentsIn: nil) else {
				DispatchQueue.main.async {
					completion(Set<String>())
				}
				return
			}

			let articleIDs = resultSet.mapToSet { $0.swiftString(forColumnIndex: 0) }
			DispatchQueue.main.async {
				completion(articleIDs)
			}
		}
	}

	func fetchArticleIDsForStatusesWithoutArticlesNewerThan(_ cutoffDate: Date, _ completion: @escaping ArticleIDsCompletionBlock) {
		queue.runInDatabase { database in
			let sql = "select articleID from statuses s where (starred=1 or dateArrived>?) and not exists (select 1 from articles a where a.articleID = s.articleID);"
			let articleIDs: Set<String>
			if let resultSet = database.executeQuery(sql, withArgumentsIn: [cutoffDate]) {
				articleIDs = resultSet.mapToSet(self.articleIDWithRow)
			} else {
				articleIDs = Set<String>()
			}

			DispatchQueue.main.async {
				completion(articleIDs)
			}
		}
	}

	func fetchArticleIDs(_ sql: String) -> Set<String> {
		nonisolated(unsafe) var articleIDs = Set<String>()
		queue.runInDatabaseSync { database in
			if let resultSet = database.executeQuery(sql, withArgumentsIn: nil) {
				articleIDs = resultSet.mapToSet(self.articleIDWithRow)
			}
		}

		return articleIDs
	}

	func articleIDWithRow(_ row: FMResultSet) -> String? {
		return row.swiftString(forColumn: DatabaseKey.articleID)
	}

	func statusWithRow(_ row: FMResultSet) -> ArticleStatus? {
		guard let articleID = row.swiftString(forColumn: DatabaseKey.articleID) else {
			return nil
		}
		return statusWithRow(row, articleID: articleID)
	}

	func statusWithRow(_ row: FMResultSet, articleID: String) -> ArticleStatus? {
		if let cachedStatus = cache[articleID] {
			return cachedStatus
		}

		guard let dateArrived = row.date(forColumn: DatabaseKey.dateArrived) else {
			return nil
		}

		let articleStatus = ArticleStatus(articleID: articleID, dateArrived: dateArrived, row: row)
		return cache.addOrReturnExisting(articleStatus)
	}

	func statusWithRow(_ row: FMResultSet, articleID: String, dateArrivedIndex: Int32, readIndex: Int32, starredIndex: Int32) -> ArticleStatus? {
		if let cachedStatus = cache[articleID] {
			return cachedStatus
		}

		guard dateArrivedIndex >= 0, let dateArrived = row.date(forColumnIndex: dateArrivedIndex) else {
			return nil
		}

		let articleStatus = ArticleStatus(articleID: articleID, dateArrived: dateArrived, row: row, readIndex: readIndex, starredIndex: starredIndex)
		return cache.addOrReturnExisting(articleStatus)
	}

	func statusesDictionary(_ articleIDs: Set<String>) -> [String: ArticleStatus] {
		return cache.statusesDictionary(for: articleIDs)
	}

	// MARK: - Cleanup

	func removeStatuses(_ articleIDs: Set<String>, _ database: FMDatabase) {
		deleteRowsWhere(key: DatabaseKey.articleID, equalsAnyValue: Array(articleIDs), in: database)
		cache.remove(articleIDs)
	}

	func compactCache() {
		cache.compact()
	}
}

// MARK: - Private

private extension StatusesTable {

	// MARK: - Repairing

	/// The statuses whose database rows disagree with them.
	func staleStatuses(in statuses: [ArticleStatus], _ database: FMDatabase) -> Set<ArticleStatus> {
		guard !statuses.isEmpty else {
			return Set<ArticleStatus>()
		}
		let placeholders = NSString.rs_SQLValueList(withPlaceholders: UInt(statuses.count))
		let statusesByArticleID = Dictionary(statuses.map { ($0.articleID, $0) }, uniquingKeysWith: { first, _ in first })
		let sql = "select articleID, read, starred from statuses where articleID in \(placeholders);"
		guard let resultSet = database.executeQuery(sql, withArgumentsIn: statuses.map { $0.articleID }) else {
			return Set<ArticleStatus>()
		}

		let articleIDColumnIndex: Int32 = 0
		let readColumnIndex: Int32 = 1
		let starredColumnIndex: Int32 = 2

		var staleStatuses = Set<ArticleStatus>()
		while resultSet.next() {
			guard let articleID = resultSet.swiftString(forColumnIndex: articleIDColumnIndex), let status = statusesByArticleID[articleID] else {
				continue
			}
			if status.read != resultSet.bool(forColumnIndex: readColumnIndex) || status.starred != resultSet.bool(forColumnIndex: starredColumnIndex) {
				staleStatuses.insert(status)
			}
		}
		resultSet.close()

		return staleStatuses
	}

	/// Rewrite status rows from their in-memory statuses.
	func saveStatusFlags(_ statuses: Set<ArticleStatus>, _ database: FMDatabase) {
		for status in statuses {
			database.executeUpdate("update statuses set read=?, starred=? where articleID=?;", withArgumentsIn: [status.read, status.starred, status.articleID])
		}
	}

	// MARK: - Cache

	func articleIDsWithNoCachedStatus(_ articleIDs: Set<String>) -> Set<String> {
		return Set(articleIDs.filter { cache[$0] == nil })
	}

	// MARK: - Creating

	func saveStatuses(_ statuses: Set<ArticleStatus>, _ database: FMDatabase) {
		let statusArray = statuses.map { $0.databaseDictionary() }
		self.insertRows(statusArray, insertType: .orIgnore, in: database)
	}

	func createAndSaveStatusesForArticleIDs(_ articleIDs: Set<String>, _ read: Bool, _ database: FMDatabase) -> [String: ArticleStatus] {
		let now = Date()
		var created = [String: ArticleStatus]()
		created.reserveCapacity(articleIDs.count)
		var statusesToSave = Set<ArticleStatus>()
		statusesToSave.reserveCapacity(articleIDs.count)
		for articleID in articleIDs {
			let status = cache.addOrReturnExisting(ArticleStatus(articleID: articleID, read: read, dateArrived: now))
			created[articleID] = status
			statusesToSave.insert(status)
		}

		saveStatuses(statusesToSave, database)
		return created
	}

	func fetchAndCacheStatusesForArticleIDs(_ articleIDs: Set<String>, _ database: FMDatabase) -> [String: ArticleStatus] {
		guard !articleIDs.isEmpty else {
			return [:]
		}
		var fetched = [String: ArticleStatus]()
		fetched.reserveCapacity(articleIDs.count)
		let allIDs = Array(articleIDs)
		for chunkStart in stride(from: 0, to: allIDs.count, by: 500) {
			let chunk = Array(allIDs[chunkStart..<min(chunkStart + 500, allIDs.count)])
			guard let resultSet = self.selectRowsWhere(key: DatabaseKey.articleID, inValues: chunk, in: database) else {
				continue
			}
			let statuses = resultSet.mapToSet(self.statusWithRow)
			for status in statuses {
				fetched[status.articleID] = status
			}
		}
		return fetched
	}

	// MARK: - Marking

	func markArticleIDs(_ articleIDs: Set<String>, _ statusKey: ArticleStatus.Key, _ flag: Bool, _ database: FMDatabase) {
		guard !articleIDs.isEmpty else {
			return
		}
		let allIDs = Array(articleIDs)
		for chunkStart in stride(from: 0, to: allIDs.count, by: 500) {
			let chunk = Array(allIDs[chunkStart..<min(chunkStart + 500, allIDs.count)])
			let placeholders = NSString.rs_SQLValueList(withPlaceholders: UInt(chunk.count))
			let sql = "update statuses set \(statusKey.rawValue)=? where articleID in \(placeholders) and \(statusKey.rawValue)!=?;"
			var parameters = [Any]()
			parameters.reserveCapacity(chunk.count + 2)
			parameters.append(flag)
			parameters.append(contentsOf: chunk)
			parameters.append(flag)
			database.executeUpdate(sql, withArgumentsIn: parameters)
		}
	}

}

// MARK: - StatusCache

private final class StatusCache: Sendable {
	private struct WeakStatus {
		weak var value: ArticleStatus?
	}

	private struct State {
		var dictionary = [String: WeakStatus]()
		var writesSinceCompaction = 0
	}

	private let state = OSAllocatedUnfairLock(initialState: State())

	func addOrReturnExisting(_ status: ArticleStatus) -> ArticleStatus {
		state.withLock { state in
			if let existing = state.dictionary[status.articleID]?.value {
				return existing
			}
			state.dictionary[status.articleID] = WeakStatus(value: status)
			state.writesSinceCompaction += 1
			if state.writesSinceCompaction >= 2000 {
				state.writesSinceCompaction = 0
				state.dictionary = state.dictionary.filter { $0.value.value != nil }
			}
			return status
		}
	}

	func statusesDictionary(for articleIDs: Set<String>) -> [String: ArticleStatus] {
		state.withLock { state in
			var result = [String: ArticleStatus]()
			for articleID in articleIDs {
				if let status = state.dictionary[articleID]?.value {
					result[articleID] = status
				}
			}
			return result
		}
	}

	var allStatuses: Set<ArticleStatus> {
		state.withLock { state in
			var result = Set<ArticleStatus>()
			for weakStatus in state.dictionary.values {
				if let status = weakStatus.value {
					result.insert(status)
				}
			}
			return result
		}
	}

	func remove(_ articleIDs: Set<String>) {
		state.withLock { state in
			for articleID in articleIDs {
				state.dictionary[articleID] = nil
			}
		}
	}

	func compact() {
		state.withLock { state in
			state.writesSinceCompaction = 0
			state.dictionary = state.dictionary.filter { $0.value.value != nil }
		}
	}

	subscript(_ articleID: String) -> ArticleStatus? {
		get {
			state.withLock { $0.dictionary[articleID]?.value }
		}
		set {
			state.withLock { state in
				if let newValue {
					state.dictionary[articleID] = WeakStatus(value: newValue)
				} else {
					state.dictionary[articleID] = nil
				}
			}
		}
	}
}
