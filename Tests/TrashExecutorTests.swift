import Foundation

private struct ExecutorTestFailure: Error {
    let message: String
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw ExecutorTestFailure(message: message) }
}

private actor TestGate {
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}

@main
struct TrashExecutorTests {
    static func main() async throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("TrashExecutorTests-\(UUID().uuidString)")
        let home = fixture.appendingPathComponent("home")
        let downloads = home.appendingPathComponent("Downloads")
        let simulatedTrash = fixture.appendingPathComponent("simulated-trash")
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        try fm.createDirectory(at: simulatedTrash, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }

        func prepare(_ name: String) async throws -> TrashPlanItem {
            let url = downloads.appendingPathComponent(name)
            try Data([1, 2, 3]).write(to: url)
            let scan = await StorageScanner.scan(url: url) { _ in }
            return try TrashSafety.prepare([scan.root], scanRoot: downloads, homeDirectory: home).items[0]
        }

        let queued = try await prepare("queued.txt")
        let ready = TestGate()
        let proceed = TestGate()
        let unexpectedDestination = simulatedTrash.appendingPathComponent("unexpected.txt")
        let task = Task.detached {
            await ready.open()
            await proceed.wait()
            return TrashExecutor.execute(queued, scanRoot: downloads, homeDirectory: home) { url in
                try FileManager.default.moveItem(at: url, to: unexpectedDestination)
                return unexpectedDestination
            }
        }
        await ready.wait()
        // Change the file while the worker is waiting. The validation must happen
        // when execution resumes, rather than before queuing the operation.
        try Data([8, 9, 10, 11]).write(to: queued.entry.url)
        await proceed.open()
        let changedResult = await task.value
        try expect(changedResult.trashURL == nil && changedResult.message?.contains("変更") == true,
                   "A file changed while queued must be rejected on the worker")
        try expect(fm.fileExists(atPath: queued.entry.url.path) && !fm.fileExists(atPath: unexpectedDestination.path),
                   "Rejected file must never reach the move operation")
        print("PASS worker-local validation after queued-file mutation")

        let unchanged = try await prepare("unchanged.txt")
        let destination = simulatedTrash.appendingPathComponent("renamed-by-os.txt")
        let success = TrashExecutor.execute(unchanged, scanRoot: downloads, homeDirectory: home) { url in
            try fm.moveItem(at: url, to: destination)
            return destination
        }
        try expect(success.trashURL == destination && success.message == nil,
                   "A successful result must preserve the actual destination")
        try expect(!fm.fileExists(atPath: unchanged.entry.url.path) && fm.fileExists(atPath: destination.path),
                   "The fake move must move only the reviewed fixture")

        let denied = try await prepare("denied.txt")
        let failure = TrashExecutor.execute(denied, scanRoot: downloads, homeDirectory: home) { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        try expect(failure.trashURL == nil && failure.message != nil && fm.fileExists(atPath: denied.entry.url.path),
                   "An OS rejection must preserve the file and report failure, without a delete fallback")
        let unknown = TrashExecutor.execute(denied, scanRoot: downloads, homeDirectory: home) { _ in nil }
        try expect(unknown.trashURL == nil && unknown.message != nil,
                   "A missing result URL must not be reported as confirmed success")
        print("PASS synchronous success, error propagation and missing destination")
        print("All trash executor tests passed. Only private fixture moves were used.")
    }
}
