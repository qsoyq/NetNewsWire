import XCTest
@testable import NetNewsWire

final class PendingArticleNavigationStateTests: XCTestCase {

	func testColdLaunchRestorationSucceedsWhenUserStaysOnRestoredFeed() {
		var state = PendingArticleNavigationState()
		let generation = state.beginStateRestoration()

		XCTAssertTrue(state.isRestoringState)
		XCTAssertTrue(state.canCompleteStateRestoration(generation: generation, isExpectedSidebarItem: true, isShowingCollapsedHome: false))

		state.finishStateRestoration()
		XCTAssertFalse(state.isRestoringState)
		XCTAssertFalse(state.canCompleteStateRestoration(generation: generation, isExpectedSidebarItem: true, isShowingCollapsedHome: false))
	}

	func testReturningHomeDuringColdLaunchInvalidatesInFlightRestorationAndClearsSelection() {
		var state = PendingArticleNavigationState()
		let generation = state.beginStateRestoration()

		let shouldClearPersistedArticle = state.cancel(clearRestoredArticleSelection: true)

		XCTAssertTrue(shouldClearPersistedArticle)
		XCTAssertFalse(state.isRestoringState)
		XCTAssertFalse(state.isCurrent(generation))
		XCTAssertFalse(state.canCompleteStateRestoration(generation: generation, isExpectedSidebarItem: true, isShowingCollapsedHome: false))
	}

	func testCollapsedHomeGuardBlocksRestorationEvenWithoutPriorCancel() {
		var state = PendingArticleNavigationState()
		let generation = state.beginStateRestoration()

		XCTAssertFalse(state.canCompleteStateRestoration(generation: generation, isExpectedSidebarItem: true, isShowingCollapsedHome: true))
		XCTAssertFalse(state.canCompleteStateRestoration(generation: generation, isExpectedSidebarItem: false, isShowingCollapsedHome: false))
	}

	func testSwitchingFeedOrArticleInvalidatesPendingRestoration() {
		var state = PendingArticleNavigationState()
		let restorationGeneration = state.beginStateRestoration()

		XCTAssertFalse(state.cancel(clearRestoredArticleSelection: false))
		XCTAssertFalse(state.isRestoringState)
		XCTAssertFalse(state.canCompleteStateRestoration(generation: restorationGeneration, isExpectedSidebarItem: true, isShowingCollapsedHome: false))
	}

	func testDeepLinkSupersedesRestorationAndIgnoresInitialNilSidebarNoOp() {
		var state = PendingArticleNavigationState()
		let restorationGeneration = state.beginStateRestoration()
		let deepLinkGeneration = state.beginArticleDeepLink()

		XCTAssertFalse(state.isRestoringState)
		XCTAssertFalse(state.isCurrent(restorationGeneration))
		XCTAssertTrue(state.isCurrent(deepLinkGeneration))

		// Initial Home appearance on notification cold launch calls selectSidebarItem(nil) while timelineFeed is already nil.
		XCTAssertFalse(state.shouldCancelForSameSidebarItemSelection(isClearingSelection: true))
		// Explicit tap on a feed or clearing during active state restoration must still cancel.
		XCTAssertTrue(state.shouldCancelForSameSidebarItemSelection(isClearingSelection: false))
	}

	func testSameSidebarNilSelectionCancelsWhenStateRestorationIsActive() {
		var state = PendingArticleNavigationState()
		_ = state.beginStateRestoration()

		XCTAssertTrue(state.shouldCancelForSameSidebarItemSelection(isClearingSelection: true))
	}

	func testSuspendCancelPreservesPersistedArticleSelection() {
		var state = PendingArticleNavigationState()
		let generation = state.beginStateRestoration()

		XCTAssertFalse(state.cancel(clearRestoredArticleSelection: false))
		XCTAssertFalse(state.isRestoringState)
		XCTAssertFalse(state.isCurrent(generation))
	}

	func testLaterRestorationGenerationIsNotAffectedByStaleCheck() {
		var state = PendingArticleNavigationState()
		let firstGeneration = state.beginStateRestoration()
		let secondGeneration = state.beginStateRestoration()

		XCTAssertFalse(state.isCurrent(firstGeneration))
		XCTAssertFalse(state.canCompleteStateRestoration(generation: firstGeneration, isExpectedSidebarItem: true, isShowingCollapsedHome: false))
		XCTAssertTrue(state.isCurrent(secondGeneration))
		XCTAssertTrue(state.canCompleteStateRestoration(generation: secondGeneration, isExpectedSidebarItem: true, isShowingCollapsedHome: false))
	}
}
