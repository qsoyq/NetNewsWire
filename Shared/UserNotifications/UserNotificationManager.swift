//
//  NotificationManager.swift
//  NetNewsWire
//
//  Created by Maurice Parker on 10/2/19.
//  Copyright © 2019 Ranchero Software. All rights reserved.
//

import Foundation
import Account
import Articles
import RSCore
import UserNotifications
import os

@MainActor final class UserNotificationManager {
	static let shared = UserNotificationManager()

	static private let notificationCategory = "NEW_ARTICLE_NOTIFICATION_CATEGORY"

	struct ActionIdentifier {
		static let markAsRead = "MARK_AS_READ"
		static let markAsStarred = "MARK_AS_STARRED"
		static let markGroupAsRead = "MARK_GROUP_AS_READ"
		static let openArticle = "OPEN_ARTICLE"
	}

	@MainActor private var isActive = false
	private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "UserNotificationManager")

	@MainActor func start() {
		guard !isActive else {
			assertionFailure("start called when already active")
			return
		}

		NotificationCenter.default.addObserver(self, selector: #selector(accountDidDownloadArticles(_:)), name: .AccountDidDownloadArticles, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(statusesDidChange(_:)), name: .StatusesDidChange, object: nil)
		registerCategoriesAndActions()

		isActive = true
	}

	@objc func accountDidDownloadArticles(_ note: Notification) {
		guard let articles = note.userInfo?[Account.UserInfoKey.newArticles] as? Set<Article> else {
			return
		}

		for request in notificationRequests(for: articles, preferences: .current) {
			UNUserNotificationCenter.current().add(request)
		}
	}

	func notificationRequests(for articles: Set<Article>, preferences: KeywordNotificationPreferences) -> [UNNotificationRequest] {
		var notifiedArticles = Set<NotificationArticleReference>()
		let keywords = preferences.isEnabled ? preferences.keywords : []
		let blockedKeywords = preferences.isBlockingEnabled ? preferences.blockedKeywords : []
		return articles.compactMap { article in
			guard !article.containsAnyKeyword(blockedKeywords, ignoresCase: preferences.blockingIgnoresCase, includesAuthors: preferences.blockingMatchesAuthors) else {
				return nil
			}
			guard !article.status.read, let feed = article.feed,
				feed.newArticleNotificationsEnabled || article.containsAnyKeyword(keywords, ignoresCase: preferences.ignoresCase, includesAuthors: preferences.matchesAuthors) else {
				return nil
			}
			let reference = NotificationArticleReference(accountID: article.accountID, articleID: article.articleID)
			guard notifiedArticles.insert(reference).inserted else {
				return nil
			}
			return notificationRequest(feed: feed, article: article)
		}
	}

	@objc func statusesDidChange(_ note: Notification) {
		guard Account.notificationMark != .group else { return }
		guard let account = note.object as? Account else { return }
		if let statuses = note.userInfo?[Account.UserInfoKey.statuses] as? Set<ArticleStatus>, !statuses.isEmpty {
			removeNotifications(articleIDs: Set(statuses.filter { $0.read }.map(\.articleID)), accountID: account.accountID)
			return
		}

		if let articleIDs = note.userInfo?[Account.UserInfoKey.articleIDs] as? Set<String>,
		   let statusKey = note.userInfo?[Account.UserInfoKey.statusKey] as? ArticleStatus.Key,
		   let flag = note.userInfo?[Account.UserInfoKey.statusFlag] as? Bool,
		   statusKey == .read,
		   flag == true {
			removeNotifications(articleIDs: articleIDs, accountID: account.accountID)
		} else if let articleIDs = note.userInfo?[Account.UserInfoKey.articleIDs] as? Set<String>, note.userInfo?[Account.UserInfoKey.statusKey] == nil {
			Task { @MainActor in
				let readIDs = await account.existingReadArticleIDs(in: articleIDs)
				self.removeNotifications(articleIDs: readIDs, accountID: account.accountID)
			}
		}
	}

	nonisolated static func articleReference(from userInfo: [AnyHashable: Any]) -> NotificationArticleReference? {
		guard let path = userInfo[UserInfoKey.articlePath] as? [AnyHashable: Any],
			let accountID = path[ArticlePathKey.accountID] as? String,
			let articleID = path[ArticlePathKey.articleID] as? String else { return nil }
		return NotificationArticleReference(accountID: accountID, articleID: articleID)
	}

	nonisolated static func snapshot(_ notification: UNNotification) -> DeliveredArticleNotification {
		DeliveredArticleNotification(
			requestIdentifier: notification.request.identifier,
			threadIdentifier: notification.request.content.threadIdentifier,
			article: articleReference(from: notification.request.content.userInfo)
		)
	}
}

private extension UserNotificationManager {

	func removeNotifications(articleIDs: Set<String>, accountID: String) {
		guard !articleIDs.isEmpty else { return }
		// Read back identities so legacy article-only identifiers are also removed without crossing accounts.
		UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
			let identifiers = notifications.compactMap { notification -> String? in
				guard let article = Self.articleReference(from: notification.request.content.userInfo),
					article.accountID == accountID, articleIDs.contains(article.articleID) else { return nil }
				return notification.request.identifier
			}
			guard !identifiers.isEmpty else {
				return
			}
			UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
		}
	}

	func notificationRequest(feed: Feed, article: Article) -> UNNotificationRequest {
		let content = UNMutableNotificationContent()

		content.title = feed.nameForDisplay
		if !ArticleStringFormatter.shared.truncatedTitle(article).isEmpty {
			content.subtitle = ArticleStringFormatter.shared.truncatedTitle(article)
		}
		content.body = ArticleStringFormatter.shared.truncatedSummary(article)
		content.threadIdentifier = NotificationArticleReference.threadIdentifier(accountID: article.accountID, feedID: feed.feedID)
		content.sound = UNNotificationSound.default
		var userInfo: [AnyHashable: Any] = [UserInfoKey.articlePath: article.pathUserInfo]
		if let sidebarItemID = feed.sidebarItemID {
			userInfo[UserInfoKey.sidebarItemID] = sidebarItemID.userInfo
		}
		content.userInfo = userInfo
		content.categoryIdentifier = Self.notificationCategory
		if let attachment = thumbnailAttachment(for: article, feed: feed) {
			content.attachments.append(attachment)
		}

		let identifier = NotificationArticleReference(accountID: article.accountID, articleID: article.articleID).notificationIdentifier
		return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
	}

	/// Determine if there is an available icon for the article. This will then move it to the caches directory and make it avialble for the notification. 
	/// - Parameters:
	///   - article: `Article`
	///   - feed: `Feed`
	/// - Returns: A `UNNotifcationAttachment` if an icon is available. Otherwise nil.
	/// - Warning: In certain scenarios, this will return the `faviconTemplateImage`.
	func thumbnailAttachment(for article: Article, feed: Feed) -> UNNotificationAttachment? {
		if let imageURL = article.iconImageUrl(feed: feed) {
			let thumbnail = try? UNNotificationAttachment(identifier: feed.feedID, url: imageURL, options: nil)
			return thumbnail
		}
		return nil
	}

	func registerCategoriesAndActions() {
		let readAction = UNNotificationAction(identifier: ActionIdentifier.markAsRead, title: NSLocalizedString("Mark as Read", comment: "Command"), options: [])
		let starredAction = UNNotificationAction(identifier: ActionIdentifier.markAsStarred, title: NSLocalizedString("Mark as Starred", comment: "Command"), options: [])
		let openAction = UNNotificationAction(identifier: ActionIdentifier.openArticle, title: NSLocalizedString("Open", comment: "Open"), options: [.foreground])
		var actions = [openAction, readAction, starredAction]
#if os(iOS)
		let groupReadAction = UNNotificationAction(identifier: ActionIdentifier.markGroupAsRead, title: NSLocalizedString("Mark Group as Read", comment: "Mark all notifications in this group as read"), options: [])
		actions.append(groupReadAction)
#endif

		let newArticleCategory = UNNotificationCategory(identifier: Self.notificationCategory,
																	actions: actions,
															intentIdentifiers: [],
															hiddenPreviewsBodyPlaceholder: "",
															options: [.customDismissAction])

		UNUserNotificationCenter.current().setNotificationCategories([newArticleCategory])
	}
}
