import Foundation
import Testing
import Articles
import RSDatabase
import RSParser
@testable import ArticlesDatabase

@MainActor @Suite final class AuthorFeedIDSearchTests {
	private let database = ArticlesDatabase(databaseFilePath: ":memory:", accountID: "test", retentionStyle: .feedBased)

	@Test func matchesNamesOnlyAndReturnsDistinctFeedIDs() async throws {
		let author = ParsedAuthor(name: "Alice 张三", url: "https://url-only.example", avatarURL: "https://avatar-only.example", emailAddress: "email-only@example.com")
		let emailOnly = ParsedAuthor(name: nil, url: nil, avatarURL: nil, emailAddress: "anonymous@example.com")
		_ = await database.updateAsync(parsedItems: [item("1", authors: [author]), item("2", authors: [author, emailOnly])], feedID: "feed1", deleteOlder: false)
		_ = await database.updateAsync(parsedItems: [item("3", authors: [author])], feedID: "feed2", deleteOlder: false)
		let ids: Set<String> = try await database.feedIDsMatchingAuthorName("aLiCe")
		#expect(ids == ["feed1", "feed2"])
		#expect(try await database.feedIDsMatchingAuthorName("张三") == ids)
		for query in ["email-only", "anonymous", "url-only", "avatar-only", "missing", "%", "_"] {
			#expect(try await database.feedIDsMatchingAuthorName(query).isEmpty)
		}
	}

	@Test func insertUpdateClearAndDeleteInvalidateWarmCache() async throws {
		#expect(try await database.feedIDsMatchingAuthorName("Alice").isEmpty)
		let alice = ParsedAuthor(name: "Alice", url: nil, avatarURL: nil, emailAddress: nil)
		let bob = ParsedAuthor(name: "Bob", url: nil, avatarURL: nil, emailAddress: nil)
		_ = await database.updateAsync(parsedItems: [item("1", authors: [alice])], feedID: "feed1", deleteOlder: false)
		#expect(try await database.feedIDsMatchingAuthorName("Alice") == ["feed1"])
		_ = await database.updateAsync(parsedItems: [item("1", authors: [bob])], feedID: "feed1", deleteOlder: false)
		#expect(try await database.feedIDsMatchingAuthorName("Alice").isEmpty)
		#expect(try await database.feedIDsMatchingAuthorName("Bob") == ["feed1"])
		_ = await database.updateAsync(parsedItems: [item("1", authors: nil)], feedID: "feed1", deleteOlder: false)
		#expect(try await database.feedIDsMatchingAuthorName("Bob").isEmpty)
		let changes = await database.updateAsync(parsedItems: [item("2", authors: [alice])], feedID: "feed1", deleteOlder: false)
		#expect(try await database.feedIDsMatchingAuthorName("Alice") == ["feed1"])
		let articleIDs = Set((changes.new ?? []).map(\.articleID))
		#expect(articleIDs.count == 1)
		await database.deleteAsync(articleIDs: articleIDs)
		#expect(try await database.feedIDsMatchingAuthorName("Alice").isEmpty)
	}

	@Test func syncSystemWritesAndSubscriptionCleanupInvalidate() async throws {
		let sync = ArticlesDatabase(databaseFilePath: ":memory:", accountID: "sync", retentionStyle: .syncSystem)
		let alice = ParsedAuthor(name: "Alice", url: nil, avatarURL: nil, emailAddress: nil)
		let bob = ParsedAuthor(name: "Bob", url: nil, avatarURL: nil, emailAddress: nil)
		#expect(try await sync.feedIDsMatchingAuthorName("Alice").isEmpty)
		_ = await sync.updateAsync(feedIDsAndItems: ["feed1": [item("1", authors: [alice])]], defaultRead: false)
		#expect(try await sync.feedIDsMatchingAuthorName("Alice") == ["feed1"])
		_ = await sync.updateAsync(feedIDsAndItems: ["feed1": [item("1", authors: [bob])]], defaultRead: false)
		#expect(try await sync.feedIDsMatchingAuthorName("Alice").isEmpty)
		#expect(try await sync.feedIDsMatchingAuthorName("Bob") == ["feed1"])
		sync.cleanupDatabaseAtStartup(subscribedToFeedIDs: ["otherFeed"])
		#expect(try await sync.feedIDsMatchingAuthorName("Bob").isEmpty)
	}

	private func item(_ id: String, authors: Set<ParsedAuthor>?) -> ParsedItem {
		ParsedItem(syncServiceID: nil, uniqueID: id, feedURL: "feed1", url: nil, externalURL: nil, title: "Title", language: nil, contentHTML: nil, contentText: nil, markdown: nil, summary: nil, imageURL: nil, bannerImageURL: nil, datePublished: Date(timeIntervalSince1970: 1_800_000_000), dateModified: nil, authors: authors, tags: nil, attachments: nil)
	}
}

/// Minimal schema deliberately has no statuses table: the feed-ID path must not join it.
@Suite struct AuthorFeedIDCacheTests {
	private let queue = DatabaseQueue(databasePath: ":memory:")
	private let table: ArticlesTable

	init() {
		table = ArticlesTable(name: "articles", accountID: "test", queue: queue, retentionStyle: .feedBased)
		queue.runInDatabaseSync { database in
			#expect(database.executeStatements("CREATE TABLE articles (articleID TEXT PRIMARY KEY, feedID TEXT, authors TEXT);"))
			#expect(database.executeUpdate("INSERT INTO articles VALUES ('1', 'feed1', ?);", withArgumentsIn: ["[{\"authorID\":\"1\",\"name\":\"Alice 张三\"}]"]))
		}
	}

	@Test func differentQueriesReuseMappingAndEmptyCachesRebuilds() async throws {
		#expect(try await table.feedIDsMatchingAuthorName("Alice") == ["feed1"])
		queue.runInDatabaseSync { database in
			#expect(database.executeStatements("DROP TABLE articles;"))
		}
		// A different key still works without touching the article table.
		#expect(try await table.feedIDsMatchingAuthorName("张三") == ["feed1"])
		table.emptyCaches()
		await #expect(throws: (any Error).self) {
			try await table.feedIDsMatchingAuthorName("Alice")
		}
		queue.runInDatabaseSync { database in
			#expect(database.executeStatements("CREATE TABLE articles (feedID TEXT, authors TEXT);"))
		}
		#expect(try await table.feedIDsMatchingAuthorName("Alice").isEmpty)
	}

	@Test func invalidJSONIsNotCached() async throws {
		queue.runInDatabaseSync { database in
			#expect(database.executeStatements("INSERT INTO articles VALUES ('2', 'feed2', 'invalid json');"))
		}
		await #expect(throws: DecodingError.self) {
			try await table.feedIDsMatchingAuthorName("Alice")
		}
		queue.runInDatabaseSync { database in
			#expect(database.executeStatements("DELETE FROM articles WHERE articleID = '2';"))
		}
		#expect(try await table.feedIDsMatchingAuthorName("Alice") == ["feed1"])
	}

	@Test func oldArticleCleanupInvalidatesWarmMapping() async throws {
		let syncTable = ArticlesTable(name: "articles", accountID: "test", queue: queue, retentionStyle: .syncSystem)
		queue.runInDatabaseSync { database in
			#expect(database.executeStatements("CREATE TABLE statuses (articleID TEXT, dateArrived REAL, read BOOL, starred BOOL); INSERT INTO statuses VALUES ('1', 0, 1, 0);"))
		}
		#expect(try await syncTable.feedIDsMatchingAuthorName("Alice") == ["feed1"])
		syncTable.deleteOldArticles()
		#expect(try await syncTable.feedIDsMatchingAuthorName("Alice").isEmpty)
	}

	@Test func migrationInvalidatesPreviouslyBuiltMapping() async throws {
		queue.runInDatabaseSync { database in
			#expect(database.executeStatements("""
			CREATE TABLE authors (authorID TEXT, name TEXT, url TEXT, avatarURL TEXT, emailAddress TEXT);
			CREATE TABLE authorsLookup (articleID TEXT, authorID TEXT);
			INSERT INTO articles VALUES ('2', 'feed2', NULL);
			INSERT INTO authors VALUES ('legacy', 'Legacy Author', NULL, NULL, NULL);
			INSERT INTO authorsLookup VALUES ('2', 'legacy');
			"""))
		}
		#expect(try await table.feedIDsMatchingAuthorName("Legacy").isEmpty)
		let migration = AuthorsSchemaMigration(accountID: "test", queue: queue, invalidateAuthorFeedIDs: { [table] in
			table.invalidateAuthorFeedIDs()
		})
		await migration.run()
		#expect(try await table.feedIDsMatchingAuthorName("Legacy") == ["feed2"])
		#expect(try await table.feedIDsMatchingAuthorName("Alice") == ["feed1"])
	}
}
