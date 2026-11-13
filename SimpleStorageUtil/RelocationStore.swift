import Combine
import Foundation

struct RelocationCandidate: Identifiable, Sendable {
    let entry: StorageEntry
    let assessment: RelocationAssessment
    var id: String { entry.id }
}

private struct RelocationMatches: Sendable {
    let visible: [RelocationCandidate]
    let count: Int
}

/// Uses the existing scan inventory. Only displayed rows retain explanation strings.
@MainActor
final class RelocationStore: ObservableObject {
    nonisolated static let displayedRowLimit = 2_000

    @Published private(set) var profiles: [ExternalStorageProfile] = []
    @Published var selectedDestinationID: String? {
        didSet { if oldValue != selectedDestinationID { rebuild() } }
    }
    @Published var settings = RelocationSettings() {
        didSet { if oldValue != settings { rebuild() } }
    }
    @Published var searchText = "" {
        didSet {
            if oldValue != searchText {
                onInvalidate?()
                filterCandidates()
            }
        }
    }
    @Published private(set) var visibleCandidates: [RelocationCandidate] = []
    @Published private(set) var matchingCount = 0
    @Published private(set) var isEvaluating = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var discoveryError: String?

    var onInvalidate: (() -> Void)?
    var selectedDestination: ExternalStorageProfile? {
        profiles.first { $0.id == selectedDestinationID }
    }

    private let homeDirectory: URL
    private let identifySource: @Sendable (URL) -> StorageIdentity
    private var monitor: ExternalVolumeMonitor?
    private var observations = Set<AnyCancellable>()
    private var allFiles: [StorageEntry] = []
    private var eligibleFiles: [StorageEntry] = []
    private var scanRoot: URL?
    private var evaluatedAt = Date()
    private var sourcePhysicalStoreIDs = Set<String>()
    private var evaluationTask: Task<([StorageEntry], StorageIdentity), Never>?
    private var filterTask: Task<RelocationMatches, Never>?
    private var evaluationID = UUID()
    private var filterID = UUID()

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
         monitor: ExternalVolumeMonitor? = nil,
         identifySource: @escaping @Sendable (URL) -> StorageIdentity = {
             SystemExternalStorageProvider.storageIdentity(at: $0)
         }) {
        self.homeDirectory = homeDirectory
        self.identifySource = identifySource
        if let monitor { connect(monitor) }
    }

    deinit {
        evaluationTask?.cancel()
        filterTask?.cancel()
    }

    /// Start at UI launch, so model-only clients never probe hardware implicitly.
    func startMonitoring() {
        guard monitor == nil else { return }
        connect(ExternalVolumeMonitor())
    }

    func refreshDestinations() {
        if monitor == nil { startMonitoring() } else { monitor?.refresh() }
    }

    private func connect(_ monitor: ExternalVolumeMonitor) {
        self.monitor = monitor
        monitor.$profiles.sink { [weak self] profiles in
            guard let self, self.profiles != profiles else { return }
            self.profiles = profiles
            if !profiles.contains(where: { $0.id == self.selectedDestinationID }) {
                let next = profiles.first?.id
                if self.selectedDestinationID != next {
                    self.selectedDestinationID = next
                } else {
                    self.rebuild()
                }
            } else {
                self.rebuild()
            }
        }.store(in: &observations)
        monitor.$isRefreshing.sink { [weak self] refreshing in
            guard let self, self.isRefreshing != refreshing else { return }
            self.isRefreshing = refreshing
            // A disconnect notification invalidates candidates immediately,
            // before the asynchronous hardware refresh has finished.
            self.rebuild()
        }.store(in: &observations)
        monitor.$errorMessage.sink { [weak self] in self?.discoveryError = $0 }.store(in: &observations)
    }

    func updateInventory(files: [StorageEntry], root: URL, completedAt: Date) {
        allFiles = files
        scanRoot = root
        evaluatedAt = completedAt
        rebuild()
    }

    func clearInventory() {
        let previous = (allFiles, eligibleFiles, visibleCandidates)
        allFiles = []
        scanRoot = nil
        rebuild()
        // A large tree must not be released synchronously on the main actor.
        Task.detached(priority: .utility) {
            await MainActor.run {}
            withExtendedLifetime(previous) {}
        }
    }

    func assessment(for entry: StorageEntry) -> RelocationAssessment? {
        visibleCandidates.first { $0.entry === entry }?.assessment
    }

    private func rebuild() {
        evaluationTask?.cancel()
        filterTask?.cancel()
        evaluationTask = nil
        filterTask = nil
        let identifier = UUID()
        evaluationID = identifier
        filterID = UUID()
        eligibleFiles = []
        visibleCandidates = []
        matchingCount = 0
        isEvaluating = false
        onInvalidate?()
        guard !isRefreshing, let destination = selectedDestination,
              let root = scanRoot, !allFiles.isEmpty else { return }
        isEvaluating = true
        let files = allFiles
        let settings = settings
        let now = evaluatedAt
        let home = homeDirectory
        let identify = identifySource
        let worker = Task.detached(priority: .userInitiated) {
            (try? LocalFileAccess.live.withoutMaterializing {
                let identity = identify(root)
                var validator = RelocationFileValidator(homeDirectory: home)
                var eligible: [StorageEntry] = []
                for entry in files {
                    if Task.isCancelled { break }
                    guard RelocationPolicy.assess(entry, destination: destination, settings: settings,
                                                  now: now, homeDirectory: home,
                                                  sourcePhysicalStoreIDs: identity.physicalStoreIDs) != nil,
                          validator.isEligible(entry) else { continue }
                    eligible.append(entry)
                }
                return (eligible, identity)
            }) ?? ([StorageEntry](), StorageIdentity())
        }
        evaluationTask = worker
        Task { [weak self] in
            let (entries, identity) = await worker.value
            guard let self, self.evaluationID == identifier else { return }
            self.eligibleFiles = entries
            self.sourcePhysicalStoreIDs = identity.physicalStoreIDs
            self.evaluationTask = nil
            self.filterCandidates()
        }
    }

    private func filterCandidates() {
        // An in-flight evaluation will apply the latest search when it completes.
        guard evaluationTask == nil else { return }
        filterTask?.cancel()
        let identifier = UUID()
        filterID = identifier
        visibleCandidates = []
        matchingCount = 0
        guard let destination = selectedDestination, !eligibleFiles.isEmpty else {
            isEvaluating = false
            return
        }
        isEvaluating = true
        let files = eligibleFiles
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let settings = settings
        let now = evaluatedAt
        let home = homeDirectory
        let physicalIDs = sourcePhysicalStoreIDs
        let worker = Task.detached(priority: .userInitiated) {
            var visible: [RelocationCandidate] = []
            var count = 0
            for entry in files {
                if Task.isCancelled { break }
                guard query.isEmpty || entry.name.localizedCaseInsensitiveContains(query)
                    || entry.path.localizedCaseInsensitiveContains(query) else { continue }
                count += 1
                if visible.count < Self.displayedRowLimit,
                   let assessment = RelocationPolicy.assess(entry, destination: destination, settings: settings,
                                                           now: now, homeDirectory: home,
                                                           sourcePhysicalStoreIDs: physicalIDs) {
                    visible.append(RelocationCandidate(entry: entry, assessment: assessment))
                }
            }
            return RelocationMatches(visible: visible, count: count)
        }
        filterTask = worker
        Task { [weak self] in
            let matches = await worker.value
            guard let self, self.filterID == identifier else { return }
            self.visibleCandidates = matches.visible
            self.matchingCount = matches.count
            self.isEvaluating = false
            self.filterTask = nil
        }
    }
}
