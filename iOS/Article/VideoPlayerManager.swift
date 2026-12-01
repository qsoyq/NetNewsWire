//
//  VideoPlayerManager.swift
//  NetNewsWire-iOS
//
//  Created by NetNewsWire on 2026/04/14.
//  Copyright © 2026 Ranchero Software. All rights reserved.
//

import UIKit
import AVKit
import os
import Articles
import Account
import ErrorLog
import RSWeb

@MainActor
final class VideoPlayerManager: NSObject {

	static let shared = VideoPlayerManager()

	private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "VideoPlayerManager")

	weak var coordinator: SceneCoordinator?

	private var player: AVPlayer?
	private var playerViewController: AVPlayerViewController?
	private lazy var swipeDismissGesture = VideoSwipeDismissGesture { [weak self] in
		self?.dismissByUserSwipe()
	}
	private var currentArticleID: String?
	private var playbackArticles = [Article]()
	private var autoplaySession = VideoAutoplaySession()
	private struct PictureInPictureState {
		var controllerID: ObjectIdentifier?
		var isActive = false
		var isStopping = false
		var restorationRequested = false
	}
	nonisolated private let pictureInPictureState = OSAllocatedUnfairLock(initialState: PictureInPictureState())
	private var isRestoringUserInterface = false

	nonisolated var isPiPActive: Bool {
		pictureInPictureState.withLock { $0.isActive }
	}

	nonisolated private func updatePictureInPictureState(for controller: AVPlayerViewController, _ update: @Sendable (inout PictureInPictureState) -> Void) -> Bool {
		pictureInPictureState.withLock { state in
			guard state.controllerID == ObjectIdentifier(controller) else {
				return false
			}
			update(&state)
			return true
		}
	}

	private var endObserver: NSObjectProtocol?
	private var playerItemStatusObservation: NSKeyValueObservation?
	private var playerTimeControlObservation: NSKeyValueObservation?
	private var playbackDiagnosticObservers = [NSObjectProtocol]()
	private var playbackRequestID = 0
	private var playbackRequestStartUptime: TimeInterval = 0
	private var playbackSessionID = UUID()
	private var playbackLogSequence = 0
	private var playbackItemSource: PlaybackItemSource = .article
	private var loggedBlockedFailure = false
	private var loggedStartupWithoutProgress = false
	private var playbackURL: URL?
	private var playbackIndex: Int?
	private var pendingPlaybackArticle: Article?
	private var recovery = VideoPlaybackRecovery()
	private var consecutiveFailures = 0
	private var attemptResolved = false
	private var playbackRequested = false
	private var pipReplacementStart: PiPReplacementStart?
	private var resumePosition: Double = 0
	private var pendingSeekPosition: Double?
	private var seekingForRecovery = false
	private var audioInterrupted = false
	private var pendingVideoEnd = false
	private var recoveryTask: Task<Void, Never>?
	private var retryTask: Task<Void, Never>?
	private var pipStartupCheckTask: Task<Void, Never>?
	private var interruptionObserver: NSObjectProtocol?
	private var settingsObserver: NSObjectProtocol?
	private var ignoredPauseRequestID: Int?

	override init() {
		super.init()
		settingsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
			Task { @MainActor in
				guard let self, !AppDefaults.shared.pipAutoPlayNextVideo else {
					return
				}
				if let item = self.player?.currentItem, self.pendingVideoEnd || self.pipReplacementStart != nil {
					self.logPlaybackDiagnostics(for: item, event: "cancel-continuation", details: "reason=setting-disabled")
				}
				self.pendingVideoEnd = false
				self.pipReplacementStart = nil
				self.cancelPiPStartupCheck()
				if self.retryTask != nil { self.suspendRecovery(reason: "setting-disabled") }
			}
		}
		interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
			let began = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
			let options = AVAudioSession.InterruptionOptions(rawValue: notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
			let shouldResume = options.contains(.shouldResume)
			if began {
				MainActor.assumeIsolated { self?.cancelPiPStartupCheck() }
			}
			Task { @MainActor in
				self?.handleAudioInterruption(began: began, shouldResume: shouldResume)
			}
		}
		do {
			try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
		} catch {
			let error = error as NSError
			ArticleMediaLog.log(.error, operation: "Native video audio session", message: "domain=\(error.domain) code=\(error.code)")
		}
	}

	isolated deinit {
		recoveryTask?.cancel()
		retryTask?.cancel()
		pipStartupCheckTask?.cancel()
		if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
		if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
	}

	// MARK: - Public API

	func hasPlayback(in article: Article) -> Bool {
		autoplaySession.contains(article)
	}

	func play(url: URL, article: Article, from presenter: UIViewController) {
		cancelRecovery()
		autoplaySession.begin(article)
		let articleID = article.articleID
		playbackSessionID = UUID()
		playbackURL = url
		recovery = VideoPlaybackRecovery()
		consecutiveFailures = 0
		pendingPlaybackArticle = nil
		resumePosition = 0
		let item = AVPlayerItem(url: url)
		let player = player ?? AVPlayer()
		self.player = player
		let replacesExistingItem = player.currentItem != nil

		currentArticleID = articleID
		playbackIndex = nil
		if let coordinator {
			playbackArticles = coordinator.articles
			coordinator.retainArticleForVideoPlayback(article)
			playbackIndex = playbackArticles.firstIndex {
				$0.articleID == article.articleID && $0.accountID == article.accountID
			}
		}
		installPlaybackItem(item)

		let playerViewController = configuredPlayerViewController()
		let cacheHit = AppDefaults.shared.cacheVideoContent && VideoCacheDatabase.shared.hasCachedData(for: url.absoluteString)
		logPlaybackEvent("Native video request", details: "event=present source=\(ArticleMediaLog.urlDescription(url.absoluteString, level: .info)) cache_hit=\(cacheHit) replaces_item=\(replacesExistingItem) presenter_visible=\(presenter.viewIfLoaded?.window != nil) player_presented=\(playerViewController.presentingViewController != nil) player_dismissing=\(playerViewController.isBeingDismissed)")
		logPlaybackEvent("Native video URL", level: .debug, details: "url=\(url.absoluteString)")
		guard playerViewController.presentingViewController == nil, !isPiPActive else {
			requestPlayback(for: item, trigger: "existing-presentation")
			return
		}

		let sessionID = playbackSessionID
		presenter.present(playerViewController, animated: true) { [weak self, weak item] in
			guard let self, let item, self.playbackSessionID == sessionID,
				Self.isCurrentPlaybackItem(item, currentItem: self.player?.currentItem) else {
				return
			}
			self.requestPlayback(for: item, trigger: "presentation-completed")
		}
	}

	func stop() {
		if let item = player?.currentItem {
			logPlaybackDiagnostics(for: item, event: "stop")
		}
		cancelRecovery()
		autoplaySession.finish()
		playbackSessionID = UUID()
		pendingPlaybackArticle = nil
		playbackIndex = nil
		playbackURL = nil
		player?.pause()
		player?.replaceCurrentItem(with: nil)
		let stoppedController = removePlayerViewController()
		stoppedController?.dismiss(animated: true)
		removeEndObserver()
		currentArticleID = nil
		playbackArticles.removeAll()
	}

	// MARK: - Video URL Extraction

	/// Extracts the first non-GIF <video> or <source> src HTTP URL from HTML.
	static func extractFirstVideoURL(from html: String?) -> URL? {
		guard let html else {
			return nil
		}

		// Extract src from <video> and <source> tags
		let srcPattern = "<(?:video|source)\\b[^>]*?\\bsrc\\s*=\\s*\"([^\"]+)\""
		guard let srcRegex = try? NSRegularExpression(pattern: srcPattern, options: .caseInsensitive) else {
			return nil
		}

		let nsHTML = html as NSString
		let matches = srcRegex.matches(in: html, options: [], range: NSRange(location: 0, length: nsHTML.length))

		for match in matches {
			guard match.numberOfRanges >= 2 else { continue }
			let urlRange = match.range(at: 1)
			guard let swiftRange = Range(urlRange, in: html) else { continue }

			let rawURL = String(html[swiftRange])
				.replacingOccurrences(of: "&amp;", with: "&")

			// Check if this video tag has nnwAnimatedGIF class
			// Look backwards from the match to find the containing <video> tag
			let matchStart = match.range(at: 0).location
			let precedingRange = NSRange(location: max(0, matchStart - 500), length: min(500, matchStart))
			let precedingText = nsHTML.substring(with: precedingRange)
			if precedingText.contains("nnwAnimatedGIF") {
				continue
			}

			// Skip non-HTTP URLs
			guard rawURL.hasPrefix("http://") || rawURL.hasPrefix("https://") else {
				continue
			}

			guard let url = URL(string: rawURL) else { continue }
			return url
		}

		return nil
	}

	// MARK: - Playback Recovery

	private var canContinuePlayback: Bool {
		isPiPActive && AppDefaults.shared.pipAutoPlayNextVideo
			&& coordinator != nil && coordinator?.isArticleQuickSettingsPresented == false
	}

	private var canRecoverPlayback: Bool {
		canContinuePlayback && !audioInterrupted
	}

	private var canStartPiPReplacement: Bool {
		let (isStopping, restorationRequested) = pictureInPictureState.withLock { ($0.isStopping, $0.restorationRequested) }
		return (canContinuePlayback && !isStopping) || (AppDefaults.shared.pipAutoPlayNextVideo && !isRestoringUserInterface
			&& restorationRequested
			&& playerViewController?.presentingViewController != nil)
	}

	private var canConfirmPiPStartup: Bool {
		canRecoverPlayback && pictureInPictureState.withLock { $0.isActive && !$0.isStopping && !$0.restorationRequested }
	}

	private func handleAudioInterruption(began: Bool, shouldResume: Bool) {
		audioInterrupted = began
		if let item = player?.currentItem {
			logPlaybackDiagnostics(for: item, event: "audio-interruption", details: "began=\(began) should_resume=\(shouldResume)")
		}
		if began {
			suspendRecovery(reason: "audio-interruption", preservePiPReplacementStart: true)
		} else if shouldResume {
			if pipReplacementStart == .deferred, let item = player?.currentItem {
				recovery.resume(now: ProcessInfo.processInfo.systemUptime, mediaTime: item.currentTime().seconds)
				startPiPReplacementIfReady(trigger: "audio-interruption-ended")
			}
			resumePendingVideoEnd()
		} else if pipReplacementStart == .deferred {
			pipReplacementStart = nil
			playbackRequested = false
		}
	}

	private func resumePendingVideoEnd() {
		guard pendingVideoEnd, !audioInterrupted, playbackRequested else {
			return
		}
		pendingVideoEnd = false
		guard canContinuePlayback else {
			finishPlaybackSession(reason: "deferred-end-continuation-blocked")
			return
		}
		handleVideoEnded()
	}

	private func handleExplicitPlaybackResume() {
		// A Play command has taken over the deferred handoff. Do not replay it at readiness.
		if pipReplacementStart == .deferred { pipReplacementStart = .explicitPlay }
		audioInterrupted = false
		playbackRequested = true
		if pendingVideoEnd {
			resumePendingVideoEnd()
		} else if attemptResolved, recovery.isSuspended, canRecoverPlayback, NetworkMonitor.shared.isConnected, let url = playbackURL {
			// An explicit Play after recovery stopped starts a new user-authorized attempt.
			recovery = VideoPlaybackRecovery()
			consecutiveFailures = 0
			let replacement = AVPlayerItem(url: url)
			installPlaybackItem(replacement, restoring: resumePosition, source: .explicitResume)
			requestPlayback(for: replacement)
		} else if !attemptResolved, recovery.isSuspended {
			recovery.resume(now: ProcessInfo.processInfo.systemUptime, mediaTime: player?.currentTime().seconds ?? 0)
		}
	}

	private func cancelRecovery() {
		cancelPiPStartupCheck()
		pendingVideoEnd = false
		recoveryTask?.cancel()
		recoveryTask = nil
		retryTask?.cancel()
		retryTask = nil
		recovery.suspend()
		playbackRequested = false
		pipReplacementStart = nil
		pendingSeekPosition = nil
		seekingForRecovery = false
	}

	private func installPlaybackItem(_ item: AVPlayerItem, restoring position: Double = 0, source: PlaybackItemSource = .article) {
		let previousRequestID = playbackRequestID
		cancelRecovery()
		attemptResolved = false
		playbackItemSource = source
		loggedBlockedFailure = false
		loggedStartupWithoutProgress = false
		ignoredPauseRequestID = nil
		recovery.startAttempt(now: ProcessInfo.processInfo.systemUptime)
		pendingSeekPosition = position > 0 && position.isFinite ? position : nil
		removeEndObserver()
		player?.replaceCurrentItem(with: item)
		observePlayerItemEnd(item)
		let parentRequest = source == .article ? "none" : String(previousRequestID)
		logPlaybackEvent("Native video request", details: "event=item-installed previous_request=\(parentRequest) queue_index=\(playbackIndex ?? -1) queue_count=\(playbackArticles.count) restore_position_s=\(position)")
		let sessionID = playbackSessionID
		let requestID = playbackRequestID
		recoveryTask = Task { @MainActor [weak self, weak item] in
			while !Task.isCancelled {
				do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
				guard !Task.isCancelled, let self, let item, self.playbackSessionID == sessionID,
					self.playbackRequestID == requestID,
					Self.isCurrentPlaybackItem(item, currentItem: self.player?.currentItem) else {
					return
				}
				self.samplePlayback(item)
			}
		}
	}

	private func requestPlayback(for item: AVPlayerItem, waitForPiPReadiness: Bool = false, trigger: String = "item-installed") {
		guard Self.isCurrentPlaybackItem(item, currentItem: player?.currentItem) else {
			return
		}
		playbackRequested = true
		if waitForPiPReadiness {
			pipReplacementStart = .deferred
			startPiPReplacementIfReady(trigger: trigger)
		} else if pendingSeekPosition != nil {
			logPlaybackDiagnostics(for: item, event: "wait-for-seek", details: "trigger=\(trigger)")
			if item.status == .readyToPlay { restorePlaybackPosition(for: item) }
		} else {
			player?.play()
			logPlaybackDiagnostics(for: item, event: "play-command", details: "trigger=\(trigger)")
		}
	}

	private func startPiPReplacementIfReady(trigger: String) {
		guard pipReplacementStart == .deferred, let item = player?.currentItem else {
			return
		}
		guard playbackRequested, !attemptResolved, !recovery.isSuspended,
			!audioInterrupted, canStartPiPReplacement, item.status == .readyToPlay else {
			logPlaybackDiagnostics(for: item, event: "replacement-deferred", details: "trigger=\(trigger) eligible=\(canStartPiPReplacement)")
			return
		}
		pipReplacementStart = nil
		schedulePiPStartupCheck(for: item)
		requestPlayback(for: item, trigger: "replacement-ready-\(trigger)")
	}

	private func schedulePiPStartupCheck(for item: AVPlayerItem) {
		let startPosition = item.currentTime().seconds
		guard canConfirmPiPStartup, startPosition.isFinite else {
			return
		}
		cancelPiPStartupCheck()
		let sessionID = playbackSessionID
		let requestID = playbackRequestID
		let clock = ContinuousClock()
		let deadline = clock.now + .seconds(1)
		pipStartupCheckTask = Task { @MainActor [weak self, weak item] in
			defer {
				if !Task.isCancelled { self?.pipStartupCheckTask = nil }
			}
			while true {
				do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
				guard !Task.isCancelled, clock.now < deadline, let self, let item, let player = self.player,
					self.playbackSessionID == sessionID, self.playbackRequestID == requestID,
					Self.isCurrentPlaybackItem(item, currentItem: player.currentItem),
					self.canConfirmPiPStartup, self.playbackRequested, !self.attemptResolved, !self.recovery.isSuspended,
					!self.recovery.hasProgress, item.status == .readyToPlay, item.error == nil else {
					return
				}
				// Check the playhead too: progress can precede the periodic recovery sample.
				let position = item.currentTime().seconds
				guard position.isFinite, position <= startPosition else {
					return
				}
				guard player.timeControlStatus == .paused, player.rate == 0 else {
					continue
				}
				guard self.canConfirmPiPStartup else {
					return
				}
				player.play()
				self.logPlaybackDiagnostics(for: item, event: "play-command", details: "trigger=pip-startup-retry", level: .warning)
				return
			}
		}
	}

	private func cancelPiPStartupCheck() {
		pipStartupCheckTask?.cancel()
		pipStartupCheckTask = nil
	}

	private func restorePlaybackPosition(for item: AVPlayerItem) {
		guard playbackRequested, let position = pendingSeekPosition, !attemptResolved else {
			return
		}
		pendingSeekPosition = nil
		let duration = item.duration.seconds
		guard duration.isFinite, position < duration, !item.seekableTimeRanges.isEmpty else {
			logPlaybackDiagnostics(for: item, event: "play-command", details: "trigger=seek-unavailable")
			player?.play()
			return
		}
		seekingForRecovery = true
		let sessionID = playbackSessionID
		let requestID = playbackRequestID
		item.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] _ in
			Task { @MainActor in
				guard let self, let item, self.playbackSessionID == sessionID, self.playbackRequestID == requestID,
					!self.attemptResolved,
					Self.isCurrentPlaybackItem(item, currentItem: self.player?.currentItem) else {
					return
				}
				self.seekingForRecovery = false
				guard self.canRecoverPlayback else {
					self.logPlaybackDiagnostics(for: item, event: "seek-play-blocked")
					return
				}
				self.recovery.resetSample(now: ProcessInfo.processInfo.systemUptime, mediaTime: item.currentTime().seconds)
				self.logPlaybackDiagnostics(for: item, event: "play-command", details: "trigger=seek-completed")
				self.player?.play()
			}
		}
	}

	private func samplePlayback(_ item: AVPlayerItem) {
		if !canRecoverPlayback, retryTask != nil { suspendRecovery(reason: "continuation-disabled") }
		guard !attemptResolved, playbackRequested else {
			return
		}
		if item.status == .failed {
			handlePlaybackFailure(item, reason: "item-failed")
			return
		}
		let playing = player?.timeControlStatus == .playing && !seekingForRecovery
		let waiting = player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
			|| pipReplacementStart == .deferred || pendingSeekPosition != nil || seekingForRecovery
		let now = ProcessInfo.processInfo.systemUptime
		let hadProgress = recovery.hasProgress
		let sample = recovery.sample(now: now, mediaTime: item.currentTime().seconds,
			playing: playing, waiting: waiting && canRecoverPlayback)
		switch sample {
		case .progress, .healthy:
			// Real progress supersedes a delayed or unpaired interruption notification.
			if audioInterrupted || recovery.isSuspended {
				audioInterrupted = false
				recovery.resume(now: ProcessInfo.processInfo.systemUptime, mediaTime: item.currentTime().seconds)
			}
			resumePosition = item.currentTime().seconds
			if !hadProgress {
				cancelPiPStartupCheck()
				logPlaybackDiagnostics(for: item, event: "first-progress")
			}
			commitPlaybackProgress()
			if sample == .healthy { consecutiveFailures = 0 }
		case .timeout:
			if canRecoverPlayback { handlePlaybackFailure(item, reason: "no-progress-timeout") }
		case .none:
			// A ready but paused PiP item does not count toward the recovery timeout.
			if isPiPActive, playbackItemSource != .article, !hadProgress, !loggedStartupWithoutProgress,
				!audioInterrupted, !recovery.isSuspended, !seekingForRecovery, pendingSeekPosition == nil,
				item.status == .readyToPlay, player?.timeControlStatus == .paused, now - playbackRequestStartUptime >= 5 {
				loggedStartupWithoutProgress = true
				logPlaybackDiagnostics(for: item, event: "pip-startup-paused-without-progress", level: .warning)
			}
		}
	}

	private func commitPlaybackProgress() {
		autoplaySession.recordProgress()
		guard let article = pendingPlaybackArticle, let coordinator else {
			return
		}
		pendingPlaybackArticle = nil
		appDelegate.resumeDatabaseProcessingIfNecessary()
		coordinator.retainArticleForVideoPlayback(article)
		if UIApplication.shared.applicationState == .active, !coordinator.isArticleQuickSettingsPresented {
			coordinator.selectArticle(article, animations: [.navigation, .scroll])
		} else {
			markArticles(Set([article]), statusKey: .read, flag: true)
		}
		logPlaybackEvent("Native video recovery", details: "action=commit-progress")
	}

	private func suspendRecovery(reason: String, preservePiPReplacementStart: Bool = false) {
		cancelPiPStartupCheck()
		if player?.currentItem != nil {
			logPlaybackEvent("Native video recovery", details: "action=suspend reason=\(reason) preserve_replacement=\(preservePiPReplacementStart) \(playbackDiagnosticState)")
		}
		retryTask?.cancel()
		retryTask = nil
		if !preservePiPReplacementStart { pipReplacementStart = nil }
		recovery.suspend()
	}

	private func handlePlaybackFailure(_ item: AVPlayerItem, reason: String, error: NSError? = nil) {
		guard Self.isCurrentPlaybackItem(item, currentItem: player?.currentItem) else {
			return
		}
		guard playbackRequested, !recovery.isSuspended, canRecoverPlayback else {
			if !loggedBlockedFailure, reason != "error-log" || item.status == .failed {
				loggedBlockedFailure = true
				logPlaybackEvent("Native video recovery", details: "action=failure-blocked reason=\(reason) \(continuationDiagnosticState) \(playbackDiagnosticState)")
			}
			return
		}
		loggedBlockedFailure = false
		let logErrors = (item.errorLog()?.events ?? []).map { ($0.errorDomain, $0.errorStatusCode) }
		let notFound = Self.isNotFound(error: error, logErrors: logErrors)
			|| Self.isNotFound(error: item.error as NSError?, logErrors: [])
		switch Self.playbackFailureAction(notFound: notFound, attemptResolved: attemptResolved,
			retryPending: retryTask != nil, isErrorLog: reason == "error-log") {
		case .skipNotFound:
			skipNotFoundVideo(reason: reason, reportedHTTP404: logErrors.contains { $0.1 == 404 })
			return
		case .ignore:
			return
		case .recover:
			break
		}
		attemptResolved = true
		cancelPiPStartupCheck()
		pipReplacementStart = nil
		if player?.rate != 0 { ignoredPauseRequestID = playbackRequestID }
		player?.pause()
		guard NetworkMonitor.shared.isConnected else {
			suspendRecovery(reason: "offline")
			return
		}
		let delay = recovery.retryDelay()
		logPlaybackEvent("Native video recovery", level: .warning, details: "reason=\(reason) retry=\(recovery.retries) action=\(delay == nil ? "exhausted" : "retry") delay_s=\(delay ?? 0) consecutive_failures=\(consecutiveFailures) recovery_wait_s=\(Int(recovery.recoveryWait))")
		guard let delay, let url = playbackURL else {
			consecutiveFailures += 1
			guard consecutiveFailures < 3 else {
				suspendRecovery(reason: "consecutive-failure-limit")
				return
			}
			guard let coordinator, let next = nextArticleForPlayback(coordinator),
				let nextURL = Self.extractFirstVideoURL(from: next.body) else {
				finishPlaybackSession(reason: "recovery-exhausted-no-next-video")
				return
			}
			startNextVideo(next, url: nextURL, source: .recoveryAdvance)
			return
		}
		let sessionID = playbackSessionID
		let requestID = playbackRequestID
		retryTask = Task { @MainActor [weak self, weak item] in
			do { try await Task.sleep(for: .seconds(delay)) } catch { return }
			guard !Task.isCancelled, let self, let item, self.playbackSessionID == sessionID,
				self.playbackRequestID == requestID,
				Self.isCurrentPlaybackItem(item, currentItem: self.player?.currentItem) else {
				return
			}
			guard self.canRecoverPlayback, NetworkMonitor.shared.isConnected else {
				self.suspendRecovery(reason: "retry-no-longer-eligible")
				return
			}
			self.retryTask = nil
			let replacement = AVPlayerItem(asset: AVURLAsset(url: url))
			self.installPlaybackItem(replacement, restoring: self.resumePosition, source: .retry)
			self.requestPlayback(for: replacement)
		}
	}

	enum PlaybackFailureAction: Equatable { case ignore, skipNotFound, recover }

	enum PiPReplacementStart { case deferred, explicitPlay }

	enum PlaybackItemSource: String {
		case article
		case autoNext = "auto-next"
		case skipNotFound = "skip-not-found"
		case recoveryAdvance = "recovery-advance"
		case retry
		case explicitResume = "explicit-resume"
	}

	enum ExplicitZeroRateAction: Equatable {
		case ignore
		case failPlayback
		case pausePlayback
		case suspendRecovery
	}

	static func explicitZeroRateAction(
		itemStatus: AVPlayerItem.Status,
		hasItemError: Bool,
		playerRate: Float,
		ignoredPause: Bool,
		retryPending: Bool,
		seekingForRecovery: Bool,
		pendingVideoEnd: Bool,
		audioInterrupted: Bool,
		pipReplacementStart: PiPReplacementStart? = nil
	) -> ExplicitZeroRateAction {
		if ignoredPause {
			return .ignore
		}
		if itemStatus == .failed || hasItemError {
			return .failPlayback
		}
		guard playerRate == 0 else {
			return .ignore
		}
		if retryPending || seekingForRecovery {
			return .suspendRecovery
		}
		// A deferred replacement has not received Play yet. Once explicitly started,
		// a Pause applies even if the item is still loading.
		if pipReplacementStart == .deferred {
			return .ignore
		}
		if pipReplacementStart == .explicitPlay || itemStatus == .readyToPlay || pendingVideoEnd || audioInterrupted {
			return .pausePlayback
		}
		return .ignore
	}

	static func playbackFailureAction(notFound: Bool, attemptResolved: Bool, retryPending: Bool, isErrorLog: Bool) -> PlaybackFailureAction {
		// A late 404 can replace a pending retry, but a consumed attempt cannot advance twice.
		guard !attemptResolved || retryPending else {
			return .ignore
		}
		if notFound { return .skipNotFound }
		// A non-fatal error-log entry alone must not start ordinary recovery.
		return !attemptResolved && !isErrorLog ? .recover : .ignore
	}

	static func isNotFound(error: NSError?, logErrors: [(domain: String, code: Int)]) -> Bool {
		if logErrors.contains(where: { $0.code == 404 }) { return true }
		var underlying = error
		var visited = Set<ObjectIdentifier>()
		while let current = underlying, visited.insert(ObjectIdentifier(current)).inserted {
			// AVFoundation wraps an HTTP 404 in CoreMedia's resource-not-found error.
			if (current.domain == "CoreMediaErrorDomain" || current.domain == NSOSStatusErrorDomain),
				current.code == -12938 { return true }
			underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError
		}
		return false
	}

	private func skipNotFoundVideo(reason: String, reportedHTTP404: Bool) {
		guard let index = playbackIndex, playbackArticles.indices.contains(index) else {
			// Without the queue identity it is unsafe to mark the displayed article read.
			finishPlaybackSession(reason: "not-found-without-queue-index")
			return
		}
		let article = playbackArticles[index]
		attemptResolved = true
		cancelPiPStartupCheck()
		retryTask?.cancel()
		retryTask = nil
		pendingPlaybackArticle = nil
		appDelegate.resumeDatabaseProcessingIfNecessary()
		markArticles(Set([article]), statusKey: .read, flag: true)
		logPlaybackEvent("Native video recovery", level: .warning, details: "action=skip-not-found reason=\(reason) reported_http_404=\(reportedHTTP404)")
		for (offset, next) in playbackArticles.dropFirst(index + 1).enumerated() {
			if let url = Self.extractFirstVideoURL(from: next.body) {
				// Clear the failed item's rate. A play request during this handoff can be
				// overwritten by AVKit before the replacement is ready.
				logPlaybackEvent("Native video recovery", details: "action=pause-for-replacement next_articleID=\(next.articleID) non_video_skipped=\(offset)")
				player?.pause()
				startNextVideo(next, url: url, source: .skipNotFound)
				return
			}
		}
		finishPlaybackSession(reason: "not-found-no-remaining-video")
	}

	private func startNextVideo(_ article: Article, url: URL, source: PlaybackItemSource = .autoNext) {
		guard canContinuePlayback else {
			logPlaybackEvent("Native video recovery", level: .warning, details: "action=handoff-blocked next_origin=\(source.rawValue) next_articleID=\(article.articleID) \(continuationDiagnosticState)")
			return
		}
		autoplaySession.prepare(article)
		playbackIndex = playbackArticles.firstIndex { $0.articleID == article.articleID && $0.accountID == article.accountID }
		currentArticleID = article.articleID
		pendingPlaybackArticle = article
		playbackURL = url
		resumePosition = 0
		recovery = VideoPlaybackRecovery()
		coordinator?.retainArticleForVideoPlayback(article)
		let item = AVPlayerItem(url: url)
		installPlaybackItem(item, source: source)
		requestPlayback(for: item, waitForPiPReadiness: source == .skipNotFound)
	}

	// MARK: - Private

	private func configuredPlayerViewController() -> AVPlayerViewController {
		if let playerViewController {
			playerViewController.player = player
			return playerViewController
		}

		let playerViewController = AVPlayerViewController()
		self.playerViewController = playerViewController
		pictureInPictureState.withLock { $0 = PictureInPictureState(controllerID: ObjectIdentifier(playerViewController)) }
		playerViewController.player = player
		playerViewController.allowsPictureInPicturePlayback = true
		playerViewController.delegate = self
		if #available(iOS 14.2, *) {
			playerViewController.canStartPictureInPictureAutomaticallyFromInline = true
		}
		swipeDismissGesture.install(on: playerViewController)
		return playerViewController
	}

	private func removePlayerViewController() -> AVPlayerViewController? {
		pictureInPictureState.withLock { $0 = PictureInPictureState() }
		isRestoringUserInterface = false
		let controller = playerViewController
		playerViewController = nil
		return controller
	}

	/// Called once the user has swiped the player off screen. Matches what closing the player
	/// with its own Done button does, minus the dismissal animation that the swipe already played.
	private func dismissByUserSwipe() {
		guard !isPiPActive else {
			return
		}
		finishPlaybackSession(reason: "user-swiped", animated: false)
	}

	private func observePlayerItemEnd(_ item: AVPlayerItem) {
		removeEndObserver()
		observePlaybackDiagnostics(for: item)
		let sessionID = playbackSessionID
		let requestID = playbackRequestID
		endObserver = NotificationCenter.default.addObserver(
			forName: .AVPlayerItemDidPlayToEndTime,
			object: item,
			queue: .main
		) { [weak self, weak item] _ in
			Task { @MainActor in
				guard let self, self.playbackSessionID == sessionID, self.playbackRequestID == requestID,
					!self.attemptResolved, Self.isCurrentPlaybackItem(item, currentItem: self.player?.currentItem) else {
					return
				}
				self.attemptResolved = true
				if let item, item.currentTime().seconds > 0 { self.commitPlaybackProgress() }
				self.consecutiveFailures = 0
				self.handleVideoEnded()
			}
		}
	}

	private func removeEndObserver() {
		if let endObserver {
			NotificationCenter.default.removeObserver(endObserver)
		}
		endObserver = nil
		playerItemStatusObservation?.invalidate()
		playerItemStatusObservation = nil
		playerTimeControlObservation?.invalidate()
		playerTimeControlObservation = nil
		for observer in playbackDiagnosticObservers {
			NotificationCenter.default.removeObserver(observer)
		}
		playbackDiagnosticObservers.removeAll()
	}

	private func observePlaybackDiagnostics(for item: AVPlayerItem) {
		playbackRequestID += 1
		playbackRequestStartUptime = ProcessInfo.processInfo.systemUptime
		let sessionID = playbackSessionID
		let requestID = playbackRequestID
		playerItemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self, weak item] observedItem, change in
			let status = (change.newValue ?? observedItem.status).rawValue
			Task { @MainActor in
				guard let self, let item, self.playbackSessionID == sessionID, self.playbackRequestID == requestID,
					Self.isCurrentPlaybackItem(item, currentItem: self.player?.currentItem) else {
					return
				}
				self.logPlaybackDiagnostics(for: item, event: "item-status-\(status)")
				if item.status == .failed { self.handlePlaybackFailure(item, reason: "item-failed") }
				if item.status == .readyToPlay {
					self.restorePlaybackPosition(for: item)
					self.startPiPReplacementIfReady(trigger: "item-ready")
				}
			}
		}
		playerTimeControlObservation = player?.observe(\.timeControlStatus, options: [.new]) { [weak self, weak item] observedPlayer, change in
			let status = (change.newValue ?? observedPlayer.timeControlStatus).rawValue
			Task { @MainActor in
				guard let self, let item, self.playbackSessionID == sessionID, self.playbackRequestID == requestID,
					Self.isCurrentPlaybackItem(item, currentItem: self.player?.currentItem) else {
					return
				}
				self.logPlaybackDiagnostics(for: item, event: "time-control-\(status)")
				if item.status == .failed {
					self.handlePlaybackFailure(item, reason: "item-failed")
					return
				}
				if self.player?.timeControlStatus == .paused, item.status == .readyToPlay,
					!self.seekingForRecovery, !self.attemptResolved {
					self.recovery.pause()
				}
			}
		}
		let rateReasonKey = AVPlayer.rateDidChangeReasonKey
		let explicitRateReason = AVPlayer.RateDidChangeReason.setRateCalled.rawValue
		let interruptedRateReason = AVPlayer.RateDidChangeReason.audioSessionInterrupted.rawValue
		let rateObserver = NotificationCenter.default.addObserver(forName: AVPlayer.rateDidChangeNotification, object: player, queue: .main) { [weak self, weak item] notification in
			let rateReason = notification.userInfo?[rateReasonKey] as? String
			let explicit = rateReason == explicitRateReason
			let rate = (notification.object as? AVPlayer)?.rate ?? 0
			if (explicit && rate == 0) || rateReason == interruptedRateReason {
				// This observer is on the main queue. Do not let a queued retry beat Pause.
				MainActor.assumeIsolated {
					guard let self, let item, self.playbackSessionID == sessionID, self.playbackRequestID == requestID,
						Self.isCurrentPlaybackItem(item, currentItem: self.player?.currentItem) else {
						return
					}
					self.cancelPiPStartupCheck()
				}
			}
			Task { @MainActor in
				guard let self, let item, self.playbackSessionID == sessionID,
					self.playbackRequestID == requestID,
					Self.isCurrentPlaybackItem(item, currentItem: self.player?.currentItem) else {
					return
				}
				let rateDetails = "observed_rate=\(rate) rate_reason=\(rateReason ?? "none")"
				guard explicit else {
					if rate == 0 {
						self.logPlaybackDiagnostics(for: item, event: "rate-change", details: "\(rateDetails) decision=observe-only")
					}
					return
				}
				if rate == 0 {
					let ignoredPause = self.ignoredPauseRequestID == requestID
					if ignoredPause {
						self.ignoredPauseRequestID = nil
					}
					let decision = Self.explicitZeroRateAction(
						itemStatus: item.status,
						hasItemError: item.error != nil,
						playerRate: self.player?.rate ?? 0,
						ignoredPause: ignoredPause,
						retryPending: self.retryTask != nil,
						seekingForRecovery: self.seekingForRecovery,
						pendingVideoEnd: self.pendingVideoEnd,
						audioInterrupted: self.audioInterrupted,
						pipReplacementStart: self.pipReplacementStart
					)
					self.logPlaybackDiagnostics(for: item, event: "rate-change", details: "\(rateDetails) decision=\(decision) ignored_internal_pause=\(ignoredPause)")
					switch decision {
					case .ignore:
						break
					case .failPlayback:
						self.handlePlaybackFailure(item, reason: "item-failed")
					case .suspendRecovery:
						self.playbackRequested = false
						self.attemptResolved = true
						self.suspendRecovery(reason: "user-paused")
						self.recovery.pause()
					case .pausePlayback:
						self.cancelPiPStartupCheck()
						self.playbackRequested = false
						self.pipReplacementStart = nil
						self.recovery.pause()
					}
				} else {
					self.logPlaybackDiagnostics(for: item, event: "rate-change", details: "\(rateDetails) decision=resume")
					self.handleExplicitPlaybackResume()
				}
			}
		}
		playbackDiagnosticObservers.append(rateObserver)
		let events: [(Notification.Name, String)] = [
			(.AVPlayerItemTimeJumped, "time-jumped"),
			(.AVPlayerItemFailedToPlayToEndTime, "failed-to-end"),
			(.AVPlayerItemNewErrorLogEntry, "error-log"),
			(.AVPlayerItemPlaybackStalled, "stalled")
		]
		for (name, event) in events {
			let observer = NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self, weak item] notification in
				let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
				Task { @MainActor in
					guard let self, let item, self.playbackSessionID == sessionID, self.playbackRequestID == requestID,
						Self.isCurrentPlaybackItem(item, currentItem: self.player?.currentItem) else {
						return
					}
					self.logPlaybackDiagnostics(for: item, event: event, error: error)
					if event == "failed-to-end" || event == "error-log" {
						self.handlePlaybackFailure(item, reason: event, error: error)
					}
					if event == "time-jumped" {
						self.recovery.resetSample(now: ProcessInfo.processInfo.systemUptime, mediaTime: item.currentTime().seconds)
						self.recovery.pause()
					}
				}
			}
			playbackDiagnosticObservers.append(observer)
		}
	}

	private func logPlaybackEvent(_ operation: String, level: ErrorLogLevel = .info, details: String) {
		// The database timestamps asynchronous inserts, which can arrive out of callback order.
		playbackLogSequence += 1
		let elapsed = String(format: "%.1f", (ProcessInfo.processInfo.systemUptime - playbackRequestStartUptime) * 1_000)
		let context = "session=\(playbackSessionID) request=\(playbackRequestID) seq=\(playbackLogSequence) articleID=\(currentArticleID ?? "none") origin=\(playbackItemSource.rawValue) elapsed_ms=\(elapsed) pip=\(isPiPActive) app_state=\(UIApplication.shared.applicationState.rawValue)"
		ArticleMediaLog.log(level, operation: operation, message: "\(context) \(details)")
	}

	private var continuationDiagnosticState: String {
		let (isStopping, restorationRequested) = pictureInPictureState.withLock { ($0.isStopping, $0.restorationRequested) }
		return "auto_next=\(AppDefaults.shared.pipAutoPlayNextVideo) has_coordinator=\(coordinator != nil) quick_settings=\(coordinator?.isArticleQuickSettingsPresented ?? false) pip_stopping=\(isStopping) restoration_requested=\(restorationRequested) restoring_ui=\(isRestoringUserInterface)"
	}

	private var playbackDiagnosticState: String {
		let item = player?.currentItem
		let position = item?.currentTime().seconds ?? .nan
		let positionText = position.isFinite ? String(format: "%.3f", position) : "none"
		let replacement = pipReplacementStart.map { String(describing: $0) } ?? "none"
		return "item_status=\(item?.status.rawValue ?? -1) time_control=\(player?.timeControlStatus.rawValue ?? -1) waiting_reason=\(player?.reasonForWaitingToPlay?.rawValue ?? "none") rate=\(player?.rate ?? 0) position_s=\(positionText)"
			+ " requested=\(playbackRequested) resolved=\(attemptResolved) progress=\(recovery.hasProgress) replacement=\(replacement)"
			+ " recovery_suspended=\(recovery.isSuspended) retry_pending=\(retryTask != nil) startup_check=\(pipStartupCheckTask != nil) seeking=\(seekingForRecovery) pending_end=\(pendingVideoEnd) audio_interrupted=\(audioInterrupted)"
	}

	private func logPlaybackDiagnostics(for item: AVPlayerItem, event: String, error: Error? = nil, details: String = "", level: ErrorLogLevel? = nil) {
		guard Self.isCurrentPlaybackItem(item, currentItem: player?.currentItem) else {
			return
		}
		var message = "event=\(event) \(playbackDiagnosticState)"
		if !details.isEmpty { message += " \(details)" }
		var underlyingError = (error ?? item.error).map { $0 as NSError }
		for depth in 0..<4 {
			guard let currentError = underlyingError else {
				break
			}
			message += " error_\(depth)_domain=\(currentError.domain) error_\(depth)_code=\(currentError.code)"
			underlyingError = currentError.userInfo[NSUnderlyingErrorKey] as? NSError
		}
		if let entry = item.errorLog()?.events.last {
			message += " stream_error_domain=\(entry.errorDomain) stream_error_code=\(entry.errorStatusCode)"
		}
		let inferredLevel: ErrorLogLevel = item.status == .failed || error != nil || event == "failed-to-end" ? .error :
			(event == "error-log" || event == "stalled" ? .warning : .info)
		logPlaybackEvent("Native video state", level: level ?? inferredLevel, details: message)
	}

	private func handleVideoEnded() {
		guard let coordinator else {
			finishPlaybackSession(reason: "end-without-coordinator")
			return
		}

		let pipActive = isPiPActive
		let pipAutoPlayNextVideo = AppDefaults.shared.pipAutoPlayNextVideo
		let continuesInPiP = pipActive && pipAutoPlayNextVideo
		let nextArticle = continuesInPiP ? nextArticleForPlayback(coordinator) : nil
		let nextVideoURL = nextArticle.flatMap { Self.extractFirstVideoURL(from: $0.body) }
		let action = Self.playbackEndAction(
			isPiPActive: pipActive,
			pipAutoPlayNextVideo: pipAutoPlayNextVideo,
			autoGotoNextAfterVideo: AppDefaults.shared.autoGotoNextAfterVideo,
			hasNextVideo: nextVideoURL != nil,
			isArticleNavigationBlocked: coordinator.isArticleQuickSettingsPresented
		)
		logPlaybackEvent("Native video end", details: "action=\(action) next_articleID=\(nextArticle?.articleID ?? "none") next_has_video=\(nextVideoURL != nil) queue_index=\(playbackIndex ?? -1) queue_count=\(playbackArticles.count) \(continuationDiagnosticState)")

		switch action {
		case .playNextVideo:
			if let nextArticle, let nextVideoURL {
				guard !audioInterrupted else {
					// The end notification is already consumed; retain the transition until resumption.
					pendingVideoEnd = true
					logPlaybackEvent("Native video end", details: "action=defer-next reason=audio-interruption")
					return
				}
				Self.logger.info("Swapping to next article video in PiP")
				appDelegate.resumeDatabaseProcessingIfNecessary()
				NotificationActionLog.log(.info, operation: "PiP auto-next", message: "Selecting next article \(nextArticle.articleID); isSuspended=\(AccountManager.shared.isSuspended); appState=\(UIApplication.shared.applicationState.rawValue)")

				startNextVideo(nextArticle, url: nextVideoURL)
				return
			}
		case .selectNextArticle:
			let endedSessionID = playbackSessionID
			let endedRequestID = playbackRequestID
			let selectedArticleID = coordinator.currentArticle?.articleID
			finishPlaybackSession(reason: "select-next-article") { [weak self, weak coordinator] in
				guard let self, let coordinator,
					self.playbackRequestID == endedRequestID,
					coordinator.currentArticle?.articleID == selectedArticleID else {
					return
				}
				ArticleMediaLog.log(.info, operation: "Native video end", message: "session=\(endedSessionID) request=\(endedRequestID) event=dismissal-completed-select-next")
				coordinator.selectNextArticleAfterVideo()
			}
			return
		case .finish:
			break
		}

		finishPlaybackSession(reason: "playback-end")
	}

	enum PlaybackEndAction: Equatable {
		case playNextVideo
		case selectNextArticle
		case finish
	}

	static func playbackEndAction(isPiPActive: Bool, pipAutoPlayNextVideo: Bool, autoGotoNextAfterVideo: Bool, hasNextVideo: Bool, isArticleNavigationBlocked: Bool = false) -> PlaybackEndAction {
		guard !isArticleNavigationBlocked else {
			return .finish
		}
		if isPiPActive && pipAutoPlayNextVideo {
			// The displayed article can lag behind background playback. Never navigate
			// from that stale selection when the playback queue has ended.
			return hasNextVideo ? .playNextVideo : .finish
		}
		return autoGotoNextAfterVideo ? .selectNextArticle : .finish
	}

	static func isCurrentPlaybackItem(_ item: AVPlayerItem?, currentItem: AVPlayerItem?) -> Bool {
		guard let item else {
			return false
		}
		return item === currentItem
	}

	private func nextArticleForPlayback(_ coordinator: SceneCoordinator) -> Article? {
		if let index = playbackIndex {
			return index + 1 < playbackArticles.count ? playbackArticles[index + 1] : nil
		}
		if let currentArticleID, coordinator.currentArticle?.articleID != currentArticleID, let article = coordinator.articleFor(currentArticleID) {
			return coordinator.findNextArticle(article)
		}
		return coordinator.nextArticle
	}

	private func finishPlaybackSession(reason: String, animated: Bool = true, completion: (() -> Void)? = nil) {
		if let item = player?.currentItem {
			logPlaybackDiagnostics(for: item, event: "finish-session", details: "reason=\(reason)")
		}
		cancelRecovery()
		autoplaySession.finish()
		playbackSessionID = UUID()
		pendingPlaybackArticle = nil
		playbackIndex = nil
		playbackURL = nil
		player?.pause()
		player?.replaceCurrentItem(with: nil)
		removeEndObserver()
		currentArticleID = nil
		playbackArticles.removeAll()

		guard !isPiPActive else {
			completion?()
			return
		}
		// Clear the old session before dismissal can make the article visible again.
		// Its completion may immediately start a new playback session.
		guard let finishedController = removePlayerViewController(), finishedController.presentingViewController != nil else {
			completion?()
			return
		}
		finishedController.dismiss(animated: animated, completion: completion)
	}

	private func restoreUserInterface(completionHandler: @escaping @Sendable (Bool) -> Void) {
		guard !isRestoringUserInterface else {
			logPlaybackEvent("Native video PiP", details: "event=restore-result restored=false reason=already-restoring")
			completionHandler(false)
			return
		}

		guard let playerViewController, playerViewController.presentingViewController == nil else {
			let reason = self.playerViewController == nil ? "no-controller" : "already-presented"
			logPlaybackEvent("Native video PiP", details: "event=restore-result restored=true reason=\(reason)")
			startPiPReplacementIfReady(trigger: "restore-already-presented")
			completionHandler(true)
			return
		}

		isRestoringUserInterface = true

		let finish: (Bool, String) -> Void = { restored, reason in
			guard playerViewController === self.playerViewController else {
				completionHandler(false)
				return
			}
			self.isRestoringUserInterface = false
			self.logPiPEvent("restore-result", controller: playerViewController, details: "restored=\(restored) reason=\(reason)")
			if restored {
				self.startPiPReplacementIfReady(trigger: "restore-completed")
			} else {
				self.pictureInPictureState.withLock { $0.restorationRequested = false }
				if !self.isPiPActive, playerViewController.presentingViewController == nil {
					self.finishPlaybackSession(reason: "pip-restore-failed")
				}
			}
			completionHandler(restored)
		}

		guard let coordinator else {
			finish(false, "no-coordinator")
			return
		}
		guard !coordinator.isArticleQuickSettingsPresented else {
			finish(false, "quick-settings-presented")
			return
		}

		if pendingPlaybackArticle == nil, let currentArticleID, let article = coordinator.articleFor(currentArticleID) {
			coordinator.selectArticle(article, animations: [.navigation, .scroll])
		}

		guard let presenter = coordinator.videoPlayerPresenter else {
			finish(false, "no-presenter")
			return
		}

		presenter.present(playerViewController, animated: true) {
			finish(true, "presented")
		}
	}

	func synchronizeArticleAfterForeground() {
		guard pendingPlaybackArticle == nil, isPiPActive, let currentArticleID, let coordinator, !coordinator.isArticleQuickSettingsPresented,
		      let article = coordinator.articleFor(currentArticleID) else {
			return
		}
		coordinator.selectArticle(article, animations: [.navigation, .scroll])
	}
}

// Playback ownership includes a loading or paused item. History only includes real progress.
struct VideoAutoplaySession {
	private struct ArticleIdentity: Hashable {
		let accountID: String
		let articleID: String

		init(_ article: Article) {
			accountID = article.accountID
			articleID = article.articleID
		}
	}

	private var currentArticle: ArticleIdentity?
	private var startedArticles = Set<ArticleIdentity>()

	mutating func begin(_ article: Article) {
		finish()
		prepare(article)
	}

	mutating func prepare(_ article: Article) {
		currentArticle = ArticleIdentity(article)
	}

	mutating func recordProgress() {
		if let currentArticle {
			startedArticles.insert(currentArticle)
		}
	}

	func contains(_ article: Article) -> Bool {
		let identity = ArticleIdentity(article)
		return currentArticle == identity || startedArticles.contains(identity)
	}

	mutating func finish() {
		currentArticle = nil
		startedArticles.removeAll()
	}
}

// Time is supplied by the caller so recovery limits can be tested without sleeps.
nonisolated struct VideoPlaybackRecovery {
	enum Sample: Equatable { case none, progress, healthy, timeout }
	private(set) var retries = 0
	private(set) var recoveryWait: TimeInterval = 0
	private(set) var isSuspended = false
	private(set) var hasProgress = false
	private var lastSample: TimeInterval = 0
	private var lastMediaTime: Double = 0
	private var waitingDuration: TimeInterval = 0
	private var continuousPlayback: TimeInterval = 0

	mutating func startAttempt(now: TimeInterval) {
		isSuspended = false
		waitingDuration = 0
		continuousPlayback = 0
		hasProgress = false
		resetSample(now: now, mediaTime: 0)
	}

	mutating func resetSample(now: TimeInterval, mediaTime: Double) {
		lastSample = now
		lastMediaTime = mediaTime.isFinite ? mediaTime : 0
	}

	mutating func pause() {
		waitingDuration = 0
		continuousPlayback = 0
	}

	mutating func suspend() {
		isSuspended = true
		pause()
	}

	mutating func resume(now: TimeInterval, mediaTime: Double) {
		isSuspended = false
		pause()
		resetSample(now: now, mediaTime: mediaTime)
	}

	mutating func sample(now: TimeInterval, mediaTime: Double, playing: Bool, waiting: Bool) -> Sample {
		// Do not turn time spent suspended by iOS into a burst of recovery actions.
		let elapsed = min(max(now - lastSample, 0), 1)
		let advance = mediaTime - lastMediaTime
		resetSample(now: now, mediaTime: mediaTime)
		if playing, advance > 0, advance <= max(2, elapsed * 4) {
			hasProgress = true
			waitingDuration = 0
			continuousPlayback += elapsed
			return continuousPlayback >= 5 ? .healthy : .progress
		}
		continuousPlayback = 0
		if !playing && !waiting || advance < 0 || advance > max(2, elapsed * 4) {
			waitingDuration = 0
			return .none
		}
		guard !isSuspended else {
			return .none
		}
		waitingDuration += elapsed
		recoveryWait += elapsed
		return waitingDuration >= (hasProgress ? 20 : 15) || recoveryWait >= 60 ? .timeout : .none
	}

	mutating func retryDelay() -> TimeInterval? {
		guard !isSuspended, retries < 2 else {
			return nil
		}
		let delay: TimeInterval = retries == 0 ? 1 : 3
		guard recoveryWait + delay < 60 else {
			return nil
		}
		retries += 1
		recoveryWait += delay
		return delay
	}
}

// MARK: - AVPlayerViewControllerDelegate

extension VideoPlayerManager: AVPlayerViewControllerDelegate {

	private func logPiPEvent(_ event: String, controller: AVPlayerViewController, level: ErrorLogLevel = .info, details: String = "") {
		let presented = controller.presentingViewController != nil
		let context = "event=\(event) controller_current=\(controller === playerViewController) controller_presented=\(presented) \(continuationDiagnosticState) \(playbackDiagnosticState)"
		logPlaybackEvent("Native video PiP", level: level, details: details.isEmpty ? context : "\(context) \(details)")
	}

	nonisolated func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
		guard updatePictureInPictureState(for: playerViewController, {
			$0.isActive = true
			$0.isStopping = false
			$0.restorationRequested = false
		}) else {
			return
		}
		Task { @MainActor in
			Self.logger.info("PiP started")
			logPiPEvent("will-start", controller: playerViewController)
		}
	}

	nonisolated func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
		Task { @MainActor in
			logPiPEvent("did-start", controller: playerViewController)
		}
	}

	nonisolated func playerViewControllerWillStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
		// Block startup retries before the asynchronous delegate work reaches the main actor.
		guard updatePictureInPictureState(for: playerViewController, { $0.isStopping = true }) else {
			return
		}
		Task { @MainActor in
			logPiPEvent("will-stop", controller: playerViewController)
			if playerViewController === self.playerViewController, pictureInPictureState.withLock({ $0.isStopping }) {
				cancelPiPStartupCheck()
			}
		}
	}

	nonisolated func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
		let accepted = updatePictureInPictureState(for: playerViewController, {
			$0.isActive = false
			$0.isStopping = true
		})
		Task { @MainActor in
			guard accepted, playerViewController === self.playerViewController else {
				logPiPEvent("did-stop", controller: playerViewController, details: "ignored=stale-controller")
				return
			}
			guard !isPiPActive else {
				logPiPEvent("did-stop", controller: playerViewController, details: "ignored=pip-restarted")
				return
			}
			Self.logger.info("PiP stopped")
			let restorationRequested = self.pictureInPictureState.withLock { $0.restorationRequested }
			let shouldSuspendRecovery = !restorationRequested || self.pipReplacementStart != .deferred
			let shouldFinish = !restorationRequested && playerViewController.presentingViewController == nil
			let stoppedBeforeProgress = shouldFinish && UIApplication.shared.applicationState == .background
				&& self.pendingPlaybackArticle != nil && !self.recovery.hasProgress
			logPiPEvent("did-stop", controller: playerViewController, level: stoppedBeforeProgress ? .warning : .info,
				details: "finish=\(shouldFinish) suspend_recovery=\(shouldSuspendRecovery) background_handoff_without_progress=\(stoppedBeforeProgress)")
			self.pendingVideoEnd = false
			if shouldSuspendRecovery {
				self.suspendRecovery(reason: "pip-stopped")
			}
			if shouldFinish {
				self.finishPlaybackSession(reason: "pip-stopped")
			}
			appDelegate.suspendApplicationIfNeededAfterPlayback()
		}
	}

	nonisolated func playerViewController(_ playerViewController: AVPlayerViewController, failedToStartPictureInPictureWithError error: any Error) {
		guard updatePictureInPictureState(for: playerViewController, { $0.isActive = false }) else {
			return
		}
		Task { @MainActor in
			Self.logger.error("PiP failed to start: \(error.localizedDescription)")
			let error = error as NSError
			logPiPEvent("failed-to-start", controller: playerViewController, level: .error,
				details: "error_domain=\(error.domain) error_code=\(error.code)")
		}
	}

	nonisolated func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ playerViewController: AVPlayerViewController) -> Bool {
		return true
	}

	nonisolated func playerViewController(_ playerViewController: AVPlayerViewController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping @Sendable (Bool) -> Void) {
		// AVKit can report PiP stopping before the queued restoration task starts.
		guard updatePictureInPictureState(for: playerViewController, { $0.restorationRequested = true }) else {
			completionHandler(false)
			return
		}
		Task { @MainActor in
			guard playerViewController === self.playerViewController else {
				completionHandler(false)
				return
			}
			Self.logger.info("PiP restore requested")
			logPiPEvent("restore-requested", controller: playerViewController)
			restoreUserInterface(completionHandler: completionHandler)
		}
	}

	nonisolated func playerViewController(_ playerViewController: AVPlayerViewController, willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
		Task { @MainActor in
			logPlaybackEvent("Native video dismissal", details: "event=will-end-full-screen controller_current=\(playerViewController === self.playerViewController) restoring=\(isRestoringUserInterface)")
			// A dismissal callback from the finished controller must not tear down
			// the next article's player after automatic navigation.
			if playerViewController === self.playerViewController, !isPiPActive, !isRestoringUserInterface {
				finishPlaybackSession(reason: "full-screen-dismissal")
			}
		}
	}
}
