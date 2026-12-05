import Foundation

/// Classify the existing allocation tree, without reading files a second time.
enum StorageCategoryAnalyzer {
    static func snapshot(result: ScanResult, volume: VolumeInfo) -> StorageCategorySnapshot? {
        guard !result.wasCancelled, result.root.isDirectory,
              result.root.path == "/System/Volumes/Data",
              volume.volumeRootPath == result.root.path, volume.totalBytes > 0 else { return nil }
        var totals: [StorageCategory: Int64] = [:]
        var pending = [result.root]
        while let entry = pending.popLast() {
            if Task.isCancelled { return nil }
            guard !entry.isSymbolicLink else { continue }
            if let category = category(path: entry.path, isDirectory: entry.isDirectory) {
                let bytes = max(0, entry.allocatedSize)
                let (sum, overflow) = (totals[category] ?? 0).addingReportingOverflow(bytes)
                guard !overflow else { return nil }
                totals[category] = sum
                // A classified directory includes its descendants exactly once.
            } else {
                pending.append(contentsOf: entry.children)
            }
        }
        guard let fitted = fitting(totals, within: volume.usedBytes) else { return nil }
        let snapshot = StorageCategorySnapshot(version: 1, date: result.finishedAt,
            volumeTotalBytes: volume.totalBytes,
            amounts: StorageCategory.allCases.compactMap { category in
                fitted[category].map { StorageCategoryAmount(category: category, bytes: $0) }
            })
        return snapshot.matches(volume) ? snapshot : nil
    }

    /// APFS clones and other shared blocks are charged in full to every file
    /// that references them, so per-file `st_blocks` can add up to more than
    /// the volume actually uses. Measured at the same moment as `usedBytes`,
    /// such an excess is double counting rather than a stale snapshot: keep the
    /// categories' proportions and shrink them to the OS's used capacity.
    static func fitting(_ totals: [StorageCategory: Int64], within usedBytes: Int64) -> [StorageCategory: Int64]? {
        guard usedBytes >= 0 else { return nil }
        var sum: Int64 = 0
        for bytes in totals.values {
            let (next, overflow) = sum.addingReportingOverflow(max(0, bytes))
            guard !overflow else { return nil }
            sum = next
        }
        guard sum > usedBytes else { return totals }
        // bytes <= sum, so each quotient fits in Int64 and the scaled values
        // round down to a total that never exceeds usedBytes.
        return totals.mapValues { bytes in
            let product = max(0, bytes).multipliedFullWidth(by: usedBytes)
            return sum.dividingFullWidth((high: product.high, low: product.low)).quotient
        }
    }

    static func category(path: String, isDirectory: Bool) -> StorageCategory? {
        let components = path.split(separator: "/").map(String.init)
        let name = components.last ?? ""
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "app" { return .applications }
        if components.contains("Developer") || ["xcodeproj", "xcworkspace", "playground"].contains(ext) {
            return .developer
        }
        if ["photoslibrary", "photolibrary"].contains(ext) { return .photos }
        if ["band", "logicx", "imovielibrary", "fcpbundle"].contains(ext) { return .media }
        // Library data and caches are not user documents just because a database
        // happens to have a familiar suffix. Leave them in the neutral remainder.
        if components.contains("Library") || components.contains("System") && !path.hasPrefix("/System/Volumes/Data/") {
            return nil
        }
        guard !isDirectory else { return nil }
        switch ext {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "tiff", "tif", "raw", "dng", "webp": return .photos
        case "mp3", "wav", "m4a", "flac", "aac", "aiff", "mp4", "mov", "mkv", "avi", "m4v": return .media
        case "swift", "m", "mm", "h", "c", "cpp", "rs", "go", "py", "js", "ts", "tsx", "jsx": return .developer
        case "pdf", "txt", "md", "rtf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "csv": return .documents
        default: return nil
        }
    }
}
