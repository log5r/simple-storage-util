import AppKit
import Combine
import Foundation

/// The three ways to explore a scan. All figures come from the same file inventory.
enum StorageRoute: String, CaseIterable, Identifiable {
    case overview, largeFiles, systemData

    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: return "ストレージを探索"
        case .largeFiles: return "大きなファイル"
        case .systemData: return "システムデータの内訳"
        }
    }
    var icon: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .largeFiles: return "doc.text.magnifyingglass"
        case .systemData: return "externaldrive.badge.gearshape"
        }
    }
}

private struct IndexedScan: Sendable {
    let result: ScanResult
    let entries: [String: StorageEntry]
    let largestFiles: [StorageEntry]
    let systemData: [StorageEntry]

    static func build(_ result: ScanResult) -> IndexedScan {
        var entries: [String: StorageEntry] = [:]
        var files: [StorageEntry] = []
        var candidates: [StorageEntry] = []
        var pending = [result.root]
        while let entry = pending.popLast() {
            entries[entry.id] = entry
            if entry.isDirectory {
                if isSystemDataLocation(entry.url) { candidates.append(entry) }
                pending.append(contentsOf: entry.children)
            } else if !entry.isSymbolicLink {
                files.append(entry)
            }
        }
        files.sort(by: sizeOrder)
        // Each candidate is a distinct location; ancestors would count the same bytes twice.
        candidates.sort { $0.url.path.count < $1.url.path.count }
        var distinct: [StorageEntry] = []
        for candidate in candidates {
            if !distinct.contains(where: { candidate.url.path.hasPrefix($0.url.path + "/") }) {
                distinct.append(candidate)
            }
        }
        return IndexedScan(result: result, entries: entries,
                           largestFiles: Array(files.prefix(2_000)),
                           systemData: distinct.sorted(by: sizeOrder))
    }

    static func sizeOrder(_ lhs: StorageEntry, _ rhs: StorageEntry) -> Bool {
        if lhs.allocatedSize != rhs.allocatedSize { return lhs.allocatedSize > rhs.allocatedSize }
        return lhs.url.path.localizedStandardCompare(rhs.url.path) == .orderedAscending
    }

    private static func isSystemDataLocation(_ url: URL) -> Bool {
        var path = url.standardizedFileURL.path
        if path.hasPrefix("/System/Volumes/Data/") {
            path.removeFirst("/System/Volumes/Data".count)
        }
        // Foundation can standardize /private/var and /private/tmp to their aliases.
        if path == "/var" || path.hasPrefix("/var/") { path = "/private" + path }
        if path == "/tmp" || path.hasPrefix("/tmp/") { path = "/private" + path }
        let systemLocations = [
            "/Library/Caches", "/Library/Logs", "/Library/Developer",
            "/Library/Application Support", "/Library/Updates",
            "/private/var/folders", "/private/var/log", "/private/var/vm",
            "/private/var/db", "/private/var/tmp", "/private/tmp"
        ]
        if systemLocations.contains(path) { return true }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let libraryLocations = [
            "Caches", "Logs", "Developer", "Application Support", "Containers",
            "Group Containers", "Mail", "Messages", "Metadata", "Saved Application State"
        ]
        return libraryLocations.contains { path == home + "/Library/" + $0 }
    }
}

@MainActor
final class StorageStore: ObservableObject {
    @Published var rootURL = FileManager.default.homeDirectoryForCurrentUser
    @Published private(set) var volume: VolumeInfo?
    @Published private(set) var result: ScanResult?
    @Published private(set) var progress = ScanProgress(filesScanned: 0, bytesScanned: 0, currentPath: "")
    @Published private(set) var isScanning = false
    @Published private(set) var isCancelling = false
    @Published private(set) var isTrashing = false
    @Published var selectedEntryID: String?
    @Published var currentDirectoryID: String?
    @Published var searchText = ""
    @Published var route: StorageRoute = .overview {
        didSet {
            if oldValue != route {
                selectedEntryID = nil
                searchText = ""
            }
        }
    }
    @Published var errorMessage: String?
    @Published var showIssues = false
    @Published var showAccessGuide = false
    @Published private(set) var hasOpenedAccessSettings = false
    @Published private(set) var accessGuideForFullDiskScan = false
    @Published private(set) var largestFiles: [StorageEntry] = []
    @Published private(set) var systemDataEntries: [StorageEntry] = []

    private var entryIndex: [String: StorageEntry] = [:]
    private var scanTask: Task<IndexedScan, Never>?
    private var scanID = UUID()
    private var hasAutomaticallyPresentedAccessGuide = false

    init() {
        volume = VolumeInfo.read(at: rootURL)
    }

    deinit { scanTask?.cancel() }

    var selectedEntry: StorageEntry? {
        selectedEntryID.flatMap { entryIndex[$0] }
    }

    var currentDirectory: StorageEntry? {
        currentDirectoryID.flatMap { entryIndex[$0] } ?? result?.root
    }

    var breadcrumbs: [StorageEntry] {
        guard let root = result?.root, let current = currentDirectory else { return [] }
        var chain = [current]
        var path = current.url.deletingLastPathComponent().path
        while current.id != root.id, path != "/", path.count >= root.url.path.count {
            if let ancestor = entryIndex[path] { chain.append(ancestor) }
            if path == root.url.path { break }
            path = URL(fileURLWithPath: path).deletingLastPathComponent().path
        }
        if chain.last?.id != root.id { chain.append(root) }
        return chain.reversed()
    }

    var visibleEntries: [StorageEntry] {
        let entries: [StorageEntry]
        switch route {
        case .overview: entries = currentDirectory?.children ?? []
        case .largeFiles: entries = largestFiles
        case .systemData: entries = systemDataEntries
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return entries }
        return entries.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.url.path.localizedCaseInsensitiveContains(query)
        }
    }

    var hasResults: Bool { result != nil }
    var scannedBytes: Int64 { result?.root.allocatedSize ?? progress.bytesScanned }
    var scannedFiles: Int { result?.root.fileCount ?? progress.filesScanned }
    var isPartial: Bool { result.map { $0.wasCancelled || !$0.issues.isEmpty } ?? false }
    var canGoBack: Bool { currentDirectory?.id != result?.root.id && currentDirectory != nil }
    var systemDataBytes: Int64 { systemDataEntries.reduce(0) { $0 + $1.allocatedSize } }
    /// A denial can come from privacy controls or ordinary filesystem permissions.
    /// This is evidence from the last scan, not a claim about global authorization.
    var permissionIssues: [ScanIssue] { result?.issues.filter { $0.kind == .permissionDenied } ?? [] }

    func scan(url: URL? = nil) {
        scanTask?.cancel()
        let destination = Self.scanDestination(for: url ?? rootURL)
        let changedRoot = destination.path != rootURL.path
        rootURL = destination
        volume = VolumeInfo.read(at: destination)
        selectedEntryID = nil
        if changedRoot {
            result = nil
            entryIndex.removeAll()
            largestFiles = []
            systemDataEntries = []
            currentDirectoryID = nil
            searchText = ""
        }
        isScanning = true
        isCancelling = false
        errorMessage = nil
        progress = ScanProgress(filesScanned: 0, bytesScanned: 0, currentPath: destination.path)
        let identifier = UUID()
        scanID = identifier
        let reportProgress: @Sendable (ScanProgress) -> Void = { [weak self] update in
            guard let self else { return }
            Task { @MainActor in
                guard self.scanID == identifier, self.isScanning else { return }
                self.progress = update
            }
        }
        let worker = Task.detached(priority: .userInitiated) {
            let scanned = await StorageScanner.scan(url: destination, progress: reportProgress)
            return IndexedScan.build(scanned)
        }
        scanTask = worker
        Task { [weak self] in
            let indexed = await worker.value
            guard let self, self.scanID == identifier else { return }
            self.entryIndex = indexed.entries
            self.largestFiles = indexed.largestFiles
            self.systemDataEntries = indexed.systemData
            self.result = indexed.result
            if self.currentDirectoryID.flatMap({ indexed.entries[$0] }) == nil {
                self.currentDirectoryID = indexed.result.root.id
            }
            self.volume = VolumeInfo.read(at: destination)
            self.isScanning = false
            self.isCancelling = false
            self.scanTask = nil
            if !self.permissionIssues.isEmpty, !self.hasAutomaticallyPresentedAccessGuide,
               !self.showIssues, !self.showAccessGuide {
                self.hasAutomaticallyPresentedAccessGuide = true
                self.presentAccessGuide()
            }
        }
    }

    /// On modern macOS the writable Data volume holds user files, apps and caches.
    /// Scanning the sealed system root would omit that separately mounted volume.
    nonisolated static func scanDestination(for url: URL) -> URL {
        let normalized = url.standardizedFileURL
        let dataVolume = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)
        if normalized.path == "/", FileManager.default.fileExists(atPath: dataVolume.path) {
            return dataVolume
        }
        return normalized
    }

    func cancelScan() {
        guard isScanning else { return }
        isCancelling = true
        scanTask?.cancel()
    }

    func chooseFolder() {
        requestFolderAccess(for: rootURL)
    }

    func requestFolderAccess(for proposedURL: URL? = nil) {
        let panel = NSOpenPanel()
        panel.title = "フォルダへのアクセスを許可"
        panel.prompt = "選択して分析"
        panel.message = "分析したいフォルダを選択してください。選択した範囲へのアクセスをmacOSに要求し、読み取れる項目を分析します。起動ディスク全体の分析にはフルディスクアクセスが必要な場合があります。"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        let proposedDirectory = proposedURL ?? rootURL
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: proposedDirectory.path, isDirectory: &isDirectory)
        panel.directoryURL = isDirectory.boolValue ? proposedDirectory : proposedDirectory.deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url {
            showAccessGuide = false
            accessGuideForFullDiskScan = false
            route = .overview
            scan(url: url)
        }
    }

    func presentAccessGuide() {
        accessGuideForFullDiskScan = false
        showAccessGuide = true
    }

    func requestFullDiskScan() {
        accessGuideForFullDiskScan = true
        showAccessGuide = true
    }

    func scanFullDisk() {
        showAccessGuide = false
        accessGuideForFullDiskScan = false
        route = .overview
        scan(url: Self.scanDestination(for: URL(fileURLWithPath: "/", isDirectory: true)))
    }

    func revealApplication() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func navigate(to entry: StorageEntry) {
        guard entry.isDirectory, !entry.isSymbolicLink else {
            selectedEntryID = entry.id
            return
        }
        route = .overview
        currentDirectoryID = entry.id
        selectedEntryID = nil
        searchText = ""
    }

    func goBack() {
        guard canGoBack, let parent = breadcrumbs.dropLast().last else { return }
        navigate(to: parent)
    }

    func navigateUp() { goBack() }

    func reveal(_ entry: StorageEntry) {
        NSWorkspace.shared.activateFileViewerSelecting([entry.url])
    }

    func revealSelected() {
        if let entry = selectedEntry { reveal(entry) }
    }

    func copyPath(_ entry: StorageEntry) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.url.path, forType: .string)
    }

    func openFullDiskAccess() {
        let destinations = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles",
            "x-apple.systempreferences:com.apple.preference.security",
            "x-apple.systempreferences:"
        ]
        for destination in destinations {
            if let url = URL(string: destination), NSWorkspace.shared.open(url) {
                hasOpenedAccessSettings = true
                errorMessage = nil
                return
            }
        }
        errorMessage = "システム設定を開けませんでした。Appleメニューから「システム設定」→「プライバシーとセキュリティ」→「フルディスクアクセス」を開いてください。"
    }

    func canTrash(_ entry: StorageEntry) -> Bool { trashRestriction(entry) == nil }

    func trashRestriction(_ entry: StorageEntry) -> String? {
        if isTrashing { return "ゴミ箱への移動が完了するまでお待ちください。" }
        if isScanning { return "分析の完了後に操作できます。" }
        if entry.id == result?.root.id { return "分析対象のフォルダ自体は移動できません。" }
        if !entry.isAccessible { return "アクセスできない項目は移動できません。Finderで確認してください。" }
        if entry.isSymbolicLink { return "リンクはFinderで確認してください。" }
        return Self.pathTrashRestriction(entry.url)
    }

    /// Deliberately narrow: cleanup is available for personal content and user caches/logs.
    /// System folders and application databases are always reviewed in Finder.
    nonisolated static func pathTrashRestriction(_ url: URL,
                                                 homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let normalized = url.standardizedFileURL
        let canonical = normalized.resolvingSymlinksInPath()
        let dataPrefix = "/System/Volumes/Data"
        // Foundation resolves APFS firmlinks to the shorter /Users spelling.
        // Permit exactly that alias, with matching inode/device, not arbitrary links.
        let isVerifiedDataAlias = normalized.path.hasPrefix(dataPrefix + "/")
            && canonical.path == String(normalized.path.dropFirst(dataPrefix.count))
            && fileIdentity(at: normalized) != nil
            && fileIdentity(at: normalized) == fileIdentity(at: canonical)
        guard canonical.path == normalized.path || isVerifiedDataAlias else {
            return "リンクを含む場所はFinderで確認してください。"
        }
        let home = homeDirectory.standardizedFileURL
        var homes = [home]
        // A whole-disk scan uses the Data mount's spelling of the same home.
        // Accept that spelling only after verifying the actual directory identity.
        if !home.path.hasPrefix("/System/Volumes/Data/") {
            let dataHome = URL(fileURLWithPath: "/System/Volumes/Data" + home.path, isDirectory: true)
            if let identity = fileIdentity(at: home), identity == fileIdentity(at: dataHome) {
                homes.append(dataHome)
            }
        }
        let allowedRoots = ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Library/Caches", "Library/Logs"]
        let allowed = homes.contains { directory in
            allowedRoots.contains { normalized.path.hasPrefix(directory.appendingPathComponent($0).path + "/") }
        }
        guard allowed else {
            return "保護された場所です。内容を確認するにはFinderで表示してください。"
        }
        do {
            let values = try normalized.resourceValues(forKeys: [.isSymbolicLinkKey, .isUbiquitousItemKey])
            if values.isSymbolicLink == true { return "リンクはFinderで確認してください。" }
            if values.isUbiquitousItem == true {
                return "iCloudの項目はほかのデバイスにも影響するため、Finderで整理してください。"
            }
            guard FileManager.default.fileExists(atPath: normalized.path) else {
                return "この項目は見つかりません。もう一度分析してください。"
            }
        } catch {
            return "この項目の状態を確認できません。もう一度分析してください。"
        }
        return nil
    }

    private nonisolated static func fileIdentity(at url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else { return nil }
        return "\(device):\(inode)"
    }

    func trashSelected() {
        guard let entry = selectedEntry else { return }
        if let reason = trashRestriction(entry) {
            errorMessage = reason
            return
        }
        guard let originalIdentity = Self.fileIdentity(at: entry.url) else {
            errorMessage = "この項目の状態を確認できません。もう一度分析してください。"
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "「\(entry.name)」をゴミ箱に移動しますか？"
        alert.informativeText = "\(entry.url.path)\n\n使用中のアプリを閉じ、不要な項目であることを確認してください。空き容量が増えるのはゴミ箱を空にした後です。"
        alert.addButton(withTitle: "ゴミ箱に移動")
        alert.addButton(withTitle: "キャンセル")
        alert.buttons[1].keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        // Recheck after the modal: the item or one of its parents may have changed.
        if let reason = trashRestriction(entry) {
            errorMessage = reason
            return
        }
        guard Self.fileIdentity(at: entry.url) == originalIdentity else {
            errorMessage = "確認中に項目が変更されました。もう一度分析してください。"
            return
        }
        isTrashing = true
        NSWorkspace.shared.recycle([entry.url]) { [weak self] _, error in
            guard let self else { return }
            Task { @MainActor in
                self.isTrashing = false
                if let error {
                    self.errorMessage = "ゴミ箱へ移動できませんでした。\n\(error.localizedDescription)"
                } else {
                    self.selectedEntryID = nil
                    self.scan()
                }
            }
        }
    }
}
