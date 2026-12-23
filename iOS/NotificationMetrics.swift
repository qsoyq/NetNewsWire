import Foundation
import MetricKit

/// Only export diagnostic categories, numeric codes and stack offsets.
/// Exception messages and unfiltered MetricKit payloads can contain user data.
enum NotificationMetrics {
	@MainActor static func start() {
		#if compiler(>=6.4)
		if #available(iOS 27, *) {
			observe(MetricManager())
			return
		}
		#endif
		MXMetricManager.shared.add(LegacySubscriber.shared)
	}

	static func record(_ message: String) {
		Task { @MainActor in
			NotificationDiagnostics.shared.addReport(message)
		}
	}

	/// Older versions expose the tree as JSON. Retain only UUIDs and numeric
	/// image offsets from the attributed thread for offline symbolication.
	static func legacyFrames(from data: Data) -> String {
		guard data.count <= 512 * 1024,
			  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			  let stacks = root["callStacks"] as? [[String: Any]] else { return "" }
		let thread = stacks.first { $0["threadAttributed"] as? Bool == true } ?? stacks.first
		var frame = (thread?["callStackRootFrames"] as? [[String: Any]])?.first
		var result = [String]()
		for _ in 0..<32 {
			guard let current = frame else { break }
			if let raw = current["binaryUUID"] as? String, let uuid = UUID(uuidString: raw),
			   let offset = current["offsetIntoBinaryTextSegment"] as? NSNumber {
				result.append("\(uuid.uuidString)+\(offset.uint64Value)")
			}
			frame = (current["subFrames"] as? [[String: Any]])?.first
		}
		return result.joined(separator: " ")
	}

	#if compiler(>=6.4)
	@available(iOS 27, *)
	private static func observe(_ manager: MetricManager) {
		Task {
			for await report in manager.diagnosticReports {
				let details: String
				let stack: CallStackTree
				switch report.result {
				case .crash(let crash):
					details = "crash category=\(crash.terminationCategory?.rawValue ?? "unknown") signal=\(crash.signal ?? 0) exception=\(crash.exceptionType ?? 0) code=\(crash.exceptionCode ?? 0)"
					stack = crash.callStackTree
				case .memoryException(let memory):
					details = "memory limit exceeded"
					stack = memory.callStackTree
				case .hang(let hang):
					details = "hang"
					stack = hang.callStackTree
				default:
					continue
				}
				let environment = report.environment
				let thread = stack.callStackThreads.first { $0.threadAttributed == true } ?? stack.callStackThreads.first
				var frame = thread?.rootFrames.first
				var frames = [String]()
				while let current = frame, frames.count < 32 {
					if let uuid = current.binaryUUID, let offset = current.offsetIntoBinaryTextSegment {
						frames.append("\(uuid)+\(offset)")
					}
					frame = current.subFrames.first
				}
				record("\(report.timeRange.start) pid=\(environment.pid ?? 0) build=\(environment.applicationBuildVersion) \(details)\n\(frames.joined(separator: " "))")
			}
		}
		Task {
			for await report in manager.metricReports {
				for interval in report.intervalEntries where interval.states.isEmpty {
					for case .backgroundTermination(let exits) in interval.values {
						record("\(report.timeRange) background totals: memoryLimit=\(exits.memoryLimitTerminationCount) pressure=\(exits.systemPressureTerminationCount) watchdog=\(exits.watchdogTerminationCount) timeout=\(exits.taskTimeoutTerminationCount)")
					}
				}
			}
		}
	}
	#endif
}

#if compiler(>=6.4)
@available(iOS, introduced: 17, obsoleted: 27)
#endif
private final class LegacySubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
	static let shared = LegacySubscriber()

	func didReceive(_ payloads: [MXDiagnosticPayload]) {
		for payload in payloads {
			for crash in payload.crashDiagnostics ?? [] {
				let reason = crash.terminationReason?.lowercased() ?? ""
				let watchdog = reason.contains("0x8badf00d") || reason.contains("watchdog")
				let frames = NotificationMetrics.legacyFrames(from: crash.callStackTree.jsonRepresentation())
				NotificationMetrics.record("\(payload.timeStampBegin) build=\(crash.applicationVersion) crash signal=\(crash.signal?.intValue ?? 0) exception=\(crash.exceptionType?.intValue ?? 0) code=\(crash.exceptionCode?.intValue ?? 0)\(watchdog ? " watchdog" : "")\n\(frames)")
			}
			for hang in payload.hangDiagnostics ?? [] {
				NotificationMetrics.record("\(payload.timeStampBegin) hang seconds=\(hang.hangDuration.converted(to: .seconds).value)")
			}
		}
	}

	func didReceive(_ payloads: [MXMetricPayload]) {
		for payload in payloads {
			guard let exits = payload.applicationExitMetrics?.backgroundExitData else { continue }
			NotificationMetrics.record("\(payload.timeStampBegin) – \(payload.timeStampEnd) background totals: memoryLimit=\(exits.cumulativeMemoryResourceLimitExitCount) pressure=\(exits.cumulativeMemoryPressureExitCount) watchdog=\(exits.cumulativeAppWatchdogExitCount) timeout=\(exits.cumulativeBackgroundTaskAssertionTimeoutExitCount)")
		}
	}
}
