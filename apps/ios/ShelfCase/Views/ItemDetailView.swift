import SwiftUI
import SwiftData
import ShelfCaseKit

/// Editable detail screen: photo, grade, notes, price history and the two
/// marketplace actions.
struct ItemDetailView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    let item: ItemEntity

    /// The form edits a copy. Editing the stored item directly would save half-typed text that never syncs.
    @State private var draft: CollectibleItem
    /// What the draft started from. Differs from the item once a sync brought something new.
    @State private var original: CollectibleItem

    @State private var observations: [PriceObservation] = []
    @State private var wishlistSheet = false
    @State private var tradeSheet = false
    @State private var confirmDelete = false
    @State private var errorMessage: String?

    init(item: ItemEntity) {
        self.item = item
        _draft = State(initialValue: item.asDomain)
        _original = State(initialValue: item.asDomain)
    }

    private var isDirty: Bool { !draft.hasSameContent(as: original) }

    var body: some View {
        Form {
            Section {
                HStack {
                    Spacer()
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.secondary.opacity(0.12))
                            .frame(width: 220, height: 220)
                        ThumbnailView(path: item.imageLocalPath)
                            .frame(width: 220, height: 220)
                    }
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }

            Section("Valuation") {
                LabeledContent("Estimated", value: CurrencyFormat.string(cents: item.estimatedValueCents))
                LabeledContent("Paid", value: CurrencyFormat.string(cents: item.purchasePriceCents))
                LabeledContent(
                    "Unrealised",
                    value: CurrencyFormat.string(cents: item.estimatedValueCents - item.purchasePriceCents)
                )
                .foregroundStyle(item.estimatedValueCents >= item.purchasePriceCents ? .green : .red)

                if observations.count >= 2 {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Price history").font(.caption).foregroundStyle(.secondary)
                        Sparkline(values: observations.map(\.valueCents))
                            .frame(height: 56)
                    }
                } else {
                    Text("Not enough observations for a trend yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Details") {
                TextField("Title", text: $draft.title)
                TextField("Set", text: $draft.setName)
                Picker("Category", selection: $draft.category) {
                    ForEach(ItemCategory.allCases, id: \.self) { value in
                        Text(value.rawValue.capitalized).tag(value)
                    }
                }
                Picker("Grade", selection: $draft.conditionGrade) {
                    ForEach(ConditionGrade.allCases.sorted { $0.rank > $1.rank }, id: \.self) { value in
                        Text(value.displayName).tag(value)
                    }
                }
                TextField("Notes", text: $draft.notes, axis: .vertical)
                    .lineLimit(2...6)
            }

            Section("Marketplace") {
                Button {
                    wishlistSheet = true
                } label: {
                    Label("Add to wishlist", systemImage: "star")
                }
                Button {
                    tradeSheet = true
                } label: {
                    Label("List for trade", systemImage: "arrow.left.arrow.right")
                }
            }

            Section("Sync") {
                LabeledContent("State", value: String(describing: item.syncState))
                LabeledContent("Version", value: "\(item.version)")
                LabeledContent("Updated", value: item.updatedAt.formatted(date: .abbreviated, time: .shortened))
            }

            Section {
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red).font(.footnote)
                }
                Button("Delete item", role: .destructive) { confirmDelete = true }
                    .confirmationDialog("Delete this item?", isPresented: $confirmDelete, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) { delete() }
                    }
            }
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: item.updatedAt) { _, _ in
            // Show what a sync brought, but never over something being typed.
            if !isDirty { reload() }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Save") { save() }
                    .disabled(!isDirty || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .task { await loadObservations() }
        .sheet(isPresented: $wishlistSheet) {
            WishlistSheet(seedTitle: item.title)
        }
        .sheet(isPresented: $tradeSheet) {
            ProposeTradeSheet(preselectedOffered: item.id)
        }
    }

    private func reload() {
        original = item.asDomain
        draft = original
    }

    private func save() {
        var edited = draft
        edited.title = edited.title.trimmingCharacters(in: .whitespacesAndNewlines)
        original = edited
        draft = edited
        Task {
            do {
                try await environment.save(edited)
            } catch {
                errorMessage = "The change could not be saved: \(error.localizedDescription)"
            }
        }
    }

    private func delete() {
        Task {
            do {
                try await environment.delete(id: item.id)
                dismiss()
            } catch {
                errorMessage = "The item could not be deleted: \(error.localizedDescription)"
            }
        }
    }

    private func loadObservations() async {
        observations = (try? await environment.store.observations(forItem: item.id)) ?? []
    }
}

// MARK: - Sparkline

struct Sparkline: View {
    let values: [Int]

    var body: some View {
        GeometryReader { geometry in
            let points = normalised(in: geometry.size)
            ZStack {
                if points.count >= 2 {
                    Path { path in
                        path.move(to: points[0])
                        for point in points.dropFirst() { path.addLine(to: point) }
                    }
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

                    Path { path in
                        path.move(to: CGPoint(x: points[0].x, y: geometry.size.height))
                        for point in points { path.addLine(to: point) }
                        path.addLine(to: CGPoint(x: points[points.count - 1].x, y: geometry.size.height))
                        path.closeSubpath()
                    }
                    .fill(Color.accentColor.opacity(0.15))
                }
            }
        }
        .accessibilityLabel("Price history, \(values.count) observations")
    }

    /// Newest-first input is reversed so the line reads left-to-right in time.
    private func normalised(in size: CGSize) -> [CGPoint] {
        let series = Array(values.reversed())
        guard series.count >= 2 else { return [] }
        let minimum = series.min() ?? 0
        let maximum = series.max() ?? 1
        let span = max(1, maximum - minimum)
        let step = size.width / CGFloat(series.count - 1)
        return series.enumerated().map { index, value in
            let ratio = CGFloat(value - minimum) / CGFloat(span)
            return CGPoint(x: CGFloat(index) * step, y: size.height - ratio * (size.height - 6) - 3)
        }
    }
}

// MARK: - Wishlist sheet

struct WishlistSheet: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    @State var seedTitle: String = ""
    @State private var maxPrice = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Notify me when an item matches") {
                    TextField("Title contains", text: $seedTitle)
                    TextField("At or below", text: $maxPrice)
                        .keyboardType(.decimalPad)
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red).font(.footnote)
                }
            }
            .navigationTitle("Wishlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { Task { await add() } }
                        .disabled(seedTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func add() async {
        guard let limit = Money.cents(from: maxPrice), limit > 0 else {
            errorMessage = "Enter a price like 12.50."
            return
        }
        guard let user = environment.currentUserId else {
            errorMessage = "Connect to the server once before using the wishlist."
            return
        }
        let entry = WishlistEntry(
            userId: user,
            titleQuery: seedTitle.trimmingCharacters(in: .whitespaces),
            maxPriceCents: limit
        )
        do {
            try await environment.store.upsertWishlist(environment.trades.addWishlist(entry))
            dismiss()
        } catch {
            errorMessage = "The wishlist needs a connection. Please try again."
        }
    }
}

// MARK: - Propose trade sheet

struct ProposeTradeSheet: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @Query(
        filter: #Predicate<ItemEntity> { $0.isSoftDeleted == false },
        sort: [SortDescriptor(\ItemEntity.title)])
    private var items: [ItemEntity]

    @State var preselectedOffered: UUID?
    @State private var offered: Set<UUID> = []
    @State private var requested: Set<UUID> = []
    @State private var errorMessage: String?
    @State private var isSubmitting = false

    var body: some View {
        NavigationStack {
            Form {
                Section("You offer") {
                    selectionList(items.filter(environment.isMine), selection: $offered)
                }
                Section("You want") {
                    selectionList(wanted, selection: $requested)
                }
                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red).font(.footnote) }
                }
            }
            .navigationTitle("Propose a swap")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Propose") { Task { await propose() } }
                        .disabled(!canPropose || isSubmitting)
                }
            }
            .onAppear {
                if let preselectedOffered { offered.insert(preselectedOffered) }
            }
        }
    }

    private var canPropose: Bool {
        !offered.isEmpty && receiver != nil && environment.currentUserId != nil
    }

    /// The owner of the requested items.
    private var receiver: UUID? {
        items.first { requested.contains($0.id) }?.ownerUserId
    }

    /// Other people's items. A trade has one partner, so after the first choice only theirs are left.
    private var wanted: [ItemEntity] {
        items.filter { !environment.isMine($0) && (receiver == nil || $0.ownerUserId == receiver) }
    }

    @ViewBuilder
    private func selectionList(_ items: [ItemEntity], selection: Binding<Set<UUID>>) -> some View {
        ForEach(items) { item in
            Button {
                if selection.wrappedValue.contains(item.id) {
                    selection.wrappedValue.remove(item.id)
                } else {
                    selection.wrappedValue.insert(item.id)
                }
            } label: {
                HStack {
                    Image(systemName: selection.wrappedValue.contains(item.id) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selection.wrappedValue.contains(item.id) ? Color.accentColor : .secondary)
                    VStack(alignment: .leading) {
                        Text(item.title).font(.subheadline)
                        Text(CurrencyFormat.string(cents: item.estimatedValueCents))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func propose() async {
        isSubmitting = true
        defer { isSubmitting = false }

        guard let receiver, let user = environment.currentUserId else { return }
        let trade = Trade(
            proposerUserId: user,
            receiverUserId: receiver,
            offeredItemIds: Array(offered),
            requestedItemIds: Array(requested)
        )

        // Optimistic: show it immediately, roll back if the server rejects.
        let entity = TradeEntity(domain: trade)
        modelContext.insert(entity)
        try? modelContext.save()

        do {
            _ = try await environment.trades.propose(trade)
            dismiss()
        } catch {
            modelContext.delete(entity)
            try? modelContext.save()
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            await Telemetry.shared.record(
                TelemetryEvent(
                    name: "trade.propose_failed",
                    errorMessage: error.localizedDescription
                ))
        }
    }
}
