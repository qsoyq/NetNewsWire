import Foundation
@preconcurrency import WebKit
import RSCore
#if os(iOS)
import UIKit
#endif

/// Collect the same DOM units as the reader without running feed scripts or downloading media.
@MainActor final class ArticleTranslationDocument: NSObject, WKNavigationDelegate {
	private static let resourceRules = Task { @MainActor in
		try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "ArticleTranslationPrefetch", encodedContentRuleList: #"[{"trigger":{"url-filter":".*","resource-type":["image","media","raw","script"]},"action":{"type":"block"}}]"#)
	}

	/// Reusable offscreen WKWebView pool (depth 1) so prefetching doesn't spawn a fresh WebContent process per article.
	private static var pooledWebView: WKWebView?
	private static var observersInstalled = false

	private static func installMemoryObserversIfNeeded() {
		guard !observersInstalled else {
			return
		}
		observersInstalled = true
		NotificationCenter.default.addObserver(forName: .lowMemory, object: nil, queue: .main) { _ in
			Task { @MainActor in
				releaseSharedWebView()
			}
		}
		NotificationCenter.default.addObserver(forName: .appDidGoToBackground, object: nil, queue: .main) { _ in
			Task { @MainActor in
				releaseSharedWebView()
			}
		}
	}

	static func releaseSharedWebView() {
		if let webView = pooledWebView {
			webView.stopLoading()
			webView.navigationDelegate = nil
			pooledWebView = nil
		}
	}

	private static func checkoutWebView(size: CGSize) async throws -> WKWebView {
		installMemoryObserversIfNeeded()
		if let existing = pooledWebView {
			pooledWebView = nil
			existing.frame = CGRect(origin: .zero, size: size)
			return existing
		}
		let configuration = WKWebViewConfiguration()
		configuration.websiteDataStore = WebViewConfiguration.sharedEphemeralWebsiteDataStore
		configuration.defaultWebpagePreferences.allowsContentJavaScript = false
		configuration.mediaTypesRequiringUserActionForPlayback = .all
		guard let script = ArticleTranslationController.userScript else {
			throw ArticleTranslationError.invalidResponse
		}
		configuration.userContentController.addUserScript(script)
		if let disclosureScript = ArticleDisclosureController.userScript {
			configuration.userContentController.addUserScript(disclosureScript)
		}
		if let rules = try await Self.resourceRules.value {
			configuration.userContentController.add(rules)
		}
		try Task.checkCancellation()
		let webView = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: configuration)
		WebViewConfiguration.addContentBlockingRules(to: webView)
		return webView
	}

	private static func returnWebView(_ webView: WKWebView, reusable: Bool) {
		webView.stopLoading()
		webView.navigationDelegate = nil
		guard reusable, pooledWebView == nil else {
			return
		}
		webView.loadHTMLString("", baseURL: nil)
		pooledWebView = webView
	}

	private var webView: WKWebView?
	private var continuation: CheckedContinuation<Void, Error>?
	private var timeoutTask: Task<Void, Never>?
	private var didTerminateProcess = false

	func segments(html: String, baseURL: URL?, preferences: ArticleTranslationPreferences, size: CGSize) async throws -> [ArticleTranslationSegment] {
		didTerminateProcess = false
		let webView = try await Self.checkoutWebView(size: size)
#if os(iOS)
		switch AppDefaults.userInterfaceColorPalette {
		case .automatic: webView.overrideUserInterfaceStyle = .unspecified
		case .light: webView.overrideUserInterfaceStyle = .light
		case .dark: webView.overrideUserInterfaceStyle = .dark
		}
#endif
		self.webView = webView
		webView.navigationDelegate = self
		defer {
			timeoutTask?.cancel()
			timeoutTask = nil
			self.webView = nil
			Self.returnWebView(webView, reusable: !didTerminateProcess)
		}
		try await withTaskCancellationHandler {
			try Task.checkCancellation()
			try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
				self.continuation = continuation
				timeoutTask = Task { [weak self] in
					do { try await Task.sleep(for: .seconds(20)) } catch { return }
					self?.complete(.failure(URLError(.timedOut)))
				}
				webView.loadHTMLString(html, baseURL: baseURL)
			}
		} onCancel: {
			Task { @MainActor [weak self] in self?.complete(.failure(CancellationError())) }
		}
		try Task.checkCancellation()
		try await ArticleTranslationController.configureDocument(webView, documentID: UUID().uuidString, preferences: preferences)
		let segments = try await ArticleTranslationController.collectSegments(webView)
		try Task.checkCancellation()
		return segments
	}

	private func complete(_ result: Result<Void, Error>) {
		let pending = continuation
		continuation = nil
		timeoutTask?.cancel()
		pending?.resume(with: result)
	}

	func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { complete(.success(())) }
	func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { complete(.failure(error)) }
	func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { complete(.failure(error)) }
	func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
		didTerminateProcess = true
		complete(.failure(ArticleTranslationError.invalidResponse))
	}
}
