//
//  FeedIconDownloader.swift
//  Images
//
//  Created by Brent Simmons on 11/26/17.
//  Copyright © 2017 Ranchero Software. All rights reserved.
//

import Foundation
import Account
import RSCore
import RSWeb
import HTMLMetadata
import ActivityLog

extension Notification.Name {

	public static let feedIconDidBecomeAvailable = Notification.Name("FeedIconDidBecomeAvailable") // userInfo key: "feed"
}

@MainActor public final class FeedIconDownloader {

	public static let shared = FeedIconDownloader()

	private let imageDownloader = ImageDownloader.shared
	private var homePagesWithNoIconURL = Set<String>()
	private var cache = [Feed: IconImage]()
	private var cachedURLs = [Feed: String]()
	private var generation = UUID()
	private var waitingForFeedURLs = [String: Set<Feed>]()
	private var feedsWaitingForHTMLMetadata = Set<Feed>()

	init() {
		NotificationCenter.default.addObserver(self, selector: #selector(imageDidBecomeAvailable(_:)), name: .imageDidBecomeAvailable, object: imageDownloader)
		NotificationCenter.default.addObserver(self, selector: #selector(handleFeedSettingDidChange(_:)), name: .feedSettingDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(handleHTMLMetadataAvailable(_:)), name: .htmlMetadataAvailable, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(handleLowMemory(_:)), name: .lowMemory, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(handleAppDidGoToBackground(_:)), name: .appDidGoToBackground, object: nil)
	}

	@objc func handleLowMemory(_ notification: Notification) {
		cache.removeAll()
		cachedURLs.removeAll()
	}

	@objc func handleAppDidGoToBackground(_ notification: Notification) {
		cache.removeAll()
		cachedURLs.removeAll()
	}

	public func icon(for feed: Feed) -> IconImage? {
		// Fast path: fresh in-memory cache hit without allocating metadata arrays.
		if let cachedImage = cache[feed] {
			if let url = cachedURLs[feed] {
				if imageDownloader.isFresh(url) {
					return cachedImage
				}
				cache[feed] = nil
			} else {
				return cachedImage
			}
		}

		let metadata = [feed.url, feed.homePageURL ?? "", feed.iconURL ?? "", feed.faviconURL ?? ""]
		let currentGeneration = generation
		@MainActor func isCurrentMetadata() -> Bool {
			currentGeneration == generation && metadata == [feed.url, feed.homePageURL ?? "", feed.iconURL ?? "", feed.faviconURL ?? ""]
		}

		if Self.shouldSkipDownloadingFeedIcon(feed: feed) {
			return nil
		}

		@MainActor func checkHomePageURL() {
			guard let homePageURL = feed.homePageURL else {
				return
			}
			if homePagesWithNoIconURL.contains(homePageURL) {
				return
			}
			icon(forHomePageURL: homePageURL, feed: feed) { image, iconURL in
				guard isCurrentMetadata() else { return }
				if self.cache[feed] != nil {
					return // already cached
				}
				if let image, let iconURL {
					self.cache[feed] = IconImage(image)
					self.cacheIconURLForFeedURL(iconURL: iconURL, feedURL: feed.url)
					self.postFeedIconDidBecomeAvailableNotification(feed)
				}
			}
		}

		@MainActor func checkFaviconURL() {
			guard let faviconURL = feed.faviconURL else {
				checkHomePageURL()
				return
			}
			icon(forURL: faviconURL, feed: feed) { image, isDefinitive in
				guard isCurrentMetadata() else { return }
				guard self.cache[feed] == nil else { return }
				if let image {
					self.cache[feed] = IconImage(image)
					self.cacheIconURLForFeedURL(iconURL: faviconURL, feedURL: feed.url)
					self.postFeedIconDidBecomeAvailableNotification(feed)
				} else if isDefinitive {
					checkHomePageURL()
				}
			}
		}

		@MainActor func checkFeedIconURL() {
			if let iconURL = feed.iconURL, !Self.shouldIgnoreFeedIconURL(feed) {
				icon(forURL: iconURL, feed: feed) { (image, isDefinitive) in
					Task { @MainActor in
						guard isCurrentMetadata() else {
							return
						}
						if self.cache[feed] != nil {
							return // already cached
						}
						if let image = image {
							self.cache[feed] = IconImage(image)
							self.cacheIconURLForFeedURL(iconURL: iconURL, feedURL: feed.url)
							self.postFeedIconDidBecomeAvailableNotification(feed)
						} else if isDefinitive {
							// The declared icon failed or isn’t an image. A still-downloading
							// icon is no reason to fall back to the home page’s icon.
							// <https://github.com/Ranchero-Software/NetNewsWire/issues/5376>
							checkFaviconURL()
						}
					}
				}
			} else {
				checkFaviconURL()
			}
		}

		// The stored icon URL remembers an icon discovered via the home page. A feed
		// that declares its own icon supersedes it.
		// <https://github.com/Ranchero-Software/NetNewsWire/issues/5376>
		let feedDeclaresIconURL = (feed.iconURL != nil && !Self.shouldIgnoreFeedIconURL(feed)) || feed.faviconURL != nil

		if !feedDeclaresIconURL, let previouslyFoundIconURL = ImageMetadataDatabase.shared.iconURL(forFeedURL: feed.url) {
			icon(forURL: previouslyFoundIconURL, feed: feed) { image, _ in
				guard isCurrentMetadata() else { return }
				if self.cache[feed] != nil {
					return // already cached
				}
				if let image {
					self.cache[feed] = IconImage(image)
					self.postFeedIconDidBecomeAvailableNotification(feed)
				}
			}

			return nil
		}

		checkFeedIconURL()

		return nil
	}

	@objc func imageDidBecomeAvailable(_ note: Notification) {
		guard let url = note.userInfo?["url"] as? String, let feeds = waitingForFeedURLs[url] else {
			return
		}
		// A single image URL may be shared by multiple feeds.
		waitingForFeedURLs[url] = nil
		for feed in feeds {
			_ = icon(for: feed)
		}
	}

	@objc func handleFeedSettingDidChange(_ note: Notification) {
		guard let feed = note.object as? Feed,
			let key = note.userInfo?[Feed.SettingUserInfoKey] as? Feed.SettingKey,
			[.url, .homePageURL, .iconURL, .faviconURL].contains(key) else {
			return
		}
		cache[feed] = nil
		feedsWaitingForHTMLMetadata.remove(feed)
		if let homePageURL = feed.homePageURL {
			homePagesWithNoIconURL.remove(homePageURL)
		}
		ImageMetadataDatabase.shared.invalidateFeedIconURL(forFeedURL: feed.url)
		if let oldURL = note.userInfo?[Feed.SettingOldURLUserInfoKey] as? String {
			ImageMetadataDatabase.shared.invalidateFeedIconURL(forFeedURL: oldURL)
		}
		_ = icon(for: feed)
	}

	@objc func handleHTMLMetadataAvailable(_ note: Notification) {
		guard let url = note.userInfo?[HTMLMetadataUserInfoKey.url] as? String else {
			return
		}
		// A homepage URL may be shared by multiple feeds.
		let feeds = feedsWaitingForHTMLMetadata.filter { $0.homePageURL == url }
		feedsWaitingForHTMLMetadata.subtract(feeds)
		for feed in feeds {
			_ = icon(for: feed)
		}
	}

	/// Returns the in-memory icon for `feed`, refreshing in background only when expired.
	public func cachedIcon(for feed: Feed) -> IconImage? {
		if let cachedImage = cache[feed] {
			if let url = cachedURLs[feed], !imageDownloader.isFresh(url) {
				_ = icon(for: feed)
			}
			return cachedImage
		}
		return icon(for: feed)
	}

	public func clearCache() {
		generation = UUID()
		cache.removeAll()
		cachedURLs.removeAll()
		waitingForFeedURLs.removeAll()
		feedsWaitingForHTMLMetadata.removeAll()
		homePagesWithNoIconURL.removeAll()
	}
}

private extension FeedIconDownloader {

	static let specialCasesToSkip = ["macsparky.com", "xkcd.com", SpecialCase.rachelByTheBayHostName, SpecialCase.openRSSOrgHostName]

	// Substrings matched (case-insensitive) anywhere in the feed URL. A match makes us ignore the
	// feed-specified icon URL and fall back to the homepage icon lookup instead.
	static let feedURLSubstringsToIgnoreFeedIconURL: [String] = ["propublica.org", "clubic.com", "comptoir-hardware.com", "cowcotland", "404media.co", "awfulannouncing.com", "michalzelazny.com"]

	static func shouldIgnoreFeedIconURL(_ feed: Feed) -> Bool {
		SpecialCase.urlStringContainSpecialCase(feed.url, feedURLSubstringsToIgnoreFeedIconURL)
	}

	static func shouldSkipDownloadingFeedIcon(feed: Feed) -> Bool {
		shouldSkipDownloadingFeedIcon(feed.url)
	}

	static func shouldSkipDownloadingFeedIcon(_ urlString: String) -> Bool {
		SpecialCase.urlStringContainSpecialCase(urlString, specialCasesToSkip)
	}

	static func sanitizedIconURL(_ url: String) -> String {
		// WordPress URLs with /wp-content/uploads/ often have query params
		// that specify a small size (32x32). Drop the query params to get a larger image.
		guard url.contains("/wp-content/uploads/") else {
			return url
		}
		guard var components = URLComponents(string: url) else {
			return url
		}
		components.query = nil
		components.fragment = nil
		return components.string ?? url
	}

	func icon(forHomePageURL homePageURL: String, feed: Feed, _ resultBlock: @escaping @MainActor (RSImage?, String?) -> Void) {
		if Self.shouldSkipDownloadingFeedIcon(homePageURL) {
			resultBlock(nil, nil)
			return
		}

		if homePagesWithNoIconURL.contains(homePageURL) {
			resultBlock(nil, nil)
			return
		}

		guard let metadata = HTMLMetadataDownloader.shared.cachedMetadata(for: homePageURL) else {
			feedsWaitingForHTMLMetadata.insert(feed)
			resultBlock(nil, nil)
			return
		}

		if let url = metadata.bestWebsiteIconURL() {
			homePagesWithNoIconURL.remove(homePageURL)
			icon(forURL: url, feed: feed) { image, _ in
				Task { @MainActor in
					resultBlock(image, url)
				}
			}
			return
		}

		homePagesWithNoIconURL.insert(homePageURL)
		resultBlock(nil, nil)
	}

	/// `isDefinitive` is false when the image is still downloading — imageDidBecomeAvailable
	/// re-runs icon(for:) when it arrives.
	func icon(forURL url: String, feed: Feed, _ imageResultBlock: @escaping @MainActor (RSImage?, _ isDefinitive: Bool) -> Void) {

		let url = Self.sanitizedIconURL(url)

		let kind = ActivityKind.downloadFeedImage(feedURL: url)
		let imageData = imageDownloader.image(for: url, activityOwner: .feedImageDownloader, activityKind: kind, activityDetail: feed.nameForDisplay)
		if let imageData, imageDownloader.isFresh(url) {
			cachedURLs[feed] = url
			RSImage.image(with: imageData) { image in
				imageResultBlock(image, true)
			}
			return
		}

		let urlIsUnfetchable = !url.hasPrefix("http://") && !url.hasPrefix("https://")
		if urlIsUnfetchable || ImageMetadataDatabase.shared.recentlyFailed(url: url) {
			imageResultBlock(nil, true)
			return
		}

		waitingForFeedURLs[url, default: Set<Feed>()].insert(feed)
		imageResultBlock(nil, false)
	}

	func postFeedIconDidBecomeAvailableNotification(_ feed: Feed) {

		DispatchQueue.main.async {
			let userInfo: [AnyHashable: Any] = ["feed": feed]
			NotificationCenter.default.post(name: .feedIconDidBecomeAvailable, object: self, userInfo: userInfo)
		}
	}

	func cacheIconURLForFeedURL(iconURL: String, feedURL: String) {
		ImageMetadataDatabase.shared.saveFeedIconURL(feedURL: feedURL, iconURL: iconURL)
	}
}
