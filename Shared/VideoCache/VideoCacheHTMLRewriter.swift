//
//  VideoCacheHTMLRewriter.swift
//  NetNewsWire
//
//  Created by NetNewsWire on 2026/04/13.
//  Copyright © 2026 Ranchero Software. All rights reserved.
//

import Foundation

enum VideoCacheHTMLRewriter {

	/// Rewrites media src URLs to use the video cache scheme.
	///
	/// - `<video>` / `<source>`: only rewritten when the URL is already cached.
	///   Media players don't handle proxied custom-scheme URLs well (latency causes
	///   stalls). Uncached URLs are left as-is so they load via normal HTTP; they are
	///   returned in `uncachedVideoURLs` for background downloading.
	/// - `<iframe>`: never rewritten — iframes load full web pages (YouTube, etc.)
	///   that require their original origin for JS, CORS, and API requests.
	/// Rewrites `<img>` src URLs to use the video cache scheme when cached.
	/// Uncached image URLs are returned for background downloading.
	static func rewriteImagesForCaching(_ html: String) -> (html: String, uncachedImageURLs: [String]) {
		guard html.range(of: "<img", options: .caseInsensitive) != nil else {
			return (html, [])
		}
		var uncachedImageURLs: [String] = []
		let result = rewriteTag(in: html, regex: imgRegex, onlyIfCached: true, uncachedURLs: &uncachedImageURLs)
		return (result, uncachedImageURLs)
	}

	static func rewriteForCaching(_ html: String) -> (html: String, uncachedVideoURLs: [String]) {
		let hasVideo = html.range(of: "<video", options: .caseInsensitive) != nil
		let hasSource = html.range(of: "<source", options: .caseInsensitive) != nil
		guard hasVideo || hasSource else {
			return (html, [])
		}
		var result = html
		var uncachedVideoURLs: [String] = []

		// <video>/<source>: only rewrite when cached
		if hasVideo {
			result = rewriteTag(in: result, regex: videoRegex, onlyIfCached: true, uncachedURLs: &uncachedVideoURLs)
		}
		if hasSource {
			result = rewriteTag(in: result, regex: sourceRegex, onlyIfCached: true, uncachedURLs: &uncachedVideoURLs)
		}

		return (result, uncachedVideoURLs)
	}
}

private extension VideoCacheHTMLRewriter {

	static let imgRegex = try? NSRegularExpression(pattern: "(<img\\b[^>]*?\\bsrc\\s*=\\s*\")([^\"]+)(\")", options: .caseInsensitive)
	static let videoRegex = try? NSRegularExpression(pattern: "(<video\\b[^>]*?\\bsrc\\s*=\\s*\")([^\"]+)(\")", options: .caseInsensitive)
	static let sourceRegex = try? NSRegularExpression(pattern: "(<source\\b[^>]*?\\bsrc\\s*=\\s*\")([^\"]+)(\")", options: .caseInsensitive)

	static func rewriteTag(in html: String, regex: NSRegularExpression?, onlyIfCached: Bool, uncachedURLs: inout [String]) -> String {
		guard let regex else {
			return html
		}

		let nsHTML = html as NSString
		let matches = regex.matches(in: html, options: [], range: NSRange(location: 0, length: nsHTML.length))

		var mutableHTML = html
		for match in matches.reversed() {
			guard match.numberOfRanges == 4 else { continue }

			let urlRange = match.range(at: 2)
			guard let swiftRange = Range(urlRange, in: mutableHTML) else { continue }

			let rawURL = String(mutableHTML[swiftRange])

			// Decode common HTML entities in attribute values
			let originalURL = rawURL.replacingOccurrences(of: "&amp;", with: "&")

			// Skip data: URLs, blob: URLs, and already-rewritten URLs
			if originalURL.hasPrefix("data:") ||
				originalURL.hasPrefix("blob:") ||
				originalURL.hasPrefix("\(VideoCacheSchemeHandler.scheme):") {
				continue
			}

			// Skip non-HTTP URLs
			guard originalURL.hasPrefix("http://") || originalURL.hasPrefix("https://") else {
				continue
			}

			// In onlyIfCached mode, skip rewriting and queue for background download
			if onlyIfCached && !VideoCacheDatabase.shared.hasCachedData(for: originalURL) {
				uncachedURLs.append(originalURL)
				continue
			}

			// Build cache URL using URLComponents for correct query encoding.
			var cacheComponents = URLComponents()
			cacheComponents.scheme = VideoCacheSchemeHandler.scheme
			cacheComponents.host = "cache"
			cacheComponents.queryItems = [URLQueryItem(name: "url", value: originalURL)]

			guard let cacheURL = cacheComponents.string else { continue }

			mutableHTML = mutableHTML.replacingCharacters(in: swiftRange, with: cacheURL)
		}

		return mutableHTML
	}
}
