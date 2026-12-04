import AppKit
import LocalStore

/// The menu bar icon. The menu is built from the store each time it opens.
@MainActor
final class StatusItem: NSObject, NSMenuDelegate {
	private let store: DriveStore
	private let openSettings: () -> Void
	private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
	/// Each drive's status line, progress bar, and pause item in the open menu.
	private var rows: [(drive: DriveConfig, title: NSMenuItem, progress: ProgressItem, pause: ActionItem)] = []
	/// Each drive's uploaded bytes over the last `speedWindow`, kept between menu openings.
	private var samples: [UUID: [(date: Date, bytes: Int64)]] = [:]
	private static let speedWindow: TimeInterval = 20
	private var refreshTimer: Timer?
	private var symbol = "folder.fill"
	/// How far the folder icon is open, from 0 to 1, and the timer moving it.
	private var openness: CGFloat = 0
	private var openTimer: Timer?

	init(store: DriveStore, openSettings: @escaping () -> Void) {
		self.store = store
		self.openSettings = openSettings
		super.init()
		let menu = NSMenu()
		menu.delegate = self
		item.menu = menu
		updateIcon()
	}

	private func updateIcon() {
		symbol = withObservationTracking {
			if store.drives.isEmpty { "folder" }
			else if store.drives.allSatisfy({ store.mountPoints[$0.id] != nil }) { "folder.fill" }
			else { "folder.badge.minus" }
		} onChange: { [weak self] in
			Task { @MainActor in self?.updateIcon() }
		}
		showIcon()
	}

	/// Only the mounted folder opens. The other states keep their symbol.
	private func showIcon() {
		item.button?.image = symbol == "folder.fill"
			? FolderIcon.image(openness: 1 - pow(1 - openness, 3))
			: NSImage(systemSymbolName: symbol, accessibilityDescription: "Stash")
	}

	/// Opens or closes the folder icon over 0.2 s.
	private func animateFolder(open: Bool) {
		openTimer?.invalidate()
		let step: CGFloat = (open ? 1 : -1) / 12
		let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
			MainActor.assumeIsolated {
				guard let self else { return timer.invalidate() }
				self.openness = min(max(self.openness + step, 0), 1)
				self.showIcon()
				if self.openness == (open ? 1 : 0) { timer.invalidate() }
			}
		}
		RunLoop.main.add(timer, forMode: .common)
		openTimer = timer
	}

	func menuNeedsUpdate(_ menu: NSMenu) {
		store.refresh()
		menu.removeAllItems()
		rows = []
		for drive in store.drives {
			let title = menu.addItem(withTitle: drive.name, action: nil, keyEquivalent: "")
			let progress = ProgressItem()
			menu.addItem(progress)
			let pause = ActionItem("Pause Uploads") {
				try? LocalStore.setUploadPaused(!LocalStore.isUploadPaused(in: drive.storeURL), in: drive.storeURL)
			}
			menu.addItem(pause)
			rows.append((drive, title, progress, pause))
			if let mountPoint = store.mountPoints[drive.id] {
				menu.addItem(ActionItem("Eject") { Task { await self.store.eject(drive) } })
				menu.addItem(ActionItem("Open in Finder") { NSWorkspace.shared.open(mountPoint) })
			} else {
				menu.addItem(ActionItem("Mount") { self.store.mount(drive) })
			}
			menu.addItem(.separator())
		}
		if store.drives.isEmpty {
			menu.addItem(ActionItem("Add Drive…", handler: openSettings))
			menu.addItem(.separator())
		} else {
			menu.addItem(ActionItem("Settings…", key: ",", handler: openSettings))
		}
		menu.addItem(ActionItem("Quit Stash", key: "q") { NSApp.terminate(nil) })
		updateRows()
	}

	/// Refreshes the upload status every second while the menu is open.
	func menuWillOpen(_ menu: NSMenu) {
		animateFolder(open: true)
		let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
			MainActor.assumeIsolated { self?.updateRows() }
		}
		RunLoop.main.add(timer, forMode: .common)
		refreshTimer = timer
	}

	func menuDidClose(_ menu: NSMenu) {
		animateFolder(open: false)
		refreshTimer?.invalidate()
		refreshTimer = nil
	}

	/// Reads each drive's upload batch from its store. Moves and deletes don't count.
	/// The bar shows the share of the batch that has been uploaded, by bytes when there are any.
	private func updateRows() {
		let now = Date()
		for row in rows {
			let isMounted = store.mountPoints[row.drive.id] != nil
			let isPaused = LocalStore.isUploadPaused(in: row.drive.storeURL)
			row.pause.title = isPaused ? "Resume Uploads" : "Pause Uploads"
			let progress = try? LocalStore.uploadProgress(in: row.drive.storeURL)
			let speed = progress.flatMap { uploadSpeed(row.drive.id, uploaded: $0.uploadedBytes, at: now) }
			row.title.title = "\(row.drive.name) — \(Self.status(progress, isMounted: isMounted, isPaused: isPaused, speed: speed))"
			guard let progress, progress.pendingFiles > 0 else {
				row.progress.isHidden = true
				continue
			}
			row.progress.isHidden = !isMounted
			row.progress.value = progress.totalBytes > 0
				? Double(progress.uploadedBytes) / Double(progress.totalBytes)
				: Double(progress.uploadedFiles) / Double(progress.totalFiles)
		}
	}

	/// Records a sample and returns bytes per second over the window, or nil until some bytes were uploaded in it.
	private func uploadSpeed(_ id: UUID, uploaded bytes: Int64, at now: Date) -> Double? {
		// A smaller count means a new batch started.
		var recent = samples[id, default: []].filter { now.timeIntervalSince($0.date) <= Self.speedWindow && $0.bytes <= bytes }
		recent.append((now, bytes))
		samples[id] = recent
		guard let first = recent.first, now.timeIntervalSince(first.date) >= 3, bytes > first.bytes else { return nil }
		return Double(bytes - first.bytes) / now.timeIntervalSince(first.date)
	}

	/// Without progress, it shows only whether the drive is mounted. Parts that aren't known yet are left out.
	private static func status(_ progress: UploadProgress?, isMounted: Bool, isPaused: Bool, speed: Double?) -> String {
		guard let progress else { return isMounted ? "Mounted" : "Not mounted" }
		let count = progress.pendingFiles
		let files = count == 1 ? "1 file" : "\(count.formatted()) files"
		if !isMounted { return count > 0 ? "Not mounted · \(files) waiting" : "Not mounted" }
		if isPaused { return count > 0 ? "Paused · \(files) waiting" : "Paused" }
		guard count > 0 else { return "Up to date" }
		var parts = ["Uploading \(files)"]
		if progress.totalBytes > 0 { parts.append("\(size(progress.uploadedBytes)) of \(size(progress.totalBytes))") }
		if let speed {
			parts.append("\(size(Int64(speed)))/s")
			parts.append(remaining(Double(progress.pendingBytes) / speed))
		}
		return parts.joined(separator: " · ")
	}

	private static func size(_ bytes: Int64) -> String {
		bytes.formatted(.byteCount(style: .file, spellsOutZero: false))
	}

	/// Rounded up to minutes, or to hours from 90 minutes.
	private static func remaining(_ seconds: Double) -> String {
		let minutes = (seconds / 60).rounded(.up)
		return minutes < 90 ? "~\(max(Int(minutes), 1)) min" : "~\(Int((seconds / 3600).rounded())) hr"
	}
}

/// The menu bar folder: `folder.fill`, opened by `openness` from 0 (closed) to 1.
/// Opening keeps the symbol's back panel and swings its front panel forward: sheared right, lowered, and turned clockwise.
private enum FolderIcon {
	private static let symbol = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "Stash")!
	// Measured on the 18×14 pt symbol, in points from the bottom.
	private static let lineTop: CGFloat = 10.3, lineBottom: CGFloat = 9.3, bottom: CGFloat = 1
	private static let minX: CGFloat = 1.9, maxX: CGFloat = 16, radius: CGFloat = 1.8
	private static let shear: CGFloat = 0.3, squash: CGFloat = 0.28, angle: CGFloat = 5, narrow: CGFloat = 0.1

	static func image(openness t: CGFloat) -> NSImage {
		guard t > 0 else { return symbol }
		let image = NSImage(size: symbol.size, flipped: false) { bounds in
			guard let context = NSGraphicsContext.current?.cgContext else { return false }
			context.beginTransparencyLayer(auxiliaryInfo: nil)
			// The back panel: the symbol above its inset line, and a solid body below it.
			context.saveGState()
			context.clip(to: CGRect(x: 0, y: lineTop, width: bounds.width, height: bounds.height - lineTop))
			symbol.draw(in: bounds)
			context.restoreGState()
			context.setFillColor(.black)
			context.addPath(CGPath(
				roundedRect: CGRect(x: minX, y: bottom, width: maxX - minX, height: lineTop + 0.6 - bottom),
				cornerWidth: radius, cornerHeight: radius, transform: nil))
			context.fillPath()
			// The front panel, cut free with a gap.
			let front = frontPath(openness: t)
			context.setBlendMode(.clear)
			context.setLineWidth(2 * 0.9 * min(t * 3, 1))
			context.setLineJoin(.round)
			context.addPath(front)
			context.strokePath()
			context.setBlendMode(.normal)
			context.addPath(front)
			context.fillPath()
			context.endTransparencyLayer()
			return true
		}
		image.isTemplate = true
		image.accessibilityDescription = "Stash"
		return image
	}

	/// The front panel's outline, swung open around its bottom left corner.
	private static func frontPath(openness t: CGFloat) -> CGPath {
		let width = (maxX - minX) * (1 - narrow * t), height = lineBottom - bottom
		let transform = CGAffineTransform(a: 1, b: 0, c: shear * t, d: 1 - squash * t, tx: 0, ty: 0)
			.concatenating(CGAffineTransform(rotationAngle: -angle * t * .pi / 180))
			.concatenating(CGAffineTransform(translationX: minX, y: bottom))
		let corners = [
			(CGPoint(x: 0, y: height), 0.8), (CGPoint(x: width, y: height), 0.8),
			(CGPoint(x: width, y: 0), radius), (CGPoint(x: 0, y: 0), radius),
		]
		let path = CGMutablePath()
		path.move(to: CGPoint(x: 0, y: height / 2), transform: transform)
		for (index, corner) in corners.enumerated() {
			let next = corners[(index + 1) % corners.count].0
			path.addArc(tangent1End: corner.0, tangent2End: next, radius: corner.1, transform: transform)
		}
		path.closeSubpath()
		return path
	}
}

/// A progress bar the width of the menu.
private final class ProgressItem: NSMenuItem {
	private let bar = NSProgressIndicator()

	var value: Double {
		get { bar.doubleValue }
		set { bar.doubleValue = newValue }
	}

	init() {
		super.init(title: "", action: nil, keyEquivalent: "")
		let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 16))
		container.autoresizingMask = .width
		bar.style = .bar
		bar.controlSize = .small
		bar.isIndeterminate = false
		bar.minValue = 0
		bar.maxValue = 1
		bar.frame = NSRect(x: 14, y: 2, width: 212, height: 12)
		bar.autoresizingMask = .width
		container.addSubview(bar)
		view = container
	}

	required init(coder: NSCoder) { fatalError() }
}

private final class ActionItem: NSMenuItem {
	private let handler: () -> Void

	init(_ title: String, key: String = "", handler: @escaping () -> Void) {
		self.handler = handler
		super.init(title: title, action: #selector(run), keyEquivalent: key)
		target = self
	}

	required init(coder: NSCoder) { fatalError() }

	@objc private func run() { handler() }
}
