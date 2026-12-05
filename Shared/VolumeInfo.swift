import Foundation

/// A lightweight volume-capacity snapshot shared by the app and its widget.
/// Available bytes are filesystem free space, excluding purgeable-space estimates.
/// Finder and System Settings instead report the capacity available for
/// important usage, which also counts space macOS can purge on demand.
struct VolumeInfo: Equatable, Sendable {
    let name: String
    let totalBytes: Int64
    let availableBytes: Int64
    /// `volumeAvailableCapacityForImportantUsage`, or nil when the OS did not
    /// report a value consistent with the other capacities.
    let importantUsageAvailableBytes: Int64?
    /// Captured from the OS, not inferred from the selected folder's path.
    let volumeRootPath: String?
    private let hasValidCapacity: Bool

    /// Keep derived values safe even for incomplete preview or test inputs.
    init(name: String, totalBytes: Int64, availableBytes: Int64, volumeRootPath: String? = nil,
         importantUsageAvailableBytes: Int64? = nil) {
        self.name = name
        self.totalBytes = max(0, totalBytes)
        self.availableBytes = min(max(0, availableBytes), self.totalBytes)
        self.volumeRootPath = volumeRootPath
        let isValid = totalBytes > 0 && availableBytes >= 0 && availableBytes <= totalBytes
        hasValidCapacity = isValid
        // An estimate outside the volume's own bounds is not evidence of anything.
        self.importantUsageAvailableBytes = importantUsageAvailableBytes.flatMap { value in
            isValid && value >= 0 && value <= totalBytes ? value : nil
        }
    }

    var usedBytes: Int64 { totalBytes - availableBytes }

    /// Space macOS reports it can free on demand (caches, local snapshots and
    /// similar). An OS estimate, not a promise; nil when none is reported.
    var purgeableBytes: Int64? {
        guard let important = importantUsageAvailableBytes, important > availableBytes else { return nil }
        return important - availableBytes
    }

    var availableFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(availableBytes) / Double(totalBytes)
    }

    /// A residual of OS capacity accounting, not a size for denied folders.
    /// APFS shared space, snapshots and metadata can also contribute. Negative
    /// or zero residuals do not prove that all storage was measured.
    func unaccountedBytes(scannedPath: String, scannedBytes: Int64) -> Int64? {
        guard hasValidCapacity, let volumeRootPath,
              scannedPath.utf8.elementsEqual(volumeRootPath.utf8),
              scannedBytes >= 0, scannedBytes < usedBytes else { return nil }
        return usedBytes - scannedBytes
    }

    static func read(at url: URL, access: LocalFileAccess = .live) -> VolumeInfo? {
        // Resolving volume metadata can traverse an evicted parent directory.
        // Keep these lightweight queries from downloading that directory.
        try? access.withoutMaterializing { readLocalMetadata(at: url) }
    }

    private static func readLocalMetadata(at url: URL) -> VolumeInfo? {
        guard url.isFileURL,
              let values = try? url.resourceValues(forKeys: [
                .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                .volumeAvailableCapacityForImportantUsageKey, .volumeURLKey
              ]),
              let total = values.volumeTotalCapacity, total > 0,
              let available = values.volumeAvailableCapacity, available >= 0 else {
            return nil
        }
        return VolumeInfo(name: values.volumeName ?? url.lastPathComponent,
                          totalBytes: Int64(total), availableBytes: Int64(available),
                          volumeRootPath: values.volume?.path,
                          importantUsageAvailableBytes: values.volumeAvailableCapacityForImportantUsage)
    }

    /// Query metadata only: the widget works without a scan, full disk access,
    /// or a running containing app. Prefer the writable startup-data volume.
    static func readStartupDisk(
        readVolume: (URL) -> VolumeInfo? = { VolumeInfo.read(at: $0) }
    ) -> VolumeInfo? {
        readVolume(URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true))
            ?? readVolume(URL(fileURLWithPath: "/", isDirectory: true))
    }
}
