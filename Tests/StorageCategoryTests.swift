import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw NSError(domain: "StorageCategoryTests", code: 1,
                                     userInfo: [NSLocalizedDescriptionKey: message]) }
}

@main
struct StorageCategoryTests {
    static func main() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let rootPath = "/System/Volumes/Data"
        func entry(_ path: String, _ bytes: Int64, _ children: [StorageEntry] = [],
                   directory: Bool = false, link: Bool = false) -> StorageEntry {
            let url = URL(fileURLWithPath: path)
            return StorageEntry(name: url.lastPathComponent,
                parent: StoragePath(name: url.deletingLastPathComponent().path, parent: nil),
                isDirectory: directory, isSymbolicLink: link, allocatedSize: bytes, logicalSize: bytes,
                modifiedAt: nil, children: children, fileCount: 1, isAccessible: true)
        }
        let root = entry(rootPath, 650, [
            entry(rootPath + "/Applications/Editor.app", 200, [
                entry(rootPath + "/Applications/Editor.app/image.jpg", 100)
            ], directory: true),
            entry(rootPath + "/Users/test/report.pdf", 50),
            entry(rootPath + "/Users/test/image.heic", 100),
            entry(rootPath + "/Users/test/Library/Developer", 80, [
                entry(rootPath + "/Users/test/Library/Developer/output.png", 40)
            ], directory: true),
            entry(rootPath + "/Users/test/song.m4a", 70),
            entry(rootPath + "/Users/test/Library/database.pdf", 100),
            entry(rootPath + "/Users/test/link.jpg", 50, link: true)
        ], directory: true)
        let result = ScanResult(root: root, issues: [], startedAt: date, finishedAt: date, wasCancelled: false)
        let volume = VolumeInfo(name: "Data", totalBytes: 1000, availableBytes: 300, volumeRootPath: rootPath)
        let snapshot = StorageCategoryAnalyzer.snapshot(result: result, volume: volume)!
        let segments = StorageCategorySnapshot.segments(volume: volume, snapshot: snapshot)
        func bytes(_ category: StorageCategory) -> Int64 { segments.first { $0.category == category }?.bytes ?? 0 }
        try expect(bytes(.applications) == 200 && bytes(.photos) == 100 && bytes(.developer) == 80,
                   "Packages and classified directories must not double count descendants")
        try expect(bytes(.documents) == 50 && bytes(.media) == 70,
                   "Library databases and symbolic links must not become documents or photos")
        try expect(bytes(.other) == 200 && bytes(.free) == 300 && segments.reduce(0) { $0 + $1.bytes } == 1000,
                   "Measured, unclassified and free segments must partition the actual total")
        let cancelled = ScanResult(root: root, issues: [], startedAt: date, finishedAt: date, wasCancelled: true)
        try expect(StorageCategoryAnalyzer.snapshot(result: cancelled, volume: volume) == nil,
                   "Cancellation must not replace a completed snapshot")
        let folder = ScanResult(root: entry("/Users/test", 100, directory: true), issues: [],
                                startedAt: date, finishedAt: date, wasCancelled: false)
        try expect(StorageCategoryAnalyzer.snapshot(result: folder, volume: volume) == nil,
                   "A folder scan must not pretend to classify the whole startup disk")
        let external = VolumeInfo(name: "External", totalBytes: 1000, availableBytes: 300, volumeRootPath: "/Volumes/Test")
        try expect(StorageCategoryAnalyzer.snapshot(result: result, volume: external) == nil,
                   "Other volumes must not overwrite startup disk categories")
        let changed = VolumeInfo(name: "Data", totalBytes: 1000, availableBytes: 900)
        try expect(!snapshot.matches(changed), "Stale categories must not exceed current used space")
        try expect(StorageCategorySnapshot.segments(volume: changed, snapshot: snapshot).map(\.category) == [.other, .free],
                   "Inconsistent snapshots must fall back to measured used and free space")
        for invalid in [
            StorageCategorySnapshot(version: 2, date: date, volumeTotalBytes: 1000, amounts: []),
            StorageCategorySnapshot(version: 1, date: date, volumeTotalBytes: 1000,
                                    amounts: [.init(category: .photos, bytes: -1)]),
            StorageCategorySnapshot(version: 1, date: date, volumeTotalBytes: 1000,
                                    amounts: [.init(category: .photos, bytes: 1), .init(category: .photos, bytes: 2)]),
            StorageCategorySnapshot(version: 1, date: date, volumeTotalBytes: Int64.max,
                                    amounts: [.init(category: .photos, bytes: Int64.max), .init(category: .media, bytes: 1)])
        ] {
            try expect(!invalid.isValid, "Malformed and overflowing totals must be rejected")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("categories.json")
        try expect(StorageCategoryCache.load(from: url) == nil, "Missing cache must be supported")
        try StorageCategoryCache.save(snapshot, to: url)
        try expect(StorageCategoryCache.load(from: url) == snapshot, "Cache must survive app termination")
        try Data("bad json".utf8).write(to: url)
        try expect(StorageCategoryCache.load(from: url) == nil, "Corrupt cache must not show invented categories")
        print("PASS category classification, no double counting, scan eligibility, stale data, bounds, and cache persistence")

        // APFS clones charge shared blocks to every file, so measured totals can
        // exceed the OS's used capacity at the very moment of the scan.
        let cloned = entry(rootPath, 1_200, [
            entry(rootPath + "/Users/test/movie.mov", 600),
            entry(rootPath + "/Users/test/movie copy.mov", 600)
        ], directory: true)
        let clonedResult = ScanResult(root: cloned, issues: [], startedAt: date, finishedAt: date, wasCancelled: false)
        let clonedVolume = VolumeInfo(name: "Data", totalBytes: 1_000, availableBytes: 300, volumeRootPath: rootPath)
        guard let clonedSnapshot = StorageCategoryAnalyzer.snapshot(result: clonedResult, volume: clonedVolume) else {
            throw NSError(domain: "StorageCategoryTests", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Shared blocks must not disable widget categories"])
        }
        try expect(clonedSnapshot.matches(clonedVolume)
                   && clonedSnapshot.amounts.reduce(0) { $0 + $1.bytes } <= clonedVolume.usedBytes,
                   "Double-counted clones must be fitted within the used capacity")
        try expect(clonedSnapshot.amounts == [.init(category: .media, bytes: 700)],
                   "Fitting must keep the category and shrink it to the used capacity")
        let proportional = StorageCategoryAnalyzer.fitting([.photos: 300, .media: 900], within: 600)
        try expect(proportional == [.photos: 150, .media: 450], "Categories must keep their proportions")
        let untouched: [StorageCategory: Int64] = [.photos: 100, .media: 200]
        try expect(StorageCategoryAnalyzer.fitting(untouched, within: 300) == untouched,
                   "Totals within the used capacity must not be rescaled")
        let huge = StorageCategoryAnalyzer.fitting([.photos: Int64.max / 2, .media: Int64.max / 2],
                                                   within: Int64.max / 4)
        try expect(huge.map { $0.values.reduce(0, +) <= Int64.max / 4 } == true,
                   "Scaling must not overflow at the largest capacities")
        try expect(StorageCategoryAnalyzer.fitting([.photos: Int64.max, .media: 1], within: 10) == nil,
                   "Overflowing totals must be rejected rather than scaled")
        try expect(!clonedSnapshot.matches(VolumeInfo(name: "Data", totalBytes: 1_000, availableBytes: 400)),
                   "A later drop in used capacity must still reject a stale snapshot")
        print("PASS clone double counting fitted to used capacity, proportions and overflow")
    }
}
