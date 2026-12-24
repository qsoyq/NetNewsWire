//
//  Cache.swift
//
//
//  Created by Brent Simmons on 10/12/24.
//

import Foundation
import os

public protocol CacheRecord: Sendable {
	var dateCreated: Date { get }
	var cost: Int { get }
}

public extension CacheRecord {
	var cost: Int { 0 }
}

public final class Cache<T: CacheRecord>: Sendable {

	public let timeToLive: TimeInterval
	public let timeBetweenCleanups: TimeInterval
	public let maxCount: Int?
	public let maxCost: Int?

	private struct State: Sendable {
		var lastCleanupDate = Date()
		var cache = [String: T]()
		var totalCost = 0
	}
	private let stateLock = OSAllocatedUnfairLock(initialState: State())

	public init(timeToLive: TimeInterval, timeBetweenCleanups: TimeInterval, maxCount: Int? = nil, maxCost: Int? = nil) {
		self.timeToLive = timeToLive
		self.timeBetweenCleanups = timeBetweenCleanups
		self.maxCount = maxCount
		self.maxCost = maxCost
	}

	public subscript(_ key: String) -> T? {
		get {
			stateLock.withLock { state in

				cleanupIfNeeded(&state)

				guard let value = state.cache[key] else {
					return nil
				}
				if value.dateCreated.timeIntervalSinceNow < -timeToLive {
					state.totalCost = max(0, state.totalCost - value.cost)
					state.cache[key] = nil
					return nil
				}

				return value
			}
		}
		set {
			stateLock.withLock { state in
				cleanupIfNeeded(&state)
				if let previous = state.cache[key] {
					state.totalCost = max(0, state.totalCost - previous.cost)
				}
				state.cache[key] = newValue
				if let newValue {
					state.totalCost += newValue.cost
					enforceLimits(&state)
				}
			}
		}
	}

	public func cleanup() {
		stateLock.withLock { state in
			cleanupIfNeeded(&state)
		}
	}

	public func removeAll() {
		stateLock.withLock { state in
			state.cache.removeAll()
			state.totalCost = 0
		}
	}
}

extension Cache {

	private func cleanupIfNeeded(_ state: inout State) {
		let currentDate = Date()
		guard state.lastCleanupDate.timeIntervalSince(currentDate) < -timeBetweenCleanups else {
			return
		}

		var keysToDelete = [String]()
		for (key, value) in state.cache {
			if value.dateCreated.timeIntervalSince(currentDate) < -timeToLive {
				keysToDelete.append(key)
			}
		}

		for key in keysToDelete {
			if let removed = state.cache.removeValue(forKey: key) {
				state.totalCost = max(0, state.totalCost - removed.cost)
			}
		}

		state.lastCleanupDate = currentDate
	}

	private func enforceLimits(_ state: inout State) {
		let exceedsCount = maxCount.map { state.cache.count > $0 } ?? false
		let exceedsCost = maxCost.map { state.totalCost > $0 } ?? false
		guard exceedsCount || exceedsCost else {
			return
		}

		let sorted = state.cache.sorted { $0.value.dateCreated < $1.value.dateCreated }
		let targetCount = maxCount.map { max(1, $0 * 80 / 100) }
		let targetCost = maxCost.map { max(0, $0 * 80 / 100) }

		for (key, value) in sorted {
			let overCount = targetCount.map { state.cache.count > $0 } ?? false
			let overCost = targetCost.map { state.totalCost > $0 } ?? false
			guard overCount || overCost else {
				break
			}
			state.cache[key] = nil
			state.totalCost = max(0, state.totalCost - value.cost)
		}
	}
}
