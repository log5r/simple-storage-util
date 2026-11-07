import Foundation

struct CleanupSettings: Equatable, Sendable {
    var unusedDays: Int = 180
    var minimumBytes: Int64 = 1_073_741_824
}

enum CleanupFilter: String, CaseIterable, Identifiable, Sendable {
    case all, old, downloads, caches, large

    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "すべての候補"
        case .old: return "長期未利用の候補"
        case .downloads: return "古いダウンロード配布物"
        case .caches: return "古いキャッシュ・ログ"
        case .large: return "大きなファイル"
        }
    }
}

/// All that is kept per candidate. Reasons and cautions are built only for shown rows.
struct CleanupCategories: OptionSet, Sendable {
    let rawValue: UInt8

    static let old = CleanupCategories(rawValue: 1 << 0)
    static let downloads = CleanupCategories(rawValue: 1 << 1)
    static let caches = CleanupCategories(rawValue: 1 << 2)
    static let large = CleanupCategories(rawValue: 1 << 3)

    func matches(_ filter: CleanupFilter) -> Bool {
        switch filter {
        case .all: return true
        case .old: return contains(.old)
        case .downloads: return contains(.downloads)
        case .caches: return contains(.caches)
        case .large: return contains(.large)
        }
    }
}

struct CleanupAssessment: Sendable {
    let reasons: [String]
    let cautions: [String]
    let categories: CleanupCategories

    fileprivate init(reasons: [String], cautions: [String], categories: CleanupCategories) {
        self.reasons = reasons
        self.cautions = cautions
        self.categories = categories
    }

    func matches(filter: CleanupFilter) -> Bool {
        categories.matches(filter)
    }
}

/// Explains why a file merits review. Eligibility for Trash is checked separately.
/// No file contents, metadata reads, or inferred duplicate detection are needed.
enum CleanupPolicy {
    static func assess(_ entry: StorageEntry, settings: CleanupSettings, now: Date,
                       homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> CleanupAssessment? {
        guard entry.isAccessible, !entry.isDirectory, !entry.isSymbolicLink,
              entry.snapshot?.isRegularFile == true else { return nil }
        var reasons: [String] = []
        var cautions: [String] = []
        var categories = CleanupCategories()

        let dates = [entry.accessedAt, entry.modifiedAt, entry.createdAt]
        let threshold = now.addingTimeInterval(-Double(max(1, settings.unusedDays)) * 86_400)
        let isOld = dates.allSatisfy { date in
            guard let date, date.timeIntervalSince1970.isFinite, date.timeIntervalSince1970 > 0 else { return false }
            return date <= threshold && date <= now
        }
        if isOld {
            categories.insert(.old)
            reasons.append("最終アクセス・更新・作成がすべて\(max(1, settings.unusedDays))日以上前")
            cautions.append("アクセス日時は利用実態を完全には表しません。必要な保管資料でないか確認してください。")
        }

        // Location categories apply only to old files, and standardizing a URL
        // touches the filesystem, so skip it for the rest of a large inventory.
        if isOld {
            // Normalizing the Data-volume spelling only classifies a location; it
            // never grants permission to delete through that alias.
            let path = classificationPath(entry.url)
            let home = classificationPath(homeDirectory)
            let isDownload = isChild(path, of: home + "/Downloads")
            let distributionExtensions: Set<String> = ["zip", "gz", "bz2", "xz", "tar", "tgz", "7z", "rar", "dmg", "pkg", "iso"]
            if isDownload && distributionExtensions.contains(entry.url.pathExtension.lowercased()) {
                categories.insert(.downloads)
                reasons.append("Downloads内の古いアーカイブ・インストーラ")
                cautions.append("インストール済みか、元データが別にあるか、再入手できるかは確認していません。")
            }
            if isChild(path, of: home + "/Library/Caches") || isChild(path, of: home + "/Library/Logs") {
                categories.insert(.caches)
                reasons.append("ユーザーLibrary内の古いキャッシュ・ログ")
                cautions.append("関連アプリを閉じてください。キャッシュの再作成や診断用ログの消失に影響します。")
            }
        }
        if entry.allocatedSize >= max(1, settings.minimumBytes) {
            categories.insert(.large)
            let bytes = max(1, settings.minimumBytes)
            let size: String
            if bytes.isMultiple(of: 1_073_741_824) {
                size = "\(bytes / 1_073_741_824) GiB"
            } else if bytes.isMultiple(of: 1_048_576) {
                size = "\(bytes / 1_048_576) MiB"
            } else {
                size = "\(bytes.formatted()) バイト"
            }
            reasons.append("ディスク上のサイズが\(size)以上")
            cautions.append("大きさだけでは不要と判断できません。最近使ったファイルも含まれます。")
        }
        guard !categories.isEmpty else { return nil }
        if dates.contains(where: { $0 == nil }) {
            cautions.append("取得できない日時があるため、長期未利用とは判定していません。")
        } else if dates.contains(where: { ($0 ?? .distantPast) > now }) {
            cautions.append("未来の日時があるため、長期未利用とは判定していません。")
        }
        return CleanupAssessment(reasons: reasons, cautions: cautions, categories: categories)
    }

    private static func isChild(_ path: String, of root: String) -> Bool {
        path.hasPrefix(root + "/")
    }

    private static func classificationPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let prefix = "/System/Volumes/Data"
        return path.hasPrefix(prefix + "/") ? String(path.dropFirst(prefix.count)) : path
    }
}
