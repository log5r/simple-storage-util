import Foundation
import Darwin

private enum FullDiskAccessTestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw FullDiskAccessTestFailure.assertion(message) }
}

@main
struct FullDiskAccessTests {
    static func main() throws {
        let readable = FullDiskAccessProbe.Outcome.readable
        let blocked = FullDiskAccessProbe.Outcome.blocked
        let inconclusive = FullDiskAccessProbe.Outcome.inconclusive
        try expect(FullDiskAccessProbe.status(from: [readable, readable, readable]) == .granted, "All readable means granted")
        try expect(FullDiskAccessProbe.status(from: [readable, inconclusive]) == .granted, "A missing location must not hide a grant")
        try expect(FullDiskAccessProbe.status(from: [blocked, blocked, blocked]) == .notGranted, "All blocked means not granted")
        try expect(FullDiskAccessProbe.status(from: [blocked, inconclusive]) == .notGranted, "A missing location must not hide a denial")
        try expect(FullDiskAccessProbe.status(from: [readable, blocked]) == .unknown, "Mixed evidence must not claim a grant")
        try expect(FullDiskAccessProbe.status(from: [inconclusive, inconclusive]) == .unknown, "Missing locations prove nothing")
        try expect(FullDiskAccessProbe.status(from: []) == .unknown, "No evidence proves nothing")
        print("PASS status resolution from probe outcomes")

        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("FullDiskAccessTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        let file = fixture.appendingPathComponent("readable.bin")
        try Data([1]).write(to: file)
        try expect(FullDiskAccessProbe.outcome(at: file.path) == .readable, "An openable file is readable")
        try expect(FullDiskAccessProbe.outcome(at: fixture.path) == .readable, "An openable directory is readable")
        try expect(FullDiskAccessProbe.outcome(at: fixture.appendingPathComponent("missing").path) == .inconclusive,
                   "A missing path says nothing about the grant")
        if getuid() != 0 {
            guard chmod(file.path, 0) == 0 else { throw FullDiskAccessTestFailure.assertion("Cannot prepare unreadable fixture") }
            try expect(FullDiskAccessProbe.outcome(at: file.path) == .inconclusive,
                       "An ordinary file mode denial must not read as a privacy denial")
        }
        print("PASS probe classification of real paths")

        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        let paths = FullDiskAccessProbe.protectedPaths(homeDirectory: home)
        try expect(paths.contains("/Users/example/Library/Safari"), "Per-user probes must follow the given home directory")
        try expect(!paths.contains { $0.contains("/Containers/") }, "App container probes can trigger a system prompt")
        print("PASS protected path selection")

        typealias Warning = FullDiskAccessScanWarning
        try expect(Warning.shouldWarn(status: .notGranted), "A confirmed denial must warn before scanning")
        try expect(!Warning.shouldWarn(status: .granted), "An active grant must not warn")
        try expect(!Warning.shouldWarn(status: .unknown), "An unconfirmed status must not interrupt the scan")

        var asked = 0
        var suppressed = false
        func resolve(_ decision: Warning.Decision, suppress: Bool) -> Warning.Decision {
            Warning.resolve(isSuppressed: suppressed, suppress: { suppressed = true }) {
                asked += 1
                return Warning.Response(decision: decision, suppressFutureWarnings: suppress)
            }
        }
        try expect(resolve(.cancel, suppress: true) == .cancel && asked == 1 && !suppressed,
                   "Cancelling must not hide later warnings")
        try expect(resolve(.openSettings, suppress: true) == .openSettings && asked == 2 && !suppressed,
                   "Opening Settings must not hide later warnings")
        try expect(resolve(.scanAnyway, suppress: false) == .scanAnyway && asked == 3 && !suppressed,
                   "Scanning without the checkbox must keep warning")
        try expect(resolve(.scanAnyway, suppress: true) == .scanAnyway && asked == 4 && suppressed,
                   "Scanning with the checkbox must remember the choice")
        try expect(resolve(.cancel, suppress: false) == .scanAnyway && asked == 4,
                   "A suppressed warning must scan without asking")
        print("PASS scan warning decision and suppression")
        print("All full disk access tests passed.")
    }
}
