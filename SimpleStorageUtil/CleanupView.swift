import SwiftUI

struct CleanupView: View {
    @ObservedObject var store: StorageStore

    private var isBusy: Bool {
        store.isScanning || store.isEvaluatingCleanup || store.isTrashing || store.isRestoring || store.pendingTrashPlan != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("候補を探す基準") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 16) {
                        Picker("長期間利用の記録がない", selection: $store.cleanupSettings.unusedDays) {
                            Text("90日以上").tag(90)
                            Text("180日以上").tag(180)
                            Text("365日以上").tag(365)
                        }
                        Picker("大きいファイル", selection: $store.cleanupSettings.minimumBytes) {
                            Text("100 MiB以上").tag(Int64(104_857_600))
                            Text("1 GiB以上").tag(Int64(1_073_741_824))
                            Text("5 GiB以上").tag(Int64(5_368_709_120))
                        }
                    }
                    Picker("候補の種類", selection: $store.cleanupFilter) {
                        ForEach(CleanupFilter.allCases) { filter in
                            Text(filter.title).tag(filter)
                        }
                    }
                    Text("アクセス・更新・作成がすべて指定日数より前のファイルを、古い候補として表示します。日時が不明なものは古いと判定しません。サイズの条件は独立して適用します。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("条件・検索・画面を変えるとチェックは解除されます。保護された項目はFinderで確認してください。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(6)
            }
            .disabled(isBusy)

            HStack {
                Text("\(store.matchingCleanupCount.formatted()) 件の候補").font(.headline)
                Spacer()
                Text("チェック済み \(store.selectedCleanupIDs.count.formatted()) 件 · \(spaceString(store.selectedCleanupBytes))")
                    .monospacedDigit()
            }
            if store.matchingCleanupCount > store.visibleCleanupEntries.count {
                Text("サイズの大きい順に \(store.visibleCleanupEntries.count.formatted()) 件を表示しています。ほかの候補は検索や候補の種類で絞り込むと確認できます。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.isEvaluatingCleanup {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("整理候補を確認しています…").foregroundStyle(.secondary)
                }
            }

            CleanupTable(store: store).frame(height: 440)

            HStack(spacing: 12) {
                Button("チェックを解除") { store.clearCleanupSelection() }
                    .disabled(store.selectedCleanupIDs.isEmpty || isBusy)
                Spacer()
                Button { store.prepareCleanupTrash() } label: {
                    Label("チェックしたファイルを確認…", systemImage: "trash")
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.selectedCleanupIDs.isEmpty || isBusy)
            }
            Text("ファイルの内容を確認してからチェックしてください。キャッシュ・ログを整理する際は関連するアプリを終了してください。表示容量は解放できる容量の保証ではありません。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct CleanupTable: View {
    @ObservedObject var store: StorageStore

    var body: some View {
        Table(store.visibleCleanupEntries, selection: $store.selectedEntryID) {
            TableColumn("選択") { entry in
                Toggle("\(entry.name)を整理対象にする", isOn: Binding(
                    get: { store.selectedCleanupIDs.contains(entry.id) },
                    set: { _ in store.toggleCleanupSelection(entry) }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(store.isScanning || store.isEvaluatingCleanup || store.isTrashing || store.isRestoring
                          || store.pendingTrashPlan != nil || store.cleanupDisplayRestriction(entry) != nil)
                .help(store.cleanupDisplayRestriction(entry) ?? "このファイルを整理対象にする")
            }.width(44)
            TableColumn("ファイル") { entry in
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.name).lineLimit(1)
                    Text(entry.url.path).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle)
                    if let reason = store.cleanupDisplayRestriction(entry) {
                        Label(reason, systemImage: "lock.shield")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .padding(.vertical, 5)
                .help(entry.url.path)
            }.width(min: 180, ideal: 240)
            TableColumn("候補の理由") { entry in
                Text(store.cleanupAssessment(for: entry)?.reasons.joined(separator: "\n") ?? "—")
                    .font(.callout).lineLimit(4)
            }.width(min: 150, ideal: 190)
            TableColumn("ディスク上 ↓") { entry in
                Text(spaceString(entry.allocatedSize)).monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }.width(min: 85, ideal: 100, max: 120)
            TableColumn("アクセス / 更新") { entry in
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.accessedAt.map { $0.formatted(.dateTime.year().month().day()) } ?? "アクセス不明")
                    Text(entry.modifiedAt.map { $0.formatted(.dateTime.year().month().day()) } ?? "更新不明")
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
            }.width(min: 110, ideal: 125, max: 140)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let entry = store.visibleCleanupEntries.first(where: { $0.id == id }) {
                Button("Finderで表示") { store.reveal(entry) }
                Button("パスをコピー") { store.copyPath(entry) }
            }
        } primaryAction: { ids in
            if let id = ids.first { store.selectedEntryID = id }
        }
        .overlay {
            if store.visibleCleanupEntries.isEmpty {
                ContentUnavailableView("条件に一致する候補はありません", systemImage: "checkmark.circle",
                                       description: Text("候補の条件や検索語を変更できます。通常の一覧からファイルを個別に確認することもできます。"))
                    .allowsHitTesting(false)
            }
        }
    }
}

struct TrashConfirmationView: View {
    @ObservedObject var store: StorageStore
    let plan: TrashPlan
    @State private var acknowledged = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("ゴミ箱に移動するファイルを確認", systemImage: "trash")
                .font(.title2).accessibilityAddTraits(.isHeader)
            Text("\(plan.items.count.formatted()) 件 · ディスク上 \(spaceString(plan.totalBytes))")
                .font(.headline).monospacedDigit()
            Text("すべての名前と保存場所を確認してください。移動直前に識別情報・サイズ・更新情報を再確認し、変化を検出したファイルは移動しません。")
                .foregroundStyle(.secondary)
            List(plan.items) { item in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(item.entry.name).font(.headline)
                        Spacer()
                        Text(spaceString(item.entry.allocatedSize)).monospacedDigit()
                        Button("Finderで表示") { store.reveal(item.entry) }.buttonStyle(.borderless)
                    }
                    Text(item.entry.url.path).font(.callout.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let assessment = store.cleanupAssessment(for: item.entry) {
                        Text(assessment.reasons.joined(separator: "・"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
            }
            Toggle("対象の内容と保存場所を確認し、不要なファイルであることを確認しました", isOn: $acknowledged)
                .toggleStyle(.checkbox)
            Text("使用中かどうかや、すべての内容変更は検出できません。関連するアプリを終了してください。ゴミ箱は空にしません。移動後は「移動したファイルを復元…」から元の場所へ戻せます。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("キャンセル") { store.cancelTrashConfirmation(planID: plan.id) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("\(plan.items.count.formatted()) 件をゴミ箱に移動", role: .destructive) {
                    store.confirmTrash(planID: plan.id, acknowledged: acknowledged)
                }
                .disabled(!acknowledged || store.isTrashing || store.isRestoring || store.pendingTrashPlan?.id != plan.id)
            }
            .buttonStyle(.bordered)
        }
        .padding(24)
        .frame(width: 760, height: 620)
    }
}

struct TrashReportView: View {
    @ObservedObject var store: StorageStore
    let report: TrashReport

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("ゴミ箱への移動結果").font(.title2).accessibilityAddTraits(.isHeader)
            Text("移動済み \(report.successCount.formatted()) 件 · 移動を確認できなかったファイル \(report.failureCount.formatted()) 件")
                .font(.headline)
            List(report.outcomes) { outcome in
                VStack(alignment: .leading, spacing: 5) {
                    Label(outcome.name, systemImage: outcome.trashURL == nil || outcome.message != nil ? "exclamationmark.circle" : "checkmark.circle")
                        .font(.headline)
                    Text(outcome.path).font(.callout.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(outcome.trashURL == nil ? outcome.message ?? "移動を確認できませんでした。Finderで状態を確認してください。" : "ゴミ箱へ移動しました")
                        .foregroundStyle(.secondary)
                    if outcome.trashURL != nil, let message = outcome.message {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.vertical, 6)
            }
            Text("解析結果を更新します。ゴミ箱を空にする操作は行っていません。記録されたファイルはアプリから元の場所へ復元できます。同名の項目がある場合は上書きしません。表示容量と実際に空く容量は一致しない場合があります。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("ゴミ箱を開く") { store.openTrash() }
                Button("移動したファイルを復元…") {
                    guard store.trashReport?.id == report.id else { return }
                    store.dismissTrashReport(reportID: report.id)
                    store.showRestoreHistory = true
                }
                .disabled(store.isTrashing || store.isRestoring || store.trashReport?.id != report.id)
                Spacer()
                Button("閉じる") { store.dismissTrashReport(reportID: report.id) }
                    .keyboardShortcut(.defaultAction)
            }
            .buttonStyle(.bordered)
        }
        .padding(24)
        .frame(width: 760, height: 580)
    }
}
