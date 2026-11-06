import SwiftUI
import AppKit

// Semantic colors follow the system appearance and Increase Contrast setting.
enum Palette {
    static let background = Color(nsColor: .windowBackgroundColor)
    static let sidebar = Color(nsColor: .windowBackgroundColor)
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let raised = Color(nsColor: .quaternaryLabelColor)
    static let border = Color(nsColor: .separatorColor)
    static let secondary = Color(nsColor: .secondaryLabelColor)
    static let accent = Color(nsColor: .controlAccentColor)
    static let blue = Color(nsColor: .systemBlue)
    static let violet = Color(nsColor: .systemPurple)
    static let amber = Color(nsColor: .systemOrange)
}

func spaceString(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .decimal)
}

func entrySymbol(_ entry: StorageEntry) -> String {
    if entry.isSymbolicLink { return "link" }
    if entry.isDirectory {
        if entry.name == "Library" { return "books.vertical.fill" }
        if entry.name == "Applications" { return "app.dashed" }
        return "folder.fill"
    }
    switch entry.url.pathExtension.lowercased() {
    case "mp4", "mov", "mkv", "avi": return "film.fill"
    case "jpg", "jpeg", "png", "heic", "raw": return "photo.fill"
    case "zip", "gz", "dmg", "pkg", "tar": return "archivebox.fill"
    case "mp3", "wav", "m4a", "flac": return "music.note"
    default: return "doc.fill"
    }
}

struct Surface<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        content
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.border, lineWidth: 1))
    }
}

// Delegate interaction and presentation to native controls, including disabled
// states, keyboard focus, default actions, and accessibility appearance settings.
struct QuietButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(.bordered)
            .controlSize(.regular)
    }
}

struct AccentButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
    }
}

struct DiskRing: View {
    let used: Int64
    let total: Int64
    var size: CGFloat = 120
    private var fraction: Double { total > 0 ? min(1, max(0, Double(used) / Double(total))) : 0 }
    var body: some View {
        ZStack {
            Circle().stroke(Palette.raised, lineWidth: size * 0.085)
            Circle().trim(from: 0, to: fraction)
                .stroke(AngularGradient(colors: [Palette.blue, Palette.accent], center: .center, startAngle: .degrees(0), endAngle: .degrees(320)), style: StrokeStyle(lineWidth: size * 0.085, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 3) {
                Text(total > 0 ? "\(Int(fraction * 100))%" : "—")
                    .font(.system(size: size * 0.23, weight: .semibold, design: .rounded))
                Text("使用中").font(.system(size: size * 0.09)).foregroundStyle(Palette.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("ボリューム使用率")
        .accessibilityValue(total > 0 ? "\(Int(fraction * 100))パーセント、\(spaceString(total))のうち\(spaceString(used))を使用中" : "不明")
    }
}
