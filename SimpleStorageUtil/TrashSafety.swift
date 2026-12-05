import Darwin
import Foundation

struct TrashPlan: Identifiable, Sendable {
    let id = UUID()
    let items: [TrashPlanItem]
    var totalBytes: Int64 { items.reduce(0) { $0 + $1.entry.allocatedSize } }
}

struct TrashPlanItem: Identifiable, Sendable {
    let entry: StorageEntry
    var id: String { entry.id }
    let parents: [TrashParentIdentity]
    let originalCanonicalURL: URL
}

struct TrashParentIdentity: Equatable, Codable, Sendable {
    let path: String
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
}

enum TrashSafetyError: LocalizedError {
    case rejected(String)
    var errorDescription: String? {
        switch self { case let .rejected(message): return message }
    }
}

/// Eligibility and stale-result checks shared by single-file and batch cleanup.
/// No method here modifies files or opens their contents.
enum TrashSafety {
    private static let allowedRoots = [
        "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Library/Caches", "Library/Logs"
    ]
    private static let protectedPackageExtensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "appex", "kext", "photoslibrary", "photolibrary",
        "musiclibrary", "band", "pages", "numbers", "key", "rtfd", "playground", "xcworkspace",
        "xcodeproj", "sparsebundle", "backupbundle", "scptd"
    ]
    private static let databaseExtensions: Set<String> = ["db", "sqlite", "sqlite3", "db3", "realm"]
    private static let managedDirectoryNames: Set<String> = [".git", ".hg", ".svn", ".ssh", ".gnupg"]

    static func pathRestriction(_ url: URL,
                                homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        do {
            return try LocalFileAccess.live.withoutMaterializing {
                pathRestrictionFromLocalMetadata(url, homeDirectory: homeDirectory)
            }
        } catch {
            return "ダウンロードせずに保存場所を確認できないため、Finderで確認してください。"
        }
    }

    private static func pathRestrictionFromLocalMetadata(_ url: URL, homeDirectory: URL) -> String? {
        guard url.isFileURL else { return "ローカルファイルだけを整理できます。" }
        // Build a fresh URL so resourceValues cannot reuse metadata cached by a caller.
        let normalized = URL(fileURLWithPath: url.standardizedFileURL.path)
        let canonical = normalized.resolvingSymlinksInPath()
        let dataPrefix = "/System/Volumes/Data"
        // macOS firmlinks expose the same file at /Users and the Data-volume path.
        // Only this verified alias is accepted; user-created links are not followed.
        let verifiedDataAlias = normalized.path.hasPrefix(dataPrefix + "/")
            && canonical.path == String(normalized.path.dropFirst(dataPrefix.count))
            && sameIdentity(normalized, canonical)
        guard canonical.path == normalized.path || verifiedDataAlias else {
            return "リンクを含む場所はFinderで確認してください。"
        }

        let home = homeDirectory.standardizedFileURL
        var homes = [home]
        if !home.path.hasPrefix(dataPrefix + "/") {
            let dataHome = URL(fileURLWithPath: dataPrefix + home.path)
            if sameIdentity(home, dataHome) { homes.append(dataHome) }
        }
        guard let allowedRoot = homes.flatMap({ directory in
            allowedRoots.map { directory.appendingPathComponent($0) }
        }).first(where: { normalized.path.hasPrefix($0.path + "/") }) else {
            return "保護された場所です。内容を確認するにはFinderで表示してください。"
        }
        guard let current = FileSnapshot.read(at: normalized) else {
            return "この項目の状態を確認できません。もう一度分析してください。"
        }
        guard current.isRegularFile else {
            return "通常ファイルだけを移動できます。フォルダやリンクはFinderで確認してください。"
        }
        guard current.linkCount == 1 else {
            return "ハードリンクはほかの場所と同じデータを参照するため、Finderで確認してください。"
        }
        guard !current.isLocked else {
            return "ロックされたファイルは移動できません。Finderで確認してください。"
        }
        guard !current.isSystemManaged else {
            return "macOSやクラウドが管理するファイルはFinderで確認してください。"
        }
        if isDatabase(normalized.lastPathComponent) {
            return "データベースとその補助ファイルはFinderで確認してください。"
        }

        // A regular file inside a document package or a cloud-managed directory
        // must not become eligible merely because its own extension looks ordinary.
        var component = normalized
        while true {
            guard let componentSnapshot = FileSnapshot.read(at: component) else {
                return "保存場所の状態を確認できません。もう一度分析してください。"
            }
            if componentSnapshot.isSystemManaged {
                return "macOSやクラウドが管理する場所はFinderで確認してください。"
            }
            if managedDirectoryNames.contains(component.lastPathComponent.lowercased()) {
                return "バージョン管理や認証鍵の内部データはFinderで確認してください。"
            }
            if component.lastPathComponent.lowercased().hasSuffix(".icloud") {
                return "クラウドの項目はほかのデバイスにも影響するため、Finderで整理してください。"
            }
            if protectedPackageExtensions.contains(component.pathExtension.lowercased()) {
                return "アプリや書類パッケージの内部はFinderで確認してください。"
            }
            // Launch Services may not recognize an unregistered bundle's type.
            // Recognize its standard structure without reading Info.plist data.
            let bundleInfo = component.appendingPathComponent("Contents/Info.plist")
            var bundleMetadata = stat()
            if bundleInfo.path.withCString({ lstat($0, &bundleMetadata) }) == 0 {
                return "アプリや書類パッケージの内部はFinderで確認してください。"
            }
            if errno != ENOENT && errno != ENOTDIR {
                return "パッケージの構造を確認できません。Finderで確認してください。"
            }
            do {
                let values = try component.resourceValues(forKeys: [.isSymbolicLinkKey, .isUbiquitousItemKey, .isPackageKey])
                guard let isLink = values.isSymbolicLink, let isPackage = values.isPackage else {
                    return "項目の種類を確認できません。Finderで確認してください。"
                }
                if isLink { return "リンクを含む場所はFinderで確認してください。" }
                // Foundation normally returns nil for ordinary local items, so
                // unavailable ubiquity metadata cannot mean a positive verdict.
                // Dataless provider placeholders are rejected by stat flags above.
                if values.isUbiquitousItem == true {
                    return "iCloudの項目はほかのデバイスにも影響するため、Finderで整理してください。"
                }
                if isPackage {
                    return "アプリや書類パッケージの内部はFinderで確認してください。"
                }
            } catch {
                return "この項目の状態を確認できません。もう一度分析してください。"
            }
            if component.path == allowedRoot.path { break }
            let parent = component.deletingLastPathComponent()
            guard parent.path != component.path else {
                return "保存場所を確認できません。もう一度分析してください。"
            }
            component = parent
        }
        return nil
    }

    /// A pre-check from the scan's captured path and metadata only: it never
    /// touches the filesystem, so it can run over every cleanup candidate.
    /// Each rule mirrors one in `pathRestrictionFromLocalMetadata`, so an item
    /// rejected here would also be rejected live. Passing proves nothing: the
    /// live checks still run before selection and before every move.
    /// `homePath` uses the spelling of `CleanupContext.homePath`.
    static func capturedRestriction(path scannedPath: String, snapshot: FileSnapshot?, homePath: String) -> String? {
        let path = CleanupPolicy.classificationPath(scannedPath)
        guard let root = allowedRoots.first(where: { path.hasPrefix(homePath + "/" + $0 + "/") }) else {
            return "保護された場所です。内容を確認するにはFinderで表示してください。"
        }
        guard let snapshot, snapshot.isRegularFile else {
            return "通常ファイルだけを移動できます。フォルダやリンクはFinderで確認してください。"
        }
        guard snapshot.linkCount == 1 else {
            return "ハードリンクはほかの場所と同じデータを参照するため、Finderで確認してください。"
        }
        guard !snapshot.isLocked else {
            return "ロックされたファイルは移動できません。Finderで確認してください。"
        }
        guard !snapshot.isSystemManaged else {
            return "macOSやクラウドが管理するファイルはFinderで確認してください。"
        }
        let components = path.dropFirst(homePath.count + root.count + 2).split(separator: "/")
        if let name = components.last, isDatabase(String(name)) {
            return "データベースとその補助ファイルはFinderで確認してください。"
        }
        for component in components {
            let name = component.lowercased()
            if managedDirectoryNames.contains(name) {
                return "バージョン管理や認証鍵の内部データはFinderで確認してください。"
            }
            if name.hasSuffix(".icloud") {
                return "クラウドの項目はほかのデバイスにも影響するため、Finderで整理してください。"
            }
            if protectedPackageExtensions.contains((name as NSString).pathExtension) {
                return "アプリや書類パッケージの内部はFinderで確認してください。"
            }
        }
        return nil
    }

    static func restriction(_ entry: StorageEntry, scanRoot: URL?,
                            homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        do {
            return try LocalFileAccess.live.withoutMaterializing {
                restrictionFromLocalMetadata(entry, scanRoot: scanRoot, homeDirectory: homeDirectory)
            }
        } catch {
            return "ダウンロードせずにファイルを確認できないため、Finderで確認してください。"
        }
    }

    private static func restrictionFromLocalMetadata(_ entry: StorageEntry, scanRoot: URL?,
                                                     homeDirectory: URL) -> String? {
        if let scanRoot, entry.url.standardizedFileURL.path == scanRoot.standardizedFileURL.path {
            return "分析対象の項目自体は移動できません。"
        }
        guard entry.isAccessible else { return "読み取りが不完全な項目は移動できません。" }
        guard !entry.isDirectory, !entry.isSymbolicLink else {
            return "通常ファイルだけを移動できます。フォルダやリンクはFinderで確認してください。"
        }
        guard let snapshot = entry.snapshot, snapshot.isRegularFile else {
            return "分析時のファイル情報がありません。もう一度分析してください。"
        }
        if let reason = pathRestriction(entry.url, homeDirectory: homeDirectory) { return reason }
        guard FileSnapshot.read(at: entry.url) == snapshot else {
            return "分析後に項目が変更されました。もう一度分析してください。"
        }
        return nil
    }

    static func prepare(_ entries: [StorageEntry], scanRoot: URL?,
                        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> TrashPlan {
        try LocalFileAccess.live.withoutMaterializing {
            try prepareFromLocalMetadata(entries, scanRoot: scanRoot, homeDirectory: homeDirectory)
        }
    }

    private static func prepareFromLocalMetadata(_ entries: [StorageEntry], scanRoot: URL?,
                                                 homeDirectory: URL) throws -> TrashPlan {
        guard !entries.isEmpty else { throw TrashSafetyError.rejected("移動するファイルを選択してください。") }
        var seen = Set<String>()
        var items: [TrashPlanItem] = []
        for entry in entries {
            // The same physical file must never appear twice through path aliases.
            let canonicalPath = entry.url.standardizedFileURL.resolvingSymlinksInPath().path
            guard seen.insert(canonicalPath).inserted else {
                throw TrashSafetyError.rejected("同じファイルが重複しています。選択をやり直してください。")
            }
            let parents = try parentIdentities(of: entry.url)
            let originalCanonicalURL = try canonicalParentURL(of: entry.url)
            if let reason = restriction(entry, scanRoot: scanRoot, homeDirectory: homeDirectory) {
                throw TrashSafetyError.rejected("\(entry.url.path)\n\(reason)")
            }
            guard try parentIdentities(of: entry.url) == parents,
                  try canonicalParentURL(of: entry.url) == originalCanonicalURL else {
                throw TrashSafetyError.rejected("確認中に保存場所が変更されました。もう一度分析してください。")
            }
            items.append(TrashPlanItem(entry: entry, parents: parents, originalCanonicalURL: originalCanonicalURL))
        }
        return TrashPlan(items: items)
    }

    static func validate(_ item: TrashPlanItem, scanRoot: URL?,
                         homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        do {
            return try LocalFileAccess.live.withoutMaterializing {
                validateFromLocalMetadata(item, scanRoot: scanRoot, homeDirectory: homeDirectory)
            }
        } catch {
            return "ダウンロードせずにファイルを再確認できないため、移動を中止しました。"
        }
    }

    private static func validateFromLocalMetadata(_ item: TrashPlanItem, scanRoot: URL?,
                                                  homeDirectory: URL) -> String? {
        if let reason = restriction(item.entry, scanRoot: scanRoot, homeDirectory: homeDirectory) { return reason }
        guard let parents = try? parentIdentities(of: item.entry.url), parents == item.parents,
              (try? canonicalParentURL(of: item.entry.url)) == item.originalCanonicalURL else {
            return "確認後に保存場所が変更されました。もう一度分析してください。"
        }
        // The path-based recycle API is not atomic with these checks. Check again
        // at the end to minimize, rather than claim to eliminate, the race window.
        guard FileSnapshot.read(at: item.entry.url) == item.entry.snapshot else {
            return "確認後に項目が変更されました。もう一度分析してください。"
        }
        return nil
    }

    private static func sameIdentity(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let left = FileSnapshot.read(at: lhs), let right = FileSnapshot.read(at: rhs) else { return false }
        return left.device == right.device && left.inode == right.inode
    }

    private static func isDatabase(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        var base = lower
        for suffix in ["-wal", "-shm", "-journal"] where lower.hasSuffix(suffix) {
            base = String(lower.dropLast(suffix.count))
        }
        return databaseExtensions.contains(URL(fileURLWithPath: base).pathExtension)
    }

    /// Foundation rewrites /private/var to /var even when resolving symlinks.
    /// POSIX spelling is required for later component-wise O_NOFOLLOW traversal.
    static func canonicalParentURL(of url: URL) throws -> URL {
        let parent = url.deletingLastPathComponent()
        guard let path = parent.path.withCString({ realpath($0, nil) }) else {
            throw TrashSafetyError.rejected("保存場所の実パスを確認できません。")
        }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
            .appendingPathComponent(url.lastPathComponent)
    }

    static func parentIdentities(of url: URL) throws -> [TrashParentIdentity] {
        var result: [TrashParentIdentity] = []
        var parent = url.standardizedFileURL.deletingLastPathComponent()
        while true {
            var metadata = stat()
            // Follow only ancestors already checked by canonical-path validation;
            // stat also supports the OS's /var and /tmp aliases in test fixtures.
            guard parent.path.withCString({ stat($0, &metadata) }) == 0,
                  metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
                throw TrashSafetyError.rejected("保存場所を確認できません。もう一度分析してください。")
            }
            result.append(TrashParentIdentity(path: parent.path, device: metadata.st_dev,
                                              inode: metadata.st_ino, mode: metadata.st_mode))
            if parent.path == "/" { return result }
            parent = parent.deletingLastPathComponent()
        }
    }
}
