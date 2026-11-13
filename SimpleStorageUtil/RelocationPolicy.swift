import Darwin
import Foundation

struct RelocationSettings: Equatable, Sendable {
    var minimumBytes: Int64 = 104_857_600
    var unusedDays: Int = 180
    /// Keep a small reserve; free space is still only a point-in-time estimate.
    var minimumFreeBytes: Int64 = 1_073_741_824
}

enum RelocationCategory: String, Sendable {
    case archive, everyday

    var title: String {
        switch self {
        case .archive: return "保管用の候補"
        case .everyday: return "SSDでの利用を検討"
        }
    }
}

struct RelocationAssessment: Equatable, Sendable {
    let category: RelocationCategory
    let reasons: [String]
    let cautions: [String]
}

/// A deterministic first pass over the existing scan. This never reads file
/// contents or filesystem metadata. Passing candidates must also be screened by
/// RelocationFileValidator before being displayed.
enum RelocationPolicy {
    private static let allowedRoots = ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"]
    private static let archiveExtensions: Set<String> = [
        "zip", "gz", "bz2", "xz", "tar", "tgz", "7z", "rar", "dmg", "iso", "pkg"
    ]
    private static let mediaExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "dng", "raw", "cr2", "cr3",
        "nef", "arw", "raf", "orf", "rw2", "mp4", "mov", "m4v", "mkv", "avi", "mpg",
        "mpeg", "webm", "mp3", "m4a", "wav", "aif", "aiff", "flac", "aac", "ogg", "alac"
    ]
    private static let documentExtensions: Set<String> = ["pdf", "epub"]
    private static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "appex", "kext", "photoslibrary", "photolibrary",
        "musiclibrary", "band", "logicx", "fcpbundle", "imovielibrary", "pages", "numbers", "key",
        "rtfd", "playground", "xcworkspace", "xcodeproj", "sparsebundle", "backupbundle", "scptd",
        "pvm", "vmwarevm", "utm", "vbox", "vmdk", "qcow2", "vdi"
    ]
    private static let managedNames: Set<String> = [
        ".git", ".hg", ".svn", ".ssh", ".gnupg", "node_modules", ".build", "deriveddata"
    ]
    private static let databaseExtensions: Set<String> = ["db", "sqlite", "sqlite3", "db3", "realm"]

    static func assess(_ entry: StorageEntry, destination: ExternalStorageProfile,
                       settings: RelocationSettings, now: Date, homeDirectory: URL,
                       sourcePhysicalStoreIDs: Set<String> = []) -> RelocationAssessment? {
        guard entry.isAccessible, !entry.isDirectory, !entry.isSymbolicLink,
              let snapshot = entry.snapshot, snapshot.isRegularFile, snapshot.linkCount == 1,
              !snapshot.isLocked, !snapshot.isSystemManaged,
              entry.allocatedSize >= max(1, settings.minimumBytes), entry.logicalSize > 0,
              snapshot.logicalSize == entry.logicalSize,
              permittedRoot(for: entry.path, homeDirectory: homeDirectory) != nil,
              !hasProtectedComponent(entry.path), destination.isWritable,
              destination.deviceID != snapshot.device,
              sourcePhysicalStoreIDs.isDisjoint(with: destination.physicalStoreIDs),
              let available = destination.availableBytes, available >= 0 else { return nil }

        let reserve = max(0, settings.minimumFreeBytes)
        // Subtract instead of adding sizes, including for malformed/huge metadata.
        guard available >= reserve, entry.logicalSize <= available - reserve else { return nil }
        if let maximum = destination.maximumFileSize, entry.logicalSize > maximum { return nil }
        let sourcePath = normalizedPath(entry.path)
        let destinationPath = normalizedPath(destination.mountURL.path)
        guard sourcePath != destinationPath, !sourcePath.hasPrefix(destinationPath + "/") else { return nil }

        let ext = (entry.name as NSString).pathExtension.lowercased()
        let isMedia = mediaExtensions.contains(ext)
        let isArchive = archiveExtensions.contains(ext)
        let isDocument = documentExtensions.contains(ext)
        guard isMedia || isArchive || isDocument else { return nil }
        guard now.timeIntervalSince1970.isFinite, now.timeIntervalSince1970 > 0 else { return nil }
        let days = max(1, settings.unusedDays)
        let threshold = now.addingTimeInterval(-Double(days) * 86_400)
        let dates = [entry.accessedAt, entry.modifiedAt, entry.createdAt]
        let hasOldRecords = dates.allSatisfy { date in
            guard let date, date.timeIntervalSince1970.isFinite, date.timeIntervalSince1970 > 0 else { return false }
            return date <= threshold && date <= now
        }
        // Recent files require a known SSD and a recognized media format. Even
        // then this is a review candidate, never a claim about active workloads.
        guard hasOldRecords || (destination.medium == .ssd && isMedia) else { return nil }

        let category: RelocationCategory = hasOldRecords ? .archive : .everyday
        var reasons = [isMedia ? "大容量の写真・動画・音声ファイル" :
                        (isArchive ? "大容量のアーカイブ・配布物" : "大容量のPDF・電子書籍")]
        var cautions = [
            "ほかのファイルやアプリから参照されているかは未確認です。保存場所を変える前に確認してください。",
            "容量はこのファイル単体の目安です。コピー時の必要容量や元のディスクで解放される容量は異なる場合があります。"
        ]
        if hasOldRecords {
            reasons.append("アクセス・更新・作成の記録がすべて\(days)日以上前")
            cautions.append("日時は利用実態を完全には表しません。今も必要なファイルか確認してください。")
        } else {
            cautions.append("利用頻度や必要な読み書き速度は未確認です。編集中の素材は関連アプリの手順で保存場所を変更してください。")
            if dates.contains(where: { $0 == nil || !($0?.timeIntervalSince1970.isFinite ?? false) || ($0 ?? now) > now || ($0?.timeIntervalSince1970 ?? 0) <= 0 }) {
                cautions.append("不明・不正・未来の日時があるため、長期未利用とは判定していません。")
            }
        }
        switch destination.medium {
        case .hdd:
            reasons.append("HDDでの保管を検討できるファイル")
            cautions.append("頻繁な編集や細かな読み書きが必要な用途には向かない場合があります。")
        case .ssd:
            reasons.append(hasOldRecords ? "SSDでの保管・読み出しを検討できるファイル" : "SSDでの読み出しを検討できるメディア")
            cautions.append("接続規格だけでは実効速度は分かりません。取り外すとこのファイルを利用できなくなります。")
        case .unknown:
            reasons.append("媒体の種類が不明なため、保管用途に限って提案")
            cautions.append("SSD/HDDや実効速度を確認できていません。移動先での編集性能は評価していません。")
        }
        return RelocationAssessment(category: category, reasons: reasons, cautions: cautions)
    }

    /// Normalize only the known Data-volume spelling, without traversing links.
    fileprivate static func normalizedPath(_ path: String) -> String {
        let prefix = "/System/Volumes/Data"
        return path.hasPrefix(prefix + "/") ? String(path.dropFirst(prefix.count)) : path
    }

    fileprivate static func permittedRoot(for path: String, homeDirectory: URL) -> String? {
        guard !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        let normalized = normalizedPath(path)
        let home = normalizedPath(homeDirectory.path)
        guard let root = allowedRoots.map({ home + "/" + $0 }).first(where: { normalized.hasPrefix($0 + "/") }) else { return nil }
        return path == normalized ? root : "/System/Volumes/Data" + root
    }

    fileprivate static func hasProtectedComponent(_ path: String) -> Bool {
        path.split(separator: "/").contains { raw in
            let name = String(raw).lowercased()
            let ext = (name as NSString).pathExtension
            if managedNames.contains(name) || packageExtensions.contains(ext) || name.hasSuffix(".icloud") { return true }
            if databaseExtensions.contains(ext) { return true }
            return ["-wal", "-shm", "-journal"].contains { suffix in
                name.hasSuffix(suffix) && databaseExtensions.contains((String(name.dropLast(suffix.count)) as NSString).pathExtension)
            }
        }
    }
}

/// Metadata-only screening of likely candidates. One instance belongs to one
/// background evaluation; ancestor results are cached only during that run.
/// No filesystem changes or file-content reads are performed.
struct RelocationFileValidator {
    let homeDirectory: URL
    private var ancestors: [String: Bool] = [:]

    init(homeDirectory: URL) { self.homeDirectory = homeDirectory }

    mutating func isEligible(_ entry: StorageEntry) -> Bool {
        (try? LocalFileAccess.live.withoutMaterializing {
            isEligibleFromLocalMetadata(entry)
        }) ?? false
    }

    private mutating func isEligibleFromLocalMetadata(_ entry: StorageEntry) -> Bool {
        guard let snapshot = entry.snapshot, snapshot.isRegularFile, snapshot.linkCount == 1,
              !snapshot.isLocked, !snapshot.isSystemManaged,
              let root = RelocationPolicy.permittedRoot(for: entry.path, homeDirectory: homeDirectory),
              !RelocationPolicy.hasProtectedComponent(entry.path),
              FileSnapshot.read(at: entry.url) == snapshot else { return false }
        let canonical = entry.url.resolvingSymlinksInPath()
        if canonical.path != entry.path {
            // Accept only the actual OS Data-volume alias, never a user link.
            guard RelocationPolicy.normalizedPath(entry.path) == canonical.path,
                  FileSnapshot.read(at: canonical) == snapshot else { return false }
        }
        guard metadataAllows(entry.url, directory: false) else { return false }
        var parent = entry.url.deletingLastPathComponent()
        while true {
            let path = parent.path
            if let cached = ancestors[path] {
                if !cached { return false }
            } else {
                let allowed = metadataAllows(parent, directory: true)
                if ancestors.count >= 16_384 { ancestors.removeAll(keepingCapacity: true) }
                ancestors[path] = allowed
                if !allowed { return false }
            }
            if path == root { return true }
            let next = parent.deletingLastPathComponent()
            guard next.path != path else { return false }
            parent = next
        }
    }

    private func metadataAllows(_ url: URL, directory: Bool) -> Bool {
        guard let snapshot = FileSnapshot.read(at: url), !snapshot.isSystemManaged,
              !snapshot.isLocked,
              snapshot.mode & mode_t(S_IFMT) == mode_t(directory ? S_IFDIR : S_IFREG) else { return false }
        do {
            let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isSymbolicLinkKey, .isPackageKey, .isUbiquitousItemKey])
            guard values.isSymbolicLink == false, values.isPackage == false,
                  values.isUbiquitousItem != true else { return false }
        } catch { return false }
        if directory {
            // Detect unregistered bundles and common project roots as a unit.
            for marker in ["Contents/Info.plist", ".git", ".hg", ".svn", "Package.swift", "package.json", "Cargo.toml", "pyproject.toml", "go.mod"] {
                var metadata = stat()
                let exists = url.appendingPathComponent(marker).withUnsafeFileSystemRepresentation { path in
                    guard let path else { return true }
                    if lstat(path, &metadata) == 0 { return true }
                    return errno != ENOENT && errno != ENOTDIR
                }
                if exists { return false }
            }
        }
        return true
    }
}
