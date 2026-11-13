import Darwin
import Foundation

private enum CloudScanFailure: Error, CustomStringConvertible {
    case assertion(String)
    case deliberate
    var description: String {
        switch self {
        case let .assertion(message): return message
        case .deliberate: return "Deliberate test error"
        }
    }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CloudScanFailure.assertion(message) }
}

/// Injected operations run on the scan worker; inspect their observations only
/// through this lock, including when testing an already-cancelled task.
private final class ScanObservations: @unchecked Sendable {
    struct State {
        var policy = Int32(IOPOL_MATERIALIZE_DATALESS_FILES_ON)
        var policies: [Int32] = []
        var metadata: [String] = []
        var opened: [String] = []
        var directoryReads = 0
        var unprotectedOperations = 0
        var bodyRan = false
    }
    private let lock = NSLock()
    private var value = State()

    func access<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var policyAccess: LocalFileAccess {
        LocalFileAccess(getPolicy: { self.access { $0.policy } }, setPolicy: { policy in
            self.access {
                $0.policies.append(policy)
                $0.policy = policy
            }
            return 0
        })
    }

    var operations: StorageScanOperations {
        let live = StorageScanOperations()
        return StorageScanOperations(readMetadata: { descriptor, name, metadata in
            self.access {
                $0.metadata.append(name)
                if $0.policy != IOPOL_MATERIALIZE_DATALESS_FILES_OFF { $0.unprotectedOperations += 1 }
            }
            return live.readMetadata(descriptor, name, &metadata)
        }, openDirectory: { descriptor, name in
            self.access {
                $0.opened.append(name)
                if $0.policy != IOPOL_MATERIALIZE_DATALESS_FILES_OFF { $0.unprotectedOperations += 1 }
            }
            return live.openDirectory(descriptor, name)
        }, readDirectory: { directory in
            self.access {
                $0.directoryReads += 1
                if $0.policy != IOPOL_MATERIALIZE_DATALESS_FILES_OFF { $0.unprotectedOperations += 1 }
            }
            return live.readDirectory(directory)
        })
    }
}

@main
struct CloudScanTests {
    static func main() async throws {
        try testPolicyLifetime()
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("CloudScanTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }

        // Synthetic SF_DATALESS flags avoid touching any user's cloud account or
        // asking the OS to evict/materialize real provider-owned files.
        let offlineDirectory = fixture.appendingPathComponent("online-only", isDirectory: true)
        let localDirectory = fixture.appendingPathComponent("Dropbox", isDirectory: true)
        try fm.createDirectory(at: offlineDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        try Data([1]).write(to: offlineDirectory.appendingPathComponent("must-not-be-visited.bin"))
        try Data(repeating: 2, count: 8_192).write(to: localDirectory.appendingPathComponent("downloaded.bin"))
        let placeholder = fixture.appendingPathComponent("online-only.bin")
        try Data([3]).write(to: placeholder)

        let observation = ScanObservations()
        var operations = observation.operations
        let read = operations.readMetadata
        operations.readMetadata = { descriptor, name, metadata in
            let result = read(descriptor, name, &metadata)
            if result == 0 && (name == "online-only" || name == offlineDirectory.path) {
                metadata.st_flags |= UInt32(SF_DATALESS)
                metadata.st_blocks = 7
            }
            if result == 0 && (name == "online-only.bin" || name == placeholder.path) {
                metadata.st_flags |= UInt32(SF_DATALESS)
                metadata.st_size = 10 * 1_024 * 1_024 * 1_024
                metadata.st_blocks = 0
            }
            return result
        }
        let result = await StorageScanner.scan(url: fixture, fileAccess: observation.policyAccess, operations: operations) { _ in }
        guard let skipped = result.root.children.first(where: { $0.name == "online-only" }),
              let cloudFile = result.root.children.first(where: { $0.name == "online-only.bin" }),
              let downloaded = result.root.children.first(where: { $0.name == "Dropbox" }) else {
            throw CloudScanFailure.assertion("Cloud and local entries must remain visible")
        }
        try expect(skipped.isDirectory && skipped.children.isEmpty && !skipped.isAccessible,
                   "A dataless folder must remain an explicitly incomplete leaf")
        try expect(skipped.allocatedSize == 7 * 512 && skipped.logicalSize == 0 && skipped.fileCount == 0,
                   "A skipped folder retains only its own local allocation without inventing subtree totals")
        try expect(skipped.sizeStatus == .unknown,
                   "A dataless folder's own allocation must not be presented as its total size")
        try expect(!result.root.isAccessible && result.issues.count == 1,
                   "A skipped folder must mark ancestor totals incomplete")
        try expect(result.root.sizeStatus == .partial,
                   "Local measurements alongside a skipped cloud folder must be presented as partial")
        try expect(result.issues.first?.kind == .cloudNotDownloaded,
                   "Skipping cloud data must not be presented as a permission denial")
        try expect(cloudFile.logicalSize == 10 * 1_024 * 1_024 * 1_024 && cloudFile.allocatedSize == 0,
                   "A cloud file must use metadata sizes without counting remote bytes as disk allocation")
        try expect(cloudFile.sizeStatus == .complete,
                   "Known zero local allocation of a cloud file must remain a measured size")
        try expect(cloudFile.snapshot?.isSystemManaged == true && cloudFile.fileCount == 1,
                   "Cloud placeholder identity and cleanup protection must be retained")
        try expect(downloaded.fileCount == 1 && downloaded.allocatedSize > 0 && downloaded.isAccessible,
                   "Downloaded files in a cloud-named folder must still be scanned")
        try expect(result.root.fileCount == 2, "A skipped folder's contents must not be invented")
        let observed = observation.access { $0 }
        try expect(!observed.opened.contains("online-only") && !observed.opened.contains("online-only.bin"),
                   "Neither dataless folders nor regular files may be opened")
        try expect(!observed.metadata.contains("must-not-be-visited.bin"), "No child of a dataless folder may be inspected")
        try expect(observed.unprotectedOperations == 0 && observed.directoryReads > 0,
                   "Every filesystem operation, beginning with root metadata, needs download suppression")
        try expect(observed.policy == IOPOL_MATERIALIZE_DATALESS_FILES_ON,
                   "A successful scan must restore the worker's previous policy")
        print("PASS dataless folder skip, placeholder sizes, downloaded cloud files and protected traversal")

        let root = await StorageScanner.scan(url: offlineDirectory, fileAccess: observation.policyAccess, operations: operations) { _ in }
        try expect(root.root.isDirectory && root.root.children.isEmpty && !root.root.isAccessible,
                   "A directly selected dataless root must also be skipped")
        try expect(root.issues.first?.kind == .cloudNotDownloaded, "A skipped root must explain download suppression")
        try expect(!observation.access { $0.opened.contains(offlineDirectory.path) },
                   "A directly selected dataless root must never be opened")

        let fileResult = await StorageScanner.scan(url: placeholder, fileAccess: observation.policyAccess, operations: operations) { _ in }
        try expect(fileResult.root.logicalSize == cloudFile.logicalSize && fileResult.root.allocatedSize == 0,
                   "A directly selected placeholder file must retain metadata without downloading")
        print("PASS directly selected cloud roots and files")

        try await testMaterializationErrors(fixture: fixture, directory: offlineDirectory)
        try await testSetupFailure(fixture: fixture)
        try await testCancellation(fixture: fixture)
        print("All cloud scan tests passed.")
    }

    private static func testPolicyLifetime() throws {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let original = getiopolicy_np(type, scope)
        try expect(original >= 0, "The host must support the dataless policy")
        try LocalFileAccess.live.withoutMaterializing {
            try expect(getiopolicy_np(type, scope) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF,
                       "The real OS policy must be disabled inside the synchronous operation")
            try LocalFileAccess.live.withoutMaterializing {
                try expect(getiopolicy_np(type, scope) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF,
                           "Nested protection must keep downloads disabled")
            }
            try expect(getiopolicy_np(type, scope) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF,
                       "The nested operation must restore its protected caller")
        }
        try expect(getiopolicy_np(type, scope) == original, "Normal return must restore the actual thread policy")
        var bodyErrorPropagated = false
        do {
            try LocalFileAccess.live.withoutMaterializing { throw CloudScanFailure.deliberate }
        } catch CloudScanFailure.deliberate {
            bodyErrorPropagated = true
        }
        try expect(bodyErrorPropagated, "Restoring a thread policy must not swallow body errors")
        try expect(getiopolicy_np(type, scope) == original, "Throwing work must restore the actual thread policy")
        print("PASS real thread policy, nested scopes and throwing work restoration")
    }

    private static func testMaterializationErrors(fixture: URL, directory: URL) async throws {
        for failure in ["metadata", "open", "enumerate", "root-metadata"] {
            let observation = ScanObservations()
            var operations = observation.operations
            let read = operations.readMetadata
            let open = operations.openDirectory
            operations.readMetadata = { descriptor, name, metadata in
                if (failure == "metadata" && name == directory.lastPathComponent) || failure == "root-metadata" {
                    errno = EDEADLK
                    return -1
                }
                return read(descriptor, name, &metadata)
            }
            operations.openDirectory = { descriptor, name in
                if failure == "open" && name == directory.lastPathComponent {
                    errno = EDEADLK
                    return -1
                }
                return open(descriptor, name)
            }
            if failure == "enumerate" {
                operations.readDirectory = { _ in
                    errno = EDEADLK
                    return nil
                }
            }
            let result = await StorageScanner.scan(url: fixture, fileAccess: observation.policyAccess, operations: operations) { _ in }
            try expect(!result.root.isAccessible, "Blocked \(failure) must make the result incomplete")
            try expect(result.issues.count == 1 && result.issues.first?.kind == .cloudNotDownloaded,
                       "Blocked \(failure) must be a cloud skip, not a permission denial")
            try expect(observation.access { $0.policy } == IOPOL_MATERIALIZE_DATALESS_FILES_ON,
                       "I/O errors must restore the previous thread policy")
            if failure == "metadata" || failure == "open" {
                try expect(result.root.children.contains { $0.name == "Dropbox" && $0.fileCount == 1 },
                           "A blocked child must not stop unrelated local siblings")
            }
        }
        print("PASS EDEADLK from metadata, directory open and enumeration, including an unavailable ancestor")
    }

    private static func testSetupFailure(fixture: URL) async throws {
        for failure in ["read", "set"] {
            let observation = ScanObservations()
            let access = LocalFileAccess(getPolicy: {
                failure == "read" ? -1 : IOPOL_MATERIALIZE_DATALESS_FILES_ON
            }, setPolicy: { _ in -1 })
            var threw = false
            do {
                try access.withoutMaterializing { observation.access { $0.bodyRan = true } }
            } catch {
                threw = true
            }
            try expect(threw && !observation.access { $0.bodyRan },
                       "Failed policy \(failure) must fail closed before executing work")
            let result = await StorageScanner.scan(url: fixture, fileAccess: access, operations: observation.operations) { _ in }
            try expect(!result.root.isAccessible && result.root.children.isEmpty && !result.issues.isEmpty,
                       "A scan must report inability to suppress downloads instead of scanning unprotected")
            try expect(result.root.sizeStatus == .unknown,
                       "A scan prevented before inspection must not display a measured zero")
            try expect(observation.access { $0.metadata.isEmpty && $0.opened.isEmpty && $0.directoryReads == 0 },
                       "Policy setup failure must prevent all filesystem operations")
            try expect(result.issues.allSatisfy { $0.kind != .permissionDenied },
                       "Policy setup failure must not prompt for Full Disk Access")
        }
        print("PASS policy read/set failures refuse unprotected scanning")
    }

    private static func testCancellation(fixture: URL) async throws {
        for duringEnumeration in [false, true] {
            let observation = ScanObservations()
            var operations = observation.operations
            if duringEnumeration {
                let read = operations.readDirectory
                operations.readDirectory = { directory in
                    let next = read(directory)
                    withUnsafeCurrentTask { $0?.cancel() }
                    return next
                }
            }
            let scanOperations = operations
            let task = Task.detached {
                await StorageScanner.scan(url: fixture, fileAccess: observation.policyAccess, operations: scanOperations) { _ in
                    if !duringEnumeration { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            let result = await task.value
            try expect(result.wasCancelled, "Cancellation must still reach the protected traversal")
            try expect(observation.access { $0.policy } == IOPOL_MATERIALIZE_DATALESS_FILES_ON,
                       "Cancellation must restore the reused worker thread's policy")
            try expect(observation.access { $0.unprotectedOperations } == 0,
                       "Cancellation may not leave filesystem work unprotected")
            if duringEnumeration {
                try expect(observation.access { $0.directoryReads > 0 && !$0.opened.isEmpty },
                           "The cancellation fixture must interrupt an open directory")
                try expect(!result.root.isAccessible, "An interrupted directory must not look complete")
            }
        }
        print("PASS cancellation before and during traversal restores download policy")
    }
}
