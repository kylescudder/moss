import SwiftUI
import XCTest
@testable import AppUnderTest

@MainActor
final class MapRouteColorTests: XCTestCase {
    func testRouteColourDefaultsToYellowAndSurvivesRecreatingStorage() throws {
        let suite = "map-route-colour-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let setting = AppStorage(wrappedValue: MapRouteColor.yellow, MapRouteColor.storageKey, store: defaults)
        XCTAssertEqual(setting.wrappedValue, .yellow)
        setting.wrappedValue = .cyan
        let reopened = AppStorage(wrappedValue: MapRouteColor.yellow, MapRouteColor.storageKey, store: defaults)
        XCTAssertEqual(reopened.wrappedValue, .cyan)
        XCTAssertEqual(defaults.string(forKey: MapRouteColor.storageKey), "cyan")
    }

    func testUnknownSavedColourUsesTheDefault() throws {
        let suite = "map-route-colour-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("unknown-colour", forKey: MapRouteColor.storageKey)
        let setting = AppStorage(wrappedValue: MapRouteColor.yellow, MapRouteColor.storageKey, store: defaults)
        XCTAssertEqual(setting.wrappedValue, .yellow)
    }
}
