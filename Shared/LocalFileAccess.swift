import Darwin

/// Metadata queries can materialize intermediate folders, even without opening
/// file contents. Keep this scope synchronous so the policy is restored on the
/// same thread before Swift concurrency can move work to another thread.
/// https://developer.apple.com/documentation/technotes/tn3150-getting-ready-for-data-less-files
struct LocalFileAccess: Sendable {
    static let live = LocalFileAccess()

    var getPolicy: @Sendable () -> Int32 = {
        getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
    }
    var setPolicy: @Sendable (Int32) -> Int32 = {
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, $0)
    }

    enum PolicyError: Error {
        case unavailable
    }

    /// Fail closed: never run the operation unless downloading is disabled.
    func withoutMaterializing<T>(_ body: () throws -> T) throws -> T {
        let previous = getPolicy()
        guard previous >= 0 else { throw PolicyError.unavailable }
        guard setPolicy(IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw PolicyError.unavailable
        }
        defer { _ = setPolicy(previous) }
        return try body()
    }
}
