import SwiftUI
import AppKit

@main
struct StorageScopeApp: App {
    @StateObject private var store = StorageStore()

    var body: some Scene {
        WindowGroup("StorageScope") {
            ContentView(store: store)
                .frame(minWidth: 1080, minHeight: 720)
        }
        .defaultSize(width: 1320, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("フォルダを選択…") { store.chooseFolder() }
                    .keyboardShortcut("o")
                    .disabled(store.isScanning || store.isTrashing || store.isRestoring || store.isExportingReport || store.pendingTrashPlan != nil)
                Button("再スキャン") { store.requestScan() }
                    .keyboardShortcut("r")
                    .disabled(store.isScanning || store.isTrashing || store.isRestoring || store.isExportingReport || store.pendingTrashPlan != nil)
            }
            CommandGroup(after: .newItem) {
                Button("レポートを書き出す…") { store.exportReport() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(!store.canExportReport)
                Button("移動したファイルを復元…") { store.showRestoreHistory = true }
                    .disabled(store.isTrashing || store.isRestoring || store.isExportingReport || store.pendingTrashPlan != nil || store.trashReport != nil)
            }
            CommandGroup(after: .toolbar) {
                Button("上のフォルダへ移動") { store.goBack() }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(!store.canGoBack || store.route != .overview)
                Button("選択したフォルダを開く") {
                    if let entry = store.selectedEntry { store.navigate(to: entry) }
                }
                .keyboardShortcut(.downArrow, modifiers: .command)
                .disabled(store.selectedEntry?.isDirectory != true || store.selectedEntry?.isSymbolicLink == true)
                Button("Finderで表示") {
                    if let entry = store.selectedEntry { store.reveal(entry) }
                }
                .disabled(store.selectedEntry == nil)
            }
            CommandMenu("スキャン") {
                Button("ホームフォルダをスキャン") { store.requestScan(url: FileManager.default.homeDirectoryForCurrentUser) }
                    .disabled(store.isScanning || store.isTrashing || store.isRestoring || store.isExportingReport || store.pendingTrashPlan != nil)
                Button("Macのデータボリュームをスキャン") {
                    store.requestFullDiskScan()
                }
                .disabled(store.isScanning || store.isTrashing || store.isRestoring || store.isExportingReport || store.pendingTrashPlan != nil)
                Divider()
                Button("アクセスを許可する方法…") { store.presentAccessGuide() }
                Divider()
                Button("スキャンを停止") { store.cancelScan() }
                    .keyboardShortcut(".")
                    .disabled(!store.isScanning)
            }
        }
    }
}
