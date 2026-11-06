import Foundation
import Darwin

private enum StoreTestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw StoreTestFailure.assertion(message) }
}

@MainActor
private func waitUntilFinished(_ store: StorageStore) async throws {
    let deadline = Date().addingTimeInterval(10)
    while store.isScanning {
        guard Date() < deadline else { throw StoreTestFailure.assertion("Scan did not finish within 10 seconds") }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
}

@main
struct StorageStoreTests {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("StorageStoreTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        let home = fixture.appendingPathComponent("home", isDirectory: true)
        let downloads = home.appendingPathComponent("Downloads", isDirectory: true)
        let nested = downloads.appendingPathComponent("Nested", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let small = downloads.appendingPathComponent("Small.txt")
        let large = nested.appendingPathComponent("Large.bin")
        try Data(repeating: 65, count: 4096).write(to: small)
        try Data(repeating: 66, count: 262144).write(to: large)
        let escaped = downloads.appendingPathComponent("Linked")
        try fm.createSymbolicLink(at: escaped, withDestinationURL: fixture)

        try expect(StorageStore.pathTrashRestriction(small, homeDirectory: home) == nil, "Personal file should be eligible")
        try expect(StorageStore.pathTrashRestriction(large, homeDirectory: home) == nil, "Nested personal file should be eligible")
        try expect(StorageStore.pathTrashRestriction(downloads, homeDirectory: home) != nil, "Downloads root must be protected")
        try expect(StorageStore.pathTrashRestriction(home, homeDirectory: home) != nil, "Home root must be protected")
        try expect(StorageStore.pathTrashRestriction(escaped, homeDirectory: home) != nil, "Symlink must be protected")
        try expect(StorageStore.pathTrashRestriction(escaped.appendingPathComponent("home/Downloads/Small.txt"), homeDirectory: home) != nil,
                   "A symlink in a parent must not bypass the cleanup allowlist")
        try expect(StorageStore.pathTrashRestriction(URL(fileURLWithPath: "/System"), homeDirectory: home) != nil, "System files must be protected")
        try expect(StorageStore.pathTrashRestriction(downloads.appendingPathComponent("missing"), homeDirectory: home) != nil,
                   "Missing file must not be eligible")
        let applicationSupport = home.appendingPathComponent("Library/Application Support/database")
        try fm.createDirectory(at: applicationSupport, withIntermediateDirectories: true)
        try expect(StorageStore.pathTrashRestriction(applicationSupport, homeDirectory: home) != nil, "App databases must remain protected")
        print("PASS cleanup allowlist, protected roots, missing files and symlink escapes")

        // This fixture stays in the source checkout so its /System/Volumes/Data
        // alias can be verified without touching the user's real Downloads folder.
        let aliasHome = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent(".StorageStoreTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: aliasHome.appendingPathComponent("Downloads"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: aliasHome) }
        let original = aliasHome.appendingPathComponent("Downloads/check.bin")
        try Data([1, 2, 3]).write(to: original)
        let alias = URL(fileURLWithPath: "/System/Volumes/Data" + original.path)
        if fm.fileExists(atPath: alias.path) {
            try expect(StorageStore.pathTrashRestriction(alias, homeDirectory: aliasHome) == nil,
                       "The verified Data-volume alias of the same home must be eligible")
            print("PASS Data-volume home alias with physical identity verification")
        }
        let normalizedRoot = StorageStore.scanDestination(for: URL(fileURLWithPath: "/"))
        if fm.fileExists(atPath: "/System/Volumes/Data") {
            try expect(normalizedRoot.path == "/System/Volumes/Data", "Startup disk should scan its writable Data volume")
        }
        try expect(StorageStore.scanDestination(for: downloads).path == downloads.standardizedFileURL.path,
                   "Explicit folder selection must be preserved")
        print("PASS startup-disk destination and explicit folder selection")

        let store = StorageStore()
        try expect(!store.isScanning && !store.hasResults, "Initial state must not start an unsolicited scan")
        try expect(store.permissionIssues.isEmpty && !store.showAccessGuide && !store.hasOpenedAccessSettings,
                   "Initial permission state must make no authorization claims")
        let initialRoot = store.rootURL
        store.requestFullDiskScan()
        try expect(store.showAccessGuide && store.accessGuideForFullDiskScan, "Full-disk action must show permission preflight")
        try expect(!store.isScanning && store.rootURL == initialRoot, "Preflight must preserve scope and wait for the user's choice")
        store.presentAccessGuide()
        try expect(store.showAccessGuide && !store.accessGuideForFullDiskScan, "Permission retry must not become a full-disk scan")
        store.showAccessGuide = false
        store.scan(url: downloads)
        try await waitUntilFinished(store)
        try expect(store.permissionIssues.isEmpty && !store.showAccessGuide, "Successful scans must not show a permission guide")
        try expect(store.result?.root.url.path == downloads.standardizedFileURL.path, "Result must use selected root")
        try expect(store.visibleEntries.count == 3, "Overview should contain the direct children")
        guard let directory = store.visibleEntries.first(where: { $0.name == "Nested" }) else {
            throw StoreTestFailure.assertion("Nested directory is absent")
        }
        store.navigate(to: directory)
        try expect(store.canGoBack, "Nested directory should allow going back")
        try expect(store.breadcrumbs.map(\.name) == ["Downloads", "Nested"], "Breadcrumbs must preserve hierarchy")
        try expect(store.visibleEntries.map(\.name) == ["Large.bin"], "Navigation must show only direct children")
        store.goBack()
        try expect(!store.canGoBack, "Root must not navigate beyond scan scope")
        store.searchText = "SMALL"
        try expect(store.visibleEntries.map(\.name) == ["Small.txt"], "Search must be case insensitive")
        store.route = .largeFiles
        try expect(store.searchText.isEmpty, "Changing route should reset search")
        try expect(store.visibleEntries.first?.name == "Large.bin", "Large files must sort by allocated size")
        try expect(!store.visibleEntries.contains { $0.isSymbolicLink }, "Large files must exclude symlinks")
        print("PASS store scan, navigation, breadcrumbs, search and sorting")

        let cancellationRoot = fixture.appendingPathComponent("cancel", isDirectory: true)
        try fm.createDirectory(at: cancellationRoot, withIntermediateDirectories: true)
        for index in 0..<500 {
            try Data([0]).write(to: cancellationRoot.appendingPathComponent("\(index).bin"))
        }
        store.scan(url: cancellationRoot)
        store.cancelScan()
        try await waitUntilFinished(store)
        try expect(store.result?.wasCancelled == true, "Cancel action must reach the detached scan task")
        try expect(!store.isCancelling, "Completed cancellation must reset pending state")
        store.scan(url: cancellationRoot)
        store.scan(url: nested)
        try await waitUntilFinished(store)
        try expect(store.result?.root.url.path == nested.standardizedFileURL.path, "Stale scan results must not replace new results")
        try expect(store.rootURL.path == nested.standardizedFileURL.path, "Selected root must survive stale progress")
        print("PASS cancellation and stale scan replacement")

        let missingStore = StorageStore()
        missingStore.scan(url: fixture.appendingPathComponent("missing"))
        try await waitUntilFinished(missingStore)
        try expect(missingStore.result?.issues.isEmpty == false, "Missing fixture should produce an ordinary scan issue")
        try expect(missingStore.permissionIssues.isEmpty && !missingStore.showAccessGuide,
                   "Ordinary I/O errors must not be presented as permission denials")

        // Only fixture file permissions are changed here. The test never opens
        // System Settings, modifies privacy grants, or invokes NSOpenPanel.
        if getuid() != 0 {
            let denied = fixture.appendingPathComponent("denied", isDirectory: true)
            try fm.createDirectory(at: denied, withIntermediateDirectories: true)
            try Data([1]).write(to: denied.appendingPathComponent("unreadable.bin"))
            guard chmod(denied.path, 0) == 0 else { throw StoreTestFailure.assertion("Cannot prepare permission-denied fixture") }
            defer { chmod(denied.path, 0o700) }
            let permissionStore = StorageStore()
            permissionStore.scan(url: denied)
            try await waitUntilFinished(permissionStore)
            try expect(permissionStore.permissionIssues.count == 1, "OS access denial must remain typed in the store")
            try expect(permissionStore.showAccessGuide && !permissionStore.accessGuideForFullDiskScan,
                       "First permission denial should show a retry guide for the chosen scope")
            try expect(permissionStore.rootURL.path == denied.standardizedFileURL.path && !permissionStore.hasOpenedAccessSettings,
                       "Detection must not change scan scope or pretend Settings were opened")
            permissionStore.showAccessGuide = false
            permissionStore.scan()
            try await waitUntilFinished(permissionStore)
            try expect(!permissionStore.showAccessGuide, "Repeated denials must not repeatedly force the guide")

            let occupiedSheetStore = StorageStore()
            occupiedSheetStore.showIssues = true
            occupiedSheetStore.scan(url: denied)
            try await waitUntilFinished(occupiedSheetStore)
            try expect(!occupiedSheetStore.showAccessGuide, "Permission guide must not compete with the issues sheet")
            occupiedSheetStore.showIssues = false
            occupiedSheetStore.scan()
            try await waitUntilFinished(occupiedSheetStore)
            try expect(occupiedSheetStore.showAccessGuide, "A suppressed presentation must not consume the one-time guide")

            guard chmod(denied.path, 0o700) == 0 else { throw StoreTestFailure.assertion("Cannot restore fixture permissions") }
            permissionStore.scan()
            try await waitUntilFinished(permissionStore)
            try expect(permissionStore.permissionIssues.isEmpty && !permissionStore.showAccessGuide,
                       "A successful retry must replace old denial evidence without claiming global permission")
        }
        print("PASS permission preflight, typed denial evidence, one-time guide and sheet coordination")
        print("All store tests passed. No files were moved to Trash.")
    }
}
