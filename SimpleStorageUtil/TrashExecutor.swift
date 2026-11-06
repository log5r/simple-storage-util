import Foundation

struct TrashRecycleResult: Sendable {
    let trashURL: URL?
    let message: String?
    let restoreRecord: RestoreRecord?

    init(trashURL: URL?, message: String?, restoreRecord: RestoreRecord? = nil) {
        self.trashURL = trashURL
        self.message = message
        self.restoreRecord = restoreRecord
    }
}

/// Run on a worker task. Validate after the worker starts, then invoke the
/// synchronous Trash API without handing an unchecked pathname to Finder's queue.
/// This narrows the race window; the filesystem check and move are not atomic.
enum TrashExecutor {
    static func execute(_ item: TrashPlanItem, scanRoot: URL, homeDirectory: URL) -> TrashRecycleResult {
        execute(item, scanRoot: scanRoot, homeDirectory: homeDirectory) { url in
            var destination: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
            return destination as URL?
        }
    }

    /// The operation is synchronous so there is no application-level suspension
    /// between validation and moving this item. Tests inject a private fixture move.
    static func execute(_ item: TrashPlanItem, scanRoot: URL, homeDirectory: URL,
                        operation: (URL) throws -> URL?) -> TrashRecycleResult {
        if let reason = TrashSafety.validate(item, scanRoot: scanRoot, homeDirectory: homeDirectory) {
            return TrashRecycleResult(trashURL: nil, message: reason)
        }
        do {
            let destination = try operation(item.entry.url)
            guard let destination else {
                return TrashRecycleResult(trashURL: nil, message: "ゴミ箱への移動先を確認できませんでした。Finderで状態を確認してください。")
            }
            do {
                let record = try RestoreSafety.makeRecord(item: item, trashURL: destination)
                return TrashRecycleResult(trashURL: destination, message: nil, restoreRecord: record)
            } catch {
                return TrashRecycleResult(trashURL: destination, message: error.localizedDescription)
            }
        } catch {
            return TrashRecycleResult(trashURL: nil, message: error.localizedDescription)
        }
    }
}
