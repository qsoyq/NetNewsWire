//
//  WebViewProvider.swift
//  NetNewsWire-iOS
//
//  Created by Maurice Parker on 9/21/19.
//  Copyright © 2019 Ranchero Software. All rights reserved.
//

import Foundation
import UIKit
import RSCore
import WebKit

/// Keep a lean pool of warm WebViews so switching articles stays instantaneous
/// without holding excessive WebContent processes in memory or stalling foreground resume.
@MainActor final class WebViewProvider: NSObject {
	private let articleIconSchemeHandler: ArticleIconSchemeHandler
	private var queue = [PreloadedWebView]()
	private var isReplenishScheduled = false
	private var minimumQueueDepth: Int {
		UIDevice.current.userInterfaceIdiom == .phone ? 1 : 2
	}

	init(coordinator: SceneCoordinator) {
		articleIconSchemeHandler = ArticleIconSchemeHandler(coordinator: coordinator)
		super.init()
		NotificationCenter.default.addObserver(self, selector: #selector(handleDidEnterBackground(_:)), name: UIApplication.didEnterBackgroundNotification, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(handleLowMemory(_:)), name: .lowMemory, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(handleWillEnterForeground(_:)), name: UIApplication.willEnterForegroundNotification, object: nil)
	}

	func replenishQueueIfNeeded() {
		scheduleReplenish(delay: 0.05)
	}

	@objc func handleDidEnterBackground(_ note: Notification) {
		flushQueue()
	}

	@objc func handleLowMemory(_ note: Notification) {
		flushQueue()
	}

	// Pooled web views can lose their content process while the app is in the
	// background. Discard any leftovers and warm lazily after foregrounding settles
	// instead of synchronously allocating multiple WKWebViews on resume.
	@objc func handleWillEnterForeground(_ note: Notification) {
		queue.removeAll()
		scheduleReplenish(delay: 0.25)
	}

	private func flushQueue() {
		queue.removeAll()
		WebViewConfiguration.resetEphemeralWebsiteDataStore()
	}

	private func scheduleReplenish(delay: TimeInterval) {
		guard !isReplenishScheduled, queue.count < minimumQueueDepth else {
			return
		}
		guard UIApplication.shared.applicationState != .background else {
			return
		}
		isReplenishScheduled = true
		DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
			guard let self else {
				return
			}
			self.isReplenishScheduled = false
			guard UIApplication.shared.applicationState != .background,
				  self.queue.count < self.minimumQueueDepth else {
				return
			}
			let webView = PreloadedWebView(articleIconSchemeHandler: self.articleIconSchemeHandler)
			webView.preload()
			self.queue.append(webView)
			if self.queue.count < self.minimumQueueDepth {
				self.scheduleReplenish(delay: 0.15)
			}
		}
	}

	func dequeueWebView(completion: @escaping (PreloadedWebView) -> Void) {
		let webView: PreloadedWebView
		if let pooled = queue.popLast() {
			webView = pooled
		} else {
			// Cold open / immediate notification jump: return an immediately-ready view
			// without wasting a blank.html navigation roundtrip or stalling to fill the pool first.
			webView = PreloadedWebView(articleIconSchemeHandler: articleIconSchemeHandler, skipBlankPreload: true)
		}
		completion(webView)
		scheduleReplenish(delay: 0.2)
	}
}
