//
//  VideoCacheDatabase.swift
//  NetNewsWire
//
//  Created by NetNewsWire on 2026/04/13.
//  Copyright © 2026 Ranchero Software. All rights reserved.
//

import Foundation
import CryptoKit
import SQLite3
import os

nonisolated final class VideoCacheDatabase: Sendable {

	struct CachedFileEntry: Sendable {
		let fileURL: URL
		let contentType: String
		let byteSize: Int
	}

	static let shared = VideoCacheDatabase()

	private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "VideoCacheDatabase")

	/// Maximum total cache size in bytes (500 MB).
	private static let defaultMaxTotalCacheSize: Int64 = 500 * 1024 * 1024

	// Copy Swift's temporary string and Data buffers before their scoped pointers expire.
	private static var transientDestructor: sqlite3_destructor_type {
		unsafeBitCast(-1, to: sqlite3_destructor_type.self)
	}

	private struct DatabasePointer: @unchecked Sendable {
		var pointer: OpaquePointer?
	}

	private struct CacheIndex: Sendable {
		var urls = Set<String>()
		var totalSize: Int64 = 0
	}

	private let mutex = OSAllocatedUnfairLock<DatabasePointer>(initialState: DatabasePointer())
	private let indexLock = OSAllocatedUnfairLock<CacheIndex>(initialState: CacheIndex())
	private let mediaDirectory: URL
	private let maxTotalCacheSize: Int64

	private convenience init() {
		self.init(
			databasePath: Self.defaultDatabasePath(),
			mediaDirectory: Self.defaultMediaDirectory(),
			maxTotalCacheSize: Self.defaultMaxTotalCacheSize
		)
	}

	init(databasePath: String, mediaDirectory: URL, maxTotalCacheSize: Int64 = defaultMaxTotalCacheSize) {
		self.mediaDirectory = mediaDirectory
		self.maxTotalCacheSize = maxTotalCacheSize
		try? FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)

		let (initialURLs, initialTotalSize): (Set<String>, Int64) = mutex.withLock { wrapper in
			let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
			if sqlite3_open_v2(databasePath, &wrapper.pointer, flags, nil) != SQLITE_OK {
				Self.logger.error("VideoCacheDatabase: Failed to open database at \(databasePath)")
				return (Set<String>(), 0)
			} else if let db = wrapper.pointer {
				sqlite3_busy_timeout(db, 2000)
				Self.configurePragmas(db: db)
				Self.createAndMigrateTable(db: db)
				return Self.loadIndex(db: db)
			}
			return (Set<String>(), 0)
		}

		indexLock.withLock { index in
			index.urls = initialURLs
			index.totalSize = initialTotalSize
		}
	}

	deinit {
		mutex.withLock { wrapper in
			if let db = wrapper.pointer {
				sqlite3_close(db)
				wrapper.pointer = nil
			}
		}
	}

	/// Fast O(1) in-memory membership check (never touches SQLite or blocks on writes).
	func hasCachedData(for url: String) -> Bool {
		indexLock.withLock { $0.urls.contains(url) }
	}

	/// Fast O(1) in-memory total cache size in bytes.
	func totalCacheSize() -> Int64 {
		indexLock.withLock { $0.totalSize }
	}

	/// Returns an on-disk file entry for `url`, lazily migrating any legacy BLOB row to disk.
	func cachedFileEntry(for url: String) -> CachedFileEntry? {
		guard hasCachedData(for: url) else {
			return nil
		}

		let result: (entry: CachedFileEntry?, removedSize: Int64?) = mutex.withLock { wrapper in
			guard let db = wrapper.pointer else {
				return (nil, nil)
			}

			var statement: OpaquePointer?
			let sql = "SELECT file_name, content_type, byte_size, LENGTH(data) FROM video_cache WHERE url = ? LIMIT 1"

			guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
				return (nil, nil)
			}
			defer { sqlite3_finalize(statement) }

			sqlite3_bind_text(statement, 1, (url as NSString).utf8String, -1, Self.transientDestructor)

			guard sqlite3_step(statement) == SQLITE_ROW else {
				return (nil, 0)
			}

			let fileName: String?
			if let cString = sqlite3_column_text(statement, 0) {
				let value = String(cString: cString)
				fileName = value.isEmpty ? nil : value
			} else {
				fileName = nil
			}

			let contentType: String
			if let cString = sqlite3_column_text(statement, 1) {
				contentType = String(cString: cString)
			} else {
				contentType = "application/octet-stream"
			}

			let recordedByteSize = sqlite3_column_int64(statement, 2)
			let legacyBlobLength = sqlite3_column_int64(statement, 3)

			if let fileName {
				let fileURL = mediaDirectory.appendingPathComponent(fileName)
				if FileManager.default.fileExists(atPath: fileURL.path) {
					let actualSize: Int
					if recordedByteSize > 0 {
						actualSize = Int(recordedByteSize)
					} else if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
							  let size = attrs[.size] as? Int {
						actualSize = size
					} else {
						actualSize = 0
					}
					return (CachedFileEntry(fileURL: fileURL, contentType: contentType, byteSize: actualSize), nil)
				}

				// The OS purged the backing cache file; clean up the stale metadata row.
				Self.deleteRow(db: db, url: url)
				return (nil, recordedByteSize)
			}

			// Legacy row stored inline as SQLite BLOB — migrate lazily to a file on disk.
			if legacyBlobLength > 0, let migrated = Self.migrateLegacyBlobRow(db: db, url: url, contentType: contentType, mediaDirectory: mediaDirectory) {
				return (migrated, nil)
			}

			Self.deleteRow(db: db, url: url)
			return (nil, max(recordedByteSize, legacyBlobLength))
		}

		if let removedSize = result.removedSize {
			indexLock.withLock { index in
				index.urls.remove(url)
				index.totalSize = max(0, index.totalSize - removedSize)
			}
		}

		return result.entry
	}

	func cachedData(for url: String) -> (data: Data, contentType: String)? {
		guard let entry = cachedFileEntry(for: url) else {
			return nil
		}
		guard let data = try? Data(contentsOf: entry.fileURL, options: .mappedIfSafe) else {
			return nil
		}
		return (data, entry.contentType)
	}

	/// Stores a downloaded file directly into the file-backed cache without reading it into RAM.
	func cacheFile(url: String, from sourceURL: URL, contentType: String, byteSize: Int) {
		guard byteSize >= 0 else {
			return
		}
		let fileName = Self.fileName(for: url, contentType: contentType)
		let destinationURL = mediaDirectory.appendingPathComponent(fileName)

		do {
			try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
			if FileManager.default.fileExists(atPath: destinationURL.path) {
				try? FileManager.default.removeItem(at: destinationURL)
			}
			try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
		} catch {
			Self.logger.error("VideoCacheDatabase: Failed to move cached file for \(url)")
			return
		}

		recordCachedFile(url: url, fileName: fileName, contentType: contentType, byteSize: byteSize)
	}

	func cacheData(url: String, data: Data, contentType: String) {
		let fileName = Self.fileName(for: url, contentType: contentType)
		let destinationURL = mediaDirectory.appendingPathComponent(fileName)

		do {
			try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
			try data.write(to: destinationURL, options: .atomic)
		} catch {
			Self.logger.error("VideoCacheDatabase: Failed to write cached data for \(url)")
			return
		}

		recordCachedFile(url: url, fileName: fileName, contentType: contentType, byteSize: data.count)
	}

	func clearAll() {
		mutex.withLock { wrapper in
			if let db = wrapper.pointer {
				sqlite3_exec(db, "DELETE FROM video_cache", nil, nil, nil)
				sqlite3_exec(db, "VACUUM", nil, nil, nil)
				sqlite3_db_release_memory(db)
			}
			try? FileManager.default.removeItem(at: mediaDirectory)
			try? FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
			Self.logger.info("VideoCacheDatabase: Cache cleared")
		}

		indexLock.withLock { index in
			index.urls.removeAll()
			index.totalSize = 0
		}
	}

	func releaseMemory() {
		mutex.withLock { wrapper in
			if let db = wrapper.pointer {
				sqlite3_db_release_memory(db)
			}
		}
	}
}

private extension VideoCacheDatabase {

	func recordCachedFile(url: String, fileName: String, contentType: String, byteSize: Int) {
		let currentTotal = indexLock.withLock { $0.totalSize }

		let outcome: (didInsert: Bool, evictedURLs: [String], evictedBytes: Int64, previousByteSize: Int64) = mutex.withLock { wrapper in
			guard let db = wrapper.pointer else {
				return (false, [], 0, 0)
			}

			var previousByteSize: Int64 = 0
			var evictedURLs = [String]()
			var evictedBytes: Int64 = 0

			// Look up existing entry to remove stale file (if extension changed) and adjust total size.
			if let existing = Self.existingMetadata(db: db, url: url) {
				previousByteSize = existing.byteSize
				if let oldFileName = existing.fileName, oldFileName != fileName {
					try? FileManager.default.removeItem(at: mediaDirectory.appendingPathComponent(oldFileName))
				}
			}

			let projectedTotal = max(0, currentTotal - previousByteSize) + Int64(byteSize)
			if projectedTotal > maxTotalCacheSize {
				let eviction = Self.evictIfNeeded(
					db: db,
					mediaDirectory: mediaDirectory,
					currentTotal: max(0, currentTotal - previousByteSize),
					incomingSize: Int64(byteSize),
					maxTotalCacheSize: maxTotalCacheSize,
					excludingURL: url
				)
				evictedURLs = eviction.removedURLs
				evictedBytes = eviction.removedBytes
			}

			var statement: OpaquePointer?
			let sql = "INSERT OR REPLACE INTO video_cache (url, data, content_type, cached_date, file_name, byte_size) VALUES (?, ?, ?, ?, ?, ?)"

			guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
				return (false, evictedURLs, evictedBytes, previousByteSize)
			}
			defer { sqlite3_finalize(statement) }

			sqlite3_bind_text(statement, 1, (url as NSString).utf8String, -1, Self.transientDestructor)
			sqlite3_bind_blob(statement, 2, "", 0, nil)
			sqlite3_bind_text(statement, 3, (contentType as NSString).utf8String, -1, Self.transientDestructor)
			sqlite3_bind_double(statement, 4, Date().timeIntervalSince1970)
			sqlite3_bind_text(statement, 5, (fileName as NSString).utf8String, -1, Self.transientDestructor)
			sqlite3_bind_int64(statement, 6, Int64(byteSize))

			let didInsert: Bool
			if sqlite3_step(statement) == SQLITE_DONE {
				didInsert = true
			} else {
				didInsert = false
				Self.logger.error("VideoCacheDatabase: Failed to cache metadata for \(url)")
			}
			return (didInsert, evictedURLs, evictedBytes, previousByteSize)
		}

		guard outcome.didInsert else {
			return
		}

		indexLock.withLock { index in
			for removedURL in outcome.evictedURLs {
				index.urls.remove(removedURL)
			}
			index.urls.insert(url)
			index.totalSize = max(0, index.totalSize - outcome.previousByteSize - outcome.evictedBytes + Int64(byteSize))
		}
	}

	static func defaultCacheDirectory() -> URL {
		if let url = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true) {
			return url
		}
		return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
	}

	static func defaultDatabasePath() -> String {
		defaultCacheDirectory().appendingPathComponent("VideoCache.sqlite").path
	}

	static func defaultMediaDirectory() -> URL {
		defaultCacheDirectory().appendingPathComponent("VideoCacheMedia", isDirectory: true)
	}

	static func fileName(for url: String, contentType: String) -> String {
		let hash = SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
		let ext = fileExtension(for: contentType, url: url)
		return "\(hash).\(ext)"
	}

	static func fileExtension(for contentType: String, url: String) -> String {
		let mime = contentType.split(separator: ";", maxSplits: 1).first?
			.trimmingCharacters(in: .whitespacesAndNewlines)
			.lowercased() ?? ""
		switch mime {
		case "video/mp4":
			return "mp4"
		case "video/quicktime":
			return "mov"
		case "video/webm":
			return "webm"
		case "video/x-m4v", "video/m4v":
			return "m4v"
		case "image/jpeg", "image/jpg":
			return "jpg"
		case "image/png":
			return "png"
		case "image/webp":
			return "webp"
		case "image/gif":
			return "gif"
		case "image/avif":
			return "avif"
		case "image/heic":
			return "heic"
		default:
			if let pathExt = URL(string: url)?.pathExtension.lowercased(),
			   ["mp4", "mov", "m4v", "webm", "jpg", "jpeg", "png", "webp", "gif"].contains(pathExt) {
				return pathExt == "jpeg" ? "jpg" : pathExt
			}
			return "bin"
		}
	}

	static func configurePragmas(db: OpaquePointer) {
		sqlite3_exec(db, "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA temp_store = MEMORY; PRAGMA journal_size_limit = 4194304;", nil, nil, nil)
	}

	static func createAndMigrateTable(db: OpaquePointer) {
		let sql = """
		CREATE TABLE IF NOT EXISTS video_cache (
			url TEXT NOT NULL PRIMARY KEY,
			data BLOB NOT NULL DEFAULT X'',
			content_type TEXT,
			cached_date REAL NOT NULL,
			file_name TEXT,
			byte_size INTEGER NOT NULL DEFAULT 0
		)
		"""
		if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
			logger.error("VideoCacheDatabase: Failed to create table")
		}

		// Migrate pre-existing tables that lack file_name / byte_size columns.
		let columns = existingColumns(db: db)
		if !columns.contains("file_name") {
			sqlite3_exec(db, "ALTER TABLE video_cache ADD COLUMN file_name TEXT", nil, nil, nil)
		}
		if !columns.contains("byte_size") {
			sqlite3_exec(db, "ALTER TABLE video_cache ADD COLUMN byte_size INTEGER NOT NULL DEFAULT 0", nil, nil, nil)
		}

		let indexSQL = "CREATE INDEX IF NOT EXISTS idx_video_cache_date ON video_cache(cached_date)"
		sqlite3_exec(db, indexSQL, nil, nil, nil)
	}

	static func existingColumns(db: OpaquePointer) -> Set<String> {
		var result = Set<String>()
		var stmt: OpaquePointer?
		guard sqlite3_prepare_v2(db, "PRAGMA table_info(video_cache)", -1, &stmt, nil) == SQLITE_OK else {
			return result
		}
		defer { sqlite3_finalize(stmt) }
		while sqlite3_step(stmt) == SQLITE_ROW {
			if let namePtr = sqlite3_column_text(stmt, 1) {
				result.insert(String(cString: namePtr))
			}
		}
		return result
	}

	static func loadIndex(db: OpaquePointer) -> (Set<String>, Int64) {
		var urls = Set<String>()
		var totalSize: Int64 = 0
		var stmt: OpaquePointer?
		let sql = "SELECT url, CASE WHEN file_name IS NOT NULL AND file_name != '' THEN byte_size ELSE LENGTH(data) END FROM video_cache"
		guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
			return (urls, 0)
		}
		defer { sqlite3_finalize(stmt) }
		while sqlite3_step(stmt) == SQLITE_ROW {
			if let urlPtr = sqlite3_column_text(stmt, 0) {
				urls.insert(String(cString: urlPtr))
				totalSize += sqlite3_column_int64(stmt, 1)
			}
		}
		return (urls, totalSize)
	}

	static func existingMetadata(db: OpaquePointer, url: String) -> (fileName: String?, byteSize: Int64)? {
		var stmt: OpaquePointer?
		let sql = "SELECT file_name, CASE WHEN file_name IS NOT NULL AND file_name != '' THEN byte_size ELSE LENGTH(data) END FROM video_cache WHERE url = ? LIMIT 1"
		guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
			return nil
		}
		defer { sqlite3_finalize(stmt) }
		sqlite3_bind_text(stmt, 1, (url as NSString).utf8String, -1, transientDestructor)
		guard sqlite3_step(stmt) == SQLITE_ROW else {
			return nil
		}
		let fileName: String?
		if let cString = sqlite3_column_text(stmt, 0) {
			let value = String(cString: cString)
			fileName = value.isEmpty ? nil : value
		} else {
			fileName = nil
		}
		let size = sqlite3_column_int64(stmt, 1)
		return (fileName, size)
	}

	static func deleteRow(db: OpaquePointer, url: String) {
		var stmt: OpaquePointer?
		guard sqlite3_prepare_v2(db, "DELETE FROM video_cache WHERE url = ?", -1, &stmt, nil) == SQLITE_OK else {
			return
		}
		defer { sqlite3_finalize(stmt) }
		sqlite3_bind_text(stmt, 1, (url as NSString).utf8String, -1, transientDestructor)
		sqlite3_step(stmt)
	}

	static func migrateLegacyBlobRow(db: OpaquePointer, url: String, contentType: String, mediaDirectory: URL) -> CachedFileEntry? {
		var stmt: OpaquePointer?
		guard sqlite3_prepare_v2(db, "SELECT data FROM video_cache WHERE url = ? LIMIT 1", -1, &stmt, nil) == SQLITE_OK else {
			return nil
		}
		defer { sqlite3_finalize(stmt) }
		sqlite3_bind_text(stmt, 1, (url as NSString).utf8String, -1, transientDestructor)
		guard sqlite3_step(stmt) == SQLITE_ROW, let blobPointer = sqlite3_column_blob(stmt, 0) else {
			return nil
		}
		let blobSize = Int(sqlite3_column_bytes(stmt, 0))
		let data = Data(bytes: blobPointer, count: blobSize)

		let fileName = Self.fileName(for: url, contentType: contentType)
		let destinationURL = mediaDirectory.appendingPathComponent(fileName)
		do {
			try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
			try data.write(to: destinationURL, options: .atomic)
		} catch {
			return nil
		}

		var updateStmt: OpaquePointer?
		if sqlite3_prepare_v2(db, "UPDATE video_cache SET data = ?, file_name = ?, byte_size = ? WHERE url = ?", -1, &updateStmt, nil) == SQLITE_OK {
			defer { sqlite3_finalize(updateStmt) }
			sqlite3_bind_blob(updateStmt, 1, "", 0, nil)
			sqlite3_bind_text(updateStmt, 2, (fileName as NSString).utf8String, -1, transientDestructor)
			sqlite3_bind_int64(updateStmt, 3, Int64(blobSize))
			sqlite3_bind_text(updateStmt, 4, (url as NSString).utf8String, -1, transientDestructor)
			sqlite3_step(updateStmt)
		}

		return CachedFileEntry(fileURL: destinationURL, contentType: contentType, byteSize: blobSize)
	}

	/// Evicts oldest cache entries until total size + incoming item fits within 80% of the limit.
	static func evictIfNeeded(db: OpaquePointer, mediaDirectory: URL, currentTotal: Int64, incomingSize: Int64, maxTotalCacheSize: Int64, excludingURL: String) -> (removedURLs: [String], removedBytes: Int64) {
		guard currentTotal + incomingSize > maxTotalCacheSize else {
			return ([], 0)
		}

		let targetSize = maxTotalCacheSize * 80 / 100
		let bytesToFree = (currentTotal + incomingSize) - targetSize

		var candidates = [(url: String, fileName: String?, byteSize: Int64)]()
		var collectedBytes: Int64 = 0

		var stmt: OpaquePointer?
		let selectSQL = """
		SELECT url, file_name, CASE WHEN file_name IS NOT NULL AND file_name != '' THEN byte_size ELSE LENGTH(data) END
		FROM video_cache
		WHERE url != ?
		ORDER BY cached_date ASC
		"""
		if sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK {
			defer { sqlite3_finalize(stmt) }
			sqlite3_bind_text(stmt, 1, (excludingURL as NSString).utf8String, -1, transientDestructor)
			while collectedBytes < bytesToFree && sqlite3_step(stmt) == SQLITE_ROW {
				guard let urlPtr = sqlite3_column_text(stmt, 0) else {
					continue
				}
				let rowURL = String(cString: urlPtr)
				let fileName: String?
				if let filePtr = sqlite3_column_text(stmt, 1) {
					let value = String(cString: filePtr)
					fileName = value.isEmpty ? nil : value
				} else {
					fileName = nil
				}
				let size = sqlite3_column_int64(stmt, 2)
				candidates.append((rowURL, fileName, size))
				collectedBytes += size
			}
		}

		guard !candidates.isEmpty else {
			return ([], 0)
		}

		sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION", nil, nil, nil)
		var deleteStmt: OpaquePointer?
		if sqlite3_prepare_v2(db, "DELETE FROM video_cache WHERE url = ?", -1, &deleteStmt, nil) == SQLITE_OK {
			defer { sqlite3_finalize(deleteStmt) }
			for candidate in candidates {
				sqlite3_reset(deleteStmt)
				sqlite3_clear_bindings(deleteStmt)
				sqlite3_bind_text(deleteStmt, 1, (candidate.url as NSString).utf8String, -1, transientDestructor)
				sqlite3_step(deleteStmt)
			}
		}
		sqlite3_exec(db, "COMMIT TRANSACTION", nil, nil, nil)

		for candidate in candidates {
			if let fileName = candidate.fileName {
				try? FileManager.default.removeItem(at: mediaDirectory.appendingPathComponent(fileName))
			}
		}

		logger.info("VideoCacheDatabase: Evicted \(candidates.count) entries freeing \(collectedBytes) bytes")
		return (candidates.map(\.url), collectedBytes)
	}
}
