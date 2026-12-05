import Foundation
import Darwin

/// A directory's place in the tree. Entries share these instead of each keeping
/// a full path. A node without a parent holds an absolute path in `name`.
final class StoragePath: Sendable {
    let name: String
    let parent: StoragePath?

    init(name: String, parent: StoragePath?) {
        self.name = name
        self.parent = parent
    }

    func path(appending leaf: String? = nil) -> String {
        var components = leaf.map { [$0] } ?? []
        var node: StoragePath? = self
        while let current = node {
            components.append(current.name)
            node = current.parent
        }
        var result = ""
        result.reserveCapacity(components.reduce(0) { $0 + $1.utf8.count + 1 })
        for component in components.reversed() {
            if !result.isEmpty && result.utf8.last != UInt8(ascii: "/") { result.append("/") }
            result.append(component)
        }
        return result
    }
}

/// Whether the captured bytes describe all, some, or none of an item's contents.
enum StorageSizeStatus: Sendable {
    case complete
    case partial
    case unknown
    /// A mount point of another volume, intentionally left out of this scan.
    /// Its contents are not counted, and that is not a read failure.
    case otherVolume
}

/// A point-in-time view of a filesystem entry. Sizes are bytes, not rounded units.
/// A scan holds one of these per item, so paths and URLs are built on demand: at
/// millions of items they would otherwise account for most of the app's memory.
final class StorageEntry: Identifiable, Sendable {
    let name: String
    private let parent: StoragePath
    let allocatedSize: Int64
    let logicalSize: Int64
    let children: [StorageEntry]
    let fileCount: Int
    let snapshot: FileSnapshot?
    // Seconds since 1970, or NaN when absent. Half the size of Date?.
    private let accessedSeconds: Double
    private let modifiedSeconds: Double
    private let createdSeconds: Double
    let isDirectory: Bool
    let isSymbolicLink: Bool
    /// False when this entry or part of its subtree could not be inspected.
    let isAccessible: Bool
    /// A directory's own allocation is not evidence that its contents were read.
    /// Stored at construction so presenting a size never walks the subtree.
    let sizeStatus: StorageSizeStatus

    var id: String { path }
    var path: String { parent.path(appending: name) }
    var url: URL { URL(fileURLWithPath: path, isDirectory: isDirectory) }
    /// The top of the path chain. Every scan creates its own, so comparing these
    /// by identity tells whether two entries came from the same scan.
    var scanAnchor: StoragePath {
        var node = parent
        while let next = node.parent { node = next }
        return node
    }
    var accessedAt: Date? { Self.date(accessedSeconds) }
    var modifiedAt: Date? { Self.date(modifiedSeconds) }
    var createdAt: Date? { Self.date(createdSeconds) }
    var isDataless: Bool { snapshot.map { $0.flags & UInt32(SF_DATALESS) != 0 } ?? false }
    var isOtherVolume: Bool { sizeStatus == .otherVolume }

    /// `isOtherVolume` marks an intentionally skipped mount point. It counts as
    /// accessible so that its parents keep a complete size.
    init(name: String, parent: StoragePath, isDirectory: Bool, isSymbolicLink: Bool,
         allocatedSize: Int64, logicalSize: Int64, modifiedAt: Date?, children: [StorageEntry],
         fileCount: Int, isAccessible: Bool, accessedAt: Date? = nil, createdAt: Date? = nil,
         snapshot: FileSnapshot? = nil, isOtherVolume: Bool = false) {
        self.name = name
        self.parent = parent
        self.isDirectory = isDirectory
        self.isSymbolicLink = isSymbolicLink
        self.allocatedSize = allocatedSize
        self.logicalSize = logicalSize
        self.modifiedSeconds = modifiedAt?.timeIntervalSince1970 ?? .nan
        self.children = children
        self.fileCount = fileCount
        self.isAccessible = isAccessible || isOtherVolume
        if isOtherVolume {
            self.sizeStatus = .otherVolume
        } else if isAccessible {
            self.sizeStatus = .complete
        } else {
            // Successful empty directories and zero-byte files are measured,
            // while a tree containing only unreadable entries remains unknown.
            self.sizeStatus = children.contains { $0.sizeStatus != .unknown } ? .partial : .unknown
        }
        self.accessedSeconds = accessedAt?.timeIntervalSince1970 ?? .nan
        self.createdSeconds = createdAt?.timeIntervalSince1970 ?? .nan
        self.snapshot = snapshot
    }

    private static func date(_ seconds: Double) -> Date? {
        seconds.isNaN ? nil : Date(timeIntervalSince1970: seconds)
    }
}

/// Captured during traversal, then compared again before a destructive operation.
/// Access time is deliberately excluded: merely previewing an item can change it.
struct FileSnapshot: Equatable, Codable, Sendable {
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let linkCount: Int
    let flags: UInt32
    let logicalSize: Int64
    private let modified: FileTimestamp
    private let changed: FileTimestamp
    private let created: FileTimestamp

    var isRegularFile: Bool { mode & mode_t(S_IFMT) == mode_t(S_IFREG) }
    var isLocked: Bool { flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) != 0 }
    /// Dataless placeholders can belong to providers other than iCloud. These
    /// flags also identify OS-managed items that must stay outside cleanup.
    var isSystemManaged: Bool { flags & UInt32(SF_DATALESS | SF_RESTRICTED | SF_NOUNLINK) != 0 }

    init(metadata: stat) {
        device = metadata.st_dev
        inode = metadata.st_ino
        mode = metadata.st_mode
        linkCount = Int(metadata.st_nlink)
        flags = metadata.st_flags
        logicalSize = Int64(metadata.st_size)
        modified = FileTimestamp(metadata.st_mtimespec)
        changed = FileTimestamp(metadata.st_ctimespec)
        created = FileTimestamp(metadata.st_birthtimespec)
    }

    /// A rename changes ctime; every other captured identity/content attribute must match.
    func matchesAfterMove(_ other: FileSnapshot) -> Bool {
        device == other.device && inode == other.inode && mode == other.mode
            && linkCount == other.linkCount && flags == other.flags
            && logicalSize == other.logicalSize && modified == other.modified && created == other.created
    }

    static func read(at url: URL) -> FileSnapshot? {
        var metadata = stat()
        guard url.withUnsafeFileSystemRepresentation({ path in
            guard let path else { return false }
            return lstat(path, &metadata) == 0
        }) else { return nil }
        return FileSnapshot(metadata: metadata)
    }
}

private struct FileTimestamp: Equatable, Codable, Sendable {
    let seconds: Int
    let nanoseconds: Int

    init(_ value: timespec) {
        seconds = value.tv_sec
        nanoseconds = value.tv_nsec
    }

    static func date(_ value: timespec) -> Date? {
        // Zero/negative dates represent absent metadata on some filesystems.
        guard value.tv_sec > 0, (0..<1_000_000_000).contains(value.tv_nsec) else { return nil }
        return Date(timeIntervalSince1970: Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000)
    }
}

enum ScanIssueKind: String, Sendable {
    /// An OS access denial; this does not distinguish privacy controls from filesystem permissions.
    case permissionDenied
    /// Intentionally omitted to preserve the user's local download state.
    case cloudNotDownloaded
    /// A mount point of another volume. Informational: the scanned volume
    /// itself was still read completely.
    case otherVolume
    case other
}

struct ScanIssue: Identifiable, Sendable {
    let id: String
    let path: String
    let message: String
    let kind: ScanIssueKind

    init(id: String, path: String, message: String, kind: ScanIssueKind = .other) {
        self.id = id
        self.path = path
        self.message = message
        self.kind = kind
    }
}

struct ScanProgress: Sendable {
    let filesScanned: Int
    let bytesScanned: Int64
    let currentPath: String
}

struct ScanResult: Sendable {
    let root: StorageEntry
    let issues: [ScanIssue]
    let startedAt: Date
    let finishedAt: Date
    let wasCancelled: Bool

    /// True when something within the scanned volume could not be measured.
    /// Skipping other volumes' mount points alone does not make a scan incomplete.
    var isIncomplete: Bool {
        wasCancelled || issues.contains { $0.kind != .otherVolume }
    }
}

/// Only metadata and locally available directories are read. These operations
/// can be substituted to test provider flags and eviction races without real
/// cloud accounts or permission to create SF_DATALESS objects.
struct StorageScanOperations: Sendable {
    var readMetadata: @Sendable (Int32, String, inout stat) -> Int32 = { descriptor, name, metadata in
        name.withCString { fstatat(descriptor, $0, &metadata, AT_SYMLINK_NOFOLLOW) }
    }
    var openDirectory: @Sendable (Int32, String) -> Int32 = { descriptor, name in
        name.withCString { openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
    }
    var readDirectory: @Sendable (UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>? = {
        readdir($0)
    }
    /// The process's open-file limit after any adjustment. Traversal keeps one
    /// directory descriptor open per level, so this bounds the scan depth.
    var descriptorLimit: @Sendable () -> Int = { StorageScanner.prepareDescriptorLimit() }
}

/// Call from a detached Task. No file contents are opened, symbolic links are
/// never followed, and cloud placeholders are never materialized by traversal.
/// Cancellation returns the already-measured part of the tree.
enum StorageScanner {
    static func scan(url: URL, fileAccess: LocalFileAccess = .live,
                     operations: StorageScanOperations = StorageScanOperations(),
                     progress: @escaping @Sendable (ScanProgress) -> Void) async -> ScanResult {
        scanOnCurrentThread(url: url, fileAccess: fileAccess, operations: operations, progress: progress)
    }

    /// Deepest nesting traversed even when the descriptor limit allows more.
    static let maximumDepth = 128
    /// Raised soft limit for open files. The macOS default (256) leaves little
    /// room once a deep scan holds a descriptor per level next to the app's own.
    static let preferredDescriptorLimit = 4_096

    /// Raise the soft RLIMIT_NOFILE toward `preferredDescriptorLimit`, within
    /// the hard limit, and return the limit now in effect.
    static func prepareDescriptorLimit() -> Int {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 256 }
        let preferred = rlim_t(preferredDescriptorLimit)
        if limit.rlim_cur < preferred {
            var raised = limit
            raised.rlim_cur = min(preferred, limit.rlim_max)
            if raised.rlim_cur > limit.rlim_cur, setrlimit(RLIMIT_NOFILE, &raised) == 0 {
                limit = raised
            }
        }
        return limit.rlim_cur >= rlim_t(Int.max) ? Int.max : Int(limit.rlim_cur)
    }

    /// Keep at least half of the descriptors for the rest of the app (widgets,
    /// panels, the restore journal), and never fewer than a usable depth.
    static func depthLimit(descriptorLimit: Int) -> Int {
        min(maximumDepth, max(16, descriptorLimit / 2))
    }

    private static func scanOnCurrentThread(url: URL, fileAccess: LocalFileAccess,
                                            operations: StorageScanOperations,
                                            progress: @escaping @Sendable (ScanProgress) -> Void) -> ScanResult {
        let started = Date()
        do {
            return try fileAccess.withoutMaterializing {
                // Protection includes root lookup: an intermediate folder may
                // be dataless even when the user selects a path beneath it.
                let rootURL = url.standardizedFileURL
                let scanner = Traversal(rootURL: rootURL, operations: operations,
                                        maximumDepth: depthLimit(descriptorLimit: operations.descriptorLimit()),
                                        progress: progress)
                scanner.emitProgress(path: rootURL.path, force: true)
                let root = scanner.visitRoot()
                scanner.emitProgress(path: rootURL.path, force: true)
                return ScanResult(root: root, issues: scanner.finalIssues(), startedAt: started,
                                  finishedAt: Date(), wasCancelled: Task.isCancelled)
            }
        } catch {
            // Do not attempt filesystem inspection with the default policy.
            let isRoot = url.path == "/"
            let root = StorageEntry(name: isRoot ? "/" : url.lastPathComponent,
                                    parent: StoragePath(name: isRoot ? "" : url.deletingLastPathComponent().path, parent: nil),
                                    isDirectory: false, isSymbolicLink: false, allocatedSize: 0, logicalSize: 0,
                                    modifiedAt: nil, children: [], fileCount: 0, isAccessible: false)
            let issue = ScanIssue(id: "download-protection", path: url.path,
                                  message: "クラウド項目のダウンロードを抑止できないため、スキャンを中止しました。")
            return ScanResult(root: root, issues: [issue], startedAt: started,
                              finishedAt: Date(), wasCancelled: Task.isCancelled)
        }
    }
}

private struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t
}

/// All mutable state stays on the scan's worker task; none is shared with the UI.
private final class Traversal {
    private let rootURL: URL
    private let operations: StorageScanOperations
    private let progress: @Sendable (ScanProgress) -> Void
    private var rootDevice: dev_t?
    private var hardLinks = Set<FileIdentity>()
    private var visitedDirectories = Set<FileIdentity>()
    private var issues: [ScanIssue] = []
    private var omittedIssueCount = 0
    private var filesScanned = 0
    private var bytesScanned: Int64 = 0
    private var lastProgress = Date.distantPast
    // Each level holds one directory descriptor open, so depth bounds descriptor use.
    private let maximumDepth: Int
    private let maximumIssues = 2_000

    init(rootURL: URL, operations: StorageScanOperations, maximumDepth: Int,
         progress: @escaping @Sendable (ScanProgress) -> Void) {
        self.rootURL = rootURL
        self.operations = operations
        self.maximumDepth = maximumDepth
        self.progress = progress
    }

    func finalIssues() -> [ScanIssue] {
        var result = issues
        if omittedIssueCount > 0 {
            result.append(ScanIssue(id: "omitted-issues", path: rootURL.path,
                                    message: "ほか \(omittedIssueCount) 件のスキップ・読み取りエラーがあります。"))
        }
        return result
    }

    func emitProgress(path: @autoclosure () -> String, force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastProgress) >= 0.15 else { return }
        lastProgress = now
        progress(ScanProgress(filesScanned: filesScanned, bytesScanned: bytesScanned, currentPath: path()))
    }

    private func recordIssue(path: String, message: String, kind: ScanIssueKind = .other) {
        guard issues.count < maximumIssues else {
            omittedIssueCount += 1
            return
        }
        issues.append(ScanIssue(id: "\(issues.count):\(path)", path: path, message: message, kind: kind))
    }

    private func recordPOSIXIssue(path: String, code: Int32) {
        if code == EDEADLK {
            recordCloudIssue(path: path)
            return
        }
        let message: String
        switch code {
        case EACCES, EPERM:
            message = "アクセス権がありません。"
        case ENOENT:
            message = "項目が見つかりません。スキャン中に移動または削除された可能性があります。"
        case ELOOP:
            message = "シンボリックリンクへの変更を検出したため、読み取りを省略しました。"
        case EMFILE, ENFILE:
            message = "同時に開けるファイル数の上限に達したため省略しました。このフォルダを個別に解析してください。"
        default:
            message = String(cString: strerror(code))
        }
        recordIssue(path: path, message: message,
                    kind: code == EACCES || code == EPERM ? .permissionDenied : .other)
    }

    private func recordCloudIssue(path: String) {
        recordIssue(path: path,
                    message: "未ダウンロードのクラウド項目は取得せずに省略しました。この配下の未取得データは集計に含まれません。",
                    kind: .cloudNotDownloaded)
    }

    private func entry(name: String, parent: StoragePath, metadata: stat? = nil, children: [StorageEntry] = [],
                       allocated: Int64 = 0, logical: Int64 = 0, count: Int = 0,
                       accessible: Bool = false, otherVolume: Bool = false) -> StorageEntry {
        let mode = metadata.map { $0.st_mode & mode_t(S_IFMT) }
        let date = metadata.flatMap { FileTimestamp.date($0.st_mtimespec) }
        return StorageEntry(name: name, parent: parent,
                            isDirectory: mode == mode_t(S_IFDIR),
                            isSymbolicLink: mode == mode_t(S_IFLNK), allocatedSize: allocated,
                            logicalSize: logical, modifiedAt: date, children: children,
                            fileCount: count, isAccessible: accessible,
                            accessedAt: metadata.flatMap { FileTimestamp.date($0.st_atimespec) },
                            createdAt: metadata.flatMap { FileTimestamp.date($0.st_birthtimespec) },
                            snapshot: metadata.map { FileSnapshot(metadata: $0) },
                            isOtherVolume: otherVolume)
    }

    /// An explicit heap stack avoids exhausting the small stack of a cooperative
    /// concurrency worker when a directory tree has many levels.
    private final class DirectoryFrame {
        let name: String
        let parent: StoragePath
        /// This directory's own location, shared by everything inside it.
        let location: StoragePath
        let metadata: stat
        let descriptor: Int32
        var directory: UnsafeMutablePointer<DIR>?
        var children: [StorageEntry] = []
        var allocated: Int64
        var logical: Int64 = 0
        var fileCount = 0
        var accessible = true

        init(name: String, parent: StoragePath, metadata: stat, descriptor: Int32,
             directory: UnsafeMutablePointer<DIR>, allocated: Int64) {
            self.name = name
            self.parent = parent
            location = StoragePath(name: name, parent: parent)
            self.metadata = metadata
            self.descriptor = descriptor
            self.directory = directory
            self.allocated = allocated
        }

        func append(_ child: StorageEntry) {
            children.append(child)
            allocated += child.allocatedSize
            logical += child.logicalSize
            fileCount += child.fileCount
            accessible = accessible && child.isAccessible
        }

        func closeDirectory() {
            if let directory { closedir(directory) }
            directory = nil
        }

        deinit { closeDirectory() }
    }

    private enum VisitOutcome {
        case entry(StorageEntry)
        case directory(DirectoryFrame)
    }

    func visitRoot() -> StorageEntry {
        let isFilesystemRoot = rootURL.path == "/"
        let parent = StoragePath(name: isFilesystemRoot ? "" : rootURL.deletingLastPathComponent().path, parent: nil)
        let initial = inspect(name: isFilesystemRoot ? "/" : rootURL.lastPathComponent, parent: parent,
                              parentDescriptor: AT_FDCWD, entryName: rootURL.path, depth: 0)
        guard case let .directory(root) = initial else {
            if case let .entry(result) = initial { return result }
            preconditionFailure("Unexpected scan state")
        }
        var stack: [DirectoryFrame] = [root]
        while let frame = stack.last {
            if Task.isCancelled {
                frame.accessible = false
            } else if let directory = frame.directory {
                errno = 0
                if let pointer = operations.readDirectory(directory) {
                    let name = withUnsafePointer(to: &pointer.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(pointer.pointee.d_namlen) + 1) {
                            String(cString: $0)
                        }
                    }
                    if name == "." || name == ".." { continue }
                    let outcome = inspect(name: name, parent: frame.location, parentDescriptor: frame.descriptor,
                                          entryName: name, depth: stack.count)
                    switch outcome {
                    case let .entry(child): frame.append(child)
                    case let .directory(childFrame): stack.append(childFrame)
                    }
                    continue
                }
                let errorCode = errno
                if errorCode != 0 {
                    frame.accessible = false
                    recordPOSIXIssue(path: frame.location.path(), code: errorCode)
                }
            }
            stack.removeLast()
            frame.closeDirectory()
            frame.children.sort {
                if $0.allocatedSize == $1.allocatedSize { return $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return $0.allocatedSize > $1.allocatedSize
            }
            let completed = entry(name: frame.name, parent: frame.parent,
                                  metadata: frame.metadata, children: frame.children,
                                  allocated: frame.allocated, logical: frame.logical,
                                  count: frame.fileCount, accessible: frame.accessible)
            if let parent = stack.last { parent.append(completed) }
            else { return completed }
        }
        preconditionFailure("Scanner must produce a root entry")
    }

    private func inspect(name: String, parent: StoragePath, parentDescriptor: Int32,
                         entryName: String, depth: Int) -> VisitOutcome {
        func path() -> String { parent.path(appending: name) }
        guard !Task.isCancelled else { return .entry(entry(name: name, parent: parent)) }
        var metadata = stat()
        // Relative fstatat/openat prevent a renamed or replaced ancestor from making
        // traversal follow a symlink into an unintended directory.
        guard operations.readMetadata(parentDescriptor, entryName, &metadata) == 0 else {
            let errorCode = errno
            recordPOSIXIssue(path: path(), code: errorCode)
            return .entry(entry(name: name, parent: parent))
        }
        let mode = metadata.st_mode & mode_t(S_IFMT)
        let isDirectory = mode == mode_t(S_IFDIR)
        if rootDevice == nil { rootDevice = metadata.st_dev }
        guard metadata.st_dev == rootDevice else {
            // A deliberate boundary, not a read failure: ancestors stay complete.
            recordIssue(path: path(), message: "別のボリュームのため集計から除外しました。このフォルダを個別に選択して解析できます。",
                        kind: .otherVolume)
            return .entry(entry(name: name, parent: parent, metadata: metadata, otherVolume: true))
        }

        let identity = FileIdentity(device: metadata.st_dev, inode: metadata.st_ino)
        var ownAllocated = max(0, Int64(metadata.st_blocks)) * 512
        // Hard links reference the same allocation. Keep every visible name but
        // attribute its physical bytes to the first encountered link only.
        if !isDirectory && metadata.st_nlink > 1 && !hardLinks.insert(identity).inserted {
            ownAllocated = 0
        }
        if !isDirectory {
            filesScanned += 1
            bytesScanned += ownAllocated
            emitProgress(path: path())
            return .entry(entry(name: name, parent: parent, metadata: metadata, allocated: ownAllocated,
                                logical: max(0, Int64(metadata.st_size)), count: 1, accessible: true))
        }

        // Opening/enumerating a dataless directory can fetch its contents. Keep
        // its own measured allocation, but never invent totals for its subtree.
        // The thread policy also covers eviction after this check and lookup of
        // an ancestor that was already dataless when the root was selected.
        guard metadata.st_flags & UInt32(SF_DATALESS) == 0 else {
            bytesScanned += ownAllocated
            emitProgress(path: path())
            recordCloudIssue(path: path())
            return .entry(entry(name: name, parent: parent, metadata: metadata, allocated: ownAllocated))
        }

        guard visitedDirectories.insert(identity).inserted else {
            recordIssue(path: path(), message: "同じディレクトリをすでに集計したため、重複する経路を省略しました。")
            return .entry(entry(name: name, parent: parent, metadata: metadata))
        }
        guard depth < maximumDepth else {
            recordIssue(path: path(), message: "フォルダの階層が深いため省略しました。このフォルダを個別に解析してください。")
            return .entry(entry(name: name, parent: parent, metadata: metadata))
        }

        let descriptor = operations.openDirectory(parentDescriptor, entryName)
        guard descriptor >= 0 else {
            let errorCode = errno
            recordPOSIXIssue(path: path(), code: errorCode)
            return .entry(entry(name: name, parent: parent, metadata: metadata))
        }
        // Validate that the directory didn't change between fstatat and openat.
        var openedMetadata = stat()
        guard fstat(descriptor, &openedMetadata) == 0,
              openedMetadata.st_dev == metadata.st_dev, openedMetadata.st_ino == metadata.st_ino else {
            close(descriptor)
            recordIssue(path: path(), message: "スキャン中に項目が変更されたため省略しました。再スキャンしてください。")
            return .entry(entry(name: name, parent: parent, metadata: metadata))
        }
        guard let directory = fdopendir(descriptor) else {
            let errorCode = errno
            close(descriptor)
            recordPOSIXIssue(path: path(), code: errorCode)
            return .entry(entry(name: name, parent: parent, metadata: metadata))
        }
        bytesScanned += ownAllocated
        emitProgress(path: path())
        return .directory(DirectoryFrame(name: name, parent: parent, metadata: metadata, descriptor: descriptor,
                                         directory: directory, allocated: ownAllocated))
    }
}
