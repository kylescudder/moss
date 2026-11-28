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
        var source: PlanPhotoViewer.Coordinator? = PlanPhotoViewer.Coordinator(photo: photo)
        let controller = QLPreviewController()
        XCTAssertEqual(source?.numberOfPreviewItems(in: controller), 1)
        let item = try XCTUnwrap(source?.previewController(controller, previewItemAt: 0))
        let url = try XCTUnwrap(item.previewItemURL)
        XCTAssertEqual(try Data(contentsOf: url), photo.jpeg)
        XCTAssertTrue(QLPreviewController.canPreview(item))

        // A second presentation must keep its own file when the first closes.
        let secondSource = PlanPhotoViewer.Coordinator(photo: photo)
        let secondItem = secondSource.previewController(controller, previewItemAt: 0)
        let secondURL = try XCTUnwrap(secondItem.previewItemURL)
        XCTAssertNotEqual(url, secondURL)
        source = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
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
}
