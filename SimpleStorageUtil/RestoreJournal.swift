import Darwin
import Foundation

/// A process-scoped lease; retain it for the whole read/modify/save batch.
final class RestoreJournalLock {
    private let descriptor: Int32
    fileprivate init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }
}

/// Stores only paths and identity metadata, never file contents. Callers hold an
/// exclusive lease across load + mutation + save to avoid losing another app's history.
final class RestoreJournal {
    private struct Document: Codable {
        let version: Int
        let records: [RestoreRecord]
    }

    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.log5.StorageScope", isDirectory: true)
            .appendingPathComponent("restore-history.json")
    }

    let url: URL
    private var directoryDescriptor: Int32 = -1
    private var directoryIdentity: TrashParentIdentity?
    private var directoryParents: [TrashParentIdentity]?

    init(url: URL = RestoreJournal.defaultURL) {
        // Only OS-owned aliases are expanded. Arbitrary user-created links remain
        // in the path and are rejected by prepare's O_NOFOLLOW component walk.
        var path = url.path
        for (alias, canonical) in [("/var", "/private/var"), ("/tmp", "/private/tmp")] {
            if path.hasPrefix(alias + "/"), let actual = realpath(alias, nil) {
                let matches = String(cString: actual) == canonical
                free(actual)
                if matches { path = canonical + String(path.dropFirst(alias.count)) }
                break
            }
        }
        self.url = url.isFileURL ? URL(fileURLWithPath: path) : url
    }
    deinit { if directoryDescriptor >= 0 { close(directoryDescriptor) } }

    /// Creates only the journal's private directory, never a restore destination.
    func prepare() throws {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0"),
              !["", ".", ".."].contains(url.lastPathComponent), url.path != "/",
              !url.pathComponents.contains(where: { $0 == "." || $0 == ".." }) else {
            throw TrashSafetyError.rejected("復元履歴の保存先が不正です。")
        }
        let parent = url.deletingLastPathComponent()
        if directoryDescriptor >= 0, let identity = directoryIdentity, let directoryParents {
            let currentParent = try RestoreSafety.openParent(of: url, expected: directoryParents)
            defer { close(currentParent) }
            var current = stat()
            guard parent.path.withCString({ lstat($0, &current) }) == 0,
                  current.st_dev == identity.device, current.st_ino == identity.inode,
                  current.st_mode == identity.mode else {
                throw TrashSafetyError.rejected("復元履歴の保存フォルダが変更されています。")
            }
            return
        }
        // Canonicalize only existing OS aliases (/tmp and /var). Other links are
        // refused by the component walk. No permissions on existing folders change.
        let parts = parent.pathComponents.filter { $0 != "/" }
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw RestoreSafety.failure("復元履歴の保存先を開けません") }
        do {
            for (index, part) in parts.enumerated() {
                var next = part.withCString { openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
                if next < 0, errno == ENOENT {
                    let made = part.withCString { mkdirat(descriptor, $0, mode_t(0o700)) }
                    guard made == 0 || errno == EEXIST else { throw RestoreSafety.failure("復元履歴の保存フォルダを作成できません") }
                    next = part.withCString { openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
                }
                guard next >= 0 else { throw RestoreSafety.failure("復元履歴の保存先にリンクまたはアクセスできない場所があります") }
                close(descriptor)
                descriptor = next
                if index == parts.count - 1 {
                    var metadata = stat()
                    guard fstat(descriptor, &metadata) == 0, metadata.st_uid == geteuid(),
                          metadata.st_mode & 0o777 == 0o700 else {
                        throw TrashSafetyError.rejected("復元履歴の保存フォルダは、このユーザーだけがアクセスできる必要があります。")
                    }
                    directoryIdentity = TrashParentIdentity(path: parent.path, device: metadata.st_dev,
                                                            inode: metadata.st_ino, mode: metadata.st_mode)
                }
            }
            guard directoryIdentity != nil else { throw TrashSafetyError.rejected("復元履歴をルートフォルダには保存できません。") }
            let parents = try RestoreSafety.captureParents(of: url)
            guard parents.first == directoryIdentity else {
                throw TrashSafetyError.rejected("復元履歴の保存フォルダが確認中に変更されました。")
            }
            directoryParents = parents
            directoryDescriptor = descriptor
        } catch { close(descriptor); throw error }
    }

    func acquireLock() throws -> RestoreJournalLock {
        try prepare()
        let descriptor = openat(directoryDescriptor, ".restore-history.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw RestoreSafety.failure("復元履歴をロックできません") }
        do {
            try validateFile(descriptor)
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                throw TrashSafetyError.rejected("別のStorageScopeが復元履歴を使用しています。その操作が終わってから再試行してください。")
            }
            return RestoreJournalLock(descriptor: descriptor)
        } catch { close(descriptor); throw error }
    }

    func load() throws -> [RestoreRecord] {
        // Launching the app to inspect storage does not create a history directory.
        // A missing parent means there cannot be saved records; mutation still
        // calls prepare under an exclusive lease before moving any files.
        if directoryDescriptor < 0 {
            var parentMetadata = stat()
            let status = url.deletingLastPathComponent().path.withCString { lstat($0, &parentMetadata) }
            if status != 0, errno == ENOENT { return [] }
        }
        try prepare()
        let descriptor = url.lastPathComponent.withCString {
            openat(directoryDescriptor, $0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        if descriptor < 0, errno == ENOENT { return [] }
        guard descriptor >= 0 else { throw RestoreSafety.failure("復元履歴を読み込めません") }
        defer { close(descriptor) }
        try validateFile(descriptor)
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_size >= 0, metadata.st_size <= 64 * 1024 * 1024 else {
            throw TrashSafetyError.rejected("復元履歴のサイズが不正です。安全のため操作を中止しました。")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw RestoreSafety.failure("復元履歴を読み込めません") }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 64 * 1024 * 1024 else { throw TrashSafetyError.rejected("復元履歴が大きすぎます。") }
        }
        do {
            let document = try JSONDecoder().decode(Document.self, from: data)
            guard document.version == 1 else { throw TrashSafetyError.rejected("このバージョンの復元履歴には対応していません。") }
            var identifiers = Set<UUID>()
            var sources = Set<String>()
            for record in document.records {
                try RestoreSafety.validateStructure(record)
                guard identifiers.insert(record.id).inserted, sources.insert(record.trashURL.path).inserted else {
                    throw TrashSafetyError.rejected("復元履歴に重複した記録があります。")
                }
            }
            return document.records
        } catch {
            throw TrashSafetyError.rejected("復元履歴を安全に読み込めません。履歴は上書きせず、操作を中止しました。\n\(error.localizedDescription)")
        }
    }

    func save(_ records: [RestoreRecord]) throws {
        try prepare()
        var identifiers = Set<UUID>()
        var sources = Set<String>()
        for record in records {
            try RestoreSafety.validateStructure(record)
            guard identifiers.insert(record.id).inserted, sources.insert(record.trashURL.path).inserted else {
                throw TrashSafetyError.rejected("重複した復元履歴は保存できません。")
            }
        }
        // Refuse unsafe existing entries; atomic rename only replaces this metadata
        // file, never any original file or Trash item.
        let existing = url.lastPathComponent.withCString {
            openat(directoryDescriptor, $0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        if existing >= 0 {
            do { try validateFile(existing); close(existing) } catch { close(existing); throw error }
        } else if errno != ENOENT { throw RestoreSafety.failure("復元履歴の状態を確認できません") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Document(version: 1, records: records))
        guard data.count <= 64 * 1024 * 1024 else { throw TrashSafetyError.rejected("復元履歴が大きすぎるため保存できません。") }
        let temporary = ".restore-history-\(UUID().uuidString).tmp"
        let descriptor = temporary.withCString {
            openat(directoryDescriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        }
        guard descriptor >= 0 else { throw RestoreSafety.failure("復元履歴の一時ファイルを作成できません") }
        defer {
            close(descriptor)
            temporary.withCString { _ = unlinkat(directoryDescriptor, $0, 0) }
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw RestoreSafety.failure("復元履歴を書き込めません") }
                offset += count
            }
        }
        guard fsync(descriptor) == 0 else { throw RestoreSafety.failure("復元履歴の保存を確認できません") }
        // Detect a renamed private directory before publishing the completed file.
        try prepare()
        let status = temporary.withCString { tempName in
            url.lastPathComponent.withCString { renameat(directoryDescriptor, tempName, directoryDescriptor, $0) }
        }
        guard status == 0 else { throw RestoreSafety.failure("復元履歴を更新できません") }
        guard fsync(directoryDescriptor) == 0 else { throw RestoreSafety.failure("復元履歴の更新を確認できません") }
    }

    private func validateFile(_ descriptor: Int32) throws {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), metadata.st_nlink == 1,
              metadata.st_uid == geteuid(), metadata.st_mode & 0o777 == 0o600 else {
            throw TrashSafetyError.rejected("復元履歴が通常の非公開ファイルではありません。安全のため操作を中止しました。")
        }
    }
}
