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
        let date = metadata.map {
            Date(timeIntervalSince1970: Double($0.st_mtimespec.tv_sec) + Double($0.st_mtimespec.tv_nsec) / 1_000_000_000)
        }
        return StorageEntry(id: url.path, url: url,
                            name: url.path == "/" ? "/" : url.lastPathComponent,
                            isDirectory: mode == mode_t(S_IFDIR),
                            isSymbolicLink: mode == mode_t(S_IFLNK), allocatedSize: allocated,
                            logicalSize: logical, modifiedAt: date, children: children,
                            fileCount: count, isAccessible: accessible)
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
