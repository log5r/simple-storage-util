import Foundation
import Darwin

/// A point-in-time view of a filesystem entry. Sizes are bytes, not rounded units.
struct StorageEntry: Identifiable, Sendable {
    let id: String
    let url: URL
    let name: String
    let isDirectory: Bool
    let isSymbolicLink: Bool
    let allocatedSize: Int64
    let logicalSize: Int64
    let modifiedAt: Date?
    let children: [StorageEntry]
    let fileCount: Int
    /// False when this entry or part of its subtree could not be inspected.
    let isAccessible: Bool
    let accessedAt: Date?
    let createdAt: Date?
    let snapshot: FileSnapshot?

    init(id: String, url: URL, name: String, isDirectory: Bool, isSymbolicLink: Bool,
         allocatedSize: Int64, logicalSize: Int64, modifiedAt: Date?, children: [StorageEntry],
         fileCount: Int, isAccessible: Bool, accessedAt: Date? = nil, createdAt: Date? = nil,
         snapshot: FileSnapshot? = nil) {
        self.id = id
        self.url = url
        self.name = name
        self.isDirectory = isDirectory
        self.isSymbolicLink = isSymbolicLink
        self.allocatedSize = allocatedSize
        self.logicalSize = logicalSize
        self.modifiedAt = modifiedAt
        self.children = children
        self.fileCount = fileCount
        self.isAccessible = isAccessible
        self.accessedAt = accessedAt
        self.createdAt = createdAt
        self.snapshot = snapshot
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

struct VolumeInfo: Sendable {
    let name: String
    let totalBytes: Int64
    let availableBytes: Int64

    static func read(at url: URL) -> VolumeInfo? {
        guard let values = try? url.resourceValues(forKeys: [
            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey
        ]), let total = values.volumeTotalCapacity, let available = values.volumeAvailableCapacity else {
            return nil
        }
        return VolumeInfo(name: values.volumeName ?? url.lastPathComponent,
                          totalBytes: Int64(total), availableBytes: Int64(available))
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
}

/// Call from a detached Task. No file contents are opened, and symbolic links are
/// never followed. Cancellation returns the already-measured part of the tree.
enum StorageScanner {
    static func scan(url: URL, progress: @escaping @Sendable (ScanProgress) -> Void) async -> ScanResult {
        let started = Date()
        let rootURL = url.standardizedFileURL
        let scanner = Traversal(rootURL: rootURL, progress: progress)
        scanner.emitProgress(path: rootURL.path, force: true)
        let root = scanner.visit(url: rootURL, parentDescriptor: AT_FDCWD,
                                 entryName: rootURL.path, depth: 0)
        scanner.emitProgress(path: rootURL.path, force: true)
        return ScanResult(root: root, issues: scanner.finalIssues(), startedAt: started,
                          finishedAt: Date(), wasCancelled: Task.isCancelled)
    }
}

private struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t
}

/// All mutable state stays on the scan's worker task; none is shared with the UI.
private final class Traversal {
    private let rootURL: URL
    private let progress: @Sendable (ScanProgress) -> Void
    private var rootDevice: dev_t?
    private var hardLinks = Set<FileIdentity>()
    private var visitedDirectories = Set<FileIdentity>()
    private var issues: [ScanIssue] = []
    private var omittedIssueCount = 0
    private var entriesVisited = 0
    private var filesScanned = 0
    private var bytesScanned: Int64 = 0
    private var lastProgress = Date.distantPast
    private var hitEntryLimit = false
    // Bound both memory and open directory descriptors on exceptionally large trees.
    private let maximumEntries = 500_000
    private let maximumDepth = 128
    private let maximumIssues = 2_000

    init(rootURL: URL, progress: @escaping @Sendable (ScanProgress) -> Void) {
        self.rootURL = rootURL
        self.progress = progress
    }

    func finalIssues() -> [ScanIssue] {
        var result = issues
        if omittedIssueCount > 0 {
            result.append(ScanIssue(id: "omitted-issues", path: rootURL.path,
                                    message: "ほか \(omittedIssueCount) 件の読み取りエラーがあります。"))
        }
        return result
    }

    func emitProgress(path: String, force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastProgress) >= 0.15 else { return }
        lastProgress = now
        progress(ScanProgress(filesScanned: filesScanned, bytesScanned: bytesScanned, currentPath: path))
    }

    private func recordIssue(path: String, message: String, kind: ScanIssueKind = .other) {
        guard issues.count < maximumIssues else {
            omittedIssueCount += 1
            return
        }
        issues.append(ScanIssue(id: "\(issues.count):\(path)", path: path, message: message, kind: kind))
    }

    private func recordPOSIXIssue(path: String, code: Int32) {
        let message: String
        switch code {
        case EACCES, EPERM:
            message = "アクセス権がありません。必要に応じてフルディスクアクセスを許可してください。"
        case ENOENT:
            message = "項目が見つかりません。スキャン中に移動または削除された可能性があります。"
        case ELOOP:
            message = "シンボリックリンクへの変更を検出したため、読み取りを省略しました。"
        default:
            message = String(cString: strerror(code))
        }
        recordIssue(path: path, message: message,
                    kind: code == EACCES || code == EPERM ? .permissionDenied : .other)
    }

    private func entry(url: URL, metadata: stat? = nil, children: [StorageEntry] = [],
                       allocated: Int64 = 0, logical: Int64 = 0, count: Int = 0,
                       accessible: Bool = false) -> StorageEntry {
        let mode = metadata.map { $0.st_mode & mode_t(S_IFMT) }
        let date = metadata.flatMap { FileTimestamp.date($0.st_mtimespec) }
        return StorageEntry(id: url.path, url: url,
                            name: url.path == "/" ? "/" : url.lastPathComponent,
                            isDirectory: mode == mode_t(S_IFDIR),
                            isSymbolicLink: mode == mode_t(S_IFLNK), allocatedSize: allocated,
                            logicalSize: logical, modifiedAt: date, children: children,
                            fileCount: count, isAccessible: accessible,
                            accessedAt: metadata.flatMap { FileTimestamp.date($0.st_atimespec) },
                            createdAt: metadata.flatMap { FileTimestamp.date($0.st_birthtimespec) },
                            snapshot: metadata.map { FileSnapshot(metadata: $0) })
    }

    /// An explicit heap stack avoids exhausting the small stack of a cooperative
    /// concurrency worker when a directory tree has many levels.
    private final class DirectoryFrame {
        let url: URL
        let metadata: stat
        let descriptor: Int32
        var directory: UnsafeMutablePointer<DIR>?
        var children: [StorageEntry] = []
        var allocated: Int64
        var logical: Int64 = 0
        var fileCount = 0
        var accessible = true

        init(url: URL, metadata: stat, descriptor: Int32, directory: UnsafeMutablePointer<DIR>, allocated: Int64) {
            self.url = url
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

    func visit(url: URL, parentDescriptor: Int32, entryName: String, depth: Int) -> StorageEntry {
        let initial = inspect(url: url, parentDescriptor: parentDescriptor, entryName: entryName, depth: depth)
        guard case let .directory(root) = initial else {
            if case let .entry(result) = initial { return result }
            preconditionFailure("Unexpected scan state")
        }
        var stack: [DirectoryFrame] = [root]
        while let frame = stack.last {
            if Task.isCancelled || hitEntryLimit {
                frame.accessible = false
            } else if let directory = frame.directory {
                errno = 0
                if let pointer = readdir(directory) {
                    let name = withUnsafePointer(to: &pointer.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(pointer.pointee.d_namlen) + 1) {
                            String(cString: $0)
                        }
                    }
                    if name == "." || name == ".." { continue }
                    if entriesVisited >= maximumEntries {
                        hitEntryLimit = true
                        recordIssue(path: rootURL.path, message: "500,000 件の上限に達したため、残りの項目は未集計です。対象フォルダを絞って解析してください。")
                        continue
                    }
                    let childURL = frame.url.appendingPathComponent(name, isDirectory: pointer.pointee.d_type == DT_DIR)
                    let outcome = autoreleasepool {
                        inspect(url: childURL, parentDescriptor: frame.descriptor, entryName: name, depth: stack.count)
                    }
                    switch outcome {
                    case let .entry(child): frame.append(child)
                    case let .directory(childFrame): stack.append(childFrame)
                    }
                    continue
                }
                let errorCode = errno
                if errorCode != 0 {
                    frame.accessible = false
                    recordPOSIXIssue(path: frame.url.path, code: errorCode)
                }
            }
            stack.removeLast()
            frame.closeDirectory()
            frame.children.sort {
                if $0.allocatedSize == $1.allocatedSize { return $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return $0.allocatedSize > $1.allocatedSize
            }
            let completed = entry(url: frame.url, metadata: frame.metadata, children: frame.children,
                                  allocated: frame.allocated, logical: frame.logical,
                                  count: frame.fileCount, accessible: frame.accessible)
            if let parent = stack.last { parent.append(completed) }
            else { return completed }
        }
        preconditionFailure("Scanner must produce a root entry")
    }

    private func inspect(url: URL, parentDescriptor: Int32, entryName: String, depth: Int) -> VisitOutcome {
        guard !Task.isCancelled else { return .entry(entry(url: url)) }
        var metadata = stat()
        // Relative fstatat/openat prevent a renamed or replaced ancestor from making
        // traversal follow a symlink into an unintended directory.
        guard entryName.withCString({ fstatat(parentDescriptor, $0, &metadata, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            let errorCode = errno
            recordPOSIXIssue(path: url.path, code: errorCode)
            return .entry(entry(url: url))
        }
        entriesVisited += 1
        let mode = metadata.st_mode & mode_t(S_IFMT)
        let isDirectory = mode == mode_t(S_IFDIR)
        if rootDevice == nil { rootDevice = metadata.st_dev }
        guard metadata.st_dev == rootDevice else {
            recordIssue(path: url.path, message: "別のボリュームのため省略しました。このフォルダを個別に選択して解析できます。")
            return .entry(entry(url: url, metadata: metadata))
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
            emitProgress(path: url.path)
            return .entry(entry(url: url, metadata: metadata, allocated: ownAllocated,
                                logical: max(0, Int64(metadata.st_size)), count: 1, accessible: true))
        }

        guard visitedDirectories.insert(identity).inserted else {
            recordIssue(path: url.path, message: "同じディレクトリをすでに集計したため、重複する経路を省略しました。")
            return .entry(entry(url: url, metadata: metadata))
        }
        guard depth < maximumDepth else {
            recordIssue(path: url.path, message: "フォルダの階層が深いため省略しました。このフォルダを個別に解析してください。")
            return .entry(entry(url: url, metadata: metadata))
        }

        let descriptor = entryName.withCString {
            openat(parentDescriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            let errorCode = errno
            recordPOSIXIssue(path: url.path, code: errorCode)
            return .entry(entry(url: url, metadata: metadata))
        }
        // Validate that the directory didn't change between fstatat and openat.
        var openedMetadata = stat()
        guard fstat(descriptor, &openedMetadata) == 0,
              openedMetadata.st_dev == metadata.st_dev, openedMetadata.st_ino == metadata.st_ino else {
            close(descriptor)
            recordIssue(path: url.path, message: "スキャン中に項目が変更されたため省略しました。再スキャンしてください。")
            return .entry(entry(url: url, metadata: metadata))
        }
        guard let directory = fdopendir(descriptor) else {
            let errorCode = errno
            close(descriptor)
            recordPOSIXIssue(path: url.path, code: errorCode)
            return .entry(entry(url: url, metadata: metadata))
        }
        bytesScanned += ownAllocated
        emitProgress(path: url.path)
        return .directory(DirectoryFrame(url: url, metadata: metadata, descriptor: descriptor,
                                         directory: directory, allocated: ownAllocated))
    }
}
