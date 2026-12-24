//
//  CacheCleaner.swift
//  NetNewsWire
//
//  Created by Maurice Parker on 11/8/19.
//  Copyright © 2019 Ranchero Software. All rights reserved.
//

import Foundation
import RSCore
import os

struct CacheCleaner {

	static private let logger = Logger(subsystem: Logger.nnwSubsystem, category: "CacheCleaner")

	private static let didPurgeImageCachesForResizingKey = "didPurgeImageCachesForResizing-2026-03-30"

	static func purgeIfNecessary() {

		purgeImageCachesForResizingIfNeeded()

		guard let flushDate = AppDefaults.shared.lastImageCacheFlushDate else {
			AppDefaults.shared.lastImageCacheFlushDate = Date()
			return
		}

		// If the image disk cache hasn't been flushed for 3 days, move aside atomically and delete off the main thread.
		if flushDate.addingTimeInterval(3600 * 24 * 3) < Date() {
			let tempDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
			let itemsToPurge = [
				tempDir.appendingPathComponent("Favicons"),
				tempDir.appendingPathComponent("Images"),
				tempDir.appendingPathComponent("AuthorAvatars"),
				tempDir.appendingPathComponent("FeedURLToIconURLCache.plist"),
				tempDir.appendingPathComponent("HomePageToIconURLCache.plist"),
				tempDir.appendingPathComponent("HomePagesWithNoIconURLCache.plist")
			]
			removeItemsOffMainThread(itemsToPurge, in: tempDir)
			AppDefaults.shared.lastImageCacheFlushDate = Date()
		}
	}
}

private extension CacheCleaner {

	/// Atomically renames cache directories/files aside so new caches can be created immediately
	/// without blocking app launch, then deletes the renamed items on a background utility task.
	static func removeItemsOffMainThread(_ urls: [URL], in cacheDir: URL) {
		let fileManager = FileManager.default
		let stagingDir = cacheDir.appendingPathComponent(".purge-\(UUID().uuidString)", isDirectory: true)
		var stagedURLs = [URL]()

		for itemURL in urls where fileManager.fileExists(atPath: itemURL.path) {
			if stagedURLs.isEmpty {
				try? fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
			}
			let destinationURL = stagingDir.appendingPathComponent(itemURL.lastPathComponent)
			do {
				try fileManager.moveItem(at: itemURL, to: destinationURL)
				stagedURLs.append(destinationURL)
			} catch {
				stagedURLs.append(itemURL)
			}
		}

		guard !stagedURLs.isEmpty else {
			return
		}

		let urlsToDelete = stagedURLs
		Task.detached(priority: .utility) {
			let bgFileManager = FileManager.default
			for url in urlsToDelete {
				try? bgFileManager.removeItem(at: url)
			}
			try? bgFileManager.removeItem(at: stagingDir)
		}
	}

	/// One-time purge of image caches so that oversized cached images
	/// are replaced with properly resized versions on re-download.
	static func purgeImageCachesForResizingIfNeeded() {
		guard !UserDefaults.standard.bool(forKey: didPurgeImageCachesForResizingKey) else {
			return
		}

		let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
		let foldersToRemove = [
			cacheDir.appendingPathComponent("Favicons"),
			cacheDir.appendingPathComponent("Images"),
			cacheDir.appendingPathComponent("AuthorAvatars"),
			cacheDir.appendingPathComponent("FeedIcons")
		]

		removeItemsOffMainThread(foldersToRemove, in: cacheDir)

		UserDefaults.standard.set(true, forKey: didPurgeImageCachesForResizingKey)
	}
}
