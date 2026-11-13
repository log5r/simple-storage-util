import Foundation
import WidgetKit

struct StorageWidgetEntry: TimelineEntry {
    let date: Date
    let volume: VolumeInfo?

    static func sample(at date: Date) -> StorageWidgetEntry {
        StorageWidgetEntry(date: date, volume: VolumeInfo(
            name: "Macintosh HD", totalBytes: 1_000_000_000_000,
            availableBytes: 320_000_000_000
        ))
    }
}

struct StorageWidgetProvider: TimelineProvider {
    /// WidgetKit chooses the actual refresh time according to its system budget.
    static let refreshInterval: TimeInterval = 15 * 60
    private let readVolume: () -> VolumeInfo?

    init(readVolume: @escaping () -> VolumeInfo? = { VolumeInfo.readStartupDisk() }) {
        self.readVolume = readVolume
    }

    func placeholder(in context: Context) -> StorageWidgetEntry {
        .sample(at: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (StorageWidgetEntry) -> Void) {
        completion(snapshot(isPreview: context.isPreview, at: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StorageWidgetEntry>) -> Void) {
        completion(timeline(at: Date()))
    }

    func snapshot(isPreview: Bool, at date: Date) -> StorageWidgetEntry {
        isPreview ? .sample(at: date) : StorageWidgetEntry(date: date, volume: readVolume())
    }

    func timeline(at date: Date) -> Timeline<StorageWidgetEntry> {
        // Read only volume metadata, without scanning files or requiring the app to run.
        // A failed read remains unavailable; sample data is only for the gallery.
        Timeline(entries: [snapshot(isPreview: false, at: date)],
                 policy: .after(date.addingTimeInterval(Self.refreshInterval)))
    }
}
