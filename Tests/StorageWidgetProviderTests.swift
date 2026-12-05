import Foundation
import WidgetKit

private enum StorageWidgetProviderTestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw StorageWidgetProviderTestFailure.assertion(message) }
}

@main
struct StorageWidgetProviderTests {
    static func main() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let firstVolume = VolumeInfo(name: "Test Data", totalBytes: 1_000, availableBytes: 400)
        let secondVolume = VolumeInfo(name: "Test Data", totalBytes: 1_000, availableBytes: 250)
        var currentVolume: VolumeInfo? = firstVolume
        var readCount = 0
        let provider = StorageWidgetProvider(readCategories: { nil }) {
            readCount += 1
            return currentVolume
        }

        let preview = provider.snapshot(isPreview: true, at: date)
        try expect(preview.date == date, "Gallery snapshots must preserve the supplied date")
        try expect(preview.volume != nil && preview.volume != firstVolume,
                   "Gallery snapshots should use representative sample data")
        try expect(readCount == 0, "The gallery must not need live disk access")
        print("PASS gallery sample without disk reads")

        let snapshot = provider.snapshot(isPreview: false, at: date)
        try expect(snapshot.date == date && snapshot.volume == firstVolume,
                   "An actual snapshot must display the current capacity and measurement date")
        try expect(readCount == 1, "An actual snapshot must read volume metadata once")

        let firstTimeline = provider.timeline(at: date)
        try expect(firstTimeline.entries.count == 1, "Disk changes cannot be predicted as future capacity entries")
        try expect(firstTimeline.entries.first?.volume == firstVolume && firstTimeline.entries.first?.date == date,
                   "The timeline must contain a current real measurement")
        try expect(firstTimeline.policy == .after(date.addingTimeInterval(15 * 60)),
                   "The widget must request another measurement after fifteen minutes")
        try expect(readCount == 2, "A timeline reload must perform a fresh read")
        print("PASS current snapshot and scheduled timeline")

        currentVolume = secondVolume
        let laterDate = date.addingTimeInterval(20 * 60)
        let secondTimeline = provider.timeline(at: laterDate)
        try expect(secondTimeline.entries.first?.volume == secondVolume,
                   "Reloads must reflect changes made while the containing app is closed")
        try expect(secondTimeline.entries.first?.date == laterDate,
                   "Reloads must update the measurement timestamp")
        try expect(secondTimeline.policy == .after(laterDate.addingTimeInterval(15 * 60)),
                   "The next refresh must be relative to the latest measurement")
        try expect(readCount == 3, "Every timeline reload must read metadata exactly once")
        print("PASS repeated timeline reads observe changed capacity")

        currentVolume = nil
        let unavailableSnapshot = provider.snapshot(isPreview: false, at: laterDate)
        let unavailableTimeline = provider.timeline(at: laterDate)
        try expect(unavailableSnapshot.volume == nil,
                   "A failed actual snapshot must not display sample or stale capacity")
        try expect(unavailableTimeline.entries.count == 1 && unavailableTimeline.entries.first?.volume == nil,
                   "A failed timeline read must explicitly show unavailable capacity")
        try expect(unavailableTimeline.entries.first?.date == laterDate,
                   "A failed read must still record when the attempt occurred")
        try expect(unavailableTimeline.policy == .after(laterDate.addingTimeInterval(15 * 60)),
                   "A failed read must schedule a retry instead of stopping updates")
        try expect(readCount == 5, "Snapshot and timeline failures must each attempt a real read")
        print("PASS failure remains unavailable and schedules retry")

        currentVolume = firstVolume
        let recovered = provider.timeline(at: laterDate.addingTimeInterval(15 * 60))
        try expect(recovered.entries.first?.volume == firstVolume,
                   "A later successful read must recover without restarting the app")
        try expect(readCount == 6, "Recovery must obtain a fresh measurement")
        print("PASS recovery after a failed volume read")
        var cached: StorageCategorySnapshot? = StorageCategorySnapshot(version: 1, date: date,
            volumeTotalBytes: 1000, amounts: [.init(category: .applications, bytes: 100)])
        var categoryReads = 0
        let categorized = StorageWidgetProvider(readCategories: { categoryReads += 1; return cached },
                                               readVolume: { firstVolume })
        _ = categorized.snapshot(isPreview: true, at: date)
        try expect(categoryReads == 0, "Gallery must not read the real category cache")
        try expect(categorized.snapshot(isPreview: false, at: date).categories == cached,
                   "Real snapshots must include saved analysis")
        cached = StorageCategorySnapshot(version: 1, date: date, volumeTotalBytes: 1000,
                                        amounts: [.init(category: .applications, bytes: 900)])
        try expect(categorized.timeline(at: date).entries.first?.categories == nil,
                   "Stale categories larger than current used space must be hidden")
        cached = nil
        try expect(categorized.snapshot(isPreview: false, at: date).categories == nil,
                   "A missing cache must not substitute gallery categories")
        print("All storage widget provider tests passed.")
    }
}
