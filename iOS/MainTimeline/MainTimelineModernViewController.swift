//
//  MainTimelineModernViewController.swift
//  NetNewsWire-iOS
//
//  Created by Stuart Breckenridge on 25/01/2026.
//  Copyright © 2026 Ranchero Software. All rights reserved.
//

import UIKit
import os
import WebKit
import RSCore
import RSWeb
import HTMLMetadata
import Account
import Articles
import ErrorLog
import Images

final class MainTimelineModernViewController: UIViewController, UndoableCommandRunner {

	// MARK: Private Variables
	private var numberOfTextLines = 0
	private var iconSize = IconSize.medium
	private lazy var feedTapGestureRecognizer = UITapGestureRecognizer(target: self, action: #selector(showFeedInspector(_:)))
	private lazy var filterButton = UIBarButtonItem(image: Assets.Images.filter, style: .plain, target: self, action: #selector(toggleFilter(_:)))
	private lazy var sortDirectionButton = UIBarButtonItem(image: sortDirectionButtonImage(), style: .plain, target: self, action: #selector(toggleSortDirection(_:)))
	private lazy var nextUnreadButton = UIBarButtonItem(image: Assets.Images.nextUnread, style: .plain, target: self, action: #selector(nextUnread(_:)))
	private let refreshProgressView = RefreshProgressView(frame: .zero)
	private lazy var refreshBarItem = UIBarButtonItem(customView: refreshProgressView)
	private var isToolbarProgressViewShowing = false
	private var dataSource: UICollectionViewDiffableDataSource<Int, TimelineArticleID>?
	private var articlesByID = [TimelineArticleID: Article]()
	private var previousArticlesByID = [TimelineArticleID: Article]()
	private var snapshotPreparationTask: Task<Void, Never>?
	private var snapshotPreparationState = TimelinePreparationState()
	private var snapshotPreparationRevision: Int?
	private var preparedSnapshot: TimelinePreparedArticles?
	private var preparedSnapshotRevision: Int?
	private var pendingSnapshotCompletions: [() -> Void]?
	private var snapshotState = TimelineSnapshotState()
	private var appliedSnapshotRevision: Int?
	private var pendingUpdateCheckScheduled = false
	private var needsVisibleCellReload = false
	private var isInteractingWithTimeline: Bool {
		guard let collectionView else { return false }
		return collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating
	}
	var didPushArticleViewController = false

	private var timelineFeed: SidebarItem? {
		assert(coordinator != nil)
		return coordinator?.timelineFeed
	}

	private var showIcons: Bool {
		assert(coordinator != nil)
		return coordinator?.showIcons ?? false
	}

	private var currentArticle: Article? {
		assert(coordinator != nil)
		return coordinator?.currentArticle
	}

	private var timelineMiddleIndexPath: IndexPath? {
		get {
			coordinator?.timelineMiddleIndexPath
		}
		set {
			coordinator?.timelineMiddleIndexPath = newValue
		}
	}

	private var isTimelineViewControllerPending: Bool {
		get {
			coordinator?.isTimelineViewControllerPending ?? false
		}
		set {
			coordinator?.isTimelineViewControllerPending = newValue
		}
	}

	private var timelineIconImage: IconImage? {
		assert(coordinator != nil)
		return coordinator?.timelineIconImage
	}

	private var timelineDefaultReadFilterType: ReadFilterType {
		return timelineFeed?.defaultReadFilterType ?? .none
	}

	private var isReadArticlesFiltered: Bool {
		assert(coordinator != nil)
		return coordinator?.isReadArticlesFiltered ?? false
	}

	private var isTimelineUnreadAvailable: Bool {
		assert(coordinator != nil)
		return coordinator?.isTimelineUnreadAvailable ?? false
	}

	private var isRootSplitCollapsed: Bool {
		assert(coordinator != nil)
		return coordinator?.isRootSplitCollapsed ?? false
	}

	private func isSidebarHidden(for displayMode: UISplitViewController.DisplayMode? = nil) -> Bool {
		if isRootSplitCollapsed {
			return true
		}
		let mode = displayMode ?? splitViewController?.displayMode ?? .automatic
		// Sidebar is hidden only in these specific modes
		let sidebarHidden = mode == .secondaryOnly || mode == .oneBesideSecondary || mode == .oneOverSecondary
		return sidebarHidden
	}

	private var articles: ArticleArray? {
		assert(coordinator != nil)
		return coordinator?.articles
	}

	private func article(for identifier: TimelineArticleID) -> Article? {
		articlesByID[identifier] ?? previousArticlesByID[identifier]
	}

	private func article(at indexPath: IndexPath, dataSource: UICollectionViewDiffableDataSource<Int, TimelineArticleID>) -> Article? {
		guard let identifier = dataSource.itemIdentifier(for: indexPath) else {
			return nil
		}
		return article(for: identifier)
	}

	private lazy var navigationBarTitleLabel: UILabel = {
		let label = UILabel()
		label.font = UIFont.preferredFont(forTextStyle: .subheadline).bold()
		label.isUserInteractionEnabled = true
		label.numberOfLines = 1
		label.textAlignment = .center
		label.adjustsFontForContentSizeCategory = false
		let tap = UITapGestureRecognizer(target: self, action: #selector(showFeedInspector(_:)))
		label.addGestureRecognizer(tap)
		let pointerInteraction = UIPointerInteraction(delegate: nil)
		label.addInteraction(pointerInteraction)
		label.text = " " // Placeholder avoids iOS 26 UINavigationBar crash.
		label.sizeToFit()
		return label
	}()

	private lazy var navigationBarSubtitleTitleLabel: UILabel = {
		let label = UILabel()
		label.font = .systemFont(ofSize: 12)
		label.textColor = .systemGray
		label.textAlignment = .center
		label.isUserInteractionEnabled = true
		label.adjustsFontForContentSizeCategory = false
		let tap = UITapGestureRecognizer(target: self, action: #selector(showFeedInspector(_:)))
		label.addGestureRecognizer(tap)
		label.text = " " // Placeholder avoids iOS 26 UINavigationBar crash.
		label.sizeToFit()
		return label
	}()

	// MARK: Variables
	weak var coordinator: SceneCoordinator?
	var undoableCommands = [UndoableCommand]()
	override var keyCommands: [UIKeyCommand]? {
		// If the first responder is the WKWebView (PreloadedWebView) we don’t want to supply any keyboard
		// commands that the system is looking for by going up the responder chain. They will interfere with
		// the WKWebViews built in hardware keyboard shortcuts, specifically the up and down arrow keys.
		guard let current = UIResponder.currentFirstResponder, !(current is PreloadedWebView) else { return nil }

		return keyboardManager.keyCommands
	}
	override var canBecomeFirstResponder: Bool {
		true
	}

	// MARK: Private Constants
	private lazy var feedSearchResultsController: FeedSearchResultsViewController = {
		let controller = FeedSearchResultsViewController()
		controller.onFeedSelected = { [weak self] feed in
			self?.selectFeedSearchResult(feed)
		}
		return controller
	}()
	private lazy var searchController = UISearchController(searchResultsController: feedSearchResultsController)
	private var pendingFeedSearchSelection: Feed?
	private var feedAuthorSearchTask: Task<Void, Never>?
	private var feedAuthorSearchQuery: String?
	private let keyboardManager = KeyboardManager(type: .timeline)
	private static let logger = Logger(subsystem: Logger.nnwSubsystem, category: "MainTimelineModernViewController")

	// MARK: Constants
	private let scrollPositionQueue = CoalescingQueue(name: "Timeline Scroll Position", interval: 0.3, maxInterval: 1.0)
	private let updateQueue = CoalescingQueue(name: "Timeline Update Queue", interval: 0.5, maxInterval: 1.0)

	// MARK: - IBOutlets
	@IBOutlet var markAllAsReadButton: UIBarButtonItem?
	@IBOutlet var collectionView: UICollectionView?

    override func viewDidLoad() {
        super.viewDidLoad()

		assert(collectionView != nil)
		dataSource = makeDataSource(collectionView!)

		addNotificationObservers()

		assert(dataSource != nil)
		configureCollectionView(dataSource!)

		configureSearchController()
		definesPresentationContext = true

		numberOfTextLines = AppDefaults.shared.timelineNumberOfLines
		iconSize = AppDefaults.shared.timelineIconSize

		assert(collectionView?.refreshControl != nil)
		collectionView?.refreshControl = UIRefreshControl()
		collectionView?.refreshControl?.addTarget(self, action: #selector(refreshAccounts(_:)), for: .valueChanged)

		configureToolbar()
		resetUI(resetScroll: true)

		// Load the table and then scroll to the saved position if available
		applyChanges(animated: false) {
			if let restoreIndexPath = self.timelineMiddleIndexPath {
				self.collectionView?.scrollToItem(at: restoreIndexPath, at: .centeredVertically, animated: false)
			}
		}

		// Disable swipe back on iPad Mice
		guard let gesture = self.navigationController?.interactivePopGestureRecognizer as? UIPanGestureRecognizer else {
			return
		}
		gesture.allowedScrollTypesMask = []

		navigationItem.title = nil // Don’t let "Timeline" accidentally show
		navigationItem.largeTitleDisplayMode = .never
		navigationItem.titleView = navigationBarTitleLabel
		if #available(iOS 26, *) {
			navigationItem.subtitleView = navigationBarSubtitleTitleLabel
		}
        // Do any additional setup after loading the view.
    }

	override func viewDidLayoutSubviews() {
		super.viewDidLayoutSubviews()
		updateToolbarProgressView()
		coordinator?.timelineDidLayout()
	}

	override func viewWillAppear(_ animated: Bool) {
		Self.logger.debug("MainTimelineModernViewController: viewWillAppear")

		super.viewWillAppear(animated)
		self.navigationController?.isToolbarHidden = false

		// If the nav bar is hidden, fade it in to avoid it showing stuff as it is getting laid out
		if navigationController?.navigationBar.isHidden ?? false {
			navigationController?.navigationBar.alpha = 0
		}

		// Re-assert small title in case the shared iPhone nav bar was left in large mode.
		// <https://github.com/Ranchero-Software/NetNewsWire/issues/5141>
		navigationItem.largeTitleDisplayMode = .never

		updateNavigationBarTitle(coordinator?.timelineFeed?.nameForDisplay ?? "")
		coordinator?.updateNavigationBarSubtitles(nil)
		updateToolbarProgressView()

		// Articles can change while this view is off screen, so always show what the model holds.
		applyChanges(animated: false)
	}

	override func viewDidAppear(_ animated: Bool) {
		Self.logger.debug("MainTimelineModernViewController: viewDidAppear")

		super.viewDidAppear(animated)
		isTimelineViewControllerPending = false
		if navigationController?.navigationBar.alpha == 0 {
			UIView.animate(withDuration: 0.5) {
				self.navigationController?.navigationBar.alpha = 1
			}
		}

		// Deselect only when returning from article navigation, and not while
		// another article push is in flight.
		// <https://github.com/Ranchero-Software/NetNewsWire/issues/5417>
		if let coordinator, coordinator.isRootSplitCollapsed,
		   didPushArticleViewController,
		   !coordinator.isArticleViewControllerPending {
			didPushArticleViewController = false
			self.deselectIfNecessary()
		}

		// The visible cells can settle after viewWillAppear's refresh during a pop.
		collectionView?.layoutIfNeeded()
		reloadVisibleCells()
	}

	func deselectIfNecessary() {
		Self.logger.debug("MainTimelineModernViewController: deselectIfNecessary")

		guard traitCollection.userInterfaceIdiom == .phone else {
			return
		}
		guard let coordinator, coordinator.isRootSplitCollapsed else {
			return
		}

		if coordinator.currentArticle != nil {
			Self.logger.debug("MainTimelineModernViewController: deselectIfNecessary deselecting")
			if let indexPath = collectionView?.indexPathsForSelectedItems?.first {
				collectionView?.deselectItem(at: indexPath, animated: true)
			}
			coordinator.selectArticle(nil)
		}
	}

	func restoreSelectionIfNecessary(adjustScroll: Bool) {
		Self.logger.debug("MainTimelineModernViewController: restoreSelectionIfNecessary")
		guard let collectionView else {
			return
		}
		if let article = currentArticle, let dataSource, let indexPath = dataSource.indexPath(for: TimelineArticleID(article)) {
			if adjustScroll {
				Self.logger.debug("MainTimelineModernViewController: restoreSelectionIfNecessary selecting item and adjusting scroll")
				collectionView.selectItemAndScrollIfNotVisible(at: indexPath, animations: [])
			} else {
				let indexPaths = collectionView.indexPathsForSelectedItems ?? []
				if !indexPaths.contains(indexPath) {
					Self.logger.debug("MainTimelineModernViewController: restoreSelectionIfNecessary does not contain selected index path")
					collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
				}
			}
		}
	}

	func updateNavigationBarTitle(_ text: String) {
		navigationItem.title = text
		if let label = navigationItem.titleView as? UILabel {
			label.text = text
			label.isUserInteractionEnabled = ((coordinator?.timelineFeed as? PseudoFeed) == nil)
			label.sizeToFit()
		}
	}

	func updateNavigationBarSubtitle(_ text: String) {
		if #available(iOS 26, *), let label = navigationItem.subtitleView as? UILabel {
			label.text = text
			label.isUserInteractionEnabled = ((coordinator?.timelineFeed as? PseudoFeed) == nil)
			label.sizeToFit()
		}
	}

	func reinitializeArticles(resetScroll: Bool) {
		Self.logger.debug("MainTimelineModernViewController: reinitializeArticles")
		guard isViewLoaded else {
			return
		}
		resetUI(resetScroll: resetScroll)
		restoreSelectionIfNecessary(adjustScroll: false)
	}

	func reloadArticles(animated: Bool, resetScroll: Bool = false) {
		Self.logger.debug("MainTimelineModernViewController: reloadArticles")
		guard isViewLoaded else {
			return
		}
		if resetScroll {
			let revision = coordinator?.articlesRevision ?? 0
			snapshotState.requestScrollReset(revision: revision)
			PerformanceDiagnosticLog.event(operation: "Timeline scroll reset", message: "requested revision=\(revision)")
		}
		applyChanges(animated: animated)
	}

	func cancelPendingScrollReset() {
		snapshotState.cancelScrollReset()
	}

	func updateArticleSelection(animations: Animations) {
		Self.logger.debug("MainTimelineModernViewController: updateArticleSelection")
		guard isViewLoaded, let collectionView, let dataSource else {
			return
		}

		if let article = currentArticle,
		   let indexPath = dataSource.indexPath(for: TimelineArticleID(article)), let indexPaths = collectionView.indexPathsForSelectedItems {
			if indexPaths.contains(indexPath) {
				return
			}
			collectionView.selectItemAndScrollIfNotVisible(at: indexPath, animations: animations)
		} else {
			collectionView.selectItem(at: nil, animated: animations.contains(.select), scrollPosition: .centeredVertically)
		}

		queueUpdateUI()
	}

	func queueUpdateUI() {
		updateQueue.add(self, #selector(updateUI))
	}

	@objc func updateUI() {
		Self.logger.debug("MainTimelineModernViewController: updateUI")

		updateToolbar()
	}

	func hideSearch(completion: (() -> Void)? = nil) {
		guard let searchController = navigationItem.searchController, searchController.isActive else {
			completion?()
			return
		}
		searchController.isActive = false
		guard let transitionCoordinator = searchController.transitionCoordinator else {
			completion?()
			return
		}
		transitionCoordinator.animate(alongsideTransition: nil) { _ in
			completion?()
		}
	}

	func showSearchAll() {
		navigationItem.searchController?.isActive = true
		navigationItem.searchController?.searchBar.selectedScopeButtonIndex = 1
		navigationItem.searchController?.searchBar.becomeFirstResponder()
	}

	func focus() {
		Self.logger.debug("MainTimelineModernViewController: focus")
		becomeFirstResponder()
	}

	private func selectFeedSearchResult(_ feed: Feed) {
		pendingFeedSearchSelection = feed
		hideSearch()
	}

	private func updateSearchScope(_ scope: SearchScope) {
		let feedsScope = scope == .feeds
		feedSearchResultsController.view.isHidden = !feedsScope
		searchController.searchBar.placeholder = feedsScope
			? NSLocalizedString("Search Feed Authors", comment: "Search Feed Authors")
			: NSLocalizedString("Search Articles", comment: "Search Articles")
	}

	// MARK: - Reloading

	func queueReloadAvailableCells() {
		updateQueue.add(self, #selector(reloadVisibleCells))
	}

	@objc private func reloadVisibleCells() {
		Self.logger.debug("MainTimelineModernViewController: reloadVisibleCells")
		guard isViewLoaded, let collectionView, let dataSource else {
			return
		}
		let indexPaths = collectionView.indexPathsForVisibleItems

		let visibleArticles = indexPaths.compactMap { article(at: $0, dataSource: dataSource) }
		reloadCells(visibleArticles)
	}

	private func reloadCells(_ articles: [Article]) {
		Self.logger.debug("MainTimelineModernViewController: reloadCells")
		guard !articles.isEmpty, let dataSource, let collectionView else {
			return
		}
		guard !isInteractingWithTimeline, !snapshotState.isApplying else {
			needsVisibleCellReload = true
			schedulePendingUpdateCheck()
			return
		}
		// Updating visible cell data avoids diffing the entire snapshot for a status or icon change.
		let identifiers = Set(articles.map(TimelineArticleID.init))
		for indexPath in collectionView.indexPathsForVisibleItems {
			guard let identifier = dataSource.itemIdentifier(for: indexPath), identifiers.contains(identifier),
				let article = article(for: identifier),
				let cell = collectionView.cellForItem(at: indexPath) as? MainTimelineCell else { continue }
			cell.cellData = configure(article: article)
		}
	}

	@objc func refreshAccounts(_ sender: Any) {
		collectionView?.refreshControl?.endRefreshing()

		// This is a hack to make sure that an error dialog doesn’t interfere with dismissing the refreshControl.
		// If the error dialog appears too closely to the call to endRefreshing, then the refreshControl never disappears.
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
			appDelegate.manualRefresh(errorHandler: ErrorHandler.present(self))
		}
	}

	// MARK: - Keyboard shortcuts

	@objc func selectNextUp(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.selectPrevArticle()
	}

	@objc func selectNextDown(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.selectNextArticle()
	}

	@objc func navigateToSidebar(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.navigateToFeeds()
	}

	@objc func navigateToDetail(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.navigateToDetail()
	}

	@objc func showFeedInspector(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.showFeedInspector()
	}

	// MARK: - IBActions

	@objc func openInBrowser(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.showBrowserForCurrentArticle()
	}

	@objc func openInAppBrowser(_ sender: Any?) {
		assert(coordinator != nil)
		coordinator?.showInAppBrowser()
	}

	@IBAction func toggleFilter(_ sender: Any) {
		assert(coordinator != nil)
		coordinator?.toggleReadArticlesFilter()
	}

	@IBAction func toggleSortDirection(_ sender: Any) {
		assert(coordinator != nil)
		coordinator?.toggleTimelineSortDirection()
	}

	private func markAllAsReadInTimeline() {
		guard let coordinator else {
			return
		}
		coordinator.markAllAsReadInTimeline(coordinator.articles)
	}

	@IBAction func markAllAsRead(_ sender: Any?) {
		guard let coordinator else {
			assertionFailure("Expected coordinator")
			return
		}
		let title = NSLocalizedString("Mark All as Read", comment: "Command")

		let articlesToMark = coordinator.articles

		if let source = sender as? UIBarButtonItem {
			MarkAsReadAlertController.confirm(self, coordinator: coordinator, confirmTitle: title, sourceType: source) { [weak self] in
				self?.coordinator?.markAsReadAndShowSidebar(articlesToMark)
			}
		}

		if sender is UIKeyCommand {
			guard let collectionView else {
				return
			}
			guard let indexPath = collectionView.indexPathsForSelectedItems?.first, let contentView = collectionView.cellForItem(at: indexPath)?.contentView else {
				return
			}

			MarkAsReadAlertController.confirm(self, coordinator: coordinator, confirmTitle: title, sourceType: contentView) { [weak self] in
				self?.coordinator?.markAsReadAndShowSidebar(articlesToMark)
			}
		}
	}

	@IBAction func nextUnread(_ sender: Any) {
		assert(coordinator != nil)
		coordinator?.selectNextUnread()
	}

    /*
    // MARK: - Navigation

    // In a storyboard-based application, you will often want to do a little preparation before navigation
    override func prepare(for segue: UIStoryboardSegue, sender: Any?) {
        // Get the new view controller using segue.destination.
        // Pass the selected object to the new view controller.
    }
    */

}

// MARK: - UICollectionViewDelegate

extension MainTimelineModernViewController: UICollectionViewDelegate {
	func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
		guard let dataSource, let article = article(at: indexPath, dataSource: dataSource),
			  let cell = cell as? MainTimelineCell,
			  cell.cellData?.accountID == article.accountID,
			  cell.cellData?.articleID == article.articleID else {
			return
		}
		// Refresh the displayed item even if its status changed while it was off screen.
		cell.cellData = configure(article: article)
	}

	func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
		becomeFirstResponder()
		if let dataSource, let article = article(at: indexPath, dataSource: dataSource) {
			coordinator?.selectArticle(article, animations: [.scroll, .select, .navigation])
		}
	}

	func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
		if !decelerate {
			applyPendingSnapshotIfNeeded()
		}
	}

	func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
		applyPendingSnapshotIfNeeded()
	}

	func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
		applyPendingSnapshotIfNeeded()
	}

	func scrollViewDidScroll(_ scrollView: UIScrollView) {
		// Tracking can finish without deceleration (for example after a cancelled gesture).
		if !isInteractingWithTimeline {
			applyPendingSnapshotIfNeeded()
		}
	}

	func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
		guard let firstIndex = indexPaths.first, let dataSource, let article = article(at: firstIndex, dataSource: dataSource) else { return nil }

		return UIContextMenuConfiguration(identifier: firstIndex.row as NSCopying, previewProvider: nil, actionProvider: { [weak self] _ in

			guard let self = self else { return nil }

			var menuElements = [UIMenuElement]()

			var markActions = [UIAction]()
			if let action = self.toggleArticleReadStatusAction(article) {
				markActions.append(action)
			}
			markActions.append(self.toggleArticleStarStatusAction(article))
			if let action = self.markAboveAsReadAction(article, indexPath: firstIndex) {
				markActions.append(action)
			}
			if let action = self.markBelowAsReadAction(article, indexPath: firstIndex) {
				markActions.append(action)
			}
			if let action = self.markAboveAsUnreadAction(article) {
				markActions.append(action)
			}
			if let action = self.markBelowAsUnreadAction(article) {
				markActions.append(action)
			}
			menuElements.append(UIMenu(title: "", options: .displayInline, children: markActions))

			var secondaryActions = [UIAction]()
			if let action = self.discloseFeedAction(article) {
				secondaryActions.append(action)
			}
			if let action = self.markAllInFeedAsReadAction(article, indexPath: firstIndex) {
				secondaryActions.append(action)
			}
			if !secondaryActions.isEmpty {
				menuElements.append(UIMenu(title: "", options: .displayInline, children: secondaryActions))
			}

			var copyActions = [UIAction]()
			if let action = self.copyArticleURLAction(article) {
				copyActions.append(action)
			}
			if let action = self.copyExternalURLAction(article) {
				copyActions.append(action)
			}
			if !copyActions.isEmpty {
				menuElements.append(UIMenu(title: "", options: .displayInline, children: copyActions))
			}

			if let action = self.openInBrowserAction(article) {
				menuElements.append(UIMenu(title: "", options: .displayInline, children: [action]))
			}

			if let action = self.shareAction(article, indexPath: firstIndex) {
				menuElements.append(UIMenu(title: "", options: .displayInline, children: [action]))
			}

			return UIMenu(title: "", children: menuElements)

		})
	}

	func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration, highlightPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
		guard let row = configuration.identifier as? Int,
			  let cell = collectionView.cellForItem(at: IndexPath(row: row, section: 0)),
			  cell.window != nil else {
			return nil
		}

		let previewView = cell.contentView
		var bounds = previewView.bounds
		let parameters = UIPreviewParameters()
		parameters.backgroundColor = cell.isSelected ? cell.backgroundConfiguration?.backgroundColor : .tertiarySystemBackground
		if let insets = cell.backgroundConfiguration?.backgroundInsets {
			bounds = bounds.inset(by: UIEdgeInsets(top: insets.top,
												   left: -insets.leading - 4,
												   bottom: insets.bottom,
												   right: -insets.trailing - 4))
		}
		parameters.visiblePath = UIBezierPath(roundedRect: bounds,
											  cornerRadius: 20)
		return UITargetedPreview(view: cell, parameters: parameters)
	}

	func collectionView(_ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration, dismissalPreviewForItemAt indexPath: IndexPath) -> UITargetedPreview? {
		guard let row = configuration.identifier as? Int,
			  let cell = collectionView.cellForItem(at: IndexPath(row: row, section: 0)),
			  cell.window != nil else {
			return nil
		}

		let previewView = cell.contentView
		var bounds = previewView.bounds
		let parameters = UIPreviewParameters()
		parameters.backgroundColor = cell.isSelected ? cell.backgroundConfiguration?.backgroundColor : .tertiarySystemBackground
		if let insets = cell.backgroundConfiguration?.backgroundInsets {
			bounds = bounds.inset(by: UIEdgeInsets(top: insets.top,
												   left: -insets.leading - 4,
												   bottom: insets.bottom,
												   right: -insets.trailing - 4))
		}
		parameters.visiblePath = UIBezierPath(roundedRect: bounds,
											  cornerRadius: 20)
		return UITargetedPreview(view: cell, parameters: parameters)
	}

}

// MARK: - Toolbar Progress View

extension MainTimelineModernViewController {

	func updateToolbarProgressView(for displayMode: UISplitViewController.DisplayMode? = nil) {
		if #available(iOS 26, *) {
			return
		}

		isToolbarProgressViewShowing = isSidebarHidden(for: displayMode)
		rebuildToolbarItems()
	}
}

// MARK: - Split View State

extension MainTimelineModernViewController {

	/// The selection style — full-bleed gray when collapsed, rounded accent when
	/// expanded — depends on the split view state, so visible cells need a refresh
	/// when it changes.
	func splitViewStateDidChange() {
		guard let collectionView else {
			return
		}
		for cell in collectionView.visibleCells {
			cell.setNeedsUpdateConfiguration()
		}
	}
}

// MARK: Private API
extension MainTimelineModernViewController {

	private func addNotificationObservers() {
		NotificationCenter.default.addObserver(self, selector: #selector(unreadCountDidChange(_:)), name: .UnreadCountDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(statusesDidChange(_:)), name: .StatusesDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(feedIconDidBecomeAvailable(_:)), name: .feedIconDidBecomeAvailable, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(avatarDidBecomeAvailable(_:)), name: .AvatarDidBecomeAvailable, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(faviconDidBecomeAvailable(_:)), name: .FaviconDidBecomeAvailable, object: nil)

		// TODO: fix this temporary hack, which will probably require refactoring image handling.
		// We want to know when to possibly reconfigure our cells with a new image, and we don’t
		// always know when an image is available — but watching the .htmlMetadataAvailable Notification
		// lets us know that it’s time to request an image.
		NotificationCenter.default.addObserver(self, selector: #selector(faviconDidBecomeAvailable(_:)), name: .htmlMetadataAvailable, object: nil)

		NotificationCenter.default.addObserver(self, selector: #selector(timelineIconSizeDidChange(_:)), name: .timelineIconSizeDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(timelineNumberOfLinesDidChange(_:)), name: .timelineNumberOfLinesDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(contentSizeCategoryDidChange), name: UIContentSizeCategory.didChangeNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(displayNameDidChange), name: .DisplayNameDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(willEnterForeground(_:)), name: UIApplication.willEnterForegroundNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(handleLowMemory(_:)), name: .lowMemory, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(handleAppDidGoToBackground(_:)), name: .appDidGoToBackground, object: nil)
	}

	private func configureSearchController() {
		// Setup the Search Controller
		searchController.delegate = self
		searchController.searchResultsUpdater = self
		searchController.obscuresBackgroundDuringPresentation = false
		searchController.searchBar.delegate = self
		feedSearchResultsController.coordinator = coordinator
		feedSearchResultsController.view.isHidden = true
		searchController.searchBar.placeholder = NSLocalizedString("Search Articles", comment: "Search Articles")
		searchController.searchBar.scopeButtonTitles = [
			NSLocalizedString("Here", comment: "Here"),
			NSLocalizedString("All Articles", comment: "All Articles"),
			NSLocalizedString("Feed Authors", comment: "Feed Authors")
		]
		searchController.searchBar.barTintColor = .clear
		searchController.searchBar.scopeBarBackgroundImage = UIImage()
		searchController.searchBar.autocapitalizationType = .none
		navigationItem.searchController = searchController

		if traitCollection.userInterfaceIdiom == .pad {
			searchController.searchBar.selectedScopeButtonIndex = 1
			if #available(iOS 26, *) {
				navigationItem.searchBarPlacementAllowsExternalIntegration = true
			}
		}
	}

	private func configureCollectionView(_ dataSource: UICollectionViewDiffableDataSource<Int, TimelineArticleID>) {
		var config = UICollectionLayoutListConfiguration(appearance: .plain)
		config.showsSeparators = false
		config.headerMode = .none
		config.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
			guard let self, let article = article(at: indexPath, dataSource: dataSource) else { return nil }
			var actions = [UIContextualAction]()

			// Set up the star action
			let starTitle = article.status.starred ?
				NSLocalizedString("Unstar", comment: "Unstar") :
				NSLocalizedString("Star", comment: "Star")

			let starAction = UIContextualAction(style: .normal, title: starTitle) { [weak self] _, _, completion in

				// Post the accessibility announcement immediately so VoiceOver
				// doesn’t lag behind user actions.
				let announcement = article.status.starred ?
					NSLocalizedString("Unstarred", comment: "Accessibility announcement") :
					NSLocalizedString("Starred", comment: "Starred")
				UIAccessibility.post(notification: .announcement, argument: announcement)

				/// The call to `toggleStar` is delayed in order to allow
				/// the swipe animation to complete. Calling `toggleStar` with no
				/// delay results UICollectionView internal inconsistency: unexpected
				/// removal of the current swipe occurrence’s mask view error.
				DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) {
					self?.toggleStar(article)
				}

				completion(true)
			}

			starAction.image = article.status.starred ? Assets.Images.starOpen : Assets.Images.starClosed
			starAction.backgroundColor = Assets.Colors.star

			// Set up the read action
			let moreTitle = NSLocalizedString("More", comment: "More")
			let moreAction = UIContextualAction(style: .normal, title: moreTitle) { [weak self] (action, view, completion) in

				if let self = self {

					let alert = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
					if let popoverController = alert.popoverPresentationController {
						popoverController.sourceView = view
						popoverController.sourceRect = CGRect(x: view.frame.size.width/2, y: view.frame.size.height/2, width: 1, height: 1)
					}

					if let action = self.markAboveAsReadAlertAction(article, indexPath: indexPath, completion: completion) {
						alert.addAction(action)
					}

					if let action = self.markBelowAsReadAlertAction(article, indexPath: indexPath, completion: completion) {
						alert.addAction(action)
					}

					if let action = self.discloseFeedAlertAction(article, completion: completion) {
						alert.addAction(action)
					}

					if let action = self.markAllInFeedAsReadAlertAction(article, indexPath: indexPath, completion: completion) {
						alert.addAction(action)
					}

					if let action = self.openInBrowserAlertAction(article, completion: completion) {
						alert.addAction(action)
					}

					if let action = self.shareAlertAction(article, indexPath: indexPath, completion: completion) {
						alert.addAction(action)
					}

					let cancelTitle = NSLocalizedString("Cancel", comment: "Cancel button")
					alert.addAction(UIAlertAction(title: cancelTitle, style: .cancel) { _ in
						completion(true)
					})

					self.present(alert, animated: true)

				}

			}

			moreAction.image = Assets.Images.more
			moreAction.backgroundColor = UIColor.systemGray

			actions.append(starAction)
			actions.append(moreAction)

			let config = UISwipeActionsConfiguration(actions: actions)
			config.performsFirstActionWithFullSwipe = true

			return config
		}
		config.leadingSwipeActionsConfigurationProvider = { [weak self] indexPath in
			guard let self, let article = article(at: indexPath, dataSource: dataSource) else { return nil }
			guard !article.status.read || article.isAvailableToMarkUnread else { return nil }
			var actions = [UIContextualAction]()

			// Set up the read action
			let readTitle = article.status.read ?
				NSLocalizedString("Mark as Unread", comment: "Mark as Unread") :
				NSLocalizedString("Mark Above as Read", comment: "Mark Above as Read")

			let readAction = UIContextualAction(style: .normal, title: readTitle) { [weak self] _, _, completion in

				// Post the accessibility announcement immediately so VoiceOver
				// doesn’t lag behind user actions.
				let announcement = article.status.read ?
					NSLocalizedString("Marked as Unread", comment: "Accessibility announcement") :
					NSLocalizedString("Marked as Read", comment: "Accessibility announcement")
				UIAccessibility.post(notification: .announcement, argument: announcement)

				/// The call is delayed in order to allow
				/// the swipe animation to complete. Changing article read status with no
				/// delay results UICollectionView internal inconsistency: unexpected
				/// removal of the current swipe occurrence’s mask view error.
				DispatchQueue.main.asyncAfter(wallDeadline: .now() + 0.85) {
					if article.status.read {
						self?.toggleRead(article)
					} else {
						self?.markAboveAndIncludingAsRead(article)
					}
				}
				completion(true)
			}

			readAction.image = article.status.read ? Assets.Images.circleClosed : Assets.Images.markAboveAsRead
			readAction.backgroundColor = Assets.Colors.primaryAccent
			actions.append(readAction)

			let config = UISwipeActionsConfiguration(actions: actions)
			config.performsFirstActionWithFullSwipe = true
			return config
		}

		collectionView?.refreshControl = UIRefreshControl()
		collectionView?.refreshControl?.addTarget(self, action: #selector(refreshAccounts(_:)), for: .valueChanged)
		collectionView?.contentInsetAdjustmentBehavior = .automatic

		let layout = UICollectionViewCompositionalLayout { _, layoutEnvironment in
			let listConfig = config

			let section = NSCollectionLayoutSection.list(using: listConfig, layoutEnvironment: layoutEnvironment)

			/// Note to future self: apply insets that affect cell width
			/// calculations (leading swipe actions with sidebar visible)
			let sidebarOverlapWidth = layoutEnvironment.container.contentInsets.leading
			// container.contentSize includes the width under the sidebar.
			let remainingWidth = layoutEnvironment.container.contentSize.width - sidebarOverlapWidth
			section.contentInsets = NSDirectionalEdgeInsets(
				top: 0,
				leading: remainingWidth > 0 ? sidebarOverlapWidth : 0,
				bottom: 0,
				trailing: 0
			)

			return section
		}
		layout.configuration.contentInsetsReference = .safeArea
		collectionView?.collectionViewLayout = layout
	}

	private func makeDataSource(_ collectionView: UICollectionView) -> UICollectionViewDiffableDataSource<Int, TimelineArticleID> {
		collectionView.register(MainTimelineCell.self, forCellWithReuseIdentifier: MainTimelineCell.reuseIdentifier)
		let dataSource: UICollectionViewDiffableDataSource<Int, TimelineArticleID> =
			MainTimelineCollectionViewDataSource(collectionView: collectionView, cellProvider: { [weak self] collectionView, indexPath, identifier in
				guard let self, let article = self.article(for: identifier) else {
					return nil
				}
				let cell = collectionView.dequeueReusableCell(withReuseIdentifier: MainTimelineCell.reuseIdentifier, for: indexPath) as! MainTimelineCell
				cell.cellData = self.configure(article: article)
				return cell
			})

		return dataSource
	}

	@discardableResult
	private func configure(article: Article) -> MainTimelineCellData {
		let iconImage = iconImageFor(article)
		let showFeedNames = coordinator?.showFeedNames ?? ShowFeedName.none
		let showIcon = showIcons && iconImage != nil
		let cellData = MainTimelineCellData(article: article, showFeedName: showFeedNames, feedName: article.feed?.nameForDisplay, byline: article.byline(), iconImage: iconImage, showIcon: showIcon, numberOfLines: numberOfTextLines, iconSize: iconSize)
		return cellData
	}

	private func iconImageFor(_ article: Article) -> IconImage? {
		if !showIcons {
			return nil
		}
		return article.iconImage()
	}

	private func cancelFeedAuthorSearch() {
		feedAuthorSearchTask?.cancel()
		feedAuthorSearchTask = nil
		feedAuthorSearchQuery = nil
	}

	private func searchFeedAuthors(_ searchString: String) {
		let query = searchString.trimmingCharacters(in: .whitespacesAndNewlines)
		guard query != feedAuthorSearchQuery else {
			return
		}
		cancelFeedAuthorSearch()
		feedSearchResultsController.update(feeds: [])
		guard !query.isEmpty else {
			return
		}
		feedAuthorSearchQuery = query
		feedAuthorSearchTask = Task { @MainActor [weak self] in
			do {
				try await Task.sleep(for: .milliseconds(250))
				guard let coordinator = self?.coordinator else {
					return
				}
				let feeds = try await coordinator.searchFeeds(byAuthor: query)
				try Task.checkCancellation()
				guard let self, self.searchController.isActive,
					self.searchController.searchBar.selectedScopeButtonIndex == SearchScope.feeds.rawValue,
					self.feedAuthorSearchQuery == query else {
					return
				}
				self.feedSearchResultsController.update(feeds: feeds)
				self.feedAuthorSearchTask = nil
			} catch {
				guard !Task.isCancelled else {
					return
				}
				self?.cancelFeedAuthorSearch()
				Self.logger.error("Feed author search failed: \(error.localizedDescription, privacy: .public)")
			}
		}
	}

	private func searchArticles(_ searchString: String, _ searchScope: SearchScope) {
		cancelFeedAuthorSearch()
		assert(coordinator != nil)
		coordinator?.searchArticles(searchString, searchScope)
	}

	private func configureToolbar() {
		if traitCollection.userInterfaceIdiom == .phone {
			if #available(iOS 26, *) {
				if let markAllAsRead = toolbarItems?.first {
					toolbarItems = [
						markAllAsRead,
						.flexibleSpace(),
						navigationItem.searchBarPlacementBarButtonItem,
						.flexibleSpace(),
						nextUnreadButton
					]
				}
			} else {
				// Remove storyboard placeholder flex spaces so rebuildToolbarItems starts clean.
				if let markAllAsRead = toolbarItems?.first {
					toolbarItems = [markAllAsRead]
				}
			}
		}
		updateToolbarProgressView()
	}

	func resetUI(resetScroll: Bool) {
		let shouldShowFilterButton = coordinator?.shouldShowFilterButton() ?? false
		let shouldShowSortDirectionButton = coordinator?.shouldShowSortDirectionButton() ?? false
		navigationItem.rightBarButtonItems = rightBarButtonItems(shouldShowSortDirectionButton: shouldShowSortDirectionButton, shouldShowFilterButton: shouldShowFilterButton)

		updateSortDirectionButton()
		if isReadArticlesFiltered {
			filterButton.tintColor = Assets.Colors.primaryAccent
			filterButton.accLabelText = NSLocalizedString("Selected - Filter Read Articles", comment: "Selected - Filter Read Articles")
		} else {
			filterButton.tintColor = .label
			filterButton.accLabelText = NSLocalizedString("Filter Read Articles", comment: "Filter Read Articles")
		}

		collectionView?.selectItem(at: nil, animated: false, scrollPosition: .top)

		if resetScroll {
			if let dataSource {
				let snapshot = dataSource.snapshot()
				if snapshot.sectionIdentifiers.count > 0 && snapshot.itemIdentifiers(inSection: 0).count > 0 {
					// collectionView.selectItem(at: IndexPath(item: 0, section: 0), animated: false, scrollPosition: .top)
				}
			}
		}

		updateToolbar()
	}

	private func rightBarButtonItems(shouldShowSortDirectionButton: Bool, shouldShowFilterButton: Bool) -> [UIBarButtonItem]? {
		var items = [UIBarButtonItem]()
		if shouldShowFilterButton {
			items.append(filterButton)
		}
		if shouldShowSortDirectionButton {
			items.append(sortDirectionButton)
		}
		return items.isEmpty ? nil : items
	}

	private func updateSortDirectionButton() {
		sortDirectionButton.image = sortDirectionButtonImage()
		sortDirectionButton.tintColor = .label
		if coordinator?.sortDirection == .orderedAscending {
			sortDirectionButton.accLabelText = NSLocalizedString("Sort Newest to Oldest", comment: "Sort Newest to Oldest")
		} else {
			sortDirectionButton.accLabelText = NSLocalizedString("Sort Oldest to Newest", comment: "Sort Oldest to Newest")
		}
	}

	private func sortDirectionButtonImage() -> UIImage? {
		if coordinator?.sortDirection == .orderedAscending {
			return UIImage(systemName: "arrow.up")
		}
		return UIImage(systemName: "arrow.down")
	}

	private func updateToolbar() {
		markAllAsReadButton?.isEnabled = isTimelineUnreadAvailable
		nextUnreadButton.isEnabled = coordinator?.isNextUnreadAvailable ?? false
		if #unavailable(iOS 26) {
			rebuildToolbarItems()
		}
	}

	/// Rebuilds toolbar items from scratch based on current state.
	private func rebuildToolbarItems() {
		guard let markAllAsReadButton else {
			return
		}

		var items = [UIBarButtonItem]()
		items.append(markAllAsReadButton)

		if isToolbarProgressViewShowing {
			items.append(.flexibleSpace())
			items.append(refreshBarItem)
		}

		items.append(.flexibleSpace())
		items.append(nextUnreadButton)

		setToolbarItems(items, animated: false)
	}

	private func applyChanges(animated: Bool, completion: (() -> Void)? = nil) {
		Self.logger.debug("MainTimelineModernViewController: applyChanges")
		guard dataSource != nil, collectionView != nil else {
			completion?()
			return
		}
		var completions = pendingSnapshotCompletions ?? []
		if let completion { completions.append(completion) }
		guard snapshotState.requestUpdate(isInteracting: isInteractingWithTimeline) else {
			pendingSnapshotCompletions = completions
			schedulePendingUpdateCheck()
			PerformanceDiagnosticLog.event(operation: "Timeline snapshot apply", message: "deferred reason=interaction-or-apply")
			return
		}
		let wasDeferred = pendingSnapshotCompletions != nil
		pendingSnapshotCompletions = nil

		let currentArticles = articles ?? ArticleArray()
		let revision = coordinator?.articlesRevision ?? 0
		let prepared: TimelinePreparedArticles
		if currentArticles.isEmpty {
			prepared = TimelinePreparedArticles(articles: [], identifiers: [], articlesByID: [:])
		} else if let model = coordinator?.preparedTimelineArticles {
			prepared = model
		} else if preparedSnapshotRevision == revision, let model = preparedSnapshot {
			prepared = model
		} else {
			pendingSnapshotCompletions = completions
			if snapshotPreparationRevision == revision, snapshotPreparationTask != nil { return }
			snapshotPreparationTask?.cancel()
			let generation = snapshotPreparationState.invalidate()
			snapshotPreparationRevision = revision
			let worker = Task.detached(priority: .userInitiated) { try TimelinePreparedArticles.map(currentArticles) }
			snapshotPreparationTask = Task { @MainActor [weak self] in
				do {
					let model = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
					guard !Task.isCancelled, let self, self.snapshotPreparationState.isCurrent(generation) else { return }
					self.snapshotPreparationTask = nil
					if self.coordinator?.articlesRevision == revision {
						self.preparedSnapshot = model
						self.preparedSnapshotRevision = revision
					}
					self.applyChanges(animated: animated)
				} catch { }
			}
			return
		}
		snapshotPreparationState.invalidate()
		snapshotPreparationTask?.cancel()
		snapshotPreparationTask = nil
		let identifiers = prepared.identifiers
		let updatedArticlesByID = prepared.articlesByID
		if !snapshotState.requiresSnapshot(identifiers) {
			articlesByID = updatedArticlesByID
			appliedSnapshotRevision = revision
			reloadVisibleCells()
			PerformanceDiagnosticLog.event(operation: "Timeline snapshot apply", message: "skipped reason=unchanged article_count=\(identifiers.count)")
			completions.forEach { $0() }
			applyPendingScrollResetIfNeeded()
			return
		}
		// Keep old items resolvable until UIKit finishes removing their cells.
		previousArticlesByID = articlesByID
		articlesByID = updatedArticlesByID
		applySnapshot(identifiers: identifiers, revision: revision, animated: wasDeferred ? false : animated, completions: [{ [weak self] in
			self?.previousArticlesByID.removeAll()
		}] + completions)
	}

	private func applySnapshot(identifiers: [TimelineArticleID], revision: Int, animated: Bool, completions: [() -> Void]) {
		guard let dataSource else {
			completions.forEach { $0() }
			return
		}

		let buildInterval = PerformanceDiagnosticLog.begin("Timeline snapshot build", details: "article_count=\(identifiers.count) animated=\(animated)")
		var snapshot = NSDiffableDataSourceSnapshot<Int, TimelineArticleID>()
		snapshot.appendSections([0])
		snapshot.appendItems(identifiers, toSection: 0)
		PerformanceDiagnosticLog.end(buildInterval, details: "article_count=\(snapshot.numberOfItems)")

		snapshotState.beginApply(identifiers)
		let applyInterval = PerformanceDiagnosticLog.begin("Timeline snapshot apply", details: "article_count=\(snapshot.numberOfItems) animated=\(animated)")
		dataSource.apply(snapshot, animatingDifferences: animated) { [weak self] in
			PerformanceDiagnosticLog.end(applyInterval, details: "article_count=\(snapshot.numberOfItems)")
			self?.restoreSelectionIfNecessary(adjustScroll: false)
			completions.forEach { $0() }
			self?.snapshotState.finishApply()
			self?.appliedSnapshotRevision = revision
			self?.needsVisibleCellReload = true
			self?.applyPendingSnapshotIfNeeded()
			if self?.snapshotState.pendingScrollResetRevision != nil {
				self?.schedulePendingUpdateCheck()
			}
		}
	}

	private func applyPendingSnapshotIfNeeded() {
		guard !isInteractingWithTimeline, !snapshotState.isApplying else { return }
		if snapshotState.needsUpdate {
			applyChanges(animated: false)
		}
		if needsVisibleCellReload, !snapshotState.isApplying {
			needsVisibleCellReload = false
			reloadVisibleCells()
		}
		applyPendingScrollResetIfNeeded()
	}

	private func applyPendingScrollResetIfNeeded() {
		guard snapshotState.pendingScrollResetRevision != nil else { return }
		guard isReadArticlesFiltered else {
			cancelPendingScrollReset()
			return
		}
		// A newer model or another gesture may arrive while UIKit applies the deletion.
		guard let collectionView, let revision = coordinator?.articlesRevision,
			  snapshotState.consumeScrollReset(appliedRevision: appliedSnapshotRevision, currentRevision: revision,
				isInteracting: isInteractingWithTimeline, isPreparing: snapshotPreparationTask != nil) else { return }
		collectionView.layoutIfNeeded()
		let previousOffset = collectionView.contentOffset.y
		collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: -collectionView.adjustedContentInset.top), animated: false)
		timelineMiddleIndexPath = collectionView.middleVisibleRow()
		PerformanceDiagnosticLog.event(operation: "Timeline scroll reset", message: "applied revision=\(revision) previous_y=\(previousOffset) current_y=\(collectionView.contentOffset.y)")
	}

	private func schedulePendingUpdateCheck() {
		guard !pendingUpdateCheckScheduled else { return }
		pendingUpdateCheckScheduled = true
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
			guard let self else { return }
			self.pendingUpdateCheckScheduled = false
			self.applyPendingSnapshotIfNeeded()
			if self.snapshotState.needsUpdate || self.needsVisibleCellReload || self.snapshotState.pendingScrollResetRevision != nil {
				self.schedulePendingUpdateCheck()
			}
		}
	}

}

// MARK: - Notifications API
private extension MainTimelineModernViewController {
	@objc dynamic func unreadCountDidChange(_ notification: Notification) {
		Self.logger.debug("MainTimelineModernViewController: unreadCountDidChange")
		queueUpdateUI()
	}

	@objc func statusesDidChange(_ note: Notification) {
		Self.logger.debug("MainTimelineModernViewController: statusesDidChange")

		guard isViewLoaded, let collectionView, let dataSource else {
			return
		}
		guard let articleIDs = note.userInfo?[Account.UserInfoKey.articleIDs] as? Set<String>, !articleIDs.isEmpty else {
			return
		}
		let indexPaths = collectionView.indexPathsForVisibleItems
		if indexPaths.count == 0 {
			return
		}

		let visibleArticles = indexPaths.compactMap { article(at: $0, dataSource: dataSource) }
		let visibleUpdatedArticles = visibleArticles.filter { articleIDs.contains($0.articleID) }
		reloadCells(visibleUpdatedArticles)
	}

	@objc func feedIconDidBecomeAvailable(_ note: Notification) {
		Self.logger.debug("MainTimelineModernViewController: feedIconDidBecomeAvailable")

		guard isViewLoaded else {
			return
		}
		queueReloadAvailableCells()
	}

	@objc func avatarDidBecomeAvailable(_ note: Notification) {
		Self.logger.debug("MainTimelineModernViewController: avatarDidBecomeAvailable")

		guard isViewLoaded else {
			return
		}
		queueReloadAvailableCells()
	}

	@objc func faviconDidBecomeAvailable(_ note: Notification) {
		Self.logger.debug("MainTimelineModernViewController: faviconDidBecomeAvailable")

		guard isViewLoaded else {
			return
		}
		queueReloadAvailableCells()
	}

	@objc func timelineIconSizeDidChange(_ note: Notification) {
		Self.logger.debug("MainTimelineModernViewController: timelineIconSizeDidChange")
		if iconSize != AppDefaults.shared.timelineIconSize {
			iconSize = AppDefaults.shared.timelineIconSize
			reloadVisibleCells()
		}
	}

	@objc func timelineNumberOfLinesDidChange(_ note: Notification) {
		Self.logger.debug("MainTimelineModernViewController: timelineNumberOfLinesDidChange")
		if numberOfTextLines != AppDefaults.shared.timelineNumberOfLines {
			numberOfTextLines = AppDefaults.shared.timelineNumberOfLines
			reloadVisibleCells()
		}
	}

	@objc func contentSizeCategoryDidChange(_ note: Notification) {
		Self.logger.debug("MainTimelineModernViewController: contentSizeCategoryDidChange")
		reloadVisibleCells()
	}

	@objc func displayNameDidChange(_ note: Notification) {
		Self.logger.debug("MainTimelineModernViewController: displayNameDidChange")
		updateNavigationBarTitle(timelineFeed?.nameForDisplay ?? "")
	}

	@objc func willEnterForeground(_ note: Notification) {
		Self.logger.debug("MainTimelineModernViewController: willEnterForeground")
		queueUpdateUI()
	}

	@objc func handleLowMemory(_ note: Notification) {
		emptyTextSizerCaches()
	}

	@objc func handleAppDidGoToBackground(_ note: Notification) {
		emptyTextSizerCaches()
	}

	func emptyTextSizerCaches() {
		MultilineUILabelSizer.emptyCache()
		SingleLineUILabelSizer.emptyCache()
	}

	@objc func scrollPositionDidChange() {
		Self.logger.debug("MainTimelineModernViewController: scrollPositionDidChange")
		timelineMiddleIndexPath = collectionView?.middleVisibleRow()
	}

}

extension MainTimelineModernViewController: UISearchControllerDelegate {

	func willPresentSearchController(_ searchController: UISearchController) {
		coordinator?.beginSearching()
		searchController.searchBar.showsScopeBar = true
	}

	func willDismissSearchController(_ searchController: UISearchController) {
		cancelFeedAuthorSearch()
		searchController.searchBar.showsScopeBar = false
		// Async to avoid iOS 26 UINavigationBar crashes during the search-bar dismissal
		// transition — endSearching() mutates the timeline and the navigation stack.
		DispatchQueue.main.async {
			if let feed = self.pendingFeedSearchSelection {
				self.pendingFeedSearchSelection = nil
				self.coordinator?.endSearching()
				self.coordinator?.discloseFeed(feed, animations: [.scroll, .navigation])
			} else {
				self.coordinator?.endSearching()
			}
			self.updateToolbar()
		}
	}
}

extension MainTimelineModernViewController: UISearchResultsUpdating {

	func updateSearchResults(for searchController: UISearchController) {
		let searchScope = SearchScope(rawValue: searchController.searchBar.selectedScopeButtonIndex)!
		updateSearchScope(searchScope)
		if searchScope == .feeds {
			searchFeedAuthors(searchController.searchBar.text ?? "")
		} else {
			searchArticles(searchController.searchBar.text!, searchScope)
		}
	}

}

extension MainTimelineModernViewController: UISearchBarDelegate {
	func searchBar(_ searchBar: UISearchBar, selectedScopeButtonIndexDidChange selectedScope: Int) {
		let searchScope = SearchScope(rawValue: selectedScope)!
		updateSearchScope(searchScope)
		if searchScope == .feeds {
			searchFeedAuthors(searchBar.text ?? "")
		} else {
			searchArticles(searchBar.text!, searchScope)
		}
	}
}

// MARK: Article Actions
extension MainTimelineModernViewController {
	func toggleRead(_ article: Article) {
		assert(coordinator != nil)
		coordinator?.toggleRead(article)
	}

	func toggleArticleReadStatusAction(_ article: Article) -> UIAction? {
		guard !article.status.read || article.isAvailableToMarkUnread else { return nil }

		let title = article.status.read ?
			NSLocalizedString("Mark as Unread", comment: "Command") :
			NSLocalizedString("Mark as Read", comment: "Command")
		let image = article.status.read ? Assets.Images.circleClosed : Assets.Images.circleOpen

		let action = UIAction(title: title, image: image) { [weak self] _ in
			// Post the accessibility announcement immediately so VoiceOver
			// doesn’t lag behind user actions.
			let announcement = article.status.read ?
				NSLocalizedString("Marked as Unread", comment: "Accessibility announcement") :
				NSLocalizedString("Marked as Read", comment: "Accessibility announcement")
			UIAccessibility.post(notification: .announcement, argument: announcement)

			DispatchQueue.main.asyncAfter(wallDeadline: .now() + 1.0) {
				self?.toggleRead(article)
			}
		}

		return action
	}

	func toggleStar(_ article: Article) {
		assert(coordinator != nil)
		coordinator?.toggleStar(article)
	}

	func toggleArticleStarStatusAction(_ article: Article) -> UIAction {

		let title = article.status.starred ?
			NSLocalizedString("Mark as Unstarred", comment: "Command") :
			NSLocalizedString("Mark as Starred", comment: "Command")
		let image = article.status.starred ? Assets.Images.starOpen : Assets.Images.starClosed

		let action = UIAction(title: title, image: image) { [weak self] _ in
			// Post the accessibility announcement immediately so VoiceOver
			// doesn’t lag behind user actions.
			let announcement = article.status.starred ?
				NSLocalizedString("Unstarred", comment: "Accessibility announcement") :
				NSLocalizedString("Starred", comment: "Starred")
			UIAccessibility.post(notification: .announcement, argument: announcement)

			DispatchQueue.main.asyncAfter(wallDeadline: .now() + 1.0) {
				self?.toggleStar(article)
			}
		}

		return action
	}

	func markAboveAsRead(_ article: Article) {
		assert(coordinator != nil)
		coordinator?.markAboveAsRead(article)
	}

	func markAboveAndIncludingAsRead(_ article: Article) {
		assert(coordinator != nil)
		coordinator?.markAboveAndIncludingAsRead(article)
	}

	func canMarkAboveAsRead(for article: Article) -> Bool {
		assert(coordinator != nil)
		return coordinator?.canMarkAboveAsRead(for: article) ?? false
	}

	func markAboveAsReadAction(_ article: Article, indexPath: IndexPath) -> UIAction? {
		guard canMarkAboveAsRead(for: article), let collectionView, let contentView = collectionView.cellForItem(at: indexPath)?.contentView else {
			return nil
		}

		let title = NSLocalizedString("Mark Above as Read", comment: "Command")
		let image = Assets.Images.markAboveAsRead
		let action = UIAction(title: title, image: image) { [weak self] _ in
			MarkAsReadAlertController.confirm(self, coordinator: self?.coordinator, confirmTitle: title, sourceType: contentView) { [weak self] in
				self?.markAboveAsRead(article)
			}
		}
		return action
	}

	func markBelowAsRead(_ article: Article) {
		assert(coordinator != nil)
		coordinator?.markBelowAsRead(article)
	}

	func canMarkBelowAsRead(for article: Article) -> Bool {
		assert(coordinator != nil)
		return coordinator?.canMarkBelowAsRead(for: article) ?? false
	}

	func markBelowAsReadAction(_ article: Article, indexPath: IndexPath) -> UIAction? {
		guard canMarkBelowAsRead(for: article), let collectionView, let contentView = collectionView.cellForItem(at: indexPath)?.contentView else {
			return nil
		}

		let title = NSLocalizedString("Mark Below as Read", comment: "Command")
		let image = Assets.Images.markBelowAsRead
		let action = UIAction(title: title, image: image) { [weak self] _ in
			MarkAsReadAlertController.confirm(self, coordinator: self?.coordinator, confirmTitle: title, sourceType: contentView) { [weak self] in
				self?.markBelowAsRead(article)
			}
		}
		return action
	}

	func markAboveAsUnread(_ article: Article) {
		assert(coordinator != nil)
		coordinator?.markAboveAsUnread(article)
	}

	func canMarkAboveAsUnread(for article: Article) -> Bool {
		assert(coordinator != nil)
		return coordinator?.canMarkAboveAsUnread(for: article) ?? false
	}

	func markAboveAsUnreadAction(_ article: Article) -> UIAction? {
		guard canMarkAboveAsUnread(for: article) else {
			return nil
		}

		let title = NSLocalizedString("Mark Above as Unread", comment: "Mark Above as Unread")
		let image = Assets.Images.markAboveAsUnread
		let action = UIAction(title: title, image: image) { [weak self] _ in
			self?.markAboveAsUnread(article)
		}
		return action
	}

	func markBelowAsUnread(_ article: Article) {
		assert(coordinator != nil)
		coordinator?.markBelowAsUnread(article)
	}

	func canMarkBelowAsUnread(for article: Article) -> Bool {
		assert(coordinator != nil)
		return coordinator?.canMarkBelowAsUnread(for: article) ?? false
	}

	func markBelowAsUnreadAction(_ article: Article) -> UIAction? {
		guard canMarkBelowAsUnread(for: article) else {
			return nil
		}

		let title = NSLocalizedString("Mark Below as Unread", comment: "Mark Below as Unread")
		let image = Assets.Images.markBelowAsUnread
		let action = UIAction(title: title, image: image) { [weak self] _ in
			self?.markBelowAsUnread(article)
		}
		return action
	}

	func markAboveAsReadAlertAction(_ article: Article, indexPath: IndexPath, completion: @escaping (Bool) -> Void) -> UIAlertAction? {
		guard canMarkAboveAsRead(for: article), let collectionView, let contentView = collectionView.cellForItem(at: indexPath)?.contentView else {
			return nil
		}

		let title = NSLocalizedString("Mark Above as Read", comment: "Command")
		let cancel = {
			completion(true)
		}

		let action = UIAlertAction(title: title, style: .default) { [weak self] _ in
			MarkAsReadAlertController.confirm(self, coordinator: self?.coordinator, confirmTitle: title, sourceType: contentView, cancelCompletion: cancel) { [weak self] in
				self?.markAboveAsRead(article)
				completion(true)
			}
		}
		return action
	}

	func markBelowAsReadAlertAction(_ article: Article, indexPath: IndexPath, completion: @escaping (Bool) -> Void) -> UIAlertAction? {
		guard canMarkBelowAsRead(for: article), let collectionView, let contentView = collectionView.cellForItem(at: indexPath)?.contentView else {
			return nil
		}

		let title = NSLocalizedString("Mark Below as Read", comment: "Command")
		let cancel = {
			completion(true)
		}

		let action = UIAlertAction(title: title, style: .default) { [weak self] _ in
			MarkAsReadAlertController.confirm(self, coordinator: self?.coordinator, confirmTitle: title, sourceType: contentView, cancelCompletion: cancel) { [weak self] in
				self?.markBelowAsRead(article)
				completion(true)
			}
		}
		return action
	}

	func timelineFeedIsEqualTo(_ feed: Feed) -> Bool {
		assert(coordinator != nil)
		return coordinator?.timelineFeedIsEqualTo(feed) ?? false
	}

	func discloseFeed(_ feed: Feed, animations: Animations = []) {
		assert(coordinator != nil)
		coordinator?.discloseFeed(feed, animations: animations)
	}

	func discloseFeedAction(_ article: Article) -> UIAction? {
		guard let feed = article.feed,
			!timelineFeedIsEqualTo(feed) else { return nil }

		let title = NSLocalizedString("Go to Feed", comment: "Go to Feed")
		let action = UIAction(title: title, image: Assets.Images.openInSidebar) { [weak self] _ in
			self?.discloseFeed(feed, animations: [.scroll, .navigation])
		}
		return action
	}

	func discloseFeedAlertAction(_ article: Article, completion: @escaping (Bool) -> Void) -> UIAlertAction? {
		guard let feed = article.feed,
			!timelineFeedIsEqualTo(feed) else { return nil }

		let title = NSLocalizedString("Go to Feed", comment: "Go to Feed")
		let action = UIAlertAction(title: title, style: .default) { [weak self] _ in
			self?.discloseFeed(feed, animations: [.scroll, .navigation])
			completion(true)
		}
		return action
	}

	func markAllAsRead(_ articles: ArticleArray) {
		assert(coordinator != nil)
		coordinator?.markAllAsReadInTimeline(articles)
	}

	func markAllInFeedAsReadAction(_ article: Article, indexPath: IndexPath) -> UIAction? {
		guard let feed = article.feed else {
			return nil
		}

		let fetchedArticles = feed.fetchArticles()
		let articles = Array(fetchedArticles)
		guard articles.canMarkAllAsRead(), let collectionView, let contentView = collectionView.cellForItem(at: indexPath)?.contentView else {
			return nil
		}

		let localizedMenuText = NSLocalizedString("Mark All as Read in “%@”", comment: "Command")
		let title = NSString.localizedStringWithFormat(localizedMenuText as NSString, feed.nameForDisplay) as String

		let action = UIAction(title: title, image: Assets.Images.markAllAsRead) { [weak self] _ in
			MarkAsReadAlertController.confirm(self, coordinator: self?.coordinator, confirmTitle: title, sourceType: contentView) { [weak self] in
				self?.markAllAsRead(articles)
			}
		}
		return action
	}

	func markAllInFeedAsReadAlertAction(_ article: Article, indexPath: IndexPath, completion: @escaping (Bool) -> Void) -> UIAlertAction? {
		guard let feed = article.feed else {
			return nil
		}

		let fetchedArticles = feed.fetchArticles()
		let articles = Array(fetchedArticles)
		guard articles.canMarkAllAsRead(), let collectionView, let contentView = collectionView.cellForItem(at: indexPath)?.contentView else {
			return nil
		}

		let localizedMenuText = NSLocalizedString("Mark All as Read in “%@”", comment: "Command")
		let title = NSString.localizedStringWithFormat(localizedMenuText as NSString, feed.nameForDisplay) as String
		let cancel = {
			completion(true)
		}

		let action = UIAlertAction(title: title, style: .default) { [weak self] _ in
			MarkAsReadAlertController.confirm(self, coordinator: self?.coordinator, confirmTitle: title, sourceType: contentView, cancelCompletion: cancel) { [weak self] in
				self?.markAllAsRead(articles)
				completion(true)
			}
		}
		return action
	}

	func copyArticleURLAction(_ article: Article) -> UIAction? {
		guard let url = article.preferredURL else { return nil }
		let title = NSLocalizedString("Copy Article URL", comment: "Command")
		let action = UIAction(title: title, image: Assets.Images.copy) { _ in
			UIPasteboard.general.url = url
		}
		return action
	}

	func copyExternalURLAction(_ article: Article) -> UIAction? {
		guard let externalLink = article.externalLink, externalLink != article.preferredLink, let url = URL(string: externalLink) else { return nil }
		let title = NSLocalizedString("Copy External URL", comment: "Command")
		let action = UIAction(title: title, image: Assets.Images.copy) { _ in
			UIPasteboard.general.url = url
		}
		return action
	}

	func showBrowserForArticle(_ article: Article) {
		assert(coordinator != nil)
		coordinator?.showBrowserForArticle(article)
	}

	func openInBrowserAction(_ article: Article) -> UIAction? {
		guard article.preferredURL != nil else {
			return nil
		}
		let title = NSLocalizedString("Open in Browser", comment: "Command")
		let action = UIAction(title: title, image: Assets.Images.safari) { [weak self] _ in
			self?.showBrowserForArticle(article)
		}
		return action
	}

	func openInBrowserAlertAction(_ article: Article, completion: @escaping (Bool) -> Void) -> UIAlertAction? {
		guard article.preferredURL != nil else {
			return nil
		}

		let title = NSLocalizedString("Open in Browser", comment: "Command")
		let action = UIAlertAction(title: title, style: .default) { [weak self] _ in
			self?.showBrowserForArticle(article)
			completion(true)
		}
		return action
	}

	func shareDialogForTableCell(indexPath: IndexPath, url: URL, title: String?) {
		let activityViewController = UIActivityViewController(url: url, title: title, applicationActivities: nil)

		guard let collectionView, let cell = collectionView.cellForItem(at: indexPath) else {
			return
		}
		let popoverController = activityViewController.popoverPresentationController
		popoverController?.sourceView = cell
		popoverController?.sourceRect = CGRect(x: 0, y: 0, width: cell.frame.size.width, height: cell.frame.size.height)

		present(activityViewController, animated: true)
	}

	func shareAction(_ article: Article, indexPath: IndexPath) -> UIAction? {
		guard let url = article.preferredURL else { return nil }
		let title = NSLocalizedString("Share", comment: "Share button")
		let action = UIAction(title: title, image: Assets.Images.share) { [weak self] _ in
			self?.shareDialogForTableCell(indexPath: indexPath, url: url, title: article.title)
		}
		return action
	}

	func shareAlertAction(_ article: Article, indexPath: IndexPath, completion: @escaping (Bool) -> Void) -> UIAlertAction? {
		guard let url = article.preferredURL else { return nil }
		let title = NSLocalizedString("Share", comment: "Share button")
		let action = UIAlertAction(title: title, style: .default) { [weak self] _ in
			completion(true)
			self?.shareDialogForTableCell(indexPath: indexPath, url: url, title: article.title)
		}
		return action
	}
}
