import XCTest
import os
import RSWeb
import Secrets
@testable import Account

@MainActor final class ReaderAPIStatusTests: XCTestCase {
	private func caller() -> ReaderAPICaller {
		let caller = ReaderAPICaller(logger: Logger())
		caller.variant = .freshRSS
		caller.accountSettings = AccountSettings(accountID: UUID().uuidString, dataFolder: URL.temporaryDirectory.path)
		caller.accountSettings?.endpointURL = URL(string: "https://reader.example/")
		return caller
	}

	func testPaginationAppendsInOrderAndUsesNewCursor() async throws {
		TestingURLProtocol.reset()
		let caller = caller()
		defer { caller.accountSettings?.deleteSettings() }
		let first = #"{"itemRefs":[{"id":"10"},{"id":"20"}],"continuation":"next"}"#
		let last = #"{"itemRefs":[{"id":"30"}]}"#
		TestingURLProtocol.setResponse(.init(data: Data(first.utf8)), forURLContaining: "/stream/items/ids")
		TestingURLProtocol.setResponse(.init(data: Data(last.utf8)), forURLContaining: "c=next", httpMethod: "GET")
		var counts = [Int]()
		let result = try await caller.retrieveItemIDs(type: .unread) { counts.append($0) }
		XCTAssertEqual(result, ["10", "20", "30"])
		XCTAssertEqual(counts, [2, 1])
		XCTAssertEqual(TestingURLProtocol.requestCount(forURLContaining: "c=next"), 1)
	}

	func testHundredThousandFreshRSSIDsAcrossOneHundredPages() async throws {
		TestingURLProtocol.reset()
		let caller = caller()
		defer { caller.accountSettings?.deleteSettings() }
		let firstID = 1_000_000_000_000_000
		func servePage(_ index: Int) {
			let start = firstID + index * 1000
			let refs = (start..<(start + 1000)).map { ReaderAPIReference(itemId: String($0)) }
			let page = ReaderAPIReferenceWrapper(itemRefs: refs, continuation: index < 99 ? String(index + 1) : nil)
			do {
				let data = try JSONEncoder().encode(page)
				TestingURLProtocol.setResponse(.init(data: data), forURLContaining: "/stream/items/ids")
			} catch {
				XCTFail("Failed to construct page \(index)")
			}
		}
		var pages = 0
		servePage(0)
		let result = try await caller.retrieveItemIDs(type: .unread) { count in
			XCTAssertEqual(count, 1000)
			pages += 1
			if pages < 100 { servePage(pages) }
		}
		XCTAssertEqual(result.count, 100_000)
		XCTAssertTrue(result.enumerated().allSatisfy { $0.element == String(firstID + $0.offset) })
		XCTAssertEqual(TestingURLProtocol.requestCount(forURLContaining: "/stream/items/ids"), 100)
	}

	func testNotificationPersistsLargeGroupAndRetriesWithoutDownloadingStatusLists() async throws {
		TestingURLProtocol.reset()
		let account = TestAccountManager.shared.createAccount(type: .freshRSS)
		defer { TestAccountManager.shared.deleteAccount(account) }
		let delegate = try XCTUnwrap(account.delegate as? ReaderAPIAccountDelegate)
		delegate.accountSettings?.endpointURL = URL(string: "https://reader.example/")
		delegate.credentials = Credentials(type: .readerAPIKey, username: "test", secret: "fixture")
		let feed = account.createFeed(with: "feed/1", url: "https://example.com/feed", feedID: "feed/1", homePageURL: nil)
		account.addFeedToTreeAtTopLevel(feed)
		let entries = (1...101).map { index in
			ReaderAPIEntry(articleID: "tag:google.com,2005:reader/item/" + String(index, radix: 16),
				title: "Article", author: nil, publishedTimestamp: Date().timeIntervalSince1970,
				crawledTimestamp: nil, timestampUsec: nil, summary: ReaderAPIArticleSummary(content: "text"),
				alternates: nil, categories: [], origin: ReaderAPIEntryOrigin(streamId: "feed/1", title: "Feed"))
		}
		let ids = Set((1...101).map(String.init))
		_ = try await delegate.updateRebuiltEntries(account: account, entries: entries, requestedIDs: ids)
		await account.updateStatusesAsync(articleIDs: ids, statusKey: .read, flag: false)
		TestingURLProtocol.setResponse(.init(data: Data("fixture".utf8)), forURLContaining: "/token")
		TestingURLProtocol.setResponse(.init(statusCode: 503), forURLContaining: "/edit-tag")
		try await Account.$notificationMark.withValue(.group) {
			try await account.markArticles(articleIDs: ids, statusKey: .read, flag: true)
		}
		let readIDs = await account.existingReadArticleIDs(in: ids)
		XCTAssertEqual(readIDs, ids)
		XCTAssertEqual(TestingURLProtocol.requestCount(forURLContaining: "/edit-tag"), 0)
		do {
			try await account.sendArticleStatus()
			XCTFail("Failed upload should leave the group queued")
		} catch {}
		XCTAssertEqual(TestingURLProtocol.requestCount(forURLContaining: "/edit-tag"), 1)
		TestingURLProtocol.setResponse(.init(data: Data("OK".utf8)), forURLContaining: "/edit-tag")
		try await account.sendArticleStatus()
		try await account.sendArticleStatus()
		XCTAssertEqual(TestingURLProtocol.requestCount(forURLContaining: "/edit-tag", httpMethod: "POST"), 2)
		XCTAssertEqual(TestingURLProtocol.requestCount(forURLContaining: "/stream/items/"), 0)
	}

	func testOfflineBacklogDrainsInBoundedBatches() async throws {
		TestingURLProtocol.reset()
		let account = TestAccountManager.shared.createAccount(type: .freshRSS)
		defer { TestAccountManager.shared.deleteAccount(account) }
		let delegate = try XCTUnwrap(account.delegate as? ReaderAPIAccountDelegate)
		delegate.accountSettings?.endpointURL = URL(string: "https://reader.example/")
		delegate.credentials = Credentials(type: .readerAPIKey, username: "test", secret: "fixture")
		let ids = Set((1...2001).map(String.init))
		await account.updateStatusesAsync(articleIDs: ids, statusKey: .read, flag: false)
		TestingURLProtocol.setResponse(.init(data: Data("fixture".utf8)), forURLContaining: "/token")
		TestingURLProtocol.setResponse(.init(data: Data("OK".utf8)), forURLContaining: "/edit-tag")
		try await Account.$notificationMark.withValue(.group) {
			try await account.markArticles(articleIDs: ids, statusKey: .read, flag: true)
		}
		try await account.sendArticleStatus()
		try await account.sendArticleStatus()
		XCTAssertEqual(TestingURLProtocol.requestCount(forURLContaining: "/edit-tag"), 3)
		XCTAssertEqual(TestingURLProtocol.requestCount(forURLContaining: "/stream/items/"), 0)
	}

	func testRepeatedCursorDoesNotReturnPartialListOrAdvanceSyncDate() async throws {
		TestingURLProtocol.reset()
		let caller = caller()
		defer { caller.accountSettings?.deleteSettings() }
		let page = #"{"itemRefs":[{"id":"1"}],"continuation":"same"}"#
		TestingURLProtocol.setResponse(.init(data: Data(page.utf8)), forURLContaining: "/stream/items/ids")
		do {
			_ = try await caller.retrieveItemIDs(type: .allForAccount)
			XCTFail("Repeated cursor should fail")
		} catch ReaderAPIAccountDelegateError.invalidResponse {}
		XCTAssertEqual(TestingURLProtocol.requestCount(forURLContaining: "/stream/items/ids"), 2)
		XCTAssertNil(caller.accountSettings?.lastRefreshCompletedDate)
	}

	func testMalformedPageCannotClearUnread() async throws {
		TestingURLProtocol.reset()
		let caller = caller()
		defer { caller.accountSettings?.deleteSettings() }
		TestingURLProtocol.setResponse(.init(data: Data(#"{"itemRefs":[{}]}"#.utf8)), forURLContaining: "/stream/items/ids")
		do {
			_ = try await caller.retrieveItemIDs(type: .unread)
			XCTFail("Incomplete ID list should fail")
		} catch ReaderAPIAccountDelegateError.invalidResponse {}
	}

	func testCancellationBetweenPages() async throws {
		TestingURLProtocol.reset()
		let caller = caller()
		defer { caller.accountSettings?.deleteSettings() }
		let page = #"{"itemRefs":[{"id":"1"}],"continuation":"next"}"#
		TestingURLProtocol.setResponse(.init(data: Data(page.utf8)), forURLContaining: "/stream/items/ids")
		let task = Task {
			try await caller.retrieveItemIDs(type: .starred) { _ in
				withUnsafeCurrentTask { $0?.cancel() }
			}
		}
		do {
			_ = try await task.value
			XCTFail("Cancelled request should fail")
		} catch is CancellationError {}
		XCTAssertEqual(TestingURLProtocol.requestCount(forURLContaining: "/stream/items/ids"), 1)
	}

	func testConcurrentSendRequestsUseOneSenderAndDrainNewRows() async throws {
		let sender = ReaderAPIStatusSender()
		var queued = 10
		var batches = [Int]()
		var gate: CheckedContinuation<Void, Never>?
		func upload() async -> Int {
			let count = queued
			queued = 0
			batches.append(count)
			if batches.count == 1 {
				await withCheckedContinuation { gate = $0 }
			}
			return count
		}
		let first = Task { try await sender.send { await upload() } }
		while gate == nil { await Task.yield() }
		var started = 0
		let others = (1...3).map { _ in
			Task {
				queued += 10
				started += 1
				return try await sender.send { await upload() }
			}
		}
		while started < 3 { await Task.yield() }
		XCTAssertEqual(batches, [10])
		gate?.resume()
		let total = try await first.value
		XCTAssertEqual(total, 40)
		for task in others {
			_ = try await task.value
		}
		XCTAssertEqual(batches, [10, 30])
	}

	func testExpiredNotificationDoesNotKeepWaitingForAnUnrelatedRefresh() async throws {
		let sender = ReaderAPIStatusSender()
		var gate: CheckedContinuation<Void, Never>?
		var passes = 0
		let refresh = Task {
			try await sender.send {
				passes += 1
				if passes == 1 {
					await withCheckedContinuation { gate = $0 }
				}
				return 1
			}
		}
		while gate == nil { await Task.yield() }
		var waiting = false
		var cancelled = false
		let notification = Task {
			waiting = true
			do {
				_ = try await sender.send { XCTFail("Duplicate sender"); return 0 }
			} catch is CancellationError {
				cancelled = true
			}
		}
		while !waiting { await Task.yield() }
		notification.cancel()
		let deadline = ContinuousClock.now + .seconds(2)
		while !cancelled, ContinuousClock.now < deadline { await Task.yield() }
		XCTAssertTrue(cancelled)
		gate?.resume()
		try await notification.value
		let count = try await refresh.value
		XCTAssertEqual(count, 2)
	}

	func testSenderReleasesAfterFailure() async throws {
		let sender = ReaderAPIStatusSender()
		do {
			_ = try await sender.send { throw URLError(.notConnectedToInternet) }
			XCTFail("Send should propagate errors")
		} catch is URLError {}
		let count = try await sender.send { 3 }
		XCTAssertEqual(count, 3)
	}
}
