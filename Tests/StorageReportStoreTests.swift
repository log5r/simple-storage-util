import Foundation

private enum ReportStoreTestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw ReportStoreTestFailure.assertion(message) }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(10)
    while !condition() {
        guard Date() < deadline else { throw ReportStoreTestFailure.assertion("Timed out waiting for report state") }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
}

/// Holds only the test writer, allowing checks while a real background export
/// is pending without timing assumptions or blocking the main actor.
private final class ReportWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var started = false
    var hasStarted: Bool { lock.withLock { started } }
    func write(_ result: ScanResult, to destination: URL) throws {
        lock.withLock { started = true }
        semaphore.wait()
        try StorageReport.write(result: result, to: destination)
    }
    func release() { semaphore.signal() }
}

@main
struct StorageReportStoreTests {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("StorageReportStoreTests-\(UUID().uuidString)", isDirectory: true)
        let home = fixture.appendingPathComponent("home", isDirectory: true)
        let downloads = home.appendingPathComponent("Downloads", isDirectory: true)
        let nested = downloads.appendingPathComponent("Nested", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        let visibleFile = nested.appendingPathComponent("visible.txt")
        let hiddenByFilter = downloads.appendingPathComponent("another.txt")
        try Data("one".utf8).write(to: visibleFile)
        try Data("two".utf8).write(to: hiddenByFilter)
        let destination = fixture.appendingPathComponent("report.json")
        let gate = ReportWriteGate()
        defer { gate.release() }
        let store = StorageStore(homeDirectory: home, checkFullDiskAccess: { .granted },
                                 writeReport: { try gate.write($0, to: $1) })

        try expect(!store.canExportReport, "Export is unavailable before a scan")
        store.exportReport(to: destination)
        try expect(!store.isExportingReport && !fm.fileExists(atPath: destination.path),
                   "An export without results must not start or create a file")
        store.scan(url: downloads)
        try expect(!store.canExportReport, "Export is unavailable during a scan")
        try await waitUntil { !store.isScanning && !store.isEvaluatingCleanup }
        try expect(store.canExportReport, "Completed results are exportable")

        for keyPath in [\StorageStore.showIssues, \StorageStore.showAccessGuide, \StorageStore.showRestoreHistory] {
            store[keyPath: keyPath] = true
            try expect(!store.canExportReport, "Export must not compete with another sheet")
            store[keyPath: keyPath] = false
        }
        guard let result = store.result,
              let directory = result.root.children.first(where: { $0.name == "Nested" }),
              let file = directory.children.first else {
            throw ReportStoreTestFailure.assertion("Missing scan fixture")
        }
        store.prepareTrash([file])
        guard let plan = store.pendingTrashPlan else {
            throw ReportStoreTestFailure.assertion("Could not prepare fixture confirmation")
        }
        try expect(!store.canExportReport, "Export must be unavailable during trash confirmation")
        store.cancelTrashConfirmation(planID: plan.id)
        store.navigate(to: directory)
        store.searchText = "visible"
        try expect(store.visibleEntries.count == 1, "The view must be filtered before export")
        store.exportReport(to: destination)
        try expect(store.isExportingReport && !store.canExportReport, "Export starts synchronously and disables duplicate export")
        try await waitUntil { gate.hasStarted }

        store.scan(url: nested)
        try expect(!store.isScanning && store.result?.root === result.root,
                   "Rescanning cannot replace the snapshot while exporting")
        store.prepareTrash([file])
        try expect(store.pendingTrashPlan == nil && !store.canTrash(file),
                   "File mutations must remain disabled while exporting")
        let ignoredDestination = fixture.appendingPathComponent("ignored.json")
        store.exportReport(to: ignoredDestination)
        gate.release()
        try await waitUntil { !store.isExportingReport }
        try expect(store.canExportReport && store.exportedReportURL == destination && store.errorMessage == nil,
                   "Successful export must restore availability and publish its destination")
        try expect(!fm.fileExists(atPath: ignoredDestination.path), "A second export must not start")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: destination)) as? [String: Any]
        let entries = json?["entries"] as? [[String: Any]] ?? []
        let paths = Set(entries.compactMap { $0["path"] as? String })
        try expect(paths == Set([result.root.path, directory.path, file.path,
                                result.root.path + "/another.txt"]),
                   "Report must contain the complete scan, including entries outside navigation and search")
        print("PASS report availability, modal guards, complete inventory and background export state")

        let failedStore = StorageStore(homeDirectory: home, checkFullDiskAccess: { .granted },
                                       writeReport: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        failedStore.scan(url: downloads)
        try await waitUntil { !failedStore.isScanning }
        failedStore.exportReport(to: fixture.appendingPathComponent("failed.json"))
        try await waitUntil { !failedStore.isExportingReport }
        try expect(failedStore.canExportReport && failedStore.exportedReportURL == nil
                   && failedStore.errorMessage?.contains("レポートを書き出せませんでした") == true,
                   "Write failure must clear busy state, preserve results and present an error")

        failedStore.scan(url: downloads)
        failedStore.cancelScan()
        try await waitUntil { !failedStore.isScanning }
        try expect(failedStore.result?.wasCancelled == true && failedStore.canExportReport,
                   "A cancelled scan's partial result must remain exportable")
        store.scan(url: downloads)
        try expect(store.exportedReportURL == nil, "A new scan clears the previous export notice")
        try await waitUntil { !store.isScanning && !store.isEvaluatingCleanup }
        print("PASS report failure recovery, cancelled-result export and notice reset")
    }
}
