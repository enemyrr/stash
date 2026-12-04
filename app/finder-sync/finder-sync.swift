import AppKit
import FinderSync

/// Adds Keep on This Mac to the context menu of items on mounted Stash drives. The FSKit module does the work
/// when the menu sets or removes the keep attribute.
final class FinderSync: FIFinderSync {
	override init() {
		super.init()
		let center = NSWorkspace.shared.notificationCenter
		for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
			center.addObserver(self, selector: #selector(watchDrives), name: name, object: nil)
		}
		watchDrives()
	}

	/// Watches every mounted Stash drive, read from the mount table.
	@objc private func watchDrives() {
		var mounts: UnsafeMutablePointer<statfs>?
		let count = Int(getmntinfo(&mounts, MNT_NOWAIT))
		let drives = UnsafeBufferPointer(start: mounts, count: count)
			.filter { Self.string($0.f_fstypename) == "stashfs" }
			.map { URL(filePath: Self.string($0.f_mntonname), directoryHint: .isDirectory) }
		FIFinderSyncController.default().directoryURLs = Set(drives)
	}

	override func menu(for menuKind: FIMenuKind) -> NSMenu? {
		guard menuKind == .contextualMenuForItems, let urls = FIFinderSyncController.default().selectedItemURLs(),
			!urls.isEmpty
		else { return nil }
		let states = urls.map(KeepAttribute.state)
		let isKept = !states.contains(nil)
		// An item kept through its folder can only be unkept with that folder.
		let canToggle = !isKept || !states.contains(.inherited)
		let menu = NSMenu()
		let item = menu.addItem(withTitle: "Keep on This Mac", action: canToggle ? #selector(toggleKeep) : nil, keyEquivalent: "")
		item.state = isKept ? .on : .off
		item.isEnabled = canToggle
		return menu
	}

	@objc private func toggleKeep(_ sender: NSMenuItem) {
		guard let urls = FIFinderSyncController.default().selectedItemURLs() else { return }
		let keep = urls.contains { KeepAttribute.state(of: $0) == nil }
		for url in urls {
			do {
				try KeepAttribute.set(keep, on: url)
			} catch {
				return Self.showFailure(error, keeping: keep, url)
			}
		}
	}

	private static func showFailure(_ error: any Error, keeping keep: Bool, _ url: URL) {
		let alert = NSAlert()
		alert.messageText = keep
			? "Stash can’t keep “\(url.lastPathComponent)” on this Mac."
			: "Stash can’t stop keeping “\(url.lastPathComponent)” on this Mac."
		alert.informativeText = (error as? POSIXError)?.code == .ENOSPC
			? "It doesn’t fit in the drive’s cache, together with the files waiting to upload."
			: error.localizedDescription
		NSApp.activate()
		alert.runModal()
	}

	private static func string<T>(_ characters: T) -> String {
		withUnsafeBytes(of: characters) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
	}
}
