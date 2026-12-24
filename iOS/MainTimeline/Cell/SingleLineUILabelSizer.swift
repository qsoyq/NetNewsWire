//
//  SingleLineUILabelSizer.swift
//  NetNewsWire-iOS
//
//  Created by Brent Simmons on 2/19/18.
//  Copyright © 2018 Ranchero Software. All rights reserved.
//

import UIKit

// Get the size of a UILabel configured with a specific font. Uses a cache. Main thread only.

@MainActor final class SingleLineUILabelSizer {

	let font: UIFont
	private let attributes: [NSAttributedString.Key: Any]
	private var cache = [String: CGSize]()
	private static let maxEntriesPerFont = 1000

	init(font: UIFont) {
		self.font = font
		self.attributes = [.font: font]
	}

	func size(for text: String) -> CGSize {
		if let cachedSize = cache[text] {
			return cachedSize
		}
		if text.isEmpty {
			let emptySize = CGSize(width: 0, height: ceil(font.lineHeight))
			cache[text] = emptySize
			return emptySize
		}
		// Single CoreText measurement pass computes both width and height together.
		let constraintRect = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
		let boundingBox = text.boundingRect(with: constraintRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes, context: nil)
		let calculatedSize = CGSize(width: ceil(boundingBox.width), height: ceil(boundingBox.height))
		if cache.count >= Self.maxEntriesPerFont {
			cache.removeAll(keepingCapacity: true)
		}
		cache[text] = calculatedSize
		return calculatedSize
	}

	private static var sizers = [UIFont: SingleLineUILabelSizer]()

	static func sizer(for font: UIFont) -> SingleLineUILabelSizer {
		if let cachedSizer = sizers[font] {
			return cachedSizer
		}
		let newSizer = SingleLineUILabelSizer(font: font)
		sizers[font] = newSizer
		return newSizer
	}

	static func size(for text: String, font: UIFont) -> CGSize {
		sizer(for: font).size(for: text)
	}

	static func emptyCache() {
		sizers = [UIFont: SingleLineUILabelSizer]()
	}
}
