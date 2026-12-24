import Foundation
import Testing
import Articles
import RSDatabase
import RSParser
@testable import ArticlesDatabase

@MainActor @Suite final class PerformanceOptimizationTests {

	@Test func fileBackedDatabaseUsesWALSchemaV2AndPartialIndexes() async throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ArticlesDBPerf-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let dbPath = dir.appendingPathComponent("DB.sqlite3").path
		let db = ArticlesDatabase(databaseFilePath: dbPath, accountID: "perf", retentionStyle: .feedBased)

		let feedID = "https://example.com/feed"
		let item = ParsedItem(
			syncServiceID: nil,
			uniqueID: "article-1",
			feedURL: feedID,
			url: "https://example.com/1",
			externalURL: nil,
			title: "WAL Verification",
			language: nil,
			contentHTML: "<p>Hello WAL</p>",
			contentText: nil,
			markdown: nil,
			summary: nil,
			imageURL: nil,
			bannerImageURL: nil,
			datePublished: Date(),
			dateModified: nil,
			authors: nil,
			tags: nil,
			attachments: nil
		)
		let changes = await db.updateAsync(parsedItems: [item], feedID: feedID, deleteOlder: false)
		let insertedID = try #require(changes.new?.first?.articleID)

		let unreadCounts = await db.fetchAllUnreadCountsAsync()
		#expect(unreadCounts?[feedID] == 1)

		let fetched = await db.fetchArticlesAsync(articleIDs: [insertedID])
		#expect(fetched.count == 1)

		db.emptyCaches()
		// Drain async emptyCaches() before inspecting / tearing down the temp file.
		_ = await db.fetchArticlesAsync(articleIDs: [insertedID])

		// Inspect SQLite pragmas and indexes directly via DatabaseQueue.
		let checkQueue = DatabaseQueue(databasePath: dbPath)
		nonisolated(unsafe) var journalMode = ""
		nonisolated(unsafe) var userVersion: UInt32 = 0
		nonisolated(unsafe) var indexNames = Set<String>()
		checkQueue.runInDatabaseSync { fmdb in
			if let rs = fmdb.executeQuery("PRAGMA journal_mode;", withArgumentsIn: []), rs.next() {
				journalMode = rs.string(forColumnIndex: 0)?.lowercased() ?? ""
				rs.close()
			}
			userVersion = fmdb.userVersion()
			if let rs = fmdb.executeQuery("SELECT name FROM sqlite_master WHERE type = 'index';", withArgumentsIn: []) {
				while rs.next() {
					if let name = rs.string(forColumnIndex: 0) {
						indexNames.insert(name)
					}
				}
				rs.close()
			}
		}

		#expect(journalMode == "wal")
		#expect(userVersion == 2)
		#expect(indexNames.contains("statuses_unread_articleID"))
		#expect(indexNames.contains("statuses_starred_true_articleID"))
		#expect(indexNames.contains("statuses_read_unstarred_dateArrived"))
		#expect(indexNames.contains("statuses_dateArrived_articleID"))
		#expect(!indexNames.contains("statuses_starred_index"))
	}

	@Test func tenThousandArticlesQueryAndCacheBoundsBenchmark() async throws {
		let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ArticlesDBBench-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }

		let dbPath = dir.appendingPathComponent("Bench.sqlite3").path
		let db = ArticlesDatabase(databaseFilePath: dbPath, accountID: "bench", retentionStyle: .feedBased)

		let feedCount = 50
		let articlesPerFeed = 200 // 10,000 total articles
		let now = Date()
		let allFeedIDs = Set((0..<feedCount).map { "https://example.com/feed-\($0)" })

		var sampleTargetID: String?
		for f in 0..<feedCount {
			let feedID = "https://example.com/feed-\(f)"
			var items = Set<ParsedItem>()
			items.reserveCapacity(articlesPerFeed)
			for i in 0..<articlesPerFeed {
				items.insert(ParsedItem(
					syncServiceID: nil,
					uniqueID: "f\(f)-a\(i)",
					feedURL: feedID,
					url: "\(feedID)/\(i)",
					externalURL: nil,
					title: "Article \(i) in feed \(f)",
					language: nil,
					contentHTML: "<p>Body content for article \(i) with searchable text.</p>",
					contentText: nil,
					markdown: nil,
					summary: nil,
					imageURL: nil,
					bannerImageURL: nil,
					datePublished: now.addingTimeInterval(TimeInterval(-i * 60)),
					dateModified: nil,
					authors: nil,
					tags: nil,
					attachments: nil
				))
			}
			let changes = await db.updateAsync(parsedItems: items, feedID: feedID, deleteOlder: false)
			if f == 25 {
				sampleTargetID = changes.new?.first?.articleID
			}
		}

		// Mark 90% of articles as read so unread partial index selectivity is realistic (10% unread).
		let allArticles = await db.fetchArticlesAsync(feedIDs: allFeedIDs)
		#expect(allArticles.count == feedCount * articlesPerFeed)
		let toMarkReadIDs = Set(allArticles.enumerated().compactMap { $0.offset % 10 == 0 ? nil : $0.element.articleID })
		_ = await db.markAsync(articleIDs: toMarkReadIDs, statusKey: .read, flag: true)
		db.emptyCaches()

		// 1) Benchmark fetchAllUnreadCountsAsync across 10,000 rows (1,000 unread)
		let unreadStart = ContinuousClock.now
		let unreadCounts = await db.fetchAllUnreadCountsAsync()
		let unreadElapsed = ContinuousClock.now - unreadStart
		let totalUnread = (unreadCounts ?? [:]).values.reduce(0, +)
		#expect(totalUnread == (feedCount * articlesPerFeed) - toMarkReadIDs.count)
		#expect(unreadElapsed < .milliseconds(250))

		// 2) Benchmark single-article cold fetch (notification jump path)
		let targetID = try #require(sampleTargetID)
		let coldStart = ContinuousClock.now
		let coldFetched = await db.fetchArticlesAsync(articleIDs: [targetID])
		let coldElapsed = ContinuousClock.now - coldStart
		#expect(coldFetched.count == 1)
		#expect(coldElapsed < .milliseconds(100))

		// 3) Benchmark single-article warm cache hit (BoundedArticleCache hit without SQLite!)
		let warmStart = ContinuousClock.now
		let warmFetched = await db.fetchArticlesAsync(articleIDs: [targetID])
		let warmElapsed = ContinuousClock.now - warmStart
		#expect(warmFetched.count == 1)
		#expect(warmElapsed < .milliseconds(50))

		// 4) Benchmark limited widget query (limit = 20 out of 10,000 rows)
		let widgetStart = ContinuousClock.now
		let widgetArticles = await db.fetchUnreadArticlesAsync(feedIDs: allFeedIDs, limit: 20)
		let widgetElapsed = ContinuousClock.now - widgetStart
		#expect(widgetArticles.count == 20)
		#expect(widgetElapsed < .milliseconds(200))
	}
}
