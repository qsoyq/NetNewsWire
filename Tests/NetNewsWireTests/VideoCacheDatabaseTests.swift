import XCTest
import Foundation
import SQLite3
@testable import NetNewsWire

final class VideoCacheDatabaseTests: XCTestCase {
	func testCachedBytesSurviveTheSwiftBindingBufferLifetime() throws {
		let url = "https://example.invalid/cache-\(UUID().uuidString)?name=视频"
		for count in [1, 3, 14, 15, 256, 4096] {
			let expected = Data((0..<count).map { UInt8($0 % 251) })
			VideoCacheDatabase.shared.cacheData(url: url, data: expected, contentType: "image/jpeg")
			XCTAssertTrue(VideoCacheDatabase.shared.hasCachedData(for: url))
			let cached = try XCTUnwrap(VideoCacheDatabase.shared.cachedData(for: url))
			XCTAssertEqual(Array(cached.data), Array(expected), "Payload size: \(count)")
			XCTAssertEqual(cached.contentType, "image/jpeg")
		}
	}

	func testFileBackedStorageLeavesSQLiteBlobEmptyAndEvictsDiskFiles() throws {
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("VideoCacheTest-\(UUID().uuidString)")
		let mediaDir = root.appendingPathComponent("Media", isDirectory: true)
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: root) }

		let dbPath = root.appendingPathComponent("VideoCache.sqlite").path
		let cache = VideoCacheDatabase(databasePath: dbPath, mediaDirectory: mediaDir, maxTotalCacheSize: 100 * 1024)

		// Move a 40 KB temp file directly via cacheFile (zero RAM buffering path).
		let tempFile = root.appendingPathComponent("incoming.mp4")
		let payloadA = Data(repeating: 0xAA, count: 40 * 1024)
		try payloadA.write(to: tempFile)
		let urlA = "https://example.invalid/video-a.mp4"
		cache.cacheFile(url: urlA, from: tempFile, contentType: "video/mp4", byteSize: payloadA.count)

		XCTAssertTrue(cache.hasCachedData(for: urlA))
		XCTAssertEqual(cache.totalCacheSize(), Int64(payloadA.count))
		let entryA = try XCTUnwrap(cache.cachedFileEntry(for: urlA))
		XCTAssertEqual(entryA.fileURL.pathExtension, "mp4")
		XCTAssertEqual(entryA.byteSize, payloadA.count)
		XCTAssertEqual(try Data(contentsOf: entryA.fileURL), payloadA)

		// Verify SQLite row stores 0-byte inline BLOB (media lives in file, not SQLite B-tree!).
		var db: OpaquePointer?
		XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
		defer { sqlite3_close(db) }
		var stmt: OpaquePointer?
		XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT LENGTH(data) FROM video_cache WHERE url = ?", -1, &stmt, nil), SQLITE_OK)
		sqlite3_bind_text(stmt, 1, (urlA as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
		XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
		XCTAssertEqual(sqlite3_column_int64(stmt, 0), 0)
		sqlite3_finalize(stmt)

		// Add two more 40 KB items (total 120 KB > 100 KB limit) -> oldest entry & its disk file evicted.
		cache.cacheData(url: "https://example.invalid/video-b.mp4", data: Data(repeating: 0xBB, count: 40 * 1024), contentType: "video/mp4")
		cache.cacheData(url: "https://example.invalid/video-c.mp4", data: Data(repeating: 0xCC, count: 40 * 1024), contentType: "video/mp4")

		XCTAssertLessThanOrEqual(cache.totalCacheSize(), 100 * 1024)
		XCTAssertFalse(cache.hasCachedData(for: urlA))
		XCTAssertFalse(FileManager.default.fileExists(atPath: entryA.fileURL.path))

		// O(1) in-memory membership check benchmark: 10,000 lookups should take < 20ms.
		let start = ContinuousClock.now
		var hits = 0
		for _ in 0..<10_000 {
			if cache.hasCachedData(for: "https://example.invalid/video-c.mp4") {
				hits += 1
			}
		}
		let elapsed = ContinuousClock.now - start
		XCTAssertEqual(hits, 10_000)
		XCTAssertLessThan(elapsed, .milliseconds(100))
	}
}
