import Foundation
import Darwin

private enum PolicyFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw PolicyFailure.assertion(message) }
}

private func folder(_ path: String, _ bytes: Int64, _ children: [StorageEntry] = []) -> StorageEntry {
    node(path, bytes, children, directory: true)
}

private func file(_ path: String, _ bytes: Int64 = 1) -> StorageEntry {
    node(path, bytes, [], directory: false)
}

private func node(_ path: String, _ bytes: Int64, _ children: [StorageEntry], directory: Bool) -> StorageEntry {
    let url = URL(fileURLWithPath: path)
    return StorageEntry(name: url.lastPathComponent,
                        parent: StoragePath(name: url.deletingLastPathComponent().path, parent: nil),
                        isDirectory: directory, isSymbolicLink: false, allocatedSize: bytes, logicalSize: bytes,
                        modifiedAt: nil, children: children, fileCount: children.count,
                        isAccessible: bytes > 0 || !directory)
}

private func testFolderGroups(homePath: String) throws {
    let tree = folderTree(homePath)
    try testFolderGroupsAssertions(CleanupFolderPolicy.groups(in: tree, homePath: homePath), tree: tree, homePath: homePath)
}

/// A home folder at `h`, which may use the Data-volume spelling.
private func folderTree(_ h: String) -> StorageEntry {
    folder(h, 10_000, [
        folder(h + "/.Trash", 0),
        folder(h + "/.npm", 300, [folder(h + "/.npm/_cacache", 300)]),
        folder(h + "/Library", 5_000, [
            folder(h + "/Library/Caches", 900, [
                folder(h + "/Library/Caches/com.example.app", 400, [file(h + "/Library/Caches/com.example.app/blob", 400)]),
                folder(h + "/Library/Caches/Homebrew", 500),
                folder(h + "/Library/Caches/empty", 0)
            ]),
            folder(h + "/Library/Logs", 50),
            folder(h + "/Library/Developer", 2_000, [
                folder(h + "/Library/Developer/Xcode", 1_500, [
                    folder(h + "/Library/Developer/Xcode/DerivedData", 1_000),
                    folder(h + "/Library/Developer/Xcode/iOS DeviceSupport", 500)
                ]),
                folder(h + "/Library/Developer/CoreSimulator", 500, [
                    folder(h + "/Library/Developer/CoreSimulator/Devices", 500)
                ])
            ]),
            folder(h + "/Library/Application Support", 800, [
                folder(h + "/Library/Application Support/MobileSync", 800, [
                    folder(h + "/Library/Application Support/MobileSync/Backup", 800, [
                        folder(h + "/Library/Application Support/MobileSync/Backup/00008", 800)
                    ])
                ])
            ])
        ]),
        folder(h + "/Projects", 1_000, [
            folder(h + "/Projects/web", 600, [
                file(h + "/Projects/web/package.json"),
                folder(h + "/Projects/web/node_modules", 590, [
                    folder(h + "/Projects/web/node_modules/dep", 100, [
                        file(h + "/Projects/web/node_modules/dep/package.json"),
                        folder(h + "/Projects/web/node_modules/dep/node_modules", 50)
                    ])
                ])
            ]),
            folder(h + "/Projects/swift", 200, [
                file(h + "/Projects/swift/Package.swift"),
                folder(h + "/Projects/swift/.build", 190)
            ]),
            folder(h + "/Projects/rust", 100, [
                file(h + "/Projects/rust/Cargo.toml"),
                folder(h + "/Projects/rust/target", 90)
            ]),
            folder(h + "/Projects/plain", 100, [folder(h + "/Projects/plain/node_modules", 90),
                                                folder(h + "/Projects/plain/target", 5)])
        ])
    ])
}

private func testFolderGroupsAssertions(_ groups: [CleanupFolderGroup], tree: StorageEntry, homePath h: String) throws {
    func kind(_ relative: String) -> CleanupFolderKind? {
        groups.first { $0.entry.path == h + "/" + relative }?.kind
    }
    try expect(kind(".Trash") == .trash, "The Trash must be reported even when its size is unknown")
    try expect(kind(".npm") == .packageCache && kind("Library/Caches/Homebrew") == .packageCache,
               "Package manager caches must be recognized in both locations")
    try expect(kind("Library/Caches/com.example.app") == .appCache, "Each app cache folder is one group")
    try expect(kind("Library/Caches/empty") == nil, "Empty folders must not be listed")
    try expect(kind("Library/Logs") == .logs, "User logs must be one group")
    try expect(kind("Library/Developer/Xcode/DerivedData") == .xcodeDerivedData
               && kind("Library/Developer/Xcode/iOS DeviceSupport") == .deviceSupport
               && kind("Library/Developer/CoreSimulator/Devices") == .simulator,
               "Xcode and simulator data must be recognized")
    try expect(kind("Library/Application Support/MobileSync/Backup/00008") == .deviceBackup,
               "Each device backup must be its own group")
    try expect(kind("Projects/web/node_modules") == .projectDependencies
               && kind("Projects/swift/.build") == .projectBuild && kind("Projects/rust/target") == .projectBuild,
               "Project dependencies and build output need their manifest next to them")
    try expect(kind("Projects/web/node_modules/dep/node_modules") == nil,
               "Nested folders inside a group must not be counted twice")
    try expect(kind("Projects/plain/node_modules") == nil && kind("Projects/plain/target") == nil,
               "Folders without a manifest are not assumed to be regenerable")
    try expect(groups.first?.kind == .xcodeDerivedData, "Groups must be ordered by size")
    try expect(!groups.contains { $0.entry.path.hasPrefix(h + "/Library/Caches/com.example.app/") },
               "Descendants of a group must not be listed separately")

    let disk = folder("/System/Volumes/Data", 20_000, [
        folder("/System/Volumes/Data/Users", 10_000, [folderTree("/System/Volumes/Data" + h)])
    ])
    let diskGroups = CleanupFolderPolicy.groups(in: disk, homePath: h)
    try expect(diskGroups.count == groups.count && diskGroups.contains { $0.entry.path == "/System/Volumes/Data" + h + "/.npm" },
               "A whole-disk scan must find the same groups through the Data-volume path")
    let below = CleanupFolderPolicy.groups(in: tree.children[2], homePath: h)
    try expect(below.contains { $0.kind == .xcodeDerivedData } && !below.contains { $0.kind == .trash },
               "A scan of a folder inside the home folder must classify by the full path")
    try expect(CleanupFolderPolicy.groups(in: folder("/Volumes/External", 100, [folder("/Volumes/External/.Trash", 10)]),
                                          homePath: h).isEmpty,
               "Folders outside the home folder must not be classified")
    print("PASS folder groups for caches, development data, backups and the Trash without overlap")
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
                   metadataPresent: Bool = true, flags: UInt32 = 0, links: UInt16 = 1) -> StorageEntry {
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : home.appendingPathComponent(path)
            var metadata = stat()
            metadata.st_mode = mode
            metadata.st_nlink = links
            metadata.st_flags = flags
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
        try expect(assess(entry(path: "Downloads/old.zip", accessed: old, modified: old, created: old))?.matches(filter: .old) == true,
                   "Distribution files old enough by the general age keep that category too")
        try expect(assess(entry(size: 0)) == nil, "Empty files free no space and must not inflate the candidate count")
        try expect(assess(entry(size: 0, accessed: old)) == nil && assess(entry(path: "Downloads/a.dmg", size: 0)) == nil,
                   "Zero allocation (such as an extra hard-link name) must not qualify by age or location")
        try expect(assess(entry(flags: UInt32(SF_DATALESS))) == nil,
                   "Cloud placeholders free no local space and must not become candidates")
        print("PASS zero-allocation and dataless exclusions")

        let fortyDays = now.addingTimeInterval(-40 * 86_400)
        let tenDays = now.addingTimeInterval(-10 * 86_400)
        let installer = assess(entry(path: "Downloads/Setup.pkg", accessed: fortyDays, modified: fortyDays, created: fortyDays))
        try expect(installer?.matches(filter: .downloads) == true && installer?.matches(filter: .old) == false,
                   "Downloaded installers must use the shorter period, independent of the general age")
        try expect(installer?.reasons.contains { $0.contains("30日") } == true, "The reason must state the shorter period")
        try expect(assess(entry(path: "Downloads/Setup.pkg", accessed: tenDays, modified: tenDays, created: tenDays)) == nil,
                   "Installers within the shorter period must not be candidates")
        try expect(assess(entry(path: "Downloads/report.pdf", accessed: fortyDays, modified: fortyDays, created: fortyDays)) == nil,
                   "Ordinary downloads must keep the general age")
        for path in ["Library/Caches/tool/data.bin", "Library/Logs/tool/run.log"] {
            try expect(assess(entry(path: path, accessed: fortyDays, modified: fortyDays, created: fortyDays))?.matches(filter: .caches) == true,
                       "Caches and logs must use the shorter period")
        }
        try expect(assess(entry(path: "Documents/notes.txt", accessed: fortyDays, modified: fortyDays, created: fortyDays)) == nil,
                   "The shorter period must not apply to documents")
        var fortnight = settings
        fortnight.shortLivedDays = 14
        try expect(assess(entry(path: "Library/Caches/tool/data.bin", accessed: tenDays.addingTimeInterval(-5 * 86_400),
                                modified: tenDays.addingTimeInterval(-5 * 86_400), created: tenDays.addingTimeInterval(-5 * 86_400)),
                          using: fortnight)?.matches(filter: .caches) == true,
                   "The shorter period must be configurable")
        print("PASS shorter periods for downloaded distributions, caches and logs")

        var withoutAccess = settings
        withoutAccess.usesAccessDate = false
        let reopened = assess(entry(accessed: recent), using: withoutAccess)
        try expect(reopened?.matches(filter: .old) == true,
                   "Without access dates, old modification and creation must qualify despite a refreshed atime")
        try expect(reopened?.reasons.contains { $0.hasPrefix("更新・作成") } == true
                   && reopened?.cautions.contains { $0.contains("アクセス日時は判定に使っていません") } == true,
                   "The explanation must say that access dates were ignored")
        try expect(assess(entry(accessed: nil), using: withoutAccess)?.matches(filter: .old) == true,
                   "An unused, missing access date must not block the decision")
        try expect(assess(entry(modified: recent), using: withoutAccess) == nil,
                   "Recent modification must still defeat age without access dates")
        try expect(assess(entry(created: recent), using: withoutAccess) == nil,
                   "Recent creation must still defeat age without access dates")
        try expect(assess(entry(accessed: recent)) == nil, "Access dates are used by default")
        print("PASS optional access-date criterion")

        try expect(settings.minimumBytes == 1_000_000_000, "The default size threshold must be a decimal gigabyte")
        let decimal = assess(entry(size: 1_050_000_000, accessed: recent))
        try expect(decimal?.matches(filter: .large) == true, "A file shown as 1.05 GB must be at least 1 GB")
        try expect(decimal?.reasons.contains("ディスク上のサイズが1 GB以上") == true, "Thresholds must be described in decimal units")
        try expect(CleanupPolicy.sizeDescription(100_000_000) == "100 MB" && CleanupPolicy.sizeDescription(5_000_000_000) == "5 GB",
                   "Picker thresholds must be described as displayed")
        try expect(!CleanupPolicy.sizeDescription(1_073_741_824).contains("GB"),
                   "Binary sizes must not be mislabeled with a decimal unit")
        print("PASS decimal size thresholds and descriptions")

        let homePath = CleanupContext(homeDirectory: home).homePath
        func captured(_ path: String, flags: UInt32 = 0, links: UInt16 = 1,
                      mode: mode_t = mode_t(S_IFREG | 0o600)) -> String? {
            let value = entry(path: path, mode: mode, flags: flags, links: links)
            return TrashSafety.capturedRestriction(path: value.path, snapshot: value.snapshot, homePath: homePath)
        }
        for allowed in ["Downloads/Setup.dmg", "Documents/a/b/report.pdf", "Library/Caches/tool/data.bin",
                        "/System/Volumes/Data" + home.path + "/Movies/clip.mov"] {
            try expect(captured(allowed) == nil, "Ordinary files in cleanup locations must pass the captured check: \(allowed)")
        }
        for protected in ["Library/Application Support/tool/state.bin", "Library/Caches2/file", "Downloads",
                          ".ssh/id_ed25519", "Documents/Tool.app/Contents/MacOS/Tool",
                          "Pictures/Photos Library.photoslibrary/database/Photos.sqlite",
                          "Documents/repo/.git/objects/pack/pack.pack", "Documents/notes.db",
                          "Documents/store.sqlite-wal", "Documents/file.txt.icloud",
                          "Documents/Presentation.key"] {
            try expect(captured(protected) != nil, "Protected items must be separated before display: \(protected)")
        }
        try expect(captured("Downloads/linked.bin", links: 2) != nil, "Hard links must be separated before display")
        try expect(captured("Downloads/locked.bin", flags: UInt32(UF_IMMUTABLE)) != nil, "Locked files must be separated")
        try expect(captured("Downloads/cloud.bin", flags: UInt32(SF_DATALESS)) != nil, "Cloud placeholders must be separated")
        try expect(captured("Downloads/pipe", mode: mode_t(S_IFIFO | 0o600)) != nil, "Special files must be separated")
        try expect(TrashSafety.capturedRestriction(path: home.path + "/Downloads/x", snapshot: nil, homePath: homePath) != nil,
                   "Missing metadata must be separated")
        print("PASS captured trash restrictions without filesystem access")

        try testFolderGroups(homePath: homePath)
        print("All cleanup policy tests passed. No filesystem changes were made.")
    }
}
