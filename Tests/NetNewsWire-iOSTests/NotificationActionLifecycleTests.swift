#if os(iOS)
import XCTest
import UIKit
@testable import NetNewsWire

@MainActor final class NotificationActionLifecycleTests: XCTestCase {
	func testExpiredWaitCannotEndNextAssertionOrCallCompletionTwice() async throws {
		var callbacks = [BackgroundStatusWork.Expiration]()
		var ended = [Int]()
		let work = BackgroundStatusWork(begin: { expire in
			callbacks.append(expire)
			return UIBackgroundTaskIdentifier(rawValue: callbacks.count)
		}, end: { ended.append($0.rawValue) })
		var completions = 0
		let completion = NotificationCompletion { completions += 1 }
		var blocked: CheckedContinuation<Void, Never>?
		work.start(id: UUID(), expire: completion.finish, finished: { XCTFail("Stale job finished") }) {
			await withCheckedContinuation { blocked = $0 }
			completion.finish()
		}
		work.wait(whileBusy: { true }, completed: { XCTFail("Wait expired") }, expired: {})
		while blocked == nil { await Task.yield() }
		callbacks[0]()
		XCTAssertEqual(ended, [1])
		XCTAssertEqual(completions, 1)
		XCTAssertEqual(work.count, 0)

		work.wait(whileBusy: { true }, completed: {}, expired: {})
		callbacks[0]()
		blocked?.resume()
		await Task.yield()
		XCTAssertEqual(ended, [1])
		XCTAssertEqual(completions, 1)
		XCTAssertTrue(work.hasBackgroundTime)
		callbacks[1]()
		XCTAssertEqual(ended, [1, 2])
	}

	func testOverlappingWorkSharesOneAssertionAndDrainsOnce() async {
		var begins = 0
		var ends = 0
		var drained = 0
		let work = BackgroundStatusWork(begin: { _ in
			begins += 1
			return UIBackgroundTaskIdentifier(rawValue: 1)
		}, end: { _ in ends += 1 })
		for _ in 0..<4 {
			work.start(id: UUID(), expire: {}, finished: {
				if work.count == 0 { drained += 1 }
			}, operation: {})
			work.wait(whileBusy: { work.count > 0 }, completed: {}, expired: {})
		}
		XCTAssertEqual(work.count, 4)
		while work.isWaiting { await Task.yield() }
		XCTAssertEqual(begins, 1)
		XCTAssertEqual(ends, 1)
		XCTAssertEqual(drained, 1)
	}

	func testDeniedBackgroundTimeDoesNotEndInvalidIdentifier() async {
		let work = BackgroundStatusWork(begin: { _ in .invalid }, end: { _ in XCTFail("Invalid assertion ended") })
		work.wait(whileBusy: { false }, completed: {}, expired: {})
		XCTAssertFalse(work.hasBackgroundTime)
		await Task.yield()
		XCTAssertFalse(work.isWaiting)
	}

	func testUnfinishedActionsSurviveAnotherLaunchAndStayPrivate() throws {
		let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: directory) }
		let previous = NotificationDiagnostics(directory: directory)
		previous.start()
		let first = UUID(), second = UUID()
		previous.begin(first, account: "sensitive-account", action: "group-read")
		previous.begin(second, account: "sensitive-account", action: "read")
		previous.stage(first, "local complete, sending")
		previous.finish(second, outcome: "send returned")
		previous.addReport("memory limit exceeded")
		let next = NotificationDiagnostics(directory: directory)
		next.start()
		XCTAssertTrue(next.needsAttention)
		XCTAssertTrue(next.hasInterruption)
		XCTAssertTrue(next.text.contains("Exit cause unknown"))
		XCTAssertTrue(next.text.contains("memory limit exceeded"))
		XCTAssertTrue(next.text.contains("footprint_MiB"))
		XCTAssertFalse(next.text.contains("sensitive-account"))
		for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
			let contents = try String(contentsOf: url, encoding: .utf8)
			XCTAssertFalse(contents.contains("sensitive-account"))
		}
		next.acknowledge()
		for n in 1...70 { next.event("event-\(n)") }
		let later = NotificationDiagnostics(directory: directory)
		later.start()
		XCTAssertFalse(later.needsAttention)
		XCTAssertFalse(later.text.contains("event-1 "))
		XCTAssertTrue(later.text.contains("local complete, sending"))
		XCTAssertTrue(later.text.contains("action=group-read"))
		let file = try later.exportFile()
		defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
		let exported = try String(contentsOf: file, encoding: .utf8)
		XCTAssertEqual(exported.trimmingCharacters(in: .newlines), later.text)
		XCTAssertFalse(exported.contains("sensitive-account"))
		XCTAssertFalse(later.text.contains(String(second.uuidString.prefix(8))))
		later.clear()
		XCTAssertFalse(later.hasData)
		let cleared = NotificationDiagnostics(directory: directory)
		cleared.start()
		XCTAssertFalse(cleared.hasInterruption)
		XCTAssertFalse(cleared.text.contains("memory limit exceeded"))
	}

	func testSystemStackSummaryDropsFilenamesAndUnattributedThreads() {
		let data = Data(#"""
		{"callStacks":[
			{"threadAttributed":false,"callStackRootFrames":[{"binaryUUID":"5CDD93FA-D87F-4644-BC7C-F27351E16B91","offsetIntoBinaryTextSegment":999}]},
			{"threadAttributed":true,"callStackRootFrames":[{
				"binaryName":"sensitive", "binaryUUID":"5CDD93FA-D87F-4644-BC7C-F27351E16B91", "offsetIntoBinaryTextSegment":42,
				"subFrames":[{"binaryUUID":"not-a-uuid","offsetIntoBinaryTextSegment":12}]
			}]}
		]}
		"""#.utf8)
		XCTAssertEqual(NotificationMetrics.legacyFrames(from: data), "5CDD93FA-D87F-4644-BC7C-F27351E16B91+42")
		XCTAssertEqual(NotificationMetrics.legacyFrames(from: Data("invalid".utf8)), "")
	}

	func testExpiredAndFinishedOperationsDoNotTriggerInterruption() throws {
		let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: directory) }
		let log = NotificationDiagnostics(directory: directory)
		log.start()
		for reason in ["expired", "send returned", "send error -1009"] {
			let id = UUID()
			log.begin(id, account: "test", action: "group-read")
			log.finish(id, outcome: reason)
		}
		let next = NotificationDiagnostics(directory: directory)
		next.start()
		XCTAssertFalse(next.hasInterruption)
		XCTAssertTrue(next.text.contains("expired"))
	}
}
#endif
