//
//  PendingArticleNavigationState.swift
//  NetNewsWire
//

import Foundation

/// Coordinates in-flight cold-launch state restoration and asynchronous article deep-link fetches
/// so stale completions cannot navigate back to an article after the user has moved elsewhere.
struct PendingArticleNavigationState {
	private(set) var generation = 0
	private(set) var isRestoringState = false

	@discardableResult
	mutating func beginStateRestoration() -> Int {
		generation += 1
		isRestoringState = true
		return generation
	}

	mutating func finishStateRestoration() {
		isRestoringState = false
	}

	@discardableResult
	mutating func beginArticleDeepLink() -> Int {
		isRestoringState = false
		generation += 1
		return generation
	}

	@discardableResult
	mutating func cancel(clearRestoredArticleSelection: Bool = false) -> Bool {
		isRestoringState = false
		generation += 1
		return clearRestoredArticleSelection
	}

	func shouldCancelForSameSidebarItemSelection(isClearingSelection: Bool) -> Bool {
		!isClearingSelection || isRestoringState
	}

	func canCompleteStateRestoration(generation: Int, isExpectedSidebarItem: Bool, isShowingCollapsedHome: Bool) -> Bool {
		isRestoringState && self.generation == generation && isExpectedSidebarItem && !isShowingCollapsedHome
	}

	func isCurrent(_ generation: Int) -> Bool {
		self.generation == generation
	}
}
