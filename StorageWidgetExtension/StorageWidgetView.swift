import SwiftUI
import WidgetKit
import Charts

struct StorageWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: StorageWidgetEntry

    var body: some View {
        StorageWidgetContent(entry: entry, family: family)
    }
}

/// Kept separate from the host environment so every family can be snapshot-tested.
struct StorageWidgetContent: View {
    let entry: StorageWidgetEntry
    let family: WidgetFamily

    var body: some View {
        Group {
            if let volume = entry.volume {
                switch family {
                case .systemMedium: medium(volume)
                case .systemLarge: large(volume)
                default: small(volume)
                }
            } else {
                unavailable
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var heading: some View {
        Label("起動ディスク", systemImage: "internaldrive")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func availableCapacity(_ volume: VolumeInfo) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("空き容量")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(Self.bytes(volume.availableBytes))
                .font(family == .systemLarge ? .largeTitle : .title2)
                .fontWeight(.semibold)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }

    private func segments(_ volume: VolumeInfo) -> [StorageCategoryAmount] {
        StorageCategorySnapshot.segments(volume: volume, snapshot: entry.categories)
    }

    private func capacityChart(_ volume: VolumeInfo) -> some View {
        Chart(segments(volume), id: \.category) { segment in
            BarMark(x: .value("容量", segment.bytes), y: .value("ディスク", "容量"),
                    height: .ratio(1))
                .foregroundStyle(segment.category.color)
                .accessibilityLabel(segment.category.title)
                .accessibilityValue(Self.bytes(segment.bytes))
        }
        .chartXScale(domain: 0...max(1, volume.totalBytes))
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .frame(height: 12)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .accessibilityLabel("ストレージの内訳")
    }

    private func categoryLegend(_ volume: VolumeInfo) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading),
                                count: family == .systemLarge ? 2 : 3),
                  alignment: .leading, spacing: 3) {
            ForEach(segments(volume).filter { $0.category != .free }, id: \.category) { segment in
                HStack(spacing: 3) {
                    Circle().fill(segment.category.color).frame(width: 5, height: 5)
                    Text(segment.category.title).lineLimit(1)
                    if family == .systemLarge {
                        Spacer(minLength: 0)
                        Text(Self.bytes(segment.bytes)).foregroundStyle(.secondary)
                    }
                }
                .font(.caption2)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(segment.category.title) \(Self.bytes(segment.bytes))")
            }
        }
    }

    private var categoryStatus: some View {
        Group {
            if let categories = entry.categories {
                if family == .systemSmall {
                    Text("内訳 \(categories.date.formatted(.dateTime.month().day()))")
                        .accessibilityLabel("内訳 \(categories.date.formatted(date: .numeric, time: .shortened)) の解析")
                } else {
                    Text("内訳 \(categories.date.formatted(date: .numeric, time: .shortened)) の解析")
                }
            } else {
                Text("内訳はアプリで「Mac全体」を解析")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(family == .systemSmall ? 2 : 1)
    }

    private func small(_ volume: VolumeInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            heading
            Spacer(minLength: 0)
            availableCapacity(volume)
            capacityChart(volume)
            Text("\(volume.availableFraction.formatted(.percent.precision(.fractionLength(0)))) 空き")
                .font(.caption)
                .foregroundStyle(.secondary)
            categoryStatus
        }
    }

    private func medium(_ volume: VolumeInfo) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                heading
                Spacer()
                updatedAt
            }
            HStack(alignment: .center, spacing: 16) {
                availableCapacity(volume)
                    .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("使用済み", value: Self.bytes(volume.usedBytes))
                    LabeledContent("総容量", value: Self.bytes(volume.totalBytes))
                }
                .font(.caption)
                .monospacedDigit()
                .lineLimit(1)
            }
            Spacer(minLength: 0)
            capacityChart(volume)
            categoryLegend(volume)
            categoryStatus
        }
    }

    private func large(_ volume: VolumeInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            heading
            Text(volume.name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            availableCapacity(volume)
            capacityChart(volume)
            Text("\(volume.availableFraction.formatted(.percent.precision(.fractionLength(0)))) 空き")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            categoryLegend(volume)
            categoryStatus
            Divider()
            LabeledContent("使用済み", value: Self.bytes(volume.usedBytes))
            LabeledContent("総容量", value: Self.bytes(volume.totalBytes))
            Spacer(minLength: 0)
            updatedAt
        }
        .monospacedDigit()
    }

    private var updatedAt: some View {
        Text("更新 \(entry.date.formatted(date: .omitted, time: .shortened))")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityLabel("最終更新 \(entry.date.formatted(date: .abbreviated, time: .shortened))")
    }

    private var unavailable: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading
            Spacer(minLength: 0)
            Label("容量を取得できません", systemImage: "exclamationmark.circle")
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text("次回の更新時に再試行します。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

private extension StorageCategory {
    var color: Color {
        switch self {
        case .applications: return .red
        case .documents: return .orange
        case .photos: return .yellow
        case .developer: return .green
        case .media: return .blue
        case .other: return .gray
        case .free: return Color.gray.opacity(0.2)
        }
    }
}
