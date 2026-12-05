import AppKit
import SwiftUI
import WidgetKit

private enum WidgetRenderingTestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw WidgetRenderingTestFailure.assertion(message) }
}

@main
struct StorageWidgetRenderingTests {
    @MainActor
    static func main() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let total: Int64 = 1_000_000_000_000
        let states: [(String, VolumeInfo?)] = [
            ("full", VolumeInfo(name: "Macintosh HD", totalBytes: total, availableBytes: 0)),
            ("partial", VolumeInfo(name: "Macintosh HD", totalBytes: total, availableBytes: total / 2)),
            ("empty", VolumeInfo(name: "Macintosh HD", totalBytes: total, availableBytes: total)),
            ("unavailable", nil),
            ("unscanned", VolumeInfo(name: "Macintosh HD", totalBytes: total, availableBytes: total / 2)),
            ("long-name", VolumeInfo(name: "とても長い名前の起動ディスク Macintosh HD - Data",
                                     totalBytes: 18 * total, availableBytes: 12_340_000_000_000))
        ]
        let sizes: [(String, WidgetFamily, CGFloat, CGFloat)] = [
            ("small", .systemSmall, 141, 141),
            ("medium", .systemMedium, 305.5, 141),
            ("large", .systemLarge, 305.5, 305.5)
        ]
        let output = ProcessInfo.processInfo.environment["STORAGE_WIDGET_RENDER_OUTPUT"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }

        for (appearance, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            for (size, family, width, height) in sizes {
                for (state, volume) in states {
                    let name = "\(appearance)-\(size)-\(state)"
                    let categories = volume.flatMap { volume -> StorageCategorySnapshot? in
                        guard state != "unscanned" else { return nil }
                        return StorageCategorySnapshot(version: 1, date: date, volumeTotalBytes: volume.totalBytes,
                            amounts: [StorageCategory.applications, .documents, .photos, .developer, .media].map {
                                StorageCategoryAmount(category: $0, bytes: volume.usedBytes / 10)
                            })
                    }
                    let view = StorageWidgetContent(entry: StorageWidgetEntry(date: date, volume: volume, categories: categories), family: family)
                        .environment(\.locale, Locale(identifier: "ja_JP"))
                        .padding(16)
                        .frame(width: width, height: height)
                        .background(scheme == .light ? Color.white : Color.black)
                        .environment(\.colorScheme, scheme)
                    // ImageRenderer deliberately exercises SwiftUI's snapshot path.
                    // NSHostingView would hide unsupported native-backed controls.
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 2
                    guard let image = renderer.cgImage else {
                        throw WidgetRenderingTestFailure.assertion("\(name): no rendered image")
                    }
                    try expect(image.width == Int(width * 2) && image.height == Int(height * 2),
                               "\(name): rendered dimensions must match the widget family")
                    try inspect(image, dark: scheme == .dark, hasGauge: categories != nil && (volume?.usedBytes ?? 0) > 0, name: name)
                    if let output {
                        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                            throw WidgetRenderingTestFailure.assertion("\(name): PNG export failed")
                        }
                        try png.write(to: output.appendingPathComponent(name + ".png"))
                    }
                }
                print("PASS \(appearance) \(size): capacity bounds, unavailable state, and long name render without unsupported views")
            }
        }
        print("All widget rendering tests passed (36 snapshots).")
    }

    private static func inspect(_ image: CGImage, dark: Bool, hasGauge: Bool, name: String) throws {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw WidgetRenderingTestFailure.assertion("\(name): cannot inspect rendered pixels")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var content = 0, yellow = 0, red = 0, blue = 0, edgeContent = 0
        var yellowRun = 0, longestYellowRun = 0
        var redX = 0, yellowX = 0, blueX = 0
        for y in 0..<height {
            var rowYellow = 0
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let r = pixels[offset], g = pixels[offset + 1], b = pixels[offset + 2]
                let isContent = dark ? max(r, g, b) > 24 : min(r, g, b) < 231
                if isContent {
                    content += 1
                    if x < 8 || y < 8 || x >= width - 8 || y >= height - 8 { edgeContent += 1 }
                }
                if r > 220 && g > 140 && b < 80 {
                    yellow += 1
                    yellowX += x
                    rowYellow += 1
                }
                if r > 200 && g < 120 && b < 160 { red += 1; redX += x }
                if b > 180 && r < 100 && g < 180 { blue += 1; blueX += x }
            }
            yellowRun = rowYellow > 10 ? yellowRun + 1 : 0
            longestYellowRun = max(longestYellowRun, yellowRun)
        }
        try expect(content > 100, "\(name): snapshot must contain visible widget content")
        // Unsupported native views produce a tall yellow rectangle with a red
        // prohibition mark. The colored gauge is only a thin horizontal strip.
        try expect(!(longestYellowRun > 24 && red > 10), "\(name): unsupported-view prohibition placeholder was rendered")
        try expect(edgeContent == 0, "\(name): content reaches the outer edge; check clipping and layout")
        if hasGauge {
            try expect(red > 10 && yellow > 10 && blue > 10,
                       "\(name): classified storage must render distinct red, yellow, and blue segments")
            if red > 0 && yellow > 0 && blue > 0 {
                try expect(redX / red < yellowX / yellow && yellowX / yellow < blueX / blue,
                           "\(name): category colors must follow the stable applications, photos, media order")
            }
        }
    }
}
