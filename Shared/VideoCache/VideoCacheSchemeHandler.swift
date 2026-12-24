//
//  VideoCacheSchemeHandler.swift
//  NetNewsWire
//
//  Created by NetNewsWire on 2026/04/13.
//  Copyright © 2026 Ranchero Software. All rights reserved.
//

import Foundation
@preconcurrency import WebKit
import os

final class VideoCacheSchemeHandler: NSObject, WKURLSchemeHandler {

	nonisolated static let scheme = "nnwVideoCache"
	static let shared = VideoCacheSchemeHandler()

	private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "VideoCacheSchemeHandler")

	/// Don't cache items larger than 50 MB.
	nonisolated private static let maxCacheItemSize = 50 * 1024 * 1024

	/// Stream cached files in 512 KB chunks so Range/full reads never spike memory or block Main Thread.
	nonisolated private static let fileReadChunkSize = 512 * 1024

	/// Dedicated bounded background prefetch state (at most 2 concurrent downloads).
	private struct PrefetchState: @unchecked Sendable {
		var pendingURLs = Set<String>()
		var queue = [String]()
		var activeTasks = [String: URLSessionDownloadTask]()
	}

	nonisolated private static let maxConcurrentPrefetches = 2
	nonisolated private static let prefetchState = OSAllocatedUnfairLock(initialState: PrefetchState())

	nonisolated private static let prefetchSession: URLSession = {
		let config = URLSessionConfiguration.ephemeral
		config.urlCache = nil
		config.requestCachePolicy = .reloadIgnoringLocalCacheData
		config.timeoutIntervalForRequest = 30
		config.timeoutIntervalForResource = 60
		config.httpMaximumConnectionsPerHost = 2
		return URLSession(configuration: config)
	}()

	/// Downloads media URLs in the background (bounded concurrency) and moves temp files directly into VideoCacheDatabase without reading them into RAM.
	nonisolated static func cacheURLsInBackground(_ urls: [String]) {
		guard !urls.isEmpty else {
			return
		}

		let urlsToStart: [String] = prefetchState.withLock { state in
			for urlString in urls {
				guard !state.pendingURLs.contains(urlString),
					  !VideoCacheDatabase.shared.hasCachedData(for: urlString) else {
					continue
				}
				state.pendingURLs.insert(urlString)
				state.queue.append(urlString)
			}
			return dequeueNextPrefetchesLocked(&state)
		}

		for urlString in urlsToStart {
			startPrefetchDownload(urlString)
		}
	}

	/// Cancels queued and in-flight background prefetch downloads (e.g. on backgrounding or low memory).
	nonisolated static func cancelBackgroundPrefetches() {
		let tasksToCancel: [URLSessionDownloadTask] = prefetchState.withLock { state in
			let tasks = Array(state.activeTasks.values)
			state.activeTasks.removeAll()
			state.queue.removeAll()
			state.pendingURLs.removeAll()
			return tasks
		}
		for task in tasksToCancel {
			task.cancel()
		}
	}

	nonisolated private static func dequeueNextPrefetchesLocked(_ state: inout PrefetchState) -> [String] {
		var result = [String]()
		while state.activeTasks.count + result.count < maxConcurrentPrefetches, !state.queue.isEmpty {
			result.append(state.queue.removeFirst())
		}
		return result
	}

	nonisolated private static func startPrefetchDownload(_ urlString: String) {
		guard let url = URL(string: urlString) else {
			finishPrefetch(urlString)
			return
		}

		if VideoCacheDatabase.shared.hasCachedData(for: urlString) {
			finishPrefetch(urlString)
			return
		}

		let task = prefetchSession.downloadTask(with: url) { tempURL, response, error in
			defer { finishPrefetch(urlString) }

			guard let tempURL, error == nil,
				  let httpResponse = response as? HTTPURLResponse,
				  httpResponse.statusCode == 200 else {
				return
			}

			guard let attrs = try? FileManager.default.attributesOfItem(atPath: tempURL.path),
				  let fileSize = attrs[.size] as? Int,
				  fileSize > 0,
				  fileSize <= maxCacheItemSize else {
				return
			}

			let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
			// Move temp file directly into VideoCacheMedia — zero RAM allocation!
			VideoCacheDatabase.shared.cacheFile(url: urlString, from: tempURL, contentType: contentType, byteSize: fileSize)
		}

		let shouldResume = prefetchState.withLock { state -> Bool in
			guard state.pendingURLs.contains(urlString) else {
				return false
			}
			state.activeTasks[urlString] = task
			return true
		}

		if shouldResume {
			task.resume()
		} else {
			task.cancel()
		}
	}

	nonisolated private static func finishPrefetch(_ urlString: String) {
		let nextURLs: [String] = prefetchState.withLock { state in
			state.activeTasks.removeValue(forKey: urlString)
			state.pendingURLs.remove(urlString)
			return dequeueNextPrefetchesLocked(&state)
		}
		for nextURL in nextURLs {
			startPrefetchDownload(nextURL)
		}
	}

	private lazy var session: URLSession = {
		let config = URLSessionConfiguration.ephemeral
		config.urlCache = nil
		config.timeoutIntervalForRequest = 30
		return URLSession(configuration: config, delegate: self, delegateQueue: nil)
	}()

	private let fileReadQueue = DispatchQueue(label: "com.ranchero.NetNewsWire.VideoCacheSchemeRead", qos: .userInitiated, attributes: .concurrent)

	/// Maps URLSessionTask.taskIdentifier → StreamContext.
	private let activeStreams = OSAllocatedUnfairLock(initialState: [Int: StreamContext]())

	/// Tracks scheme tasks that have NOT been stopped yet.
	/// All WKURLSchemeTask calls MUST happen on the main thread inside a block that checks this set.
	private let activeSchemeTasks = OSAllocatedUnfairLock(initialState: Set<ObjectIdentifier>())

	func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
		guard let requestURL = urlSchemeTask.request.url,
			  let components = URLComponents(url: requestURL, resolvingAgainstBaseURL: false),
			  let originalURLString = components.queryItems?.first(where: { $0.name == "url" })?.value,
			  let originalURL = URL(string: originalURLString) else {
			urlSchemeTask.didFailWithError(URLError(.badURL))
			return
		}

		let schemeTaskID = ObjectIdentifier(urlSchemeTask as AnyObject)
		activeSchemeTasks.withLock { _ = $0.insert(schemeTaskID) }

		let rangeHeader = urlSchemeTask.request.value(forHTTPHeaderField: "Range")

		// Fast O(1) RAM check: if cached, stream from disk off the Main Thread.
		if VideoCacheDatabase.shared.hasCachedData(for: originalURLString) {
			let wrappedTask = UncheckedSendableTask(task: urlSchemeTask)
			fileReadQueue.async { [weak self] in
				guard let self else { return }
				if let entry = VideoCacheDatabase.shared.cachedFileEntry(for: originalURLString) {
					self.streamCachedFile(entry, for: originalURL, wrappedTask: wrappedTask, schemeTaskID: schemeTaskID, rangeHeader: rangeHeader)
				} else {
					// Backing file was purged — fall back to upstream on Main Thread if still active.
					DispatchQueue.main.async {
						let isActive = self.activeSchemeTasks.withLock { $0.contains(schemeTaskID) }
						guard isActive else { return }
						self.startUpstreamRequest(originalURL: originalURL, originalURLString: originalURLString, urlSchemeTask: wrappedTask.task, schemeTaskID: schemeTaskID, rangeHeader: rangeHeader)
					}
				}
			}
			return
		}

		startUpstreamRequest(originalURL: originalURL, originalURLString: originalURLString, urlSchemeTask: urlSchemeTask, schemeTaskID: schemeTaskID, rangeHeader: rangeHeader)
	}

	func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
		let schemeTaskID = ObjectIdentifier(urlSchemeTask as AnyObject)

		// Remove from active set — pending dispatches and chunk reads check and abort immediately.
		activeSchemeTasks.withLock { _ = $0.remove(schemeTaskID) }

		// Cancel the associated URLSession task and clean up any temp cache file.
		let stoppedContext: StreamContext? = activeStreams.withLock { streams in
			for (taskID, context) in streams where context.schemeTaskID == schemeTaskID {
				context.sessionTask?.cancel()
				return streams.removeValue(forKey: taskID)
			}
			return nil
		}
		stoppedContext?.discardTempFile()
	}
}

// MARK: - Cache Hit Streaming & Upstream Fallback

private extension VideoCacheSchemeHandler {

	struct UncheckedSendableTask: @unchecked Sendable {
		let task: WKURLSchemeTask
	}

	func startUpstreamRequest(originalURL: URL, originalURLString: String, urlSchemeTask: WKURLSchemeTask, schemeTaskID: ObjectIdentifier, rangeHeader: String?) {
		var request = URLRequest(url: originalURL)
		if let rangeHeader {
			request.setValue(rangeHeader, forHTTPHeaderField: "Range")
		}

		let context = StreamContext(urlSchemeTask: urlSchemeTask, schemeTaskID: schemeTaskID, originalURL: originalURL, originalURLString: originalURLString)
		let dataTask = session.dataTask(with: request)
		context.sessionTask = dataTask

		activeStreams.withLock { $0[dataTask.taskIdentifier] = context }
		dataTask.resume()
	}

	/// Runs on `fileReadQueue`; streams the requested byte range in 512 KB chunks without blocking Main Thread or loading full media into RAM.
	nonisolated func streamCachedFile(_ entry: VideoCacheDatabase.CachedFileEntry, for url: URL, wrappedTask: UncheckedSendableTask, schemeTaskID: ObjectIdentifier, rangeHeader: String?) {
		guard activeSchemeTasks.withLock({ $0.contains(schemeTaskID) }) else {
			return
		}

		let totalLength = entry.byteSize
		let byteRange: Range<Int>
		let statusCode: Int
		var headerFields: [String: String]

		if let rangeHeader, let parsedRange = Self.parseRangeHeader(rangeHeader, totalLength: totalLength) {
			byteRange = parsedRange
			statusCode = 206
			headerFields = [
				"Content-Type": entry.contentType,
				"Content-Length": "\(parsedRange.count)",
				"Content-Range": "bytes \(parsedRange.lowerBound)-\(parsedRange.upperBound - 1)/\(totalLength)",
				"Accept-Ranges": "bytes",
				"Cache-Control": "max-age=31536000"
			]
		} else {
			byteRange = 0..<totalLength
			statusCode = 200
			headerFields = [
				"Content-Type": entry.contentType,
				"Content-Length": "\(totalLength)",
				"Accept-Ranges": "bytes",
				"Cache-Control": "max-age=31536000"
			]
		}

		guard let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: headerFields) else {
			finishSchemeTask(wrappedTask, schemeTaskID: schemeTaskID, error: URLError(.cannotDecodeRawData))
			return
		}

		let fileHandle: FileHandle
		do {
			fileHandle = try FileHandle(forReadingFrom: entry.fileURL)
			if byteRange.lowerBound > 0 {
				try fileHandle.seek(toOffset: UInt64(byteRange.lowerBound))
			}
		} catch {
			finishSchemeTask(wrappedTask, schemeTaskID: schemeTaskID, error: error)
			return
		}
		defer { try? fileHandle.close() }

		let schemeTasks = self.activeSchemeTasks
		DispatchQueue.main.async {
			guard schemeTasks.withLock({ $0.contains(schemeTaskID) }) else { return }
			wrappedTask.task.didReceive(response)
		}

		var remaining = byteRange.count
		while remaining > 0 {
			guard schemeTasks.withLock({ $0.contains(schemeTaskID) }) else {
				return
			}

			let toRead = min(remaining, Self.fileReadChunkSize)
			let chunk: Data?
			do {
				chunk = try fileHandle.read(upToCount: toRead)
			} catch {
				finishSchemeTask(wrappedTask, schemeTaskID: schemeTaskID, error: error)
				return
			}

			guard let chunk, !chunk.isEmpty else {
				break
			}
			remaining -= chunk.count

			DispatchQueue.main.async {
				guard schemeTasks.withLock({ $0.contains(schemeTaskID) }) else { return }
				wrappedTask.task.didReceive(chunk)
			}
		}

		finishSchemeTask(wrappedTask, schemeTaskID: schemeTaskID, error: nil)
	}

	nonisolated func finishSchemeTask(_ wrappedTask: UncheckedSendableTask, schemeTaskID: ObjectIdentifier, error: (any Error)?) {
		let schemeTasks = self.activeSchemeTasks
		let sendableError = error.map { UncheckedSendableError(error: $0) }
		DispatchQueue.main.async {
			let shouldFinish = schemeTasks.withLock { tasks -> Bool in
				guard tasks.contains(schemeTaskID) else { return false }
				_ = tasks.remove(schemeTaskID)
				return true
			}
			guard shouldFinish else { return }
			if let sendableError {
				wrappedTask.task.didFailWithError(sendableError.error)
			} else {
				wrappedTask.task.didFinish()
			}
		}
	}

	struct UncheckedSendableError: @unchecked Sendable {
		let error: any Error
	}

	/// Parses a Range header like "bytes=0-", "bytes=100-200", or "bytes=-500".
	nonisolated static func parseRangeHeader(_ header: String, totalLength: Int) -> Range<Int>? {
		guard header.hasPrefix("bytes="), totalLength > 0 else { return nil }
		let spec = String(header.dropFirst(6))
		let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
		guard parts.count == 2 else { return nil }

		if parts[0].isEmpty {
			guard let suffix = Int(parts[1]), suffix > 0 else { return nil }
			let start = max(0, totalLength - suffix)
			return start..<totalLength
		}

		guard let start = Int(parts[0]), start >= 0 else { return nil }
		let end: Int
		if parts[1].isEmpty {
			end = totalLength - 1
		} else {
			guard let parsed = Int(parts[1]) else { return nil }
			end = min(parsed, totalLength - 1)
		}

		guard start <= end, start < totalLength else { return nil }
		return start..<(end + 1)
	}

	/// Returns true if Content-Range covers the entire file (e.g., "bytes 0-999/1000").
	nonisolated static func isFullContentRange(_ header: String) -> Bool {
		guard header.hasPrefix("bytes ") else { return false }
		let body = String(header.dropFirst(6))
		let slashParts = body.split(separator: "/", maxSplits: 1)
		guard slashParts.count == 2, let total = Int(slashParts[1]) else { return false }
		let rangeParts = slashParts[0].split(separator: "-", maxSplits: 1)
		guard rangeParts.count == 2, let start = Int(rangeParts[0]), let end = Int(rangeParts[1]) else { return false }
		return start == 0 && end == total - 1
	}
}

// MARK: - StreamContext

private extension VideoCacheSchemeHandler {

	final class StreamContext: @unchecked Sendable {
		let urlSchemeTask: WKURLSchemeTask
		let schemeTaskID: ObjectIdentifier
		let originalURL: URL
		let originalURLString: String
		var sessionTask: URLSessionTask?
		var contentType = "application/octet-stream"
		var upstreamStatusCode = 200
		var canCache = false
		var completionError: (any Error)?

		private var tempFileURL: URL?
		private var tempFileHandle: FileHandle?
		private(set) var writtenBytes = 0

		init(urlSchemeTask: WKURLSchemeTask, schemeTaskID: ObjectIdentifier, originalURL: URL, originalURLString: String) {
			self.urlSchemeTask = urlSchemeTask
			self.schemeTaskID = schemeTaskID
			self.originalURL = originalURL
			self.originalURLString = originalURLString
		}

		deinit {
			discardTempFile()
		}

		func prepareTempFile() {
			let url = FileManager.default.temporaryDirectory
				.appendingPathComponent("nnw-vcache-\(UUID().uuidString)")
			guard FileManager.default.createFile(atPath: url.path, contents: nil),
				  let handle = try? FileHandle(forWritingTo: url) else {
				canCache = false
				return
			}
			tempFileURL = url
			tempFileHandle = handle
			writtenBytes = 0
		}

		func appendToTempFile(_ data: Data) -> Bool {
			guard let handle = tempFileHandle else {
				return false
			}
			do {
				try handle.write(contentsOf: data)
				writtenBytes += data.count
				return true
			} catch {
				discardTempFile()
				return false
			}
		}

		func finalizeTempFile() -> (url: URL, byteSize: Int)? {
			guard let url = tempFileURL else {
				return nil
			}
			try? tempFileHandle?.close()
			tempFileHandle = nil
			tempFileURL = nil
			return (url, writtenBytes)
		}

		func discardTempFile() {
			try? tempFileHandle?.close()
			tempFileHandle = nil
			if let url = tempFileURL {
				try? FileManager.default.removeItem(at: url)
				tempFileURL = nil
			}
			writtenBytes = 0
		}
	}
}

// MARK: - URLSessionDataDelegate
//
// IMPORTANT: All WKURLSchemeTask method calls (didReceive, didFinish,
// didFailWithError) MUST be dispatched to the main thread.

extension VideoCacheSchemeHandler: URLSessionDataDelegate {

	nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {

		let context: StreamContext? = activeStreams.withLock { $0[dataTask.taskIdentifier] }

		guard let context else {
			completionHandler(.cancel)
			return
		}

		guard let httpResponse = response as? HTTPURLResponse else {
			completionHandler(.allow)
			return
		}

		context.contentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
		context.upstreamStatusCode = httpResponse.statusCode

		if httpResponse.statusCode == 200 {
			context.canCache = true
		} else if httpResponse.statusCode == 206,
				  let contentRange = httpResponse.value(forHTTPHeaderField: "Content-Range"),
				  Self.isFullContentRange(contentRange) {
			context.canCache = true
		}

		if context.canCache,
		   let contentLengthStr = httpResponse.value(forHTTPHeaderField: "Content-Length"),
		   let contentLength = Int(contentLengthStr),
		   contentLength > Self.maxCacheItemSize {
			context.canCache = false
		}

		if context.canCache {
			context.prepareTempFile()
		}

		var headerFields = [
			"Content-Type": context.contentType,
			"Accept-Ranges": "bytes",
			"Cache-Control": "max-age=31536000"
		]
		if let contentLength = httpResponse.value(forHTTPHeaderField: "Content-Length") {
			headerFields["Content-Length"] = contentLength
		}
		if let contentRange = httpResponse.value(forHTTPHeaderField: "Content-Range") {
			headerFields["Content-Range"] = contentRange
		}

		let forwardResponse = HTTPURLResponse(url: context.originalURL, statusCode: httpResponse.statusCode, httpVersion: nil, headerFields: headerFields)

		if let forwardResponse {
			let schemeTasks = self.activeSchemeTasks
			DispatchQueue.main.async {
				let isActive = schemeTasks.withLock { $0.contains(context.schemeTaskID) }
				guard isActive else { return }
				context.urlSchemeTask.didReceive(forwardResponse)
			}
		}

		completionHandler(.allow)
	}

	nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {

		let context: StreamContext? = activeStreams.withLock { $0[dataTask.taskIdentifier] }

		guard let context else { return }

		// Stream directly to temp file on disk — zero in-memory accumulation.
		if context.canCache {
			if context.writtenBytes + data.count > Self.maxCacheItemSize || !context.appendToTempFile(data) {
				context.canCache = false
				context.discardTempFile()
			}
		}

		let schemeTasks = self.activeSchemeTasks
		DispatchQueue.main.async {
			let isActive = schemeTasks.withLock { $0.contains(context.schemeTaskID) }
			guard isActive else { return }
			context.urlSchemeTask.didReceive(data)
		}
	}

	nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {

		let context: StreamContext? = activeStreams.withLock { $0.removeValue(forKey: task.taskIdentifier) }

		guard let context else { return }

		context.completionError = error

		let schemeTasks = self.activeSchemeTasks
		DispatchQueue.main.async {
			let shouldFinish = schemeTasks.withLock { tasks -> Bool in
				guard tasks.contains(context.schemeTaskID) else { return false }
				_ = tasks.remove(context.schemeTaskID)
				return true
			}
			guard shouldFinish else { return }

			if let completionError = context.completionError {
				context.urlSchemeTask.didFailWithError(completionError)
			} else {
				context.urlSchemeTask.didFinish()
			}
		}

		if error == nil, context.canCache, let finalized = context.finalizeTempFile(), finalized.byteSize > 0 {
			VideoCacheDatabase.shared.cacheFile(
				url: context.originalURLString,
				from: finalized.url,
				contentType: context.contentType,
				byteSize: finalized.byteSize
			)
		} else {
			context.discardTempFile()
		}
	}
}
