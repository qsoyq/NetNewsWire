//
//  WebViewConfiguration.swift
//  NetNewsWire
//
//  Created by Brent Simmons on 1/15/25.
//  Copyright © 2025 Ranchero Software. All rights reserved.
//

import Foundation
import RSCore
import os
import WebKit
import RSWeb
import Articles

@MainActor final class WebViewConfiguration {

	private static let logger = Logger(subsystem: Logger.nnwSubsystem, category: "WebViewConfiguration")

	private static var contentBlockingRuleList: WKContentRuleList?
	private static var configuredContentControllers = NSHashTable<WKUserContentController>.weakObjects()
	private static let applicationNameForUserAgent = "NetNewsWire"
	private static let cachedUserAgentKey = "CachedBrowserUserAgentValue"
	private static let cachedUserAgentVersionKey = "CachedBrowserUserAgentVersion"
	private static let contentBlockingRulesIdentifierPrefix = "ContentBlockingRules-v1-"

	// Shared ephemeral data store so article web views reuse ephemeral HTTP/image caches
	// instead of multiplying per-WebView network/cache memory. Cleared on lowMemory/background.
	private(set) static var sharedEphemeralWebsiteDataStore = WKWebsiteDataStore.nonPersistent()

	// Keeps the web view alive while resolveBrowserUserAgent() waits for its answer.
	private static var userAgentWebView: WKWebView?

	static func resetEphemeralWebsiteDataStore() {
		sharedEphemeralWebsiteDataStore = WKWebsiteDataStore.nonPersistent()
	}

	static func configuration(with urlSchemeHandler: WKURLSchemeHandler) -> WKWebViewConfiguration {
		assert(Thread.isMainThread)

		let configuration = WKWebViewConfiguration()

		// Ephemeral store so feed content can't persist cookies/localStorage across launches,
		// while sharing one ephemeral store across article views to avoid duplicating caches.
		configuration.websiteDataStore = sharedEphemeralWebsiteDataStore

		configuration.preferences = preferences
		configuration.mediaTypesRequiringUserActionForPlayback = .all
		configuration.setURLSchemeHandler(urlSchemeHandler, forURLScheme: ArticleRenderer.imageIconScheme)
		configuration.setURLSchemeHandler(VideoCacheSchemeHandler.shared, forURLScheme: VideoCacheSchemeHandler.scheme)
		configuration.userContentController = userContentController

		// Present article content as NetNewsWire on top of WebKit's default browser UA, rather than a non-browser string.
		// <https://github.com/Ranchero-Software/NetNewsWire/issues/4453>
		configuration.applicationNameForUserAgent = applicationNameForUserAgent

#if os(iOS)
		configuration.allowsInlineMediaPlayback = true
		configuration.allowsPictureInPictureMediaPlayback = true
#endif

		return configuration
	}

#if os(iOS)
	static var articlePageDirection: String {
		AppDefaults.shared.lockArticlePageDirection ? "ltr" : "auto"
	}

	static func configureArticlePageDirection(_ webView: WKWebView) async throws {
		_ = try await webView.callAsyncJavaScript("""
		const scrollY = window.scrollY;
		document.documentElement.dir = direction;
		window.scrollTo(0, scrollY);
		""", arguments: ["direction": articlePageDirection], in: nil, contentWorld: .defaultClient)
	}
#endif

	/// Whether the article view should run content JavaScript for this article.
	/// Called from the navigation delegate on every navigation, so a change to the user setting takes effect on the next load.
	static func allowsContentJavaScript(for article: Article?) -> Bool {
		guard AppDefaults.shared.isArticleContentJavascriptEnabled else {
			return false
		}
		guard let article else {
			return true
		}
		return !ArticleRenderingSpecialCases.shouldDisableJavaScript(for: article)
	}

	/// Add content blocking rules to a web view. Call before loading article content.
	static func addContentBlockingRules(to webView: WKWebView) {
		guard let contentBlockingRuleList else {
			return
		}
		let contentController = webView.configuration.userContentController
		if !configuredContentControllers.contains(contentController) {
			contentController.add(contentBlockingRuleList)
			configuredContentControllers.add(contentController)
		}
	}

	/// Ask WebKit for the article web view's user agent and use it for favicon
	/// and homepage-HTML downloads, so the two match. Call early at app startup.
	/// Cached across launches per OS + app version so cold start avoids spinning up
	/// a throwaway WKWebView and WebKit XPC processes before the first frame.
	static func resolveBrowserUserAgent() {
		let versionSignature = currentUserAgentVersionSignature()
		let defaults = UserDefaults.standard
		if defaults.string(forKey: cachedUserAgentVersionKey) == versionSignature,
		   let cached = defaults.string(forKey: cachedUserAgentKey),
		   cached.hasPrefix("Mozilla/") {
			UserAgent.browserUserAgent = cached
			return
		}

		// Defer throwaway WebView creation slightly so cold launch renders its first frame immediately.
		DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
			let configuration = WKWebViewConfiguration()
			configuration.websiteDataStore = .nonPersistent()
			configuration.applicationNameForUserAgent = applicationNameForUserAgent
			let webView = WKWebView(frame: .zero, configuration: configuration)
			userAgentWebView = webView

			webView.evaluateJavaScript("navigator.userAgent") { result, _ in
				if let userAgent = result as? String, userAgent.hasPrefix("Mozilla/") {
					UserAgent.browserUserAgent = userAgent
					UserDefaults.standard.set(userAgent, forKey: cachedUserAgentKey)
					UserDefaults.standard.set(versionSignature, forKey: cachedUserAgentVersionKey)
				}
				userAgentWebView = nil
			}
		}
	}

	private static func currentUserAgentVersionSignature() -> String {
		let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
		let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
		let appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
		return "\(osVersion)|\(appVersion)|\(appBuild)|\(applicationNameForUserAgent)"
	}

	/// Compile content blocking rules. Call early at app startup.
	/// Looks up already-compiled rules by bundle hash first to avoid recompiling on every launch.
	static func compileContentBlockingRules() async {
		guard let url = Bundle.main.url(forResource: "ContentRules", withExtension: "json") else {
			logger.warning("WebViewConfiguration: ContentRules.json not found in bundle")
			return
		}

		let prefix = contentBlockingRulesIdentifierPrefix
		let fileDataAndID: (String, String)? = await Task.detached(priority: .utility) {
			guard let data = try? Data(contentsOf: url),
				  let json = String(data: data, encoding: .utf8) else {
				return nil
			}
			let digest = data.md5String ?? String(data.count)
			return (json, "\(prefix)\(digest)")
		}.value

		guard let (rulesJSON, identifier) = fileDataAndID else {
			logger.error("WebViewConfiguration: Failed to read ContentRules.json")
			return
		}

		let startTime = CFAbsoluteTimeGetCurrent()
		if let existingRuleList = try? await WKContentRuleListStore.default().contentRuleList(forIdentifier: identifier) {
			contentBlockingRuleList = existingRuleList
			let elapsed = CFAbsoluteTimeGetCurrent() - startTime
			logger.info("WebViewConfiguration: Loaded cached content blocking rules in \(elapsed, format: .fixed(precision: 4))s")
			return
		}

		do {
			let ruleList = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rulesJSON)
			let elapsed = CFAbsoluteTimeGetCurrent() - startTime
			if let ruleList {
				contentBlockingRuleList = ruleList
				logger.info("WebViewConfiguration: Compiled content blocking rules in \(elapsed, format: .fixed(precision: 4))s")
			}
		} catch {
			let elapsed = CFAbsoluteTimeGetCurrent() - startTime
			logger.error("WebViewConfiguration: Failed to compile content blocking rules in \(elapsed, format: .fixed(precision: 4))s")
		}
	}
}

private extension WebViewConfiguration {

	static var preferences: WKPreferences {
		let preferences = WKPreferences()
		preferences.javaScriptCanOpenWindowsAutomatically = false
		preferences.minimumFontSize = 12
		preferences.isElementFullscreenEnabled = true

		return preferences
	}

	static var userContentController: WKUserContentController {
		let userContentController = WKUserContentController()
		for script in articleScripts {
			userContentController.addUserScript(script)
		}
		if let contentBlockingRuleList {
			userContentController.add(contentBlockingRuleList)
		}
		return userContentController
	}

	static let articleScripts: [WKUserScript] = {
#if os(iOS)
		let filenames = ["main", "main_ios", "newsfoot"]
#else
		let filenames = ["main", "main_mac", "newsfoot"]
#endif

		var scripts = filenames.map { filename in
			let scriptURL = Bundle.main.url(forResource: filename, withExtension: ".js")!
			let scriptSource = try! String(contentsOf: scriptURL, encoding: .utf8)
			return WKUserScript(source: scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true)
		}
		if let disclosureScript = ArticleDisclosureController.userScript {
			scripts.append(disclosureScript)
		}
		if let translationScript = ArticleTranslationController.userScript {
			scripts.append(translationScript)
		}

#if os(iOS)
		scripts.insert(feedInfoLabelScript, at: 0)
		if let thumbnailsScript = ArticleMediaThumbnails.userScript {
			scripts.append(thumbnailsScript)
		}
		if let previewScript = VideoPreviewController.userScript {
			scripts.append(previewScript)
		}
#endif
		return scripts
	}()

#if os(iOS)
	// main_ios.js uses nnwGetFeedInfoLabel as the feed icon's accessibility label.
	// The label is passed in from here because localized strings can't live in a static .js file.
	// JSON encoding escapes the translation so it's a valid JavaScript string literal.
	static let feedInfoLabelScript: WKUserScript = {
		let label = NSLocalizedString("Get Feed Info", comment: "Get Feed Info")
		let json = String(data: try! JSONSerialization.data(withJSONObject: label, options: .fragmentsAllowed), encoding: .utf8)!
		return WKUserScript(source: "const nnwGetFeedInfoLabel = \(json);", injectionTime: .atDocumentStart, forMainFrameOnly: true)
	}()
#endif
}
