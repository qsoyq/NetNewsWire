//
//  MemoryPressureMonitor.swift
//  RSCore
//
//  Created by Brent Simmons on 3/7/26.
//

import Foundation
import Dispatch

/// Observes GCD memory pressure events on macOS and iOS.
/// Posts `.lowMemory` on warning or critical memory pressure before Jetsam kills the process.
public final class MemoryPressureMonitor: Sendable {
	public static let shared = MemoryPressureMonitor()

	private let source: DispatchSourceMemoryPressure

	init() {
		source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
		source.setEventHandler {
			AppNotification.postLowMemory()
		}
	}

	public func start() {
		source.activate()
	}
}
