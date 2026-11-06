import SwiftUI

/// The area of each tile represents allocated bytes in the current directory.
struct StorageMapView: View {
    let entries: [StorageEntry]
    let selectedID: String?
    let onSelect: (StorageEntry) -> Void
    let onOpen: (StorageEntry) -> Void

    private var items: [StorageMapItem] {
        let sorted = entries.filter { $0.allocatedSize > 0 }
            .sorted { $0.allocatedSize > $1.allocatedSize }
        let shown = sorted.prefix(27).map { entry in
            StorageMapItem(id: entry.id, name: entry.name,
                           bytes: Double(entry.allocatedSize), entry: entry, groupedCount: 0)
        }
        guard sorted.count > 27 else { return shown }
        let remainder = sorted.dropFirst(27)
        return shown + [StorageMapItem(id: "storage-map-other-items", name: "その他 \(remainder.count) 項目",
                                      bytes: remainder.reduce(0) { $0 + Double($1.allocatedSize) },
                                      entry: nil, groupedCount: remainder.count)]
    }

    var body: some View {
        GeometryReader { geometry in
            let mapItems = items
            let total = mapItems.reduce(0) { $0 + $1.bytes }
            let rectangles = StorageMapLayout.rectangles(for: mapItems,
                                                        in: CGRect(origin: .zero, size: geometry.size))
            if mapItems.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 25, weight: .light))
                    Text("表示できるデータがありません")
                        .font(.system(size: 12))
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ZStack(alignment: .topLeading) {
                    ForEach(rectangles) { rectangle in
                        StorageMapTile(item: rectangle.item,
                                       size: rectangle.rect.size,
                                       fraction: total > 0 ? rectangle.item.bytes / total : 0,
                                       isSelected: selectedID != nil && selectedID == rectangle.item.entry?.id,
                                       onSelect: onSelect, onOpen: onOpen)
                            .frame(width: max(0, rectangle.rect.width),
                                   height: max(0, rectangle.rect.height))
                            .position(x: rectangle.rect.midX, y: rectangle.rect.midY)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("ストレージマップ。面積は各項目のディスク上のサイズを表します")
    }
}

private struct StorageMapItem: Identifiable {
    let id: String
    let name: String
    let bytes: Double
    let entry: StorageEntry?
    let groupedCount: Int

    var formattedBytes: String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, Double(Int64.max - 1024))), countStyle: .file)
    }

    var color: Color {
        guard entry != nil else { return Color(red: 0.25, green: 0.29, blue: 0.34) }
        let palette: [Color] = [
            Color(red: 0.15, green: 0.47, blue: 0.43),
            Color(red: 0.20, green: 0.39, blue: 0.50),
            Color(red: 0.30, green: 0.37, blue: 0.57),
            Color(red: 0.41, green: 0.33, blue: 0.53),
            Color(red: 0.22, green: 0.44, blue: 0.47),
            Color(red: 0.30, green: 0.45, blue: 0.40),
            Color(red: 0.43, green: 0.41, blue: 0.32)
        ]
        let hash = id.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return palette[Int(hash % UInt64(palette.count))]
    }

    var help: String {
        if let entry {
            return "\(entry.name) — \(formattedBytes)\n\(entry.url.path)" +
                (entry.isDirectory ? "\nダブルクリック、またはフォーカスして⌘↓でフォルダを開く" : "")
        }
        return "その他 \(groupedCount) 項目 — \(formattedBytes)\nすべての項目は下の一覧で確認できます。"
    }
}

private struct StorageMapRectangle: Identifiable {
    var id: String { item.id }
    let item: StorageMapItem
    let rect: CGRect
}

/// Balanced recursive partitions preserve area, including the combined remainder.
private enum StorageMapLayout {
    static func rectangles(for items: [StorageMapItem], in bounds: CGRect) -> [StorageMapRectangle] {
        guard !items.isEmpty, bounds.width > 0, bounds.height > 0 else { return [] }
        if items.count == 1 {
            return [StorageMapRectangle(item: items[0], rect: bounds)]
        }
        let total = items.reduce(0) { $0 + $1.bytes }
        guard total > 0 else { return [] }
        var prefix: Double = 0
        var bestDistance = Double.greatestFiniteMagnitude
        var split = 1
        var firstWeight = items[0].bytes
        for index in 0..<(items.count - 1) {
            prefix += items[index].bytes
            let distance = abs(total / 2 - prefix)
            if distance < bestDistance {
                bestDistance = distance
                split = index + 1
                firstWeight = prefix
            }
        }
        let fraction = firstWeight / total
        let firstBounds: CGRect
        let secondBounds: CGRect
        if bounds.width >= bounds.height {
            let width = bounds.width * fraction
            firstBounds = CGRect(x: bounds.minX, y: bounds.minY, width: width, height: bounds.height)
            secondBounds = CGRect(x: bounds.minX + width, y: bounds.minY,
                                  width: bounds.width - width, height: bounds.height)
        } else {
            let height = bounds.height * fraction
            firstBounds = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: height)
            secondBounds = CGRect(x: bounds.minX, y: bounds.minY + height,
                                  width: bounds.width, height: bounds.height - height)
        }
        return rectangles(for: Array(items.prefix(split)), in: firstBounds) +
            rectangles(for: Array(items.dropFirst(split)), in: secondBounds)
    }
}

private struct StorageMapTile: View {
    let item: StorageMapItem
    let size: CGSize
    let fraction: Double
    let isSelected: Bool
    let onSelect: (StorageEntry) -> Void
    let onOpen: (StorageEntry) -> Void
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    private var readable: Bool { size.width > 66 && size.height > 35 }

    var body: some View {
        Group {
            if let entry = item.entry {
                Button {
                    onSelect(entry)
                } label: {
                    tileContent
                }
                .buttonStyle(StorageMapButtonStyle())
                .focused($isFocused)
                .simultaneousGesture(TapGesture(count: 2).onEnded {
                    if entry.isDirectory { onOpen(entry) }
                })
                .onKeyPress(.downArrow, phases: .down) { press in
                    guard press.modifiers == .command, entry.isDirectory else { return .ignored }
                    onOpen(entry)
                    return .handled
                }
                .contextMenu {
                    Button("選択") { onSelect(entry) }
                    if entry.isDirectory {
                        Button("フォルダを開く") { onOpen(entry) }
                    }
                }
                .accessibilityActions {
                    if entry.isDirectory {
                        Button("フォルダを開く") { onOpen(entry) }
                    }
                }
                .accessibilityHint(entry.isDirectory ? "項目を選択します。アクションからフォルダを開けます" : "項目を選択します")
            } else {
                tileContent
                    .accessibilityHint("内訳はファイル一覧で確認できます")
            }
        }
        .padding(min(2, min(size.width, size.height) / 4))
        .help(item.help)
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(item.name)、ディスク上のサイズ \(item.formattedBytes)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var tileContent: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 7)
                // Opaque white text on these solid colors exceeds 4.5:1 contrast.
                .fill(item.color)
            if readable {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .top, spacing: 6) {
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .accessibilityHidden(true)
                        }
                        Text(item.name)
                            .font(.system(size: size.width > 150 ? 13 : 11, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if size.width > 140, item.entry?.isDirectory == true {
                            Spacer(minLength: 0)
                            Image(systemName: "folder")
                                .font(.system(size: 12))
                                .opacity(0.6)
                        }
                    }
                    if size.height > 53 {
                        Text(item.formattedBytes)
                            .font(.system(size: size.width > 150 ? 12 : 10, weight: .medium, design: .rounded))
                            .lineLimit(1)
                    }
                    if size.height > 110 && size.width > 110 {
                        Spacer(minLength: 0)
                        Text(fraction, format: .percent.precision(.fractionLength(1)))
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                    }
                }
                .foregroundStyle(.white)
                .padding(size.width > 110 && size.height > 75 ? 13 : 8)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(isSelected ? .white :
                                .white.opacity(isHovered ? 0.45 : 0.08),
                              lineWidth: isSelected ? 2 : 1)
            if isFocused {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(.white, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                    .padding(4)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .clipped()
    }
}

private struct StorageMapButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                if configuration.isPressed {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(.white, lineWidth: 4)
                }
            }
    }
}
