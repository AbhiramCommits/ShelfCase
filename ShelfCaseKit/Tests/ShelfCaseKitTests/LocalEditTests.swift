import Foundation
import Testing
@testable import ShelfCaseKit

/// Lets a test change the local store while a request is on its way.
private final class HookTransport: HTTPPerforming, @unchecked Sendable {
    let inner: HTTPPerforming
    var beforeReply: (@Sendable (HTTPRequest) async throws -> Void)?

    init(_ inner: HTTPPerforming) { self.inner = inner }

    func perform(_ request: HTTPRequest) async throws -> HTTPResponse {
        let response = try await inner.perform(request)
        let hook = beforeReply
        if request.method != "GET" { beforeReply = nil }
        if request.method != "GET", let hook { try await hook(request) }
        return response
    }
}

@Suite("Edits around a sync")
struct LocalEditTests {
    private let server = SimulatedServer()
    private let store = InMemoryLocalStore()

    private func engine(_ transport: HTTPPerforming) -> SyncEngine {
        SyncEngine(
            api: URLSessionAPIClient(transport: transport, tokenProvider: { "dev-alice" }, retryPolicy: .immediate),
            store: store
        )
    }

    private func edit(_ id: UUID, title: String) async throws {
        var item = try #require(try await store.item(id: id))
        item.title = title
        try await store.saveLocalEdit(item)
    }

    @Test("An item edited before its first upload reaches the server")
    func editBeforeUpload() async throws {
        let item = SyncFixtures.item(title: "Old")
        try await store.saveLocalEdit(item)
        try await edit(item.id, title: "New")

        let report = await engine(InMemoryHTTPTransport(server: server)).sync()

        #expect(report.errors == 0)
        #expect(await server.item(id: item.id)?.title == "New")
    }

    @Test("An edit made while the item uploads is sent by the next sync")
    func editDuringUpload() async throws {
        let item = SyncFixtures.item(title: "Old")
        try await store.saveLocalEdit(item)
        let transport = HookTransport(InMemoryHTTPTransport(server: server))
        transport.beforeReply = { _ in try await edit(item.id, title: "New") }
        let engine = engine(transport)

        _ = await engine.sync()
        #expect(try await store.item(id: item.id)?.title == "New")
        _ = await engine.sync()

        #expect(await server.item(id: item.id)?.title == "New")
        #expect(try await store.fetchPending().isEmpty)
        #expect(try await store.conflictArchive().isEmpty)
    }

    @Test("An edit after a create whose reply was lost is not replaced by the first version")
    func editAfterLostReply() async throws {
        let item = SyncFixtures.item(title: "Old")
        try await store.saveLocalEdit(item)
        let lossy = ScriptedHTTPTransport(
            wrapping: InMemoryHTTPTransport(server: server), script: [], fallback: .dropResponse)
        _ = await engine(lossy).sync()
        #expect(await server.item(id: item.id)?.title == "Old")

        try await edit(item.id, title: "New")
        let online = engine(InMemoryHTTPTransport(server: server))
        _ = await online.sync()
        _ = await online.sync()

        #expect(await server.item(id: item.id)?.title == "New")
        #expect(try await store.item(id: item.id)?.title == "New")
        #expect(await server.itemCount() == 1)
        #expect(try await store.fetchPending().isEmpty)
    }

    @Test("An update whose reply was lost is not reported as a conflict")
    func updateWithLostReply() async throws {
        let item = SyncFixtures.item(title: "Old")
        try await store.saveLocalEdit(item)
        let transport = ScriptedHTTPTransport(
            wrapping: InMemoryHTTPTransport(server: server), script: [.pass, .dropResponse],
            faultFilter: { $0.method != "GET" })
        let engine = engine(transport)
        _ = await engine.sync()
        try await edit(item.id, title: "New")

        let report = await engine.sync()

        #expect(report.conflicts == 0)
        #expect(await server.item(id: item.id)?.title == "New")
        #expect(try await store.conflictArchive().isEmpty)
        #expect(try await store.fetchPending().isEmpty)
    }

    @Test("An edit made while a conflict comes back is kept")
    func editDuringConflict() async throws {
        let item = SyncFixtures.item(title: "Card")
        try await store.saveLocalEdit(item)
        let transport = HookTransport(InMemoryHTTPTransport(server: server))
        let engine = engine(transport)
        _ = await engine.sync()
        await server.remoteUpdate(id: item.id, notes: "from the web", estimatedValueCents: 5)
        // Server times are rounded to milliseconds; the local edits have to be clearly later.
        try await Task.sleep(for: .milliseconds(5))

        var first = try #require(try await store.item(id: item.id))
        first.notes = "first"
        try await store.saveLocalEdit(first)
        transport.beforeReply = { _ in
            var second = try #require(try await store.item(id: item.id))
            second.notes = "second"
            try await store.saveLocalEdit(second)
        }
        _ = await engine.sync()
        _ = await engine.sync()

        #expect(await server.item(id: item.id)?.notes == "second")
    }

    @Test("An item deleted before its first upload never appears on the server")
    func deleteBeforeUpload() async throws {
        let item = SyncFixtures.item(title: "Mistake")
        try await store.saveLocalEdit(item)
        try await store.deleteLocally(id: item.id)

        let report = await engine(InMemoryHTTPTransport(server: server)).sync()

        #expect(report.errors == 0)
        #expect(await server.itemCount(includeDeleted: false) == 0)
        #expect(try await store.fetchPending().isEmpty)
        #expect(try await store.allItems(includeDeleted: false).isEmpty)
    }

    @Test("A delete during the first upload is sent by the next sync")
    func deleteDuringUpload() async throws {
        let item = SyncFixtures.item(title: "Mistake")
        try await store.saveLocalEdit(item)
        let transport = HookTransport(InMemoryHTTPTransport(server: server))
        transport.beforeReply = { _ in try await store.deleteLocally(id: item.id) }
        let engine = engine(transport)

        _ = await engine.sync()
        _ = await engine.sync()

        #expect(await server.itemCount(includeDeleted: false) == 0)
        #expect(try await store.allItems(includeDeleted: false).isEmpty)
        #expect(try await store.fetchPending().isEmpty)
    }
}
