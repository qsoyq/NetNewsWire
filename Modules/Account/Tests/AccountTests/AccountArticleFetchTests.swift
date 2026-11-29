//
//  AccountArticleFetchTests.swift
//  AccountTests
//

import XCTest
import Articles
import RSParser
@testable import Account

@MainActor final class AccountArticleFetchTests: XCTestCase {

	private var account: Account!

	override func setUp() async throws {
		try await super.setUp()
		account = TestAccountManager.shared.createAccount(type: .feedbin)
	}

	override func tearDown() async throws {
		TestAccountManager.shared.deleteAccount(account)
		account = nil
		try await super.tearDown()
	}

	func testAsyncBatchFetchSplitsLargeFeedIDSets() async throws {
		let feedIDs = Set((0...1_800).map { "feed/\($0)" })

		let articles = try await account.fetchArticlesAsync(feedIDs: feedIDs)

		XCTAssertTrue(articles.isEmpty)
	}

	func testAsyncBatchFetchMatchesIndividualFeedFetches() async throws {
		let itemsByFeed = makeParsedItemTestDataFor(numberOfFeeds: 2, numberOfItemsInFeeds: 3)
		let feeds = itemsByFeed.keys.sorted().map { feedID in
			let feed = account.createFeed(with: feedID, url: "https://example.com/\(feedID)", feedID: feedID, homePageURL: nil)
			account.addFeedToTreeAtTopLevel(feed)
			return feed
		}
		_ = await account.database.updateAsync(feedIDsAndItems: itemsByFeed, defaultRead: false)

		var individuallyFetched = Set<Article>()
		for feed in feeds {
			individuallyFetched.formUnion(await feed.fetchArticlesAsync())
		}
		let batchFetched = try await account.fetchArticlesAsync(feedIDs: Set(itemsByFeed.keys))

		XCTAssertEqual(batchFetched.articleIDs(), individuallyFetched.articleIDs())
	}

	func testAsyncUnreadBatchFetchReturnsOnlyUnreadArticles() async throws {
		let itemsByFeed = makeParsedItemTestDataFor(numberOfFeeds: 2, numberOfItemsInFeeds: 3)
		let feeds = itemsByFeed.keys.sorted().map { feedID in
			let feed = account.createFeed(with: feedID, url: "https://example.com/\(feedID)", feedID: feedID, homePageURL: nil)
			account.addFeedToTreeAtTopLevel(feed)
			return feed
		}
		_ = await account.database.updateAsync(feedIDsAndItems: itemsByFeed, defaultRead: false)

		let allArticles = try await account.fetchArticlesAsync(feedIDs: Set(feeds.map(\.feedID)))
		guard let articleToMarkRead = allArticles.first else {
			return XCTFail("Expected fetched articles")
		}
		await account.updateStatusesAsync(articleIDs: [articleToMarkRead.articleID], statusKey: .read, flag: true)

		let unreadArticles = try await account.fetchUnreadArticlesAsync(feedIDs: Set(feeds.map(\.feedID)))

		XCTAssertEqual(unreadArticles.count, allArticles.count - 1)
		XCTAssertTrue(unreadArticles.allSatisfy { !$0.status.read })
	}

	func testLargeReadHistoryDoesNotAppearInUnreadBatch() async throws {
		let itemsByFeed = makeParsedItemTestDataFor(numberOfFeeds: 1, numberOfItemsInFeeds: 11_300)
		let feedID = "feed/0"
		let feed = account.createFeed(with: feedID, url: "https://example.com/feed", feedID: feedID, homePageURL: nil)
		account.addFeedToTreeAtTopLevel(feed)
		_ = await account.database.updateAsync(feedIDsAndItems: itemsByFeed, defaultRead: true)
		let expectedIDs = Set((0..<300).map { "feed/0/articles/\($0)" })
		let selected = await account.fetchArticlesAsync(.articleIDs(expectedIDs))
		XCTAssertEqual(selected.count, 300)
		await account.updateStatusesAsync(articleIDs: selected.articleIDs(), statusKey: .read, flag: false)
		let feedIDs = Set([feedID] + (1...1_800).map { "missing/\($0)" })
		let unread = try await account.fetchUnreadArticlesAsync(feedIDs: feedIDs)
		XCTAssertEqual(unread.articleIDs(), expectedIDs)
		XCTAssertEqual(feed.unreadCount, 300)
	}

	func testRefreshingExistingContentPreservesArticleAndReadStatus() async throws {
		let feedID = "feed/0"
		let feed = account.createFeed(with: feedID, url: "https://example.com/feed", feedID: feedID, homePageURL: nil)
		account.addFeedToTreeAtTopLevel(feed)
		let original = try XCTUnwrap(makeParsedItemTestDataFor(numberOfFeeds: 1, numberOfItemsInFeeds: 1)[feedID]?.first)
		_ = await account.database.updateAsync(feedIDsAndItems: [feedID: [original]], defaultRead: false)
		let originalArticles = try await account.fetchArticlesAsync(feedIDs: [feedID])
		let article = try XCTUnwrap(originalArticles.first)
		await account.updateStatusesAsync(articleIDs: [article.articleID], statusKey: .read, flag: true)

		let refreshed = ParsedItem(
			syncServiceID: original.syncServiceID, uniqueID: original.uniqueID, feedURL: original.feedURL,
			url: original.url, externalURL: original.externalURL, title: original.title, language: original.language,
			contentHTML: "Refreshed HTML", contentText: original.contentText, markdown: original.markdown,
			summary: original.summary, imageURL: original.imageURL, bannerImageURL: original.bannerImageURL,
			datePublished: original.datePublished, dateModified: original.dateModified, authors: original.authors,
			tags: original.tags, attachments: original.attachments
		)
		_ = await account.database.updateAsync(feedIDsAndItems: [feedID: [refreshed]], defaultRead: true)

		let updatedArticles = try await account.fetchArticlesAsync(feedIDs: [feedID])
		let updated = try XCTUnwrap(updatedArticles.first)
		XCTAssertEqual(updated.articleID, article.articleID)
		XCTAssertEqual(updated.contentHTML, "Refreshed HTML")
		XCTAssertTrue(updated.status.read)
	}

	func testAuthorFeedSearchExcludesUnsubscribedFeedsEvenWithWarmCache() async throws {
		let author = ParsedAuthor(name: "九尾", url: nil, avatarURL: nil, emailAddress: nil)
		let itemsByFeed = makeParsedItemTestDataFor(numberOfFeeds: 2, numberOfItemsInFeeds: 2, authors: [author])
		let subscribedFeed = account.createFeed(with: "Subscribed", url: "https://example.com/feed/0", feedID: "feed/0", homePageURL: nil)
		account.addFeedToTreeAtTopLevel(subscribedFeed)
		_ = await account.database.updateAsync(feedIDsAndItems: itemsByFeed, defaultRead: false)

		let matching = try await account.feedIDsMatchingAuthorName("九尾")
		XCTAssertEqual(matching, ["feed/0"])

		account.removeFeedFromTreeAtTopLevel(subscribedFeed)
		let afterUnsubscribing = try await account.feedIDsMatchingAuthorName("九尾")
		XCTAssertTrue(afterUnsubscribing.isEmpty)

		account.addFeedToTreeAtTopLevel(subscribedFeed)
		let afterResubscribing = try await account.feedIDsMatchingAuthorName("九尾")
		XCTAssertEqual(afterResubscribing, ["feed/0"])
	}

	func testAuthorFeedSearchHonorsCancellation() async throws {
		let task = Task { @MainActor in
			withUnsafeCurrentTask { $0?.cancel() }
			return try await self.account.feedIDsMatchingAuthorName("九尾")
		}
		do {
			_ = try await task.value
			XCTFail("Expected a cancelled author search to throw")
		} catch is CancellationError {
			// Expected: cancelled requests must not publish results.
		}
	}

	private func makeParsedItemTestDataFor(numberOfFeeds: Int, numberOfItemsInFeeds: Int, authors: Set<ParsedAuthor>? = nil) -> [String: Set<ParsedItem>] {
		Dictionary(uniqueKeysWithValues: (0..<numberOfFeeds).map { feedIndex in
			let feedID = "feed/\(feedIndex)"
			let items = (0..<numberOfItemsInFeeds).map { index in
				ParsedItem(
					syncServiceID: "\(feedID)/articles/\(index)",
					uniqueID: "\(feedID)/articles/\(index)",
					feedURL: feedID,
					url: "https://example.com/\(feedID)/articles/\(index)",
					externalURL: nil,
					title: "Title \(index)",
					language: nil,
					contentHTML: "Content \(index) HTML",
					contentText: "Content \(index) Text",
					markdown: nil,
					summary: nil,
					imageURL: nil,
					bannerImageURL: nil,
					datePublished: nil,
					dateModified: nil,
					authors: authors,
					tags: nil,
					attachments: nil)
			}
			return (feedID, Set(items))
		})
	}
}
