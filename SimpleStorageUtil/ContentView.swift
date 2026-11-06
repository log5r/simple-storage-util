import SwiftUI
import AppKit

struct ContentView: View {
    @ObservedObject var store: StorageStore
    @State private var inspectorVisible = true
    @State private var showingAbout = false
    @State private var didHandleLaunch = false
    @State private var accessGuideAfterDismiss = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar.frame(width: 205)
                Rectangle().fill(Palette.border).frame(width: 1)
                mainContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                if inspectorVisible {
                    Rectangle().fill(Palette.border).frame(width: 1)
                    inspector.frame(width: 252)
                }
            }
            statusBar
        }
        .background(Palette.background)
        .foregroundStyle(.primary)
        .toolbar { windowToolbar }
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
        ToolbarItemGroup(placement: .primaryAction) {
            Button { store.chooseFolder() } label: { Label("フォルダを選択", systemImage: "folder.badge.plus") }
                .help("フォルダを選択（⌘O）").disabled(store.isScanning)
            if store.isScanning {
                Button { store.cancelScan() } label: { Label("停止", systemImage: "stop.fill") }
                    .help("スキャンを停止（⌘.）")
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
        VStack(alignment: .leading, spacing: 7) {
            Text("ストレージ").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.secondary).padding(.horizontal, 13).padding(.bottom, 8)
            routeButton(.overview, title: "概要", icon: "square.grid.2x2")
            routeButton(.largeFiles, title: "大きなファイル", icon: "doc.text.magnifyingglass")
            routeButton(.systemData, title: "システムデータを探る", icon: "shippingbox")
            Rectangle().fill(Palette.border).frame(height: 1).padding(.vertical, 17).padding(.horizontal, 10)
            Text("スキャンする場所").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.secondary).padding(.horizontal, 13).padding(.bottom, 6)
            locationButton("ホームフォルダ", subtitle: "自分のファイルとLibrary", icon: "house", url: FileManager.default.homeDirectoryForCurrentUser)
            locationButton("Mac全体", subtitle: "起動ディスクのデータ領域", icon: "internaldrive", url: URL(fileURLWithPath: "/System/Volumes/Data"))
            Button { store.chooseFolder() } label: {
                Label("別のフォルダ…", systemImage: "folder").font(.system(size: 12)).foregroundStyle(Palette.secondary).padding(12)
            }.buttonStyle(.borderless).disabled(store.isScanning)
            Spacer(minLength: 28)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "internaldrive.fill").foregroundStyle(Palette.secondary)
                    Text(store.volume?.name ?? "起動ディスク").font(.system(size: 11, weight: .medium)).lineLimit(1)
                }
                if let volume = store.volume, volume.totalBytes > 0 {
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Palette.raised)
                            Capsule().fill(Palette.accent).frame(width: geometry.size.width * min(1, max(0, Double(volume.totalBytes - volume.availableBytes) / Double(volume.totalBytes))))
                        }
                    }.frame(height: 4)
                    Text("\(spaceString(volume.availableBytes)) 空き / \(spaceString(volume.totalBytes))").font(.system(size: 10)).foregroundStyle(Palette.secondary)
                }
            }.padding(13).background(Palette.background.opacity(0.5), in: RoundedRectangle(cornerRadius: 10)).padding(.horizontal, 4)
            Button { store.presentAccessGuide() } label: {
                Label("アクセスを許可…", systemImage: "lock.shield").font(.system(size: 11)).foregroundStyle(.primary).padding(.horizontal, 10).padding(.top, 10)
            }.buttonStyle(.borderless)
            Button { showingAbout = true } label: {
                Label("集計とアクセスについて", systemImage: "info.circle").font(.system(size: 10)).foregroundStyle(Palette.secondary).padding(10)
            }.buttonStyle(.borderless)
        }
        .padding(.horizontal, 12).padding(.top, 27).padding(.bottom, 12)
        .background(Palette.sidebar)
    }

    private func routeButton(_ route: StorageRoute, title: String, icon: String) -> some View {
        Button {
            store.route = route
            store.selectedEntryID = nil
            store.searchText = ""
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 14)).frame(width: 18)
                Text(title).font(.system(size: 12, weight: store.route == route ? .semibold : .regular))
                Spacer(minLength: 0)
                if store.route == route { Circle().fill(Palette.accent).frame(width: 5, height: 5) }
            }
            .foregroundStyle(store.route == route ? Color.primary : Palette.secondary)
            .padding(.horizontal, 12).padding(.vertical, 12)
            .background(store.route == route ? Palette.accent.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.borderless)
            .accessibilityAddTraits(store.route == route ? .isSelected : [])
    }

    private func locationButton(_ title: String, subtitle: String, icon: String, url: URL) -> some View {
        Button {
            if url.path == "/System/Volumes/Data" { store.requestFullDiskScan() }
            else { store.scan(url: url) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon).font(.system(size: 14)).frame(width: 18).padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 12))
                    Text(subtitle).font(.system(size: 10)).foregroundStyle(Palette.secondary)
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 12).padding(.vertical, 10)
        }.buttonStyle(.borderless).disabled(store.isScanning)
    }

    private var mainContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                pageHeading
                volumeCard
                if store.isScanning { scanProgress }
                if let result = store.result {
                    if !result.issues.isEmpty || result.wasCancelled { partialBanner }
                    resultsContent
                } else if !store.isScanning {
                    welcomeContent
                }
            }
            .padding(26)
        }.background(Palette.background)
    }

    private var pageHeading: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(store.route == .overview ? "ストレージの概要" : store.route == .largeFiles ? "大きなファイル" : "システムデータを探る")
                    .font(.system(size: 25, weight: .semibold))
                Spacer()
                HStack(spacing: 5) {
                    Circle().fill(store.isScanning ? Palette.amber : store.result == nil ? Palette.secondary : Palette.accent).frame(width: 5, height: 5)
                    Text(store.isScanning ? "スキャン中" : store.result == nil ? "準備完了" : store.result?.wasCancelled == true ? "中断した結果" : store.isPartial ? "一部を解析" : "スキャン完了")
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(Palette.secondary)
                }
            }
            Text(store.route == .systemData ? "Library、キャッシュ、開発データ。容量の内訳をフォルダから確かめましょう。" : store.route == .largeFiles ? "スキャンした範囲の上位2,000ファイルを、ディスク上のサイズ順に表示します。" : "何が、どこに、どれくらい。ディスクの中身をひと目で。")
                .font(.system(size: 11)).foregroundStyle(Palette.secondary)
        }
    }

    private var volumeCard: some View {
        Surface {
            HStack(spacing: 24) {
                DiskRing(used: (store.volume?.totalBytes ?? 0) - (store.volume?.availableBytes ?? 0), total: store.volume?.totalBytes ?? 0, size: 112).padding(4)
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 7) {
                        Image(systemName: "internaldrive").foregroundStyle(Palette.secondary)
                        Text(store.volume?.name ?? "ストレージ").font(.system(size: 13, weight: .medium))
                        Spacer()
                        Text("ボリューム全体").font(.system(size: 10)).foregroundStyle(Palette.secondary)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 26) {
                        metric("使用中", bytes: store.volume.map { max(0, $0.totalBytes - $0.availableBytes) }, color: Palette.blue)
                        metric("空き容量", bytes: store.volume?.availableBytes, color: Palette.accent)
                    }
                    Rectangle().fill(Palette.border).frame(height: 1)
                    HStack(spacing: 6) {
                        Image(systemName: "scope").foregroundStyle(.primary)
                        Text("対象").foregroundStyle(Palette.secondary)
                        Text(store.rootURL.path).lineLimit(1).truncationMode(.middle)
                    }.font(.system(size: 10))
                }
            }.padding(22)
        }
    }

    private func metric(_ label: String, bytes: Int64?, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(bytes.map(spaceString) ?? "—").font(.system(size: 25, weight: .medium, design: .rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 5, height: 5)
                Text(label).font(.system(size: 10)).foregroundStyle(Palette.secondary)
            }
        }
    }

    private var scanProgress: some View {
        Surface {
            HStack(spacing: 14) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("ディスクの中を調べています…").font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text("\(store.progress.filesScanned.formatted()) ファイル · \(spaceString(store.progress.bytesScanned))").font(.system(size: 11, design: .monospaced)).foregroundStyle(.primary)
                    }
                    Text(store.progress.currentPath).font(.system(size: 10)).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.middle)
                }
            }.padding(18)
        }
    }

    private var welcomeContent: some View {
        VStack(alignment: .leading, spacing: 22) {
            Surface {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Image(systemName: "viewfinder").font(.system(size: 29, weight: .light)).foregroundStyle(.primary)
                            .frame(width: 58, height: 58).background(Palette.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
                        Spacer()
                        Text("まずは、見つけることから。").font(.system(size: 10)).foregroundStyle(Palette.secondary)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("「システムデータ」の\nその先を見てみよう。").font(.system(size: 25, weight: .medium)).lineSpacing(5)
                        Text("隠れたフォルダも、大きなファイルも。\nホームフォルダをスキャンして、容量の使い道を確かめましょう。")
                            .font(.system(size: 12)).foregroundStyle(Palette.secondary).lineSpacing(6)
                    }
                    HStack(spacing: 14) {
                        Button { store.scan(url: FileManager.default.homeDirectoryForCurrentUser) } label: { Label("ホームフォルダをスキャン", systemImage: "magnifyingglass") }.buttonStyle(AccentButtonStyle())
                        Text("ファイルの内容は読み取りません").font(.system(size: 10)).foregroundStyle(Palette.secondary)
                    }.padding(.top, 5)
                }.padding(26).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .top, spacing: 18) {
                feature("square.grid.3x3.fill", "広さでわかる", "容量をマップで可視化。\n大きな場所から探索。", Palette.accent)
                feature("eye", "隠れた内訳も", "Libraryや隠しフォルダを\n実際のサイズで表示。", Palette.blue)
                feature("arrow.uturn.backward", "確かめてから整理", "Finderで確認して、\n不要なものをゴミ箱へ。", Palette.violet)
            }
        }
    }

    private func feature(_ icon: String, _ title: String, _ text: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: icon).font(.system(size: 17)).foregroundStyle(color)
            Text(title).font(.system(size: 12, weight: .medium))
            Text(text).font(.system(size: 10)).foregroundStyle(Palette.secondary).lineSpacing(5)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 5)
    }

    private var partialBanner: some View {
        Button { store.showIssues = true } label: {
            HStack(spacing: 9) {
                Image(systemName: "exclamationmark.shield").foregroundStyle(.primary)
                Text(store.result?.wasCancelled == true ? "中断するまでに読み取れた範囲の結果です。" : "読み取れない項目があります。集計はアクセス可能な範囲です。")
                    .font(.system(size: 10)).foregroundStyle(Palette.secondary)
                Spacer()
                Text("詳細").font(.system(size: 10)).foregroundStyle(.primary)
                Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.primary)
            }.padding(12).background(Palette.amber.opacity(0.065), in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.borderless)
    }

    private var resultsContent: some View {
        VStack(alignment: .leading, spacing: 17) {
            if store.route == .overview {
                HStack(spacing: 9) {
                    Button { store.goBack() } label: { Image(systemName: "chevron.left").font(.system(size: 11)) }
                        .buttonStyle(.bordered).disabled(!store.canGoBack)
                        .accessibilityLabel("上のフォルダへ移動")
                        .help("上のフォルダへ移動（⌘↑）")
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(store.breadcrumbs) { entry in
                                Button { store.navigate(to: entry) } label: {
                                    HStack(spacing: 7) {
                                        Text(entry.name).font(.system(size: 11, weight: entry.id == store.currentDirectory?.id ? .semibold : .regular))
                                        if entry.id != store.currentDirectory?.id { Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(Palette.secondary) }
                                    }
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                    Text(spaceString(store.currentDirectory?.allocatedSize ?? 0)).font(.system(size: 13, weight: .medium, design: .rounded)).foregroundStyle(.primary)
                }
                StorageMapView(entries: store.currentDirectory?.children ?? [], selectedID: store.selectedEntryID,
                               onSelect: { store.selectedEntryID = $0.id }, onOpen: { store.navigate(to: $0) })
                    .frame(height: 225)
                HStack {
                    Label("面積はディスク上のサイズに比例", systemImage: "square.dashed").font(.system(size: 10)).foregroundStyle(Palette.secondary)
                    Spacer()
                    Text("ダブルクリックでフォルダを開く").font(.system(size: 10)).foregroundStyle(Palette.secondary)
                }.padding(.top, -8)
            } else if store.route == .systemData {
                Text("macOSの分類とは一致しません。Libraryなどの候補を実際のパスで表示しています。アプリのデータはFinderで確認してください。")
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary).lineSpacing(4)
            }
            HStack {
                Text(store.route == .overview ? "フォルダとファイル" : store.route == .largeFiles ? "サイズの大きい順" : "システムデータの候補")
                    .font(.system(size: 13, weight: .semibold))
                Text("\(store.visibleEntries.count.formatted()) 項目").font(.system(size: 10)).foregroundStyle(Palette.secondary)
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Palette.secondary)
                    TextField(store.route == .largeFiles ? "上位2,000件から絞り込む" : "名前・パスで絞り込む", text: $store.searchText)
                        .textFieldStyle(.roundedBorder)
                        .focused($searchFocused)
                        .accessibilityLabel("名前・パスで絞り込む")
                    if !store.searchText.isEmpty {
                        Button { store.searchText = ""; searchFocused = true } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("検索条件を消去")
                            .help("検索条件を消去")
                    }
                }.font(.system(size: 10)).padding(8).frame(width: 200).background(Palette.surface, in: RoundedRectangle(cornerRadius: 7))
            }
            EntryTable(store: store).frame(height: store.route == .overview ? 285 : 425)
        }
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("インスペクタ").font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.secondary)
                Spacer()
                Image(systemName: "slider.horizontal.3").font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }.padding(21)
            Rectangle().fill(Palette.border).frame(height: 1)
            if let entry = store.selectedEntry {
                selectedInspector(entry)
            } else {
                VStack(spacing: 17) {
                    Image(systemName: "cursorarrow.click.2").font(.system(size: 30, weight: .ultraLight)).foregroundStyle(Palette.secondary)
                        .frame(width: 70, height: 70).background(Palette.raised.opacity(0.5), in: RoundedRectangle(cornerRadius: 20))
                    Text("気になる項目を選択").font(.system(size: 13, weight: .medium))
                    Text("マップや一覧から項目を選ぶと、\nサイズや保存場所を確認できます。")
                        .font(.system(size: 11)).foregroundStyle(Palette.secondary).lineSpacing(6).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity).padding(.top, 95)
                Spacer()
                inspectorNote
            }
        }.background(Palette.sidebar.opacity(0.6))
    }

    private func selectedInspector(_ entry: StorageEntry) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    Image(systemName: entrySymbol(entry)).font(.system(size: 34)).foregroundStyle(entry.isDirectory ? Palette.blue : Palette.accent).padding(.top, 4)
                    Text(entry.name).font(.system(size: 17, weight: .semibold)).textSelection(.enabled).lineLimit(3)
                    Text(entry.isSymbolicLink ? "シンボリックリンク" : entry.isDirectory ? "フォルダ" : "ファイル").font(.system(size: 10)).foregroundStyle(Palette.secondary)
                }
                Text(spaceString(entry.allocatedSize)).font(.system(size: 31, weight: .light, design: .rounded)).foregroundStyle(.primary)
                VStack(spacing: 13) {
                    detailRow("ディスク上", spaceString(entry.allocatedSize))
                    detailRow("論理サイズ", spaceString(entry.logicalSize))
                    if entry.isDirectory { detailRow("ファイル数", entry.fileCount.formatted()) }
                    if let date = entry.modifiedAt { detailRow("更新日", date.formatted(.dateTime.year().month().day())) }
                    if !entry.isAccessible { detailRow("アクセス", "制限あり") }
                }
                Rectangle().fill(Palette.border).frame(height: 1)
                VStack(alignment: .leading, spacing: 8) {
                    Text("保存場所").font(.system(size: 10)).foregroundStyle(Palette.secondary)
                    Text(entry.url.path).font(.system(size: 10, design: .monospaced)).foregroundStyle(.primary).textSelection(.enabled).lineSpacing(4)
                }
                VStack(spacing: 9) {
                    if entry.isDirectory && !entry.isSymbolicLink {
                        Button { store.navigate(to: entry) } label: { Label("このフォルダを調べる", systemImage: "arrow.down.right").frame(maxWidth: .infinity) }.buttonStyle(AccentButtonStyle())
                    }
                    Button { store.reveal(entry) } label: { Label("Finderで表示", systemImage: "arrow.up.forward.square").frame(maxWidth: .infinity) }.buttonStyle(QuietButtonStyle())
                    Button(role: .destructive) { store.trashSelected() } label: { Label("ゴミ箱に移動…", systemImage: "trash").frame(maxWidth: .infinity) }
                        .buttonStyle(QuietButtonStyle()).disabled(!store.canTrash(entry) || store.isScanning)
                }
                if let reason = store.trashRestriction(entry) {
                    Label(reason, systemImage: "lock.shield").font(.system(size: 10)).foregroundStyle(Palette.secondary).lineSpacing(4)
                } else {
                    Text("移動前に確認します。空き容量を増やすには、Finderでゴミ箱を空にしてください。")
                        .font(.system(size: 10)).foregroundStyle(Palette.secondary).lineSpacing(4)
                }
            }.padding(21)
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundStyle(Palette.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }.font(.system(size: 10))
    }

    private var inspectorNote: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("データは、このMacの中に。", systemImage: "lock.shield").font(.system(size: 11, weight: .medium)).foregroundStyle(.primary)
            Text("解析はローカルで実行します。\nファイルのアップロードや\n自動削除は行いません。")
                .font(.system(size: 10)).foregroundStyle(Palette.secondary).lineSpacing(5)
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusBar: some View {
        HStack(spacing: 7) {
            Circle().fill(store.isScanning ? Palette.amber : Palette.accent).frame(width: 4, height: 4)
            Text(store.isScanning ? "ファイル情報を読み取り中" : "ローカルで解析")
            if let result = store.result {
                Text("·").padding(.horizontal, 4)
                Text("\(result.root.fileCount.formatted()) ファイル")
                Text("·").padding(.horizontal, 4)
                Text("解析済み \(spaceString(result.root.allocatedSize))")
            }
            Spacer()
            Text("ディスク上のサイズで集計")
            Button { showingAbout = true } label: { Image(systemName: "questionmark.circle") }.buttonStyle(.borderless).help("集計方法について")
                .accessibilityLabel("集計方法について")
        }
        .font(.system(size: 10)).foregroundStyle(Palette.secondary)
        .padding(.horizontal, 19).frame(height: 29)
        .background(Palette.sidebar).overlay(alignment: .top) { Rectangle().fill(Palette.border).frame(height: 1) }
    }

    private var issuesSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("スキャンの範囲とアクセス", systemImage: "exclamationmark.shield").font(.title3.weight(.semibold))
                Spacer()
                Button("閉じる") { store.showIssues = false }
                    .keyboardShortcut(.cancelAction)
            }
            Text("アクセス拒否・スキップ・中断した領域は、サイズに含まれない場合があります。必要な場合はフルディスクアクセスを許可してから再スキャンしてください。")
                .font(.system(size: 12)).foregroundStyle(Palette.secondary).lineSpacing(5)
            if store.result?.wasCancelled == true { Text("このスキャンは中断されました。表示しているサイズは途中までの集計です。").font(.system(size: 12)).foregroundStyle(.primary) }
            List(store.result?.issues ?? []) { issue in
                VStack(alignment: .leading, spacing: 5) {
                    Text(issue.path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    Text(issue.message).font(.system(size: 11)).foregroundStyle(Palette.secondary)
                }.padding(.vertical, 4)
            }.scrollContentBackground(.hidden)
            Button { openAccessGuideAfterSheet() } label: { Label("アクセスを許可する方法を見る", systemImage: "lock.shield") }.buttonStyle(AccentButtonStyle())
        }.padding(26).frame(width: 680, height: 480).background(Palette.background)
    }

    private var informationSheet: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("ストレージを正しく読み解く").font(.title3.weight(.semibold))
                Spacer()
                Button("閉じる") { showingAbout = false }
                    .keyboardShortcut(.cancelAction)
            }
            explanation("ディスク上のサイズを集計", "ファイルの割当ブロックを集計します。ハードリンクは重複計上せず、シンボリックリンクや別のボリュームは辿りません。圧縮・スパースファイルの論理サイズとは異なります。")
            explanation("ボリュームの使用量と解析結果は別のもの", "上部の使用量はボリューム全体の値です。解析結果は選んだフォルダとアクセス可能な範囲の値です。APFSの共有ブロック、スナップショット、削除可能領域などにより、合計は設定アプリや実際に解放される容量と一致しないことがあります。")
            explanation("アクセスできない場所を明示", "一部のLibraryや他のアプリのデータには、macOSのフルディスクアクセスが必要です。許可後はアプリを再起動して再スキャンしてください。保護された領域の制限は解除しません。")
            explanation("内容を確かめてから整理", "システムやアプリの重要なデータはFinderでの確認を案内します。アプリからの整理はユーザーファイルなどに限定し、確認後にゴミ箱へ移動します。自動削除や完全削除はありません。")
            Button { openAccessGuideAfterSheet() } label: { Label("アクセスを許可する方法を見る", systemImage: "lock.shield") }.buttonStyle(QuietButtonStyle())
        }.padding(28).frame(width: 600).background(Palette.background)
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

    private func explanation(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.primary)
            Text(body).font(.system(size: 11)).foregroundStyle(Palette.secondary).lineSpacing(5)
        }
    }
}

private struct EntryTable: View {
    @ObservedObject var store: StorageStore
    var body: some View {
        Table(store.visibleEntries, selection: $store.selectedEntryID) {
            TableColumn("名前") { entry in
                HStack(spacing: 9) {
                    Image(systemName: entrySymbol(entry)).foregroundStyle(entry.isDirectory ? Palette.blue : Palette.secondary).frame(width: 17)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.name).font(.system(size: 11)).lineLimit(1)
                        if store.route != .overview {
                            Text(entry.url.deletingLastPathComponent().path).font(.system(size: 10)).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    if !entry.isAccessible { Image(systemName: "lock.fill").font(.system(size: 8)).foregroundStyle(.primary) }
                    Spacer(minLength: 0)
                    if entry.isDirectory {
                        Button { store.navigate(to: entry) } label: { Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(Palette.secondary) }
                            .buttonStyle(.borderless).help("フォルダを開く")
                            .accessibilityLabel("\(entry.name)を開く")
                    }
                }.padding(.vertical, 5)
            }.width(min: 170, ideal: 280)
            TableColumn("ディスク上 ↓") { entry in
                Text(spaceString(entry.allocatedSize)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .trailing)
            }.width(min: 85, ideal: 100, max: 120)
            TableColumn("更新日") { entry in
                Text(entry.modifiedAt.map { $0.formatted(.dateTime.year().month().day()) } ?? "—")
                    .font(.system(size: 10)).foregroundStyle(Palette.secondary)
            }.width(min: 80, ideal: 92, max: 110)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let entry = store.visibleEntries.first(where: { $0.id == id }) {
                Button("Finderで表示") { store.reveal(entry) }
                if entry.isDirectory { Button("フォルダを開く") { store.navigate(to: entry) } }
                Divider()
                Button("ゴミ箱に移動…") { store.selectedEntryID = id; store.trashSelected() }.disabled(!store.canTrash(entry) || store.isScanning)
            }
        } primaryAction: { ids in
            if let id = ids.first, let entry = store.visibleEntries.first(where: { $0.id == id }) {
                if entry.isDirectory { store.navigate(to: entry) } else { store.selectedEntryID = id }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.border))
        .overlay {
            if store.visibleEntries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.system(size: 22))
                    Text(store.searchText.isEmpty ? "表示できる項目がありません" : "一致する項目がありません").font(.system(size: 12))
                }.foregroundStyle(Palette.secondary).allowsHitTesting(false)
            }
        }
    }
}
