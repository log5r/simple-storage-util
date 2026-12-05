import Foundation
import Darwin

private enum TestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure.assertion(message) }
}

private func allocatedBytes(_ url: URL) throws -> Int64 {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw TestFailure.assertion("lstat failed for fixture") }
    return Int64(info.st_blocks) * 512
}

private func flatten(_ entry: StorageEntry) -> [StorageEntry] {
    [entry] + entry.children.flatMap(flatten)
}

@main
struct StorageScannerTests {
    static func main() async throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("StorageScannerTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }

        let visible = fixture.appendingPathComponent("visible.bin")
        let hidden = fixture.appendingPathComponent(".hidden.bin")
        let subdirectory = fixture.appendingPathComponent("nested", isDirectory: true)
        let nested = subdirectory.appendingPathComponent("nested.bin")
        try Data(repeating: 0x41, count: 16_384).write(to: visible)
        try Data(repeating: 0x42, count: 8_192).write(to: hidden)
        try fm.createDirectory(at: subdirectory, withIntermediateDirectories: true)
        try Data(repeating: 0x43, count: 4_096).write(to: nested)

        let result = await StorageScanner.scan(url: fixture) { _ in }
        let expected = try [fixture, visible, hidden, subdirectory, nested].reduce(Int64(0)) { try $0 + allocatedBytes($1) }
        try expect(result.root.allocatedSize == expected, "Allocation must match stat blocks, including directory storage")
        try expect(result.root.logicalSize == 28_672, "Logical file bytes must be aggregated")
        try expect(result.root.fileCount == 3, "Nested file count is wrong")
        try expect(result.root.children.contains { $0.name == ".hidden.bin" }, "Hidden files must be scanned")
        try expect(result.root.isAccessible && result.issues.isEmpty, "Readable fixture must be complete")
        try expect(result.root.sizeStatus == .complete, "Readable totals must have a complete size")
        try expect(!result.wasCancelled, "Normal scan should finish")
        print("PASS allocated totals, hidden entries, recursive aggregation")

        guard let scannedVisible = result.root.children.first(where: { $0.url == visible }) else {
            throw TestFailure.assertion("Visible metadata fixture is absent")
        }
        var visibleStat = stat()
        try expect(lstat(visible.path, &visibleStat) == 0, "Cannot inspect metadata fixture")
        try expect(scannedVisible.snapshot == FileSnapshot(metadata: visibleStat), "Scanner must retain the original identity and timestamps")
        try expect(scannedVisible.snapshot?.isRegularFile == true && scannedVisible.snapshot?.linkCount == 1,
                   "Regular files need a complete snapshot")
        try expect(scannedVisible.accessedAt != nil && scannedVisible.createdAt != nil,
                   "Access and creation timestamps should be available for a local file")
        let captured = FileSnapshot(metadata: visibleStat)
        visibleStat.st_atimespec.tv_sec += 1
        try expect(captured == FileSnapshot(metadata: visibleStat), "Preview access alone must not invalidate a file snapshot")
        visibleStat.st_mtimespec.tv_nsec = (visibleStat.st_mtimespec.tv_nsec + 1) % 1_000_000_000
        try expect(captured != FileSnapshot(metadata: visibleStat), "Nanosecond modification changes must invalidate a snapshot")
        try expect(result.root.snapshot?.isRegularFile == false, "Directories must not be reported as regular files")
        print("PASS access/creation dates and exact destructive-operation snapshots")

        // Paths are rebuilt from parent links and destructive operations act on them.
        let pathRoot = fixture.appendingPathComponent("パス 検証", isDirectory: true)
        let pathDirectory = pathRoot.appendingPathComponent("100% #a?b", isDirectory: true)
        let decomposed = "カ\u{3099}イト\u{0301}.txt"
        try fm.createDirectory(at: pathDirectory, withIntermediateDirectories: true)
        for name in ["日本語 ファイル (1).txt", ".hidden name", "a:b;c&d=e+f.txt", decomposed] {
            try Data([1]).write(to: pathDirectory.appendingPathComponent(name))
        }
        let pathResult = await StorageScanner.scan(url: pathRoot) { _ in }
        try expect(pathResult.root.fileCount == 4, "Path fixture is incomplete")
        for entry in flatten(pathResult.root) {
            try expect(entry.snapshot != nil && FileSnapshot.read(at: entry.url) == entry.snapshot,
                       "A rebuilt path must reach the scanned item: \(entry.path)")
            try expect(entry.id == entry.path && entry.url.path == entry.path, "Entry identifiers must equal the path")
        }
        try expect(pathResult.root.url == pathRoot.standardizedFileURL, "The root path must not be rebuilt differently")
        let filesystemRootTask = Task.detached { await StorageScanner.scan(url: URL(fileURLWithPath: "/")) { _ in } }
        filesystemRootTask.cancel()
        let filesystemRoot = await filesystemRootTask.value
        try expect(filesystemRoot.root.path == "/" && filesystemRoot.root.name == "/", "The filesystem root keeps its own path")
        try fm.removeItem(at: pathRoot)
        print("PASS rebuilt paths reach scanned items")

        let hardlink = fixture.appendingPathComponent("hardlink.bin")
        try expect(link(visible.path, hardlink.path) == 0, "Could not create hardlink fixture")
        let withHardlink = await StorageScanner.scan(url: fixture) { _ in }
        // Directory allocation may change when adding an entry; derive the total again.
        let uniqueAllocation = try [fixture, visible, hidden, subdirectory, nested].reduce(Int64(0)) { try $0 + allocatedBytes($1) }
        try expect(withHardlink.root.allocatedSize == uniqueAllocation, "Hardlinked contents must only count once")
        try expect(withHardlink.root.fileCount == 4, "Both hardlink names should remain visible")
        let linkedEntries = withHardlink.root.children.filter { $0.name == "visible.bin" || $0.name == "hardlink.bin" }
        try expect(linkedEntries.filter { $0.allocatedSize == 0 }.count == 1, "One duplicate allocation must be zero")
        try expect(linkedEntries.allSatisfy { $0.snapshot?.linkCount == 2 }, "Hardlink counts must be retained for cleanup protection")
        print("PASS hardlink allocation deduplication")

        let loop = subdirectory.appendingPathComponent("loop")
        try fm.createSymbolicLink(at: loop, withDestinationURL: fixture)
        let withSymlink = await StorageScanner.scan(url: fixture) { _ in }
        let scannedLink = flatten(withSymlink.root).first { $0.url == loop }
        try expect(scannedLink?.isSymbolicLink == true, "Symlink must be marked")
        try expect(scannedLink?.children.isEmpty == true, "Directory symlink must not be traversed")
        try expect(scannedLink?.snapshot?.isRegularFile == false, "Symlinks must not get regular-file identity")
        try expect(withSymlink.root.fileCount == 5, "Symlink loop must not multiply entries")
        let rootLink = await StorageScanner.scan(url: loop) { _ in }
        try expect(rootLink.root.isSymbolicLink && rootLink.root.children.isEmpty, "A symlink selected as root must not be followed")
        print("PASS symlink loop and root symlink")

        let sparse = fixture.appendingPathComponent("sparse.bin")
        let sparseFD = open(sparse.path, O_CREAT | O_RDWR, 0o600)
        try expect(sparseFD >= 0, "Could not create sparse fixture")
        try expect(ftruncate(sparseFD, 16 * 1_024 * 1_024) == 0, "Could not size sparse fixture")
        close(sparseFD)
        let sparseResult = await StorageScanner.scan(url: sparse) { _ in }
        try expect(sparseResult.root.logicalSize == 16 * 1_024 * 1_024, "Sparse logical size is wrong")
        let sparseAllocated = try allocatedBytes(sparse)
        try expect(sparseResult.root.allocatedSize == sparseAllocated, "Sparse allocation must come from blocks")
        try expect(sparseResult.root.allocatedSize < sparseResult.root.logicalSize, "Sparse files must not claim logical bytes as physical bytes")
        print("PASS sparse file allocation")

        let absent = await StorageScanner.scan(url: fixture.appendingPathComponent("missing")) { _ in }
        try expect(!absent.root.isAccessible && absent.issues.count == 1, "Missing roots must report a readable error")
        try expect(absent.root.snapshot == nil && absent.root.accessedAt == nil && absent.root.createdAt == nil,
                   "Missing metadata must remain absent rather than inventing timestamps")
        try expect(absent.issues.first?.kind == .other, "Missing paths must not be classified as permission denials")
        try expect(absent.root.sizeStatus == .unknown, "Missing metadata must not be displayed as a measured zero")
        let legacyIssue = ScanIssue(id: "legacy", path: fixture.path, message: "An ordinary issue")
        try expect(legacyIssue.kind == .other, "Existing issue initializers must default to the ordinary issue kind")
        let denied = fixture.appendingPathComponent("denied", isDirectory: true)
        try fm.createDirectory(at: denied, withIntermediateDirectories: true)
        try Data(repeating: 0x44, count: 4096).write(to: denied.appendingPathComponent("secret"))
        try expect(chmod(denied.path, 0) == 0, "Could not change fixture permissions")
        let deniedResult = await StorageScanner.scan(url: denied) { _ in }
        chmod(denied.path, 0o700)
        if getuid() != 0 {
            try expect(!deniedResult.root.isAccessible && deniedResult.issues.count == 1, "Permission denial must be explicit")
            try expect(deniedResult.root.allocatedSize == 0, "Unreadable subtrees must not invent totals")
            try expect(deniedResult.root.sizeStatus == .unknown, "An unreadable folder's size must be unknown")
            try expect(deniedResult.issues.first?.kind == .permissionDenied, "OS access denial must have a structured permission kind")
        }
        print("PASS missing path and access-denied reporting")
        try await testIncompleteSizeStatus(in: fixture)

        let task = Task.detached { await StorageScanner.scan(url: fixture) { _ in } }
        task.cancel()
        let cancelled = await task.value
        try expect(cancelled.wasCancelled, "Task cancellation must reach the scanner")
        let partialTask = Task.detached {
            await StorageScanner.scan(url: fixture) { update in
                if update.filesScanned == 0 {
                    // Advance beyond the progress throttle, then cancel from the
                    // first file update on the worker's own task.
                    Thread.sleep(forTimeInterval: 0.16)
                } else {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        let partial = await partialTask.value
        try expect(partial.wasCancelled, "Cancellation during traversal must be preserved")
        try expect(partial.root.fileCount > 0 && partial.root.fileCount < 7, "Cancelled scan must return a partial measured tree")
        try expect(!partial.root.isAccessible, "An interrupted directory must not appear fully inspected")
        try expect(partial.root.sizeStatus == .partial, "A cancelled scan with measured files must retain a partial size")
        print("PASS cancellation before and during traversal")

        let depthRoot = fixture.appendingPathComponent("deep", isDirectory: true)
        var deep = depthRoot
        for _ in 0..<130 {
            deep.appendPathComponent("d", isDirectory: true)
            try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        }
        let deepResult = await StorageScanner.scan(url: depthRoot) { _ in }
        try expect(!deepResult.issues.isEmpty && !deepResult.root.isAccessible, "Excessive nesting must be bounded and reported")
        print("PASS bounded directory depth")

        // A small open-file limit must shrink the depth before openat can fail with EMFILE.
        let limited = StorageScanOperations(descriptorLimit: { 40 })
        try expect(StorageScanner.depthLimit(descriptorLimit: 40) == 20, "Half the descriptors must stay with the app")
        try expect(StorageScanner.depthLimit(descriptorLimit: 0) == 16, "A tiny limit must still allow a usable depth")
        try expect(StorageScanner.depthLimit(descriptorLimit: Int.max) == StorageScanner.maximumDepth,
                   "A generous limit must not exceed the fixed maximum depth")
        let shallowRoot = fixture.appendingPathComponent("limited", isDirectory: true)
        var shallow = shallowRoot
        for _ in 0..<25 {
            shallow.appendPathComponent("d", isDirectory: true)
        }
        try fm.createDirectory(at: shallow, withIntermediateDirectories: true)
        let limitedResult = await StorageScanner.scan(url: shallowRoot, operations: limited) { _ in }
        try expect(limitedResult.issues.contains { $0.message.contains("階層が深い") } && !limitedResult.root.isAccessible,
                   "The descriptor budget must bound traversal depth")
        try expect(!limitedResult.issues.contains { $0.message.contains("上限") },
                   "Bounding the depth must prevent descriptor exhaustion")
        let unlimitedResult = await StorageScanner.scan(url: shallowRoot) { _ in }
        try expect(unlimitedResult.issues.isEmpty && unlimitedResult.root.sizeStatus == .complete,
                   "The default budget must traverse ordinary nesting completely")
        var currentLimit = rlimit()
        try expect(getrlimit(RLIMIT_NOFILE, &currentLimit) == 0, "Cannot read the open-file limit")
        let prepared = StorageScanner.prepareDescriptorLimit()
        try expect(prepared >= min(Int(clamping: currentLimit.rlim_cur), StorageScanner.preferredDescriptorLimit),
                   "Preparing the limit must never lower it")
        try fm.removeItem(at: shallowRoot)
        print("PASS descriptor-limited depth and open-file limit preparation")

        try await testOtherVolumeExclusion(in: fixture)

        if let volume = VolumeInfo.read(at: fixture) {
            try expect(volume.totalBytes > 0 && volume.availableBytes >= 0, "Volume capacity must be real and nonnegative")
            try expect(volume.availableBytes <= volume.totalBytes, "Free capacity must not exceed total capacity")
            print("PASS real volume capacity")
        } else {
            throw TestFailure.assertion("Could not read volume capacity for temporary fixture")
        }
        print("All scanner tests passed.")
    }

    private static func testOtherVolumeExclusion(in fixture: URL) async throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("mounts", isDirectory: true)
        let mounted = root.appendingPathComponent("mounted", isDirectory: true)
        let denied = root.appendingPathComponent("denied", isDirectory: true)
        try fm.createDirectory(at: mounted, withIntermediateDirectories: true)
        try fm.createDirectory(at: denied, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data(repeating: 1, count: 4_096).write(to: root.appendingPathComponent("local.bin"))
        try Data(repeating: 2, count: 4_096).write(to: mounted.appendingPathComponent("remote.bin"))

        let live = StorageScanOperations()
        // Report a different device for one folder, as a mount point would.
        func operations(denyingFolder: Bool) -> StorageScanOperations {
            StorageScanOperations(readMetadata: { descriptor, name, metadata in
                let status = live.readMetadata(descriptor, name, &metadata)
                if status == 0 && name == "mounted" { metadata.st_dev &+= 1 }
                return status
            }, openDirectory: { descriptor, name in
                if denyingFolder && name == "denied" {
                    errno = EACCES
                    return -1
                }
                return live.openDirectory(descriptor, name)
            })
        }
        let result = await StorageScanner.scan(url: root, operations: operations(denyingFolder: false)) { _ in }
        guard let excluded = result.root.children.first(where: { $0.name == "mounted" }) else {
            throw TestFailure.assertion("The mount point must remain visible in the tree")
        }
        try expect(excluded.isOtherVolume && excluded.sizeStatus == .otherVolume && excluded.allocatedSize == 0,
                   "A mount point must be marked as another volume without counting its contents")
        try expect(excluded.isAccessible && excluded.children.isEmpty, "Other volumes must never be traversed")
        try expect(result.root.isAccessible && result.root.sizeStatus == .complete,
                   "An intentional mount-point exclusion must not make ancestors partial")
        try expect(result.issues.count == 1 && result.issues.first?.kind == .otherVolume,
                   "The exclusion must stay visible as an informational issue")
        try expect(!result.isIncomplete, "Excluding other volumes alone must not make the scan incomplete")
        try expect(result.root.fileCount == 1, "Only the scanned volume's files are counted")

        let mixed = await StorageScanner.scan(url: root, operations: operations(denyingFolder: true)) { _ in }
        try expect(mixed.root.sizeStatus == .partial && mixed.isIncomplete,
                   "A real read failure must still make ancestors partial next to an excluded volume")
        try expect(mixed.issues.contains { $0.kind == .permissionDenied }
                   && mixed.issues.contains { $0.kind == .otherVolume },
                   "Read failures and mount-point exclusions must remain distinguishable")
        print("PASS other-volume exclusion keeps ancestors complete and stays distinct from read failures")
    }

    private static func testIncompleteSizeStatus(in fixture: URL) async throws {
        let fm = FileManager.default
        let root = fixture.appendingPathComponent("size-status", isDirectory: true)
        let parent = root.appendingPathComponent("parent", isDirectory: true)
        let denied = parent.appendingPathComponent("unreadable", isDirectory: true)
        try fm.createDirectory(at: denied, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data([1]).write(to: denied.appendingPathComponent("secret"))

        let live = StorageScanOperations()
        for code in [EACCES, EPERM] {
            for metadataFailure in [false, true] {
                let operations = StorageScanOperations(readMetadata: { descriptor, name, metadata in
                    if metadataFailure && name == "unreadable" {
                        errno = code
                        return -1
                    }
                    let status = live.readMetadata(descriptor, name, &metadata)
                    if status == 0 && metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) {
                        // Directory metadata alone must never imply a known subtree size.
                        metadata.st_blocks = 8
                    }
                    return status
                }, openDirectory: { descriptor, name in
                    if !metadataFailure && name == "unreadable" {
                        errno = code
                        return -1
                    }
                    return live.openDirectory(descriptor, name)
                })
                let unknown = await StorageScanner.scan(url: root, operations: operations) { _ in }
                guard let unknownParent = unknown.root.children.first,
                      let unreadable = unknownParent.children.first else {
                    throw TestFailure.assertion("Unreadable descendants must remain in the tree")
                }
                try expect(unreadable.sizeStatus == .unknown, "Both metadata and directory access denial must have unknown size")
                try expect(unknownParent.sizeStatus == .unknown && unknown.root.sizeStatus == .unknown,
                           "Only unknown descendants must not make an ancestor size look measured")
                try expect(unknown.root.allocatedSize == 8_192,
                           "Size presentation must preserve captured directory allocations")
                try expect(unknown.issues.first?.kind == .permissionDenied,
                           "Synthetic EACCES and EPERM must remain permission denials")

                let zero = parent.appendingPathComponent("empty.bin")
                try Data().write(to: zero)
                let partial = await StorageScanner.scan(url: root, operations: operations) { _ in }
                guard let partialParent = partial.root.children.first else {
                    throw TestFailure.assertion("Partly measured parent is absent")
                }
                try expect(partialParent.sizeStatus == .partial && partial.root.sizeStatus == .partial,
                           "A measured zero-byte file must propagate a partial size to every ancestor")
                try expect(partialParent.children.first { $0.name == "empty.bin" }?.sizeStatus == .complete,
                           "Zero-byte files must keep their measured complete size")
                try fm.removeItem(at: zero)
            }
        }

        let empty = parent.appendingPathComponent("empty-folder", isDirectory: true)
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        let emptyResult = await StorageScanner.scan(url: empty) { _ in }
        try expect(emptyResult.root.sizeStatus == .complete && emptyResult.root.fileCount == 0,
                   "A successfully read empty directory must have a complete size")
        let failedEnumeration = StorageScanOperations(readDirectory: { _ in
            errno = EACCES
            return nil
        })
        let unenumerated = await StorageScanner.scan(url: empty, operations: failedEnumeration) { _ in }
        try expect(unenumerated.root.sizeStatus == .unknown,
                   "Opening a directory without reading its contents must leave its size unknown")
        print("PASS unknown and partial sizes, permission errors, descendant propagation and measured zero sizes")
    }
}
