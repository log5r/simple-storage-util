import AppKit
import Foundation

// Reproducible vector-drawn app artwork; no downloaded assets.
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let sizes = [16, 32, 64, 128, 256, 512, 1024]
for size in sizes {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    let outer = NSBezierPath(roundedRect: NSRect(x: 65, y: 65, width: 894, height: 894), xRadius: 195, yRadius: 195)
    NSGradient(starting: NSColor(calibratedRed: 0.16, green: 0.20, blue: 0.23, alpha: 1), ending: NSColor(calibratedRed: 0.065, green: 0.09, blue: 0.12, alpha: 1))!.draw(in: outer, angle: -90)
    NSColor.white.withAlphaComponent(0.1).setStroke()
    outer.lineWidth = 3
    outer.stroke()
    func tile(_ rect: NSRect, _ color: NSColor) {
        let path = NSBezierPath(roundedRect: rect, xRadius: 34, yRadius: 34)
        NSGradient(starting: color.highlight(withLevel: 0.13)!, ending: color)!.draw(in: path, angle: -90)
    }
    tile(NSRect(x: 210, y: 223, width: 328, height: 578), NSColor(calibratedRed: 0.27, green: 0.80, blue: 0.66, alpha: 1))
    tile(NSRect(x: 562, y: 488, width: 252, height: 313), NSColor(calibratedRed: 0.28, green: 0.58, blue: 0.81, alpha: 1))
    tile(NSRect(x: 562, y: 223, width: 252, height: 241), NSColor(calibratedRed: 0.53, green: 0.46, blue: 0.74, alpha: 1))
    NSGraphicsContext.restoreGraphicsState()
    try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("icon-\(size).png"))
}
let entries: [[String: String]] = [16, 32, 128, 256, 512].flatMap { size in
    [1, 2].map { scale in ["idiom": "mac", "size": "\(size)x\(size)", "scale": "\(scale)x", "filename": "icon-\(size * scale).png"] }
}
try JSONSerialization.data(withJSONObject: ["images": entries, "info": ["author": "xcode", "version": 1]], options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("Contents.json"))
