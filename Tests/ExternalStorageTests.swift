import Foundation

private enum ExternalStorageTestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw ExternalStorageTestFailure.assertion(message) }
}

private actor DeferredStorageProvider: ExternalStorageProviding {
    private var requests: [Int: CheckedContinuation<[ExternalStorageProfile], Error>] = [:]
    private var requestCount = 0
    private var listeners: [(Int, CheckedContinuation<Void, Never>)] = []

    func readProfiles() async throws -> [ExternalStorageProfile] {
        try await withCheckedThrowingContinuation { continuation in
            requestCount += 1
            requests[requestCount] = continuation
            let ready = listeners.filter { $0.0 <= requestCount }
            listeners.removeAll { $0.0 <= requestCount }
            ready.forEach { $0.1.resume() }
        }
    }

    func waitForRequest(_ number: Int) async {
        if requestCount >= number { return }
        await withCheckedContinuation { listeners.append((number, $0)) }
    }

    func complete(_ request: Int, profiles: [ExternalStorageProfile]) {
        requests.removeValue(forKey: request)?.resume(returning: profiles)
    }

    func fail(_ request: Int) {
        requests.removeValue(forKey: request)?.resume(throwing: ExternalStorageError.enumerationFailed)
    }
}

@main
struct ExternalStorageTests {
    static func main() async throws {
        try testMediaEvidence()
        try testDeviceCharacteristicsAssessment()
        try testDestinationEligibility()
        try testPhysicalTopology()
        try testProfiles()
        try await testMonitorGenerations()
        print("All external storage tests passed.")
    }

    private static func testMediaEvidence() throws {
        try expect(StorageMedium.fromRegistryValue("Solid State") == .ssd, "Explicit solid state evidence identifies SSD")
        try expect(StorageMedium.fromRegistryValue("Rotational") == .hdd, "Explicit rotational evidence identifies HDD")
        for value in [nil, "", "NVMe", "USB", "unexpected"] as [String?] {
            try expect(StorageMedium.fromRegistryValue(value) == .unknown,
                       "Missing or unrelated properties must not identify HDD or SSD")
        }
        try expect(StorageMedium.combining([.ssd, .ssd]) == .ssd, "Matching constituent media may identify SSD")
        try expect(StorageMedium.combining([.hdd, .hdd]) == .hdd, "Matching constituent media may identify HDD")
        for media: [StorageMedium] in [[], [.ssd, .hdd], [.ssd, .unknown], [.unknown]] {
            try expect(StorageMedium.combining(media) == .unknown,
                       "Mixed, missing and unknown constituents must remain unknown")
        }
        print("PASS positive medium evidence and mixed/unknown media")
    }

    private static func testDeviceCharacteristicsAssessment() throws {
        let elecom = StorageMediumAssessment.assess([
            "Vendor Name": "ELECOM", "Product Name": "ELD-STV", "Product Revision Level": "0"
        ])
        try expect(elecom == StorageMediumAssessment(medium: .hdd, evidence: .model),
                   "The exact documented ELECOM product family should infer HDD when the bridge omits medium information")
        try expect(StorageMediumAssessment.assess(["Vendor Name": " elecom\n", "Product Name": " eld-stv "]) == elecom,
                   "Only case and surrounding whitespace should be normalized")
        let unrelated: [[String: Any]] = [
            [:], ["Vendor Name": "ELECOM"], ["Product Name": "ELD-STV"],
            ["Vendor Name": "OTHER", "Product Name": "ELD-STV"],
            ["Vendor Name": "ELECOM", "Product Name": "ELD-STV2"],
            ["Vendor Name": "ELECOM", "Product Name": "USB HDD"],
            ["Vendor Name": "ELECOM", "Product Name": "USB SSD"],
            ["Vendor Name": "ELECOM", "Product Name": "ELD-STV Backup"],
            ["Volume Name": "ELECOM ELD-STV", "Protocol": "USB"],
            ["Vendor Name": 123, "Product Name": true]
        ]
        for value in unrelated {
            try expect(StorageMediumAssessment.assess(value) == .unknown,
                       "Missing vendor/model, generic names and model prefixes must remain unknown")
        }
        let explicitSSD = StorageMediumAssessment.assess([
            "Medium Type": "Solid State", "Rotation Rate": 7200,
            "Vendor Name": "ELECOM", "Product Name": "ELD-STV"
        ])
        let explicitHDD = StorageMediumAssessment.assess(["Medium Type": "Rotational"])
        try expect(explicitSSD == StorageMediumAssessment(medium: .ssd, evidence: .reported),
                   "Explicit OS SSD evidence must override an HDD model match and conflicting rotation metadata")
        try expect(explicitHDD == StorageMediumAssessment(medium: .hdd, evidence: .reported),
                   "Explicit rotational evidence must remain OS-reported")
        for rpm in [3600, 5400, 7200, 10000, 15000] {
            try expect(StorageMediumAssessment.assess(["Rotation Rate": rpm])
                       == StorageMediumAssessment(medium: .hdd, evidence: .rotationRate),
                       "A valid conventional rotation rate identifies rotational storage")
        }
        let invalidRates: [Any] = [0, 1, 2, 1024, -1, 65535, 65536, 5400.5, "7200", true,
                                   Double.nan, Double.infinity, Double.greatestFiniteMagnitude, UInt64.max]
        for rpm in invalidRates {
            try expect(StorageMediumAssessment.assess(["Rotation Rate": rpm]) == .unknown,
                       "Missing, reserved, invalid, nonnumeric and overflowing rates must not identify a medium")
        }
        try expect(StorageMediumAssessment.selectingDeviceEvidence([elecom, explicitSSD]) == explicitSSD,
                   "A near registry model match must not mask explicit SSD evidence in a later ancestor")
        try expect(StorageMediumAssessment.selectingDeviceEvidence([explicitSSD, elecom]) == explicitSSD,
                   "Evidence precedence must not depend on registry traversal order")
        try expect(StorageMediumAssessment.selectingDeviceEvidence([explicitSSD, explicitHDD]) == .unknown,
                   "Conflicting explicit media for the same device must remain unknown")
        try expect(StorageMediumAssessment.combiningDevices([elecom, explicitHDD]) == elecom,
                   "A shared volume must retain model-inferred provenance if any constituent is inferred")
        for devices in [[], [elecom, .unknown], [elecom, explicitSSD]] {
            try expect(StorageMediumAssessment.combiningDevices(devices) == .unknown,
                       "Empty, partly unknown and mixed media must not become a confidently inferred HDD")
        }
        print("PASS exact model inference, OS precedence, rotation evidence, and combined provenance")
    }

    private static func testDestinationEligibility() throws {
        func facts(internalDisk: Bool? = false, local: Bool? = true, readOnly: Bool? = false,
                   browsable: Bool? = true, virtual: Bool = false, backup: Bool = false) -> ExternalVolumeFacts {
            ExternalVolumeFacts(isInternal: internalDisk, isLocal: local, isReadOnly: readOnly,
                                isBrowsable: browsable, isVirtual: virtual, isBackup: backup)
        }
        try expect(facts().isEligible, "Writable external local volumes should be eligible")
        for rejected in [facts(internalDisk: true), facts(internalDisk: nil), facts(local: false), facts(local: nil),
                         facts(readOnly: true), facts(readOnly: nil), facts(browsable: false),
                         facts(virtual: true), facts(backup: true)] {
            try expect(!rejected.isEligible, "Internal, unknown, read-only, network, hidden, image and backup destinations must be excluded")
        }
        print("PASS external/local/writable evidence and excluded destinations")
    }

    private static func testPhysicalTopology() throws {
        let topology = APFSStorageTopology(plist: ["Containers": [
            ["ContainerReference": "disk7", "PhysicalStores": [["DeviceIdentifier": "disk6s2"]],
             "Volumes": [["DeviceIdentifier": "disk7s1", "Roles": ["Data"]],
                         ["DeviceIdentifier": "disk7s2", "Roles": ["Backup"]]]],
            ["ContainerReference": "disk9", "PhysicalStores": [["DeviceIdentifier": "disk8s2"],
                                                                ["DeviceIdentifier": "disk10s2"]],
             "Volumes": [["DeviceIdentifier": "disk9s1", "Roles": []]]]
        ]])
        try expect(topology.storesByVolume["disk7s1"] == ["disk6s2"], "A volume must map through its APFS physical store")
        try expect(topology.storesByVolume["disk7s2"] == ["disk6s2"], "Sibling volumes must share a physical store")
        try expect(topology.storesByVolume["disk9s1"] == ["disk8s2", "disk10s2"], "All physical stores must be preserved")
        try expect(topology.storesByVolume["disk7"] == nil, "A synthesized container must not be invented as a physical disk")
        try expect(topology.backupVolumes == ["disk7s2"], "The APFS Backup role excludes Time Machine volumes")

        let partial = APFSStorageTopology(plist: ["Containers": [
            ["PhysicalStores": [["DeviceIdentifier": "disk2s2"], ["MissingIdentifier": "disk3s2"]],
             "Volumes": [["DeviceIdentifier": "disk4s1", "Roles": ["Backup"]]]]
        ]])
        try expect(partial.storesByVolume.isEmpty, "An incomplete topology must not claim a partial identity")
        try expect(partial.backupVolumes.contains("disk4s1"), "A known backup role remains known even without topology")
        try expect(APFSStorageTopology(plist: [:]).storesByVolume.isEmpty, "Unavailable topology remains unknown")
        try expect(APFSStorageTopology(plist: ["Containers": "invalid"]).storesByVolume.isEmpty,
                   "Unexpected plist fields must not crash or fabricate an identity")
        print("PASS APFS physical stores, shared containers, backup roles, and malformed topology")
    }

    private static func testProfiles() throws {
        let unknown = ExternalStorageProfile(id: "unknown", name: "External", mountURL: URL(fileURLWithPath: "/Volumes/External"))
        try expect(unknown.medium == .unknown && unknown.availableBytes == nil, "Unavailable medium and capacity must stay unknown")
        try expect(unknown.mediumDescription == "種類不明" && unknown.connectionDescription == "接続方式不明",
                   "Unknown device evidence must be visible in the UI")
        try expect(unknown.mediumEvidence == .unknown && unknown.mediumExplanation == nil,
                   "An unknown profile must not claim a model-based explanation")
        try expect(unknown.identity == StorageIdentity(), "Missing topology must not become a shared physical ID")
        let ssd = ExternalStorageProfile(id: "ssd", name: "SSD", mountURL: URL(fileURLWithPath: "/Volumes/SSD"),
                                         medium: .ssd, transport: "USB", totalBytes: -1, availableBytes: -2,
                                         deviceID: 8, physicalStoreIDs: ["disk8"])
        try expect(ssd.totalBytes == 0 && ssd.availableBytes == 0, "Negative capacities must not be offered as free space")
        try expect(ssd.connectionDescription == "USB", "Reported transport must not invent a USB or Thunderbolt generation")
        try expect(ssd.mediumDescription == "SSD" && ssd.mediumEvidence == .reported && ssd.mediumExplanation == nil,
                   "Ordinary detected SSD presentation must remain unchanged")
        try expect(ssd.identity == StorageIdentity(deviceID: 8, physicalStoreIDs: ["disk8"]), "Source overlap checks need the same identity model")
        let inferred = ExternalStorageProfile(id: "elecom", name: "Any user-editable name",
                                               mountURL: URL(fileURLWithPath: "/Volumes/External"), medium: .hdd,
                                               mediumEvidence: .model)
        try expect(inferred.mediumDescription == "HDD（型番から推定）",
                   "An inferred model must not be presented as OS-reported medium information")
        try expect(inferred.mediumExplanation?.contains("ELECOM ELD-STV") == true,
                   "The UI must be able to explain the exact model evidence")
        print("PASS profile unknowns, capacity bounds, and stable identity")
    }

    @MainActor
    private static func testMonitorGenerations() async throws {
        let provider = DeferredStorageProvider()
        let monitor = ExternalVolumeMonitor(provider: provider, observeChanges: false)
        defer { monitor.stop() }
        let first = ExternalStorageProfile(id: "first", name: "First", mountURL: URL(fileURLWithPath: "/Volumes/First"))
        let second = ExternalStorageProfile(id: "second", name: "Second", mountURL: URL(fileURLWithPath: "/Volumes/Second"))

        monitor.refresh()
        await provider.waitForRequest(1)
        try expect(monitor.isRefreshing, "The UI must know when destination evidence is refreshing")
        await provider.complete(1, profiles: [first])
        try await waitUntil { !monitor.isRefreshing }
        try expect(monitor.profiles == [first], "Successful discovery must publish connected destinations")

        monitor.refresh()
        await provider.waitForRequest(2)
        monitor.refresh()
        await provider.waitForRequest(3)
        await provider.complete(3, profiles: [second])
        try await waitUntil { !monitor.isRefreshing }
        await provider.complete(2, profiles: [first])
        // The old provider deliberately ignores cancellation. Generation checks must still win.
        try await Task.sleep(for: .milliseconds(20))
        try expect(monitor.profiles == [second], "A late refresh must never restore an unplugged or superseded destination")

        monitor.refresh()
        await provider.waitForRequest(4)
        await provider.complete(4, profiles: [])
        try await waitUntil { !monitor.isRefreshing }
        try expect(monitor.profiles.isEmpty && monitor.errorMessage == nil, "Disconnecting every drive is a normal empty state")

        monitor.refresh()
        await provider.waitForRequest(5)
        await provider.complete(5, profiles: [second])
        try await waitUntil { !monitor.isRefreshing }
        monitor.refresh()
        await provider.waitForRequest(6)
        await provider.fail(6)
        try await waitUntil { !monitor.isRefreshing }
        try expect(monitor.profiles.isEmpty && monitor.errorMessage != nil,
                   "Discovery failure must clear stale destinations and report an error")

        monitor.refresh()
        await provider.waitForRequest(7)
        monitor.stop()
        await provider.complete(7, profiles: [first])
        try await Task.sleep(for: .milliseconds(20))
        try expect(monitor.profiles.isEmpty && !monitor.isRefreshing, "Stopped discovery must discard in-flight results")
        print("PASS monitor refresh, disconnect, superseded results, failure, and stop")
    }

    @MainActor
    private static func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw ExternalStorageTestFailure.assertion("Timed out awaiting a monitor update")
    }
}
