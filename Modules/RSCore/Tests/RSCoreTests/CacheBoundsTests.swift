import Foundation
import Testing
@testable import RSCore

@Suite struct CacheBoundsTests {

	private struct SizedRecord: CacheRecord {
		let dateCreated: Date
		let cost: Int
		let payload: String
	}

	@Test func enforcesMaxCountAndEvictsOldestEntries() {
		let cache = Cache<SizedRecord>(timeToLive: 600, timeBetweenCleanups: 600, maxCount: 10)
		let base = Date()
		for i in 0..<20 {
			cache["k\(i)"] = SizedRecord(dateCreated: base.addingTimeInterval(TimeInterval(i)), cost: 1, payload: "v\(i)")
		}
		// Newest entries remain, oldest entries evicted.
		#expect(cache["k19"]?.payload == "v19")
		#expect(cache["k0"] == nil)
	}

	@Test func enforcesMaxCostBound() {
		let cache = Cache<SizedRecord>(timeToLive: 600, timeBetweenCleanups: 600, maxCount: 100, maxCost: 1024)
		let base = Date()
		for i in 0..<10 {
			cache["item-\(i)"] = SizedRecord(dateCreated: base.addingTimeInterval(TimeInterval(i)), cost: 300, payload: "p\(i)")
		}
		var survivingCost = 0
		for i in 0..<10 {
			if let rec = cache["item-\(i)"] {
				survivingCost += rec.cost
			}
		}
		#expect(survivingCost <= 1024)
		#expect(cache["item-9"] != nil)
	}

	@Test func macroProcessorHandlesLargeTemplatesFast() throws {
		let body = String(repeating: "<p>Lorem ipsum dolor sit amet, consectetur adipiscing elit.</p>\n", count: 1500)
		let template = "<html><head><title>[[title]]</title></head><body>[[body]]</body></html>"
		let start = ContinuousClock.now
		for _ in 0..<50 {
			let rendered = try MacroProcessor.renderedText(withTemplate: template, substitutions: ["title": "Bench", "body": body])
			#expect(rendered.utf8.count > body.utf8.count)
		}
		let elapsed = ContinuousClock.now - start
		#expect(elapsed < .seconds(1))
	}
}
