import Darwin
import Foundation

/// Only a verified result of this app's Trash operation creates a restore record.
/// Access time is excluded from the snapshot; opening a preview must not invalidate it.
struct RestoreRecord: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let originalURL: URL
    let trashURL: URL
    let trashedAt: Date
    let snapshot: FileSnapshot
    let originalParents: [TrashParentIdentity]
    let trashParents: [TrashParentIdentity]

    var name: String { originalURL.lastPathComponent }
}

struct RestoreResult: Sendable {
    let restored: Bool
    let message: String?
}

enum RestoreSafety {
    static func makeRecord(item: TrashPlanItem, trashURL: URL) throws -> RestoreRecord {
        guard trashURL.isFileURL, let before = item.entry.snapshot,
              let after = FileSnapshot.read(at: trashURL), before.matchesAfterMove(after),
              after.isRegularFile, after.linkCount == 1, !after.isLocked, !after.isSystemManaged else {
            throw TrashSafetyError.rejected("移動したファイルの識別情報を確認できないため、アプリからの復元は登録できませんでした。Finderで確認してください。")
        }
        guard try TrashSafety.parentIdentities(of: item.entry.url) == item.parents else {
            throw TrashSafetyError.rejected("移動中に元の保存場所が変更されたため、復元を登録できませんでした。Finderで確認してください。")
        }
        // Resolve the system's /var, /tmp and Data-volume aliases once at capture;
        // restoration subsequently walks every saved component without following links.
        let original = try TrashSafety.canonicalParentURL(of: item.entry.url)
        guard original == item.originalCanonicalURL else {
            throw TrashSafetyError.rejected("移動中に元の保存場所のパスが変更されたため、復元を登録できませんでした。Finderで確認してください。")
        }
        let trashed = try TrashSafety.canonicalParentURL(of: trashURL)
        guard original.path != trashed.path else {
            throw TrashSafetyError.rejected("ゴミ箱への移動先が元の場所と同じため、移動結果を復元履歴に登録できませんでした。Finderで確認してください。")
        }
        // A different file can reappear at the original name immediately after
        // trashing. Keep the verified record so the user can resolve that conflict;
        // restoration always checks for collisions again and never overwrites.
        let originalParents = try captureParents(of: original)
        let trashParents = try captureParents(of: trashed)
        guard FileSnapshot.read(at: trashed) == after,
              try TrashSafety.parentIdentities(of: item.entry.url) == item.parents else {
            throw TrashSafetyError.rejected("移動後のファイルまたは保存場所が変更されたため、復元を登録できませんでした。Finderで確認してください。")
        }
        return RestoreRecord(id: UUID(), originalURL: original, trashURL: trashed, trashedAt: Date(),
                             snapshot: after, originalParents: originalParents, trashParents: trashParents)
    }

    static func validateStructure(_ record: RestoreRecord) throws {
        guard validFileURL(record.originalURL), validFileURL(record.trashURL),
              record.originalURL.path != record.trashURL.path,
              record.snapshot.isRegularFile, record.snapshot.linkCount == 1,
              !record.snapshot.isLocked, !record.snapshot.isSystemManaged,
              record.snapshot.logicalSize >= 0,
              record.trashedAt.timeIntervalSince1970.isFinite,
              validParents(record.originalParents, of: record.originalURL),
              validParents(record.trashParents, of: record.trashURL),
              record.originalParents.first?.device == record.snapshot.device,
              record.trashParents.first?.device == record.snapshot.device else {
            throw TrashSafetyError.rejected("復元履歴の形式またはファイル情報が不正です。安全のため復元を中止しました。")
        }
    }

    static func captureParents(of url: URL) throws -> [TrashParentIdentity] {
        var result: [TrashParentIdentity] = []
        var parent = url.deletingLastPathComponent()
        while true {
            var metadata = stat()
            guard parent.path.withCString({ lstat($0, &metadata) }) == 0,
                  metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
                throw failure("保存場所にリンクまたはアクセスできないフォルダがあります")
            }
            result.append(TrashParentIdentity(path: parent.path, device: metadata.st_dev,
                                              inode: metadata.st_ino, mode: metadata.st_mode))
            if parent.path == "/" { break }
            parent = parent.deletingLastPathComponent()
        }
        let descriptor = try openParent(of: url, expected: result)
        close(descriptor)
        return result
    }

    /// Returns a pinned descriptor reached component by component from root.
    /// No user-created symlink can redirect an intermediate path component.
    /// Search-only descriptors avoid requesting directory enumeration permission;
    /// restoring a known Trash item does not require reading all Trash contents.
    static func openParent(of url: URL, expected: [TrashParentIdentity]) throws -> Int32 {
        guard validParents(expected, of: url) else {
            throw TrashSafetyError.rejected("保存場所の記録が不正です。安全のため復元を中止しました。")
        }
        let chain = Array(expected.reversed())
        var descriptor = open("/", O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure("保存場所を開けません") }
        do {
            try checkDirectory(descriptor, matches: chain[0])
            for identity in chain.dropFirst() {
                let child = URL(fileURLWithPath: identity.path).lastPathComponent
                let next = child.withCString { openat(descriptor, $0, O_SEARCH | O_NOFOLLOW | O_CLOEXEC) }
                guard next >= 0 else { throw failure("保存場所が見つからないか、リンクまたはアクセスできない場所に変更されています") }
                close(descriptor)
                descriptor = next
                try checkDirectory(descriptor, matches: identity)
            }
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    static func checkCurrentParents(_ record: RestoreRecord) throws {
        let destination = try openParent(of: record.originalURL, expected: record.originalParents)
        defer { close(destination) }
        let source = try openParent(of: record.trashURL, expected: record.trashParents)
        close(source)
    }

    static func snapshot(at name: String, relativeTo descriptor: Int32) -> FileSnapshot? {
        var metadata = stat()
        guard name.withCString({ fstatat(descriptor, $0, &metadata, AT_SYMLINK_NOFOLLOW) }) == 0 else { return nil }
        return FileSnapshot(metadata: metadata)
    }

    static func exists(_ url: URL) -> Bool {
        var metadata = stat()
        return url.path.withCString { lstat($0, &metadata) } == 0 || errno != ENOENT
    }

    private static func validFileURL(_ url: URL) -> Bool {
        url.isFileURL && url.host.map { $0.isEmpty || $0 == "localhost" } != false
            && url.path.hasPrefix("/") && url.path != "/" && !url.path.contains("\0")
            && !url.pathComponents.contains(where: { $0 == "." || $0 == ".." })
            && !["", ".", ".."].contains(url.lastPathComponent)
    }

    private static func validParents(_ parents: [TrashParentIdentity], of url: URL) -> Bool {
        guard !parents.isEmpty, parents.count <= 1024 else { return false }
        var parent = url.deletingLastPathComponent()
        for (index, identity) in parents.enumerated() {
            guard identity.path == parent.path, identity.mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return false }
            if parent.path == "/" { return index == parents.count - 1 }
            parent = parent.deletingLastPathComponent()
        }
        return false
    }

    private static func checkDirectory(_ descriptor: Int32, matches identity: TrashParentIdentity) throws {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_dev == identity.device, metadata.st_ino == identity.inode,
              metadata.st_mode == identity.mode else {
            throw TrashSafetyError.rejected("保存場所が移動時のフォルダと一致しません。安全のため復元を中止しました。")
        }
    }

    static func failure(_ prefix: String, code: Int32 = errno) -> TrashSafetyError {
        .rejected("\(prefix)。\(String(cString: strerror(code)))")
    }
}

enum RestoreExecutor {
    /// ctime can be updated by macOS after an item is placed in Trash. Restoration
    /// moves the recorded inode without overwriting another item; it is not content
    /// authentication. Surface attribute-only drift for the user's confirmation.
    static func notice(_ record: RestoreRecord) -> String? {
        guard let source = try? RestoreSafety.openParent(of: record.trashURL, expected: record.trashParents) else { return nil }
        defer { close(source) }
        guard let current = RestoreSafety.snapshot(at: record.trashURL.lastPathComponent, relativeTo: source),
              current != record.snapshot, current.matchesAfterMove(record.snapshot) else { return nil }
        return "移動後に属性情報が更新されています。サイズと更新日時は同じですが、内容を確認してから復元してください。"
    }

    static func restriction(_ record: RestoreRecord) -> String? {
        do {
            try RestoreSafety.validateStructure(record)
            let source = try RestoreSafety.openParent(of: record.trashURL, expected: record.trashParents)
            defer { close(source) }
            let destination = try RestoreSafety.openParent(of: record.originalURL, expected: record.originalParents)
            defer { close(destination) }
            try validate(record, source: source, destination: destination)
            return nil
        } catch { return error.localizedDescription }
    }

    static func execute(_ record: RestoreRecord) -> RestoreResult {
        execute(record, beforeMove: {})
    }

    /// The hook is for deterministic collision/change tests; production never suspends.
    static func execute(_ record: RestoreRecord, beforeMove: () throws -> Void,
                        beforeRename: () throws -> Void = {}) -> RestoreResult {
        do {
            try RestoreSafety.validateStructure(record)
            let source = try RestoreSafety.openParent(of: record.trashURL, expected: record.trashParents)
            defer { close(source) }
            let destination = try RestoreSafety.openParent(of: record.originalURL, expected: record.originalParents)
            defer { close(destination) }
            try validate(record, source: source, destination: destination)
            try beforeMove()
            try RestoreSafety.checkCurrentParents(record)
            try validate(record, source: source, destination: destination)
            // Separate hook exercises a collision at the OS operation itself.
            try beforeRename()
            let status = record.trashURL.lastPathComponent.withCString { sourceName in
                record.originalURL.lastPathComponent.withCString { destinationName in
                    renameatx_np(source, sourceName, destination, destinationName, UInt32(RENAME_EXCL))
                }
            }
            guard status == 0 else {
                let code = errno
                if code == EEXIST || code == ENOTEMPTY {
                    throw TrashSafetyError.rejected("元の場所に同名の項目があります。上書きせず、ゴミ箱に残しました。")
                }
                if code == EXDEV {
                    throw TrashSafetyError.rejected("別のボリュームへの復元は行いません。ゴミ箱のファイルはそのままです。")
                }
                throw RestoreSafety.failure("復元できませんでした。ゴミ箱の状態を確認してください", code: code)
            }
            // Directory handles prevent redirection, but another process can still
            // rename a pinned directory. Report uncertainty instead of forgetting
            // the record when the original pathname no longer names the moved item.
            do {
                try RestoreSafety.checkCurrentParents(record)
                guard let restored = FileSnapshot.read(at: record.originalURL),
                      record.snapshot.matchesAfterMove(restored),
                      RestoreSafety.snapshot(at: record.trashURL.lastPathComponent, relativeTo: source) == nil,
                      errno == ENOENT else {
                    throw TrashSafetyError.rejected("復元後のファイルを確認できませんでした。元の場所とゴミ箱をFinderで確認してください。")
                }
            } catch {
                return RestoreResult(restored: false,
                    message: "移動は実行されましたが、保存場所または結果が変化したため復元を確認できません。Finderで確認してください。\n\(error.localizedDescription)")
            }
            return RestoreResult(restored: true, message: nil)
        } catch { return RestoreResult(restored: false, message: error.localizedDescription) }
    }

    private static func validate(_ record: RestoreRecord, source: Int32, destination: Int32) throws {
        guard let current = RestoreSafety.snapshot(at: record.trashURL.lastPathComponent, relativeTo: source) else {
            let code = errno
            if code == ENOENT {
                throw TrashSafetyError.rejected("記録されたファイルがゴミ箱に見つかりません。すでに移動または削除されている可能性があります。")
            }
            if code == EACCES || code == EPERM {
                throw TrashSafetyError.rejected("ゴミ箱のファイルにアクセスできず、同じファイルか確認できません。ファイルは移動せずに残しました。")
            }
            throw RestoreSafety.failure("ゴミ箱のファイル情報を確認できません", code: code)
        }
        guard current.matchesAfterMove(record.snapshot) else {
            if current.device != record.snapshot.device || current.inode != record.snapshot.inode {
                throw TrashSafetyError.rejected("ゴミ箱の同名ファイルが、移動したファイルと一致しません。安全のため復元を中止しました。")
            }
            throw TrashSafetyError.rejected("ゴミ箱のファイルのサイズ・更新日時または属性が移動後に変更されています。安全のため復元を中止しました。")
        }
        var existing = stat()
        let status = record.originalURL.lastPathComponent.withCString {
            fstatat(destination, $0, &existing, AT_SYMLINK_NOFOLLOW)
        }
        guard status != 0 else {
            throw TrashSafetyError.rejected("元の場所に同名の項目があります。上書きせず、ゴミ箱に残しました。")
        }
        guard errno == ENOENT else { throw RestoreSafety.failure("元の場所に同名の項目がないことを確認できません") }
    }
}
