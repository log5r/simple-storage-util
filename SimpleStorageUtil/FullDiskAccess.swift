import Foundation
import Darwin

enum FullDiskAccessStatus: Equatable, Sendable {
    case granted
    case notGranted
    /// The probes disagreed or found nothing usable, so no claim can be made.
    case unknown

    var title: String {
        switch self {
        case .granted: return "有効"
        case .notGranted: return "未許可"
        case .unknown: return "確認できません"
        }
    }

    var symbol: String {
        switch self {
        case .granted: return "checkmark.shield"
        case .notGranted: return "xmark.shield"
        case .unknown: return "shield"
        }
    }
}

/// macOS has no public API for this grant, so the check opens files that only
/// Full Disk Access unlocks. Opening them never shows a system prompt.
enum FullDiskAccessProbe {
    enum Outcome: Equatable, Sendable {
        case readable
        /// EPERM is how privacy controls refuse. EACCES is an ordinary file mode.
        case blocked
        case inconclusive
    }

    static func protectedPaths(homeDirectory: URL) -> [String] {
        [
            "/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Preferences/com.apple.TimeMachine.plist",
            homeDirectory.appendingPathComponent("Library/Safari", isDirectory: true).path
        ]
    }

    static func outcome(at path: String) -> Outcome {
        let descriptor = open(path, O_RDONLY)
        if descriptor >= 0 {
            close(descriptor)
            return .readable
        }
        return errno == EPERM ? .blocked : .inconclusive
    }

    /// A wrong "granted" hides guidance the user needs, so mixed results stay unknown.
    static func status(from outcomes: [Outcome]) -> FullDiskAccessStatus {
        switch (outcomes.contains(.readable), outcomes.contains(.blocked)) {
        case (true, false): return .granted
        case (false, true): return .notGranted
        default: return .unknown
        }
    }

    static func check(homeDirectory: URL) -> FullDiskAccessStatus {
        status(from: protectedPaths(homeDirectory: homeDirectory).map(outcome(at:)))
    }
}
