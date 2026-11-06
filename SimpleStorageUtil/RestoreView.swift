import SwiftUI

private extension RestoreOutcome {
    // A failed restore is both an outcome and a pending record. SwiftUI's List
    // must not reuse the pending checkbox row for the result with the same UUID.
    var resultRowID: String { "restore-result-\(id.uuidString)" }
}

/// Selection and review stay within one sheet, so a restore never races a
/// dismissal followed by a second confirmation presentation.
struct RestoreHistoryView: View {
    @ObservedObject var store: StorageStore
    @State private var selectedIDs = Set<UUID>()
    @State private var reviewedRecords: [RestoreRecord] = []
    @State private var acknowledged = false

    private var isReviewing: Bool { !reviewedRecords.isEmpty }
    private var isBusy: Bool { store.isRestoring || store.isTrashing || store.isScanning }
    private var historyIDs: [UUID] { store.restoreRecords.map(\.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(isReviewing ? "復元するファイルを確認" : "移動したファイルを復元", systemImage: "arrow.uturn.backward")
                .font(.title2).accessibilityAddTraits(.isHeader)
            Text("記録した元の場所へ戻します。同名のファイルやフォルダがある場合は上書きせず、その項目の復元を中止します。")
                .foregroundStyle(.secondary)
            if let message = store.restoreHistoryError {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if isReviewing {
                reviewContent
            } else {
                historyContent
            }
            if store.isRestoring {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("復元中… \(store.restoreProgress.formatted()) 件処理済み")
                }
            } else if store.isScanning {
                Text("スキャン完了後に復元できます。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if isReviewing {
                reviewActions
            } else {
                historyActions
            }
        }
        .padding(24)
        .frame(width: 800, height: 680)
        .onAppear {
            selectedIDs.removeAll()
            reviewedRecords = []
            acknowledged = false
        }
        .onChange(of: historyIDs) { _, identifiers in
            selectedIDs.formIntersection(Set(identifiers))
            // A review is immutable. If another window restores its records,
            // return to selection instead of silently changing the review list.
            if reviewedRecords.contains(where: { !identifiers.contains($0.id) }) {
                reviewedRecords = []
                acknowledged = false
            }
        }
    }

    private var historyContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("復元待ち \(store.restoreRecords.count.formatted()) 件 · チェック済み \(selectedIDs.count.formatted()) 件")
                .font(.headline).monospacedDigit()
            List {
                if !store.restoreOutcomes.isEmpty {
                    Section("直前の復元結果") {
                        ForEach(store.restoreOutcomes, id: \.resultRowID) { outcome in
                            VStack(alignment: .leading, spacing: 4) {
                                Label(outcome.originalURL.lastPathComponent,
                                      systemImage: outcome.succeeded ? "checkmark.circle" : "exclamationmark.circle")
                                    .font(.headline)
                                Text(outcome.originalURL.path)
                                    .font(.caption.monospaced()).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(outcome.message).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                Section("復元するファイルをチェック") {
                    ForEach(store.restoreRecords) { record in
                        HStack(alignment: .top, spacing: 10) {
                            Toggle("\(record.originalURL.lastPathComponent)を復元対象にする", isOn: Binding(
                                get: { selectedIDs.contains(record.id) },
                                set: { value in
                                    if value { selectedIDs.insert(record.id) }
                                    else { selectedIDs.remove(record.id) }
                                }
                            ))
                            .toggleStyle(.checkbox).labelsHidden().disabled(isBusy)
                            recordDetails(record)
                        }
                        .padding(.vertical, 6)
                    }
                    if store.restoreRecords.isEmpty {
                        Text("復元待ちの記録はありません。このアプリが記録した移動だけを表示します。")
                            .foregroundStyle(.secondary).padding(.vertical, 12)
                    }
                }
            }
            Text("復元できた項目は一覧から外れます。失敗した項目は理由を確認して再試行できます。ファイルや保存場所の変更を検出した場合は移動しません。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var reviewContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(reviewedRecords.count.formatted()) 件を元の場所へ復元")
                .font(.headline)
            List(reviewedRecords) { record in
                recordDetails(record).padding(.vertical, 6)
            }
            Text("元のフォルダがなくなった場合や別のフォルダに置き換わった場合は復元しません。フォルダの自動作成や、別名での保存は行いません。")
                .font(.callout).foregroundStyle(.secondary)
            Toggle("対象のファイルと復元先を確認しました", isOn: $acknowledged)
                .toggleStyle(.checkbox).disabled(isBusy)
        }
    }

    private func recordDetails(_ record: RestoreRecord) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(record.originalURL.lastPathComponent).font(.headline)
            Text("元の場所: \(record.originalURL.path)")
                .font(.callout.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text("ゴミ箱内: \(record.trashURL.path)")
                .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text("移動日時: \(record.trashedAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption).foregroundStyle(.secondary)
            if let notice = RestoreExecutor.notice(record) {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var historyActions: some View {
        HStack {
            Button("閉じる") { store.showRestoreHistory = false }
                .keyboardShortcut(.cancelAction).disabled(store.isRestoring)
            Button("ゴミ箱を開く") { store.openTrash() }
            Spacer()
            Button("復元するファイルを確認…") {
                reviewedRecords = store.restoreRecords.filter { selectedIDs.contains($0.id) }
                acknowledged = false
            }
            .buttonStyle(.borderedProminent)
            .disabled(selectedIDs.isEmpty || isBusy)
        }
        .buttonStyle(.bordered)
    }

    private var reviewActions: some View {
        HStack {
            Button("キャンセル") {
                reviewedRecords = []
                acknowledged = false
            }
            .keyboardShortcut(.cancelAction).disabled(store.isRestoring)
            Spacer()
            Button("\(reviewedRecords.count.formatted()) 件を元の場所へ復元") {
                let identifiers = reviewedRecords.map(\.id)
                store.restore(recordIDs: identifiers, acknowledged: acknowledged)
                reviewedRecords = []
                selectedIDs.removeAll()
                acknowledged = false
            }
            .buttonStyle(.borderedProminent)
            .disabled(!acknowledged || isBusy)
        }
        .buttonStyle(.bordered)
    }
}
