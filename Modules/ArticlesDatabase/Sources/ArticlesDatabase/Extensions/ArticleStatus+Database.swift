//
//  ArticleStatus+Database.swift
//  NetNewsWire
//
//  Created by Brent Simmons on 7/3/17.
//  Copyright © 2017 Ranchero Software. All rights reserved.
//

import Foundation
import RSDatabase
import RSDatabaseObjC
import Articles

extension ArticleStatus {

	convenience init(articleID: String, dateArrived: Date, row: FMResultSet) {
		let read = row.bool(forColumn: DatabaseKey.read)
		let starred = row.bool(forColumn: DatabaseKey.starred)

		self.init(articleID: articleID, read: read, starred: starred, dateArrived: dateArrived)
	}

	convenience init(articleID: String, dateArrived: Date, row: FMResultSet, readIndex: Int32, starredIndex: Int32) {
		let read = readIndex >= 0 ? row.bool(forColumnIndex: readIndex) : false
		let starred = starredIndex >= 0 ? row.bool(forColumnIndex: starredIndex) : false

		self.init(articleID: articleID, read: read, starred: starred, dateArrived: dateArrived)
	}

	func databaseDictionary() -> DatabaseDictionary {
		return [DatabaseKey.articleID: articleID, DatabaseKey.read: read, DatabaseKey.starred: starred, DatabaseKey.dateArrived: dateArrived]
	}
}
