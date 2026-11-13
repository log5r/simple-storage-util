import Foundation
import Darwin

private enum ReportTestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw ReportTestFailure.assertion(message) }
}

private func readReport(_ url: URL) throws -> [String: Any] {
    guard let report = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
        throw ReportTestFailure.assertion("Report must be a JSON object")
    }
    return report
}

private func entries(in report: [String: Any]) throws -> [[String: Any]] {
    guard let entries = report["entries"] as? [[String: Any]] else {
        throw ReportTestFailure.assertion("Report must contain a flat entries array")
    }
    return entries
}

private func expectFailure(_ operation: () throws -> Void, _ message: String) throws {
    do { try operation() }
    catch { return }
    throw ReportTestFailure.assertion(message)
}

private func makeEntry(name: String, parent: StoragePath, children: [StorageEntry] = [],
                      directory: Bool = false, flags: UInt32 = 0, accessible: Bool = true,
                      bytes: Int64 = 512, metadataAvailable: Bool = true,
                      date: Date? = nil) -> StorageEntry {
    var metadata = stat()
    metadata.st_mode = mode_t(directory ? S_IFDIR : S_IFREG)
    metadata.st_flags = flags
    metadata.st_nlink = 1
    metadata.st_size = bytes
    return StorageEntry(name: name, parent: parent, isDirectory: directory, isSymbolicLink: false,
                        allocatedSize: bytes, logicalSize: bytes, modifiedAt: date,
                        children: children, fileCount: directory ? children.reduce(0) { $0 + $1.fileCount } : 1,
                        isAccessible: accessible, accessedAt: date, createdAt: date,
                        snapshot: metadataAvailable ? FileSnapshot(metadata: metadata) : nil)
}

@main
struct StorageReportTests {
    static func main() async throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("StorageReportTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }

        let source = fixture.appendingPathComponent("解析 対象", isDirectory: true)
        let nested = source.appendingPathComponent("📁 サブフォルダ", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let unusualName = "quote\"\\\n日本語.txt"
        let decomposedName = "カ\u{3099}イト\u{0301}.txt"
        let content = Data("private-contents-MUST-NOT-appear".utf8)
        let unusual = source.appendingPathComponent(unusualName)
        try content.write(to: unusual)
        try Data([1, 2]).write(to: source.appendingPathComponent(".hidden"))
        try Data([3, 4, 5]).write(to: nested.appendingPathComponent(decomposedName))
        let hardlink = source.appendingPathComponent("hardlink")
        try expect(link(unusual.path, hardlink.path) == 0, "Hard-link fixture creation failed")
        try fm.createSymbolicLink(at: source.appendingPathComponent("link"), withDestinationURL: nested)

        let result = await StorageScanner.scan(url: source) { _ in }
        try expect(result.root.isAccessible && result.root.fileCount == 5, "Scan fixture should contain five non-directory entries")
        // Removing the source proves export uses the captured inventory and does
        // not rescan, read contents, or try to materialize source cloud paths.
        try fm.removeItem(at: source)
        let destination = fixture.appendingPathComponent("report.json")
        let exportedAt = Date(timeIntervalSince1970: 1_700_000_000.125)
        try StorageReport.write(result: result, to: destination, exportedAt: exportedAt)
        let report = try readReport(destination)
        let rows = try entries(in: report)
        let scan = report["scan"] as? [String: Any]
        let summary = report["summary"] as? [String: Any]
        try expect(report["schemaVersion"] as? Int == 1, "Schema version must be an integer")
        try expect(report["format"] as? String == "storagescope.storage-report", "Format identifier is missing")
        try expect(report["exportedAt"] as? String == "2023-11-14T22:13:20.125Z", "Dates must use UTC ISO 8601 with milliseconds")
        try expect(scan?["rootPath"] as? String == result.root.path && scan?["isComplete"] as? Bool == true,
                   "Scan scope and completeness must be explicit")
        try expect(scan?["wasCancelled"] as? Bool == false && scan?["issueDetailsTruncated"] as? Bool == false,
                   "Normal scans must not claim cancellation or omitted issues")
        try expect(summary?["allocatedBytes"] as? Int64 == result.root.allocatedSize && summary?["logicalBytes"] as? Int64 == result.root.logicalSize,
                   "Summary must preserve scanner totals")
        try expect(summary?["fileCount"] as? Int == 5 && summary?["entryCount"] as? Int == 7 && rows.count == 7,
                   "Root, directories, hidden files, hard links and symlinks must all be exported")
        try expect(rows.first?["parentPath"] is NSNull && rows.first?["path"] as? String == result.root.path,
                   "The first row must be the scan root with a null parent")
        let unusualRow = rows.first { $0["name"] as? String == unusualName }
        try expect(unusualRow?["path"] as? String == result.root.path + "/" + unusualName,
                   "JSON must round-trip quotes, backslashes, newlines and Unicode paths")
        let decomposedRow = rows.first { $0["name"] as? String == decomposedName }
        try expect(Array((decomposedRow?["name"] as? String ?? "").utf8) == Array(decomposedName.utf8),
                   "Decomposed Unicode must retain its original bytes")
        try expect(decomposedRow?["parentPath"] as? String == result.root.path + "/📁 サブフォルダ",
                   "Flat rows must preserve their actual parent path")
        try expect(rows.first { $0["name"] as? String == ".hidden" }?["isHidden"] as? Bool == true,
                   "Hidden items must remain present and identifiable")
        try expect(rows.first { $0["name"] as? String == "link" }?["kind"] as? String == "symbolicLink",
                   "Symbolic links must retain their kind")
        let hardLinkRows = rows.filter { [unusualName, "hardlink"].contains($0["name"] as? String ?? "") }
        try expect(hardLinkRows.filter { $0["allocatedBytes"] as? Int64 == 0 }.count == 1,
                   "Export must preserve hard-link allocation deduplication")
        try expect(hardLinkRows.allSatisfy { $0["logicalBytes"] as? Int64 == Int64(content.count) },
                   "Each hard-link path must retain its logical size")
        let serialized = try String(contentsOf: destination, encoding: .utf8)
        try expect(!serialized.contains("private-contents-MUST-NOT-appear"), "Reports must not contain file contents")
        try expect((report["sizeSemantics"] as? [String: String])?["allocatedBytes"]?.contains("Do not sum") == true,
                   "The exported file must explain directory rollups and prevent double counting")
        print("PASS JSON schema, UTF-8 escaping, hierarchy, metadata-only export and captured totals")

        let parent = StoragePath(name: "/captured", parent: nil)
        let rootPath = StoragePath(name: "root", parent: parent)
        let cloud = makeEntry(name: "cloud", parent: rootPath, directory: true, flags: UInt32(SF_DATALESS), accessible: false)
        let missing = makeEntry(name: "missing", parent: rootPath, accessible: false, bytes: 0, metadataAvailable: false)
        let hiddenByFlag = makeEntry(name: "hidden-by-flag", parent: rootPath, flags: UInt32(UF_HIDDEN))
        let incompleteRoot = makeEntry(name: "root", parent: parent, children: [cloud, missing, hiddenByFlag], directory: true, accessible: false)
        let issues = [
            ScanIssue(id: "cloud", path: cloud.path, message: "未取得 \"クラウド\"", kind: .cloudNotDownloaded),
            ScanIssue(id: "denied", path: missing.path, message: "アクセスできません", kind: .permissionDenied),
            ScanIssue(id: "omitted-issues", path: incompleteRoot.path, message: "ほか 5 件のスキップ・読み取りエラーがあります。")
        ]
        let incomplete = ScanResult(root: incompleteRoot, issues: issues, startedAt: exportedAt,
                                    finishedAt: exportedAt.addingTimeInterval(1), wasCancelled: true)
        try StorageReport.write(result: incomplete, to: destination, exportedAt: exportedAt)
        let partialReport = try readReport(destination)
        let partialRows = try entries(in: partialReport)
        let partialScan = partialReport["scan"] as? [String: Any]
        try expect(partialScan?["wasCancelled"] as? Bool == true && partialScan?["isComplete"] as? Bool == false,
                   "Cancelled scans must remain clearly partial")
        try expect(partialScan?["issueDetailsTruncated"] as? Bool == true, "Omitted issue details must be machine-readable")
        try expect(partialRows.first { $0["name"] as? String == "cloud" }?["isDataless"] as? Bool == true,
                   "Cloud placeholders must preserve captured dataless state")
        let missingRow = partialRows.first { $0["name"] as? String == "missing" }
        try expect(missingRow?["kind"] as? String == "unknown" && missingRow?["isAccessible"] as? Bool == false,
                   "Failed metadata reads must not invent regular files")
        try expect(missingRow?["isDataless"] is NSNull && missingRow?["isHidden"] is NSNull,
                   "Unavailable flags must remain unknown")
        for key in ["accessedAt", "modifiedAt", "createdAt"] {
            try expect(missingRow?[key] is NSNull, "Missing dates must be explicit nulls")
        }
        try expect(partialRows.first { $0["name"] as? String == "hidden-by-flag" }?["isHidden"] as? Bool == true,
                   "UF_HIDDEN must be represented even without a dot name")
        let issueRows = partialReport["issues"] as? [[String: Any]]
        try expect(issueRows?.count == 3 && issueRows?[0]["kind"] as? String == "cloudNotDownloaded"
                   && issueRows?[1]["kind"] as? String == "permissionDenied" && issueRows?[2]["id"] as? String == "omitted-issues",
                   "Issue kinds and truncation marker must survive export")
        let completedWithIssues = ScanResult(root: incompleteRoot, issues: issues, startedAt: exportedAt,
                                             finishedAt: exportedAt, wasCancelled: false)
        try StorageReport.write(result: completedWithIssues, to: destination)
        let issueReport = try readReport(destination)
        try expect((issueReport["scan"] as? [String: Any])?["isComplete"] as? Bool == false,
                   "A finished scan with unreadable subtrees must not be marked complete")
        print("PASS cancellation, incomplete scans, typed issues, missing metadata and cloud state")

        let largeBytes: Int64 = 9_007_199_254_740_993
        var children = (0..<2_105).map { makeEntry(name: "item-\($0)", parent: rootPath, bytes: Int64($0)) }
        children.append(makeEntry(name: "large-integer", parent: rootPath, bytes: largeBytes, date: exportedAt))
        let wideRoot = makeEntry(name: "root", parent: parent, children: children, directory: true, bytes: largeBytes)
        let wideResult = ScanResult(root: wideRoot, issues: [], startedAt: exportedAt, finishedAt: exportedAt, wasCancelled: false)
        try StorageReport.write(result: wideResult, to: destination)
        let wideReport = try readReport(destination)
        let wideRows = try entries(in: wideReport)
        try expect(wideRows.count == 2_107 && (wideReport["summary"] as? [String: Any])?["entryCount"] as? Int == 2_107,
                   "Export must not inherit the 2,000-row display limit")
        let largeRow = wideRows.first { $0["name"] as? String == "large-integer" }
        try expect((largeRow?["allocatedBytes"] as? NSNumber)?.int64Value == largeBytes
                   && (largeRow?["logicalBytes"] as? NSNumber)?.int64Value == largeBytes,
                   "64-bit byte counts must be emitted as exact JSON integers")
        try expect(largeRow?["modifiedAt"] as? String == "2023-11-14T22:13:20.125Z", "Entry dates must use the same ISO 8601 format")
        try expect(StorageReport.suggestedFileName(for: wideResult) == "StorageScope-20231114-221320Z.json",
                   "Suggested filenames must be stable, safe, locale-independent UTC names")
        print("PASS full inventories beyond the row limit, exact integer bytes and stable filenames")

        let original = Data("existing-output".utf8)
        try original.write(to: destination)
        let oldAlias = fixture.appendingPathComponent("old-output-alias")
        try expect(link(destination.path, oldAlias.path) == 0, "Output hard-link fixture creation failed")
        try StorageReport.write(result: result, to: destination)
        try expect(try Data(contentsOf: oldAlias) == original, "Atomic overwrite must replace the destination rather than truncate its inode")
        _ = try readReport(destination)

        let target = fixture.appendingPathComponent("symlink-target")
        try original.write(to: target)
        let symlink = fixture.appendingPathComponent("symlink-report.json")
        try fm.createSymbolicLink(at: symlink, withDestinationURL: target)
        try StorageReport.write(result: result, to: symlink)
        try expect(try Data(contentsOf: target) == original, "Export must not follow a destination symlink and overwrite its target")
        _ = try readReport(symlink)

        let occupiedDirectory = fixture.appendingPathComponent("occupied.json", isDirectory: true)
        try fm.createDirectory(at: occupiedDirectory, withIntermediateDirectories: true)
        let protectedFile = occupiedDirectory.appendingPathComponent("keep.txt")
        try original.write(to: protectedFile)
        try expectFailure({ try StorageReport.write(result: result, to: occupiedDirectory) }, "Publishing over a directory must fail")
        try expect(try Data(contentsOf: protectedFile) == original, "A failed publish must leave the existing destination intact")
        try expectFailure({ try StorageReport.write(result: result, to: fixture.appendingPathComponent("absent/report.json")) },
                          "Missing output parents must produce a write error")
        try expectFailure({ try StorageReport.write(result: result, to: URL(string: "https://example.invalid/report.json")!) },
                          "Only local file destinations are supported")
        try original.write(to: destination)
        let wasCancelled = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            do { try StorageReport.write(result: result, to: destination); return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value
        try expect(wasCancelled, "Cancelled export tasks must abort")
        try expect(try Data(contentsOf: destination) == original, "Cancelled exports must preserve existing reports")
        let leftovers = try fm.contentsOfDirectory(atPath: fixture.path).filter { $0.hasPrefix(".StorageScopeReport-") }
        try expect(leftovers.isEmpty, "Successful and failed exports must remove sibling temporary files")
        print("PASS atomic overwrite, destination symlinks, write errors, cancellation and temporary-file cleanup")
    }
}
