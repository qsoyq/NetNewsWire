//
//  ArticleViewController.swift
//  NetNewsWire
//
//  Created by Maurice Parker on 4/8/19.
//  Copyright © 2019 Ranchero Software. All rights reserved.
//

import UIKit
import os
import SafariServices
import WebKit
import RSCore
import Account
import Articles
import ErrorLog

final class ArticleViewController: UIViewController {

	typealias State = (extractedArticle: ExtractedArticle?,
		isShowingExtractedArticle: Bool,
		articleExtractorButtonState: ArticleExtractorButtonState,
		windowScrollY: Int)

	@IBOutlet private weak var nextUnreadBarButtonItem: UIBarButtonItem!
	@IBOutlet private weak var prevArticleBarButtonItem: UIBarButtonItem!
	@IBOutlet private weak var nextArticleBarButtonItem: UIBarButtonItem!
	@IBOutlet private weak var readBarButtonItem: UIBarButtonItem!
	@IBOutlet private weak var starBarButtonItem: UIBarButtonItem!
	@IBOutlet private weak var actionBarButtonItem: UIBarButtonItem!

	@IBOutlet private var searchBar: ArticleSearchBar!
	@IBOutlet private var searchBarBottomConstraint: NSLayoutConstraint!
	private var defaultControls: [UIBarButtonItem]?
	private lazy var translationBarButtonItem: UIBarButtonItem = {
		let item = UIBarButtonItem(image: UIImage(systemName: "character.book.closed"), style: .plain, target: self, action: #selector(toggleTranslation(_:)))
		item.accessibilityLabel = ArticleTranslationStrings.text("Translate")
		item.accessibilityIdentifier = "article.translation"
		return item
	}()
	private var shouldApplyInitialArticleFullscreen = true
	private lazy var quickSettingsBarButtonItem: UIBarButtonItem = {
		let actions = ArticleQuickSettingsDestination.allCases.map { destination in
			UIAction(title: destination.title, image: UIImage(systemName: destination.symbolName), identifier: UIAction.Identifier(destination.identifier)) { [weak self] _ in
				guard let self, self.article != nil, !self.isPageTransitionInProgress else {
					return
				}
				self.coordinator.showArticleQuickSettings(destination)
			}
		}
		let item = UIBarButtonItem(image: UIImage(systemName: "gearshape"), menu: UIMenu(children: actions))
		item.accessibilityLabel = NSLocalizedString("Quick Settings", comment: "Article settings menu")
		item.accessibilityIdentifier = "article.quickSettings"
		return item
	}()

	private var pageViewController: UIPageViewController!
	private var isPageTransitionInProgress = false
	private var pendingSetViewController: WebViewController?
	private let translationPrefetcher = ArticleTranslationPrefetcher()
	private var isTranslationPrefetchActive = false

	private var currentWebViewController: WebViewController? {
		return pageViewController?.viewControllers?.first as? WebViewController
	}

	private var articleExtractorButton: ArticleExtractorButton = {
		let button = ArticleExtractorButton(type: .system)
		button.frame = CGRect(x: 0, y: 0, width: 44.0, height: 44.0)
		button.setImage(Assets.Images.articleExtractorOff, for: .normal)
		if #unavailable(iOS 26) {
			button.tintColor = Assets.Colors.primaryAccent
		} else {
			button.tintColor = .label
		}
		return button
	}()

	weak var coordinator: SceneCoordinator!

	private let poppableDelegate = PoppableGestureRecognizerDelegate()
	private weak var originalPopGestureRecognizerDelegate: UIGestureRecognizerDelegate?
	private static let logger = Logger(subsystem: Logger.nnwSubsystem, category: "ArticleViewController")
	private static let doubleTapLogSourceID = 101

	var article: Article? {
		didSet {
			Self.logger.debug("ArticleViewController: article didSet: \(self.article?.accountID ?? "nil") \(self.article?.articleID ?? "nil") \(self.article?.title ?? "nil")")

			if oldValue != article {
				translationPrefetcher.select(article)
				// The launch-restoration scroll position belongs only to the restored article.
				// <https://github.com/Ranchero-Software/NetNewsWire/issues/5243>
				restoreScrollPosition = nil
			}

			if let previousController = currentWebViewController, previousController.article != article {
				let controller: WebViewController
				if WebViewPiPManager.shared.isPiPActive(in: previousController) {
					WebViewPiPManager.shared.protect(previousController)
					guard let article else {
						updateUI()
						syncArticleExtractorButtonState()
						return
					}
					controller = createWebViewController(article)
				} else {
					controller = previousController
					controller.setArticle(article)
				}
				if isPageTransitionInProgress {
					// Calling setViewControllers during an active page transition trips a UIPageViewController
					// internal assertion (NSInternalInconsistencyException) and crashes the app. Stash the
					// controller and flush it from didFinishAnimating once the transition has ended.
					pendingSetViewController = controller
				} else {
					DispatchQueue.main.async { [self] in
						// You have to set the view controller to clear out the UIPageViewController child controller cache.
						// You also have to do it in an async call or you will get a strange assertion error.
						// Re-check the transition state: a user swipe between enqueue and execution can flip
						// isPageTransitionInProgress to true, and calling setViewControllers then would crash.
						if self.isPageTransitionInProgress {
							self.pendingSetViewController = controller
						} else {
							self.pageViewController.setViewControllers([controller], direction: .forward, animated: false) { [weak self] finished in
								guard finished, let self, self.isCurrentWebViewController(controller) else {
									return
								}
								controller.resumeNativeVideoAfterPageTransition()
								self.updateTranslationButton()
								self.scheduleNextArticleTranslation()
							}
							self.syncArticleExtractorButtonState()
						}
					}
				}
			}
			updateUI()
			syncArticleExtractorButtonState()
		}
	}

	var restoreScrollPosition: (isShowingExtractedArticle: Bool, articleWindowScrollY: Int)? {
		didSet {
			if let rsp = restoreScrollPosition {
				currentWebViewController?.setScrollPosition(isShowingExtractedArticle: rsp.isShowingExtractedArticle, articleWindowScrollY: rsp.articleWindowScrollY)
			}
		}
	}

	var currentState: State? {
		guard let controller = currentWebViewController else { return nil}
		return State(extractedArticle: controller.extractedArticle,
					 isShowingExtractedArticle: controller.isShowingExtractedArticle,
					 articleExtractorButtonState: controller.articleExtractorButtonState,
					 windowScrollY: controller.windowScrollY)
	}

	var restoreState: State?

	private let keyboardManager = KeyboardManager(type: .detail)
	private lazy var doubleTapToGoBackGestureRecognizer: UITapGestureRecognizer = {
		let recognizer = UITapGestureRecognizer(target: self, action: #selector(doubleTapToGoBack))
		recognizer.numberOfTapsRequired = 2
		recognizer.cancelsTouchesInView = false
		recognizer.delaysTouchesEnded = false
		recognizer.delegate = self
		return recognizer
	}()

	override var keyCommands: [UIKeyCommand]? {
		return keyboardManager.keyCommands
	}

	override func viewDidLoad() {
		super.viewDidLoad()

		NotificationCenter.default.addObserver(self, selector: #selector(unreadCountDidChange(_:)), name: .UnreadCountDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(statusesDidChange(_:)), name: .StatusesDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(contentSizeCategoryDidChange(_:)), name: UIContentSizeCategory.didChangeNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(willEnterForeground(_:)), name: UIApplication.willEnterForegroundNotification, object: nil)
		view.addGestureRecognizer(doubleTapToGoBackGestureRecognizer)

		let appearance = UINavigationBarAppearance()
		appearance.configureWithDefaultBackground()
		navigationItem.standardAppearance = appearance
		navigationItem.scrollEdgeAppearance = appearance
		navigationItem.compactAppearance = appearance

		let fullScreenTapZone = UIView()
		let preferredTapZoneWidth = fullScreenTapZone.widthAnchor.constraint(equalToConstant: 150)
		preferredTapZoneWidth.priority = .defaultLow
		NSLayoutConstraint.activate([
			preferredTapZoneWidth,
			fullScreenTapZone.widthAnchor.constraint(lessThanOrEqualToConstant: 150),
			fullScreenTapZone.heightAnchor.constraint(equalToConstant: 44)
		])
		fullScreenTapZone.accessibilityIdentifier = "article.fullscreenTapZone"
		fullScreenTapZone.isUserInteractionEnabled = true
		fullScreenTapZone.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(didTapNavigationBar)))
		fullScreenTapZone.addInteraction(UIContextMenuInteraction(delegate: self))
		navigationItem.titleView = fullScreenTapZone
		navigationItem.rightBarButtonItems = (navigationItem.rightBarButtonItems ?? []) + [quickSettingsBarButtonItem]

		articleExtractorButton.addTarget(self, action: #selector(toggleArticleExtractor(_:)), for: .touchUpInside)
		let articleExtractorBarButtonItem = UIBarButtonItem(customView: articleExtractorButton)
		if #available(iOS 26, *) {
			toolbarItems?.insert(articleExtractorBarButtonItem, at: 5)
			toolbarItems?.insert(translationBarButtonItem, at: 4)
		} else {
			let flex = { UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil) }
			toolbarItems = [
				readBarButtonItem,
				flex(),
				starBarButtonItem,
				flex(),
				nextUnreadBarButtonItem,
				translationBarButtonItem,
				flex(),
				articleExtractorBarButtonItem,
				flex(),
				actionBarButtonItem
			]
		}

		pageViewController = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal, options: [:])
		pageViewController.delegate = self
		pageViewController.dataSource = self

		// This code is to disallow paging if we scroll from the left edge.  If this code is removed
		// PoppableGestureRecognizerDelegate will allow us to both navigate back and page back at the
		// same time. That is really weird when it happens.
		let panGestureRecognizer = UIPanGestureRecognizer()
		panGestureRecognizer.delegate = self
		pageViewController.scrollViewInsidePageControl?.addGestureRecognizer(panGestureRecognizer)

		pageViewController.view.translatesAutoresizingMaskIntoConstraints = false
		view.addSubview(pageViewController.view)
		addChild(pageViewController!)
		NSLayoutConstraint.activate([
			view.leadingAnchor.constraint(equalTo: pageViewController.view.leadingAnchor),
			view.trailingAnchor.constraint(equalTo: pageViewController.view.trailingAnchor),
			view.topAnchor.constraint(equalTo: pageViewController.view.topAnchor),
			view.bottomAnchor.constraint(equalTo: pageViewController.view.bottomAnchor)
		])

		let controller: WebViewController
		if let state = restoreState {
			controller = createWebViewController(article, updateView: false)
			controller.extractedArticle = state.extractedArticle
			controller.isShowingExtractedArticle = state.isShowingExtractedArticle
			controller.articleExtractorButtonState = state.articleExtractorButtonState
			controller.windowScrollY = state.windowScrollY
		} else {
			controller = createWebViewController(article, updateView: true)
		}

		if let rsp = restoreScrollPosition {
			controller.setScrollPosition(isShowingExtractedArticle: rsp.isShowingExtractedArticle, articleWindowScrollY: rsp.articleWindowScrollY)
		}

		articleExtractorButton.buttonState = controller.articleExtractorButtonState

		self.pageViewController.setViewControllers([controller], direction: .forward, animated: false, completion: nil)

		// Search bar
		searchBar.translatesAutoresizingMaskIntoConstraints = false
		NotificationCenter.default.addObserver(self, selector: #selector(beginFind(_:)), name: .FindInArticle, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(endFind(_:)), name: .EndFindInArticle, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)), name: UIWindow.keyboardWillChangeFrameNotification, object: nil)
		searchBar.delegate = self
		view.bringSubviewToFront(searchBar)

		updateUI()
	}

	override func viewWillAppear(_ animated: Bool) {
		// Enable purely from the setting: the navigation stack may not be resolved yet, so the
		// gesture action decides whether there is actually a previous page to go back to.
		doubleTapToGoBackGestureRecognizer.isEnabled = AppDefaults.shared.doubleTapToGoBack
		if shouldApplyInitialArticleFullscreen && AppDefaults.shared.articleFullscreenAvailable {
			currentWebViewController?.hideBars()
			shouldApplyInitialArticleFullscreen = false
		} else if AppDefaults.shared.logicalArticleFullscreenEnabled {
			currentWebViewController?.hideBars()
		} else {
			currentWebViewController?.showBars()
		}
		super.viewWillAppear(animated)
	}

	override func viewDidAppear(_ animated: Bool) {
		super.viewDidAppear(animated)
		updateTranslationButton()
		isTranslationPrefetchActive = true
		scheduleNextArticleTranslation()
		NotificationCenter.default.addObserver(self, selector: #selector(translationPrefetchSettingsChanged), name: ArticleTranslationSettings.didChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(translationPrefetchSettingsChanged), name: .CurrentArticleThemeDidChangeNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(cancelTranslationPrefetch), name: UIApplication.didEnterBackgroundNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(scheduleNextArticleTranslation), name: UIApplication.didBecomeActiveNotification, object: nil)
		if #available(iOS 26, *) {
			navigationController?.navigationBar.topItem?.subtitle = nil
		}
		coordinator.isArticleViewControllerPending = false
		searchBar.shouldBeginEditing = true
		// Scoped to the article screen — restored in viewDidDisappear.
		if let parentNavController = navigationController?.parent as? UINavigationController,
			let gestureRecognizer = parentNavController.interactivePopGestureRecognizer {
			if gestureRecognizer.delegate !== poppableDelegate {
				originalPopGestureRecognizerDelegate = gestureRecognizer.delegate
			}
			poppableDelegate.navigationController = parentNavController
			gestureRecognizer.delegate = poppableDelegate
		}
	}

	override func viewWillDisappear(_ animated: Bool) {
		super.viewWillDisappear(animated)
		ArticlePrefetcher.shared.cancelVideoPreviewPrefetch(clearContext: true)
		isTranslationPrefetchActive = false
		translationPrefetcher.cancel()
		NotificationCenter.default.removeObserver(self, name: ArticleTranslationSettings.didChange, object: nil)
		NotificationCenter.default.removeObserver(self, name: .CurrentArticleThemeDidChangeNotification, object: nil)
		NotificationCenter.default.removeObserver(self, name: UIApplication.didEnterBackgroundNotification, object: nil)
		NotificationCenter.default.removeObserver(self, name: UIApplication.didBecomeActiveNotification, object: nil)
		if searchBar != nil && !searchBar.isHidden {
			endFind()
			searchBar.shouldBeginEditing = false
		}
		// Pass animated: false — animating the nav bar / toolbar visibility change during the
		// disappear transition triggers an Auto Layout assertion (NSISEngine) and crashes.
		currentWebViewController?.showBars(animated: false)
	}

	override func viewDidDisappear(_ animated: Bool) {
		super.viewDidDisappear(animated)
		if isMovingFromParent || navigationController?.isMovingFromParent == true {
			coordinator.isArticleViewControllerPending = false
		}
		restoreOriginalPopGestureRecognizerDelegate()
	}

	override func viewSafeAreaInsetsDidChange() {
		// This will animate if the show/hide bars animation is happening.
		view.layoutIfNeeded()
	}

	@objc private func cancelTranslationPrefetch() {
		translationPrefetcher.cancel()
	}

	@objc private func translationPrefetchSettingsChanged() {
		translationPrefetcher.cancel()
		scheduleNextArticleTranslation()
	}

	@objc private func scheduleNextArticleTranslation() {
		guard isTranslationPrefetchActive, UIApplication.shared.applicationState == .active,
			!isPageTransitionInProgress, let controller = currentWebViewController else { return }
		translationPrefetcher.select(controller.article)
		guard controller.isArticleDocumentReady, let current = controller.article else { return }
		let size = controller.translationViewportSize
		translationPrefetcher.prefetch(coordinator.findNextArticle(current), size: CGSize(width: max(1, size.width), height: max(1, size.height)))
	}

	func updateUI() {
		guard isViewLoaded else {
			return
		}
		// A settings sheet does not always trigger viewWillAppear when dismissed.
		doubleTapToGoBackGestureRecognizer.isEnabled = AppDefaults.shared.doubleTapToGoBack
		quickSettingsBarButtonItem.isEnabled = article != nil && !isPageTransitionInProgress

		guard let article = article else {
			articleExtractorButton.isEnabled = false
			nextUnreadBarButtonItem.isEnabled = false
			prevArticleBarButtonItem.isEnabled = false
			nextArticleBarButtonItem.isEnabled = false
			readBarButtonItem.isEnabled = false
			starBarButtonItem.isEnabled = false
			actionBarButtonItem.isEnabled = false
			return
		}

		nextUnreadBarButtonItem.isEnabled = coordinator.isNextUnreadAvailable
		prevArticleBarButtonItem.isEnabled = coordinator.isPrevArticleAvailable
		nextArticleBarButtonItem.isEnabled = coordinator.isNextArticleAvailable
		readBarButtonItem.isEnabled = true
		starBarButtonItem.isEnabled = true

		let permalinkPresent = article.preferredLink != nil
		articleExtractorButton.isEnabled = permalinkPresent && !AppDefaults.shared.isDeveloperBuild
		actionBarButtonItem.isEnabled = permalinkPresent

		if article.status.read {
			readBarButtonItem.image = Assets.Images.circleOpen
			readBarButtonItem.isEnabled = article.isAvailableToMarkUnread
			readBarButtonItem.accLabelText = NSLocalizedString("Mark Article Unread", comment: "Mark Article Unread")
		} else {
			readBarButtonItem.image = Assets.Images.circleClosed
			readBarButtonItem.isEnabled = true
			readBarButtonItem.accLabelText = NSLocalizedString("Selected - Mark Article Unread", comment: "Selected - Mark Article Unread")
		}

		if article.status.starred {
			starBarButtonItem.image = Assets.Images.starClosed
			starBarButtonItem.accLabelText = NSLocalizedString("Selected - Star Article", comment: "Selected - Star Article")
		} else {
			starBarButtonItem.image = Assets.Images.starOpen
			starBarButtonItem.accLabelText = NSLocalizedString("Star Article", comment: "Star Article")
		}
		updateTranslationButton()
	}

	// MARK: Notifications

	@objc dynamic func unreadCountDidChange(_ notification: Notification) {
		updateUI()
	}

	@objc func statusesDidChange(_ note: Notification) {
		guard let articleIDs = note.userInfo?[Account.UserInfoKey.articleIDs] as? Set<String> else {
			return
		}
		guard let article = article else {
			return
		}
		if articleIDs.contains(article.articleID) {
			updateUI()
		}
	}

	@objc func contentSizeCategoryDidChange(_ note: Notification) {
		currentWebViewController?.fullReload()
	}

	@objc func willEnterForeground(_ note: Notification) {
		// The toolbar will come back on you if you don't hide it again
		if AppDefaults.shared.logicalArticleFullscreenEnabled {
			currentWebViewController?.hideBars()
		}
	}

	// MARK: Actions

	@objc func didTapNavigationBar() {
		currentWebViewController?.hideBars()
	}

	@objc func doubleTapToGoBack() {
		guard AppDefaults.shared.doubleTapToGoBack else {
			logDoubleTapEvent(.debug, message: "Ignored: the setting is off")
			return
		}

		guard let backNavigationController = backNavigationController else {
			logDoubleTapEvent(.debug, message: "Ignored: there is nothing to go back to")
			return
		}

		logDoubleTapEvent(.info, message: "Going back to the previous page")
		currentWebViewController?.suspendImagePresentation()
		backNavigationController.popViewController(animated: true)
	}

	func isCurrentWebViewController(_ controller: WebViewController) -> Bool {
		currentWebViewController === controller
	}

	func endVideoAutoplayOpening() {
		currentWebViewController?.resetNativeVideoAutoplay()
		pendingSetViewController?.resetNativeVideoAutoplay()
	}

	@objc func showBars(_ sender: Any) {
		currentWebViewController?.showBars()
	}

	@IBAction func toggleArticleExtractor(_ sender: Any) {
		currentWebViewController?.toggleArticleExtractor()
	}

	@objc private func toggleTranslation(_ sender: Any) {
		currentWebViewController?.toggleTranslation()
	}

	@IBAction func nextUnread(_ sender: Any) {
		coordinator.selectNextUnread()
	}

	@IBAction func prevArticle(_ sender: Any) {
		coordinator.selectPrevArticle()
	}

	@IBAction func nextArticle(_ sender: Any) {
		coordinator.selectNextArticle()
	}

	@IBAction func toggleRead(_ sender: Any) {
		coordinator.toggleReadForCurrentArticle()
	}

	@IBAction func toggleStar(_ sender: Any) {
		coordinator.toggleStarredForCurrentArticle()
	}

	@IBAction func showActivityDialog(_ sender: Any) {
		currentWebViewController?.showActivityDialog(popOverBarButtonItem: actionBarButtonItem)
	}

	@objc func toggleReaderView(_ sender: Any?) {
		currentWebViewController?.toggleArticleExtractor()
	}

	// MARK: Keyboard Shortcuts

	@objc func navigateToTimeline(_ sender: Any?) {
		coordinator.navigateToTimeline()
	}

	// MARK: API

	func focus() {
		currentWebViewController?.focus()
	}

	func canScrollDown() -> Bool {
		return currentWebViewController?.canScrollDown() ?? false
	}

	func canScrollUp() -> Bool {
		return currentWebViewController?.canScrollUp() ?? false
	}

	func scrollPageDown() {
		currentWebViewController?.scrollPageDown()
	}

	func scrollPageUp() {
		currentWebViewController?.scrollPageUp()
	}

	func stopArticleExtractorIfProcessing() {
		currentWebViewController?.stopArticleExtractorIfProcessing()
	}

	func openInAppBrowser() {
		currentWebViewController?.openInAppBrowser()
	}

	func setScrollPosition(isShowingExtractedArticle: Bool, articleWindowScrollY: Int) {
		currentWebViewController?.setScrollPosition(isShowingExtractedArticle: isShowingExtractedArticle, articleWindowScrollY: articleWindowScrollY)
	}
}

// MARK: Find in Article
public extension Notification.Name {
	static let FindInArticle = Notification.Name("FindInArticle")
	static let EndFindInArticle = Notification.Name("EndFindInArticle")
}

extension ArticleViewController: SearchBarDelegate {

	func searchBar(_ searchBar: ArticleSearchBar, textDidChange searchText: String) {
		currentWebViewController?.searchText(searchText) { found in
			searchBar.resultsCount = found.count

			if let index = found.index {
				searchBar.selectedResult = index + 1
			}
		}
	}

	func doneWasPressed(_ searchBar: ArticleSearchBar) {
		NotificationCenter.default.post(name: .EndFindInArticle, object: nil)
	}

	func nextWasPressed(_ searchBar: ArticleSearchBar) {
		if searchBar.selectedResult < searchBar.resultsCount {
			currentWebViewController?.selectNextSearchResult()
			searchBar.selectedResult += 1
		}
	}

	func previousWasPressed(_ searchBar: ArticleSearchBar) {
		if searchBar.selectedResult > 1 {
			currentWebViewController?.selectPreviousSearchResult()
			searchBar.selectedResult -= 1
		}
	}
}

extension ArticleViewController {

	@objc func beginFind(_ _: Any? = nil) {
		searchBar.isHidden = false
		navigationController?.setToolbarHidden(true, animated: true)
		currentWebViewController?.additionalSafeAreaInsets.bottom = searchBar.frame.height
		searchBar.becomeFirstResponder()
	}

	@objc func endFind(_ _: Any? = nil) {
		searchBar.resignFirstResponder()
		searchBar.isHidden = true
		navigationController?.setToolbarHidden(false, animated: true)
		currentWebViewController?.additionalSafeAreaInsets.bottom = 0
		currentWebViewController?.endSearch()
	}

	@objc func keyboardWillChangeFrame(_ notification: Notification) {
		if !searchBar.isHidden,
			let duration = notification.userInfo?[UIWindow.keyboardAnimationDurationUserInfoKey] as? Double,
			let curveRaw = notification.userInfo?[UIWindow.keyboardAnimationCurveUserInfoKey] as? UInt,
			let frame = notification.userInfo?[UIWindow.keyboardFrameEndUserInfoKey] as? CGRect {

			let curve = UIView.AnimationOptions(rawValue: curveRaw)
			let newHeight = view.safeAreaLayoutGuide.layoutFrame.maxY - frame.minY
			currentWebViewController?.additionalSafeAreaInsets.bottom = newHeight + searchBar.frame.height + 10
			self.searchBarBottomConstraint.constant = newHeight
			UIView.animate(withDuration: duration, delay: 0, options: curve, animations: {
				self.view.layoutIfNeeded()
			})
		}
	}

}

// MARK: WebViewControllerDelegate

extension ArticleViewController: WebViewControllerDelegate {
	func webViewControllerDidLoadArticle(_ controller: WebViewController) {
		guard isCurrentWebViewController(controller) else { return }
		scheduleNextArticleTranslation()
	}

	func webViewController(_ webViewController: WebViewController, articleExtractorButtonStateDidUpdate buttonState: ArticleExtractorButtonState) {
		guard webViewController === currentWebViewController else {
			return
		}
		syncArticleExtractorButtonState()
	}

}

// MARK: UIPageViewControllerDataSource

extension ArticleViewController: UIPageViewControllerDataSource {

	func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
		guard let webViewController = viewController as? WebViewController,
			let currentArticle = webViewController.article,
			let article = coordinator.findPrevArticle(currentArticle) else {
			return nil
		}
		return createWebViewController(article)
	}

	func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
		guard let webViewController = viewController as? WebViewController,
			let currentArticle = webViewController.article,
			let article = coordinator.findNextArticle(currentArticle) else {
			return nil
		}
		return createWebViewController(article)
	}

}

// MARK: UIPageViewControllerDelegate

extension ArticleViewController: UIPageViewControllerDelegate {

	func pageViewController(_ pageViewController: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
		isPageTransitionInProgress = true
		quickSettingsBarButtonItem.isEnabled = false
	}

	func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
		isPageTransitionInProgress = false
		quickSettingsBarButtonItem.isEnabled = article != nil
		// A preloaded page may have finished rendering before it became current.
		currentWebViewController?.resumeNativeVideoAfterPageTransition()
		updateTranslationButton()
		scheduleNextArticleTranslation()

		if let pending = pendingSetViewController {
			pendingSetViewController = nil
			// Async because UIKit is still finishing the swipe — a synchronous
			// setViewControllers here triggers an assertion in _UIQueuingScrollView.
			DispatchQueue.main.async { [self] in
				if self.isPageTransitionInProgress {
					self.pendingSetViewController = pending
				} else {
					self.pageViewController.setViewControllers([pending], direction: .forward, animated: false) { [weak self] finished in
						guard finished, let self, self.isCurrentWebViewController(pending) else {
							return
						}
						pending.resumeNativeVideoAfterPageTransition()
						self.updateTranslationButton()
						self.scheduleNextArticleTranslation()
					}
					self.syncArticleExtractorButtonState()
				}
			}
		}

		syncArticleExtractorButtonState()

		guard finished, completed else { return }
		guard let article = currentWebViewController?.article else { return }

		coordinator.selectArticle(article, animations: [.select, .scroll, .navigation])
		currentWebViewController?.startNativeVideoDirectly()
		syncArticleExtractorButtonState()

		for viewController in previousViewControllers {
			if let webViewController = viewController as? WebViewController {
				webViewController.stopWebViewActivity()
			}
		}
	}
}

// MARK: UIGestureRecognizerDelegate

extension ArticleViewController: UIGestureRecognizerDelegate {

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
		// The double-tap recognizer must be able to run alongside the WebView's own
		// recognizers, otherwise double-tapping article content can be swallowed.
		if gestureRecognizer === doubleTapToGoBackGestureRecognizer || otherGestureRecognizer === doubleTapToGoBackGestureRecognizer {
			return true
		}
		let point = gestureRecognizer.location(in: nil)
		if point.x > 40 {
			return true
		}
		return false
    }

}

// MARK: Private

private extension ArticleViewController {

	/// The navigation controller that actually owns the previous page.
	///
	/// On iPhone the collapsed split view stacks the timeline and the article in an outer navigation
	/// controller — the same stack the right-swipe-back gesture pops. The article's own navigation
	/// controller may hold only the article, in which case popping it silently does nothing, which is
	/// why this looks for the controller that really has a page to go back to. On iPad the article is
	/// shown beside the timeline rather than pushed on top of it, so this returns nil.
	var backNavigationController: UINavigationController? {
		guard let ownNavigationController = navigationController else {
			return nil
		}

		let candidates = [ownNavigationController.parent as? UINavigationController, ownNavigationController].compactMap { $0 }
		return candidates.first { candidate in
			guard candidate.viewControllers.count > 1 else {
				return false
			}
			return candidate.viewControllers.contains { viewController in
				viewController === self
					|| viewController === ownNavigationController
					|| viewController.children.contains { $0 === self }
			}
		}
	}

	func logDoubleTapEvent(_ level: ErrorLogLevel, message: String) {
		guard level.rawValue >= AppDefaults.shared.errorLogLevel.rawValue else {
			return
		}
		let userInfo = ErrorLogUserInfoKey.userInfo(sourceName: "Article Navigation", sourceID: Self.doubleTapLogSourceID, operation: "Double tap", errorMessage: message, level: level)
		NotificationCenter.default.post(name: .appDidEncounterError, object: self, userInfo: userInfo)
	}

	func createWebViewController(_ article: Article?, updateView: Bool = true) -> WebViewController {
		let controller = WebViewController()
		controller.coordinator = coordinator
		controller.delegate = self
		controller.translationStateDidChange = { [weak self, weak controller] _ in
			guard let self, let controller, self.isCurrentWebViewController(controller) else { return }
			self.updateTranslationButton()
		}
		controller.setArticle(article, updateView: updateView)
		return controller
	}

	func updateTranslationButton() {
		guard ArticleTranslationSettings.preferences.isEnabled else {
			translationBarButtonItem.isEnabled = false
			return
		}
		translationBarButtonItem.isEnabled = true
		let state = currentWebViewController?.translationState
		if state == "translated" {
			translationBarButtonItem.image = UIImage(systemName: "arrow.uturn.backward.circle")
			translationBarButtonItem.accessibilityLabel = ArticleTranslationStrings.text("Show Original")
		} else if state == "running" {
			translationBarButtonItem.image = UIImage(systemName: "stop.circle")
			translationBarButtonItem.accessibilityLabel = ArticleTranslationStrings.text("Stop")
		} else {
			translationBarButtonItem.image = UIImage(systemName: "character.book.closed")
			translationBarButtonItem.accessibilityLabel = ArticleTranslationStrings.text("Translate")
		}
	}

	func syncArticleExtractorButtonState() {
		articleExtractorButton.buttonState = currentWebViewController?.articleExtractorButtonState ?? .off
	}

	func restoreOriginalPopGestureRecognizerDelegate() {
		guard let gestureRecognizer = poppableDelegate.navigationController?.interactivePopGestureRecognizer,
			gestureRecognizer.delegate === poppableDelegate else {
			return
		}
		gestureRecognizer.delegate = originalPopGestureRecognizerDelegate
	}

}

extension ArticleViewController: UIContextMenuInteractionDelegate {
	func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
		guard let feed = article?.feed, !coordinator.timelineFeedIsEqualTo(feed) else {
			return nil
		}

		return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
			let title = NSLocalizedString("Go to Feed", comment: "Go to Feed")
			let action = UIAction(title: title, image: Assets.Images.openInSidebar) { [weak self = self] _ in
				self?.coordinator.discloseFeed(feed, animations: [.scroll, .navigation])
			}
			return UIMenu(title: "", children: [action])
		}
	}
}
