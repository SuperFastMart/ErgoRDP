// Draws the app icon, a black hole, and writes Resources/AppIcon.icns.
// Run: swift scripts/make-icon.swift
// The result is committed, so this only needs running when the design changes.
import AppKit

let size: CGFloat = 1024
let space = CGColorSpaceCreateDeviceRGB()
let context = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(red: r, green: g, blue: b, alpha: a) }

let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)
context.saveGState()
context.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0, 0, 0, 0.35))
context.addPath(tilePath); context.setFillColor(rgb(0.03, 0.02, 0.08)); context.fillPath()
context.restoreGState()

context.addPath(tilePath); context.clip()
let sky = CGGradient(colorsSpace: space, colors: [rgb(0.13, 0.10, 0.30), rgb(0.02, 0.015, 0.06)] as CFArray, locations: [0, 1])!
context.drawLinearGradient(sky, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

// A few stars.
for (x, y, r, a) in [(210.0, 800.0, 5.0, 0.8), (330.0, 250.0, 4.0, 0.6), (780.0, 820.0, 4.0, 0.7), (840.0, 300.0, 5.0, 0.7),
                     (700.0, 190.0, 3.0, 0.5), (180.0, 430.0, 3.0, 0.5), (600.0, 860.0, 3.0, 0.5), (860.0, 610.0, 3.0, 0.45)] {
    context.setFillColor(rgb(1, 1, 1, a))
    context.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
}

let c = CGPoint(x: 512, y: 520)
let hole: CGFloat = 150

// The glow of hot gas around the hole.
let glow = CGGradient(colorsSpace: space, colors: [rgb(1, 0.60, 0.18, 0.75), rgb(1, 0.40, 0.10, 0.28), rgb(1, 0.3, 0.1, 0)] as CFArray,
                      locations: [0, 0.45, 1])!
context.drawRadialGradient(glow, startCenter: c, startRadius: hole, endCenter: c, endRadius: 390, options: [])

// The disk of gas, seen nearly edge-on: a flat ellipse, brightest in the middle.
func disk(clipBelowCentre: Bool) {
    context.saveGState()
    if clipBelowCentre { context.clip(to: CGRect(x: 0, y: 0, width: size, height: c.y)) }
    let band = CGMutablePath()
    band.addEllipse(in: CGRect(x: c.x - 380, y: c.y - 84, width: 760, height: 168))
    band.addEllipse(in: CGRect(x: c.x - 186, y: c.y - 30, width: 372, height: 60))
    context.addPath(band); context.clip(using: .evenOdd)
    let colours = [rgb(1, 0.30, 0.08, 0), rgb(1, 0.50, 0.12, 1), rgb(1, 0.95, 0.80, 1), rgb(1, 0.50, 0.12, 1), rgb(1, 0.30, 0.08, 0)] as CFArray
    let gradient = CGGradient(colorsSpace: space, colors: colours, locations: [0, 0.22, 0.5, 0.78, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: c.x - 380, y: c.y), end: CGPoint(x: c.x + 380, y: c.y), options: [])
    context.restoreGState()
}
disk(clipBelowCentre: false)

// Light bent over the top and bottom of the hole: a bright ring hugging it.
context.setStrokeColor(rgb(1, 0.66, 0.26)); context.setLineWidth(44)
context.strokeEllipse(in: CGRect(x: c.x - 186, y: c.y - 186, width: 372, height: 372))
context.setStrokeColor(rgb(1, 0.95, 0.82)); context.setLineWidth(12)
context.strokeEllipse(in: CGRect(x: c.x - 164, y: c.y - 164, width: 328, height: 328))

// The hole itself, then the near side of the disk passing in front of it.
context.setFillColor(rgb(0, 0, 0))
context.fillEllipse(in: CGRect(x: c.x - hole, y: c.y - hole, width: 2 * hole, height: 2 * hole))
disk(clipBelowCentre: true)

guard let master = context.makeImage() else { exit(1) }
let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func write(_ pixels: Int, _ name: String) {
    let scaled = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    scaled.interpolationQuality = .high
    scaled.draw(master, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
    let png = NSBitmapImageRep(cgImage: scaled.makeImage()!).representation(using: .png, properties: [:])!
    try! png.write(to: iconset.appendingPathComponent(name))
}
for base in [16, 32, 128, 256, 512] {
    write(base, "icon_\(base)x\(base).png")
    write(base * 2, "icon_\(base)x\(base)@2x.png")
}

let output = root.appendingPathComponent("Resources/AppIcon.icns")
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try! tool.run(); tool.waitUntilExit()
try? FileManager.default.copyItem(at: iconset.appendingPathComponent("icon_512x512.png"),
                                  to: FileManager.default.temporaryDirectory.appendingPathComponent("ergordp-icon-preview.png"))
print(tool.terminationStatus == 0 ? "wrote \(output.path)" : "iconutil failed")
