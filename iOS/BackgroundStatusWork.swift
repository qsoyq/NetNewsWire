import UIKit

/// Owns one background assertion for all overlapping notification and
/// prepare-background work. A late callback can only finish its own run.
@MainActor final class BackgroundStatusWork {
	typealias Expiration = @MainActor @Sendable () -> Void
	typealias Begin = (@escaping Expiration) -> UIBackgroundTaskIdentifier

	private struct Job {
		let task: Task<Void, Never>
		let expire: () -> Void
	}
	private var jobs = [UUID: Job]()
	private var waitTask: Task<Void, Never>?
	private var run: UUID?
	private var assertion = UIBackgroundTaskIdentifier.invalid
	private let begin: Begin
	private let end: (UIBackgroundTaskIdentifier) -> Void

	var count: Int { jobs.count }
	var isWaiting: Bool { run != nil }
	var hasBackgroundTime: Bool { assertion != .invalid }

	init(begin: @escaping Begin = { expire in
		UIApplication.shared.beginBackgroundTask(withName: "Sync article status", expirationHandler: expire)
	}, end: @escaping (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }) {
		self.begin = begin
		self.end = end
	}

	func start(id: UUID, expire: @escaping () -> Void, finished: @escaping () -> Void,
			   operation: @escaping @MainActor () async -> Void) {
		let task = Task { @MainActor in
			guard !Task.isCancelled else { return }
			await operation()
			if jobs.removeValue(forKey: id) != nil {
				finished()
			}
		}
		jobs[id] = Job(task: task, expire: expire)
	}

	func wait(whileBusy: @escaping () -> Bool, completed: @escaping () -> Void, expired: @escaping () -> Void) {
		guard run == nil else { return }
		let id = UUID()
		run = id
		assertion = begin { [weak self] in
			guard let self, self.run == id else { return }
			self.finishRun()
			let interrupted = self.jobs
			self.jobs.removeAll()
			for job in interrupted.values {
				job.task.cancel()
				job.expire()
			}
			expired()
		}
		waitTask = Task { @MainActor [weak self] in
			while let self, self.run == id, !Task.isCancelled {
				if !whileBusy() {
					self.finishRun()
					completed()
					return
				}
				try? await Task.sleep(for: .milliseconds(250))
			}
		}
	}

	private func finishRun() {
		run = nil
		waitTask?.cancel()
		waitTask = nil
		let identifier = assertion
		assertion = .invalid
		if identifier != .invalid {
			end(identifier)
		}
	}
}

@MainActor final class NotificationCompletion {
	private var handler: (() -> Void)?

	init(_ handler: @escaping () -> Void) {
		self.handler = handler
	}

	func finish() {
		let callback = handler
		handler = nil
		callback?()
	}
}
