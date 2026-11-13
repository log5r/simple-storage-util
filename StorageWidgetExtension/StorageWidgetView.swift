import SwiftUI
import WidgetKit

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
                .font(family == .systemSmall ? .title2 : .largeTitle)
                .fontWeight(.semibold)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }

    private func capacityGauge(_ volume: VolumeInfo) -> some View {
        Gauge(value: volume.availableFraction) {
            EmptyView()
        }
        // On macOS the capacity styles wrap a native view that WidgetKit cannot
        // archive. This standard SwiftUI style renders directly in the widget.
        .gaugeStyle(.accessoryLinear)
        .accessibilityLabel("空き容量の割合")
        .accessibilityValue(volume.availableFraction.formatted(.percent.precision(.fractionLength(0))))
    }

    private func small(_ volume: VolumeInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            heading
            Spacer(minLength: 0)
            availableCapacity(volume)
            capacityGauge(volume)
            Text("\(volume.availableFraction.formatted(.percent.precision(.fractionLength(0)))) 空き")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func medium(_ volume: VolumeInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            heading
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
            capacityGauge(volume)
            HStack {
                Text("\(volume.availableFraction.formatted(.percent.precision(.fractionLength(0)))) 空き")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                updatedAt
            }
        }
    }

    private func large(_ volume: VolumeInfo) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            heading
            Text(volume.name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            availableCapacity(volume)
            capacityGauge(volume)
            Text("\(volume.availableFraction.formatted(.percent.precision(.fractionLength(0)))) 空き")
                .font(.subheadline)
                .foregroundStyle(.secondary)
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

