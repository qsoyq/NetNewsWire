//
//  AppDelegate.swift
//  NetNewsWire
//
//  Created by Maurice Parker on 4/8/19.
//  Copyright © 2019 Ranchero Software. All rights reserved.
//

import UIKit
@preconcurrency import BackgroundTasks
import os
import WidgetKit
import RSCore
import RSWeb
import Account
import Articles
import Secrets
import ErrorLog
import Images

@MainActor var appDelegate: AppDelegate!

@main
@MainActor final class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate, UnreadCountProvider {

	private let backgroundTaskDispatchQueue = DispatchQueue.init(label: "BGTaskScheduler")

	var shuttingDown = false {
		didSet {
			if shuttingDown {
				ArticleStatusSyncTimer.shared.stop()
			}
		}
	}

	nonisolated private static let logger = Logger(subsystem: Logger.nnwSubsystem, category: "Application")

	var unreadCount = 0 {
		didSet {
			if unreadCount != oldValue {
				postUnreadCountDidChangeNotification()
				updateBadge()
			}
		}
	}

	private let statusWork = BackgroundStatusWork()
	private var isSyncArticleStatusRunning: Bool { statusWork.count > 0 }
	private var isWaitingForSyncTasks: Bool { statusWork.isWaiting }
	private let diagnostics = NotificationDiagnostics.shared

	override init() {
		super.init()
		appDelegate = self

		diagnostics.start()
		AccountManager.shared.start()
		NotificationCenter.default.addObserver(self, selector: #selector(readerStatusProgress(_:)), name: .readerStatusProgress, object: nil)

		NotificationCenter.default.addObserver(self, selector: #selector(unreadCountDidChange(_:)), name: .UnreadCountDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(accountRefreshDidFinish(_:)), name: .AccountRefreshDidFinish, object: nil)
	}

	/// Reports a batch media save that never finished, which is how we find out where a save that
	/// terminated the process stopped. The error log is written asynchronously, so its last messages
	/// do not survive an abrupt termination; this marker does.
	private func reportAbandonedMediaSaveIfNeeded() {
		guard let stage = ArticleMediaSaveStage.abandonedStage() else {
			return
		}
		ArticleMediaSaveStage.finish()
		ArticleMediaLog.log(.warning, operation: "Save all", message: "A previous batch media save did not finish; last step was: \(stage)")
	}

	func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
		FaviconGenerator.templateImage = Assets.Images.faviconTemplate

		WebViewConfiguration.resolveBrowserUserAgent()
		Task {
			await WebViewConfiguration.compileContentBlockingRules()
		}

		AppDefaults.registerDefaults()
		NotificationMetrics.start()

		let isFirstRun = AppDefaults.shared.isFirstRun
		if isFirstRun {
			Self.logger.info("Is first run.")
		}

		if isFirstRun && !AccountManager.shared.anyAccountHasAtLeastOneFeed() {
			let localAccount = AccountManager.shared.defaultAccount
			DefaultFeedsImporter.importDefaultFeeds(account: localAccount)
		}

		reportAbandonedMediaSaveIfNeeded()

		registerBackgroundTasks()
		CacheCleaner.purgeIfNecessary()
		initializeDownloaders()
		initializeHomeScreenQuickActions()

		DispatchQueue.main.async {
			self.unreadCount = AccountManager.shared.unreadCount
			// Force the badge to update on launch.
			self.updateBadge()
		}

		// Silent CloudKit pushes don’t need notification permission. setBadgeCount does.
		UIApplication.shared.registerForRemoteNotifications()

		UNUserNotificationCenter.current().requestAuthorization(options: [.badge, .sound, .alert]) { _, _ in }

		UNUserNotificationCenter.current().delegate = self
		UserNotificationManager.shared.start()

		ArticleThemesManager.shared.start()
		NetworkMonitor.shared.start()
		MemoryPressureMonitor.shared.start()

#if !SKIP_APP_GROUP_ACCESS
		ExtensionContainersFile.shared.start()
		ExtensionFeedAddRequestFile.shared.start()
#endif

		#if DEBUG
		ArticleStatusSyncTimer.shared.update()
		#endif

		return true

	}

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
		Task { @MainActor in
			self.resumeIfNecessary()
			await AccountManager.shared.receiveRemoteNotification(userInfo: userInfo)
			self.suspendApplication()
			completionHandler(.newData)
		}
    }

	func applicationWillTerminate(_ application: UIApplication) {
		diagnostics.event("termination requested")
		shuttingDown = true
	}

	func applicationDidEnterBackground(_ application: UIApplication) {
		updateBadge()
		releaseEvictableMemoryForBackground()
	}

	func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
		diagnostics.event("memory warning")
		VideoCacheSchemeHandler.cancelBackgroundPrefetches()
		VideoCacheDatabase.shared.releaseMemory()
		AppNotification.postLowMemory()
	}

	private func releaseEvictableMemoryForBackground() {
		// Release disposable caches immediately on backgrounding even if suspendApplication()
		// is delayed by PiP playback, background status sync, or background task expiration.
		VideoCacheSchemeHandler.cancelBackgroundPrefetches()
		VideoCacheDatabase.shared.releaseMemory()
		ArticleTranslationDocument.releaseSharedWebView()
		Task {
			await ArticleTranslationService.shared.releaseMemory()
		}
	}

	private func updateBadge() {
		assert(unreadCount == AccountManager.shared.unreadCount)
		UNUserNotificationCenter.current().setBadgeCount(unreadCount)
	}

	// MARK: Notifications

	@objc func unreadCountDidChange(_ note: Notification) {
		if note.object is AccountManager {
			unreadCount = AccountManager.shared.unreadCount
		}
	}

	@objc func accountRefreshDidFinish(_ note: Notification) {
		AppDefaults.shared.lastRefresh = Date()
	}

	// MARK: - API

	func manualRefresh(errorHandler: @escaping @Sendable (Error) -> Void) {
		let sceneDelegates = UIApplication.shared.connectedScenes.compactMap { $0.delegate as? SceneDelegate }
		for sceneDelegate in sceneDelegates {
			sceneDelegate.cleanUp(conditional: true)
		}
		AccountManager.shared.refreshAllWithoutWaiting(errorHandler: errorHandler)
	}

	var isPictureInPictureActive: Bool {
		VideoPlayerManager.shared.isPiPActive || WebViewPiPManager.shared.isPiPActive
	}

	func resumeIfNecessary() {
		resumeDatabaseProcessingIfNecessary()
	}

	func resumeDatabaseProcessingIfNecessary() {
		AppNotification.postAppDidBecomeActive()
		if AccountManager.shared.isSuspended {
			NotificationActionLog.log(.info, operation: "Lifecycle", message: "Resuming databases; refreshInProgress=\(AccountManager.shared.refreshInProgress); isWaitingForSyncTasks=\(isWaitingForSyncTasks)")
			let interval = PerformanceDiagnosticLog.begin("Database resume scheduling")
			AccountManager.shared.resumeAll()
			PerformanceDiagnosticLog.end(interval)
			Self.logger.info("Application database resume scheduled.")
		}
	}

	func suspendApplicationIfNeededAfterPlayback() {
		guard UIApplication.shared.applicationState == .background else {
			NotificationActionLog.log(.debug, operation: "Lifecycle", message: "suspend after playback skipped; appState=\(UIApplication.shared.applicationState.rawValue)")
			return
		}
		guard !isPictureInPictureActive else {
			NotificationActionLog.log(.debug, operation: "Lifecycle", message: "suspend after playback skipped; picture in picture is still active")
			return
		}
		suspendApplication()
	}

	func prepareAccountsForBackground() {
		updateBadge()

#if !SKIP_APP_GROUP_ACCESS
		ExtensionFeedAddRequestFile.shared.suspend()
#endif

		ArticleStatusSyncTimer.shared.invalidate()
		scheduleBackgroundFeedRefresh()
		if !isSyncArticleStatusRunning {
			statusWork.start(id: UUID(), expire: {}, finished: statusWorkFinished) {
				guard self.canRunBackgroundWork else { return }
				await AccountManager.shared.syncArticleStatusAll()
			}
		}
		waitForSyncTasksToFinish()
	}

	func prepareAccountsForForeground() {
		updateBadge()
#if !SKIP_APP_GROUP_ACCESS
		ExtensionFeedAddRequestFile.shared.resume()
#endif
		ArticleStatusSyncTimer.shared.update()

		if AppDefaults.shared.refreshFeeds {
			if let lastRefresh = AppDefaults.shared.lastRefresh {
				if Date() > lastRefresh.addingTimeInterval(15 * 60) {
					AccountManager.shared.refreshAllWithoutWaiting(errorHandler: ErrorHandler.log)
				} else {
					AccountManager.shared.syncArticleStatusAllWithoutWaiting()
				}
			} else {
				AccountManager.shared.refreshAllWithoutWaiting(errorHandler: ErrorHandler.log)
			}
		}
	}

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
		completionHandler([.list, .banner, .badge, .sound])
    }

	// Wrapper to safely transfer non-Sendable values to MainActor
	private struct UnsafeSendable<T>: @unchecked Sendable {
		let value: T
	}

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {

		let wrappedResponse = UnsafeSendable(value: response)
		let wrappedCompletionHandler = UnsafeSendable(value: completionHandler)

		Task { @MainActor in
			let response = wrappedResponse.value
			let completion = NotificationCompletion { wrappedCompletionHandler.value() }
			switch response.actionIdentifier {
			case UserNotificationManager.ActionIdentifier.markGroupAsRead:
				handleNotificationStatus(selected: UserNotificationManager.snapshot(response.notification),
					key: .read, group: true, completion: completion)
			case UserNotificationManager.ActionIdentifier.markAsRead, UNNotificationDismissActionIdentifier,
				 UserNotificationManager.ActionIdentifier.markAsStarred:
				let starred = response.actionIdentifier == UserNotificationManager.ActionIdentifier.markAsStarred
				handleNotificationStatus(selected: UserNotificationManager.snapshot(response.notification),
					key: starred ? .starred : .read, group: false, completion: completion)
			default:
				if let sceneDelegate = response.targetScene?.delegate as? SceneDelegate {
					sceneDelegate.coordinator.dismissIfLaunchingFromExternalAction()
					sceneDelegate.handle(response)
				}
				completion.finish()
			}
		}
    }

}

// MARK: App Initialization

private extension AppDelegate {

	private func initializeDownloaders() {
		let tempDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
		let imagesFolderURL = tempDir.appendingPathComponent("Images")
		try! FileManager.default.createDirectory(at: imagesFolderURL, withIntermediateDirectories: true, attributes: nil)
	}

	private func initializeHomeScreenQuickActions() {
		let unreadTitle = NSLocalizedString("First Unread", comment: "First Unread")
		let unreadIcon = UIApplicationShortcutIcon(systemImageName: "chevron.down.circle")
		let unreadItem = UIApplicationShortcutItem(type: "com.ranchero.NetNewsWire.FirstUnread", localizedTitle: unreadTitle, localizedSubtitle: nil, icon: unreadIcon, userInfo: nil)

		let searchTitle = NSLocalizedString("Search", comment: "Search")
		let searchIcon = UIApplicationShortcutIcon(systemImageName: "magnifyingglass")
		let searchItem = UIApplicationShortcutItem(type: "com.ranchero.NetNewsWire.ShowSearch", localizedTitle: searchTitle, localizedSubtitle: nil, icon: searchIcon, userInfo: nil)

		let addTitle = NSLocalizedString("Add Feed", comment: "Add Feed")
		let addIcon = UIApplicationShortcutIcon(systemImageName: "plus")
		let addItem = UIApplicationShortcutItem(type: "com.ranchero.NetNewsWire.ShowAdd", localizedTitle: addTitle, localizedSubtitle: nil, icon: addIcon, userInfo: nil)

		UIApplication.shared.shortcutItems = [addItem, searchItem, unreadItem]
	}

}

// MARK: Go To Background

private extension AppDelegate {

	var canRunBackgroundWork: Bool {
		UIApplication.shared.applicationState != .background || statusWork.hasBackgroundTime
	}

	func waitForSyncTasksToFinish() {
		guard UIApplication.shared.applicationState == .background else { return }
		statusWork.wait(whileBusy: { [weak self] in
			guard let self, UIApplication.shared.applicationState == .background else { return false }
			return self.isSyncArticleStatusRunning || AccountManager.shared.refreshInProgress || WidgetDataEncoder.shared?.isRunning == true
		}, completed: { [weak self] in
			self?.suspendApplication()
		}, expired: { [weak self] in
			self?.diagnostics.event("background expired")
			Self.logger.info("Article status background time expired.")
			// Even when background sync expires before suspendApplication(), flush caches to avoid Jetsam kills.
			AccountManager.shared.emptyCaches()
			self?.releaseEvictableMemoryForBackground()
		})
	}

	func statusWorkFinished() {
		guard !isSyncArticleStatusRunning else { return }
		diagnostics.event("status work finished")
		guard UIApplication.shared.applicationState == .background,
			  canRunBackgroundWork, !AccountManager.shared.isSuspended else { return }
		WidgetDataEncoder.shared?.encode()
	}

	func suspendApplication() {
		guard UIApplication.shared.applicationState == .background else {
			NotificationActionLog.log(.debug, operation: "Lifecycle", message: "suspendApplication skipped; appState=\(UIApplication.shared.applicationState.rawValue)")
			return
		}
		guard !AccountManager.shared.isSuspended else {
			NotificationActionLog.log(.info, operation: "Lifecycle", message: "suspendApplication skipped; already suspended")
			return
		}
		guard !isSyncArticleStatusRunning else {
			NotificationActionLog.log(.info, operation: "Lifecycle", message: "suspendApplication skipped; status sync still running count=\(statusWork.count)")
			return
		}
		guard !isPictureInPictureActive else {
			NotificationActionLog.log(.info, operation: "Lifecycle", message: "suspendApplication skipped; picture in picture is active")
			return
		}
		NotificationActionLog.log(.info, operation: "Lifecycle", message: "Suspending application; refreshInProgress=\(AccountManager.shared.refreshInProgress); isSyncArticleStatusRunning=\(isSyncArticleStatusRunning)")
		diagnostics.event("suspending")
		AccountManager.shared.suspendNetworkAll()
		AccountManager.shared.saveAllIfNeeded()
		ArticleThemeDownloader.shared.cleanUp()

		AppNotification.postAppDidGoToBackground()

		CoalescingQueue.standard.performCallsImmediately()
		for scene in UIApplication.shared.connectedScenes {
			if let sceneDelegate = scene.delegate as? SceneDelegate {
				sceneDelegate.suspend()
			}
		}

		Self.logger.info("Application processing suspended.")
	}

}

// MARK: - Background Tasks

private extension AppDelegate {
	/// Register all background tasks.
	nonisolated func registerBackgroundTasks() {
		// Register background feed refresh.
		BGTaskScheduler.shared.register(forTaskWithIdentifier: "com.ranchero.NetNewsWire.FeedRefresh", using: nil) { task in
			self.performBackgroundFeedRefresh(with: task as! BGAppRefreshTask)
		}
	}

	/// Ask the system for the next background app refresh.
	/// The actual timing is up to the system.
	nonisolated func scheduleBackgroundFeedRefresh() {
		guard AppDefaults.shared.refreshFeeds else { return }
		// We send this to a dedicated serial queue because as of 11/05/19 on iOS 13.2 the call to the
		// task scheduler can hang indefinitely.
		backgroundTaskDispatchQueue.async {
			do {
				let earliestBeginInterval: TimeInterval = 60 * 60
				let request = BGAppRefreshTaskRequest(identifier: "com.ranchero.NetNewsWire.FeedRefresh")
				request.earliestBeginDate = Date(timeIntervalSinceNow: earliestBeginInterval)
				try BGTaskScheduler.shared.submit(request)
			} catch {
				Self.logger.error("Could not schedule app refresh: \(error.localizedDescription)")
			}
		}
	}

	nonisolated func performBackgroundFeedRefresh(with task: BGAppRefreshTask) {

		scheduleBackgroundFeedRefresh() // schedule next refresh

		Self.logger.info("Performing background refresh.")

		let refreshTaskIsCompleted = OSAllocatedUnfairLock(initialState: false)

		enum RefreshOutcome {
			case completed
			case noNetwork
			case expired
		}

		/// Make sure task.setTaskCompleted is called exactly once.
		func completeRefreshTask(_ outcome: RefreshOutcome) {
			let shouldComplete = refreshTaskIsCompleted.withLock { isCompleted -> Bool in
				if isCompleted {
					return false
				}
				isCompleted = true
				return true
			}
			guard shouldComplete else {
				return
			}

			let success: Bool
			switch outcome {
			case .completed:
				Self.logger.info("Background refresh completed.")
				success = true
			case .noNetwork:
				Self.logger.info("Background refresh skipped — no network path.")
				success = false
			case .expired:
				Self.logger.info("Background refresh terminated for running too long.")
				success = false
			}

			task.setTaskCompleted(success: success)
		}

		let refreshTask = Task { @MainActor in
			if AccountManager.shared.isSuspended {
				AccountManager.shared.resumeAll()
			}
			let didRefresh = await AccountManager.shared.refreshAll(errorHandler: ErrorHandler.log)
			if !Task.isCancelled {
				await WidgetDataEncoder.shared?.encodeAndWait()
			}
			self.suspendApplication()
			completeRefreshTask(didRefresh ? .completed : .noNetwork)
		}

		task.expirationHandler = {
			refreshTask.cancel()
			completeRefreshTask(.expired)
			Task { @MainActor in
				self.suspendApplication()
			}
		}
	}
}

// MARK: - Handle Notification Actions

private extension AppDelegate {
	@objc func readerStatusProgress(_ note: Notification) {
		guard let account = note.object as? Account, let info = note.userInfo,
			  let phase = info["phase"] as? String, let page = info["page"] as? Int,
			  let count = info["count"] as? Int else { return }
		diagnostics.progress(account: account.accountID, phase: phase, page: page, count: count)
	}

	func handleNotificationStatus(selected: DeliveredArticleNotification, key: ArticleStatus.Key,
								  group: Bool, completion: NotificationCompletion) {
		guard let reference = selected.article else {
			completion.finish()
			return
		}
		let id = UUID()
		let action = group ? "group-read" : (key == .read ? "read" : "star")
		diagnostics.begin(id, account: reference.accountID, action: action)
		NotificationActionLog.log(.info, operation: "Notification status", message: "Received \(action)")
		statusWork.start(id: id, expire: { [diagnostics] in
			completion.finish()
			// The expiry callback flushes the entire batch with one write.
			diagnostics.finish(id, outcome: "expired", saveImmediately: false)
		}, finished: statusWorkFinished) { [self] in
			defer { completion.finish() }
			let notifications = group ? await notificationGroup(selected: selected) : [selected]
			guard !Task.isCancelled else { return }
			let ids = Set(notifications.compactMap { $0.article?.articleID })
			guard !ids.isEmpty, let account = AccountManager.shared.existingAccount(accountID: reference.accountID) else {
				diagnostics.finish(id, outcome: "no matching account or IDs")
				return
			}
			diagnostics.stage(id, "local", "notifications=\(notifications.count) ids=\(ids.count) accountType=\(account.type.rawValue)")
			resumeDatabaseProcessingIfNecessary()
			do {
				// The group snapshot already has the legacy request IDs. Avoid a
				// second scan from the synchronous StatusesDidChange observer.
				try await Account.$notificationMark.withValue(group ? .group : .single) {
					try await account.markArticles(articleIDs: ids, statusKey: key, flag: true)
				}
				guard !Task.isCancelled else { return }
				if group {
					let readIDs = await account.existingReadArticleIDs(in: ids)
					guard !Task.isCancelled else { return }
					let marked = Set(readIDs.map { NotificationArticleReference(accountID: reference.accountID, articleID: $0) })
					let identifiers = NotificationArticleGroup.identifiersToRemove(from: notifications, marked: marked)
					if !identifiers.isEmpty {
						UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
					}
					diagnostics.stage(id, "read verified", "read=\(readIDs.count) removed=\(identifiers.count)")
				}
			} catch {
				diagnostics.finish(id, outcome: "local error \((error as NSError).code)")
				NotificationActionLog.log(.warning, operation: "Notification status", message: "Local update failed: \(error.localizedDescription)")
				return
			}
			completion.finish()
			guard canRunBackgroundWork else {
				diagnostics.finish(id, outcome: "queued without background time")
				return
			}
			diagnostics.stage(id, "local complete, sending")
			do {
				try await account.sendArticleStatus()
				diagnostics.finish(id, outcome: "send returned")
			} catch {
				diagnostics.finish(id, outcome: "send error \((error as NSError).code)")
				NotificationActionLog.log(.warning, operation: "Notification status", message: "Remote send failed: \(error.localizedDescription)")
			}
		}
		waitForSyncTasksToFinish()
	}

	func notificationGroup(selected: DeliveredArticleNotification) async -> [DeliveredArticleNotification] {
		await withCheckedContinuation { continuation in
			UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
				let delivered = notifications.map(UserNotificationManager.snapshot)
				continuation.resume(returning: NotificationArticleGroup.select(from: delivered, selected: selected))
			}
		}
	}
}
