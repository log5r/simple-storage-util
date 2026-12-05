import Foundation
import WidgetKit

struct StorageWidgetEntry: TimelineEntry {
    let date: Date
    let volume: VolumeInfo?
    var categories: StorageCategorySnapshot? = nil

    static func sample(at date: Date) -> StorageWidgetEntry {
        StorageWidgetEntry(date: date, volume: VolumeInfo(
            name: "Macintosh HD", totalBytes: 1_000_000_000_000,
            availableBytes: 320_000_000_000
        ), categories: StorageCategorySnapshot(version: 1, date: date, volumeTotalBytes: 1_000_000_000_000,
            amounts: [
                .init(category: .applications, bytes: 140_000_000_000),
                .init(category: .documents, bytes: 90_000_000_000),
                .init(category: .photos, bytes: 100_000_000_000),
                .init(category: .developer, bytes: 80_000_000_000),
                .init(category: .media, bytes: 70_000_000_000)
            ]))
    }
}

struct StorageWidgetProvider: TimelineProvider {
    /// WidgetKit chooses the actual refresh time according to its system budget.
    static let refreshInterval: TimeInterval = 15 * 60
    private let readVolume: () -> VolumeInfo?
    private let readCategories: () -> StorageCategorySnapshot?

    init(readCategories: @escaping () -> StorageCategorySnapshot? = { StorageCategoryCache.load() },
         readVolume: @escaping () -> VolumeInfo? = { VolumeInfo.readStartupDisk() }) {
        self.readVolume = readVolume
        self.readCategories = readCategories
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
        if isPreview { return .sample(at: date) }
        let volume = readVolume()
        let categories = volume.flatMap { volume in
            readCategories().flatMap { $0.matches(volume) && $0.date <= date ? $0 : nil }
        }
        return StorageWidgetEntry(date: date, volume: volume, categories: categories)
    }

    func timeline(at date: Date) -> Timeline<StorageWidgetEntry> {
        // Read only volume metadata, without scanning files or requiring the app to run.
        // A failed read remains unavailable; sample data is only for the gallery.
        Timeline(entries: [snapshot(isPreview: false, at: date)],
                 policy: .after(date.addingTimeInterval(Self.refreshInterval)))
    }
}
