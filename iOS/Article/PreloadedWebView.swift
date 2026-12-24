//
//  PreloadedWebView.swift
//  NetNewsWire-iOS
//
//  Created by Maurice Parker on 2/25/20.
//  Copyright © 2020 Ranchero Software. All rights reserved.
//

import Foundation
import WebKit

final class PreloadedWebView: WKWebView {

	private var isReady: Bool = false
	private var readyCompletion: (() -> Void)?
	private var fullscreenStateObservation: NSKeyValueObservation?

	init(articleIconSchemeHandler: ArticleIconSchemeHandler, skipBlankPreload: Bool = false) {
		let configuration = WebViewConfiguration.configuration(with: articleIconSchemeHandler)
		super.init(frame: .zero, configuration: configuration)
		// Avoid white flash in dark mode without forcing a blocking blank.html roundtrip on cold open.
		isOpaque = false
		backgroundColor = .clear
		scrollView.backgroundColor = .clear
		if skipBlankPreload {
			isReady = true
		}
		fullscreenStateObservation = observe(\.fullscreenState, options: []) { [weak self] _, _ in
			Task { @MainActor in
				guard let self else {
					return
				}
				WebViewFullscreenKeeper.shared.updateRetention(for: self)
			}
		}
	}

	required init?(coder: NSCoder) {
		super.init(coder: coder)

	}

	func preload() {
		isReady = false
		navigationDelegate = self
		loadFileURL(ArticleRenderer.blank.url, allowingReadAccessTo: ArticleRenderer.blank.baseURL)
	}

	func ready(completion: @escaping () -> Void) {
		if isReady {
			completeRequest(completion: completion)
		} else {
			readyCompletion = completion
		}
	}
}

// MARK: WKNavigationDelegate

extension PreloadedWebView: WKNavigationDelegate {

	func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
		finishPreload()
	}

	func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
		finishPreload()
	}

	func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
		finishPreload()
	}

	func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
		finishPreload()
	}
}

// MARK: Private

private extension PreloadedWebView {

	func finishPreload() {
		isReady = true
		if let completion = readyCompletion {
			readyCompletion = nil
			completeRequest(completion: completion)
		}
	}

	func completeRequest(completion: @escaping () -> Void) {
		isReady = false
		navigationDelegate = nil
		completion()
	}
}
