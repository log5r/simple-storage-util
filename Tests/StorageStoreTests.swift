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
    while store.isScanning || store.isEvaluatingCleanup || store.isTrashing || store.isRestoring {
        guard Date() < deadline else { throw StoreTestFailure.assertion("Scan did not finish within 10 seconds") }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
}

@MainActor private var cleanupStoreScanProbe: (() -> Void)?

@MainActor
private func testRestrictedCandidatesAndFolderGroups(in fixture: URL) async throws {
    let fm = FileManager.default
    let home = fixture.appendingPathComponent("groups-home", isDirectory: true).resolvingSymlinksInPath()
    let paths = [
        "Downloads/movable.bin", "Library/Application Support/Tool/state.bin",
        "Library/Caches/com.example.tool/blob.bin", ".Trash/old.bin",
        "Projects/web/package.json", "Projects/web/node_modules/dep/index.js"
    ]
    for path in paths {
        let url = home.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 8_192).write(to: url)
    }
    let store = StorageStore(homeDirectory: home, restoreJournalURL: fixture.appendingPathComponent("groups-history.json"),
                             checkFullDiskAccess: { .granted })
    store.cleanupSettings.minimumBytes = 1
    store.scan(url: home)
    try await waitUntilFinished(store)
    let visibleNames = Set(store.visibleCleanupEntries.map(\.name))
    try expect(visibleNames.contains("movable.bin") && !visibleNames.contains("state.bin"),
               "Files the app cannot move must be hidden by default")
    try expect(store.hiddenRestrictedCleanupCount >= 1 && store.matchingCleanupCount == store.visibleCleanupEntries.count,
               "Hidden candidates must be counted separately from the shown total")
    try expect(store.visibleCleanupEntries.allSatisfy { store.cleanupDisplayRestriction($0) == nil
                                                        || $0.name != "state.bin" },
               "Shown candidates must not include the protected Application Support file")
    let shownByDefault = Set(store.visibleCleanupEntries.map(\.id))
    store.showsRestrictedCleanupCandidates = true
    try await waitUntilFinished(store)
    try expect(store.visibleCleanupEntries.contains { $0.name == "state.bin" } && store.hiddenRestrictedCleanupCount == 0,
               "Restricted candidates must remain available on request")
    for entry in store.visibleCleanupEntries where store.trashRestriction(entry) == nil {
        try expect(shownByDefault.contains(entry.id),
                   "The captured pre-check must never hide a file the live check allows: \(entry.path)")
    }
    try expect(store.cleanupDisplayRestriction(store.visibleCleanupEntries.first { $0.name == "state.bin" }!) != nil,
               "Shown restricted candidates must still explain why they cannot be moved")
    store.showsRestrictedCleanupCandidates = false
    try await waitUntilFinished(store)

    let kinds = Dictionary(store.cleanupFolderGroups.map { ($0.entry.name, $0.kind) }, uniquingKeysWith: { first, _ in first })
    try expect(kinds["com.example.tool"] == .appCache && kinds["node_modules"] == .projectDependencies
               && kinds[".Trash"] == .trash, "Store must expose recognized folder groups from the scan")
    try expect(store.trashEntry?.allocatedSize ?? 0 > 0, "The Trash size must be available for the summary")
    try expect(store.systemDataEntries.contains { $0.name == ".Trash" },
               "The Trash must appear in the system data breakdown")
    store.route = .cleanup
    store.cleanupScope = .folders
    try expect(Set(store.visibleEntries.map(\.name)) == Set(store.cleanupFolderGroups.map(\.entry.name)),
               "The folder scope must list the recognized folders")
    store.searchText = "node_modules"
    try expect(store.visibleCleanupFolderGroups.map(\.entry.name) == ["node_modules"], "Folder groups must follow search")
    store.searchText = ""
    if let group = store.cleanupFolderGroups.first {
        try expect(store.cleanupFolderGroup(for: group.entry)?.kind == group.kind, "Inspector lookup must find the group")
    }
    print("PASS restricted candidates hidden by default, folder groups, and the Trash in summaries")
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
        let inaccessiblePolicy = LocalFileAccess(getPolicy: { -1 }, setPolicy: { _ in
            fatalError("A failed policy read must not change the thread policy")
        })
        let unnormalized = downloads.appendingPathComponent("Nested/../Small.txt", isDirectory: false)
        try expect(StorageStore.scanDestination(for: unnormalized, access: inaccessiblePolicy) == unnormalized,
                   "Failed protection must leave the path untouched for the scanner to reject safely")
        print("PASS startup-disk destination, explicit folder selection, and protected path normalization")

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
        try expect(store.unaccountedVolumeBytes == nil,
                   "A real folder scan must not be mistaken for a full-volume scan")
        try expect(store.visibleEntries.count == 3, "Overview should contain the direct children")
        guard let directory = store.visibleEntries.first(where: { $0.name == "Nested" }) else {
            throw StoreTestFailure.assertion("Nested directory is absent")
        }
        store.navigate(to: directory)
        try expect(store.canGoBack, "Nested directory should allow going back")
        try expect(store.breadcrumbs.map(\.name) == ["Downloads", "Nested"], "Breadcrumbs must preserve hierarchy")
        try expect(store.visibleEntries.map(\.name) == ["Large.bin"], "Navigation must show only direct children")
        store.selectedEntryID = directory.id + "/Large.bin"
        try expect(store.selectedEntry?.name == "Large.bin", "A nested selection must resolve through the tree")
        store.selectedEntryID = directory.id + "/Absent.bin"
        try expect(store.selectedEntry == nil, "An unknown path must not resolve to an ancestor")
        store.selectedEntryID = downloads.standardizedFileURL.path + "-sibling/Nested"
        try expect(store.selectedEntry == nil, "A sibling sharing the root's prefix is outside the scan")
        store.selectedEntryID = nil
        store.scan()
        try expect(store.result == nil && store.isScanning && store.largestFiles.isEmpty && store.currentDirectory == nil,
                   "A rescan must release the previous results before traversing")
        try await waitUntilFinished(store)
        try expect(store.breadcrumbs.map(\.name) == ["Downloads", "Nested"], "A rescan must keep the current folder")
        store.goBack()
        try expect(!store.canGoBack, "Root must not navigate beyond scan scope")
        store.searchText = "SMALL"
        try expect(store.visibleEntries.map(\.name) == ["Small.txt"], "Search must be case insensitive")
        store.route = .largeFiles
        try expect(store.searchText.isEmpty, "Changing route should reset search")
        try expect(store.visibleEntries.first?.name == "Large.bin", "Large files must sort by allocated size")
        try expect(!store.visibleEntries.contains { $0.isSymbolicLink }, "Large files must exclude symlinks")
        print("PASS store scan, navigation, breadcrumbs, search and sorting")

        // Inject only capacity metadata; traversal still uses a private fixture.
        // This exercises full-volume state without scanning the user's disk.
        var volumeSnapshot: VolumeInfo? = VolumeInfo(name: "Fixture", totalBytes: 2_000_000,
                                                    availableBytes: 500_000,
                                                    volumeRootPath: downloads.standardizedFileURL.path)
        let volumeStore = StorageStore(homeDirectory: home, checkFullDiskAccess: { .granted },
                                       readVolume: { _ in volumeSnapshot })
        try expect(volumeStore.unaccountedVolumeBytes == nil, "An idle store must not invent a scan estimate")
        volumeStore.scan(url: downloads)
        try expect(volumeStore.unaccountedVolumeBytes == nil, "An in-progress scan must not show a residual")
        volumeSnapshot = VolumeInfo(name: "Fixture", totalBytes: 3_000_000, availableBytes: 500_000,
                                    volumeRootPath: downloads.standardizedFileURL.path)
        try await waitUntilFinished(volumeStore)
        try expect(volumeStore.unaccountedVolumeBytes == 2_500_000 - volumeStore.scannedBytes,
                   "The estimate must use the refreshed capacity after traversal")
        volumeStore.scan(url: nested)
        try await waitUntilFinished(volumeStore)
        try expect(volumeStore.unaccountedVolumeBytes == nil,
                   "A subfolder scan must not display the rest of its volume as unreadable contents")
        volumeSnapshot = nil
        volumeStore.scan(url: downloads)
        try await waitUntilFinished(volumeStore)
        try expect(volumeStore.volume == nil && volumeStore.unaccountedVolumeBytes == nil,
                   "A failed capacity read must clear the previous estimate")
        volumeSnapshot = VolumeInfo(name: "Fixture", totalBytes: 100, availableBytes: 0,
                                    volumeRootPath: downloads.standardizedFileURL.path)
        volumeStore.scan(url: downloads)
        try await waitUntilFinished(volumeStore)
        try expect(volumeStore.unaccountedVolumeBytes == nil,
                   "Measured allocations exceeding OS usage must not be presented as zero unaccounted bytes")
        print("PASS volume estimate lifecycle, refreshed capacity, folder scope, read failures and negative residuals")

        let cancellationRoot = fixture.appendingPathComponent("cancel", isDirectory: true)
        try fm.createDirectory(at: cancellationRoot, withIntermediateDirectories: true)
        for index in 0..<500 {
            try Data([0]).write(to: cancellationRoot.appendingPathComponent("\(index).bin"))
        }
        volumeSnapshot = VolumeInfo(name: "Fixture", totalBytes: 10_000_000, availableBytes: 500_000,
                                    volumeRootPath: cancellationRoot.standardizedFileURL.path)
        volumeStore.scan(url: cancellationRoot)
        volumeStore.cancelScan()
        try await waitUntilFinished(volumeStore)
        try expect(volumeStore.result?.wasCancelled == true && volumeStore.unaccountedVolumeBytes == nil,
                   "Cancellation must suppress a residual even when the chosen path is the volume root")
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
        try expect(missingStore.unaccountedVolumeBytes == nil, "An unavailable root must have no volume estimate")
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
            let permissionStore = StorageStore(checkFullDiskAccess: { .notGranted }, readVolume: { _ in
                VolumeInfo(name: "Denied fixture", totalBytes: 2_000_000, availableBytes: 500_000,
                           volumeRootPath: denied.standardizedFileURL.path)
            })
            permissionStore.scan(url: denied)
            try await waitUntilFinished(permissionStore)
            try expect(permissionStore.permissionIssues.count == 1, "OS access denial must remain typed in the store")
            try expect(permissionStore.unaccountedVolumeBytes == 1_500_000 - permissionStore.scannedBytes,
                       "A completed volume scan with access denials must still expose its unaccounted usage")
            try expect(permissionStore.showAccessGuide && !permissionStore.accessGuideForFullDiskScan,
                       "First permission denial should show a retry guide for the chosen scope")
            try expect(permissionStore.rootURL.path == denied.standardizedFileURL.path && !permissionStore.hasOpenedAccessSettings,
                       "Detection must not change scan scope or pretend Settings were opened")
            permissionStore.showAccessGuide = false
            permissionStore.scan()
            try await waitUntilFinished(permissionStore)
            try expect(!permissionStore.showAccessGuide, "Repeated denials must not repeatedly force the guide")

            let occupiedSheetStore = StorageStore(checkFullDiskAccess: { .notGranted })
            occupiedSheetStore.showIssues = true
            occupiedSheetStore.scan(url: denied)
            try await waitUntilFinished(occupiedSheetStore)
            try expect(!occupiedSheetStore.showAccessGuide, "Permission guide must not compete with the issues sheet")
            occupiedSheetStore.showIssues = false
            occupiedSheetStore.scan()
            try await waitUntilFinished(occupiedSheetStore)
            try expect(occupiedSheetStore.showAccessGuide, "A suppressed presentation must not consume the one-time guide")

            var simulatedGrant = FullDiskAccessStatus.granted
            let grantedStore = StorageStore(checkFullDiskAccess: { simulatedGrant })
            try expect(grantedStore.fullDiskAccessStatus == .granted && !grantedStore.shouldSuggestFullDiskAccess,
                       "The grant must be known from launch, before any scan")
            grantedStore.scan(url: denied)
            try await waitUntilFinished(grantedStore)
            try expect(grantedStore.permissionIssues.count == 1 && !grantedStore.showAccessGuide,
                       "A denial under an active grant stays reported without suggesting the grant")
            simulatedGrant = .unknown
            grantedStore.refreshFullDiskAccessStatus()
            try expect(grantedStore.fullDiskAccessStatus == .unknown && grantedStore.shouldSuggestFullDiskAccess,
                       "Returning from Settings must replace the status shown at launch")
            grantedStore.scan()
            try await waitUntilFinished(grantedStore)
            try expect(grantedStore.showAccessGuide, "An unconfirmed grant must keep the guide available")

            guard chmod(denied.path, 0o700) == 0 else { throw StoreTestFailure.assertion("Cannot restore fixture permissions") }
            permissionStore.scan()
            try await waitUntilFinished(permissionStore)
            try expect(permissionStore.permissionIssues.isEmpty && !permissionStore.showAccessGuide,
                       "A successful retry must replace old denial evidence without claiming global permission")
        }
        print("PASS permission preflight, typed denial evidence, one-time guide, grant status and sheet coordination")

        // The warning and System Settings are injected, so no alert is shown and no settings open.
        var warningStatus = FullDiskAccessStatus.notGranted
        var warningDecision = FullDiskAccessScanWarning.Decision.cancel
        var warningCount = 0
        var openedSettings: [URL] = []
        let warningStore = StorageStore(homeDirectory: home, checkFullDiskAccess: { warningStatus },
                                        confirmScanWithoutFullDiskAccess: {
                                            warningCount += 1
                                            return warningDecision
                                        },
                                        openSystemSettings: { openedSettings.append($0); return true })
        warningStore.requestScan(url: downloads)
        try expect(warningCount == 1 && !warningStore.isScanning && !warningStore.hasResults,
                   "Cancelling the warning must not start a scan")
        try expect(warningStore.rootURL.path == home.path, "Cancelling the warning must keep the previous scope")
        warningDecision = .openSettings
        warningStore.requestScan(url: downloads)
        try expect(warningCount == 2 && !warningStore.isScanning && !warningStore.hasResults,
                   "Choosing Settings must not start a scan")
        try expect(openedSettings.first?.absoluteString.contains("Privacy_AllFiles") == true
                   && warningStore.hasOpenedAccessSettings,
                   "Choosing Settings must open the Full Disk Access pane")
        warningDecision = .scanAnyway
        warningStore.requestScan(url: downloads)
        try expect(warningCount == 3 && warningStore.isScanning, "Confirming the warning must start the scan")
        try await waitUntilFinished(warningStore)
        try expect(warningStore.result?.root.url.path == downloads.standardizedFileURL.path,
                   "A confirmed scan must use the requested scope")
        warningStatus = .granted
        warningStore.requestScan()
        try expect(warningCount == 3 && warningStore.fullDiskAccessStatus == .granted && warningStore.isScanning,
                   "A grant made in Settings must be detected at scan time and skip the warning")
        try await waitUntilFinished(warningStore)
        warningStatus = .unknown
        warningStore.requestScan()
        try expect(warningCount == 3 && warningStore.isScanning, "An unconfirmed status must not warn")
        try await waitUntilFinished(warningStore)
        warningStatus = .notGranted
        warningStore.scan()
        try expect(warningCount == 3 && warningStore.isScanning,
                   "The access guide's own scan button must not warn a second time")
        try await waitUntilFinished(warningStore)
        warningDecision = .cancel
        warningStore.requestFullDiskScan()
        warningStore.scanFullDisk()
        try expect(warningCount == 4 && !warningStore.isScanning && warningStore.showAccessGuide
                   && warningStore.accessGuideForFullDiskScan,
                   "Cancelling the whole-Mac warning must keep the guide open without scanning")
        warningDecision = .openSettings
        warningStore.scanFullDisk()
        try expect(warningCount == 5 && !warningStore.isScanning && warningStore.showAccessGuide,
                   "Choosing Settings from the whole-Mac warning must keep the guide open without scanning")
        warningDecision = .scanAnyway
        warningStore.scanFullDisk()
        try expect(warningCount == 6 && warningStore.isScanning && !warningStore.showAccessGuide
                   && warningStore.rootURL.path == StorageStore.scanDestination(for: URL(fileURLWithPath: "/")).path,
                   "Confirming the whole-Mac warning must start the whole-Mac scan")
        warningStore.cancelScan()
        try await waitUntilFinished(warningStore)
        warningStatus = .granted
        warningStore.requestFullDiskScan()
        warningStore.scanFullDisk()
        try expect(warningCount == 6 && warningStore.isScanning, "A granted whole-Mac scan must not warn")
        warningStore.cancelScan()
        try await waitUntilFinished(warningStore)
        print("PASS full disk access warning before user-initiated and whole-Mac scans")
        // A private fixture and injected recycler exercise the real store flow
        // without ever calling Finder or touching the user's Trash.
        let cleanupHome = fixture.appendingPathComponent("cleanup-home", isDirectory: true).resolvingSymlinksInPath()
        let cleanupDownloads = cleanupHome.appendingPathComponent("Downloads", isDirectory: true)
        let simulatedTrash = fixture.appendingPathComponent("simulated-trash", isDirectory: true)
        try fm.createDirectory(at: cleanupDownloads, withIntermediateDirectories: true)
        try fm.createDirectory(at: simulatedTrash, withIntermediateDirectories: true)
        for name in ["a.bin", "b.bin", "c.bin"] {
            try Data(repeating: 1, count: 4096).write(to: cleanupDownloads.appendingPathComponent(name))
        }
        var recycled: [String] = []
        let cleanupStore = StorageStore(homeDirectory: cleanupHome, recycle: { url in
            recycled.append(url.lastPathComponent)
            if url.lastPathComponent == "b.bin" {
                return TrashRecycleResult(trashURL: nil, message: "Injected failure")
            }
            // Verify that scan requests cannot replace scope during a batch.
            cleanupStoreScanProbe?()
            let destination = simulatedTrash.appendingPathComponent(url.lastPathComponent)
            do {
                try fm.moveItem(at: url, to: destination)
                return TrashRecycleResult(trashURL: destination, message: nil)
            } catch {
                return TrashRecycleResult(trashURL: nil, message: error.localizedDescription)
            }
        })
        cleanupStore.cleanupSettings.minimumBytes = 1
        cleanupStore.scan(url: cleanupDownloads)
        try await waitUntilFinished(cleanupStore)
        cleanupStore.route = .cleanup
        try expect(cleanupStore.visibleCleanupEntries.count == 3, "Every qualifying file must be a candidate")
        try expect(cleanupStore.selectedCleanupIDs.isEmpty, "Candidates must never be selected automatically")
        guard let first = cleanupStore.visibleCleanupEntries.first else { throw StoreTestFailure.assertion("No cleanup candidate") }
        cleanupStore.toggleCleanupSelection(first)
        try expect(cleanupStore.selectedCleanupIDs.count == 1 && cleanupStore.selectedCleanupBytes == first.allocatedSize,
                   "Only explicit selections should count toward cleanup")
        cleanupStore.searchText = "a.bin"
        try expect(cleanupStore.selectedCleanupIDs.isEmpty, "Searching must clear hidden selections")
        cleanupStore.searchText = ""
        cleanupStore.toggleCleanupSelection(first)
        cleanupStore.cleanupFilter = .large
        try expect(cleanupStore.selectedCleanupIDs.isEmpty, "Changing filter must clear selection")
        cleanupStore.toggleCleanupSelection(first)
        cleanupStore.cleanupSettings.unusedDays = 90
        try await waitUntilFinished(cleanupStore)
        try expect(cleanupStore.selectedCleanupIDs.isEmpty, "Changing criteria must clear selection")
        cleanupStore.toggleCleanupSelection(first)
        cleanupStore.route = .overview
        try expect(cleanupStore.selectedCleanupIDs.isEmpty, "Changing route must clear selection")
        cleanupStore.route = .cleanup
        cleanupStore.toggleCleanupSelection(first)
        cleanupStore.prepareCleanupTrash()
        try expect(cleanupStore.pendingTrashPlan?.items.count == 1, "Review must freeze explicitly selected files")
        guard let firstPlanID = cleanupStore.pendingTrashPlan?.id else {
            throw StoreTestFailure.assertion("Expected first review plan")
        }
        cleanupStore.confirmTrash(planID: firstPlanID, acknowledged: false)
        try expect(recycled.isEmpty && cleanupStore.pendingTrashPlan != nil, "Unacknowledged confirmation must do nothing")
        // Simulate callbacks retained by an old sheet in a second window.
        let staleConfirm = { cleanupStore.confirmTrash(planID: firstPlanID, acknowledged: true) }
        let staleCancel = { cleanupStore.cancelTrashConfirmation(planID: firstPlanID) }
        cleanupStore.cancelTrashConfirmation(planID: firstPlanID)
        try expect(cleanupStore.pendingTrashPlan == nil && recycled.isEmpty, "Cancel must never recycle files")
        guard let second = cleanupStore.visibleCleanupEntries.first(where: { $0.id != first.id }) else {
            throw StoreTestFailure.assertion("Expected another file for stale-sheet regression")
        }
        cleanupStore.prepareTrash([second])
        guard let replacementPlanID = cleanupStore.pendingTrashPlan?.id else {
            throw StoreTestFailure.assertion("Expected replacement review plan")
        }
        staleConfirm()
        try expect(recycled.isEmpty && !cleanupStore.isTrashing
                   && cleanupStore.pendingTrashPlan?.id == replacementPlanID,
                   "An old sheet must never confirm a newer plan with different files")
        staleCancel()
        try expect(cleanupStore.pendingTrashPlan?.id == replacementPlanID,
                   "An old sheet dismissal must not cancel a newer plan")
        cleanupStore.cancelTrashConfirmation(planID: replacementPlanID)
        cleanupStore.scan()
        try await waitUntilFinished(cleanupStore)
        try expect(cleanupStore.selectedCleanupIDs.isEmpty, "Rescanning must clear selection")
        print("PASS cleanup candidates, explicit selection, filter/search/scope reset and confirmation cancellation")

        cleanupStore.clearCleanupSelection()
        for entry in cleanupStore.visibleCleanupEntries { cleanupStore.toggleCleanupSelection(entry) }
        cleanupStore.prepareCleanupTrash()
        try expect(cleanupStore.pendingTrashPlan?.items.count == 3, "All reviewed files must be listed")
        guard let batchPlanID = cleanupStore.pendingTrashPlan?.id else {
            throw StoreTestFailure.assertion("Expected batch review plan")
        }
        cleanupStore.scan(url: nested)
        try expect(cleanupStore.rootURL == cleanupDownloads && !cleanupStore.isScanning,
                   "A pending confirmation must prevent replacing scan scope")
        // Modify c after review. a succeeds, b fails in the fake API, c must
        // be skipped before the fake API is called.
        try Data([7, 8]).write(to: cleanupDownloads.appendingPathComponent("c.bin"))
        cleanupStoreScanProbe = { cleanupStore.scan(url: nested) }
        defer { cleanupStoreScanProbe = nil }
        cleanupStore.confirmTrash(planID: batchPlanID, acknowledged: true)
        cleanupStore.confirmTrash(planID: batchPlanID, acknowledged: true)
        let trashDeadline = Date().addingTimeInterval(10)
        while cleanupStore.isTrashing || cleanupStore.isScanning || cleanupStore.isEvaluatingCleanup {
            guard Date() < trashDeadline else { throw StoreTestFailure.assertion("Cleanup did not finish") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try expect(recycled == ["a.bin", "b.bin"], "Changed files must be skipped and double submission prevented: \(recycled), \(cleanupStore.restoreHistoryError ?? cleanupStore.errorMessage ?? "no history error")")
        try expect(cleanupStore.trashReport?.successCount == 1 && cleanupStore.trashReport?.failureCount == 2,
                   "Report must preserve both partial success and per-file failure")
        try expect(cleanupStore.trashReport?.outcomes.first(where: { $0.name == "b.bin" })?.message == "Injected failure",
                   "Failure detail must remain visible after rescan")
        try expect(cleanupStore.rootURL == cleanupDownloads && cleanupStore.result?.root.fileCount == 2,
                   "Partial success must refresh inventory without changing scope")
        try expect(cleanupStore.selectedCleanupIDs.isEmpty && cleanupStore.pendingTrashPlan == nil,
                   "Cleanup completion must discard stale selections and review")
        guard let firstReportID = cleanupStore.trashReport?.id else {
            throw StoreTestFailure.assertion("Expected first move report")
        }
        cleanupStore.dismissTrashReport(reportID: firstReportID)
        try expect(cleanupStore.trashReport == nil, "The result report must be dismissible")
        guard let staleEntry = cleanupStore.visibleCleanupEntries.first(where: { $0.name == "b.bin" }) else {
            throw StoreTestFailure.assertion("Failed item should remain in the refreshed inventory")
        }
        cleanupStore.prepareTrash([staleEntry])
        guard let retryPlanID = cleanupStore.pendingTrashPlan?.id else {
            throw StoreTestFailure.assertion("Expected retry review plan")
        }
        cleanupStore.confirmTrash(planID: retryPlanID, acknowledged: true)
        let retryDeadline = Date().addingTimeInterval(10)
        while cleanupStore.isTrashing || cleanupStore.isScanning || cleanupStore.isEvaluatingCleanup {
            guard Date() < retryDeadline else { throw StoreTestFailure.assertion("Retry did not finish") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard let retryReportID = cleanupStore.trashReport?.id else {
            throw StoreTestFailure.assertion("Expected retry report")
        }
        cleanupStore.dismissTrashReport(reportID: firstReportID)
        try expect(cleanupStore.trashReport?.id == retryReportID,
                   "A stale report-sheet dismissal must preserve the current result")
        cleanupStore.dismissTrashReport(reportID: retryReportID)
        try expect(cleanupStore.cleanupDisplayRestriction(staleEntry) == nil, "The initial display eligibility should allow review")
        try Data([5, 6]).write(to: staleEntry.url)
        cleanupStore.toggleCleanupSelection(staleEntry)
        try expect(cleanupStore.selectedCleanupIDs.isEmpty && cleanupStore.errorMessage != nil
                   && cleanupStore.cleanupDisplayRestriction(staleEntry) != nil,
                   "A stale display cache must not allow selection and must explain the live rejection")
        print("PASS reviewed snapshot validation, partial failures, stale-sheet tokens, duplicate prevention and post-cleanup rescan")

        try expect(cleanupStore.restoreRecords.count == 1, "A verified move must create a durable restore record")
        let relaunchedStore = StorageStore(homeDirectory: cleanupHome)
        relaunchedStore.scan(url: cleanupDownloads)
        try await waitUntilFinished(relaunchedStore)
        guard let restoreRecord = relaunchedStore.restoreRecords.first else {
            throw StoreTestFailure.assertion("A new store must load the previous restore history")
        }
        relaunchedStore.restore(recordIDs: [restoreRecord.id], acknowledged: false)
        try expect(!relaunchedStore.isRestoring, "Restoration requires acknowledgement")
        relaunchedStore.restore(recordIDs: [restoreRecord.id, restoreRecord.id], acknowledged: true)
        try expect(!relaunchedStore.isRestoring, "Duplicate restore IDs must be rejected")
        relaunchedStore.restore(recordIDs: [UUID()], acknowledged: true)
        try expect(!relaunchedStore.isRestoring, "A stale or unknown restore ID must be rejected")
        let collisionBytes = Data([91, 92, 93])
        try collisionBytes.write(to: restoreRecord.originalURL)
        let freshRestoreStore = StorageStore(homeDirectory: cleanupHome)
        freshRestoreStore.restore(recordIDs: [restoreRecord.id], acknowledged: true)
        try await waitUntilFinished(freshRestoreStore)
        try expect(!freshRestoreStore.hasResults && freshRestoreStore.rootURL == cleanupHome,
                   "Restoration after launch must not start an unsolicited home scan")
        relaunchedStore.restore(recordIDs: [restoreRecord.id], acknowledged: true)
        relaunchedStore.scan(url: nested)
        try expect(relaunchedStore.rootURL == cleanupDownloads, "Restoration must block scan scope changes")
        try await waitUntilFinished(relaunchedStore)
        let collisionAfter = try Data(contentsOf: restoreRecord.originalURL)
        try expect(collisionAfter == collisionBytes && fm.fileExists(atPath: restoreRecord.trashURL.path),
                   "A collision must preserve both the original-path file and the trashed file")
        try expect(relaunchedStore.restoreRecords.count == 1 && relaunchedStore.restoreOutcomes.first?.succeeded == false,
                   "A collision must be reported and stay retryable")
        try fm.removeItem(at: restoreRecord.originalURL) // Only the conflict created above.
        relaunchedStore.restore(recordIDs: [restoreRecord.id], acknowledged: true)
        relaunchedStore.restore(recordIDs: [restoreRecord.id], acknowledged: true)
        try await waitUntilFinished(relaunchedStore)
        let restoredBytes = try Data(contentsOf: restoreRecord.originalURL)
        try expect(restoredBytes == Data(repeating: 1, count: 4096), "Restoration must preserve original contents")
        try expect(!fm.fileExists(atPath: restoreRecord.trashURL.path)
                   && relaunchedStore.restoreRecords.isEmpty
                   && relaunchedStore.restoreOutcomes.count == 1
                   && relaunchedStore.restoreOutcomes.first?.succeeded == true,
                   "Successful restoration must remove the record and prevent double submission")
        try expect(StorageStore(homeDirectory: cleanupHome).restoreRecords.isEmpty,
                   "Successful restoration must persist history removal across restart")
        try expect(relaunchedStore.result?.root.fileCount == 3, "Restoration must refresh the scan inventory")
        print("PASS persistent restore history, acknowledgement, collision retry, scope lock, double submission and rescan")

        let corruptJournalURL = cleanupHome.appendingPathComponent("Library/Application Support/dev.log5.StorageScope/restore-history.json")
        try Data("invalid history".utf8).write(to: corruptJournalURL)
        relaunchedStore.prepareTrash([relaunchedStore.largestFiles.first!])
        guard let blockedPlan = relaunchedStore.pendingTrashPlan else {
            throw StoreTestFailure.assertion("Expected plan before persistence preflight")
        }
        relaunchedStore.confirmTrash(planID: blockedPlan.id, acknowledged: true)
        try expect(!relaunchedStore.isTrashing && relaunchedStore.restoreHistoryError != nil
                   && fm.fileExists(atPath: blockedPlan.items[0].entry.url.path),
                   "Unreadable history must stop deletion before touching a file")
        let corruptBytes = try Data(contentsOf: corruptJournalURL)
        try expect(corruptBytes == Data("invalid history".utf8), "Corrupt history must not be silently overwritten")
        relaunchedStore.cancelTrashConfirmation(planID: blockedPlan.id)
        print("PASS fail-closed history preflight and corrupt-history preservation")
        let manyHome = fixture.appendingPathComponent("many-home", isDirectory: true).resolvingSymlinksInPath()
        let manyDownloads = manyHome.appendingPathComponent("Downloads", isDirectory: true)
        try fm.createDirectory(at: manyDownloads, withIntermediateDirectories: true)
        for index in 0..<5_005 {
            try Data([1]).write(to: manyDownloads.appendingPathComponent("file-\(index).bin"))
        }
        let manyStore = StorageStore(homeDirectory: manyHome)
        manyStore.cleanupSettings.minimumBytes = 1
        manyStore.scan(url: manyDownloads)
        try await waitUntilFinished(manyStore)
        try expect(manyStore.largestFiles.count == 2_000 && manyStore.cleanupEntries.count == 5_005,
                   "Cleanup candidates must include files outside the largest-2,000 list")
        try expect(manyStore.visibleCleanupEntries.count == 2_000 && manyStore.matchingCleanupCount == 5_005,
                   "The table must be bounded while the total keeps every candidate")
        guard let previousScanEntry = manyStore.visibleCleanupEntries.first else {
            throw StoreTestFailure.assertion("Expected a cleanup candidate")
        }
        manyStore.scan()
        try await waitUntilFinished(manyStore)
        manyStore.prepareTrash([previousScanEntry])
        try expect(manyStore.pendingTrashPlan == nil && manyStore.errorMessage != nil,
                   "An entry from an earlier scan must not reach review, even at an unchanged path")
        manyStore.errorMessage = nil
        guard let currentEntry = manyStore.visibleCleanupEntries.first else {
            throw StoreTestFailure.assertion("Expected a rescanned cleanup candidate")
        }
        manyStore.prepareTrash([currentEntry])
        guard let currentPlanID = manyStore.pendingTrashPlan?.id else {
            throw StoreTestFailure.assertion("An entry from the current scan must reach review")
        }
        manyStore.cancelTrashConfirmation(planID: currentPlanID)
        // Equal sizes keep the folder's natural order, so this file is outside the 2,000 rows shown first.
        manyStore.searchText = "file-4999.bin"
        try await waitUntilFinished(manyStore)
        try expect(manyStore.matchingCleanupCount == 1 && manyStore.visibleCleanupEntries.first?.name == "file-4999.bin",
                   "Search must reach candidates beyond the displayed rows")
        manyStore.searchText = "file-"
        manyStore.searchText = "file-4998.bin"
        try await waitUntilFinished(manyStore)
        try expect(manyStore.matchingCleanupCount == 1 && manyStore.visibleCleanupEntries.first?.name == "file-4998.bin",
                   "Only the latest search may update a large candidate list")
        manyStore.searchText = ""
        try await waitUntilFinished(manyStore)
        manyStore.cleanupSettings.minimumBytes = Int64.max
        manyStore.cleanupSettings.minimumBytes = 1
        try await waitUntilFinished(manyStore)
        try expect(manyStore.cleanupEntries.count == 5_005, "An older background assessment must not replace newer criteria")
        manyStore.cleanupSettings.minimumBytes = Int64.max
        manyStore.scan(url: nested)
        try await waitUntilFinished(manyStore)
        try expect(manyStore.cleanupEntries.isEmpty && manyStore.result?.root.url.path == nested.path,
                   "An older assessment must not restore candidates from a previous scan")
        print("PASS complete candidate inventory and stale background assessment cancellation")
        try await testRestrictedCandidatesAndFolderGroups(in: fixture)
        print("All store tests passed. No files were moved to Trash.")
    }
}
