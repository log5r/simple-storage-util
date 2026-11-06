import Foundation

func spaceString(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .decimal)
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
