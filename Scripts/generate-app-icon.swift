import AppKit
import Foundation

// Reproducible native icon: the same stack symbol used by the menu bar.
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let assets = root.appendingPathComponent("MacTool/App/Assets.xcassets")
let iconFolder = assets.appendingPathComponent("MacToolIcon.appiconset")
let brandFolder = assets.appendingPathComponent("MacToolBrand.imageset")
for folder in [assets, iconFolder, brandFolder] {
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
}

func render(_ pixels: Int) -> Data {
  let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  let context = NSGraphicsContext(bitmapImageRep: bitmap)!
  NSGraphicsContext.current = context
  context.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
  let tile = NSBezierPath(roundedRect: NSRect(x: 80, y: 80, width: 864, height: 864), xRadius: 196, yRadius: 196)
  NSGraphicsContext.saveGraphicsState()
  let shadow = NSShadow()
  shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
  shadow.shadowBlurRadius = 24
  shadow.shadowOffset = NSSize(width: 0, height: -12)
  shadow.set()
  NSColor.systemBlue.setFill()
  tile.fill()
  NSGraphicsContext.restoreGraphicsState()
  NSGradient(starting: NSColor(calibratedRed: 0.13, green: 0.62, blue: 1, alpha: 1),
    ending: NSColor(calibratedRed: 0.16, green: 0.26, blue: 0.88, alpha: 1))!.draw(in: tile, angle: -90)
  let symbol = NSImage(systemSymbolName: "square.stack.3d.up", accessibilityDescription: nil)!
    .withSymbolConfiguration(.init(pointSize: 500, weight: .semibold))!
    .withSymbolConfiguration(.init(paletteColors: [.white]))!
  let ratio = symbol.size.width / symbol.size.height
  let height: CGFloat = ratio > 1 ? 520 / ratio : 520
  let width = height * ratio
  symbol.draw(in: NSRect(x: (1024 - width) / 2, y: (1024 - height) / 2, width: width, height: height))
  NSGraphicsContext.restoreGraphicsState()
  return bitmap.representation(using: .png, properties: [:])!
}

var icons: [[String: String]] = []
for size in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let name = "icon-\(size)@\(scale)x.png"
    try render(size * scale).write(to: iconFolder.appendingPathComponent(name))
    icons.append(["idiom": "mac", "size": "\(size)x\(size)", "scale": "\(scale)x", "filename": name])
  }
}

let info: [String: Any] = ["author": "xcode", "version": 1]
func writeJSON(_ object: [String: Any], to folder: URL) throws {
  try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    .write(to: folder.appendingPathComponent("Contents.json"))
}

try writeJSON(["images": icons, "info": info], to: iconFolder)
try render(256).write(to: brandFolder.appendingPathComponent("brand.png"))
try writeJSON(["images": [["idiom": "universal", "filename": "brand.png"]], "info": info], to: brandFolder)
try writeJSON(["info": info], to: assets)
