import Darwin
import Foundation

private enum RelocationFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw RelocationFailure.assertion(message) }
}

@main
struct RelocationPolicyTests {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let home = URL(fileURLWithPath: "/Users/relocation-fixture")
        let old = now.addingTimeInterval(-181 * 86_400)
        let recent = now.addingTimeInterval(-86_400)
        let boundary = now.addingTimeInterval(-180 * 86_400)
        let settings = RelocationSettings()
        let size = settings.minimumBytes

        func entry(_ path: String = "Movies/finished.MOV", allocated: Int64 = size, logical: Int64? = nil,
                   accessed: Date? = old, modified: Date? = old, created: Date? = old,
                   mode: mode_t = mode_t(S_IFREG | 0o600), links: Int = 1, flags: UInt32 = 0,
                   accessible: Bool = true, metadataPresent: Bool = true) -> StorageEntry {
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : home.appendingPathComponent(path)
            var metadata = stat()
            metadata.st_mode = mode
            metadata.st_dev = 7
            metadata.st_ino = 77
            metadata.st_nlink = nlink_t(links)
            metadata.st_flags = flags
            metadata.st_size = logical ?? allocated
            return StorageEntry(name: url.lastPathComponent,
                                parent: StoragePath(name: url.deletingLastPathComponent().path, parent: nil),
                                isDirectory: mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                                isSymbolicLink: mode & mode_t(S_IFMT) == mode_t(S_IFLNK),
                                allocatedSize: allocated, logicalSize: logical ?? allocated,
                                modifiedAt: modified, children: [], fileCount: 1, isAccessible: accessible,
                                accessedAt: accessed, createdAt: created,
                                snapshot: metadataPresent ? FileSnapshot(metadata: metadata) : nil)
        }
        func destination(_ medium: StorageMedium = .hdd, available: Int64? = 100_000_000_000,
                         writable: Bool = true, deviceID: Int32? = 8, maximum: Int64? = nil,
                         physical: Set<String> = [], mount: URL = URL(fileURLWithPath: "/Volumes/Archive"),
                         transport: String? = "USB") -> ExternalStorageProfile {
            ExternalStorageProfile(id: "archive-fixture", name: "Archive", mountURL: mount,
                                   medium: medium, transport: transport, totalBytes: 200_000_000_000,
                                   availableBytes: available, maximumFileSize: maximum, deviceID: deviceID,
                                   physicalStoreIDs: physical, isWritable: writable)
        }
        let defaultDestination = destination()
        func assess(_ item: StorageEntry, target: ExternalStorageProfile = defaultDestination,
                    using: RelocationSettings = settings, physical: Set<String> = []) -> RelocationAssessment? {
            RelocationPolicy.assess(item, destination: target, settings: using, now: now,
                                    homeDirectory: home, sourcePhysicalStoreIDs: physical)
        }

        let archived = assess(entry())
        try expect(archived?.category == .archive, "Old independent media should be a storage candidate")
        try expect(archived?.reasons.isEmpty == false && archived?.cautions.isEmpty == false,
                   "Every recommendation needs reasons and limits")
        for medium in [StorageMedium.hdd, .ssd, .unknown] {
            try expect(assess(entry("Downloads/archive.zip"), target: destination(medium))?.category == .archive,
                       "Cold archive files are suitable for storage even with unknown media")
            try expect(assess(entry("Documents/manual.pdf"), target: destination(medium))?.category == .archive,
                       "Cold standalone documents can be stored on each medium")
        }
        try expect(assess(entry(accessed: recent)) == nil, "HDD recommendations require old usage records")
        try expect(assess(entry(accessed: recent), target: destination(.unknown)) == nil,
                   "Unknown medium must not imply SSD performance")
        try expect(assess(entry(accessed: recent), target: destination(.ssd))?.category == .everyday,
                   "Known SSD may suggest reviewing recent standalone media")
        try expect(assess(entry("Downloads/active.zip", accessed: recent), target: destination(.ssd)) == nil,
                   "SSD must not indiscriminately recommend recent files")
        try expect(assess(entry("Documents/mystery.bin")) == nil, "Unknown file purpose must remain excluded")
        let thunderbolt = assess(entry(accessed: recent), target: destination(.ssd, transport: "Thunderbolt"))
        let usb = assess(entry(accessed: recent), target: destination(.ssd, transport: "USB"))
        try expect(thunderbolt == usb, "Unmeasured transport labels must not invent workload performance")
        print("PASS media-aware recommendations, archive/everyday distinction, explanations and unknown fallback")

        try expect(assess(entry(accessed: boundary, modified: boundary, created: boundary)) != nil,
                   "The age boundary must be inclusive")
        try expect(assess(entry(accessed: boundary.addingTimeInterval(1))) == nil,
                   "A record just inside the age window must remain recent")
        for invalid in [nil, Date(timeIntervalSince1970: 0), now.addingTimeInterval(1), Date(timeIntervalSince1970: .nan)] as [Date?] {
            try expect(assess(entry(accessed: invalid)) == nil, "Missing or invalid access dates must not imply old use")
            try expect(assess(entry(modified: invalid)) == nil, "Missing or invalid modification dates must not imply old use")
            try expect(assess(entry(created: invalid)) == nil, "Missing or invalid creation dates must not imply old use")
            try expect(assess(entry(accessed: invalid), target: destination(.ssd))?.category == .everyday,
                       "SSD media suggestion with uncertain dates must never claim long non-use")
        }
        var shorter = settings
        shorter.unusedDays = 90
        let middle = now.addingTimeInterval(-100 * 86_400)
        try expect(assess(entry(accessed: middle, modified: middle, created: middle), using: shorter) != nil,
                   "Age setting changes must affect recommendations")
        print("PASS age boundaries, settings, missing, invalid and future dates")

        try expect(assess(entry(allocated: size - 1)) == nil, "Allocated size threshold must be inclusive without rounding")
        try expect(assess(entry(allocated: 0, logical: size)) == nil,
                   "Dataless/sparse entries with negligible allocation must not imply substantial capacity relief")
        let available = size + settings.minimumFreeBytes
        try expect(assess(entry(), target: destination(available: available)) != nil,
                   "Exactly fitting one file plus reserve should qualify")
        try expect(assess(entry(), target: destination(available: available - 1)) == nil,
                   "The reserve must remain available after the estimated copy")
        try expect(assess(entry(logical: size * 2), target: destination(available: available)) == nil,
                   "Destination capacity must use logical rather than allocated bytes")
        try expect(assess(entry(), target: destination(available: nil)) == nil, "Unknown free space cannot establish capacity")
        try expect(assess(entry(), target: destination(available: -1)) == nil, "Invalid free space must not qualify")
        try expect(assess(entry(logical: Int64.max), target: destination(available: Int64.max)) == nil,
                   "Huge sizes must not overflow or bypass the reserve")
        try expect(assess(entry(), target: destination(maximum: size - 1)) == nil,
                   "Filesystem maximum file size must be respected")
        try expect(assess(entry(), target: destination(maximum: size)) != nil, "Maximum file size boundary is inclusive")
        try expect(assess(entry(), target: destination(writable: false)) == nil, "Read-only destinations must be excluded")
        try expect(assess(entry(), target: destination(deviceID: 7)) == nil, "Same filesystem is not an external move")
        try expect(assess(entry(), target: destination(physical: ["disk5"]), physical: ["disk5"]) == nil,
                   "Another partition on the same known physical disk must not be recommended")
        try expect(assess(entry(), target: destination(mount: home.appendingPathComponent("Movies"))) == nil,
                   "Files already under the destination must not be suggested")
        print("PASS logical-size capacity, reserve, overflow, filesystem constraints and same-device exclusions")

        for path in ["Library/Caches/movie.mov", "Library/Application Support/movie.mov", "/System/movie.mov",
                     "Documents2/movie.mov", "Documents/Work.app/movie.mov", "Pictures/Photo.photoslibrary/movie.mov",
                     "Movies/Project.fcpbundle/movie.mov", "Documents/VM.pvm/movie.mov", "Documents/.git/video.mov",
                     "Documents/node_modules/video.mov", "Documents/.ssh/video.mov", "Documents/cloud.icloud/video.mov",
                     "Documents/data.sqlite/movie.mov", "Documents/data.sqlite-wal/movie.mov"] {
            try expect(assess(entry(path), target: destination(.ssd)) == nil, "Protected location must not qualify: \(path)")
        }
        try expect(assess(entry("/System/Volumes/Data" + home.path + "/Movies/movie.mov")) != nil,
                   "The Data-volume spelling should preserve classification; live validation still verifies the alias")
        for mode in [mode_t(S_IFDIR | 0o700), mode_t(S_IFLNK | 0o700), mode_t(S_IFIFO | 0o600)] {
            try expect(assess(entry(mode: mode)) == nil, "Only normal files can be recommended")
        }
        for flags in [UInt32(UF_IMMUTABLE), UInt32(SF_DATALESS), UInt32(SF_RESTRICTED)] {
            try expect(assess(entry(flags: flags)) == nil, "OS-managed and locked files must remain protected")
        }
        try expect(assess(entry(links: 2)) == nil, "Hard-linked files need separate treatment")
        try expect(assess(entry(accessible: false)) == nil, "Incomplete scan entries must not qualify")
        try expect(assess(entry(metadataPresent: false)) == nil, "Missing identity cannot establish eligibility")
        print("PASS protected paths, package internals, links, OS flags and incomplete scan entries")

        try testLiveValidation()
        print("All relocation policy tests passed. No user files were moved or opened.")
    }

    private static func testLiveValidation() throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("relocation-policy-\(UUID().uuidString)").resolvingSymlinksInPath()
        let home = fixture.appendingPathComponent("home")
        let documents = home.appendingPathComponent("Documents")
        try fm.createDirectory(at: documents, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }

        func file(_ relativePath: String) throws -> URL {
            let url = documents.appendingPathComponent(relativePath)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 4096).write(to: url)
            return url
        }
        func scanned(_ url: URL) throws -> StorageEntry {
            guard let snapshot = FileSnapshot.read(at: url) else { throw RelocationFailure.assertion("Missing fixture") }
            return StorageEntry(name: url.lastPathComponent,
                                parent: StoragePath(name: url.deletingLastPathComponent().path, parent: nil),
                                isDirectory: false, isSymbolicLink: false,
                                allocatedSize: snapshot.logicalSize, logicalSize: snapshot.logicalSize,
                                modifiedAt: Date(), children: [], fileCount: 1, isAccessible: true, snapshot: snapshot)
        }
        func eligible(_ item: StorageEntry) -> Bool {
            var validator = RelocationFileValidator(homeDirectory: home)
            return validator.isEligible(item)
        }

        let ordinary = try file("standalone/movie.mov")
        let original = try scanned(ordinary)
        try expect(eligible(original), "Ordinary user file should pass live metadata validation")
        try Data(repeating: 2, count: 8192).write(to: ordinary)
        try expect(!eligible(original), "Files changed since scan must be excluded")

        let bundle = try file("UnknownContainer/media/movie.mov")
        _ = try file("UnknownContainer/Contents/Info.plist")
        try expect(!eligible(try scanned(bundle)), "Unregistered bundle contents must be protected")
        let project = try file("project/movie.mov")
        try fm.createDirectory(at: documents.appendingPathComponent("project/.git"), withIntermediateDirectories: true)
        try expect(!eligible(try scanned(project)), "A project must be handled as a unit, including media outside .git")
        let package = try file("Archive.photoslibrary/movie.mov")
        try expect(!eligible(try scanned(package)), "Known package contents must be protected")

        let linkDirectory = documents.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: linkDirectory, withDestinationURL: ordinary.deletingLastPathComponent())
        try expect(!eligible(try scanned(linkDirectory.appendingPathComponent("movie.mov"))),
                   "A symbolic parent must not make another location eligible")
        let hardLink = documents.appendingPathComponent("hardlink.mov")
        try fm.linkItem(at: ordinary, to: hardLink)
        try expect(!eligible(try scanned(hardLink)), "Live hard-link count must be checked")
        print("PASS live metadata screening: source changes, unknown bundles, projects, package contents and parent links")
    }
}
