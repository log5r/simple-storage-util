import SwiftUI
import AppKit

/// macOS grants Full Disk Access in System Settings, not in an app-owned dialog.
/// The grant shown here comes from FullDiskAccessProbe, never from access to
/// an individual directory the user picked or scanned.
struct AccessGuideView: View {
    @ObservedObject var store: StorageStore

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Label("解析する範囲へのアクセス", systemImage: "lock.shield")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("許可する場所は、自分で選べます。")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)

            Form {
                if !store.permissionIssues.isEmpty {
                    Section {
                        Label("前回の解析でアクセス拒否を検出しました", systemImage: "exclamationmark.folder")
                        Text(store.shouldSuggestFullDiskAccess
                             ? "許可が必要な場合と、ファイル自体の権限で制限されている場合があります。読み取れた結果はそのまま確認できます。"
                             : "ファイル自体の権限やmacOSの保護で制限されています。読み取れた結果はそのまま確認できます。")
                            .foregroundStyle(.secondary)
                    }
                }

                folderAccess
                fullDiskAccess

                if store.hasOpenedAccessSettings {
                    Section {
                        Label("設定を変更したら再スキャンしてください。拒否が続く場合やmacOSから求められた場合は、アプリを終了して開き直してください。", systemImage: "arrow.clockwise")
                    }
                }

                if !store.permissionIssues.isEmpty { restrictedLocations }

                Section {
                    Text("フルディスクアクセスを許可しても、通常のファイル権限やmacOSの保護により読めない場所は残る場合があります。許可状態は、保護された場所を実際に読み取れるかどうかで、起動時とこのアプリに戻ったときに確認します。")
                        .foregroundStyle(.secondary)
                }

                if let error = store.errorMessage {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            .buttonStyle(.bordered)

            Divider()
            HStack(spacing: 12) {
                Button("あとで", role: .cancel) { store.showAccessGuide = false }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if store.shouldSuggestFullDiskAccess {
                    Text("許可せず、読める範囲だけの解析も可能です。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if #available(macOS 26.0, *) {
                    scanButton.buttonStyle(.glassProminent)
                } else {
                    scanButton.buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
        }
        .frame(width: 720, height: 690)
    }

    private var scanButton: some View {
        Button {
            if store.accessGuideForFullDiskScan {
                store.scanFullDisk()
            } else {
                store.showAccessGuide = false
                store.scan()
            }
        } label: {
            Label(store.accessGuideForFullDiskScan ? "Mac全体をスキャン" : store.result == nil ? "スキャンを開始" : "現在の対象を再スキャン", systemImage: "arrow.clockwise")
        }
        .keyboardShortcut(.defaultAction)
        .disabled(store.isScanning)
    }

    private var folderAccess: some View {
        Section {
            Text("フォルダ選択画面で、解析したい場所を指定します。macOSからアクセス確認が表示された場合は、内容を確認して許可してください。")
                .foregroundStyle(.secondary)
            Button { store.requestFolderAccess(for: nil) } label: {
                Label("フォルダを選んで解析…", systemImage: "folder")
            }
            .disabled(store.isScanning)
        } header: {
            Label("特定のフォルダを解析する", systemImage: "folder.badge.plus")
        }
    }

    private var fullDiskAccess: some View {
        Section {
            LabeledContent("現在の状態") {
                Label(store.fullDiskAccessStatus.title, systemImage: store.fullDiskAccessStatus.symbol)
            }
            Text("フルディスクアクセスは、メールやメッセージなど他のアプリのデータにもアクセスできる広い許可です。StorageScopeは解析時に名前・サイズ・更新日時を読み取り、外部へ送信しません。")
                .foregroundStyle(.secondary)
            if store.shouldSuggestFullDiskAccess {
                Text("1. システム設定の「フルディスクアクセス」を開く")
                Text("2. 「＋」から、現在起動しているStorageScopeを追加する")
                Text("3. StorageScopeをオンにし、必要に応じてアプリを開き直す")
            }
            HStack {
                Button { store.openFullDiskAccess() } label: {
                    Label("設定を開く", systemImage: "gearshape")
                }
                Button { store.revealApplication() } label: {
                    Label("このアプリをFinderで表示", systemImage: "arrow.up.forward.square")
                }
            }
            LabeledContent("実行中のアプリ") {
                Text(Bundle.main.bundleURL.path)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        } header: {
            Label("Libraryなど、保護されたデータも解析する", systemImage: "internaldrive")
        } footer: {
            Text("設定の場所：システム設定 → プライバシーとセキュリティ → フルディスクアクセス")
        }
    }

    private var restrictedLocations: some View {
        Section {
            LabeledContent("記録された場所", value: "\(store.permissionIssues.count.formatted()) 件")
            ForEach(store.permissionIssues.prefix(5)) { issue in
                LabeledContent {
                    Button("選び直す…") { store.requestFolderAccess(for: URL(fileURLWithPath: issue.path)) }
                        .disabled(store.isScanning)
                        .accessibilityLabel("\(issue.path)へのアクセスを選び直す")
                } label: {
                    Text(issue.path)
                        .font(.caption.monospaced())
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        } header: {
            Text("アクセスを拒否された場所")
        } footer: {
            if store.permissionIssues.count > 5 {
                Text("先頭5件を表示。全件は解析結果の「詳細」で確認できます。")
            }
        }
    }
}
