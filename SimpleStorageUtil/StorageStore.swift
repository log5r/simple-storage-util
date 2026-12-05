import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers
import WidgetKit

/// All routes use the same point-in-time file inventory.
enum StorageRoute: String, CaseIterable, Identifiable {
    case overview, largeFiles, cleanup, relocation, systemData

    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: return "ストレージを探索"
        case .largeFiles: return "大きなファイル"
        case .cleanup: return "整理候補"
        case .relocation: return "外付けへの移動候補"
        case .systemData: return "システムデータの内訳"
        }
    }
    var icon: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .largeFiles: return "doc.text.magnifyingglass"
        case .cleanup: return "checklist"
        case .relocation: return "externaldrive.badge.plus"
        case .systemData: return "shippingbox"
        }
    }
}

struct TrashOutcome: Identifiable {
    let id: String
    let name: String
    let path: String
    let trashURL: URL?
    let message: String?
}

struct TrashReport: Identifiable {
    let id = UUID()
    let outcomes: [TrashOutcome]
    var successCount: Int { outcomes.filter { $0.trashURL != nil }.count }
    var failureCount: Int { outcomes.count - successCount }
}

struct RestoreOutcome: Identifiable {
    let id: UUID
    let originalURL: URL
    let succeeded: Bool
    let message: String
}

private struct CleanupIndex: Sendable {
    let entries: [StorageEntry]
    /// Parallel to `entries`.
    let categories: [CleanupCategories]

    static func build(files: [StorageEntry], settings: CleanupSettings, now: Date, home: URL) -> CleanupIndex {
        (try? LocalFileAccess.live.withoutMaterializing {
            buildFromLocalMetadata(files: files, settings: settings, now: now,
                                   context: CleanupContext(homeDirectory: home))
        }) ?? CleanupIndex(entries: [], categories: [])
    }

    private static func buildFromLocalMetadata(files: [StorageEntry], settings: CleanupSettings,
                                               now: Date, context: CleanupContext) -> CleanupIndex {
        var entries: [StorageEntry] = []
        var categories: [CleanupCategories] = []
        for entry in files {
            if Task.isCancelled { break }
            if var found = CleanupPolicy.assess(entry, settings: settings, now: now, context: context)?.categories {
                // Only candidates pay for the path. Files the app would refuse to
                // move must not crowd movable ones out of the displayed rows.
                if TrashSafety.capturedRestriction(path: entry.path, snapshot: entry.snapshot,
                                                   homePath: context.homePath) != nil {
                    found.insert(.restricted)
                }
                entries.append(entry)
                categories.append(found)
            }
        }
        return CleanupIndex(entries: entries, categories: categories)
    }
}

/// The rows to show, and how many candidates matched in total.
private struct CleanupMatches: Sendable {
    let visible: [StorageEntry]
    let count: Int
    /// Matching candidates left out because the app would refuse to move them.
    let hiddenRestrictedCount: Int

    static func build(entries: [StorageEntry], categories: [CleanupCategories],
                      filter: CleanupFilter, query: String, includesRestricted: Bool) -> CleanupMatches {
        var visible: [StorageEntry] = []
        var count = 0
        var hidden = 0
        for (entry, category) in zip(entries, categories) {
            if Task.isCancelled { break }
            guard category.matches(filter) else { continue }
            guard query.isEmpty || entry.name.localizedCaseInsensitiveContains(query)
                || entry.path.localizedCaseInsensitiveContains(query) else { continue }
            if !includesRestricted && category.contains(.restricted) {
                hidden += 1
                continue
            }
            count += 1
            if visible.count < StorageStore.displayedRowLimit { visible.append(entry) }
        }
        return CleanupMatches(visible: visible, count: count, hiddenRestrictedCount: hidden)
    }
}

private struct CleanupDisplayEligibility {
    let reason: String?
}

private struct IndexedScan: Sendable {
    let result: ScanResult
    let largestFiles: [StorageEntry]
    let allFiles: [StorageEntry]
    let systemData: [StorageEntry]
    let folderGroups: [CleanupFolderGroup]
    let widgetCategories: StorageCategorySnapshot?

    /// `homePath` is `CleanupContext.homePath`, derived once for the whole walk.
    static func build(_ result: ScanResult, homePath: String) -> IndexedScan {
        var files: [StorageEntry] = []
        var candidates: [StorageEntry] = []
        var pending = [result.root]
        let homeLibraryLocations = Set(libraryLocations.map { homePath + "/Library/" + $0 } + [homePath + "/.Trash"])
        while let entry = pending.popLast() {
            if entry.isDirectory {
                if isSystemDataLocation(entry.path, homeLocations: homeLibraryLocations) { candidates.append(entry) }
                pending.append(contentsOf: entry.children.reversed())
            } else if !entry.isSymbolicLink {
                files.append(entry)
            }
        }
        // Equal sizes are common and building paths to compare them dominated
        // indexing, so ties keep the tree order the walk above produced.
        let order = files.indices.sorted {
            let (lhs, rhs) = (files[$0].allocatedSize, files[$1].allocatedSize)
            return lhs == rhs ? $0 < $1 : lhs > rhs
        }
        files = order.map { files[$0] }
        // Each candidate is a distinct location; ancestors would count the same bytes twice.
        candidates.sort { $0.path.count < $1.path.count }
        var distinct: [StorageEntry] = []
        for candidate in candidates {
            if !distinct.contains(where: { candidate.path.hasPrefix($0.path + "/") }) {
                distinct.append(candidate)
            }
        }
        return IndexedScan(result: result,
                           largestFiles: Array(files.prefix(StorageStore.displayedRowLimit)),
                           allFiles: files,
                           systemData: distinct.sorted(by: sizeOrder),
                           folderGroups: CleanupFolderPolicy.groups(in: result.root, homePath: homePath),
                           widgetCategories: VolumeInfo.read(at: result.root.url).flatMap {
                               StorageCategoryAnalyzer.snapshot(result: result, volume: $0)
                           })
    }

    static func sizeOrder(_ lhs: StorageEntry, _ rhs: StorageEntry) -> Bool {
        if lhs.allocatedSize != rhs.allocatedSize { return lhs.allocatedSize > rhs.allocatedSize }
        return lhs.id < rhs.id
    }

    private static let libraryLocations = [
        "Caches", "Logs", "Developer", "Application Support", "Containers",
        "Group Containers", "Mail", "Messages", "Metadata", "Saved Application State"
    ]

    private static func isSystemDataLocation(_ scannedPath: String, homeLocations: Set<String>) -> Bool {
        // The scanner already normalized these paths. Re-standardizing them
        // here could access cloud directories after its protection has ended.
        var path = scannedPath
        if path.hasPrefix("/System/Volumes/Data/") {
            path.removeFirst("/System/Volumes/Data".count)
        }
        // Home locations share the scanner's spelling of the home folder, so
        // compare them before rewriting system aliases. Deleted files stay in
        // ~/.Trash, using space, until the Trash is emptied.
        if homeLocations.contains(path) { return true }
        // Foundation can standardize /private/var and /private/tmp to their aliases.
        if path == "/var" || path.hasPrefix("/var/") { path = "/private" + path }
        if path == "/tmp" || path.hasPrefix("/tmp/") { path = "/private" + path }
        let systemLocations = [
            "/Library/Caches", "/Library/Logs", "/Library/Developer",
            "/Library/Application Support", "/Library/Updates",
            "/private/var/folders", "/private/var/log", "/private/var/vm",
            "/private/var/db", "/private/var/tmp", "/private/tmp"
        ]
        return systemLocations.contains(path)
    }
}

@MainActor
final class StorageStore: ObservableObject {
    let relocation: RelocationStore
    private var relocationObservation: AnyCancellable?
    /// SwiftUI Table builds state for every row up front and takes minutes at
    /// millions of rows. Lists are sorted by size, so this keeps the largest items.
    nonisolated static let displayedRowLimit = 2_000
    /// Filtering this many candidates takes under a frame, so typing needs no progress UI.
    private nonisolated static let synchronousFilterLimit = 5_000

    @Published var rootURL = FileManager.default.homeDirectoryForCurrentUser
    @Published private(set) var volume: VolumeInfo?
    @Published private(set) var result: ScanResult? {
        didSet {
            resolvedSelection = nil
            resolvedDirectory = nil
        }
    }
    @Published private(set) var progress = ScanProgress(filesScanned: 0, bytesScanned: 0, currentPath: "")
    @Published private(set) var isScanning = false
    @Published private(set) var isCancelling = false
    @Published private(set) var isTrashing = false
    @Published private(set) var isRestoring = false
    @Published private(set) var isExportingReport = false
    @Published private(set) var exportedReportURL: URL?
    @Published var selectedEntryID: String?
    @Published var currentDirectoryID: String?
    @Published var searchText = "" {
        didSet {
            if oldValue != searchText {
                clearCleanupSelection()
                refreshVisibleCleanupEntries()
                relocation.searchText = searchText
            }
        }
    }
    @Published var route: StorageRoute = .overview {
        didSet {
            if oldValue != route {
                selectedEntryID = nil
                searchText = ""
                clearCleanupSelection()
            }
        }
    }
    @Published var errorMessage: String?
    @Published var showIssues = false
    @Published var showAccessGuide = false
    @Published private(set) var hasOpenedAccessSettings = false
    @Published private(set) var accessGuideForFullDiskScan = false
    @Published private(set) var fullDiskAccessStatus: FullDiskAccessStatus = .unknown
    @Published private(set) var largestFiles: [StorageEntry] = []
    @Published private(set) var systemDataEntries: [StorageEntry] = []
    @Published var cleanupSettings = CleanupSettings() {
        didSet {
            guard oldValue != cleanupSettings else { return }
            clearCleanupSelection()
            rebuildCleanupCandidates()
        }
    }
    @Published var cleanupFilter: CleanupFilter = .all {
        didSet {
            if oldValue != cleanupFilter {
                clearCleanupSelection()
                refreshVisibleCleanupEntries()
            }
        }
    }
    /// Files the app would refuse to move are hidden by default so that they
    /// cannot push movable candidates out of the displayed rows.
    @Published var showsRestrictedCleanupCandidates = false {
        didSet {
            if oldValue != showsRestrictedCleanupCandidates {
                clearCleanupSelection()
                refreshVisibleCleanupEntries()
            }
        }
    }
    @Published private(set) var hiddenRestrictedCleanupCount = 0
    @Published var cleanupScope: CleanupScope = .files {
        didSet {
            if oldValue != cleanupScope {
                selectedEntryID = nil
                clearCleanupSelection()
            }
        }
    }
    /// Recognized cache, development and backup folders, largest first.
    @Published private(set) var cleanupFolderGroups: [CleanupFolderGroup] = []
    @Published private(set) var cleanupEntries: [StorageEntry] = []
    /// At most `displayedRowLimit` rows. `matchingCleanupCount` is the full total.
    @Published private(set) var visibleCleanupEntries: [StorageEntry] = []
    @Published private(set) var matchingCleanupCount = 0
    @Published private(set) var isEvaluatingCleanup = false
    @Published private(set) var selectedCleanupIDs = Set<String>()
    @Published private(set) var pendingTrashPlan: TrashPlan?
    @Published private(set) var trashReport: TrashReport?
    @Published private(set) var trashProgress = 0
    @Published var showRestoreHistory = false
    @Published private(set) var restoreRecords: [RestoreRecord] = []
    @Published private(set) var restoreOutcomes: [RestoreOutcome] = []
    @Published private(set) var restoreProgress = 0
    @Published private(set) var restoreHistoryError: String?

    private var allFiles: [StorageEntry] = []
    /// Parallel to `cleanupEntries`.
    private var cleanupCategories: [CleanupCategories] = []
    private var selectedCleanupEntries: [String: StorageEntry] = [:]
    // Views read these many times per update, and a lookup scans whole directories.
    private var resolvedSelection: (id: String, entry: StorageEntry?)?
    private var resolvedDirectory: (id: String, chain: [StorageEntry])?
    private var cleanupDisplayEligibility: [String: CleanupDisplayEligibility] = [:]
    private var cleanupTask: Task<CleanupIndex, Never>?
    private var cleanupFilterTask: Task<CleanupMatches, Never>?
    private var cleanupID = UUID()
    private let homeDirectory: URL
    private let cleanupContext: CleanupContext
    private let restoreJournal: RestoreJournal
    private var unsavedRestoreRecords: [UUID: RestoreRecord] = [:]
    private var restoredRecordIDs = Set<UUID>()
    /// Used only to simulate OS results in state tests. Production uses TrashExecutor.
    private let recycle: (@MainActor (URL) async -> TrashRecycleResult)?
    private var scanTask: Task<IndexedScan, Never>?
    private var scanID = UUID()
    private var hasAutomaticallyPresentedAccessGuide = false
    private let checkFullDiskAccess: () -> FullDiskAccessStatus
    private let confirmScanWithoutFullDiskAccess: @MainActor () -> FullDiskAccessScanWarning.Decision
    private let openSystemSettings: (URL) -> Bool
    private let readVolume: (URL) -> VolumeInfo?
    private let writeReport: @Sendable (ScanResult, URL) throws -> Void

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
         recycle: (@MainActor (URL) async -> TrashRecycleResult)? = nil,
         restoreJournalURL: URL? = nil,
         checkFullDiskAccess: (() -> FullDiskAccessStatus)? = nil,
         confirmScanWithoutFullDiskAccess: @escaping @MainActor () -> FullDiskAccessScanWarning.Decision = {
             FullDiskAccessScanWarning.confirm()
         },
         openSystemSettings: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         readVolume: @escaping (URL) -> VolumeInfo? = { VolumeInfo.read(at: $0) },
         writeReport: @escaping @Sendable (ScanResult, URL) throws -> Void = {
             try StorageReport.write(result: $0, to: $1)
         }) {
        self.homeDirectory = homeDirectory
        self.cleanupContext = (try? LocalFileAccess.live.withoutMaterializing {
            CleanupContext(homeDirectory: homeDirectory)
        }) ?? CleanupContext(homeDirectory: URL(fileURLWithPath: homeDirectory.path))
        self.relocation = RelocationStore(homeDirectory: homeDirectory)
        self.recycle = recycle
        self.readVolume = readVolume
        self.writeReport = writeReport
        self.checkFullDiskAccess = checkFullDiskAccess ?? { FullDiskAccessProbe.check(homeDirectory: homeDirectory) }
        self.confirmScanWithoutFullDiskAccess = confirmScanWithoutFullDiskAccess
        self.openSystemSettings = openSystemSettings
        self.restoreJournal = RestoreJournal(url: restoreJournalURL ?? homeDirectory
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.log5.StorageScope", isDirectory: true)
            .appendingPathComponent("restore-history.json"))
        do {
            restoreRecords = try restoreJournal.load()
        } catch {
            restoreHistoryError = "復元履歴を読み込めませんでした。履歴を保護するため、ゴミ箱への移動は停止しています。\n\(error.localizedDescription)"
        }
        rootURL = homeDirectory
        volume = readVolume(rootURL)
        refreshFullDiskAccessStatus()
        relocation.onInvalidate = { [weak self] in
            guard let self, self.route == .relocation else { return }
            self.selectedEntryID = nil
        }
        relocationObservation = relocation.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
    }

    deinit {
        scanTask?.cancel()
        cleanupTask?.cancel()
        cleanupFilterTask?.cancel()
    }

    var selectedEntry: StorageEntry? {
        guard let id = selectedEntryID else { return nil }
        if let resolved = resolvedSelection, resolved.id == id { return resolved.entry }
        let entry = entryChain(toID: id).last
        resolvedSelection = (id, entry)
        return entry
    }

    var currentDirectory: StorageEntry? {
        currentDirectoryChain.last ?? result?.root
    }

    var breadcrumbs: [StorageEntry] {
        guard let root = result?.root else { return [] }
        let chain = currentDirectoryChain
        return chain.isEmpty ? [root] : chain
    }

    private var currentDirectoryChain: [StorageEntry] {
        guard let id = currentDirectoryID else { return [] }
        if let resolved = resolvedDirectory, resolved.id == id { return resolved.chain }
        let chain = entryChain(toID: id)
        resolvedDirectory = (id, chain)
        return chain
    }

    /// The entries from the root down to `id`, or empty when the scan doesn't contain it.
    /// Checks bytes as well because String equality matches differently normalized names.
    private func entryChain(toID id: String) -> [StorageEntry] {
        guard let root = result?.root else { return [] }
        let rootPath = root.path
        if id == rootPath { return [root] }
        let prefix = rootPath == "/" ? rootPath : rootPath + "/"
        guard id.utf8.starts(with: prefix.utf8) else { return [] }
        var chain = [root]
        var current = root
        for component in id.utf8.dropFirst(prefix.utf8.count).split(separator: UInt8(ascii: "/")) {
            let name = String(Substring(component))
            guard let next = current.children.first(where: { $0.name == name && $0.name.utf8.elementsEqual(component) }) else {
                return []
            }
            chain.append(next)
            current = next
        }
        return chain
    }

    var visibleEntries: [StorageEntry] {
        let entries: [StorageEntry]
        switch route {
        case .overview: entries = currentDirectory?.children ?? []
        case .largeFiles: entries = largestFiles
        case .cleanup:
            return cleanupScope == .files ? visibleCleanupEntries : visibleCleanupFolderGroups.map(\.entry)
        case .relocation: return relocation.visibleCandidates.map(\.entry)
        case .systemData: entries = systemDataEntries
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return entries }
        return entries.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.path.localizedCaseInsensitiveContains(query)
        }
    }

    var visibleCleanupFolderGroups: [CleanupFolderGroup] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let groups = query.isEmpty ? cleanupFolderGroups : cleanupFolderGroups.filter {
            $0.kind.title.localizedCaseInsensitiveContains(query)
                || $0.entry.name.localizedCaseInsensitiveContains(query)
                || $0.entry.path.localizedCaseInsensitiveContains(query)
        }
        return Array(groups.prefix(Self.displayedRowLimit))
    }

    func cleanupFolderGroup(for entry: StorageEntry) -> CleanupFolderGroup? {
        cleanupFolderGroups.first { $0.entry === entry }
    }

    /// The home folder's Trash as measured by the last scan, if it was included.
    var trashEntry: StorageEntry? {
        cleanupFolderGroups.first { $0.kind == .trash }?.entry
    }

    var hasResults: Bool { result != nil }
    var canExportReport: Bool {
        result != nil && !isScanning && !isTrashing && !isRestoring && !isExportingReport
            && pendingTrashPlan == nil && trashReport == nil
            && !showIssues && !showAccessGuide && !showRestoreHistory
    }
    var scannedBytes: Int64 { result?.root.allocatedSize ?? progress.bytesScanned }
    /// Only a finished traversal of an OS-confirmed volume root can be compared
    /// with its capacity snapshot. A folder scan includes no evidence about the
    /// rest of its volume, and a cancelled scan has intentionally stopped short.
    var unaccountedVolumeBytes: Int64? {
        guard !isScanning, let result, !result.wasCancelled, result.root.isDirectory,
              result.root.path.utf8.elementsEqual(rootURL.path.utf8) else { return nil }
        return volume?.unaccountedBytes(scannedPath: result.root.path,
                                        scannedBytes: result.root.allocatedSize)
    }
    var scannedFiles: Int { result?.root.fileCount ?? progress.filesScanned }
    var isPartial: Bool { result?.isIncomplete ?? false }
    var canGoBack: Bool { currentDirectory?.id != result?.root.id && currentDirectory != nil }
    var systemDataBytes: Int64 { systemDataEntries.reduce(0) { $0 + $1.allocatedSize } }
    /// A denial can come from privacy controls or ordinary filesystem permissions.
    /// This is evidence from the last scan, not a claim about global authorization.
    var permissionIssues: [ScanIssue] { result?.issues.filter { $0.kind == .permissionDenied } ?? [] }
    /// With the grant in place, granting it again cannot resolve a denial.
    var shouldSuggestFullDiskAccess: Bool { fullDiskAccessStatus != .granted }

    func refreshFullDiskAccessStatus() {
        fullDiskAccessStatus = checkFullDiskAccess()
    }

    private var canStartScan: Bool {
        !isTrashing && !isRestoring && !isExportingReport && pendingTrashPlan == nil
    }

    /// The entry point for scans the user starts. Without Full Disk Access a scan
    /// silently omits protected locations, so the user is warned before it starts.
    /// The access guide's rescan button calls `scan` directly because the guide
    /// already shows the status; its whole-Mac scan still warns in `scanFullDisk`.
    func requestScan(url: URL? = nil) {
        guard canStartScan, confirmScanAccess() else { return }
        scan(url: url)
    }

    /// Returns whether the scan may start. Choosing Settings or Cancel stops it.
    private func confirmScanAccess() -> Bool {
        // The grant can change in System Settings at any time, so check it now.
        refreshFullDiskAccessStatus()
        guard FullDiskAccessScanWarning.shouldWarn(status: fullDiskAccessStatus) else { return true }
        switch confirmScanWithoutFullDiskAccess() {
        case .scanAnyway:
            return true
        case .openSettings:
            openFullDiskAccess()
            return false
        case .cancel:
            return false
        }
    }

    func scan(url: URL? = nil) {
        guard canStartScan else { return }
        exportedReportURL = nil
        scanTask?.cancel()
        cleanupTask?.cancel()
        cleanupTask = nil
        cleanupFilterTask?.cancel()
        cleanupID = UUID()
        isEvaluatingCleanup = false
        cleanupDisplayEligibility = [:]
        let destination = Self.scanDestination(for: url ?? rootURL)
        let changedRoot = destination.path != rootURL.path
        rootURL = destination
        volume = readVolume(destination)
        selectedEntryID = nil
        clearCleanupSelection()
        // Holding the previous results through the new scan would double peak memory.
        clearInventory()
        if changedRoot {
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
        let homePath = cleanupContext.homePath
        let worker = Task.detached(priority: .userInitiated) {
            let scanned = await StorageScanner.scan(url: destination, progress: reportProgress)
            return IndexedScan.build(scanned, homePath: homePath)
        }
        scanTask = worker
        Task { [weak self] in
            let indexed = await worker.value
            guard let self, self.scanID == identifier else { return }
            self.largestFiles = indexed.largestFiles
            self.systemDataEntries = indexed.systemData
            self.cleanupFolderGroups = indexed.folderGroups
            self.allFiles = indexed.allFiles
            self.result = indexed.result
            if let categories = indexed.widgetCategories, let url = StorageCategoryCache.defaultURL {
                do {
                    try StorageCategoryCache.save(categories, to: url)
                    WidgetCenter.shared.reloadTimelines(ofKind: "StorageCapacityWidget")
                } catch {
                    self.errorMessage = "ウィジェットの内訳を保存できませんでした。\n\(error.localizedDescription)"
                }
            }
            self.rebuildCleanupCandidates()
            self.relocation.updateInventory(files: indexed.allFiles, root: destination,
                                            completedAt: indexed.result.finishedAt)
            if self.currentDirectoryChain.isEmpty {
                self.currentDirectoryID = indexed.result.root.id
            }
            self.volume = self.readVolume(destination)
            self.isScanning = false
            self.isCancelling = false
            self.scanTask = nil
            if !self.permissionIssues.isEmpty, self.shouldSuggestFullDiskAccess,
               !self.hasAutomaticallyPresentedAccessGuide,
               !self.showIssues, !self.showAccessGuide, !self.showRestoreHistory, self.trashReport == nil {
                self.hasAutomaticallyPresentedAccessGuide = true
                self.presentAccessGuide()
            }
        }
    }

    /// On modern macOS the writable Data volume holds user files, apps and caches.
    /// Scanning the sealed system root would omit that separately mounted volume.
    nonisolated static func scanDestination(for url: URL, access: LocalFileAccess = .live) -> URL {
        (try? access.withoutMaterializing {
            let normalized = url.standardizedFileURL
            let dataVolume = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)
            if normalized.path == "/", FileManager.default.fileExists(atPath: dataVolume.path) {
                return dataVolume
            }
            return normalized
        }) ?? url
    }

    func cancelScan() {
        guard isScanning else { return }
        isCancelling = true
        scanTask?.cancel()
    }

    func exportReport() {
        guard canExportReport, let result, NSApp.keyWindow?.attachedSheet == nil,
              NSApp.keyWindow?.sheetParent == nil else { return }
        // Keep the captured inventory alive and prevent a rescan while the
        // native panel runs its event loop or the background writer is active.
        isExportingReport = true
        let panel = NSSavePanel()
        panel.title = "レポートを書き出す"
        panel.prompt = "書き出す"
        panel.message = "解析した範囲のすべての項目をJSON形式で保存します。"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = StorageReport.suggestedFileName(for: result)
        guard panel.runModal() == .OK, let destination = panel.url else {
            isExportingReport = false
            return
        }
        writeCapturedReport(result, to: destination)
    }

    /// The same export path without a panel, also used by state tests.
    func exportReport(to destination: URL) {
        guard canExportReport, let result else { return }
        isExportingReport = true
        writeCapturedReport(result, to: destination)
    }

    private func writeCapturedReport(_ result: ScanResult, to destination: URL) {
        exportedReportURL = nil
        errorMessage = nil
        let write = writeReport
        let worker = Task.detached(priority: .userInitiated) {
            try write(result, destination)
        }
        Task {
            defer { isExportingReport = false }
            do {
                try await worker.value
                exportedReportURL = destination
            } catch {
                errorMessage = "レポートを書き出せませんでした。\n\(error.localizedDescription)"
            }
        }
    }

    func chooseFolder() {
        requestFolderAccess(for: rootURL)
    }

    func requestFolderAccess(for proposedURL: URL? = nil) {
        guard canStartScan else { return }
        let startedFromAccessGuide = showAccessGuide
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
        _ = try? LocalFileAccess.live.withoutMaterializing {
            FileManager.default.fileExists(atPath: proposedDirectory.path, isDirectory: &isDirectory)
        }
        panel.directoryURL = isDirectory.boolValue ? proposedDirectory : proposedDirectory.deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url {
            showAccessGuide = false
            accessGuideForFullDiskScan = false
            route = .overview
            if startedFromAccessGuide {
                scan(url: url)
            } else {
                requestScan(url: url)
            }
        }
    }

    func presentAccessGuide() {
        accessGuideForFullDiskScan = false
        showAccessGuide = true
    }

    func requestFullDiskScan() {
        guard !isTrashing, !isRestoring, !isExportingReport, pendingTrashPlan == nil else { return }
        accessGuideForFullDiskScan = true
        showAccessGuide = true
    }

    /// Most protected data lives outside the home folder, so the whole-Mac scan
    /// warns too. The guide stays open when the user does not continue.
    func scanFullDisk() {
        guard canStartScan, confirmScanAccess() else { return }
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
            if let url = URL(string: destination), openSystemSettings(url) {
                hasOpenedAccessSettings = true
                errorMessage = nil
                return
            }
        }
        errorMessage = "システム設定を開けませんでした。Appleメニューから「システム設定」→「プライバシーとセキュリティ」→「フルディスクアクセス」を開いてください。"
    }

    private func refreshVisibleCleanupEntries() {
        // A running assessment applies the latest criteria when it finishes.
        guard cleanupTask == nil else { return }
        cleanupFilterTask?.cancel()
        let identifier = UUID()
        cleanupID = identifier
        let entries = cleanupEntries
        let categories = cleanupCategories
        let filter = cleanupFilter
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let includesRestricted = showsRestrictedCleanupCandidates
        guard entries.count > Self.synchronousFilterLimit else {
            applyCleanupMatches(CleanupMatches.build(entries: entries, categories: categories, filter: filter,
                                                     query: query, includesRestricted: includesRestricted))
            return
        }
        isEvaluatingCleanup = true
        let worker = Task.detached(priority: .userInitiated) {
            CleanupMatches.build(entries: entries, categories: categories, filter: filter,
                                 query: query, includesRestricted: includesRestricted)
        }
        cleanupFilterTask = worker
        Task { [weak self] in
            let matches = await worker.value
            guard let self, self.cleanupID == identifier else { return }
            self.applyCleanupMatches(matches)
        }
    }

    private func applyCleanupMatches(_ matches: CleanupMatches) {
        visibleCleanupEntries = matches.visible
        matchingCleanupCount = matches.count
        hiddenRestrictedCleanupCount = matches.hiddenRestrictedCount
        isEvaluatingCleanup = false
        cleanupFilterTask = nil
    }

    var selectedCleanupBytes: Int64 {
        selectedCleanupEntries.values.reduce(0) { $0 + $1.allocatedSize }
    }

    /// Built on demand: only displayed rows need the text, and the policy is deterministic.
    func cleanupAssessment(for entry: StorageEntry) -> CleanupAssessment? {
        guard let result else { return nil }
        return CleanupPolicy.assess(entry, settings: cleanupSettings, now: result.finishedAt,
                                    context: cleanupContext)
    }

    private func rebuildCleanupCandidates() {
        cleanupTask?.cancel()
        cleanupTask = nil
        cleanupFilterTask?.cancel()
        let identifier = UUID()
        cleanupID = identifier
        cleanupCategories = []
        cleanupDisplayEligibility = [:]
        cleanupEntries = []
        visibleCleanupEntries = []
        matchingCleanupCount = 0
        hiddenRestrictedCleanupCount = 0
        guard !allFiles.isEmpty else {
            isEvaluatingCleanup = false
            return
        }
        isEvaluatingCleanup = true
        let now = result?.finishedAt ?? Date()
        let files = allFiles
        let settings = cleanupSettings
        let home = homeDirectory
        let worker = Task.detached(priority: .userInitiated) {
            CleanupIndex.build(files: files, settings: settings, now: now, home: home)
        }
        cleanupTask = worker
        Task { [weak self] in
            let index = await worker.value
            guard let self, self.cleanupID == identifier else { return }
            self.cleanupCategories = index.categories
            self.cleanupEntries = index.entries
            self.cleanupTask = nil
            self.refreshVisibleCleanupEntries()
        }
    }

    func clearCleanupSelection() {
        selectedCleanupIDs.removeAll()
        selectedCleanupEntries.removeAll()
        // A changed scope must never retain an old confirmation.
        pendingTrashPlan = nil
    }

    func toggleCleanupSelection(_ entry: StorageEntry) {
        guard !isTrashing, !isRestoring, !isScanning, !isExportingReport, !isEvaluatingCleanup, pendingTrashPlan == nil else { return }
        let id = entry.id
        if selectedCleanupIDs.contains(id) {
            selectedCleanupIDs.remove(id)
            selectedCleanupEntries.removeValue(forKey: id)
        } else if cleanupAssessment(for: entry)?.matches(filter: cleanupFilter) == true,
                  visibleCleanupEntries.contains(where: { $0.id == id }) {
            if let reason = trashRestriction(entry) {
                cleanupDisplayEligibility[id] = CleanupDisplayEligibility(reason: reason)
                errorMessage = reason
            } else {
                selectedCleanupIDs.insert(id)
                selectedCleanupEntries[id] = entry
            }
        }
    }

    func canTrash(_ entry: StorageEntry) -> Bool { trashRestriction(entry) == nil }

    /// Rendering may reuse this result; every action still checks live metadata.
    func cleanupDisplayRestriction(_ entry: StorageEntry) -> String? {
        if isScanning || isTrashing || isRestoring || isExportingReport { return trashRestriction(entry) }
        if let cached = cleanupDisplayEligibility[entry.id] { return cached.reason }
        let reason = trashRestriction(entry)
        cleanupDisplayEligibility[entry.id] = CleanupDisplayEligibility(reason: reason)
        return reason
    }

    func trashRestriction(_ entry: StorageEntry) -> String? {
        if isExportingReport { return "レポートの書き出しが完了するまでお待ちください。" }
        if isTrashing { return "ゴミ箱への移動が完了するまでお待ちください。" }
        if isRestoring { return "復元が完了するまでお待ちください。" }
        if isScanning { return "分析の完了後に操作できます。" }
        return TrashSafety.restriction(entry, scanRoot: result?.root.url, homeDirectory: homeDirectory)
    }

    nonisolated static func pathTrashRestriction(_ url: URL,
                                                 homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        TrashSafety.pathRestriction(url, homeDirectory: homeDirectory)
    }

    func trashSelected() {
        guard let entry = selectedEntry else { return }
        prepareTrash([entry])
    }

    func prepareCleanupTrash() {
        prepareTrash(selectedCleanupEntries.values
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending })
    }

    func prepareTrash(_ entries: [StorageEntry]) {
        guard !isScanning, !isTrashing, !isRestoring, !isExportingReport, pendingTrashPlan == nil, let result else { return }
        guard !entries.isEmpty else { return }
        let anchor = result.root.scanAnchor
        guard entries.allSatisfy({ $0.scanAnchor === anchor }) else {
            errorMessage = "現在の解析にない項目が含まれています。もう一度分析してください。"
            return
        }
        do {
            pendingTrashPlan = try TrashSafety.prepare(entries, scanRoot: result.root.url,
                                                       homeDirectory: homeDirectory)
            errorMessage = nil
        } catch {
            cleanupDisplayEligibility = [:]
            errorMessage = error.localizedDescription
        }
    }

    func cancelTrashConfirmation(planID: UUID) {
        guard pendingTrashPlan?.id == planID else { return }
        pendingTrashPlan = nil
    }

    func confirmTrash(planID: UUID, acknowledged: Bool) {
        guard acknowledged, !isScanning, !isTrashing, !isRestoring, !isExportingReport, let plan = pendingTrashPlan,
              plan.id == planID,
              let scanRoot = result?.root.url else { return }
        let journalLock: RestoreJournalLock
        do {
            journalLock = try restoreJournal.acquireLock()
            try reloadRestoreHistory()
            // Establish durable storage before allowing any file to leave its path.
            try persistRestoreHistory()
        } catch {
            restoreHistoryError = "復元履歴を保存できないため、ゴミ箱への移動を中止しました。\n\(error.localizedDescription)"
            errorMessage = restoreHistoryError
            return
        }
        // Copy the reviewed plan before dismissing the sheet or changing selection.
        pendingTrashPlan = nil
        selectedCleanupIDs.removeAll()
        selectedCleanupEntries.removeAll()
        selectedEntryID = nil
        isTrashing = true
        trashProgress = 0
        Task {
            defer { withExtendedLifetime(journalLock) {} }
            var outcomes: [TrashOutcome] = []
            var persistenceFailure: String?
            for item in plan.items {
                let entry = item.entry
                if let persistenceFailure {
                    outcomes.append(TrashOutcome(id: entry.id, name: entry.name, path: entry.url.path,
                                                 trashURL: nil, message: persistenceFailure))
                    trashProgress += 1
                    continue
                }
                let outcome: TrashRecycleResult
                if let recycle {
                    if let reason = TrashSafety.validate(item, scanRoot: scanRoot, homeDirectory: homeDirectory) {
                        outcome = TrashRecycleResult(trashURL: nil, message: reason)
                    } else {
                        outcome = await recycle(entry.url)
                    }
                } else {
                    let home = homeDirectory
                    outcome = await Task.detached(priority: .userInitiated) {
                        TrashExecutor.execute(item, scanRoot: scanRoot, homeDirectory: home)
                    }.value
                }
                var message = outcome.message
                if let trashURL = outcome.trashURL {
                    do {
                        // Test recyclers move within a private fixture. Production
                        // captures this record inside the synchronous worker.
                        let record = try outcome.restoreRecord ?? RestoreSafety.makeRecord(item: item, trashURL: trashURL)
                        unsavedRestoreRecords[record.id] = record
                        restoreRecords.insert(record, at: 0)
                        try persistRestoreHistory()
                    } catch {
                        let warning = "ゴミ箱へ移動しましたが、復元履歴を保存・確認できませんでした。\n\(error.localizedDescription)"
                        message = warning
                        restoreHistoryError = warning + "\nこの画面を閉じる前に状態を確認してください。"
                        persistenceFailure = "復元履歴の保存・確認に失敗したため、残りの移動を中止しました。"
                    }
                }
                outcomes.append(TrashOutcome(id: entry.id, name: entry.name, path: entry.url.path,
                                             trashURL: outcome.trashURL, message: message))
                trashProgress += 1
            }
            trashReport = TrashReport(outcomes: outcomes)
            isTrashing = false
            // Even a failed operation can have moved some files. Always discard
            // the stale inventory and refresh from the filesystem.
            rescanAfterFileOperation()
        }
    }

    /// UUIDs identify the exact records reviewed by the sheet. Unknown or duplicate
    /// IDs fail the entire request, and a second submission cannot start a worker.
    func restore(recordIDs: [UUID], acknowledged: Bool) {
        guard acknowledged, !isTrashing, !isRestoring, !isScanning, !isExportingReport,
              pendingTrashPlan == nil, !recordIDs.isEmpty else { return }
        let reviewedRecords = recordIDs.compactMap { id in restoreRecords.first { $0.id == id } }
        let journalLock: RestoreJournalLock
        let records: [RestoreRecord]
        do {
            journalLock = try restoreJournal.acquireLock()
            try reloadRestoreHistory()
            let requested = Set(recordIDs)
            guard requested.count == recordIDs.count,
                  reviewedRecords.count == recordIDs.count,
                  reviewedRecords.allSatisfy({ reviewed in restoreRecords.contains(reviewed) }) else {
                throw TrashSafetyError.rejected("復元履歴が変更されました。対象を選び直してください。")
            }
            records = reviewedRecords
        } catch {
            restoreHistoryError = error.localizedDescription
            return
        }
        clearCleanupSelection()
        selectedEntryID = nil
        restoreOutcomes = []
        restoreProgress = 0
        isRestoring = true
        Task {
            defer { withExtendedLifetime(journalLock) {} }
            for record in records {
                let outcome = await Task.detached(priority: .userInitiated) {
                    RestoreExecutor.execute(record)
                }.value
                var message = outcome.message ?? (outcome.restored ? "元の場所へ復元しました。" : "復元できませんでした。")
                if outcome.restored {
                    restoreRecords.removeAll { $0.id == record.id }
                    unsavedRestoreRecords.removeValue(forKey: record.id)
                    restoredRecordIDs.insert(record.id)
                    do {
                        try persistRestoreHistory()
                    } catch {
                        restoreHistoryError = "ファイルは復元しましたが、履歴の更新に失敗しました。\n\(error.localizedDescription)"
                        message += " 履歴の更新に失敗したため、再起動後に古い記録が表示される場合があります。"
                    }
                }
                restoreOutcomes.append(RestoreOutcome(id: record.id, originalURL: record.originalURL,
                                                      succeeded: outcome.restored, message: message))
                restoreProgress += 1
            }
            isRestoring = false
            rescanAfterFileOperation()
        }
    }

    private func reloadRestoreHistory() throws {
        var records = try restoreJournal.load().filter { !restoredRecordIDs.contains($0.id) }
        let known = Set(records.map(\.id))
        records.append(contentsOf: unsavedRestoreRecords.values.filter { !known.contains($0.id) })
        restoreRecords = records.sorted { $0.trashedAt > $1.trashedAt }
        restoreHistoryError = nil
    }

    private func persistRestoreHistory() throws {
        try restoreJournal.save(restoreRecords)
        unsavedRestoreRecords.removeAll()
        restoredRecordIDs.removeAll()
        restoreHistoryError = nil
    }

    private func rescanAfterFileOperation() {
        // Restoring after relaunch does not imply permission to start a new scan
        // of the default home directory. Refresh only an existing inventory.
        let hadInventory = result != nil
        clearInventory()
        if hadInventory { scan() }
    }

    /// Freeing millions of entries takes seconds, so the main actor must not hold
    /// the last reference.
    private func clearInventory() {
        relocation.clearInventory()
        Self.releaseInBackground((result, allFiles, largestFiles, systemDataEntries,
                                  cleanupEntries, visibleCleanupEntries, cleanupFolderGroups))
        result = nil
        allFiles = []
        largestFiles = []
        systemDataEntries = []
        cleanupFolderGroups = []
        hiddenRestrictedCleanupCount = 0
        cleanupEntries = []
        cleanupCategories = []
        visibleCleanupEntries = []
        matchingCleanupCount = 0
    }

    private nonisolated static func releaseInBackground(_ inventory: some Sendable) {
        Task.detached(priority: .utility) {
            // Wait for the caller's turn to end before dropping the last reference.
            await MainActor.run {}
            withExtendedLifetime(inventory) {}
        }
    }

    func dismissTrashReport(reportID: UUID) {
        guard trashReport?.id == reportID else { return }
        trashReport = nil
    }

    func openTrash() {
        NSWorkspace.shared.open(homeDirectory.appendingPathComponent(".Trash", isDirectory: true))
    }
}
