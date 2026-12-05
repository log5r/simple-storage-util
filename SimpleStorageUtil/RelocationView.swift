import AppKit
import SwiftUI

/// Recommendations only. Finder owns any file operation the user chooses next.
struct RelocationView: View {
    @ObservedObject var store: StorageStore
    @ObservedObject var model: RelocationStore

    private var selectedCandidate: RelocationCandidate? {
        guard let id = store.selectedEntryID else { return nil }
        return model.visibleCandidates.first { $0.entry.id == id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            destinationSection

            if let message = model.discoveryError {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if model.profiles.isEmpty {
                if model.isRefreshing {
                    progress("接続中のストレージを確認しています…")
                } else {
                    ContentUnavailableView("利用できる外付けストレージがありません", systemImage: "externaldrive",
                                           description: Text("外付けSSDやHDDを接続すると、移動先の候補に表示されます。マウント済みで書き込み可能なドライブを確認してください。"))
                }
            } else if model.selectedDestination == nil {
                ContentUnavailableView("移動先を選択してください", systemImage: "externaldrive.badge.questionmark",
                                       description: Text("上のメニューから接続先を選ぶと、そのストレージに合わせた候補を表示します。"))
            } else if store.result == nil {
                if store.isScanning {
                    progress("解析が完了すると移動候補を表示します…")
                } else {
                    ContentUnavailableView {
                        Label("移動元を解析してください", systemImage: "folder.badge.questionmark")
                    } description: {
                        Text("ホームフォルダや、移動したいファイルのあるフォルダを解析すると候補を表示します。")
                    } actions: {
                        Button("現在の対象を解析") { store.requestScan() }
                            .disabled(store.isTrashing || store.isRestoring || store.pendingTrashPlan != nil)
                    }
                }
            } else {
                criteriaSection
                candidatesSection
            }
        }
    }

    private var destinationSection: some View {
        GroupBox("移動先のストレージ") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Picker("接続先", selection: $model.selectedDestinationID) {
                        Text("接続先を選択").tag(String?.none)
                        ForEach(model.profiles) { profile in
                            Text(profile.name).tag(Optional(profile.id))
                        }
                    }
                    .disabled(model.profiles.isEmpty || model.isRefreshing)
                    Button { model.refreshDestinations() } label: {
                        Label("接続先を更新", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isRefreshing)
                    .help("接続中のストレージの種類と空き容量を確認します")
                }

                if let destination = model.selectedDestination {
                    HStack(alignment: .top, spacing: 20) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(destination.mediumDescription).font(.headline)
                            Text(destination.connectionDescription).font(.callout)
                                .foregroundStyle(.secondary)
                            Text(destination.mountURL.path)
                                .font(.caption).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .lineLimit(2).truncationMode(.middle)
                                .help(destination.mountURL.path)
                        }
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 5) {
                            Text(destination.availableBytes.map { "空き容量 \(spaceString($0))" } ?? "空き容量を確認できません")
                                .monospacedDigit()
                            if let fileSystem = destination.fileSystem {
                                Text(fileSystem).font(.caption).foregroundStyle(.secondary)
                            }
                            Button("接続先をFinderで表示") {
                                NSWorkspace.shared.activateFileViewerSelecting([destination.mountURL])
                            }
                            .disabled(model.isRefreshing)
                        }
                    }
                    if let explanation = destination.mediumExplanation {
                        Text(explanation)
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !destination.isWritable {
                        Label("このストレージには書き込めないため、移動候補を表示できません。", systemImage: "lock")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if destination.availableBytes == nil {
                        Text("空き容量を確認できないため、移動候補を表示できません。接続先を更新してください。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("接続規格だけでは実際の速度は判断できません。媒体の種類を確認できない場合は、保管向けの候補に絞ります。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(6)
        }
    }

    private var criteriaSection: some View {
        GroupBox("候補を探す基準") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 16) {
                    Picker("ファイルの大きさ", selection: $model.settings.minimumBytes) {
                        Text("100 MiB以上").tag(Int64(104_857_600))
                        Text("1 GiB以上").tag(Int64(1_073_741_824))
                        Text("5 GiB以上").tag(Int64(5_368_709_120))
                    }
                    Picker("保管候補の利用記録", selection: $model.settings.unusedDays) {
                        Text("90日以上前").tag(90)
                        Text("180日以上前").tag(180)
                        Text("365日以上前").tag(365)
                    }
                }
                Text("アクセス・更新・作成の記録がすべて古いファイルを保管候補にします。日時は利用実態を完全には表しません。SSDには日常の読み出しに向く候補も表示します。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(6)
        }
    }

    private var candidatesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(model.matchingCount.formatted()) 件の候補").font(.headline)
                Spacer()
                Button("選択したファイルをFinderで表示") {
                    if let candidate = selectedCandidate { store.reveal(candidate.entry) }
                }
                .disabled(selectedCandidate == nil || model.isEvaluating || model.isRefreshing)
            }
            if model.matchingCount > model.visibleCandidates.count {
                Text("サイズの大きい順に \(model.visibleCandidates.count.formatted()) 件を表示しています。名前やパスで検索すると、ほかの候補も確認できます。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.isRefreshing {
                progress("接続中のストレージを確認しています…")
            } else if model.isEvaluating {
                progress("接続先に合わせて移動候補を確認しています…")
            }

            candidateTable.frame(height: 440)

            if let candidate = selectedCandidate {
                GroupBox("候補の理由と確認事項") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(candidate.entry.name).font(.headline)
                        Text(candidate.entry.path).font(.caption).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(candidate.assessment.reasons.joined(separator: "\n"))
                            .fixedSize(horizontal: false, vertical: true)
                        if !candidate.assessment.cautions.isEmpty {
                            Text(candidate.assessment.cautions.joined(separator: "\n"))
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }
            }

            Text("Finderで内容と保存場所を確認できます。移動先にはファイル本体のサイズに加えて1 GiBの余裕を見込んでいます。候補すべてを一度に保存できることや、表示容量分の空きが増えることを保証するものではありません。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var candidateTable: some View {
        Table(model.visibleCandidates, selection: $store.selectedEntryID) {
            TableColumn("ファイル") { candidate in
                VStack(alignment: .leading, spacing: 4) {
                    Label(candidate.entry.name, systemImage: entrySymbol(candidate.entry))
                        .lineLimit(1)
                    Text(candidate.entry.path).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle)
                }
                .padding(.vertical, 5)
                .help(candidate.entry.path)
            }.width(min: 150, ideal: 220)
            TableColumn("候補の理由") { candidate in
                Text(candidate.assessment.reasons.joined(separator: "\n"))
                    .font(.callout).lineLimit(3)
                    .help(candidate.assessment.reasons.joined(separator: "\n"))
            }.width(min: 150, ideal: 220)
            TableColumn("ディスク上 ↓") { candidate in
                Text(spaceString(candidate.entry.allocatedSize)).monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }.width(min: 85, ideal: 100, max: 130)
            TableColumn("ファイル本体") { candidate in
                Text(spaceString(candidate.entry.logicalSize)).monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }.width(min: 85, ideal: 100, max: 130)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let candidate = model.visibleCandidates.first(where: { $0.entry.id == id }) {
                Button("Finderで表示") { store.reveal(candidate.entry) }
                Button("パスをコピー") { store.copyPath(candidate.entry) }
            }
        } primaryAction: { ids in
            if let id = ids.first, let candidate = model.visibleCandidates.first(where: { $0.entry.id == id }) {
                store.reveal(candidate.entry)
            }
        }
        .overlay {
            if model.visibleCandidates.isEmpty && !model.isEvaluating && !model.isRefreshing {
                ContentUnavailableView("条件に一致する移動候補はありません", systemImage: "doc.text.magnifyingglass",
                                       description: Text("別の接続先を選ぶか、サイズ・期間・検索語を変更してください。アプリやクラウドが管理するファイルなどは候補に含めません。"))
                    .allowsHitTesting(false)
            }
        }
    }

    private func progress(_ message: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(message).foregroundStyle(.secondary)
        }
    }
}
