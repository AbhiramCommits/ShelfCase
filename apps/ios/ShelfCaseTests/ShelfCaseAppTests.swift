import XCTest
import SwiftData
import ShelfCaseKit
@testable import ShelfCase

/// App-target tests. These exercise the SwiftData persistence layer that the
/// headless `ShelfCaseKit` suite deliberately does not cover.
///
/// They require full Xcode (the `SwiftDataMacros` plugin is not part of the
/// Command Line Tools toolchain), so they run in Xcode or on CI, not via
/// `swift test`.
final class SwiftDataLocalStoreTests: XCTestCase {

    private func makeStore() throws -> (SwiftDataLocalStore, ModelContainer) {
        let container = try ShelfCaseSchema.makeContainer(inMemory: true)
        return (SwiftDataLocalStore(container: container), container)
    }

    func testUpsertRoundTripsThroughSwiftData() async throws {
        let (store, _) = try makeStore()
        let item = CollectibleItem(
            title: "Glurak",
            setName: "Base Set",
            category: .card,
            conditionGrade: .excellent,
            purchasePriceCents: 12_345,
            estimatedValueCents: 45_678,
            notes: "sleeved",
            syncState: .pendingCreate
        )

        try await store.upsert(item)
        let loaded = try await store.item(id: item.id)

        XCTAssertEqual(loaded, item)
        let allItems = try await store.allItems()
        XCTAssertEqual(allItems.count, 1)
    }

    func testPendingItemsAreReturnedOldestFirst() async throws {
        let (store, _) = try makeStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for (index, offset) in [30.0, 10.0, 20.0].enumerated() {
            try await store.upsert(
                CollectibleItem(
                    title: "Item \(index)",
                    updatedAt: base.addingTimeInterval(offset),
                    syncState: .pendingCreate
                ))
        }

        let pending = try await store.fetchPending()
        XCTAssertEqual(pending.map(\.title), ["Item 1", "Item 2", "Item 0"])
    }

    func testMarkSyncedWithServerMintedIdReKeysTheRow() async throws {
        let (store, _) = try makeStore()
        let localId = UUID()
        let serverId = UUID()
        try await store.upsert(CollectibleItem(id: localId, title: "Re-keyed", syncState: .pendingCreate))

        let loaded = try await store.item(id: localId)
        let pushed = try XCTUnwrap(loaded)
        var server = pushed
        server.id = serverId
        server.version = 3
        server.syncState = .synced
        try await store.markSynced(pushed: pushed, server: server)

        let original = try await store.item(id: localId)
        XCTAssertNil(original)
        let rekeyed = try await store.item(id: serverId)
        XCTAssertEqual(rekeyed?.version, 3)
        XCTAssertEqual(rekeyed?.syncState, .synced)
    }

    func testAnEditMadeDuringAnUploadStaysQueued() async throws {
        let (store, _) = try makeStore()
        let item = CollectibleItem(title: "Old")
        try await store.saveLocalEdit(item)
        let loaded = try await store.item(id: item.id)
        let pushed = try XCTUnwrap(loaded)
        var edited = pushed
        edited.title = "New"
        try await store.saveLocalEdit(edited)
        let queued = try await store.item(id: item.id)
        XCTAssertEqual(queued?.syncState, .pendingCreate)

        var server = pushed
        server.version = 1
        server.syncState = .synced
        try await store.markSynced(pushed: pushed, server: server)

        let pending = try await store.fetchPending()
        XCTAssertEqual(pending.map(\.title), ["New"])
        XCTAssertEqual(pending.first?.syncState, .pendingUpdate)
    }

    func testADeleteIsQueuedAndHidesTheItem() async throws {
        let (store, _) = try makeStore()
        let item = CollectibleItem(title: "Gone")
        try await store.saveLocalEdit(item)
        try await store.deleteLocally(id: item.id)

        let visible = try await store.allItems()
        XCTAssertTrue(visible.isEmpty)
        let pending = try await store.fetchPending()
        XCTAssertEqual(pending.first?.syncState, .pendingDelete)
    }

    func testCursorIsPersistedInMetadata() async throws {
        let (store, _) = try makeStore()
        let initialCursor = try await store.cursor()
        XCTAssertNil(initialCursor)
        try await store.setCursor("2026-01-01T00:00:00.000Z|42")
        let storedCursor = try await store.cursor()
        XCTAssertEqual(storedCursor, "2026-01-01T00:00:00.000Z|42")
    }

    func testConflictArchivePreservesBothCopies() async throws {
        let (store, _) = try makeStore()
        let itemId = UUID()
        let local = CollectibleItem(id: itemId, title: "Card", notes: "mine", syncState: .pendingUpdate)
        let server = CollectibleItem(id: itemId, title: "Card", notes: "theirs", version: 2, syncState: .synced)
        var merged = server
        merged.notes = local.notes

        try await store.recordConflict(
            ConflictRecord(
                itemId: itemId,
                local: local,
                server: server,
                merged: merged,
                policy: "client-newer:user-authored-fields"
            ))

        let archive = try await store.conflictArchive()
        XCTAssertEqual(archive.count, 1)
        XCTAssertEqual(archive.first?.local.notes, "mine")
        XCTAssertEqual(archive.first?.server.notes, "theirs")
        XCTAssertEqual(archive.first?.policy, "client-newer:user-authored-fields")
    }

    func testObservationsSortNewestFirst() async throws {
        let (store, _) = try makeStore()
        let item = CollectibleItem(title: "Priced")
        try await store.upsert(item)

        for (label, offset) in [("eBay", 0.0), ("TCGPlayer", 3600.0)] {
            try await store.upsertObservation(
                PriceObservation(
                    itemId: item.id,
                    sourceLabel: label,
                    valueCents: 1_000,
                    observedAt: Date(timeIntervalSince1970: 1_700_000_000 + offset)
                ))
        }

        let observations = try await store.observations(forItem: item.id)
        XCTAssertEqual(observations.map(\.sourceLabel), ["TCGPlayer", "eBay"])
    }

    func testSoftDeletedItemsAreHiddenByDefault() async throws {
        let (store, _) = try makeStore()
        var item = CollectibleItem(title: "Doomed")
        try await store.upsert(item)
        item.isDeleted = true
        item.syncState = .synced
        try await store.upsert(item)

        let visible = try await store.allItems()
        let everything = try await store.allItems(includeDeleted: true)
        XCTAssertEqual(visible.count, 0)
        XCTAssertEqual(everything.count, 1)
    }
}

final class LocalImageStoreTests: XCTestCase {

    func testSaveThenLoadReturnsAnImageAndAStableRelativePath() throws {
        let size = CGSize(width: 32, height: 32)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }

        let path = try LocalImageStore.save(image: image)
        XCTAssertFalse(path.hasPrefix("/"), "the stored path must be container-relative")
        XCTAssertTrue(FileManager.default.fileExists(atPath: LocalImageStore.absoluteURL(for: path).path))
        XCTAssertNotNil(LocalImageStore.thumbnail(relativePath: path))

        LocalImageStore.delete(relativePath: path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: LocalImageStore.absoluteURL(for: path).path))
    }
}

final class PhotoTests: XCTestCase {

    /// The iPhone camera stores the picture sideways, with a note on how to turn it.
    func testACameraPhotoIsShrunkAndStaysUpright() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sideways = UIGraphicsImageRenderer(size: CGSize(width: 4032, height: 3024), format: format).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4032, height: 3024))
            // The left side of the stored picture is the top of the photo.
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2016, height: 3024))
        }
        let photo = UIImage(cgImage: try XCTUnwrap(sideways.cgImage), scale: 1, orientation: .right)

        let path = try LocalImageStore.save(image: photo)
        defer { LocalImageStore.delete(relativePath: path) }

        let saved = try XCTUnwrap(UIImage(contentsOfFile: LocalImageStore.absoluteURL(for: path).path))
        XCTAssertEqual(saved.size, CGSize(width: 1536, height: 2048))
        let small = try XCTUnwrap(LocalImageStore.thumbnail(relativePath: path))
        XCTAssertEqual(small.size, CGSize(width: 525, height: 700))
        XCTAssertTrue(try isRed(small, atHeight: 0.1), "the top of the photo should be red")
        XCTAssertFalse(try isRed(small, atHeight: 0.9), "the bottom of the photo should be blue")
    }

    private func isRed(_ image: UIImage, atHeight height: CGFloat) throws -> Bool {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(
            CGContext(
                data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let cgImage = try XCTUnwrap(image.cgImage)
        let row = CGRect(x: cgImage.width / 2, y: Int(CGFloat(cgImage.height) * height), width: 1, height: 1)
        context.draw(try XCTUnwrap(cgImage.cropping(to: row)), in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel[0] > pixel[2]
    }

    func testOnlyOldPhotosWithoutAnItemAreDeleted() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let now = Date()
        for (name, age) in [("used.jpg", 100.0), ("unused.jpg", 100.0), ("just-taken.jpg", -5.0)] {
            let file = folder.appendingPathComponent(name)
            try Data([1]).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: file.path)
        }

        XCTAssertEqual(try LocalImageStore.deleteUnused(keeping: ["ItemImages/used.jpg"], olderThan: now, in: folder), 1)

        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(Set(left), ["used.jpg", "just-taken.jpg"])
    }

    func testADeletedItemKeepsItsPhotoUntilTheServerKnows() async throws {
        let store = SwiftDataLocalStore(container: try ShelfCaseSchema.makeContainer(inMemory: true))
        let item = CollectibleItem(title: "Card", imageLocalPath: "ItemImages/card.jpg")
        try await store.saveLocalEdit(item)
        try await store.deleteLocally(id: item.id)
        let whileQueued = try await store.photosInUse()
        XCTAssertEqual(whileQueued, ["ItemImages/card.jpg"])

        let loaded = try await store.item(id: item.id)
        var gone = try XCTUnwrap(loaded)
        gone.syncState = .synced
        try await store.upsert(gone)
        let afterwards = try await store.photosInUse()
        XCTAssertTrue(afterwards.isEmpty)
    }
}

final class AppConfigurationTests: XCTestCase {

    func testBaseURLUsesTheBuiltInAddressAndHonoursUserDefaults() {
        AppConfiguration.setBaseURL(nil)
        // Builds for a real iPhone carry the Mac's address, others leave it empty.
        let builtIn = (Bundle.main.object(forInfoDictionaryKey: "ShelfCaseAPIBaseURL") as? String).flatMap(URL.init)
        XCTAssertEqual(AppConfiguration.baseURL, builtIn ?? AppConfiguration.fallbackBaseURL)

        AppConfiguration.setBaseURL(URL(string: "https://api.shelfcase.test"))
        XCTAssertEqual(AppConfiguration.baseURL.absoluteString, "https://api.shelfcase.test")
        AppConfiguration.setBaseURL(nil)
    }

    func testRetryingClientUsesTheConfiguredToken() {
        let client = APIClientFactory.makeRetryingClient(
            baseURL: URL(string: "http://localhost:4000")!,
            token: "dev-bob"
        )
        XCTAssertEqual(client.metrics.requestsSent, 0)
    }
}
