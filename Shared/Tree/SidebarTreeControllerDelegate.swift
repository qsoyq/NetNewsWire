//
//  SidebarTreeControllerDelegate.swift
//  NetNewsWire
//
//  Created by Brent Simmons on 7/24/16.
//  Copyright © 2016 Ranchero Software, LLC. All rights reserved.
//

import Foundation
import RSTree
import Articles
import Account

@MainActor final class SidebarTreeControllerDelegate: TreeControllerDelegate {
	private var filterExceptions = Set<SidebarItemIdentifier>()
	var isReadFiltered = false
	var isReadFoldersFiltered = false

	func addFilterException(_ feedID: SidebarItemIdentifier) {
		filterExceptions.insert(feedID)
	}

	func resetFilterExceptions() {
		filterExceptions = Set<SidebarItemIdentifier>()
	}

	func treeController(treeController: TreeController, childNodesFor node: Node) -> [Node]? {
		if node.isRoot {
			return childNodesForRootNode(node)
		}
		if node.representedObject is Container {
			return childNodesForContainerNode(node)
		}
		if node.representedObject is SmartFeedsController {
			return childNodesForSmartFeeds(node)
		}
		if node.representedObject is FavoriteFeedsController {
			return childNodesForFavoriteFeeds(node)
		}
		if node.representedObject is FavoriteFeedsFolder {
			return childNodesForFavoriteFeedsFolder(node)
		}

		return nil
	}
}

private extension SidebarTreeControllerDelegate {

	func childNodesForRootNode(_ rootNode: Node) -> [Node]? {
		var topLevelNodes = [Node]()

		let smartFeedsNode = rootNode.existingOrNewChildNode(with: SmartFeedsController.shared)
		smartFeedsNode.canHaveChildNodes = true
		smartFeedsNode.isGroupItem = true
		topLevelNodes.append(smartFeedsNode)

#if os(iOS)
		if FavoriteFeedsController.shared.hasFavorites {
			let favoriteFeedsNode = rootNode.existingOrNewChildNode(with: FavoriteFeedsController.shared)
			favoriteFeedsNode.canHaveChildNodes = true
			favoriteFeedsNode.isGroupItem = true
			topLevelNodes.append(favoriteFeedsNode)
		}
#endif

		topLevelNodes.append(contentsOf: sortedAccountNodes(rootNode))

		return topLevelNodes
	}

	func childNodesForSmartFeeds(_ parentNode: Node) -> [Node] {
		return SmartFeedsController.shared.smartFeeds.compactMap { (feed) -> Node? in
			// All Smart Feeds should remain visible despite the Hide Read Feeds setting
			return parentNode.existingOrNewChildNode(with: feed as AnyObject)
		}
	}

	func childNodesForFavoriteFeeds(_ parentNode: Node) -> [Node] {
		return FavoriteFeedsController.shared.sidebarItems.compactMap { (sidebarItem) -> Node? in
			if let folder = sidebarItem as? FavoriteFeedsFolder {
				if let sidebarItemID = folder.sidebarItemID,
				   !filterExceptions.contains(sidebarItemID),
				   isReadFiltered,
				   folder.unreadCount == 0 {
					return nil
				}
				let folderNode = parentNode.existingOrNewChildNode(with: folder)
				folderNode.canHaveChildNodes = true
				return folderNode
			}
			return parentNode.existingOrNewChildNode(with: sidebarItem as AnyObject)
		}
	}

	func childNodesForFavoriteFeedsFolder(_ parentNode: Node) -> [Node] {
		guard let folder = parentNode.representedObject as? FavoriteFeedsFolder else {
			return []
		}
		return folder.aliases.compactMap { alias -> Node? in
			if let sidebarItemID = alias.sidebarItemID,
			   !filterExceptions.contains(sidebarItemID),
			   isReadFiltered,
			   alias.unreadCount == 0 {
				return nil
			}
			return parentNode.existingOrNewChildNode(with: alias)
		}
	}

	func childNodesForContainerNode(_ containerNode: Node) -> [Node]? {
		let container = containerNode.representedObject as! Container

		var children = [AnyObject]()

		for feed in container.topLevelFeeds {
			if let sidebarItemID = feed.sidebarItemID, !(!filterExceptions.contains(sidebarItemID) && isReadFiltered && feed.unreadCount == 0) {
				children.append(feed)
			}
		}

		if let folders = container.folders {
			for folder in folders {
				if let sidebarItemID = folder.sidebarItemID, !(!filterExceptions.contains(sidebarItemID) && (isReadFiltered || isReadFoldersFiltered) && folder.unreadCount == 0) {
					children.append(folder)
				}
			}
		}

		var existingNodesByObject = [ObjectIdentifier: Node]()
		existingNodesByObject.reserveCapacity(containerNode.childNodes.count)
		for childNode in containerNode.childNodes {
			existingNodesByObject[ObjectIdentifier(childNode.representedObject)] = childNode
		}

		var updatedChildNodes = [Node]()
		updatedChildNodes.reserveCapacity(children.count)
		var seenNodes = Set<ObjectIdentifier>()
		seenNodes.reserveCapacity(children.count)

		for representedObject in children {
			let objectID = ObjectIdentifier(representedObject)
			if let existingNode = existingNodesByObject[objectID] {
				let nodeID = ObjectIdentifier(existingNode)
				if seenNodes.insert(nodeID).inserted {
					updatedChildNodes.append(existingNode)
					continue
				}
			}

			if let newNode = self.createNode(representedObject: representedObject, parent: containerNode) {
				seenNodes.insert(ObjectIdentifier(newNode))
				updatedChildNodes.append(newNode)
			}
		}

		return updatedChildNodes.sortedAlphabeticallyWithFoldersAtEnd()
	}

	func createNode(representedObject: Any, parent: Node) -> Node? {
		if let feed = representedObject as? Feed {
			return createNode(feed: feed, parent: parent)
		}

		if let folder = representedObject as? Folder {
			return createNode(folder: folder, parent: parent)
		}

		if let account = representedObject as? Account {
			return createNode(account: account, parent: parent)
		}

		return nil
	}

	func createNode(feed: Feed, parent: Node) -> Node {
		return parent.createChildNode(feed)
	}

	func createNode(folder: Folder, parent: Node) -> Node {
		let node = parent.createChildNode(folder)
		node.canHaveChildNodes = true
		return node
	}

	func createNode(account: Account, parent: Node) -> Node {
		let node = parent.createChildNode(account)
		node.canHaveChildNodes = true
		node.isGroupItem = true
		return node
	}

	func sortedAccountNodes(_ parent: Node) -> [Node] {
		let nodes = AccountManager.shared.sortedActiveAccounts.compactMap { (account) -> Node? in
			let accountNode = parent.existingOrNewChildNode(with: account)
			accountNode.canHaveChildNodes = true
			accountNode.isGroupItem = true
			return accountNode
		}
		return nodes
	}

	func nodeInArrayRepresentingObject(_ nodes: [Node], _ representedObject: AnyObject) -> Node? {
		for oneNode in nodes {
			if oneNode.representedObject === representedObject {
				return oneNode
			}
		}
		return nil
	}
}
