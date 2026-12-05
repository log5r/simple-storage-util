import Foundation

struct CleanupSettings: Equatable, Sendable {
    /// Age for ordinary files: every considered date must be at least this old.
    var unusedDays: Int = 180
    /// Shorter age for files that are cheap to reacquire or regenerate:
    /// installers and archives in Downloads, and user caches and logs.
    var shortLivedDays: Int = 30
    /// Spotlight, backups and previews can refresh access dates without the
    /// user opening a file. When off, only modification and creation count.
    var usesAccessDate = true
    /// Decimal units, matching the sizes Finder and this app display.
    var minimumBytes: Int64 = 1_000_000_000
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
    /// Not a category: the captured metadata already shows that the app would
    /// refuse to move this file, so it is hidden unless requested.
    static let restricted = CleanupCategories(rawValue: 1 << 7)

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

/// Locations derived once per evaluation instead of once per file.
struct CleanupContext: Sendable {
    let homePath: String
    let downloadsPath: String
    let cachesPath: String
    let logsPath: String

    init(homeDirectory: URL) {
        homePath = CleanupPolicy.classificationPath(homeDirectory.standardizedFileURL.path)
        downloadsPath = homePath + "/Downloads"
        cachesPath = homePath + "/Library/Caches"
        logsPath = homePath + "/Library/Logs"
    }
}

/// Explains why a file merits review. Eligibility for Trash is checked separately.
/// No file contents, metadata reads, or inferred duplicate detection are needed.
enum CleanupPolicy {
    static let distributionExtensions: Set<String> = [
        "zip", "gz", "bz2", "xz", "tar", "tgz", "7z", "rar", "dmg", "pkg", "iso"
    ]

    static func assess(_ entry: StorageEntry, settings: CleanupSettings, now: Date,
                       homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> CleanupAssessment? {
        assess(entry, settings: settings, now: now, context: CleanupContext(homeDirectory: homeDirectory))
    }

    static func assess(_ entry: StorageEntry, settings: CleanupSettings, now: Date,
                       context: CleanupContext) -> CleanupAssessment? {
        // Empty files, extra names of a hard-linked file (counted once by the
        // scanner) and cloud placeholders would free no local space.
        guard entry.isAccessible, !entry.isDirectory, !entry.isSymbolicLink,
              entry.snapshot?.isRegularFile == true,
              entry.allocatedSize > 0, !entry.isDataless else { return nil }
        var reasons: [String] = []
        var cautions: [String] = []
        var categories = CleanupCategories()

        let dates = settings.usesAccessDate
            ? [entry.accessedAt, entry.modifiedAt, entry.createdAt]
            : [entry.modifiedAt, entry.createdAt]
        func isOld(days: Int) -> Bool {
            let threshold = now.addingTimeInterval(-Double(days) * 86_400)
            return dates.allSatisfy { date in
                guard let date, date.timeIntervalSince1970.isFinite, date.timeIntervalSince1970 > 0 else { return false }
                return date <= threshold && date <= now
            }
        }
        let unusedDays = max(1, settings.unusedDays)
        let shortLivedDays = max(1, settings.shortLivedDays)
        let datesDescription = settings.usesAccessDate ? "最終アクセス・更新・作成" : "更新・作成"

        if isOld(days: unusedDays) {
            categories.insert(.old)
            reasons.append("\(datesDescription)がすべて\(unusedDays)日以上前")
            cautions.append(settings.usesAccessDate
                ? "アクセス日時は利用実態を完全には表しません。必要な保管資料でないか確認してください。"
                : "アクセス日時は判定に使っていません。最近開いたファイルでないか確認してください。")
        }

        // Building the path costs an allocation per file, so classify the
        // location only for files that are old enough to qualify by it.
        if isOld(days: shortLivedDays) {
            // Normalizing the Data-volume spelling only classifies a location; it
            // never grants permission to delete through that alias. The scanner
            // already standardized the path, so no filesystem access is needed.
            let path = classificationPath(entry.path)
            if isChild(path, of: context.downloadsPath)
                && distributionExtensions.contains((entry.name as NSString).pathExtension.lowercased()) {
                categories.insert(.downloads)
                reasons.append("Downloads内の\(shortLivedDays)日以上前のアーカイブ・インストーラ")
                cautions.append("インストール済みか、元データが別にあるか、再入手できるかは確認していません。")
            }
            if isChild(path, of: context.cachesPath) || isChild(path, of: context.logsPath) {
                categories.insert(.caches)
                reasons.append("ユーザーLibrary内の\(shortLivedDays)日以上前のキャッシュ・ログ")
                cautions.append("関連アプリを閉じてください。キャッシュの再作成や診断用ログの消失に影響します。")
            }
        }
        if entry.allocatedSize >= max(1, settings.minimumBytes) {
            categories.insert(.large)
            reasons.append("ディスク上のサイズが\(sizeDescription(max(1, settings.minimumBytes)))以上")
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

    /// Decimal units, as in Finder and the rest of this app (1 GB = 10^9 bytes).
    static func sizeDescription(_ bytes: Int64) -> String {
        if bytes.isMultiple(of: 1_000_000_000) { return "\(bytes / 1_000_000_000) GB" }
        if bytes.isMultiple(of: 1_000_000) { return "\(bytes / 1_000_000) MB" }
        return "\(bytes.formatted()) バイト"
    }

    private static func isChild(_ path: String, of root: String) -> Bool {
        path.hasPrefix(root + "/")
    }

    /// Strips the Data-volume spelling of a standardized path. The Data
    /// volume's root, the target of a whole-disk scan, corresponds to "/".
    static func classificationPath(_ path: String) -> String {
        let prefix = "/System/Volumes/Data"
        if path == prefix { return "/" }
        return path.hasPrefix(prefix + "/") ? String(path.dropFirst(prefix.count)) : path
    }
}
