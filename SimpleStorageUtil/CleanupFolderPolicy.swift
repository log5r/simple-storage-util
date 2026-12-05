import Foundation

/// Folders that tend to hold many small, regenerable files. Judging them file
/// by file buries them below the largest-files limit, so they are reported as
/// one item each. The app never moves these folders: each kind explains how to
/// tidy it with the owning app or tool, and the folder can be opened in Finder.
enum CleanupFolderKind: String, CaseIterable, Sendable {
    case trash, appCache, packageCache, logs
    case xcodeDerivedData, xcodeArchives, deviceSupport, simulator, deviceBackup
    case projectDependencies, projectBuild

    var title: String {
        switch self {
        case .trash: return "ゴミ箱"
        case .appCache: return "アプリのキャッシュ"
        case .packageCache: return "パッケージマネージャのキャッシュ"
        case .logs: return "ログ"
        case .xcodeDerivedData: return "Xcodeのビルドデータ"
        case .xcodeArchives: return "Xcodeのアーカイブ"
        case .deviceSupport: return "Xcodeのデバイスサポート"
        case .simulator: return "シミュレータ"
        case .deviceBackup: return "iPhone・iPadのバックアップ"
        case .projectDependencies: return "プロジェクトの依存パッケージ"
        case .projectBuild: return "プロジェクトのビルド成果物"
        }
    }

    var symbol: String {
        switch self {
        case .trash: return "trash"
        case .appCache, .packageCache: return "internaldrive"
        case .logs: return "doc.text"
        case .xcodeDerivedData, .xcodeArchives, .deviceSupport, .projectBuild: return "hammer"
        case .simulator: return "iphone"
        case .deviceBackup: return "externaldrive.badge.timemachine"
        case .projectDependencies: return "shippingbox"
        }
    }

    /// How to reclaim the space without the app deleting anything itself.
    var guidance: String {
        switch self {
        case .trash:
            return "ゴミ箱を空にするまで空き容量は増えません。Finderでゴミ箱を開き、内容を確認してから空にしてください。"
        case .appCache:
            return "アプリが再作成するデータです。アプリを終了してから整理してください。ログインや設定が消えるアプリもあります。"
        case .packageCache:
            return "Homebrew・npm・Cargoなどのダウンロード済みパッケージです。各ツールのクリーンアップ機能（例: brew cleanup、npm cache clean）の利用をおすすめします。"
        case .logs:
            return "診断用の記録です。問題の調査中でなければ、古いものから整理できます。"
        case .xcodeDerivedData:
            return "Xcodeを終了してから削除すると、次回のビルドで再作成されます。"
        case .xcodeArchives:
            return "App Storeに提出したビルドやデバッグ用シンボルを含みます。Xcodeのオーガナイザで不要なものを確認してください。"
        case .deviceSupport:
            return "接続したデバイスのOSごとに作られます。今は使わないOSバージョンのフォルダを整理できます。"
        case .simulator:
            return "シミュレータのデータです。Xcodeの「Devices and Simulators」や xcrun simctl delete unavailable で整理してください。"
        case .deviceBackup:
            return "デバイスのバックアップです。Finderでデバイスを選び「バックアップを管理」から、不要なものだけを削除してください。"
        case .projectDependencies:
            return "package.jsonから再インストールできます。使っていないプロジェクトのものから整理してください。"
        case .projectBuild:
            return "ビルドで再作成されます。使っていないプロジェクトのものから整理してください。"
        }
    }
}

struct CleanupFolderGroup: Identifiable, Sendable {
    let entry: StorageEntry
    let kind: CleanupFolderKind
    var id: String { entry.id }
}

enum CleanupFolderPolicy {
    /// Caches under ~/Library/Caches that belong to package managers.
    private static let packageCacheNames: Set<String> = [
        "Homebrew", "pip", "pip-tools", "CocoaPods", "Yarn", "pnpm", "org.swift.swiftpm",
        "go-build", "ms-playwright", "node-gyp", "deno", "pypoetry", "uv"
    ]
    /// Package caches at fixed places in the home folder, as path components.
    private static let homePackageCaches: Set<[String]> = [
        [".npm"], [".pnpm-store"], [".yarn", "berry", "cache"], [".bun", "install", "cache"],
        [".cargo", "registry"], [".cargo", "git"], [".gradle", "caches"], [".m2", "repository"],
        [".cache"], ["go", "pkg", "mod"], ["Library", "pnpm", "store"]
    ]
    private static let xcode = ["Library", "Developer", "Xcode"]

    /// Finds recognized folders in the scanned part of the home folder. A
    /// recognized folder is reported once and not searched further, so groups
    /// never overlap and no bytes are counted twice. Uses only captured names
    /// and sizes: no filesystem access.
    static func groups(in root: StorageEntry, homePath: String) -> [CleanupFolderGroup] {
        let rootPath = CleanupPolicy.classificationPath(root.path)
        let home = homePath.split(separator: "/").map(String.init)
        let scanned = rootPath.split(separator: "/").map(String.init)
        var start = root
        let relative: [String]
        if scanned.starts(with: home) {
            relative = Array(scanned.dropFirst(home.count))
        } else if home.starts(with: scanned) {
            // A scan of the whole disk: descend to the home folder by name.
            for name in home.dropFirst(scanned.count) {
                guard let next = start.children.first(where: { $0.name == name && $0.isDirectory && !$0.isSymbolicLink })
                else { return [] }
                start = next
            }
            relative = []
        } else {
            return []
        }

        var result: [CleanupFolderGroup] = []
        var pending: [(entry: StorageEntry, relative: [String], parent: StorageEntry?)] = [(start, relative, nil)]
        while let item = pending.popLast() {
            let (entry, components, parent) = (item.entry, item.relative, item.parent)
            if Task.isCancelled { return [] }
            guard entry.isDirectory, !entry.isSymbolicLink else { continue }
            if let kind = kind(of: components, siblings: parent?.children ?? []) {
                if entry.allocatedSize > 0 || kind == .trash {
                    result.append(CleanupFolderGroup(entry: entry, kind: kind))
                }
                continue
            }
            for child in entry.children where child.isDirectory && !child.isSymbolicLink {
                pending.append((child, components + [child.name], entry))
            }
        }
        return result.sorted {
            $0.entry.allocatedSize == $1.entry.allocatedSize
                ? $0.entry.path < $1.entry.path : $0.entry.allocatedSize > $1.entry.allocatedSize
        }
    }

    /// `components` is the folder's path below the home folder.
    static func kind(of components: [String], siblings: [StorageEntry]) -> CleanupFolderKind? {
        guard let name = components.last else { return nil }
        if components == [".Trash"] { return .trash }
        if homePackageCaches.contains(components) { return .packageCache }
        if components.count == 3, components[0] == "Library", components[1] == "Caches" {
            return packageCacheNames.contains(name) ? .packageCache : .appCache
        }
        if components == ["Library", "Logs"] { return .logs }
        if components.count == 4, components.starts(with: xcode) {
            switch name {
            case "DerivedData": return .xcodeDerivedData
            case "Archives": return .xcodeArchives
            default: if name.hasSuffix(" DeviceSupport") { return .deviceSupport }
            }
        }
        if components == ["Library", "Developer", "CoreSimulator", "Devices"]
            || components == ["Library", "Developer", "CoreSimulator", "Caches"] {
            return .simulator
        }
        if components.count == 5,
           components.starts(with: ["Library", "Application Support", "MobileSync", "Backup"]) {
            return .deviceBackup
        }
        // Project folders live outside Library and the tools' own dot folders.
        guard components.count > 1, components[0] != "Library", !components[0].hasPrefix(".") else { return nil }
        func hasSibling(_ file: String) -> Bool {
            siblings.contains { $0.name == file && !$0.isDirectory }
        }
        switch name {
        case "node_modules" where hasSibling("package.json"): return .projectDependencies
        case ".build" where hasSibling("Package.swift"): return .projectBuild
        case "target" where hasSibling("Cargo.toml"): return .projectBuild
        default: return nil
        }
    }
}

/// Whether the cleanup screen lists individual files or recognized folders.
enum CleanupScope: String, CaseIterable, Identifiable, Sendable {
    case files, folders

    var id: String { rawValue }
    var title: String {
        switch self {
        case .files: return "ファイル"
        case .folders: return "フォルダのまとまり"
        }
    }
}
