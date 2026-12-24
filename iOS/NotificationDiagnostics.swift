import Foundation
import Combine
import UIKit
import os
import RSCore
import ErrorLog

/// A small, durable trail independent of Error Log's filtering and async writes.
/// No article IDs, account IDs, URLs, payloads or localized error messages go to disk.
@MainActor final class NotificationDiagnostics: ObservableObject {
	static let shared = NotificationDiagnostics(directory: AppConfig.dataFolder)
	private static let logger = Logger(subsystem: Logger.nnwSubsystem, category: "NotificationDiagnostics")

	private struct Journal: Codable {
		var pending = [String: String]()
		var events = [String]()
		var interrupted = [String]()
		var needsAttention = false
	}

	private let file: URL
	private let reportsFile: URL
	private let session = UUID().uuidString.prefix(8)
	private let formatter = ISO8601DateFormatter()
	private struct Action {
		let account: String
		let token: String
		let name: String
		let start = ProcessInfo.processInfo.systemUptime
	}

	private var active = [UUID: Action]()
	private var started = false
	@Published private var journal = Journal()
	@Published private var reports = [String]()
	@Published private(set) var writeFailed = false

	init(directory: URL) {
		file = directory.appendingPathComponent("NotificationActions.json")
		reportsFile = directory.appendingPathComponent("NotificationReports.json")
		formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
	}

	func start() {
		guard !started else { return }
		started = true
		if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Journal.self, from: data) {
			journal = saved
		}
		if let data = try? Data(contentsOf: reportsFile), let saved = try? JSONDecoder().decode([String].self, from: data) {
			reports = saved
		}
		let hadPending = !journal.pending.isEmpty
		if hadPending {
			journal.interrupted = Array((journal.interrupted + journal.pending.values.sorted()).suffix(24))
			journal.pending.removeAll()
			journal.needsAttention = true
		}
		let info = Bundle.main.infoDictionary
		let version = info?["CFBundleShortVersionString"] as? String ?? "?"
		let build = info?["CFBundleVersion"] as? String ?? "?"
		let commit = info?["NNWGitCommit"] as? String ?? "?"
		let launchMessage = "launch version=\(version) build=\(build) commit=\(commit) iOS=\(UIDevice.current.systemVersion)"
		if hadPending || Platform.isRunningUnitTests {
			event(launchMessage)
		} else {
			append(entry(launchMessage), saveImmediately: false)
			// Persist the routine launch marker asynchronously after first frame instead of
			// stalling AppDelegate.init with a synchronous atomic write.
			let snapshot = journal
			let destination = file
			Task.detached(priority: .utility) {
				try? JSONEncoder().encode(snapshot).write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
			}
		}
	}

	var needsAttention: Bool { journal.needsAttention }
	var hasInterruption: Bool { !journal.interrupted.isEmpty }
	var hasData: Bool { !journal.events.isEmpty || hasInterruption || !reports.isEmpty }

	func acknowledge() {
		guard needsAttention else { return }
		journal.needsAttention = false
		save()
	}

	func begin(_ id: UUID, account: String, action: String) {
		let token = active.values.first { $0.account == account }?.token ?? String(UUID().uuidString.prefix(8))
		active[id] = Action(account: account, token: token, name: action)
		stage(id, "received")
	}

	func stage(_ id: UUID, _ phase: String, _ detail: String = "") {
		guard let job = active[id] else { return }
		let elapsed = Int((ProcessInfo.processInfo.systemUptime - job.start) * 1000)
		let line = entry("op=\(id.uuidString.prefix(8)) action=\(job.name) batch=\(job.token) \(phase) \(detail) elapsed_ms=\(elapsed)")
		journal.pending[id.uuidString] = line
		append(line)
	}

	func progress(account: String, phase: String, page: Int, count: Int) {
		guard let job = active.values.first(where: { $0.account == account }) else { return }
		// Avoid a synchronous file rewrite for every page of a large account.
		guard page <= 1 || page.isMultiple(of: 10) else { return }
		let paging = page > 0 ? " page=\(page)" : ""
		event("batch=\(job.token) \(phase)\(paging) count=\(count)")
	}

	func finish(_ id: UUID, outcome: String, saveImmediately: Bool = true) {
		guard let job = active.removeValue(forKey: id) else { return }
		let elapsed = Int((ProcessInfo.processInfo.systemUptime - job.start) * 1000)
		journal.pending[id.uuidString] = nil
		append(entry("op=\(id.uuidString.prefix(8)) action=\(job.name) batch=\(job.token) \(outcome) elapsed_ms=\(elapsed)"), saveImmediately: saveImmediately)
	}

	func event(_ message: String) {
		append(entry(message))
	}

	func addReport(_ text: String) {
		let summary = String(text.prefix(4096))
		guard !reports.contains(summary) else { return }
		reports = Array((reports + [summary]).suffix(8))
		write(reports, to: reportsFile)
	}

	var text: String {
		var lines = ["NetNewsWire — Notification Diagnostics"]
		if writeFailed { lines.append("Some diagnostic records could not be saved.") }
		if hasInterruption {
			lines += ["Unfinished operations on prior launch(es). Exit cause unknown."] + journal.interrupted
		}
		lines += ["Recent events (UTC)"] + journal.events
		if !reports.isEmpty {
			lines += ["MetricKit (separate system evidence, not attributed to a specific action)"] + reports
		}
		return lines.joined(separator: "\n")
	}

	func exportFile() throws -> URL {
		try ErrorLogTextFormatter.writeDiagnosticsFile(entries: [], header: text)
	}

	func clear() {
		journal = Journal(pending: journal.pending)
		reports = []
		writeFailed = false
		write(reports, to: reportsFile)
		save()
	}

	private func entry(_ message: String) -> String {
		let footprint = Self.footprint().map { String($0 / 1_048_576) } ?? "?"
		let available = os_proc_available_memory() / 1_048_576
		return "\(formatter.string(from: Date())) session=\(session) pid=\(ProcessInfo.processInfo.processIdentifier) \(message) active=\(active.count) footprint_MiB=\(footprint) available_MiB=\(available)"
	}

	private static func footprint() -> UInt64? {
		var info = task_vm_info_data_t()
		var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
		let result = withUnsafeMutablePointer(to: &info) { pointer in
			pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
				task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
			}
		}
		return result == KERN_SUCCESS ? info.phys_footprint : nil
	}

	private func append(_ line: String, saveImmediately: Bool = true) {
		journal.events.append(line)
		if journal.events.count > 64 { journal.events.removeFirst() }
		if saveImmediately { save() }
	}

	private func save() {
		write(journal, to: file)
	}

	private func write<T: Encodable>(_ value: T, to url: URL) {
		do {
			try JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
		} catch {
			writeFailed = true
			Self.logger.error("Failed to persist notification diagnostics: \(error.localizedDescription)")
		}
	}
}
