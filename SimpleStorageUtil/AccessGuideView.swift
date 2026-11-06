import SwiftUI
import AppKit

/// macOS grants Full Disk Access in System Settings, not in an app-owned dialog.
/// This guide never infers a global grant from access to an individual directory.
struct AccessGuideView: View {
    @ObservedObject var store: StorageStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 26, weight: .light)).foregroundStyle(Palette.accent)
                    .frame(width: 54, height: 54)
                    .background(Palette.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 13))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 7) {
                    Text("解析する範囲へのアクセス").font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("許可する場所は、自分で選べます。")
                        .font(.callout).foregroundStyle(Palette.secondary)
                }
                Spacer()
                Button { store.showAccessGuide = false } label: {
                    Image(systemName: "xmark").font(.system(size: 12))
                }.buttonStyle(QuietButtonStyle()).help("閉じる").accessibilityLabel("アクセス案内を閉じる")
            }.padding(25)
            Rectangle().fill(Palette.border).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !store.permissionIssues.isEmpty {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.folder").foregroundStyle(Palette.amber)
                            VStack(alignment: .leading, spacing: 6) {
                                Text("前回の解析でアクセス拒否を検出しました")
                                    .font(.body.weight(.medium))
                                Text("許可が必要な場合と、ファイル自体の権限で制限されている場合があります。読み取れた結果はそのまま確認できます。")
                                    .font(.callout).foregroundStyle(Palette.secondary).lineSpacing(4)
                            }
                        }.padding(14).background(Palette.amber.opacity(0.065), in: RoundedRectangle(cornerRadius: 10))
                    }
                    folderAccess
                    fullDiskAccess
                    if store.hasOpenedAccessSettings {
                        Label("設定を変更したら再スキャンしてください。拒否が続く場合やmacOSから求められた場合は、アプリを終了して開き直してください。", systemImage: "arrow.clockwise")
                            .font(.callout).foregroundStyle(.primary).lineSpacing(4)
                    }
                    if !store.permissionIssues.isEmpty { restrictedLocations }
                    Text("フルディスクアクセスを許可しても、通常のファイル権限やmacOSの保護により読めない場所は残る場合があります。許可状態は再スキャンの結果で確認します。")
                        .font(.caption).foregroundStyle(Palette.secondary).lineSpacing(4)
                    if let error = store.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.primary).textSelection(.enabled)
                    }
                }.padding(25)
            }
            Rectangle().fill(Palette.border).frame(height: 1)
            HStack(spacing: 12) {
                Button("あとで", role: .cancel) { store.showAccessGuide = false }
                    .buttonStyle(QuietButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Text("許可せず、読める範囲だけの解析も可能です。")
                    .font(.caption).foregroundStyle(Palette.secondary)
                Button {
                    if store.accessGuideForFullDiskScan {
                        store.scanFullDisk()
                    } else {
                        store.showAccessGuide = false
                        store.scan()
                    }
                } label: {
                    Label(store.accessGuideForFullDiskScan ? "Mac全体をスキャン" : store.result == nil ? "スキャンを開始" : "現在の対象を再スキャン", systemImage: "arrow.clockwise")
                }.buttonStyle(AccentButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.isScanning)
            }.padding(20)
        }
        .frame(width: 720, height: 690)
        .background(Palette.background)
        .foregroundStyle(.primary)
    }

    private var folderAccess: some View {
        Surface {
            VStack(alignment: .leading, spacing: 12) {
                Label("特定のフォルダを解析する", systemImage: "folder.badge.plus")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Text("フォルダ選択画面で、解析したい場所を指定します。macOSからアクセス確認が表示された場合は、内容を確認して許可してください。")
                    .font(.callout).foregroundStyle(Palette.secondary).lineSpacing(4)
                Button { store.requestFolderAccess(for: nil) } label: {
                    Label("フォルダを選んで解析…", systemImage: "folder")
                }.buttonStyle(QuietButtonStyle()).disabled(store.isScanning)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var fullDiskAccess: some View {
        Surface {
            VStack(alignment: .leading, spacing: 14) {
                Label("Libraryなど、保護されたデータも解析する", systemImage: "internaldrive")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Text("フルディスクアクセスは、メールやメッセージなど他のアプリのデータにもアクセスできる広い許可です。StorageScopeは解析時に名前・サイズ・更新日時を読み取り、外部へ送信しません。")
                    .font(.callout).foregroundStyle(Palette.secondary).lineSpacing(4)
                step(1, "システム設定の「フルディスクアクセス」を開く")
                step(2, "「＋」から、現在起動しているStorageScopeを追加する")
                step(3, "StorageScopeをオンにし、必要に応じてアプリを開き直す")
                HStack(spacing: 10) {
                    Button { store.openFullDiskAccess() } label: {
                        Label("設定を開く", systemImage: "gearshape")
                    }.buttonStyle(AccentButtonStyle())
                    Button { store.revealApplication() } label: {
                        Label("このアプリをFinderで表示", systemImage: "arrow.up.forward.square")
                    }.buttonStyle(QuietButtonStyle())
                }.padding(.top, 2)
                Text(Bundle.main.bundleURL.path)
                    .font(.caption.monospaced()).foregroundStyle(Palette.secondary)
                    .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                Text("設定の場所：システム設定 → プライバシーとセキュリティ → フルディスクアクセス")
                    .font(.caption).foregroundStyle(Palette.secondary)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func step(_ number: Int, _ title: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text("\(number)").font(.caption.weight(.semibold))
                .foregroundStyle(.primary).frame(width: 19, height: 19)
                .background(Palette.accent.opacity(0.10), in: Circle())
            Text(title).font(.callout).padding(.top, 2)
        }
        .accessibilityElement(children: .combine)
    }

    private var restrictedLocations: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("アクセスを拒否された場所").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("記録された \(store.permissionIssues.count.formatted()) 件").font(.caption).foregroundStyle(Palette.secondary)
            }
            ForEach(store.permissionIssues.prefix(5)) { issue in
                HStack(spacing: 12) {
                    Text(issue.path).font(.caption.monospaced())
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button("選び直す…") { store.requestFolderAccess(for: URL(fileURLWithPath: issue.path)) }
                        .buttonStyle(QuietButtonStyle()).disabled(store.isScanning)
                        .accessibilityLabel("\(issue.path)へのアクセスを選び直す")
                }.padding(10).background(Palette.surface, in: RoundedRectangle(cornerRadius: 7))
            }
            if store.permissionIssues.count > 5 {
                Text("先頭5件を表示。全件は解析結果の「詳細」で確認できます。")
                    .font(.caption).foregroundStyle(Palette.secondary)
            }
        }
    }
}
