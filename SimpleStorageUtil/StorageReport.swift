import Foundation
import Darwin

/// Versioned, UTF-8 JSON exported from the captured scan, without inspecting the
/// source filesystem again. Entries are flat so consumers need no recursive
/// decoder, and each row is encoded separately to bound additional memory.
enum StorageReport {
    static let schemaVersion = 1

    static func suggestedFileName(for result: ScanResult) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss'Z'"
        return "StorageScope-\(formatter.string(from: result.finishedAt)).json"
    }

    /// Writes a sibling temporary file, then atomically replaces the destination.
    /// A failed or cancelled export leaves any existing destination untouched.
    /// Run on a worker task: large inventories can take time to encode and write.
    static func write(result: ScanResult, to destination: URL, exportedAt: Date = Date()) throws {
        guard destination.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        try Task.checkCancellation()
        let output = try AtomicReportOutput(destination: destination)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }

        try output.append("{\n  \"schemaVersion\": \(schemaVersion),\n  \"format\": \"storagescope.storage-report\",\n  \"exportedAt\": ")
        try output.append(encoder.encode(exportedAt))
        try output.append(",\n  \"scan\": ")
        try output.append(encoder.encode(ScanRecord(result: result)))
        try output.append(",\n  \"sizeSemantics\": ")
        try output.append(encoder.encode(SizeSemantics()))
        try output.append(",\n  \"entries\": [")

        // Keep one position per ancestor, rather than copying a wide folder's
        // children into a second inventory. The scan already owns every entry.
        var stack: [(entry: StorageEntry, childIndex: Int)] = [(result.root, -1)]
        var entryCount = 0
        while !stack.isEmpty {
            try Task.checkCancellation()
            let index = stack.count - 1
            let frame = stack[index]
            if frame.childIndex == -1 {
                if entryCount > 0 { try output.append(",") }
                try output.append("\n    ")
                let parentPath = index == 0 ? nil : stack[index - 1].entry.path
                try output.append(encoder.encode(EntryRecord(entry: frame.entry, parentPath: parentPath)))
                entryCount += 1
                stack[index].childIndex = 0
            } else if frame.childIndex < frame.entry.children.count {
                stack[index].childIndex += 1
                stack.append((frame.entry.children[frame.childIndex], -1))
            } else {
                stack.removeLast()
            }
        }

        try output.append("\n  ],\n  \"summary\": ")
        try output.append(encoder.encode(SummaryRecord(result: result, entryCount: entryCount)))
        try output.append(",\n  \"issues\": [")
        for (index, issue) in result.issues.enumerated() {
            try Task.checkCancellation()
            if index > 0 { try output.append(",") }
            try output.append("\n    ")
            try output.append(encoder.encode(IssueRecord(issue: issue)))
        }
        try output.append("\n  ]\n}\n")
        try Task.checkCancellation()
        try output.commit()
    }
}

private struct ScanRecord: Encodable {
    let rootPath: String
    let startedAt: Date
    let finishedAt: Date
    let wasCancelled: Bool
    let isComplete: Bool
    let issueDetailsTruncated: Bool

    init(result: ScanResult) {
        rootPath = result.root.path
        startedAt = result.startedAt
        finishedAt = result.finishedAt
        wasCancelled = result.wasCancelled
        isComplete = !result.isIncomplete && result.root.isAccessible
        issueDetailsTruncated = result.issues.contains { $0.id == "omitted-issues" }
    }
}

private struct SizeSemantics: Encodable {
    let unit = "bytes"
    let allocatedBytes = "Captured st_blocks * 512. Directory values include their own allocation and measured descendants. Hard-linked non-directory allocation is counted once per scan. Do not sum directory and descendant values together."
    let logicalBytes = "Captured logical size per non-directory path, including each hard-link name. Directory values sum measured descendants and exclude directory metadata."
    let fileCount = "Measured non-directory paths, including symbolic links. Directory values count measured descendants."
    let completeness = "A completed scan can omit unreadable, untraversed or unavailable cloud subtrees. Mount points of other volumes are excluded with zero bytes and an otherVolume issue, without making the scan incomplete. Check scan.isComplete, entry.isAccessible and issues. Sizes describe the captured scan, not current filesystem state."
}

private struct SummaryRecord: Encodable {
    let allocatedBytes: Int64
    let logicalBytes: Int64
    let fileCount: Int
    let entryCount: Int

    init(result: ScanResult, entryCount: Int) {
        allocatedBytes = result.root.allocatedSize
        logicalBytes = result.root.logicalSize
        fileCount = result.root.fileCount
        self.entryCount = entryCount
    }
}

private struct EntryRecord: Encodable {
    let entry: StorageEntry
    let parentPath: String?

    private enum CodingKeys: String, CodingKey {
        case path, parentPath, name, kind, allocatedBytes, logicalBytes, fileCount
        case isAccessible, isHidden, isDataless, accessedAt, modifiedAt, createdAt
    }

    private var kind: String {
        if entry.isSymbolicLink { return "symbolicLink" }
        if entry.isDirectory { return "directory" }
        guard let snapshot = entry.snapshot else { return "unknown" }
        return snapshot.isRegularFile ? "file" : "other"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entry.path, forKey: .path)
        try container.encode(parentPath, forKey: .parentPath)
        try container.encode(entry.name, forKey: .name)
        try container.encode(kind, forKey: .kind)
        try container.encode(entry.allocatedSize, forKey: .allocatedBytes)
        try container.encode(entry.logicalSize, forKey: .logicalBytes)
        try container.encode(entry.fileCount, forKey: .fileCount)
        try container.encode(entry.isAccessible, forKey: .isAccessible)
        // Dot names are hidden even when metadata is unavailable. Otherwise,
        // unknown metadata remains null rather than inventing a visible state.
        let hidden: Bool? = entry.name.hasPrefix(".") ? true : entry.snapshot.map { $0.flags & UInt32(UF_HIDDEN) != 0 }
        try container.encode(hidden, forKey: .isHidden)
        try container.encode(entry.snapshot.map { $0.flags & UInt32(SF_DATALESS) != 0 }, forKey: .isDataless)
        try container.encode(entry.accessedAt, forKey: .accessedAt)
        try container.encode(entry.modifiedAt, forKey: .modifiedAt)
        try container.encode(entry.createdAt, forKey: .createdAt)
    }
}

private struct IssueRecord: Encodable {
    let id: String
    let path: String
    let kind: String
    let message: String

    init(issue: ScanIssue) {
        id = issue.id
        path = issue.path
        kind = issue.kind.rawValue
        message = issue.message
    }
}

/// Only the export destination is accessed here; captured source paths are
/// plain strings throughout serialization, including paths to cloud items.
private final class AtomicReportOutput {
    private let destination: URL
    private let temporaryURL: URL
    private var descriptor: Int32
    private var ownsTemporaryFile = false
    private var committed = false
    private var buffer = Data()
    private let bufferLimit = 65_536

    init(destination: URL) throws {
        self.destination = destination
        temporaryURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".StorageScopeReport-\(UUID().uuidString).tmp")
        descriptor = temporaryURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        guard descriptor >= 0 else { throw Self.error(errno, destination: destination) }
        ownsTemporaryFile = true
        buffer.reserveCapacity(bufferLimit)
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
        if ownsTemporaryFile && !committed { try? FileManager.default.removeItem(at: temporaryURL) }
    }

    func append(_ string: String) throws {
        try append(Data(string.utf8))
    }

    func append(_ data: Data) throws {
        if buffer.count + data.count > bufferLimit { try flush() }
        if data.count >= bufferLimit {
            try write(data)
        } else {
            buffer.append(data)
        }
    }

    func commit() throws {
        try flush()
        guard fsync(descriptor) == 0 else { throw Self.error(errno, destination: destination) }
        let closing = descriptor
        descriptor = -1
        guard close(closing) == 0 else { throw Self.error(errno, destination: destination) }
        try Task.checkCancellation()
        let status = temporaryURL.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target in
                guard let source, let target else { return Int32(-1) }
                return rename(source, target)
            }
        }
        guard status == 0 else { throw Self.error(errno, destination: destination) }
        committed = true
    }

    private func flush() throws {
        try write(buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var position = 0
            while position < bytes.count {
                let count = Darwin.write(descriptor, base.advanced(by: position), bytes.count - position)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Self.error(count < 0 ? errno : EIO, destination: destination) }
                position += count
            }
        }
    }

    private static func error(_ code: Int32, destination: URL) -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: destination.path])
    }
}
