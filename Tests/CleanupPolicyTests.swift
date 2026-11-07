import Foundation
import Darwin

private enum PolicyFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw PolicyFailure.assertion(message) }
}

@main
struct CleanupPolicyTests {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let home = URL(fileURLWithPath: "/Users/cleanup-fixture")
        let settings = CleanupSettings()
        let old = now.addingTimeInterval(-181 * 86_400)
        let recent = now.addingTimeInterval(-86_400)
        let boundary = now.addingTimeInterval(-180 * 86_400)
        let largeBytes = settings.minimumBytes

        func entry(path: String = "Documents/archive.txt", size: Int64 = 4_096,
                   accessed: Date? = old, modified: Date? = old, created: Date? = old,
                   mode: mode_t = mode_t(S_IFREG | 0o600), accessible: Bool = true,
                   metadataPresent: Bool = true) -> StorageEntry {
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : home.appendingPathComponent(path)
            var metadata = stat()
            metadata.st_mode = mode
            metadata.st_nlink = 1
            metadata.st_size = size
            return StorageEntry(name: url.lastPathComponent,
                                parent: StoragePath(name: url.deletingLastPathComponent().path, parent: nil),
                                isDirectory: mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                                isSymbolicLink: mode & mode_t(S_IFMT) == mode_t(S_IFLNK),
                                allocatedSize: size, logicalSize: size, modifiedAt: modified,
                                children: [], fileCount: 1, isAccessible: accessible,
                                accessedAt: accessed, createdAt: created,
                                snapshot: metadataPresent ? FileSnapshot(metadata: metadata) : nil)
        }
        func assess(_ value: StorageEntry, using settings: CleanupSettings = settings) -> CleanupAssessment? {
            CleanupPolicy.assess(value, settings: settings, now: now, homeDirectory: home)
        }

        let stale = assess(entry())
        try expect(stale?.matches(filter: .old) == true, "Old dates should produce an explained review candidate")
        try expect(stale?.matches(filter: .all) == true && stale?.matches(filter: .large) == false,
                   "An old small file should only match relevant categories")
        try expect(stale?.reasons.isEmpty == false && stale?.cautions.isEmpty == false,
                   "Every candidate needs reasons and cautions")
        try expect(assess(entry(accessed: boundary, modified: boundary, created: boundary))?.matches(filter: .old) == true,
                   "The configured age boundary must be inclusive")
        try expect(assess(entry(accessed: boundary.addingTimeInterval(1))) == nil,
                   "A file just inside the age window must not be marked old")
        try expect(assess(entry(accessed: recent)) == nil, "Recent access must defeat old modification and creation dates")
        try expect(assess(entry(modified: recent)) == nil, "Recent edits must defeat old access and creation dates")
        try expect(assess(entry(created: recent)) == nil, "Recently downloaded files with preserved old timestamps must remain recent")
        for invalid in [nil, Date(timeIntervalSince1970: 0), now.addingTimeInterval(1), Date(timeIntervalSince1970: .nan)] as [Date?] {
            try expect(assess(entry(accessed: invalid)) == nil, "Missing, invalid or future access dates must not imply non-use")
            try expect(assess(entry(modified: invalid)) == nil, "Missing, invalid or future modification dates must not imply non-use")
            try expect(assess(entry(created: invalid)) == nil, "Missing, invalid or future creation dates must not imply non-use")
        }
        print("PASS age boundary, recent use/edit/creation, missing and future metadata")

        let large = assess(entry(size: largeBytes, accessed: recent, modified: recent, created: recent))
        try expect(large?.matches(filter: .large) == true && large?.matches(filter: .old) == false,
                   "Size is an independent reason, including recent files")
        try expect(assess(entry(size: largeBytes - 1, accessed: recent)) == nil, "Size boundary must not round up")
        let unknownAge = assess(entry(size: largeBytes, accessed: nil))
        try expect(unknownAge?.matches(filter: .large) == true && unknownAge?.matches(filter: .old) == false,
                   "Missing dates can still allow size-only review")
        let combined = assess(entry(size: largeBytes))
        try expect(combined?.matches(filter: .large) == true && combined?.matches(filter: .old) == true,
                   "All applicable reasons should remain visible")
        var shorter = settings
        shorter.unusedDays = 90
        shorter.minimumBytes = 100 * 1_024 * 1_024
        let middle = now.addingTimeInterval(-100 * 86_400)
        try expect(assess(entry(accessed: middle, modified: middle, created: middle), using: shorter)?.matches(filter: .old) == true,
                   "Changing age threshold must change classification")
        try expect(assess(entry(size: shorter.minimumBytes, accessed: recent), using: shorter)?.matches(filter: .large) == true,
                   "Changing size threshold must change classification")
        print("PASS independent allocated size criterion and configurable thresholds")

        try expect(assess(entry(path: "Downloads/Installer.DMG"))?.matches(filter: .downloads) == true,
                   "Distribution extensions must be case-insensitive")
        try expect(assess(entry(path: "Downloads/Nested/archive.tar.gz"))?.matches(filter: .downloads) == true,
                   "Nested distribution files should be included")
        try expect(assess(entry(path: "Downloads/Installer.dmg", accessed: recent)) == nil,
                   "Recent installers must not be classified as old downloads")
        try expect(assess(entry(path: "Downloads2/archive.zip"))?.matches(filter: .downloads) == false,
                   "Similar location prefixes must not match Downloads")
        try expect(assess(entry(path: "Documents/archive.zip"))?.matches(filter: .downloads) == false,
                   "Archives outside Downloads must not be labeled downloads")
        try expect(assess(entry(path: "Downloads/photo.jpg"))?.matches(filter: .downloads) == false,
                   "Ordinary downloaded documents must not be labeled distribution packages")
        for path in ["Library/Caches/tool/data.bin", "Library/Logs/tool/run.log"] {
            try expect(assess(entry(path: path))?.matches(filter: .caches) == true, "Old user cache/log locations should be labeled")
            try expect(assess(entry(path: path, accessed: recent)) == nil, "Recent cache/log files must not get an old-data label")
        }
        try expect(assess(entry(path: "Library/Application Support/db"))?.matches(filter: .caches) == false,
                   "Application Support must not be mistaken for caches")
        let dataAlias = "/System/Volumes/Data" + home.path + "/Downloads/archive.zip"
        try expect(assess(entry(path: dataAlias))?.matches(filter: .downloads) == true,
                   "Data-volume spelling should preserve the explanation, without granting delete permission")
        print("PASS download/cache/log location and type classification")

        try expect(assess(entry(mode: mode_t(S_IFDIR | 0o700))) == nil, "Directory times say nothing about use of children")
        try expect(assess(entry(mode: mode_t(S_IFLNK | 0o700))) == nil, "Symlinks must not become cleanup candidates")
        try expect(assess(entry(mode: mode_t(S_IFIFO | 0o600))) == nil, "Special filesystem nodes must not become cleanup candidates")
        try expect(assess(entry(accessible: false)) == nil, "Unreadable entries cannot provide reliable evidence")
        try expect(assess(entry(metadataPresent: false)) == nil, "Missing identity must not qualify an entry")
        print("PASS regular-file and complete-metadata requirements")
        print("All cleanup policy tests passed. No filesystem changes were made.")
    }
}
