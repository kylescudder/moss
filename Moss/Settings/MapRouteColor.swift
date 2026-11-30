import SwiftUI

/// A device preference, like appearance; it does not change anyone else's trip map.
enum MapRouteColor: String, CaseIterable, Identifiable {
    case yellow, orange, pink, purple, blue, cyan, white

    static let storageKey = "mapRouteColor"
    var id: String { rawValue }

    var label: String {
        switch self {
        case .yellow: "Yellow"
        case .orange: "Orange"
        case .pink: "Pink"
        case .purple: "Purple"
        case .blue: "Blue"
        case .cyan: "Cyan"
        case .white: "White"
        }
    }

    var color: Color {
        switch self {
        case .yellow: .yellow
        case .orange: .orange
        case .pink: .pink
        case .purple: .purple
        case .blue: .blue
        case .cyan: .cyan
        case .white: .white
        }
    }
}

struct MapRouteColorPicker: View {
    @AppStorage(MapRouteColor.storageKey) private var routeColor: MapRouteColor = .yellow

    var body: some View {
        Picker("Route colour", selection: $routeColor) {
            ForEach(MapRouteColor.allCases) { option in
                Text(option.label).tag(option)
            }
        }
    }
}
