import ImageIO
import QuickLook
import PowerSync
import UIKit
import XCTest
@testable import AppUnderTest

final class PlanPhotoTests: XCTestCase {
    func testLargePhotoIsResizedAndSurvivesPersistenceForEveryPlanType() throws {
        let input = UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 2000)).image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
        }
        let photo = try PlanPhoto.prepare(XCTUnwrap(input.jpegData(compressionQuality: 1)))
        XCTAssertLessThanOrEqual(photo.jpeg.count, 120_000)
        let image = try XCTUnwrap(UIImage(data: photo.jpeg))
        XCTAssertLessThanOrEqual(max(image.size.width, image.size.height), 1600)
        for kind in ItineraryItemKind.allCases {
            var draft = ItineraryItemDraft()
            draft.kind = kind
            draft.title = "Photo plan"
            draft.photos = [photo]
            XCTAssertTrue(draft.isValid)
            XCTAssertEqual(PlanPhoto.decode(try PlanPhoto.encode(draft.photos)), [photo])
        }
    }

    @MainActor
    func testNativePreviewUsesStoredJPEGAndRemovesTemporaryFileOnDismissal() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 60)).image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 60))
        }
        let photo = try PlanPhoto.prepare(XCTUnwrap(image.jpegData(compressionQuality: 1)))
        let other = try PlanPhoto.prepare(XCTUnwrap(image.jpegData(compressionQuality: 0.5)))
        var source: PlanPhotoViewer.Coordinator? = PlanPhotoViewer.Coordinator(photos: [photo, other])
        let controller = QLPreviewController()
        // Every photo of the plan is a preview item, so the viewer can swipe between them.
        XCTAssertEqual(source?.numberOfPreviewItems(in: controller), 2)
        let item = try XCTUnwrap(source?.previewController(controller, previewItemAt: 0))
        let url = try XCTUnwrap(item.previewItemURL)
        XCTAssertEqual(try Data(contentsOf: url), photo.jpeg)
        XCTAssertTrue(QLPreviewController.canPreview(item))
        let otherItem = try XCTUnwrap(source?.previewController(controller, previewItemAt: 1))
        let otherURL = try XCTUnwrap(otherItem.previewItemURL)
        XCTAssertEqual(try Data(contentsOf: otherURL), other.jpeg)

        // A second presentation must keep its own files when the first closes.
        let secondSource = PlanPhotoViewer.Coordinator(photos: [photo])
        let secondItem = secondSource.previewController(controller, previewItemAt: 0)
        let secondURL = try XCTUnwrap(secondItem.previewItemURL)
        XCTAssertNotEqual(url, secondURL)
        source = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: otherURL.path))
        XCTAssertEqual(try Data(contentsOf: secondURL), photo.jpeg)
    }

    func testManyPhotosPersistWithOnlyThreeFavouritePreviews() throws {
        var photos = (0..<20).map { _ in PlanPhoto(id: UUID(), jpeg: Data([0xff, 0xd8, 0xff, 0xd9])) }
        photos[4].favoriteSlot = 1
        photos[9].favoriteSlot = 2
        photos[19].favoriteSlot = 3
        XCTAssertEqual(PlanPhoto.decode(try PlanPhoto.encode(photos)), photos)
        XCTAssertEqual(PlanPhoto.favorites(in: photos).map(\.id), [photos[4].id, photos[9].id, photos[19].id])
        XCTAssertNil(PlanPhoto.availableFavoriteSlot(in: photos))
        photos[19].favoriteSlot = nil
        XCTAssertEqual(PlanPhoto.availableFavoriteSlot(in: photos), 3)
        photos[0].favoriteSlot = 4
        XCTAssertThrowsError(try PlanPhoto.encode(photos))
        photos[0].favoriteSlot = 1
        XCTAssertThrowsError(try PlanPhoto.encode(photos))
    }

    @MainActor
    func testOfflinePhotoCollectionAndFavouritesSurviveReloadAndRemoval() async throws {
        let database = PowerSyncDatabase(schema: DatabaseSchema.schema, dbFilename: "photo-tests-\(UUID()).sqlite")
        let owner = UUID()
        let trip = Trip(id: UUID(), ownerID: owner, title: "Photo trip", destination: "Portugal")
        try await database.execute(sql: "insert into trips (id, owner_id, title, destination) values (?, ?, ?, ?)", parameters: [trip.id.uuidString.lowercased(), owner.uuidString.lowercased(), trip.title, trip.destination])
        let repository = ItineraryRepository(database: database)
        repository.startWatching(userID: owner.uuidString.lowercased())
        var draft = ItineraryItemDraft()
        draft.title = "Photo walk"
        draft.photos = (0..<10).map { index in
            PlanPhoto(id: UUID(), favoriteSlot: index < 3 ? index + 1 : nil, jpeg: Data([0xff, 0xd8, 0xff, 0xd9]))
        }
        let expected = draft.photos
        let created = await repository.create(draft, trip: trip)
        XCTAssertTrue(created)
        await repository.refresh()
        let item = try XCTUnwrap(repository.items.first)
        XCTAssertEqual(Set(item.photos), Set(expected))
        XCTAssertEqual(item.favoritePhotos.map(\.id), Array(expected.prefix(3)).map(\.id))
        draft.photos.removeAll { $0.id == expected[0].id }
        draft.photos[8].favoriteSlot = 1
        let updated = await repository.update(item, with: draft)
        XCTAssertTrue(updated)
        repository.stopWatching()
        let reloaded = ItineraryRepository(database: database)
        reloaded.startWatching(userID: owner.uuidString.lowercased())
        await reloaded.refresh()
        let saved = try XCTUnwrap(reloaded.items.first)
        XCTAssertEqual(saved.photos.count, 9)
        XCTAssertEqual(saved.favoritePhotos.map(\.id), [expected[9].id, expected[1].id, expected[2].id])
        XCTAssertFalse(saved.photos.contains { $0.id == expected[0].id })
        reloaded.stopWatching()
        try await database.close(deleteDatabase: true)
    }

    func testInvalidImageAndDuplicateOrOversizedPhotosAreRefused() throws {
        XCTAssertThrowsError(try PlanPhoto.prepare(Data("not an image".utf8)))
        let photo = PlanPhoto(id: UUID(), jpeg: Data([0xff, 0xd8, 0xff, 0xd9]))
        XCTAssertThrowsError(try PlanPhoto.encode(Array(repeating: photo, count: 4)))
        XCTAssertThrowsError(try PlanPhoto.encode([photo, photo]))
        XCTAssertThrowsError(try PlanPhoto.encode([PlanPhoto(id: UUID(), jpeg: Data(repeating: 0, count: 120_001))]))
        XCTAssertEqual(PlanPhoto.decode(nil), [])
        XCTAssertEqual(PlanPhoto.decode(try PlanPhoto.encode([])), [])
    }

    func testLegacyPhotoIDsMatchMigration() {
        let plan = UUID(uuidString: "3f2504e0-4f89-41d3-9a0c-0305e82c3301")!
        let photo = UUID(uuidString: "9b2c7f1e-5d3a-4c6b-8e1f-2a4d6c8e0b13")!
        // select public.legacy_plan_photo_id(plan, photo)
        XCTAssertEqual(PlanPhoto.legacyID(planID: plan, photoID: photo), UUID(uuidString: "16e965fa-af05-4bc3-adac-83282dae160c"))
    }

    /// Until the server's migrated `plan_photos` rows sync, legacy photos must still show,
    /// and an edit must update those server copies rather than hide them.
    @MainActor
    func testLegacyPhotosShowAndEditWithoutSyncedLibrary() async throws {
        let database = PowerSyncDatabase(schema: DatabaseSchema.schema, dbFilename: "legacy-photo-tests-\(UUID()).sqlite")
        let owner = UUID()
        let trip = Trip(id: UUID(), ownerID: owner, title: "Legacy trip", destination: "Spain")
        let itemID = UUID()
        let legacy = (0..<3).map { _ in PlanPhoto(id: UUID(), jpeg: Data([0xff, 0xd8, 0xff, 0xd9])) }
        try await database.execute(sql: "insert into trips (id, owner_id, title, destination) values (?, ?, ?, ?)", parameters: [trip.id.uuidString.lowercased(), owner.uuidString.lowercased(), trip.title, trip.destination])
        try await database.execute(
            sql: "insert into itinerary_items (id, owner_id, trip_id, kind, title, starts_at, ends_at, photos_json, sort_order) values (?, ?, ?, 'activity', 'Old walk', ?, ?, ?, 0)",
            parameters: [itemID.uuidString.lowercased(), owner.uuidString.lowercased(), trip.id.uuidString.lowercased(), Date().iso8601, Date().iso8601, try PlanPhoto.encode(legacy)]
        )
        let repository = ItineraryRepository(database: database)
        repository.startWatching(userID: owner.uuidString.lowercased())
        await repository.refresh()
        let item = try XCTUnwrap(repository.items.first)
        let migratedIDs = legacy.map { PlanPhoto.legacyID(planID: itemID, photoID: $0.id) }
        XCTAssertFalse(item.hasPhotoLibrary)
        XCTAssertEqual(item.favoritePhotos.map(\.id), migratedIDs)

        var draft = ItineraryItemDraft(item: item)
        draft.photos.removeAll { $0.id == migratedIDs[0] }
        draft.photos[0].favoriteSlot = nil
        let updated = await repository.update(item, with: draft)
        XCTAssertTrue(updated)
        await repository.refresh()
        let saved = try XCTUnwrap(repository.items.first)
        XCTAssertTrue(saved.hasPhotoLibrary)
        XCTAssertEqual(saved.photos.map(\.id).sorted { $0.uuidString < $1.uuidString }, Array(migratedIDs.dropFirst()).sorted { $0.uuidString < $1.uuidString })
        XCTAssertEqual(saved.favoritePhotos.map(\.id), [migratedIDs[2]])
        repository.stopWatching()
        try await database.close(deleteDatabase: true)
    }
}
