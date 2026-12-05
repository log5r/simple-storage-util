import Foundation

func spaceString(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .decimal)
}

extension StorageEntry {
    var allocatedSizeText: String { sizeText(allocatedSize) }
    var logicalSizeText: String { sizeText(logicalSize) }

    /// Keep unknown totals distinct from a measured, empty folder in every view.
    private func sizeText(_ bytes: Int64) -> String {
        switch sizeStatus {
        case .complete: return spaceString(bytes)
        case .partial: return "確認済み \(spaceString(bytes))・未集計あり"
        case .unknown: return "サイズ不明"
        case .otherVolume: return "別のボリューム"
        }
    }

    var fileCountText: String {
        switch sizeStatus {
        case .complete: return fileCount.formatted()
        case .partial: return "確認済み \(fileCount.formatted())・未集計あり"
        case .unknown: return "不明"
        case .otherVolume: return "集計対象外"
        }
    }

    var sizeHelp: String {
        switch sizeStatus {
        case .complete: return "読み取れた項目のディスク上のサイズです。"
        case .partial: return "読み取れた範囲のサイズです。読み取れなかった部分の容量は含まれていません。"
        case .unknown: return "内容を読み取れないため、サイズを確認できません。0 Bを意味するものではありません。"
        case .otherVolume: return "別のボリュームのマウントポイントのため、このスキャンの集計から除外しました。個別に選択すると解析できます。"
        }
    }
}

func entrySymbol(_ entry: StorageEntry) -> String {
    if entry.isSymbolicLink { return "link" }
    if entry.isDirectory {
        if entry.name == "Library" { return "books.vertical.fill" }
        if entry.name == "Applications" { return "app.dashed" }
        return "folder.fill"
    }
    switch entry.url.pathExtension.lowercased() {
    case "mp4", "mov", "mkv", "avi": return "film.fill"
    case "jpg", "jpeg", "png", "heic", "raw": return "photo.fill"
    case "zip", "gz", "dmg", "pkg", "tar": return "archivebox.fill"
    case "mp3", "wav", "m4a", "flac": return "music.note"
    default: return "doc.fill"
    }
}
