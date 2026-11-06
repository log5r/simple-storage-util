import SwiftUI
import AppKit

struct ContentView: View {
    @ObservedObject var store: StorageStore
    @State private var inspectorVisible = true
    @State private var showingAbout = false
    @State private var didHandleLaunch = false
    @State private var accessGuideAfterDismiss = false

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } detail: {
            mainContent
                .navigationTitle(store.route.title)
                .searchable(text: $store.searchText, placement: .toolbar,
                            prompt: store.route == .largeFiles ? "上位2,000件から絞り込む" : "名前・パスで絞り込む")
                .toolbar { windowToolbar }
        }
        .inspector(isPresented: $inspectorVisible) {
            inspector
                .inspectorColumnWidth(min: 250, ideal: 290, max: 380)
        }
        .sheet(isPresented: $store.showIssues, onDismiss: showPendingAccessGuide) { issuesSheet }
        .sheet(isPresented: $showingAbout, onDismiss: showPendingAccessGuide) { informationSheet }
        .sheet(isPresented: $store.showAccessGuide) { AccessGuideView(store: store) }
        .onChange(of: store.showAccessGuide) { _, isPresented in
            if isPresented && (showingAbout || store.showIssues) {
                store.showAccessGuide = false
                accessGuideAfterDismiss = true
                showingAbout = false
                store.showIssues = false
            }
        }
        .alert("操作を完了できませんでした", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("閉じる") { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
        .onAppear {
            guard !didHandleLaunch else { return }
            didHandleLaunch = true
            #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            if let index = arguments.firstIndex(of: "--scan"), arguments.indices.contains(index + 1) {
                store.scan(url: URL(fileURLWithPath: arguments[index + 1]))
            }
            #endif
        }
    }

    @ToolbarContentBuilder
    private var windowToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { store.goBack() } label: {
                Label("上のフォルダへ移動", systemImage: "chevron.left")
            }
            .disabled(!store.canGoBack || store.route != .overview)
            .help("上のフォルダへ移動（⌘↑）")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { store.chooseFolder() } label: { Label("フォルダを選択", systemImage: "folder.badge.plus") }
                .help("フォルダを選択（⌘O）").disabled(store.isScanning)
            if store.isScanning {
                Button { store.cancelScan() } label: { Label("停止", systemImage: "stop.fill") }
                    .help("スキャンを停止（⌘.）")
                    .disabled(store.isCancelling)
            } else {
                Button { store.scan() } label: { Label(store.result == nil ? "スキャン開始" : "再スキャン", systemImage: "arrow.clockwise") }
                    .help("スキャン（⌘R）")
            }
        }
        ToolbarItem(placement: .automatic) {
            Button { inspectorVisible.toggle() } label: {
                Label(inspectorVisible ? "インスペクタを非表示" : "インスペクタを表示", systemImage: "sidebar.right")
            }
            .help(inspectorVisible ? "インスペクタを非表示" : "インスペクタを表示")
            .keyboardShortcut("i", modifiers: [.command, .option])
        }
    }

    private var sidebar: some View {
        List(selection: Binding<StorageRoute?>(get: { store.route }, set: { route in
            if let route { store.route = route }
        })) {
            Section("ストレージ") {
                ForEach(StorageRoute.allCases) { route in
                    Label(route.title, systemImage: route.icon).tag(route)
                }
            }
            Section("スキャンする場所") {
                Button { store.scan(url: FileManager.default.homeDirectoryForCurrentUser) } label: {
                    Label("ホームフォルダ", systemImage: "house")
                }
                .help("自分のファイルとLibraryを解析")
                Button { store.requestFullDiskScan() } label: {
                    Label("Mac全体", systemImage: "internaldrive")
                }
                .help("起動ディスクのデータ領域を解析")
                Button { store.chooseFolder() } label: {
                    Label("別のフォルダ…", systemImage: "folder")
                }
            }
            .disabled(store.isScanning)
            Section("アクセスとヘルプ") {
                Button { store.presentAccessGuide() } label: {
                    Label("アクセスを許可…", systemImage: "lock.shield")
                }
                Button { showingAbout = true } label: {
                    Label("集計とアクセスについて", systemImage: "info.circle")
                }
            }
        }
        .listStyle(.sidebar)
        .buttonStyle(.borderless)
        .navigationTitle("StorageScope")
    }

    private var mainContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(store.route == .systemData ? "Library、キャッシュ、開発データの内訳を、実際のフォルダから確認します。" : store.route == .largeFiles ? "スキャンした範囲の上位2,000ファイルを、ディスク上のサイズ順に表示します。" : "フォルダとファイルのサイズを調べ、容量の使い道を確認します。")
                    .foregroundStyle(.secondary)
                volumeSummary
                if store.isScanning { scanProgress }
                if let result = store.result {
                    if !result.issues.isEmpty || result.wasCancelled { partialNotice }
                    resultsContent
                } else if !store.isScanning {
                    welcomeContent
                }
            }
            .padding(20)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                statusBar
            }
            .background(.bar)
        }
    }

    private var volumeSummary: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                if let volume = store.volume, volume.totalBytes > 0 {
                    let used = max(0, volume.totalBytes - volume.availableBytes)
                    let fraction = min(1, Double(used) / Double(volume.totalBytes))
                    Gauge(value: fraction) {
                        Text("ボリューム使用率")
                    } currentValueLabel: {
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                    }
                    .gaugeStyle(.linearCapacity)
                    .accessibilityValue("\(spaceString(volume.totalBytes))のうち\(spaceString(used))を使用中")
                    LabeledContent("使用中", value: spaceString(used))
                    LabeledContent("空き容量", value: spaceString(volume.availableBytes))
                    LabeledContent("総容量", value: spaceString(volume.totalBytes))
                } else {
                    Text("ボリュームの容量を取得できません").foregroundStyle(.secondary)
                }
                Divider()
                LabeledContent("解析対象") {
                    Text(store.rootURL.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
            }
            .padding(8)
        } label: {
            Label("\(store.volume?.name ?? "ストレージ") — ボリューム全体", systemImage: "internaldrive")
        }
    }

    private var scanProgress: some View {
        GroupBox {
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 6) {
                    Text(store.isCancelling ? "スキャンを停止しています…" : "ディスクの中を調べています…")
                    Text("\(store.progress.filesScanned.formatted()) ファイル · \(spaceString(store.progress.bytesScanned))")
                        .monospacedDigit()
                    Text(store.progress.currentPath)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
        }
    }

    private var welcomeContent: some View {
        ContentUnavailableView {
            Label("解析するフォルダを選択", systemImage: "internaldrive")
        } description: {
            Text("ホームフォルダをスキャンすると、隠れたLibraryや大きなファイルも確認できます。ファイルの内容は読み取りません。")
        } actions: {
            // System glass button styles provide native focus, accessibility,
            // and material behavior while older macOS keeps its standard style.
            if #available(macOS 26.0, *) {
                scanHomeButton.buttonStyle(.glassProminent)
            } else {
                scanHomeButton.buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var scanHomeButton: some View {
        Button { store.scan(url: FileManager.default.homeDirectoryForCurrentUser) } label: {
            Label("ホームフォルダをスキャン", systemImage: "magnifyingglass")
        }
        .controlSize(.large)
    }

    private var partialNotice: some View {
        GroupBox {
            HStack(alignment: .top, spacing: 12) {
                Label(store.result?.wasCancelled == true ? "中断するまでに読み取れた範囲の結果です。" : "読み取れない項目があります。集計はアクセス可能な範囲です。", systemImage: "exclamationmark.shield")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("詳細…") { store.showIssues = true }.buttonStyle(.bordered)
            }
            .padding(4)
        }
    }

    private var resultsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if store.route == .overview {
                HStack {
                    Menu {
                        ForEach(store.breadcrumbs) { entry in
                            Button { store.navigate(to: entry) } label: {
                                Label(entry.name, systemImage: entry.id == store.currentDirectory?.id ? "folder.fill" : "folder")
                            }
                        }
                    } label: {
                        Label(store.currentDirectory?.name ?? "フォルダ", systemImage: "folder")
                            .lineLimit(1)
                    }
                    .help("現在のフォルダと上位フォルダ")
                    Spacer()
                    Text(spaceString(store.currentDirectory?.allocatedSize ?? 0)).monospacedDigit()
                }
                StorageMapView(entries: store.currentDirectory?.children ?? [], selectedID: store.selectedEntryID,
                               onSelect: { store.selectedEntryID = $0.id }, onOpen: { store.navigate(to: $0) })
                    .frame(height: 225)
                Text("面積はディスク上のサイズに比例します。ダブルクリックでフォルダを開きます。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if store.route == .systemData {
                Text("macOSの分類とは一致しません。Libraryなどの候補を実際のパスで表示しています。アプリのデータはFinderで確認してください。")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Text(store.route == .overview ? "フォルダとファイル" : store.route == .largeFiles ? "サイズの大きい順" : "システムデータの候補")
                    .font(.headline)
                Spacer()
                Text("\(store.visibleEntries.count.formatted()) 項目").foregroundStyle(.secondary)
            }
            EntryTable(store: store).frame(height: store.route == .overview ? 300 : 440)
        }
    }

    @ViewBuilder
    private var inspector: some View {
        if let entry = store.selectedEntry {
            selectedInspector(entry)
        } else {
            VStack {
                ContentUnavailableView("項目を選択", systemImage: "cursorarrow.click.2",
                                       description: Text("マップや一覧から項目を選ぶと、サイズや保存場所を確認できます。"))
                Label("解析はこのMacで実行します。ファイルのアップロードや自動削除は行いません。", systemImage: "lock.shield")
                    .font(.caption).foregroundStyle(.secondary).padding()
            }
        }
    }

    private func selectedInspector(_ entry: StorageEntry) -> some View {
        Form {
            Section {
                Label(entry.name, systemImage: entrySymbol(entry))
                    .font(.headline).textSelection(.enabled)
                LabeledContent("種類", value: entry.isSymbolicLink ? "シンボリックリンク" : entry.isDirectory ? "フォルダ" : "ファイル")
                LabeledContent("ディスク上", value: spaceString(entry.allocatedSize))
                LabeledContent("論理サイズ", value: spaceString(entry.logicalSize))
                if entry.isDirectory { LabeledContent("ファイル数", value: entry.fileCount.formatted()) }
                if let date = entry.modifiedAt { LabeledContent("更新日", value: date.formatted(.dateTime.year().month().day())) }
                if !entry.isAccessible { LabeledContent("アクセス", value: "制限あり") }
            } header: {
                Text("インスペクタ")
            }
            Section("保存場所") {
                Text(entry.url.path).font(.callout.monospaced()).textSelection(.enabled)
            }
            Section {
                if entry.isDirectory && !entry.isSymbolicLink {
                    Button { store.navigate(to: entry) } label: {
                        Label("このフォルダを調べる", systemImage: "arrow.down.right")
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button { store.reveal(entry) } label: { Label("Finderで表示", systemImage: "arrow.up.forward.square") }
                Button(role: .destructive) { store.trashSelected() } label: {
                    Label("ゴミ箱に移動…", systemImage: "trash")
                }
                .disabled(!store.canTrash(entry) || store.isScanning)
            } footer: {
                if let reason = store.trashRestriction(entry) {
                    Label(reason, systemImage: "lock.shield")
                } else {
                    Text("移動前に確認します。空き容量を増やすには、Finderでゴミ箱を空にしてください。")
                }
            }
        }
        .formStyle(.grouped)
        .buttonStyle(.bordered)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Text(store.isScanning ? "ファイル情報を読み取り中" : store.result == nil ? "準備完了" : store.result?.wasCancelled == true ? "中断した結果" : store.isPartial ? "一部を解析" : "スキャン完了")
            if let result = store.result {
                Text("\(result.root.fileCount.formatted()) ファイル · 解析済み \(spaceString(result.root.allocatedSize))")
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { showingAbout = true } label: { Label("集計方法について", systemImage: "questionmark.circle") }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("集計方法について")
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var issuesSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("スキャンの範囲とアクセス").font(.title2).accessibilityAddTraits(.isHeader)
            Text("アクセス拒否・スキップ・中断した領域は、サイズに含まれない場合があります。必要な場合はフルディスクアクセスを許可してから再スキャンしてください。")
                .foregroundStyle(.secondary)
            if store.result?.wasCancelled == true {
                Label("このスキャンは中断されました。表示しているサイズは途中までの集計です。", systemImage: "stop.circle")
            }
            List(store.result?.issues ?? []) { issue in
                VStack(alignment: .leading, spacing: 5) {
                    Text(issue.path).font(.callout.monospaced()).textSelection(.enabled)
                    Text(issue.message).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            HStack {
                Button { openAccessGuideAfterSheet() } label: { Label("アクセスを許可する方法を見る", systemImage: "lock.shield") }
                Spacer()
                Button("閉じる") { store.showIssues = false }
                    .keyboardShortcut(.cancelAction)
            }
            .buttonStyle(.bordered)
        }
        .padding(24).frame(width: 680, height: 480)
    }

    private var informationSheet: some View {
        VStack(spacing: 0) {
            Text("ストレージを正しく読み解く").font(.title2).accessibilityAddTraits(.isHeader).padding(24)
            Form {
                Section("ディスク上のサイズを集計") {
                    Text("ファイルの割当ブロックを集計します。ハードリンクは重複計上せず、シンボリックリンクや別のボリュームは辿りません。圧縮・スパースファイルの論理サイズとは異なります。")
                }
                Section("ボリュームの使用量と解析結果は別のもの") {
                    Text("上部の使用量はボリューム全体の値です。解析結果は選んだフォルダとアクセス可能な範囲の値です。APFSの共有ブロック、スナップショット、削除可能領域などにより、合計は設定アプリや実際に解放される容量と一致しないことがあります。")
                }
                Section("アクセスできない場所を明示") {
                    Text("一部のLibraryや他のアプリのデータには、macOSのフルディスクアクセスが必要です。許可後はアプリを再起動して再スキャンしてください。保護された領域の制限は解除しません。")
                }
                Section("内容を確かめてから整理") {
                    Text("システムやアプリの重要なデータはFinderでの確認を案内します。アプリからの整理はユーザーファイルなどに限定し、確認後にゴミ箱へ移動します。自動削除や完全削除はありません。")
                }
            }
            .formStyle(.grouped)
            HStack {
                Button { openAccessGuideAfterSheet() } label: { Label("アクセスを許可する方法を見る", systemImage: "lock.shield") }
                Spacer()
                Button("閉じる") { showingAbout = false }.keyboardShortcut(.cancelAction)
            }
            .buttonStyle(.bordered).padding(20)
        }
        .frame(width: 620, height: 620)
    }

    private func openAccessGuideAfterSheet() {
        // onChange dismisses the existing sheet before presenting the guide.
        store.presentAccessGuide()
    }

    private func showPendingAccessGuide() {
        guard accessGuideAfterDismiss else { return }
        accessGuideAfterDismiss = false
        store.showAccessGuide = true
    }
}

private struct EntryTable: View {
    @ObservedObject var store: StorageStore

    var body: some View {
        Table(store.visibleEntries, selection: $store.selectedEntryID) {
            TableColumn("名前") { entry in
                HStack(spacing: 8) {
                    Image(systemName: entrySymbol(entry)).foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.name).lineLimit(1)
                        if store.route != .overview {
                            Text(entry.url.deletingLastPathComponent().path)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    if !entry.isAccessible { Image(systemName: "lock.fill").accessibilityLabel("アクセス制限あり") }
                    Spacer(minLength: 0)
                    if entry.isDirectory && !entry.isSymbolicLink {
                        Button { store.navigate(to: entry) } label: { Image(systemName: "chevron.right") }
                            .buttonStyle(.borderless).help("フォルダを開く")
                            .accessibilityLabel("\(entry.name)を開く")
                    }
                }
                .padding(.vertical, 4)
            }.width(min: 170, ideal: 280)
            TableColumn("ディスク上 ↓") { entry in
                Text(spaceString(entry.allocatedSize)).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
            }.width(min: 90, ideal: 110, max: 140)
            TableColumn("更新日") { entry in
                Text(entry.modifiedAt.map { $0.formatted(.dateTime.year().month().day()) } ?? "—")
                    .foregroundStyle(.secondary)
            }.width(min: 120, ideal: 140, max: 160)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let entry = store.visibleEntries.first(where: { $0.id == id }) {
                Button("Finderで表示") { store.reveal(entry) }
                if entry.isDirectory && !entry.isSymbolicLink { Button("フォルダを開く") { store.navigate(to: entry) } }
                Divider()
                Button("ゴミ箱に移動…", role: .destructive) { store.selectedEntryID = id; store.trashSelected() }
                    .disabled(!store.canTrash(entry) || store.isScanning)
            }
        } primaryAction: { ids in
            if let id = ids.first, let entry = store.visibleEntries.first(where: { $0.id == id }) {
                if entry.isDirectory && !entry.isSymbolicLink { store.navigate(to: entry) } else { store.selectedEntryID = id }
            }
        }
        .overlay {
            if store.visibleEntries.isEmpty {
                ContentUnavailableView(store.searchText.isEmpty ? "表示できる項目がありません" : "一致する項目がありません",
                                       systemImage: store.searchText.isEmpty ? "folder" : "magnifyingglass")
                    .allowsHitTesting(false)
            }
        }
    }
}
