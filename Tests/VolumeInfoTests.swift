import Foundation

private enum VolumeInfoTestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw VolumeInfoTestFailure.assertion(message) }
}

@main
struct VolumeInfoTests {
    static func main() throws {
        let partial = VolumeInfo(name: "Startup", totalBytes: 1_000, availableBytes: 250)
        try expect(partial.usedBytes == 750, "Used capacity must exclude available capacity")
        try expect(partial.availableFraction == 0.25, "The gauge must represent free, rather than used, space")
        let full = VolumeInfo(name: "Full", totalBytes: 1_000, availableBytes: 0)
        try expect(full.usedBytes == 1_000 && full.availableFraction == 0, "A full volume has no free space")
        let empty = VolumeInfo(name: "Empty", totalBytes: 1_000, availableBytes: 1_000)
        try expect(empty.usedBytes == 0 && empty.availableFraction == 1, "An empty volume is entirely available")
        print("PASS available capacity, used capacity, and gauge fraction")

        for total in [Int64.min, -1, 0] {
            let invalid = VolumeInfo(name: "Invalid", totalBytes: total, availableBytes: 100)
            try expect(invalid.totalBytes == 0 && invalid.availableBytes == 0 && invalid.usedBytes == 0,
                       "Nonpositive totals must not produce negative or overflowing capacities")
            try expect(invalid.availableFraction == 0 && invalid.availableFraction.isFinite,
                       "A missing total must not divide by zero")
        }
        let negativeFree = VolumeInfo(name: "Invalid free", totalBytes: 100, availableBytes: Int64.min)
        try expect(negativeFree.availableBytes == 0 && negativeFree.usedBytes == 100,
                   "Negative available capacity must be bounded at zero")
        let excessFree = VolumeInfo(name: "Excess free", totalBytes: 100, availableBytes: Int64.max)
        try expect(excessFree.availableBytes == 100 && excessFree.availableFraction == 1,
                   "Available capacity must never exceed total capacity")
        let maximum = VolumeInfo(name: "Maximum", totalBytes: Int64.max, availableBytes: Int64.max)
        try expect(maximum.usedBytes == 0 && maximum.availableFraction == 1,
                   "Large capacities must not overflow")
        print("PASS bounded capacity and finite gauge values")

        var requestedPaths: [String] = []
        let startup = VolumeInfo.readStartupDisk { url in
            requestedPaths.append(url.path)
            return partial
        }
        try expect(startup == partial && requestedPaths == ["/System/Volumes/Data"],
                   "A valid startup data volume must be preferred without querying a second volume")
        requestedPaths = []
        let fallback = VolumeInfo.readStartupDisk { url in
            requestedPaths.append(url.path)
            return url.path == "/" ? empty : nil
        }
        try expect(fallback == empty && requestedPaths == ["/System/Volumes/Data", "/"],
                   "Only an unavailable data volume should use the startup root fallback")
        requestedPaths = []
        let unavailable = VolumeInfo.readStartupDisk { url in
            requestedPaths.append(url.path)
            return nil
        }
        try expect(unavailable == nil && requestedPaths.count == 2,
                   "Failed reads must remain unavailable instead of inventing free space")
        print("PASS startup volume selection, fallback, and read failures")

        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("VolumeInfoTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        guard let actual = VolumeInfo.read(at: fixture) else {
            throw VolumeInfoTestFailure.assertion("Cannot read the capacity of a real local volume")
        }
        try expect(actual.totalBytes > 0 && actual.availableBytes >= 0 && actual.availableBytes <= actual.totalBytes,
                   "Filesystem capacity must be valid")
        try expect(actual.usedBytes + actual.availableBytes == actual.totalBytes,
                   "Used and available capacity must account for the total")
        try expect((0...1).contains(actual.availableFraction), "A real volume must produce a valid gauge value")
        try expect(!actual.name.isEmpty, "A real volume must have a display name")
        try expect(VolumeInfo.read(at: fixture.appendingPathComponent("missing")) == nil,
                   "Missing paths must report unavailable capacity")
        try expect(VolumeInfo.read(at: URL(string: "https://example.invalid/disk")!) == nil,
                   "Capacity reads must remain local")
        let unreadablePolicy = LocalFileAccess(getPolicy: { -1 }, setPolicy: { _ in
            fatalError("A failed policy read must not change the thread policy")
        })
        try expect(VolumeInfo.read(at: fixture, access: unreadablePolicy) == nil,
                   "Capacity reads must stop when download protection cannot be inspected")
        let unsettablePolicy = LocalFileAccess(getPolicy: { 0 }, setPolicy: { _ in -1 })
        try expect(VolumeInfo.read(at: fixture, access: unsettablePolicy) == nil,
                   "Capacity reads must stop when download protection cannot be enabled")
        guard let actualStartup = VolumeInfo.readStartupDisk() else {
            throw VolumeInfoTestFailure.assertion("Cannot read the startup volume capacity")
        }
        try expect(actualStartup.totalBytes > 0, "The startup disk must provide real capacity")
        print("PASS real filesystem capacity, unavailable paths, and download-protection failures")
        print("All volume info tests passed.")
    }
}
