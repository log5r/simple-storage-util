import Foundation

private enum RelocationStoreTestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String {
        switch self { case let .assertion(message): return message }
    }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw RelocationStoreTestFailure.assertion(message) }
}

private actor FixtureStorageProvider: ExternalStorageProviding {
    private var profiles: [ExternalStorageProfile] = []
    private var shouldFail = false

    func replace(with profiles: [ExternalStorageProfile]) {
        self.profiles = profiles
        shouldFail = false
    }

    func failNextRefresh() { shouldFail = true }

    func readProfiles() async throws -> [ExternalStorageProfile] {
        if shouldFail { throw RelocationStoreTestFailure.assertion("Injected discovery failure") }
        return profiles
    }
}

/// Hold one old evaluation while the new inventory finishes. The test always
/// releases the gate, including when an assertion fails.
private final class FirstIdentityGate: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseGate = DispatchSemaphore(value: 0)
    private var invocationCount = 0
    private var firstFinished = false

    var didStart: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invocationCount > 0
    }

    var didFinish: Bool {
        lock.lock()
        defer { lock.unlock() }
        return firstFinished
    }

    func identify(_ url: URL) -> StorageIdentity {
        lock.lock()
        invocationCount += 1
        let isFirst = invocationCount == 1
        lock.unlock()
        if isFirst {
            _ = releaseGate.wait(timeout: .now() + 10)
            lock.lock()
            firstFinished = true
            lock.unlock()
        }
        return StorageIdentity(physicalStoreIDs: ["fixture-source"])
    }

    func release() { releaseGate.signal() }
}

@MainActor
private func waitFor(_ message: String, until condition: @MainActor () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(15)
    while !condition() {
        guard Date() < deadline else { throw RelocationStoreTestFailure.assertion(message) }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

@MainActor
private func waitUntilFinished(_ model: RelocationStore, monitor: ExternalVolumeMonitor) async throws {
    try await waitFor("Discovery/evaluation did not finish") {
        !monitor.isRefreshing && !model.isEvaluating
    }
}

private func destination(_ id: String = "ssd", medium: StorageMedium = .ssd,
                         availableBytes: Int64? = 10_000_000_000,
                         writable: Bool = true, physicalID: String? = nil) -> ExternalStorageProfile {
    ExternalStorageProfile(id: id, name: id, mountURL: URL(fileURLWithPath: "/Volumes/Fixture-\(id)"),
                           medium: medium, transport: "USB", totalBytes: 20_000_000_000,
                           availableBytes: availableBytes, fileSystem: "apfs", deviceID: -999,
                           physicalStoreIDs: [physicalID ?? "fixture-destination-\(id)"],
                           isWritable: writable)
}

private func scannedFiles(in root: URL) async throws -> [StorageEntry] {
    let scan = await Task.detached {
        await StorageScanner.scan(url: root, progress: { _ in })
    }.value
    guard scan.issues.isEmpty, !scan.wasCancelled else {
        throw RelocationStoreTestFailure.assertion("Cannot scan private fixture")
    }
    var result: [StorageEntry] = []
    var pending = [scan.root]
    while let entry = pending.popLast() {
        if entry.isDirectory { pending.append(contentsOf: entry.children) }
        else { result.append(entry) }
    }
    // Production passes the pre-sorted scan index; keep this input contract.
    return result.sorted {
        if $0.allocatedSize != $1.allocatedSize { return $0.allocatedSize > $1.allocatedSize }
        return $0.path < $1.path
    }
}

@main
struct RelocationStoreTests {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("RelocationStoreTests-\(UUID().uuidString)",
                                                                   isDirectory: true).resolvingSymlinksInPath()
        try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        let home = fixture.appendingPathComponent("home", isDirectory: true)
        let movies = home.appendingPathComponent("Movies", isDirectory: true)
        try fm.createDirectory(at: movies, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4_096).write(to: movies.appendingPathComponent("a-video.mp4"))
        try Data(repeating: 2, count: 4_096).write(to: movies.appendingPathComponent("b-video.mp4"))
        let files = try await scannedFiles(in: movies)
        try expect(files.count == 2, "Fixture should contain two independent media files")

        let provider = FixtureStorageProvider()
        let monitor = ExternalVolumeMonitor(provider: provider, observeChanges: false)
        defer { monitor.stop() }
        let model = RelocationStore(homeDirectory: home, monitor: monitor,
                                    identifySource: { _ in StorageIdentity(physicalStoreIDs: ["fixture-source"]) })
        model.settings.minimumBytes = 1
        model.settings.minimumFreeBytes = 0
        var invalidationCount = 0
        model.onInvalidate = { invalidationCount += 1 }
        let ssd = destination()
        let hdd = destination("hdd", medium: .hdd)
        await provider.replace(with: [ssd, hdd])
        monitor.refresh()
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.selectedDestinationID == ssd.id, "First connected destination should be selected")
        try expect(model.visibleCandidates.isEmpty && !model.isEvaluating,
                   "Discovery alone must not start a file scan")

        let recentTime = Date()
        model.updateInventory(files: files, root: movies, completedAt: recentTime)
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == 2 && model.visibleCandidates.count == 2,
                   "Known SSD should offer current independent media for review")
        try expect(model.visibleCandidates.allSatisfy { $0.assessment.category == .everyday },
                   "Current media must not be described as old")
        try expect(model.assessment(for: files[0])?.reasons.isEmpty == false,
                   "Displayed rows must retain their explanatory reasons")
        model.selectedDestinationID = hdd.id
        try expect(model.visibleCandidates.isEmpty, "Switching destination must immediately hide old advice")
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == 0, "Current media must not receive HDD archive advice")
        model.selectedDestinationID = ssd.id
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == 2, "Switching back must reuse the existing inventory")
        print("PASS destination selection, reasoned SSD recommendations and HDD switching")

        model.updateInventory(files: files, root: movies,
                              completedAt: recentTime.addingTimeInterval(181 * 86_400))
        model.selectedDestinationID = hdd.id
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == 2 && model.visibleCandidates.allSatisfy { $0.assessment.category == .archive },
                   "The scan's explicit reference time must control archive recommendations")
        model.settings.unusedDays = 365
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == 0, "Changing the age threshold must reevaluate the full inventory")
        model.settings.unusedDays = 90
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == 2, "Relaxing the age threshold must restore archive candidates")
        model.selectedDestinationID = ssd.id
        model.updateInventory(files: files, root: movies, completedAt: recentTime)
        try await waitUntilFinished(model, monitor: monitor)
        print("PASS scan reference time and settings changes")

        model.searchText = "A-VIDEO"
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == 1 && model.visibleCandidates.first?.entry.name == "a-video.mp4",
                   "Search must filter by file name without case sensitivity")
        try expect(model.assessment(for: files[1]) == nil, "Hidden rows must not keep a visible assessment")
        try expect(invalidationCount > 0, "Changing candidate scope must notify the selection owner")
        await provider.replace(with: [])
        monitor.refresh()
        try expect(model.isRefreshing && model.visibleCandidates.isEmpty && model.matchingCount == 0,
                   "A connection refresh must immediately invalidate candidates before discovery returns")
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.profiles.isEmpty && model.selectedDestinationID == nil,
                   "Disconnect must remove the selected destination")
        try expect(model.visibleCandidates.isEmpty && model.matchingCount == 0,
                   "Disconnected destinations must not leave usable recommendations")
        try expect(model.searchText == "A-VIDEO" && model.settings.unusedDays == 90,
                   "Discovery changes must preserve the user's search and settings")
        await provider.replace(with: [ssd])
        monitor.refresh()
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == 1, "Reconnect must apply the current search to the saved inventory")
        model.searchText = ""
        try await waitUntilFinished(model, monitor: monitor)
        print("PASS search, selection invalidation, disconnect and reconnect")

        for unavailable in [
            destination(medium: .hdd),
            destination(availableBytes: nil),
            destination(writable: false),
            destination(availableBytes: 1),
            destination(physicalID: "fixture-source")
        ] {
            await provider.replace(with: [unavailable])
            monitor.refresh()
            try await waitUntilFinished(model, monitor: monitor)
            try expect(model.selectedDestinationID == ssd.id && model.matchingCount == 0,
                       "Changed media, unavailable space, read-only, insufficient space or shared physical disk must suppress advice")
        }
        await provider.replace(with: [ssd])
        monitor.refresh()
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == 2, "Updated same-ID profiles must trigger fresh evaluation")
        await provider.failNextRefresh()
        monitor.refresh()
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.discoveryError != nil && model.visibleCandidates.isEmpty,
                   "Discovery failure must report the error and discard stale candidates")
        await provider.replace(with: [ssd])
        monitor.refresh()
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.discoveryError == nil && model.matchingCount == 2,
                   "A successful refresh must recover from discovery failure")
        print("PASS changed device properties, capacity, physical identity and discovery failures")

        try await verifyStaleEvaluation(home: home, movies: movies, files: files, provider: provider)
        try await verifyFullInventorySearch(fixture: fixture)
    }

    @MainActor private static func verifyStaleEvaluation(home: URL, movies: URL, files: [StorageEntry],
                                                        provider: FixtureStorageProvider) async throws {
        let monitor = ExternalVolumeMonitor(provider: provider, observeChanges: false)
        defer { monitor.stop() }
        monitor.refresh()
        try await waitFor("Fixture discovery did not finish") { !monitor.isRefreshing }
        let gate = FirstIdentityGate()
        defer { gate.release() }
        let model = RelocationStore(homeDirectory: home, monitor: monitor,
                                    identifySource: { url in gate.identify(url) })
        model.settings.minimumBytes = 1
        model.settings.minimumFreeBytes = 0
        model.updateInventory(files: [files[0]], root: movies, completedAt: Date())
        try await waitFor("Old evaluation never started") { gate.didStart }
        model.clearInventory()
        try expect(!model.isEvaluating && model.visibleCandidates.isEmpty && model.matchingCount == 0,
                   "Starting a new scan must synchronously invalidate prior recommendations")
        model.updateInventory(files: [files[1]], root: movies, completedAt: Date())
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.visibleCandidates.map(\.entry.name) == [files[1].name],
                   "The new inventory must be usable while an old source probe is still finishing")
        gate.release()
        try await waitFor("Old evaluation did not release") { gate.didFinish }
        // Let the cancelled worker deliver its result back to the main actor.
        try await Task.sleep(nanoseconds: 30_000_000)
        try expect(model.visibleCandidates.map(\.entry.name) == [files[1].name] && model.matchingCount == 1,
                   "A late result must never overwrite the newer scan's candidates")
        model.clearInventory()
        try expect(model.assessment(for: files[1]) == nil && model.matchingCount == 0,
                   "Clearing a scan must remove both row details and counts")
        print("PASS clear/new scan and stale background evaluation rejection")
    }

    @MainActor private static func verifyFullInventorySearch(fixture: URL) async throws {
        let home = fixture.appendingPathComponent("large-home", isDirectory: true)
        let movies = home.appendingPathComponent("Movies", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: movies, withIntermediateDirectories: true)
        for index in 0..<RelocationStore.displayedRowLimit + 1 {
            try Data([1]).write(to: movies.appendingPathComponent(String(format: "movie-%04d.mp4", index)))
        }
        try Data([2]).write(to: movies.appendingPathComponent("zz-tail.mp4"))
        let files = try await scannedFiles(in: movies)
        let provider = FixtureStorageProvider()
        await provider.replace(with: [destination()])
        let monitor = ExternalVolumeMonitor(provider: provider, observeChanges: false)
        defer { monitor.stop() }
        let model = RelocationStore(homeDirectory: home, monitor: monitor,
                                    identifySource: { _ in StorageIdentity(physicalStoreIDs: ["fixture-source"]) })
        model.settings.minimumBytes = 1
        model.settings.minimumFreeBytes = 0
        monitor.refresh()
        try await waitUntilFinished(model, monitor: monitor)
        model.updateInventory(files: files, root: movies, completedAt: Date())
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == RelocationStore.displayedRowLimit + 2,
                   "Total count must include candidates outside the displayed page")
        try expect(model.visibleCandidates.count == RelocationStore.displayedRowLimit,
                   "Rows must remain bounded for large scan inventories")
        try expect(!model.visibleCandidates.contains { $0.entry.name == "zz-tail.mp4" },
                   "Search target must begin outside the visible page")
        model.searchText = "TAIL.MP4"
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == 1 && model.visibleCandidates.first?.entry.name == "zz-tail.mp4",
                   "Search must reach candidates beyond the initial 2,000 rows")
        model.searchText = "large-home/Movies"
        try await waitUntilFinished(model, monitor: monitor)
        try expect(model.matchingCount == files.count, "Search must match paths as well as names")
        print("PASS bounded rows, full candidate count and search beyond the display limit")
    }
}
