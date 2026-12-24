//
//  ArticleIconSchemeHandler.swift
//  NetNewsWire-iOS
//
//  Created by Maurice Parker on 1/27/20.
//  Copyright © 2020 Ranchero Software. All rights reserved.
//

import Foundation
import UIKit
import WebKit
import Articles
import RSCore

@MainActor final class ArticleIconSchemeHandler: NSObject, WKURLSchemeHandler {
	weak var coordinator: SceneCoordinator?

	private struct CacheKey: Hashable {
		let iconID: ObjectIdentifier
		let userInterfaceStyle: Int
	}

	private static var pngCache = [CacheKey: Data]()
	private static let maxCachedIcons = 128
	private static var observersInstalled = false

	private static func installObserversIfNeeded() {
		guard !observersInstalled else {
			return
		}
		observersInstalled = true
		NotificationCenter.default.addObserver(forName: .lowMemory, object: nil, queue: .main) { _ in
			Task { @MainActor in
				pngCache.removeAll()
			}
		}
		NotificationCenter.default.addObserver(forName: .appDidGoToBackground, object: nil, queue: .main) { _ in
			Task { @MainActor in
				pngCache.removeAll()
			}
		}
	}

	init(coordinator: SceneCoordinator) {
		self.coordinator = coordinator
		super.init()
		Self.installObserversIfNeeded()
	}

	func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {

		guard let url = urlSchemeTask.request.url, let coordinator = coordinator else {
			urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
			return
		}

		guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
			urlSchemeTask.didFailWithError(URLError(.badURL))
			return
		}
		let articleID = components.path
		guard let iconImage = coordinator.articleFor(articleID)?.iconImage() else {
			urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
			return
		}

		let styleRawValue = webView.traitCollection.userInterfaceStyle.rawValue
		let cacheKey = CacheKey(iconID: ObjectIdentifier(iconImage), userInterfaceStyle: styleRawValue)
		let data: Data
		if let cached = Self.pngCache[cacheKey] {
			data = cached
		} else {
			let iconView = IconView(frame: CGRect(x: 0, y: 0, width: 48, height: 48))
			iconView.iconImage = iconImage
			let renderedImage = iconView.asImage()

			guard let encoded = renderedImage.dataRepresentation() else {
				urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
				return
			}
			if Self.pngCache.count >= Self.maxCachedIcons {
				Self.pngCache.removeAll(keepingCapacity: true)
			}
			Self.pngCache[cacheKey] = encoded
			data = encoded
		}

		let headerFields = [
			"Content-Type": "image/png",
			"Cache-Control": "no-cache"
		]
		if let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headerFields) {
			urlSchemeTask.didReceive(response)
			urlSchemeTask.didReceive(data)
			urlSchemeTask.didFinish()
		}
	}

	func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
		// start() finishes synchronously; calling didFailWithError here violates WKURLSchemeTask lifecycle.
	}
}
