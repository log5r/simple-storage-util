import SwiftUI
import AppKit

struct ContentView: View {
    @ObservedObject var store: StorageStore
    @State private var inspectorVisible = true
    @State private var showingAbout = false
    @State private var didHandleLaunch = false
    @State private var accessGuideAfterDismiss = false
    @State private var trashConfirmationIsPresented = false
    @State private var trashReportIsPresented = false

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
        .sheet(item: trashConfirmationBinding,
               onDismiss: { trashConfirmationIsPresented = false }) { plan in
            TrashConfirmationView(store: store, plan: plan).id(plan.id)
                .onAppear { trashConfirmationIsPresented = true }
        }
        .sheet(item: trashReportBinding, onDismiss: { trashReportIsPresented = false }) { report in
            TrashReportView(store: store, report: report)
                .onAppear { trashReportIsPresented = true }
        }
        .sheet(isPresented: restoreHistoryBinding) {
            RestoreHistoryView(store: store)
                .interactiveDismissDisabled(store.isRestoring)
        }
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
            store.relocation.startMonitoring()
            #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            if let index = arguments.firstIndex(of: "--scan"), arguments.indices.contains(index + 1) {
                store.scan(url: URL(fileURLWithPath: arguments[index + 1]))
            }
            #endif
        }
        // The grant is changed in System Settings, which deactivates this app.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.refreshFullDiskAccessStatus()
        }
    }

    // Each presentation owns its original token. A late dismissal from another
    // window must not dismiss a newer confirmation or result in the shared store.
    private var trashConfirmationBinding: Binding<TrashPlan?> {
        let planID = store.pendingTrashPlan?.id
        return Binding(get: {
            store.pendingTrashPlan?.id == planID ? store.pendingTrashPlan : nil
        }, set: { value in
            if value == nil, let planID { store.cancelTrashConfirmation(planID: planID) }
        })
    }

    private var trashReportBinding: Binding<TrashReport?> {
        let reportID = store.trashReport?.id
        return Binding(get: {
            guard !trashConfirmationIsPresented, store.trashReport?.id == reportID else { return nil }
            return store.trashReport
        }, set: { value in
            if value == nil, let reportID { store.dismissTrashReport(reportID: reportID) }
        })
    }

    private var restoreHistoryBinding: Binding<Bool> {
        Binding(get: {
            store.showRestoreHistory && !trashConfirmationIsPresented && !trashReportIsPresented
                && store.pendingTrashPlan == nil && store.trashReport == nil
                && !showingAbout && !store.showIssues && !store.showAccessGuide
        }, set: { value in
            if !store.isRestoring { store.showRestoreHistory = value }
        })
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
                .help("フォルダを選択（⌘O）").disabled(scanActionsDisabled)
            if store.isScanning {
                Button { store.cancelScan() } label: { Label("停止", systemImage: "stop.fill") }
                    .help("スキャンを停止（⌘.）")
                    .disabled(store.isCancelling)
            } else {
                Button { store.requestScan() } label: { Label(store.result == nil ? "スキャン開始" : "再スキャン", systemImage: "arrow.clockwise") }
                    .help("スキャン（⌘R）")
                    .disabled(scanActionsDisabled)
            }
            Button { store.exportReport() } label: {
                Label("レポートを書き出す…", systemImage: "square.and.arrow.up")
            }
            .help("解析結果をJSON形式で書き出す")
            .disabled(!store.canExportReport)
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
                Button { store.requestScan(url: FileManager.default.homeDirectoryForCurrentUser) } label: {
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
            .disabled(scanActionsDisabled)
            Section("ファイルを戻す") {
                Button { store.showRestoreHistory = true } label: {
                    Label("移動したファイルを復元…", systemImage: "arrow.uturn.backward")
                }
                .disabled(store.isTrashing || store.isRestoring || store.isExportingReport || store.pendingTrashPlan != nil || store.trashReport != nil)
            }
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
                Text(routeDescription)
                    .foregroundStyle(.secondary)
                volumeSummary
                if store.isScanning { scanProgress }
                if store.isTrashing {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text("ゴミ箱へ移動中… \(store.trashProgress.formatted()) 件処理済み")
                    }
                }
                if store.isRestoring {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text("元の場所へ復元中… \(store.restoreProgress.formatted()) 件処理済み")
                    }
                }
                if store.isExportingReport {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text("レポートを書き出しています…")
                    }
                } else if let destination = store.exportedReportURL {
                    HStack {
                        Label("レポートを保存しました", systemImage: "checkmark.circle")
                        Text(destination.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Button("Finderで表示") {
                            NSWorkspace.shared.activateFileViewerSelecting([destination])
                        }
                    }
                    .font(.callout)
                }
                if store.route == .relocation {
                    if let result = store.result, !result.issues.isEmpty || result.wasCancelled { partialNotice }
                    RelocationView(store: store, model: store.relocation)
                } else if let result = store.result {
                    if !result.issues.isEmpty || result.wasCancelled { partialNotice }
                    if store.route == .cleanup {
                        CleanupView(store: store)
                    } else {
                        resultsContent
                    }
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

    private var scanActionsDisabled: Bool {
        store.isScanning || store.isTrashing || store.isRestoring || store.isExportingReport || store.pendingTrashPlan != nil
    }

    private var routeDescription: String {
        switch store.route {
        case .overview: return "フォルダとファイルのサイズを調べ、容量の使い道を確認します。"
        case .largeFiles: return "スキャンした範囲の上位2,000ファイルを、ディスク上のサイズ順に表示します。"
        case .systemData: return "Library、キャッシュ、開発データの内訳を、実際のフォルダから確認します。"
        case .cleanup: return "利用の記録・サイズ・保存場所から、内容を確認したいファイルを探します。候補は不要と断定したものではありません。"
        case .relocation: return "接続した外付けストレージに合わせて、移動を検討できるファイルと理由を表示します。内容と保存場所をFinderで確認できます。"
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
                    if let purgeable = volume.purgeableBytes,
                       let important = volume.importantUsageAvailableBytes {
                        LabeledContent("パージ可能領域（概算）", value: "約 \(spaceString(purgeable))")
                        LabeledContent("利用可能（パージ可能領域を含む）", value: spaceString(important))
                        Text("Finderや「システム設定」は、必要に応じてmacOSが解放するキャッシュやスナップショットなどを含めた容量を表示します。パージ可能領域はmacOSの見積もりで、すぐに空くとは限りません。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    LabeledContent("総容量", value: spaceString(volume.totalBytes))
                    if let trash = store.trashEntry {
                        LabeledContent("ゴミ箱") {
                            HStack(spacing: 8) {
                                Text(trash.allocatedSizeText).monospacedDigit().help(trash.sizeHelp)
                                Button("ゴミ箱を開く") { store.openTrash() }
                                    .buttonStyle(.link)
                            }
                        }
                        Text("ゴミ箱の項目は空にするまで容量を使います。APFSのローカルスナップショットがある場合も、削除してすぐには空き容量が増えないことがあります。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let unaccounted = store.unaccountedVolumeBytes {
                        Divider()
                        LabeledContent("未集計・システム等（概算）", value: "約 \(spaceString(unaccounted))")
                        Text("ボリューム全体の使用量と解析済み容量の差です。アクセスできない領域のほか、スナップショット・管理領域・APFSの共有領域などの影響を含みます。個々のフォルダの容量や、削除で空く容量を表すものではありません。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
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
        Button { store.requestScan(url: FileManager.default.homeDirectoryForCurrentUser) } label: {
            Label("ホームフォルダをスキャン", systemImage: "magnifyingglass")
        }
        .controlSize(.large)
    }

    private var partialNotice: some View {
        GroupBox {
            HStack(alignment: .top, spacing: 12) {
                Label(store.result?.wasCancelled == true ? "中断するまでに読み取れた範囲の結果です。"
                      : store.isPartial ? "省略した項目があります。集計は読み取れた範囲の結果です。"
                      : "別のボリューム（マウントポイント）は集計から除外しました。このボリュームは最後まで解析しています。",
                      systemImage: "info.circle")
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
                    if let directory = store.currentDirectory {
                        Text(directory.allocatedSizeText).monospacedDigit()
                            .help(directory.sizeHelp)
                    }
                }
                StorageMapView(entries: store.currentDirectory?.children ?? [], selectedID: store.selectedEntryID,
                               onSelect: { store.selectedEntryID = $0.id }, onOpen: { store.navigate(to: $0) })
                    .frame(height: 225)
                Text("面積は確認できたディスク上のサイズに比例します。サイズ不明の項目は下の一覧で確認できます。ダブルクリックでフォルダを開きます。")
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
                LabeledContent("ディスク上", value: entry.allocatedSizeText)
                LabeledContent("論理サイズ", value: entry.logicalSizeText)
                if entry.isDirectory {
                    LabeledContent("ファイル数", value: entry.fileCountText)
                }
                LabeledContent("最終アクセス", value: entry.accessedAt.map { $0.formatted(.dateTime.year().month().day().hour().minute()) } ?? "不明")
                LabeledContent("更新日時", value: entry.modifiedAt.map { $0.formatted(.dateTime.year().month().day().hour().minute()) } ?? "不明")
                LabeledContent("作成日時", value: entry.createdAt.map { $0.formatted(.dateTime.year().month().day().hour().minute()) } ?? "不明")
                if entry.isDataless {
                    LabeledContent("クラウド", value: "未ダウンロード")
                    if entry.isDirectory {
                        Text("ダウンロードを避けるため、このフォルダ内は集計していません。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if entry.sizeStatus != .complete {
                    Text(entry.sizeHelp).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("インスペクタ")
            }
            Section("保存場所") {
                Text(entry.url.path).font(.callout.monospaced()).textSelection(.enabled)
            }
            if store.route == .relocation, let assessment = store.relocation.assessment(for: entry) {
                Section("移動候補の理由") {
                    ForEach(assessment.reasons, id: \.self) { Text($0) }
                    ForEach(assessment.cautions, id: \.self) { caution in
                        Label(caution, systemImage: "info.circle").foregroundStyle(.secondary)
                    }
                }
            } else if store.route == .cleanup, let group = store.cleanupFolderGroup(for: entry) {
                Section("整理の目安") {
                    Label(group.kind.title, systemImage: group.kind.symbol)
                    Text(group.kind.guidance).foregroundStyle(.secondary)
                }
            } else if store.route != .relocation, let assessment = store.cleanupAssessment(for: entry) {
                Section("整理候補の理由") {
                    ForEach(assessment.reasons, id: \.self) { Text($0) }
                    ForEach(assessment.cautions, id: \.self) { caution in
                        Label(caution, systemImage: "info.circle").foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                Text("最終アクセス日時は利用実態を完全には表しません。古さやサイズだけで不要とは判断できません。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                if entry.isDirectory && !entry.isSymbolicLink {
                    Button { store.navigate(to: entry) } label: {
                        Label("このフォルダを調べる", systemImage: "arrow.down.right")
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button { store.reveal(entry) } label: { Label("Finderで表示", systemImage: "arrow.up.forward.square") }
                if store.route != .relocation {
                    Button(role: .destructive) { store.trashSelected() } label: {
                        Label("ゴミ箱に移動…", systemImage: "trash")
                    }
                    .disabled(!store.canTrash(entry) || store.isScanning)
                }
            } footer: {
                if store.route == .relocation {
                    Text("移動する前に、関連アプリからの参照と移動先の保存条件を確認してください。")
                } else if let reason = store.trashRestriction(entry) {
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
                Text("確認済み \(result.root.fileCount.formatted()) ファイル · \(result.root.allocatedSizeText)")
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { store.presentAccessGuide() } label: {
                Label("フルディスクアクセス：\(store.fullDiskAccessStatus.title)",
                      systemImage: store.fullDiskAccessStatus.symbol)
            }
            .buttonStyle(.borderless)
            .help("アクセスの案内を開く")
            Button { showingAbout = true } label: { Label("集計方法について", systemImage: "questionmark.circle") }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("集計方法について")
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var issuesSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("スキャンの範囲とアクセス").font(.title2).accessibilityAddTraits(.isHeader)
            Text(store.shouldSuggestFullDiskAccess && !store.permissionIssues.isEmpty
                 ? "アクセス拒否・スキップ・中断した領域は、サイズに含まれない場合があります。必要な場合はフルディスクアクセスを許可してから再スキャンしてください。"
                 : "アクセス拒否・スキップ・中断した領域は、サイズに含まれない場合があります。")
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
                if store.shouldSuggestFullDiskAccess && !store.permissionIssues.isEmpty {
                    Button { openAccessGuideAfterSheet() } label: { Label("アクセスを許可する方法を見る", systemImage: "lock.shield") }
                }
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
                    Text("iCloudやDropboxなどの未ダウンロード項目を、スキャンのためにダウンロードしません。取得が必要なフォルダ内は省略し、読み取れる情報だけを集計します。")
                }
                Section("ボリュームの使用量と解析結果は別のもの") {
                    Text("上部の使用量はボリューム全体の値です。解析結果は選んだフォルダとアクセス可能な範囲の値です。APFSの共有ブロック、スナップショット、削除可能領域などにより、合計は設定アプリや実際に解放される容量と一致しないことがあります。")
                    Text("「未集計・システム等（概算）」は、ボリューム全体のスキャン終了後に使用量との差が正の場合だけ表示します。フォルダのみの解析や中断したスキャンでは表示しません。差がない場合も、読み取り不能な領域がないことを保証するものではありません。")
                }
                Section("アクセスできない場所を明示") {
                    Text("内容を確認できない項目は「サイズ不明」、一部を確認できた項目は確認済みの容量と「未集計あり」を表示します。未集計部分を0 Bとして扱ったり、全体の概算を個々のフォルダに割り当てたりしません。")
                    Text("一部のLibraryや他のアプリのデータには、macOSのフルディスクアクセスが必要です。許可後はアプリを再起動して再スキャンしてください。保護された領域の制限は解除しません。")
                }
                Section("内容を確かめてから整理") {
                    Text("「整理候補」で日時・サイズ・場所に応じた理由を確認し、必要なファイルを残してください。チェックした通常ファイルだけを、対象一覧の確認後にゴミ箱へ移動します。フォルダ・リンク・アプリの管理データなどは保護します。移動前にファイルの変更を再確認し、結果を項目別に表示します。記録されたファイルは「移動したファイルを復元…」から元の場所へ戻せます。同名の項目は上書きしません。自動削除や完全削除はありません。")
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
                    if entry.isDataless {
                        Image(systemName: "icloud").foregroundStyle(.secondary)
                            .help("未ダウンロード。取得せずに集計します。")
                            .accessibilityLabel("未ダウンロード")
                    } else if entry.isOtherVolume {
                        Image(systemName: "externaldrive").foregroundStyle(.secondary)
                            .help(entry.sizeHelp)
                            .accessibilityLabel("別のボリューム")
                    } else if !entry.isAccessible {
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                            .help(entry.sizeHelp)
                            .accessibilityLabel(entry.sizeStatus == .unknown ? "サイズ不明" : "未集計あり")
                    }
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
                VStack(alignment: .trailing, spacing: 3) {
                    Text(entry.sizeStatus == .unknown ? "サイズ不明"
                         : entry.isOtherVolume ? "別のボリューム" : spaceString(entry.allocatedSize))
                        .monospacedDigit()
                    if entry.sizeStatus == .partial {
                        Text("未集計あり").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .help(entry.sizeHelp)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(entry.allocatedSizeText)
            }.width(min: 100, ideal: 120, max: 160)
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
