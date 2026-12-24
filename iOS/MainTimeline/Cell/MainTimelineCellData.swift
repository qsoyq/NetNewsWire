//
//  MainTimelineCellData.swift
//  NetNewsWire
//
//  Created by Brent Simmons on 2/6/16.
//  Copyright © 2016 Ranchero Software, LLC. All rights reserved.
//

import UIKit
import Articles
import Images

@MainActor struct MainTimelineCellData {

	private static let noText = NSLocalizedString("(No Text)", comment: "No Text")

	let accountID: String
	let articleID: String
	let title: String
	let attributedTitle: NSAttributedString
	let summary: String
	let dateString: String
	let feedName: String
	let byline: String
	let showFeedName: ShowFeedName
	let iconImage: IconImage? // feed icon, user avatar, or favicon
	let showIcon: Bool // Make space even when icon is nil
	let read: Bool
	let starred: Bool
	let numberOfLines: Int
	let iconSize: IconSize

	func isSameContent(as other: MainTimelineCellData) -> Bool {
		accountID == other.accountID &&
		articleID == other.articleID &&
		read == other.read &&
		starred == other.starred &&
		numberOfLines == other.numberOfLines &&
		iconSize == other.iconSize &&
		showIcon == other.showIcon &&
		showFeedName == other.showFeedName &&
		iconImage === other.iconImage &&
		title == other.title &&
		summary == other.summary &&
		dateString == other.dateString &&
		feedName == other.feedName &&
		byline == other.byline
	}

	init(article: Article, showFeedName: ShowFeedName, feedName: String?, byline: String?, iconImage: IconImage?, showIcon: Bool, numberOfLines: Int, iconSize: IconSize) {

		self.accountID = article.accountID
		self.articleID = article.articleID
		self.title = ArticleStringFormatter.shared.truncatedTitle(article)
		// Fast path: 95%+ of titles contain no HTML markup or entities, avoiding double sanitization + HTML parser overhead.
		if let rawTitle = article.title, !rawTitle.isEmpty,
		   !rawTitle.utf8.contains(UInt8(ascii: "<")),
		   !rawTitle.utf8.contains(UInt8(ascii: "&")) {
			self.attributedTitle = NSAttributedString(string: self.title)
		} else {
			self.attributedTitle = ArticleStringFormatter.shared.attributedTruncatedTitle(article)
		}

		let truncatedSummary = ArticleStringFormatter.shared.truncatedSummary(article)
		if self.title.isEmpty && truncatedSummary.isEmpty {
			self.summary = Self.noText
		} else {
			self.summary = truncatedSummary
		}

		self.dateString = ArticleStringFormatter.shared.dateString(article.logicalDatePublished)

		if let feedName = feedName {
			self.feedName = ArticleStringFormatter.shared.truncatedFeedName(feedName)
		} else {
			self.feedName = ""
		}

		if let byline = byline {
			self.byline = byline
		} else {
			self.byline = ""
		}

		self.showFeedName = showFeedName

		self.showIcon = showIcon
		self.iconImage = iconImage

		self.read = article.status.read
		self.starred = article.status.starred
		self.numberOfLines = numberOfLines
		self.iconSize = iconSize

	}

	init() { // Empty
		self.accountID = ""
		self.articleID = ""
		self.title = ""
		self.attributedTitle = NSAttributedString()
		self.summary = ""
		self.dateString = ""
		self.feedName = ""
		self.byline = ""
		self.showFeedName = .none
		self.showIcon = false
		self.iconImage = nil
		self.read = true
		self.starred = false
		self.numberOfLines = 0
		self.iconSize = .medium
	}

}
