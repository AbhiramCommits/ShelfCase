import Foundation
import ShelfCaseKit

/// Two phones of the same person against the real API, over whatever network is in between.
///
/// Both keep creating, editing and deleting while their syncs run. Afterwards the outbox is
/// drained and a third, empty phone downloads everything. Nothing may be missing, doubled,
/// or different from the last thing that was typed.
private final class Phone: @unchecked Sendable {
    let name: String
    let store = InMemoryLocalStore()
    let client: URLSessionAPIClient
    let engine: SyncEngine
    /// What the server must hold in the end: the last title, or nil for a deleted item.
    var expected: [UUID: String?] = [:]
    var durations: [Int] = []
    var failedPasses = 0
    var conflicts = 0

    init(name: String, api: URL) {
        self.name = name
        client = URLSessionAPIClient(
            transport: URLSessionTransport(baseURL: api, session: URLSession(configuration: .ephemeral)),
            tokenProvider: { "dev-alice" }
        )
        engine = SyncEngine(api: client, store: store)
    }

    func sync() async -> SyncReport {
        let report = await engine.sync()
        durations.append(report.durationMs)
        failedPasses += report.errors > 0 ? 1 : 0
        conflicts += report.conflicts
        return report
    }

    func act(run: String, random: inout SplitMix64) async {
        let mine = expected.compactMap { id, title in title == nil ? nil : id }.sorted { $0.uuidString < $1.uuidString }
        let number = expected.count
        switch mine.isEmpty ? 0 : random.int(0...9) {
        case 0...3:
            let item = CollectibleItem(title: "\(name) \(number) v0", setName: run)
            expected[item.id] = item.title
            try? await store.saveLocalEdit(item)
        case 4...7:
            guard let id = mine.randomElement(using: &random), var item = try? await store.item(id: id) else { return }
            item.title = "\(name) edit \(random.int(0...999_999))"
            expected[id] = item.title
            try? await store.saveLocalEdit(item)
        case 8:
            guard let id = mine.randomElement(using: &random) else { return }
            expected[id] = .some(nil)
            try? await store.deleteLocally(id: id)
        default:
            // Both phones write notes on this one, so it conflicts.
            guard var item = try? await store.allItems(includeDeleted: false).first(where: { $0.title == "Shared \(run)" })
            else { return }
            item.notes = "\(name) \(random.int(0...999_999))"
            try? await store.saveLocalEdit(item)
        }
    }
}

func scenarioLive(options: Options) async -> (text: String, ok: Bool) {
    guard let api = URL(string: options.api) else { return ("bad --api", false) }
    let run = "live-\(UUID().uuidString.prefix(8))"
    let phones = [Phone(name: "A", api: api), Phone(name: "B", api: api)]
    try? await phones[0].store.saveLocalEdit(CollectibleItem(title: "Shared \(run)", setName: run))

    let end = Date().addingTimeInterval(TimeInterval(options.seconds))
    await withTaskGroup(of: Void.self) { group in
        for (index, phone) in phones.enumerated() {
            group.addTask {
                var random = SplitMix64(seed: options.seed + UInt64(index))
                let syncing = Task {
                    while Date() < end {
                        _ = await phone.sync()
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
                while Date() < end {
                    await phone.act(run: run, random: &random)
                    try? await Task.sleep(for: .milliseconds(random.int(options.pause / 2...options.pause * 3 / 2)))
                }
                await syncing.value
            }
        }
    }

    // Until both have sent everything and heard of the other's last change.
    var quietRounds = 0
    let giveUp = Date().addingTimeInterval(900)
    while quietRounds < 2, Date() < giveUp {
        var quiet = true
        for phone in phones {
            let report = await phone.sync()
            let pending = await phone.store.pendingCount()
            quiet = quiet && report.errors == 0 && report.pushed == 0 && pending == 0
        }
        quietRounds = quiet ? quietRounds + 1 : 0
    }

    let fresh = Phone(name: "fresh", api: api)
    var download = await fresh.sync()
    while download.errors > 0, Date() < giveUp { download = await fresh.sync() }
    guard quietRounds == 2, download.errors == 0 else {
        // Nothing can be said about lost items while changes are still on their way.
        return (#"{"network":"\(options.network)","finished":false}"#, false)
    }

    func rows(_ phone: Phone) async -> [UUID: CollectibleItem] {
        let all = (try? await phone.store.allItems(includeDeleted: false)) ?? []
        return Dictionary(uniqueKeysWithValues: all.filter { $0.setName == run }.map { ($0.id, $0) })
    }
    let server = await rows(fresh)
    var wrong = 0
    for (id, title) in phones[0].expected.merging(phones[1].expected, uniquingKeysWith: { first, _ in first })
    where server[id]?.title != title { wrong += 1 }
    let live = phones.flatMap { $0.expected.values }.compactMap { $0 }.count + 1
    var different = 0
    for phone in phones {
        let local = await rows(phone)
        different += Set(local.keys).union(server.keys).filter { id in
            guard let mine = local[id], let theirs = server[id] else { return true }
            return !mine.hasSameContent(as: theirs)
        }.count
    }

    let durations = phones.flatMap(\.durations).sorted()
    let ok = wrong == 0 && server.count == live && different == 0
    let result: [String: Any] = [
        "network": options.network, "seconds": options.seconds,
        "itemsCreated": phones.map { $0.expected.count }.reduce(1, +), "liveItems": live, "itemsOnServer": server.count,
        "lostOrWrong": wrong, "differentOnAPhone": different, "finished": true,
        "syncs": durations.count, "failedSyncs": phones.map(\.failedPasses).reduce(0, +),
        "conflicts": phones.map(\.conflicts).reduce(0, +), "retries": phones.map { $0.client.metrics.retries }.reduce(0, +),
        "syncP50Ms": percentile(durations, 0.5), "syncP95Ms": percentile(durations, 0.95),
    ]
    let json = (try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])) ?? Data()
    return (String(decoding: json, as: UTF8.self), ok)
}
