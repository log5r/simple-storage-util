import Foundation
import Darwin
import AppKit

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

/// Warns before a scan that would silently skip protected locations.
/// Only a confirmed denial warns: an unknown status cannot justify interrupting the user.
enum FullDiskAccessScanWarning {
    enum Decision: Equatable, Sendable {
        case scanAnyway
        case openSettings
        case cancel
    }

    struct Response: Equatable, Sendable {
        var decision: Decision
        var suppressFutureWarnings: Bool
    }

    static let suppressionDefaultsKey = "SuppressFullDiskAccessScanWarning"

    static func shouldWarn(status: FullDiskAccessStatus) -> Bool {
        status == .notGranted
    }

    /// Suppression is remembered only when the user chose to scan without the grant,
    /// so cancelling or opening Settings never hides the warning for later scans.
    static func resolve(isSuppressed: Bool, suppress: () -> Void, ask: () -> Response) -> Decision {
        guard !isSuppressed else { return .scanAnyway }
        let response = ask()
        if response.decision == .scanAnyway && response.suppressFutureWarnings { suppress() }
        return response.decision
    }

    @MainActor
    static func confirm(defaults: UserDefaults = .standard) -> Decision {
        resolve(isSuppressed: defaults.bool(forKey: suppressionDefaultsKey),
                suppress: { defaults.set(true, forKey: suppressionDefaultsKey) },
                ask: presentAlert)
    }

    @MainActor
    private static func presentAlert() -> Response {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "フルディスクアクセスが許可されていません"
        alert.informativeText = "このままスキャンすると、Libraryや他のアプリのデータなど保護された場所を読み取れず、結果に含まれない場合があります。\n\nすべての項目を解析するには、システム設定の「プライバシーとセキュリティ」→「フルディスクアクセス」でStorageScopeを許可してください。"
        alert.addButton(withTitle: "このままスキャン")
        alert.addButton(withTitle: "システム設定を開く")
        let cancel = alert.addButton(withTitle: "キャンセル")
        cancel.keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "今後このメッセージを表示しない"
        let decision: Decision
        switch alert.runModal() {
        case .alertFirstButtonReturn: decision = .scanAnyway
        case .alertSecondButtonReturn: decision = .openSettings
        default: decision = .cancel
        }
        return Response(decision: decision, suppressFutureWarnings: alert.suppressionButton?.state == .on)
    }
}
