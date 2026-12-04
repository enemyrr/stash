// Draws the app icon and the volume icon with Core Graphics.
// Run from app/: swift scripts/make-icons.swift
import AppKit
import CoreGraphics

let appIconSet = "app/Assets.xcassets/AppIcon.appiconset"
let volumeIcon = "extension/VolumeIcon.icns"

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
	CGColor(
		srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255,
		alpha: alpha)
}

func linear(_ context: CGContext, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
	let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)!
	context.drawLinearGradient(gradient, start: from, end: to, options: [])
}

/// The folder's shape: a back panel with a tab, and a front panel that covers its lower part.
/// `pixels` is the output size, so the tab and the gap keep at least one device pixel at 16 and 32 px.
struct Folder {
	let rect: CGRect
	let pixels: CGFloat

	init(rect: CGRect, pixels: CGFloat) {
		self.pixels = pixels
		self.rect = pixels <= 64 ? Folder.snap(rect, 1024 / pixels) : rect
	}

	/// Rounds `rect` to whole device pixels, so small sizes render sharp edges instead of gray rows.
	static func snap(_ rect: CGRect, _ unit: CGFloat) -> CGRect {
		let minX = (rect.minX / unit).rounded() * unit, minY = (rect.minY / unit).rounded() * unit
		let maxX = (rect.maxX / unit).rounded() * unit, maxY = (rect.maxY / unit).rounded() * unit
		return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
	}

	var unit: CGFloat { 1024 / pixels }
	/// Rounds a length to whole device pixels at small sizes, and keeps it at least one pixel.
	func length(_ fraction: CGFloat) -> CGFloat {
		let value = rect.height * fraction
		return pixels <= 64 ? max((value / unit).rounded(), 1) * unit : value
	}

	var radius: CGFloat { rect.height * 0.1 }
	var tabHeight: CGFloat { length(0.13) }
	var gap: CGFloat { length(0.035) }
	var front: CGRect {
		CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height - tabHeight - length(0.09) - gap)
	}
	var frontPath: CGPath { CGPath(roundedRect: front, cornerWidth: radius, cornerHeight: radius, transform: nil) }

	/// The back panel's outline: the tab on the top left slopes down into the panel's top edge.
	var back: CGPath {
		let tabBottom = rect.maxY - tabHeight, tabEnd = rect.minX + rect.width * 0.38
		let path = CGMutablePath()
		path.move(to: CGPoint(x: rect.minX, y: rect.minY + radius))
		path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: tabEnd, y: rect.maxY), radius: radius * 0.8)
		path.addArc(
			tangent1End: CGPoint(x: tabEnd, y: rect.maxY), tangent2End: CGPoint(x: tabEnd + tabHeight, y: tabBottom), radius: radius * 0.5)
		path.addArc(
			tangent1End: CGPoint(x: tabEnd + tabHeight, y: tabBottom), tangent2End: CGPoint(x: rect.maxX, y: tabBottom), radius: radius * 0.5)
		path.addArc(tangent1End: CGPoint(x: rect.maxX, y: tabBottom), tangent2End: CGPoint(x: rect.maxX, y: rect.minY), radius: radius)
		path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: radius)
		path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: radius)
		path.closeSubpath()
		return path
	}
}

/// The app icon's folder: a flat near-black glyph with a gap cut between the back and the front panel.
func drawFolderGlyph(_ context: CGContext, _ folder: Folder) {
	context.beginTransparencyLayer(auxiliaryInfo: nil)
	context.setFillColor(color(0x1C1C1E))
	context.addPath(folder.back)
	context.fillPath()
	context.setBlendMode(.destinationOut)
	let cut = folder.front.insetBy(dx: -folder.gap, dy: -folder.gap)
	context.addPath(CGPath(roundedRect: cut, cornerWidth: folder.radius + folder.gap, cornerHeight: folder.radius + folder.gap, transform: nil))
	context.fillPath()
	context.setBlendMode(.normal)
	context.addPath(folder.frontPath)
	context.fillPath()
	context.endTransparencyLayer()
}

/// The volume icon's folder: a near-black object in the app icon's palette, with the front panel lighter than the back.
func drawFolderObject(_ context: CGContext, _ folder: Folder) {
	let rect = folder.rect
	context.saveGState()
	context.setShadow(offset: CGSize(width: 0, height: -rect.height * 0.04), blur: rect.height * 0.1, color: color(0x000000, 0.35))
	context.beginTransparencyLayer(auxiliaryInfo: nil)
	context.setFillColor(color(0x1C1C1E))
	context.addPath(folder.back)
	context.fillPath()
	context.addPath(folder.frontPath)
	context.fillPath()
	context.endTransparencyLayer()
	context.restoreGState()

	for (path, colors) in [(folder.back, [0x2A2A2C, 0x1C1C1E]), (folder.frontPath, [0x48484A, 0x2C2C2E])] {
		let bounds = path.boundingBox
		context.saveGState()
		context.addPath(path)
		context.clip()
		linear(context, colors.map { color(UInt32($0)) }, from: CGPoint(x: 0, y: bounds.maxY), to: CGPoint(x: 0, y: bounds.minY))
		if folder.pixels >= 64 {
			strokeTopHighlight(context, path, bounds, width: folder.unit * 4, alpha: 0.3)
		}
		// An inner rim keeps the edge visible on dark backgrounds.
		context.addPath(path)
		context.setStrokeColor(color(0xFFFFFF, folder.pixels >= 64 ? 0.12 : 0.08))
		context.setLineWidth(max(folder.unit, 2) * 2)
		context.strokePath()
		context.restoreGState()
	}
}

/// Strokes the inside edge of `path`, fading from `alpha` at the top to nothing a third of the way down.
/// Call it inside a clip to `path`, so only the inner half of the line shows.
func strokeTopHighlight(_ context: CGContext, _ path: CGPath, _ rect: CGRect, width: CGFloat, alpha: CGFloat) {
	context.saveGState()
	context.addPath(path)
	context.setLineWidth(width)
	context.replacePathWithStrokedPath()
	context.clip()
	linear(context, [color(0xFFFFFF, alpha), color(0xFFFFFF, 0)], from: CGPoint(x: 0, y: rect.maxY), to: CGPoint(x: 0, y: rect.maxY - rect.height / 3))
	context.restoreGState()
}

func render(_ size: Int, _ draw: (CGContext, CGFloat) -> Void) -> Data {
	let context = CGContext(
		data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
		space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
	context.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
	draw(context, CGFloat(size))
	return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

/// macOS app icon grid: an 824-point rounded square centered on a 1024-point canvas.
func appIcon(_ context: CGContext, _ pixels: CGFloat) {
	let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
	let shape = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
	context.saveGState()
	context.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: color(0x000000, 0.3))
	context.addPath(shape)
	context.setFillColor(color(0xFFFFFF))
	context.fillPath()
	context.restoreGState()

	context.saveGState()
	context.addPath(shape)
	context.clip()
	linear(context, [color(0xFFFFFF), color(0xF2F2F5)], from: CGPoint(x: 0, y: tile.maxY), to: CGPoint(x: 0, y: tile.minY))
	// A hairline rim keeps the white tile's edge visible on light backgrounds.
	context.addPath(shape)
	context.setStrokeColor(color(0x000000, 0.08))
	context.setLineWidth(2 * 1024 / pixels)
	context.strokePath()
	context.restoreGState()

	// At 16 px the standard glyph is 8 px wide, so it grows to 10 by 7 px to keep the tab and the gap.
	let glyph = pixels <= 16 ? CGRect(x: 192, y: 288, width: 640, height: 448) : CGRect(x: 232, y: 292, width: 560, height: 440)
	drawFolderGlyph(context, Folder(rect: glyph, pixels: pixels))
}

func volumeIconImage(_ context: CGContext, _ pixels: CGFloat) {
	drawFolderObject(context, Folder(rect: CGRect(x: 102, y: 222, width: 820, height: 620), pixels: pixels))
}

let files = FileManager.default
try files.createDirectory(atPath: appIconSet, withIntermediateDirectories: true)
var images: [[String: String]] = []
for points in [16, 32, 128, 256, 512] {
	for scale in [1, 2] {
		let name = "icon-\(points)@\(scale)x.png"
		try render(points * scale, appIcon).write(to: URL(fileURLWithPath: "\(appIconSet)/\(name)"))
		images.append(["idiom": "mac", "size": "\(points)x\(points)", "scale": "\(scale)x", "filename": name])
	}
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
	.write(to: URL(fileURLWithPath: "\(appIconSet)/Contents.json"))
try #"{"info":{"author":"xcode","version":1}}"#.write(toFile: "app/Assets.xcassets/Contents.json", atomically: true, encoding: .utf8)

let iconset = NSTemporaryDirectory() + "VolumeIcon.iconset"
try? files.removeItem(atPath: iconset)
try files.createDirectory(atPath: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
	try render(points, volumeIconImage).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(points)x\(points).png"))
	try render(points * 2, volumeIconImage).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(points)x\(points)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset, "-o", volumeIcon]
try iconutil.run()
iconutil.waitUntilExit()
print(iconutil.terminationStatus == 0 ? "Wrote \(appIconSet) and \(volumeIcon)" : "iconutil failed")
