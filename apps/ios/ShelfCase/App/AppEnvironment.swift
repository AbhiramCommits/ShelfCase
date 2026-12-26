import Combine
import Foundation
import Network
import SwiftUI
import SwiftData
import ShelfCaseKit

/// Drives the offline banner off `NWPathMonitor`.
@MainActor
final class NetworkMonitor: ObservableObject {
    @Published private(set) var isOnline = true
    @Published private(set) var isExpensive = false
    @Published private(set) var interface: String = "unknown"

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.shelfcase.app.network-monitor")

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let expensive = path.isExpensive
            let name: String
            if path.usesInterfaceType(.wifi) {
                name = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                name = "cellular"
            } else if path.usesInterfaceType(.wiredEthernet) {
                name = "ethernet"
            } else {
                name = "other"
            }
            Task { @MainActor in
                self?.isOnline = online
                self?.isExpensive = expensive
                self?.interface = name
            }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }
}

/// Root dependency container for the app. Holds the SwiftData stack, the API
/// client and the sync engine, and surfaces sync state to the views.
@MainActor
final class AppEnvironment: ObservableObject {
    @Published private(set) var isSyncing = false
    @Published private(set) var lastReport: SyncReport?
    @Published private(set) var pendingChangeCount = 0
    @Published private(set) var lastSyncError: String?
    @Published private(set) var lastSyncAt: Date?
    /// The signed-in user as the server knows them. Kept for the next offline start.
    @Published private(set) var currentUserId = AppConfiguration.cachedUserId

    let container: ModelContainer
    let store: SwiftDataLocalStore
    let api: URLSessionAPIClient
    let engine: SyncEngine
    let trades: TradeService
    let network = NetworkMonitor()

    private let openedAt = Date()
    private var syncAgain = false
    private var failedPasses = 0
    private var retry: Task<Void, Never>?
    private var observers: Set<AnyCancellable> = []

    init(inMemory: Bool = false) {
        let container: ModelContainer
        do {
            container = try ShelfCaseSchema.makeContainer(inMemory: inMemory)
        } catch {
            // A corrupt store should not brick the app: fall back to memory and
            // record it, rather than crashing at launch.
            container = try! ShelfCaseSchema.makeContainer(inMemory: true)
            Task {
                await Telemetry.shared.record(
                    TelemetryEvent(
                        name: "store.open_failed",
                        errorMessage: error.localizedDescription
                    ))
            }
        }

        self.container = container
        self.store = SwiftDataLocalStore(container: container)
        self.api = APIClientFactory.makeRetryingClient()
        self.engine = SyncEngine(api: api, store: store)
        self.trades = TradeService()

        network.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &observers)
        network.$isOnline.removeDuplicates().dropFirst().filter { $0 }
            .sink { [weak self] _ in Task { await self?.syncNow() } }
            .store(in: &observers)
    }

    var modelContainer: ModelContainer { container }

    /// Called once from the app's root `.task`.
    func start() async {
        await Telemetry.shared.configure(baseURL: AppConfiguration.baseURL)
        await refreshPendingCount()
        await deleteUnusedPhotos()
        await syncNow()
    }

    private func deleteUnusedPhotos() async {
        // If the real store did not open, no item is known and every photo would look unused.
        guard !container.configurations.contains(where: \.isStoredInMemoryOnly),
            let used = try? await store.photosInUse()
        else { return }
        _ = try? LocalImageStore.deleteUnused(keeping: used, olderThan: openedAt)
    }

    func isMine(_ item: ItemEntity) -> Bool {
        item.ownerUserId == nil || item.ownerUserId == currentUserId
    }

    /// Save a change on the phone, then try to send it.
    func save(_ item: CollectibleItem) async throws {
        try await store.saveLocalEdit(item)
        await refreshPendingCount()
        Task { await syncNow() }
    }

    func delete(id: UUID) async throws {
        try await store.deleteLocally(id: id)
        await refreshPendingCount()
        Task { await syncNow() }
    }

    /// A call during a running sync starts another pass, so a change made meanwhile is not left behind.
    func syncNow() async {
        guard !isSyncing else {
            syncAgain = true
            return
        }
        isSyncing = true
        retry?.cancel()
        repeat {
            syncAgain = false
            await runPass()
        } while syncAgain
        isSyncing = false
        scheduleRetry()
    }

    /// iOS only reports a lost network. This also covers a server that does not answer.
    private func scheduleRetry() {
        guard pendingChangeCount > 0 || lastSyncError != nil else {
            failedPasses = 0
            return
        }
        let delay = min(60, 1 << min(failedPasses, 6))
        failedPasses += 1
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            // A new task, because the next sync cancels this one.
            Task { await self?.syncNow() }
        }
    }

    private func runPass() async {
        if let user = try? await trades.currentUser() {
            currentUserId = user
            AppConfiguration.cachedUserId = user
        }

        let interval = await Telemetry.shared.beginSync()
        let report = await engine.sync()
        lastReport = report
        lastSyncAt = Date()

        await Telemetry.shared.endSync(
            interval,
            durationMs: report.durationMs,
            retries: report.retries,
            conflicts: report.conflicts
        )
        await Telemetry.shared.record(
            TelemetryEvent(
                name: report.errors > 0 ? "sync.completed_with_errors" : "sync.completed",
                syncDurationMs: report.durationMs,
                retries: report.retries,
                conflicts: report.conflicts,
                pushed: report.pushed,
                pulled: report.pulled
            ))

        lastSyncError = report.errors > 0 ? "The last sync did not finish. ShelfCase will try again." : nil
        await refreshPendingCount()
    }

    func refreshPendingCount() async {
        let pending = (try? await store.fetchPending()) ?? []
        pendingChangeCount = pending.count
    }
}
