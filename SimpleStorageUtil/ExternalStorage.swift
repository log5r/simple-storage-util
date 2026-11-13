import Combine
import Darwin
import DiskArbitration
import Foundation
import IOKit

enum StorageMedium: String, Equatable, Sendable {
    case ssd, hdd, unknown

    var description: String {
        switch self {
        case .ssd: return "SSD"
        case .hdd: return "HDD"
        case .unknown: return "種類不明"
        }
    }

    static func fromRegistryValue(_ value: String?) -> StorageMedium {
        switch value {
        case "Solid State": return .ssd
        case "Rotational": return .hdd
        default: return .unknown
        }
    }

    /// A mixed array, including a missing constituent, cannot identify a medium.
    static func combining(_ media: [StorageMedium]) -> StorageMedium {
        guard let first = media.first, first != .unknown,
              media.allSatisfy({ $0 == first }) else { return .unknown }
        return first
    }
}

/// Increasing values indicate stronger evidence for a single physical device.
enum StorageMediumEvidence: Int, Equatable, Sendable {
    case unknown, model, rotationRate, reported
}

struct StorageMediumAssessment: Equatable, Sendable {
    let medium: StorageMedium
    let evidence: StorageMediumEvidence

    static let unknown = StorageMediumAssessment(medium: .unknown, evidence: .unknown)

    /// Only device-reported characteristics are accepted here. Volume names and
    /// mount paths are user-editable and must never identify a hardware model.
    static func assess(_ characteristics: [String: Any]) -> StorageMediumAssessment {
        let reported = StorageMedium.fromRegistryValue(characteristics["Medium Type"] as? String)
        if reported != .unknown {
            return StorageMediumAssessment(medium: reported, evidence: .reported)
        }
        if let rate = characteristics["Rotation Rate"] as? NSNumber,
           CFGetTypeID(rate) != CFBooleanGetTypeID() {
            let rpm = rate.doubleValue
            // Apple documents this optional property in RPM. Accept the RPM
            // range from the SCSI Block Device Characteristics field, avoiding
            // 0 (unreported), 1 (non-rotating), and reserved/sentinel values.
            // https://www.t10.org/ftp/t10/document.07/07-203r0.pdf
            if rpm.isFinite, rpm.rounded(.towardZero) == rpm, rpm >= Double(0x0401), rpm <= Double(0xFFFE) {
                return StorageMediumAssessment(medium: .hdd, evidence: .rotationRate)
            }
        }
        let vendor = normalizedIdentifier(characteristics["Vendor Name"] as? String)
        let product = normalizedIdentifier(characteristics["Product Name"] as? String)
        // This USB bridge exposes its product family but omits Medium Type.
        // ELECOM identifies ELD-STV as an external HDD series:
        // https://www.elecom.co.jp/products/ELD-STV060UBK.html
        // Match only this exact vendor/family pair; do not generalize to ELECOM,
        // USB storage, an arbitrary "HDD" name, or a prefix of another model.
        if vendor == "ELECOM", product == "ELD-STV" {
            return StorageMediumAssessment(medium: .hdd, evidence: .model)
        }
        return .unknown
    }

    /// Registry ancestors describe the same device. Prefer explicit OS evidence
    /// anywhere in that ancestry over a model inference at a nearer node.
    static func selectingDeviceEvidence(_ assessments: [StorageMediumAssessment]) -> StorageMediumAssessment {
        guard let strongest = assessments.map(\.evidence).max(by: { $0.rawValue < $1.rawValue }),
              strongest != .unknown else { return .unknown }
        let matches = assessments.filter { $0.evidence == strongest }
        let medium = StorageMedium.combining(matches.map(\.medium))
        return medium == .unknown ? .unknown : StorageMediumAssessment(medium: medium, evidence: strongest)
    }

    /// A volume can span multiple devices. Every constituent must agree; retain
    /// the weakest evidence so one inferred HDD never appears fully OS-reported.
    static func combiningDevices(_ assessments: [StorageMediumAssessment]) -> StorageMediumAssessment {
        let medium = StorageMedium.combining(assessments.map(\.medium))
        guard medium != .unknown,
              let weakest = assessments.map(\.evidence).min(by: { $0.rawValue < $1.rawValue }),
              weakest != .unknown else { return .unknown }
        return StorageMediumAssessment(medium: medium, evidence: weakest)
    }

    private static func normalizedIdentifier(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
}

struct StorageIdentity: Equatable, Sendable {
    let deviceID: Int32?
    /// Whole physical BSD disks, not synthesized APFS containers. Empty means unknown.
    let physicalStoreIDs: Set<String>

    init(deviceID: Int32? = nil, physicalStoreIDs: Set<String> = []) {
        self.deviceID = deviceID
        self.physicalStoreIDs = physicalStoreIDs
    }
}

struct ExternalStorageProfile: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let mountURL: URL
    let medium: StorageMedium
    let mediumEvidence: StorageMediumEvidence
    /// Reported transport only; never a claimed generation or measured speed.
    let transport: String?
    let totalBytes: Int64
    let availableBytes: Int64?
    let fileSystem: String?
    let maximumFileSize: Int64?
    let deviceID: Int32?
    let physicalStoreIDs: Set<String>
    let isWritable: Bool

    init(id: String, name: String, mountURL: URL, medium: StorageMedium = .unknown,
         transport: String? = nil, totalBytes: Int64 = 0, availableBytes: Int64? = nil,
         fileSystem: String? = nil, maximumFileSize: Int64? = nil,
         deviceID: Int32? = nil, physicalStoreIDs: Set<String> = [], isWritable: Bool = true,
         mediumEvidence: StorageMediumEvidence? = nil) {
        self.id = id
        self.name = name
        self.mountURL = mountURL
        self.medium = medium
        self.mediumEvidence = medium == .unknown ? .unknown : (mediumEvidence ?? .reported)
        self.transport = transport
        self.totalBytes = max(0, totalBytes)
        self.availableBytes = availableBytes.map { max(0, $0) }
        self.fileSystem = fileSystem
        self.maximumFileSize = maximumFileSize
        self.deviceID = deviceID
        self.physicalStoreIDs = physicalStoreIDs
        self.isWritable = isWritable
    }

    var mediumDescription: String {
        mediumEvidence == .model ? "\(medium.description)（型番から推定）" : medium.description
    }
    var mediumExplanation: String? {
        switch mediumEvidence {
        case .model:
            return "機器から媒体種別を取得できないため、ELECOM ELD-STVの製品情報からHDDと推定しています。"
        case .rotationRate:
            return "機器が報告した回転数からHDDと判定しています。"
        case .reported, .unknown:
            return nil
        }
    }
    var connectionDescription: String { transport ?? "接続方式不明" }
    var identity: StorageIdentity {
        StorageIdentity(deviceID: deviceID, physicalStoreIDs: physicalStoreIDs)
    }
}

/// Optional OS values remain optional: absent external/local/writable evidence is
/// not enough to recommend a destination. Also used to test filtering without hardware.
struct ExternalVolumeFacts: Sendable {
    let isInternal: Bool?
    let isLocal: Bool?
    let isReadOnly: Bool?
    let isBrowsable: Bool?
    let isVirtual: Bool
    let isBackup: Bool

    var isEligible: Bool {
        isInternal == false && isLocal == true && isReadOnly == false
            && isBrowsable != false && !isVirtual && !isBackup
    }
}

protocol ExternalStorageProviding: Sendable {
    func readProfiles() async throws -> [ExternalStorageProfile]
}

struct SystemExternalStorageProvider: ExternalStorageProviding {
    func readProfiles() async throws -> [ExternalStorageProfile] {
        try await Task.detached(priority: .utility) { try Self.readMountedProfiles() }.value
    }

    /// Call off the main actor. The optional APFS topology query has a four-second limit.
    static func storageIdentity(at url: URL) -> StorageIdentity {
        guard url.isFileURL else { return StorageIdentity() }
        let deviceID = deviceID(at: url)
        let values = try? url.resourceValues(forKeys: [.volumeURLKey, .volumeTypeNameKey])
        let mountURL = values?.volume ?? url
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, mountURL as CFURL) else {
            return StorageIdentity(deviceID: deviceID)
        }
        let description = DADiskCopyDescription(disk) as? [String: Any] ?? [:]
        guard let kind = (description[kDADiskDescriptionVolumeKindKey as String] as? String) ?? values?.volumeTypeName else {
            return StorageIdentity(deviceID: deviceID)
        }
        let isAPFS = kind.lowercased() == "apfs"
        let topology = isAPFS ? APFSStorageTopology.read() : APFSStorageTopology()
        let stores = physicalDisks(for: disk, isAPFS: isAPFS, topology: topology, session: session)
        return StorageIdentity(deviceID: deviceID, physicalStoreIDs: Set(stores.compactMap(bsdName)))
    }

    private static func readMountedProfiles() throws -> [ExternalStorageProfile] {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeUUIDStringKey, .volumeIsInternalKey, .volumeIsLocalKey,
            .volumeIsReadOnlyKey, .volumeIsBrowsableKey, .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey, .volumeTypeNameKey, .volumeMaximumFileSizeKey
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                                              options: [.skipHiddenVolumes]),
              let session = DASessionCreate(kCFAllocatorDefault) else {
            throw ExternalStorageError.enumerationFailed
        }
        let mounted = urls.compactMap { url -> (URL, URLResourceValues, DADisk, [String: Any])? in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.volumeIsInternal == false, values.volumeIsLocal == true,
                  let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else { return nil }
            return (url, values, disk, DADiskCopyDescription(disk) as? [String: Any] ?? [:])
        }
        // One bounded topology query when external APFS volumes exist, not one
        // process per volume/file or a process for an empty destination list.
        let needsTopology = mounted.contains { _, values, _, description in
            ((description[kDADiskDescriptionVolumeKindKey as String] as? String) ?? values.volumeTypeName)?.lowercased() == "apfs"
        }
        let topology = needsTopology ? APFSStorageTopology.read() : APFSStorageTopology()
        var profiles: [ExternalStorageProfile] = []
        for (url, values, disk, description) in mounted {
            if Task.isCancelled { break }
            let kind = (description[kDADiskDescriptionVolumeKindKey as String] as? String) ?? values.volumeTypeName
            let isAPFS = kind?.lowercased() == "apfs"
            let disks = kind == nil ? [] : physicalDisks(for: disk, isAPFS: isAPFS, topology: topology, session: session)
            // APFS synthetic IOMedia ancestry is not evidence about the underlying medium.
            let hardware = disks.map { DiskHardwareFacts.read($0) }
            let assessment = StorageMediumAssessment.combiningDevices(hardware.map(\.assessment))
            let reportedProtocol = description[kDADiskDescriptionDeviceProtocolKey as String] as? String
            let isVirtual = hardware.contains(where: \.isVirtual)
                || reportedProtocol == "Virtual Interface"
            let facts = ExternalVolumeFacts(isInternal: values.volumeIsInternal, isLocal: values.volumeIsLocal,
                                            isReadOnly: values.volumeIsReadOnly, isBrowsable: values.volumeIsBrowsable,
                                            isVirtual: isVirtual,
                                            isBackup: bsdName(disk).map { topology.backupVolumes.contains($0) } ?? false)
            guard facts.isEligible else { continue }
            let transports = Set(hardware.compactMap(\.transport))
            let transport = transports.count == 1 ? transports.first : (transports.isEmpty ? reportedProtocol : nil)
            profiles.append(ExternalStorageProfile(
                id: values.volumeUUIDString ?? (bsdName(disk) ?? url.path),
                name: values.volumeName ?? url.lastPathComponent,
                mountURL: url,
                medium: assessment.medium,
                transport: transport,
                totalBytes: Int64(values.volumeTotalCapacity ?? 0),
                availableBytes: values.volumeAvailableCapacity.map(Int64.init),
                fileSystem: kind,
                maximumFileSize: values.volumeMaximumFileSize.map(Int64.init),
                deviceID: deviceID(at: url),
                physicalStoreIDs: Set(disks.compactMap(bsdName)),
                mediumEvidence: assessment.evidence))
        }
        return profiles.sorted {
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
    }

    private static func physicalDisks(for disk: DADisk, isAPFS: Bool, topology: APFSStorageTopology,
                                      session: DASession) -> [DADisk] {
        if isAPFS {
            guard let volume = bsdName(disk), let stores = topology.storesByVolume[volume], !stores.isEmpty else { return [] }
            // Resolve every constituent or report unknown instead of a partial topology.
            let disks = stores.compactMap { name -> DADisk? in
                name.withCString { DADiskCreateFromBSDName(kCFAllocatorDefault, session, $0) }
                    .flatMap { DADiskCopyWholeDisk($0) }
            }
            return disks.count == stores.count ? disks : []
        }
        guard let whole = DADiskCopyWholeDisk(disk) else { return [] }
        return [whole]
    }

    private static func bsdName(_ disk: DADisk) -> String? {
        DADiskGetBSDName(disk).map { String(cString: $0) }
    }

    private static func deviceID(at url: URL) -> Int32? {
        var metadata = stat()
        return url.path.withCString { stat($0, &metadata) } == 0 ? metadata.st_dev : nil
    }
}

enum ExternalStorageError: LocalizedError {
    case enumerationFailed
    var errorDescription: String? { "接続先を確認できませんでした。もう一度更新してください。" }
}

/// diskutil's machine-readable APFS topology is isolated so missing keys, failed
/// commands and unknown volume roles never become invented physical identities.
struct APFSStorageTopology: Sendable {
    var storesByVolume: [String: [String]] = [:]
    var backupVolumes: Set<String> = []

    init() {}

    init(plist: [String: Any]) {
        for container in plist["Containers"] as? [[String: Any]] ?? [] {
            let storeRecords = container["PhysicalStores"] as? [[String: Any]] ?? []
            let stores = storeRecords.compactMap { $0["DeviceIdentifier"] as? String }
            for volume in container["Volumes"] as? [[String: Any]] ?? [] {
                guard let name = volume["DeviceIdentifier"] as? String else { continue }
                if !stores.isEmpty && stores.count == storeRecords.count {
                    storesByVolume[name] = stores
                }
                if (volume["Roles"] as? [String] ?? []).contains(where: { $0.lowercased() == "backup" }) {
                    backupVolumes.insert(name)
                }
            }
        }
    }

    static func read() -> APFSStorageTopology {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["apfs", "list", "-plist"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return APFSStorageTopology() }
        // Read concurrently so a large plist cannot fill the pipe and block diskutil.
        let data = LockedData()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            data.store(output.fileHandleForReading.readDataToEndOfFile())
            drained.signal()
        }
        guard exited.wait(timeout: .now() + 4) == .success else {
            process.terminate()
            if exited.wait(timeout: .now() + 0.2) != .success { kill(process.processIdentifier, SIGKILL) }
            return APFSStorageTopology()
        }
        guard process.terminationStatus == 0, drained.wait(timeout: .now() + 0.2) == .success,
              let bytes = data.value, bytes.count <= 8_388_608,
              let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any] else {
            return APFSStorageTopology()
        }
        return APFSStorageTopology(plist: plist)
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    var value: Data? { lock.lock(); defer { lock.unlock() }; return data }
    func store(_ value: Data) { lock.lock(); defer { lock.unlock() }; data = value }
}

private struct DiskHardwareFacts {
    var assessment: StorageMediumAssessment = .unknown
    var transport: String?
    var isVirtual = false

    static func read(_ disk: DADisk) -> DiskHardwareFacts {
        var result = DiskHardwareFacts()
        var node = DADiskCopyIOMedia(disk)
        guard node != IO_OBJECT_NULL else { return result }
        defer { if node != IO_OBJECT_NULL { IOObjectRelease(node) } }
        var assessments: [StorageMediumAssessment] = []
        for _ in 0..<64 {
            let characteristics = IORegistryEntryCreateCFProperty(node, "Device Characteristics" as CFString,
                                                                  kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any]
            if let characteristics { assessments.append(StorageMediumAssessment.assess(characteristics)) }
            let connection = IORegistryEntryCreateCFProperty(node, "Protocol Characteristics" as CFString,
                                                             kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any]
            if result.transport == nil { result.transport = connection?["Physical Interconnect"] as? String }
            if connection?["Physical Interconnect Location"] as? String == "File"
                || connection?["Physical Interconnect"] as? String == "Virtual Interface" { result.isVirtual = true }
            // A tunneled PCIe SSD can report PCI-Express at its storage service.
            // Only a Thunderbolt ancestor counts as evidence, never the Mac's ports.
            let className = IOObjectCopyClass(node)?.takeRetainedValue() as String?
            // A USB disk connected through a Thunderbolt dock still uses USB.
            if className?.contains("Thunderbolt") == true, result.transport != "USB" {
                result.transport = "Thunderbolt"
            }
            var parent: io_registry_entry_t = IO_OBJECT_NULL
            guard IORegistryEntryGetParentEntry(node, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
            IOObjectRelease(node)
            node = parent
        }
        result.assessment = StorageMediumAssessment.selectingDeviceEvidence(assessments)
        return result
    }
}

@MainActor
final class ExternalVolumeMonitor: ObservableObject {
    @Published private(set) var profiles: [ExternalStorageProfile] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    private let provider: any ExternalStorageProviding
    private var refreshTask: Task<Void, Never>?
    private var eventRefreshTask: Task<Void, Never>?
    private var generation = UUID()
    private var observer: DiskChangeObserver?

    init(provider: any ExternalStorageProviding = SystemExternalStorageProvider(), observeChanges: Bool = true) {
        self.provider = provider
        if observeChanges {
            observer = DiskChangeObserver { [weak self] in
                Task { @MainActor [weak self] in self?.scheduleRefresh() }
            }
            refresh()
        }
    }

    func refresh() {
        eventRefreshTask?.cancel()
        eventRefreshTask = nil
        refreshTask?.cancel()
        let identifier = UUID()
        generation = identifier
        isRefreshing = true
        errorMessage = nil
        let provider = provider
        refreshTask = Task { [weak self] in
            do {
                let result = try await provider.readProfiles()
                guard let self, self.generation == identifier, !Task.isCancelled else { return }
                self.profiles = result
                self.isRefreshing = false
                self.refreshTask = nil
            } catch {
                guard let self, self.generation == identifier, !Task.isCancelled else { return }
                // A failed refresh must not keep a potentially disconnected destination usable.
                self.profiles = []
                self.errorMessage = "接続先を確認できませんでした。もう一度更新してください。"
                self.isRefreshing = false
                self.refreshTask = nil
            }
        }
    }

    private func scheduleRefresh() {
        // Disk Arbitration announces partitions individually, including existing
        // disks at registration. Coalesce the burst into one topology query.
        eventRefreshTask?.cancel()
        refreshTask?.cancel()
        generation = UUID()
        isRefreshing = true
        eventRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    func stop() {
        generation = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        eventRefreshTask?.cancel()
        eventRefreshTask = nil
        isRefreshing = false
        observer = nil
    }

    deinit {
        refreshTask?.cancel()
        eventRefreshTask?.cancel()
    }
}

private final class DiskChangeObserver {
    private let session: DASession
    private let queue = DispatchQueue(label: "StorageScope.disk-notifications")
    private let context: UnsafeMutableRawPointer

    init?(_ changed: @escaping @Sendable () -> Void) {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return nil }
        self.session = session
        context = Unmanaged.passRetained(DiskChangeHandler(changed)).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { _, context in
            guard let context else { return }
            Unmanaged<DiskChangeHandler>.fromOpaque(context).takeUnretainedValue().changed()
        }, context)
        DARegisterDiskDisappearedCallback(session, nil, { _, context in
            guard let context else { return }
            Unmanaged<DiskChangeHandler>.fromOpaque(context).takeUnretainedValue().changed()
        }, context)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, { _, _, context in
            guard let context else { return }
            Unmanaged<DiskChangeHandler>.fromOpaque(context).takeUnretainedValue().changed()
        }, context)
        DASessionSetDispatchQueue(session, queue)
    }

    deinit {
        DASessionSetDispatchQueue(session, nil)
        // Drain in-flight callbacks before releasing their context.
        queue.sync {}
        Unmanaged<DiskChangeHandler>.fromOpaque(context).release()
    }
}

private final class DiskChangeHandler: Sendable {
    let changed: @Sendable () -> Void
    init(_ changed: @escaping @Sendable () -> Void) { self.changed = changed }
}
