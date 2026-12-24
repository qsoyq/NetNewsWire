//
//  Article+Database.swift
//  NetNewsWire
//
//  Created by Brent Simmons on 7/3/17.
//  Copyright © 2017 Ranchero Software. All rights reserved.
//

import Foundation
import RSDatabase
import RSDatabaseObjC
import Articles
import RSParser

struct ArticleRowColumnIndices {
	let articleID: Int32
	let feedID: Int32
	let uniqueID: Int32
	let title: Int32
	let contentHTML: Int32
	let contentText: Int32
	let markdown: Int32
	let url: Int32
	let externalURL: Int32
	let summary: Int32
	let imageURL: Int32
	let datePublished: Int32
	let dateModified: Int32
	let authors: Int32
	let dateArrived: Int32
	let read: Int32
	let starred: Int32

	init(resultSet: FMResultSet) {
		articleID = resultSet.columnIndex(forName: DatabaseKey.articleID)
		feedID = resultSet.columnIndex(forName: DatabaseKey.feedID)
		uniqueID = resultSet.columnIndex(forName: DatabaseKey.uniqueID)
		title = resultSet.columnIndex(forName: DatabaseKey.title)
		contentHTML = resultSet.columnIndex(forName: DatabaseKey.contentHTML)
		contentText = resultSet.columnIndex(forName: DatabaseKey.contentText)
		markdown = resultSet.columnIndex(forName: DatabaseKey.markdown)
		url = resultSet.columnIndex(forName: DatabaseKey.url)
		externalURL = resultSet.columnIndex(forName: DatabaseKey.externalURL)
		summary = resultSet.columnIndex(forName: DatabaseKey.summary)
		imageURL = resultSet.columnIndex(forName: DatabaseKey.imageURL)
		datePublished = resultSet.columnIndex(forName: DatabaseKey.datePublished)
		dateModified = resultSet.columnIndex(forName: DatabaseKey.dateModified)
		authors = resultSet.columnIndex(forName: DatabaseKey.authors)
		dateArrived = resultSet.columnIndex(forName: DatabaseKey.dateArrived)
		read = resultSet.columnIndex(forName: DatabaseKey.read)
		starred = resultSet.columnIndex(forName: DatabaseKey.starred)
	}
}

extension Article {

	convenience init?(accountID: String, row: FMResultSet, status: ArticleStatus) {
		var authorsCache = [String: Set<Author>]()
		let decoder = JSONDecoder()
		self.init(accountID: accountID, row: row, status: status, columns: ArticleRowColumnIndices(resultSet: row), decoder: decoder, authorsJSONCache: &authorsCache)
	}

	convenience init?(accountID: String, row: FMResultSet, status: ArticleStatus, columns: ArticleRowColumnIndices, decoder: JSONDecoder, authorsJSONCache: inout [String: Set<Author>]) {
		guard columns.articleID >= 0, let articleID = row.swiftString(forColumnIndex: columns.articleID) else {
			assertionFailure("Expected articleID.")
			return nil
		}
		guard columns.feedID >= 0, let feedID = row.swiftString(forColumnIndex: columns.feedID) else {
			assertionFailure("Expected feedID.")
			return nil
		}
		guard columns.uniqueID >= 0, let uniqueID = row.swiftString(forColumnIndex: columns.uniqueID) else {
			assertionFailure("Expected uniqueID.")
			return nil
		}

		let title = columns.title >= 0 ? row.swiftString(forColumnIndex: columns.title) : nil
		let contentHTML = columns.contentHTML >= 0 ? row.swiftString(forColumnIndex: columns.contentHTML) : nil
		let contentText = columns.contentText >= 0 ? row.swiftString(forColumnIndex: columns.contentText) : nil
		let markdown = columns.markdown >= 0 ? row.swiftString(forColumnIndex: columns.markdown) : nil
		let url = columns.url >= 0 ? row.swiftString(forColumnIndex: columns.url) : nil
		let externalURL = columns.externalURL >= 0 ? row.swiftString(forColumnIndex: columns.externalURL) : nil
		let summary = columns.summary >= 0 ? row.swiftString(forColumnIndex: columns.summary) : nil
		let imageURL = columns.imageURL >= 0 ? row.swiftString(forColumnIndex: columns.imageURL) : nil
		let datePublished = columns.datePublished >= 0 ? row.date(forColumnIndex: columns.datePublished) : nil
		let dateModified = columns.dateModified >= 0 ? row.date(forColumnIndex: columns.dateModified) : nil
		let authors = Self.authorsFromRow(row, columnIndex: columns.authors, decoder: decoder, cache: &authorsJSONCache)

		self.init(accountID: accountID, articleID: articleID, feedID: feedID, uniqueID: uniqueID, title: title, contentHTML: contentHTML, contentText: contentText, markdown: markdown, url: url, externalURL: externalURL, summary: summary, imageURL: imageURL, datePublished: datePublished, dateModified: dateModified, authors: authors, status: status)
	}

	private static func authorsFromRow(_ row: FMResultSet, columnIndex: Int32, decoder: JSONDecoder, cache: inout [String: Set<Author>]) -> Set<Author>? {
		guard columnIndex >= 0, let json = row.swiftString(forColumnIndex: columnIndex), !json.isEmpty else {
			return nil
		}
		if let cached = cache[json] {
			return cached
		}
		guard let data = json.data(using: .utf8) else {
			return nil
		}
		do {
			let decoded = try decoder.decode([Author].self, from: data)
			let authors = AuthorCache.shared.add(Set(decoded))
			cache[json] = authors
			return authors
		} catch {
			assertionFailure("JSON representation of Author array could not be decoded, error: \(error)")
			return nil
		}
	}

	convenience init(parsedItem: ParsedItem, maximumDateAllowed: Date, accountID: String, feedID: String, status: ArticleStatus) {
		let authors = Author.authorsWithParsedAuthors(parsedItem.authors)

		// Deal with future datePublished and dateModified dates.
		var datePublished = parsedItem.datePublished
		if datePublished == nil {
			datePublished = parsedItem.dateModified
		}
		if datePublished != nil, datePublished! > maximumDateAllowed {
			datePublished = nil
		}

		var dateModified = parsedItem.dateModified
		if dateModified != nil, dateModified! > maximumDateAllowed {
			dateModified = nil
		}

		self.init(accountID: accountID, articleID: parsedItem.syncServiceID, feedID: feedID, uniqueID: parsedItem.uniqueID, title: parsedItem.title, contentHTML: parsedItem.contentHTML, contentText: parsedItem.contentText, markdown: parsedItem.markdown, url: parsedItem.url, externalURL: parsedItem.externalURL, summary: parsedItem.summary, imageURL: parsedItem.imageURL, datePublished: datePublished, dateModified: dateModified, authors: authors, status: status)
	}

	private func addPossibleStringChangeWithKeyPath(_ comparisonKeyPath: KeyPath<Article, String?>, _ otherArticle: Article, _ key: String, _ dictionary: inout DatabaseDictionary) {
		if self[keyPath: comparisonKeyPath] != otherArticle[keyPath: comparisonKeyPath] {
			if let value = self[keyPath: comparisonKeyPath] {
				dictionary[key] = value
			} else {
				dictionary[key] = NSNull()
			}
		}
	}

	func changesFrom(_ existingArticle: Article) -> DatabaseDictionary? {
		if self == existingArticle {
			return nil
		}

		var d = DatabaseDictionary()
		if uniqueID != existingArticle.uniqueID {
			d[DatabaseKey.uniqueID] = uniqueID
		}

		addPossibleStringChangeWithKeyPath(\Article.title, existingArticle, DatabaseKey.title, &d)
		addPossibleStringChangeWithKeyPath(\Article.contentHTML, existingArticle, DatabaseKey.contentHTML, &d)
		addPossibleStringChangeWithKeyPath(\Article.contentText, existingArticle, DatabaseKey.contentText, &d)
		addPossibleStringChangeWithKeyPath(\Article.markdown, existingArticle, DatabaseKey.markdown, &d)
		addPossibleStringChangeWithKeyPath(\Article.rawLink, existingArticle, DatabaseKey.url, &d)
		addPossibleStringChangeWithKeyPath(\Article.rawExternalLink, existingArticle, DatabaseKey.externalURL, &d)
		addPossibleStringChangeWithKeyPath(\Article.summary, existingArticle, DatabaseKey.summary, &d)
		addPossibleStringChangeWithKeyPath(\Article.rawImageLink, existingArticle, DatabaseKey.imageURL, &d)

		if authors != existingArticle.authors {
			if let authors, !authors.isEmpty, let json = authors.json() {
				d[DatabaseKey.authors] = json
			} else {
				d[DatabaseKey.authors] = ""
			}
		}

		// If updated versions of dates are nil, and we have existing dates, keep the existing dates.
		// This is data that’s good to have, and it’s likely that a feed removing dates is doing so in error.
		if datePublished != existingArticle.datePublished {
			if let updatedDatePublished = datePublished {
				d[DatabaseKey.datePublished] = updatedDatePublished
			}
		}
		if dateModified != existingArticle.dateModified {
			if let updatedDateModified = dateModified {
				d[DatabaseKey.dateModified] = updatedDateModified
			}
		}

		return d.count < 1 ? nil : d
	}

//	static func articlesWithParsedItems(_ parsedItems: Set<ParsedItem>, _ accountID: String, _ feedID: String, _ statusesDictionary: [String: ArticleStatus]) -> Set<Article> {
//		let maximumDateAllowed = Date().addingTimeInterval(60 * 60 * 24) // Allow dates up to about 24 hours ahead of now
//		return Set(parsedItems.map{ Article(parsedItem: $0, maximumDateAllowed: maximumDateAllowed, accountID: accountID, feedID: feedID, status: statusesDictionary[$0.articleID]!) })
//	}

	private static func _maximumDateAllowed() -> Date {
		return Date().addingTimeInterval(60 * 60 * 24) // Allow dates up to about 24 hours ahead of now
	}

	static func articlesWithFeedIDsAndItems(_ feedIDsAndItems: [String: Set<ParsedItem>], _ accountID: String, _ statusesDictionary: [String: ArticleStatus]) -> Set<Article> {
		let maximumDateAllowed = _maximumDateAllowed()
		var feedArticles = Set<Article>()
		for (feedID, parsedItems) in feedIDsAndItems {
			for parsedItem in parsedItems {
				let status = statusesDictionary[parsedItem.articleID]!
				let article = Article(parsedItem: parsedItem, maximumDateAllowed: maximumDateAllowed, accountID: accountID, feedID: feedID, status: status)
				feedArticles.insert(article)
			}
		}
		return feedArticles
	}

	static func articlesWithParsedItems(_ parsedItems: Set<ParsedItem>, _ feedID: String, _ accountID: String, _ statusesDictionary: [String: ArticleStatus]) -> Set<Article> {
		let maximumDateAllowed = _maximumDateAllowed()
		return Set(parsedItems.map { Article(parsedItem: $0, maximumDateAllowed: maximumDateAllowed, accountID: accountID, feedID: feedID, status: statusesDictionary[$0.articleID]!) })
	}
}

extension Article {

	func databaseDictionary() -> DatabaseDictionary {
		var d = DatabaseDictionary()

		d[DatabaseKey.articleID] = articleID
		d[DatabaseKey.feedID] = feedID
		d[DatabaseKey.uniqueID] = uniqueID

		if let title = title {
			d[DatabaseKey.title] = title
		}
		if let contentHTML = contentHTML {
			d[DatabaseKey.contentHTML] = contentHTML
		}
		if let contentText = contentText {
			d[DatabaseKey.contentText] = contentText
		}
		if let markdown = markdown {
			d[DatabaseKey.markdown] = markdown
		}
		if let rawLink = rawLink {
			d[DatabaseKey.url] = rawLink
		}
		if let rawExternalLink = rawExternalLink {
			d[DatabaseKey.externalURL] = rawExternalLink
		}
		if let summary = summary {
			d[DatabaseKey.summary] = summary
		}
		if let rawImageLink = rawImageLink {
			d[DatabaseKey.imageURL] = rawImageLink
		}
		if let datePublished = datePublished {
			d[DatabaseKey.datePublished] = datePublished
		}
		if let dateModified = dateModified {
			d[DatabaseKey.dateModified] = dateModified
		}
		if let authors, !authors.isEmpty, let json = authors.json() {
			d[DatabaseKey.authors] = json
		}
		return d
	}
}

extension Set where Element == Article {

	func dictionary() -> [String: Article] {
		var d = [String: Article]()
		for article in self {
			d[article.articleID] = article
		}
		return d
	}

	func databaseDictionaries() -> [DatabaseDictionary] {
		return self.map { $0.databaseDictionary() }
	}
}
