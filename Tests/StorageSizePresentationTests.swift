import Foundation

private enum PresentationFailure: Error {
    case assertion(String)
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw PresentationFailure.assertion(message) }
}

@main
struct StorageSizePresentationTests {
    static func main() throws {
        let parent = StoragePath(name: "/fixture", parent: nil)
        func entry(_ name: String, bytes: Int64 = 0, accessible: Bool,
                   children: [StorageEntry] = []) -> StorageEntry {
            StorageEntry(name: name, parent: parent, isDirectory: true, isSymbolicLink: false,
                         allocatedSize: bytes, logicalSize: bytes * 2, modifiedAt: nil,
                         children: children, fileCount: 0, isAccessible: accessible)
        }

        let empty = entry("empty", accessible: true)
        try expect(empty.allocatedSizeText == spaceString(0) && empty.logicalSizeText == spaceString(0),
                   "A measured empty folder must continue to display its measured zero")
        try expect(empty.fileCountText == "0", "A measured empty folder has a known zero count")

        let unreadable = entry("denied", bytes: 4_096, accessible: false)
        try expect(unreadable.allocatedSizeText == "サイズ不明" && unreadable.logicalSizeText == "サイズ不明",
                   "Directory metadata must not be presented as the unreadable subtree's size")
        try expect(unreadable.fileCountText == "不明", "An unreadable folder must not claim to contain zero files")
        try expect(unreadable.sizeHelp.contains("0 Bを意味するものではありません"),
                   "Unknown-size help must explain why the value is not zero")

        let partial = entry("partial", bytes: 8_192, accessible: false, children: [empty, unreadable])
        try expect(partial.allocatedSizeText.contains(spaceString(8_192))
                   && partial.allocatedSizeText.contains("確認済み")
                   && partial.allocatedSizeText.contains("未集計あり"),
                   "Partial totals must identify measured bytes and omitted content together")
        try expect(partial.logicalSizeText.contains(spaceString(16_384))
                   && partial.logicalSizeText.contains("未集計あり"),
                   "Logical sizes need the same incomplete-total qualification")
        let partialEmpty = entry("partial-empty", accessible: false, children: [empty, unreadable])
        try expect(partialEmpty.allocatedSizeText.contains("未集計あり")
                   && partialEmpty.allocatedSizeText != "サイズ不明",
                   "A measured zero and an unreadable child must still be a partial result")
        print("PASS complete, unknown, and partial size presentation")
    }
}
