import Foundation

/// The refresh, notification and large-queue send paths share one sender per
/// account. An arrival during the network request may have queued new rows.
@MainActor final class ReaderAPIStatusSender {
	private var sending = false
	private var needsAnotherPass = false
	private var waiters = [UUID: CheckedContinuation<Int, Error>]()

	func send(_ upload: () async throws -> Int) async throws -> Int {
		try Task.checkCancellation()
		if sending {
			needsAnotherPass = true
			// A notification can expire while waiting on a foreground refresh.
			// Release its task without cancelling the other caller's upload.
			let id = UUID()
			let count = try await withTaskCancellationHandler {
				try await withCheckedThrowingContinuation { waiters[id] = $0 }
			} onCancel: {
				Task { @MainActor [weak self] in
					self?.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
				}
			}
			try Task.checkCancellation()
			return count
		}

		sending = true
		defer {
			waiters.removeAll()
			sending = false
		}
		do {
			var total = 0
			repeat {
				needsAnotherPass = false
				try Task.checkCancellation()
				total += try await upload()
			} while needsAnotherPass

			for waiter in waiters.values {
				waiter.resume(returning: total)
			}
			return total
		} catch {
			for waiter in waiters.values {
				waiter.resume(throwing: error)
			}
			throw error
		}
	}
}
