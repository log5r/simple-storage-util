import Foundation
import Darwin

enum StorageCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case applications, documents, photos, developer, media, other, free
    var id: String { rawValue }
    var title: String {
        switch self {
        case .applications: return "アプリ"
        case .documents: return "書類"
        case .photos: return "写真"
        case .developer: return "開発関連"
        case .media: return "音楽・動画"
        case .other: return "その他・未集計"
        case .free: return "空き"
        }
    }
}

struct StorageCategoryAmount: Codable, Equatable, Sendable {
    let category: StorageCategory
    let bytes: Int64
}

/// Only aggregate byte counts cross into the widget; no file names or paths.
struct StorageCategorySnapshot: Codable, Equatable, Sendable {
    let version: Int
    let date: Date
    let volumeTotalBytes: Int64
    let amounts: [StorageCategoryAmount]

    var isValid: Bool {
        guard version == 1, volumeTotalBytes > 0, date.timeIntervalSince1970.isFinite,
              Set(amounts.map(\.category)).count == amounts.count else { return false }
        var remaining = volumeTotalBytes
        for amount in amounts {
            guard amount.category != .free, amount.category != .other,
                  amount.bytes >= 0, amount.bytes <= remaining else { return false }
            remaining -= amount.bytes
        }
        return true
    }

    /// Do not scale stale category measurements to make them fit a changed disk.
    func matches(_ volume: VolumeInfo) -> Bool {
        isValid && volume.totalBytes == volumeTotalBytes
            && amounts.reduce(Int64(0)) { $0 + $1.bytes } <= volume.usedBytes
    }

    static func segments(volume: VolumeInfo, snapshot: Self?) -> [StorageCategoryAmount] {
        let measured = snapshot.flatMap { $0.matches(volume) ? $0.amounts : nil } ?? []
        let known = measured.reduce(Int64(0)) { $0 + $1.bytes }
        return StorageCategory.allCases.map { category in
            StorageCategoryAmount(category: category, bytes:
                category == .free ? volume.availableBytes :
                category == .other ? volume.usedBytes - known :
                measured.first(where: { $0.category == category })?.bytes ?? 0)
        }.filter { $0.bytes > 0 }
    }
}

enum StorageCategoryCache {
    static let relativePath = "Library/Application Support/dev.log5.StorageScope/widget-categories.json"

    // In an app extension NSHomeDirectory points into its sandbox container.
    static var defaultURL: URL? {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent(relativePath)
    }

    static func load(from url: URL? = defaultURL) -> StorageCategorySnapshot? {
        guard let url, let data = try? Data(contentsOf: url), data.count <= 16_384,
              let snapshot = try? JSONDecoder().decode(StorageCategorySnapshot.self, from: data),
              snapshot.isValid else { return nil }
        return snapshot
    }

    static func save(_ snapshot: StorageCategorySnapshot, to url: URL) throws {
        guard snapshot.isValid else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    }
}
