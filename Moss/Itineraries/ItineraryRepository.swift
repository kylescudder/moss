import Combine
import Foundation
import PowerSync

/// Every itinerary item for the signed-in account, watched once and grouped
/// by trip, so the trip detail and Today screens read the same rows.
@MainActor
final class ItineraryRepository: ObservableObject {
    @Published private(set) var items: [ItineraryItem] = []
    @Published private(set) var isLoading = false
    @Published var lastError: String?

    private let database: PowerSyncDatabaseProtocol
    private var watchTask: Task<Void, Never>?
    private var userID: String?

    init(database: PowerSyncDatabaseProtocol) {
        self.database = database
    }

    deinit { watchTask?.cancel() }

    func items(for tripID: UUID) -> [ItineraryItem] {
        items.filter { $0.tripID == tripID }
    }

    /// Items starting today, across every trip.
    func todaysItems(on date: Date = Date(), calendar: Calendar = .current) -> [ItineraryItem] {
        items.filter { item in
            guard let startsAt = item.startsAt else { return false }
            return calendar.isDate(startsAt, inSameDayAs: date)
        }
    }

    func startWatching(userID: String) {
        guard self.userID != userID || watchTask == nil else { return }
        self.userID = userID
        watchTask?.cancel()
        isLoading = true
        let database = database
        watchTask = Task { [weak self] in
            do {
                let stream = try database.watch(
                    sql: Self.selectSQL,
                    parameters: [userID],
                    mapper: ItineraryItem.from(cursor:)
                )
                for try await rows in stream {
                    guard !Task.isCancelled else { return }
                    self?.items = rows.compactMap { $0 }
                    self?.isLoading = false
                }
            } catch {
                self?.isLoading = false
                Log.error(error, category: "itinerary.watch")
            }
        }
    }

    func stopWatching() {
        watchTask?.cancel()
        watchTask = nil
        userID = nil
        items = []
        isLoading = false
        lastError = nil
    }

    func refresh() async {
        guard let userID else { return }
        do {
            let rows = try await database.getAll(
                sql: Self.selectSQL,
                parameters: [userID],
                mapper: ItineraryItem.from(cursor:)
            )
            items = rows.compactMap { $0 }
            isLoading = false
        } catch {
            Log.error(error, category: "itinerary.refresh")
        }
    }

    /// Items belong to the trip's owner, whoever adds them, so they sync to
    /// everyone the trip is shared with.
    func create(_ draft: ItineraryItemDraft, trip: Trip) async -> Bool {
        guard userID != nil, draft.isValid else { return false }
        let tripID = trip.id
        let itemID = UUID()
        let now = Date().iso8601
        let sortOrder = items(for: tripID).count
        do {
            try await database.writeTransaction { transaction in
                try transaction.execute(
                    sql: """
                    insert into itinerary_items
                      (id, owner_id, trip_id, kind, title, location_name, destination_name, transport_mode, starts_at, ends_at,
                       notes, sort_order, created_at, updated_at)
                    values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    parameters: [
                        itemID.uuidString.lowercased(),
                        trip.ownerID.uuidString.lowercased(),
                        tripID.uuidString.lowercased(),
                        draft.kind.rawValue,
                        draft.title.nilIfBlank,
                        draft.locationName.nilIfBlank,
                        draft.kind == .transport ? draft.destinationName.nilIfBlank : nil,
                        draft.kind == .transport ? draft.transportMode?.rawValue : nil,
                        draft.startsAt.iso8601,
                        draft.endsAt.iso8601,
                        draft.notes.nilIfBlank,
                        sortOrder,
                        now,
                        now,
                    ]
                )
                try Self.savePhotos(draft.photos, previous: [], itemID: itemID, tripID: tripID, ownerID: trip.ownerID, transaction: transaction)
            }
            lastError = nil
            return true
        } catch {
            Log.error(error, category: "itinerary.create")
            lastError = "Moss couldn't save this item. Please try again."
            return false
        }
    }

    func update(_ item: ItineraryItem, with draft: ItineraryItemDraft) async -> Bool {
        guard draft.isValid else { return false }
        do {
            try await database.writeTransaction { transaction in
                try transaction.execute(
                    sql: """
                    update itinerary_items set
                      kind = ?, title = ?, location_name = ?, destination_name = ?, transport_mode = ?, starts_at = ?, ends_at = ?,
                      notes = ?, updated_at = ?
                    where id = ?
                    """,
                    parameters: [
                        draft.kind.rawValue,
                        draft.title.nilIfBlank,
                        draft.locationName.nilIfBlank,
                        draft.kind == .transport ? draft.destinationName.nilIfBlank : nil,
                        draft.kind == .transport ? draft.transportMode?.rawValue : nil,
                        draft.startsAt.iso8601,
                        draft.endsAt.iso8601,
                        draft.notes.nilIfBlank,
                        Date().iso8601,
                        item.id.uuidString.lowercased(),
                    ]
                )
                if !item.hasPhotoLibrary {
                    // Copy the legacy photos under the IDs migration 0010 gives them, so the
                    // upload updates the server's copies instead of hiding or duplicating them.
                    try Self.savePhotos(item.photos, previous: [], itemID: item.id, tripID: item.tripID, ownerID: item.ownerID, transaction: transaction)
                }
                try Self.savePhotos(draft.photos, previous: item.photos, itemID: item.id, tripID: item.tripID, ownerID: item.ownerID, transaction: transaction)
            }
            lastError = nil
            return true
        } catch {
            Log.error(error, category: "itinerary.update")
            lastError = "Moss couldn't save this item. Please try again."
            return false
        }
    }

    /// Only changed attachments enter the CRUD queue; each upload stays bounded.
    nonisolated private static func savePhotos(_ photos: [PlanPhoto], previous: [PlanPhoto], itemID: UUID, tripID: UUID, ownerID: UUID, transaction: any Transaction) throws {
        let now = Date().iso8601
        let ids = Set(photos.map(\.id))
        for old in previous {
            if !ids.contains(old.id) {
                try transaction.execute(sql: "update plan_photos set deleted_at = ?, updated_at = ? where id = ?", parameters: [now, now, old.id.uuidString.lowercased()])
            } else if old.favoriteSlot != photos.first(where: { $0.id == old.id })?.favoriteSlot {
                try transaction.execute(sql: "update plan_photos set favorite_slot = null, updated_at = ? where id = ?", parameters: [now, old.id.uuidString.lowercased()])
            }
        }
        let originals = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        for photo in photos {
            if let old = originals[photo.id] {
                if old.favoriteSlot != photo.favoriteSlot {
                    try transaction.execute(sql: "update plan_photos set favorite_slot = ?, updated_at = ? where id = ?", parameters: [photo.favoriteSlot, now, photo.id.uuidString.lowercased()])
                }
            } else {
                try transaction.execute(
                    sql: "insert into plan_photos (id, owner_id, trip_id, item_id, jpeg, favorite_slot, created_at, updated_at) values (?, ?, ?, ?, ?, ?, ?, ?)",
                    parameters: [photo.id.uuidString.lowercased(), ownerID.uuidString.lowercased(), tripID.uuidString.lowercased(), itemID.uuidString.lowercased(), photo.jpeg.base64EncodedString(), photo.favoriteSlot, now, now]
                )
            }
        }
    }

    /// A narrow patch preserves edits to the plan while visit progress syncs.
    func setVisited(_ visited: Bool, for item: ItineraryItem) async -> Bool {
        guard userID != nil else { return false }
        do {
            let now = Date().iso8601
            try await database.execute(
                sql: "update itinerary_items set visited_at = ?, updated_at = ? where id = ?",
                parameters: [visited ? now : nil, now, item.id.uuidString.lowercased()]
            )
            lastError = nil
            return true
        } catch {
            Log.error(error, category: "itinerary.visit")
            lastError = "Moss couldn't save your visit. Please try again."
            return false
        }
    }

    func softDelete(_ item: ItineraryItem) async {
        do {
            let now = Date().iso8601
            try await database.execute(
                sql: "update itinerary_items set deleted_at = ?, updated_at = ? where id = ?",
                parameters: [now, now, item.id.uuidString.lowercased()]
            )
        } catch {
            Log.error(error, category: "itinerary.delete")
        }
    }

    /// Items of every visible trip, including trips shared with the account.
    /// Items of deleted trips stay hidden until the server tombstones them.
    /// `attached_photos_json` is null only while a plan has no `plan_photos` rows at all
    /// (not even tombstones), so its legacy `photos_json` still shows until they sync.
    private static let selectSQL = """
        select itinerary_items.*, case
          when exists (select 1 from plan_photos where item_id = itinerary_items.id) then (
            select json_group_array(json_object('id', id, 'jpeg', jpeg, 'favorite_slot', favorite_slot))
            from (select id, jpeg, favorite_slot from plan_photos
                  where item_id = itinerary_items.id and deleted_at is null
                  order by created_at, id)
          )
        end as attached_photos_json from itinerary_items
        join trips on trips.id = itinerary_items.trip_id
        where itinerary_items.deleted_at is null
          and trips.deleted_at is null
          and (
            trips.owner_id = ?1
            or trips.id in (select trip_id from trip_members where user_id = ?1)
            or trips.owner_id in (select library_id from library_members where user_id = ?1)
          )
        order by itinerary_items.starts_at asc, itinerary_items.sort_order asc
        """
}
