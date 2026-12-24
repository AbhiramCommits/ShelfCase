import Foundation

/// A physical collectible owned by a user.
public struct CollectibleItem: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var setName: String
    public var category: ItemCategory
    public var conditionGrade: ConditionGrade
    public var purchasePriceCents: Int
    public var estimatedValueCents: Int
    public var acquiredAt: Date
    public var notes: String
    public var imageLocalPath: String?
    public var updatedAt: Date
    public var version: Int
    public var isDeleted: Bool
    public var syncState: SyncState

    /// Ownership. Server authoritative — the sync engine never lets the client
    /// win on this field.
    public var ownerUserId: UUID?

    private enum CodingKeys: String, CodingKey {
        case id, title, setName, category, conditionGrade, purchasePriceCents
        case estimatedValueCents, acquiredAt, notes, imageLocalPath, updatedAt
        case version, isDeleted, syncState, ownerUserId
    }

    public init(
        id: UUID = UUID(),
        title: String,
        setName: String = "",
        category: ItemCategory = .card,
        conditionGrade: ConditionGrade = .nearMint,
        purchasePriceCents: Int = 0,
        estimatedValueCents: Int = 0,
        acquiredAt: Date = Date(),
        notes: String = "",
        imageLocalPath: String? = nil,
        updatedAt: Date = Date(),
        version: Int = 1,
        isDeleted: Bool = false,
        syncState: SyncState = .pendingCreate,
        ownerUserId: UUID? = nil
    ) {
        self.id = id
        self.title = title
        self.setName = setName
        self.category = category
        self.conditionGrade = conditionGrade
        self.purchasePriceCents = purchasePriceCents
        self.estimatedValueCents = estimatedValueCents
        self.acquiredAt = acquiredAt
        self.notes = notes
        self.imageLocalPath = imageLocalPath
        self.updatedAt = updatedAt
        self.version = version
        self.isDeleted = isDeleted
        self.syncState = syncState
        self.ownerUserId = ownerUserId
    }

    /// Convenience initializer from the wire payload where sync state is implied.
    public static func fromServer(_ item: CollectibleItem) -> CollectibleItem {
        var copy = item
        copy.syncState = .synced
        return copy
    }
}

// MARK: - Queueing local changes

extension CollectibleItem {
    /// This item as a queued user edit. `stored` is what the store holds now.
    public func queuedEdit(over stored: CollectibleItem?, now: Date = Date()) -> CollectibleItem {
        var edited = self
        edited.updatedAt = Self.after(stored?.updatedAt, now)
        // The server does not know an item whose create is still queued, so it stays a create.
        edited.syncState = stored == nil || stored?.syncState == .pendingCreate ? .pendingCreate : .pendingUpdate
        return edited
    }

    public func queuedDelete(now: Date = Date()) -> CollectibleItem {
        var deleted = self
        deleted.isDeleted = true
        deleted.updatedAt = Self.after(updatedAt, now)
        deleted.syncState = .pendingDelete
        return deleted
    }

    /// The stored item after the server accepted `pushed`. If the user changed it in the meantime,
    /// or the server kept an earlier version, the change stays queued on top of the server's version.
    public func afterPush(of pushed: CollectibleItem, server: CollectibleItem) -> CollectibleItem {
        var result = self
        result.id = server.id
        result.version = server.version
        result.ownerUserId = server.ownerUserId
        let changedSince = updatedAt != pushed.updatedAt
        let accepted = pushed.syncState == .pendingDelete || server.hasSameContent(as: pushed)
        if changedSince || !accepted {
            result.syncState = isDeleted ? .pendingDelete : .pendingUpdate
        } else {
            result.updatedAt = server.updatedAt
            result.isDeleted = server.isDeleted
            result.syncState = .synced
        }
        return result
    }

    /// Whether the fields a user can edit are the same.
    public func hasSameContent(as other: CollectibleItem) -> Bool {
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return trimmed(title) == trimmed(other.title) && setName == other.setName && category == other.category
            && conditionGrade == other.conditionGrade && purchasePriceCents == other.purchasePriceCents
            && estimatedValueCents == other.estimatedValueCents && notes == other.notes
            && imageLocalPath == other.imageLocalPath && isDeleted == other.isDeleted
    }

    /// `updatedAt` tells two edits apart, so it always moves forward, even if the clock does not.
    private static func after(_ previous: Date?, _ now: Date) -> Date {
        guard let previous, previous >= now else { return now }
        return previous.addingTimeInterval(0.001)
    }
}
