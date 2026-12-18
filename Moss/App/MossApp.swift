import SwiftUI

@main
struct MossApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var services = AppServices()
    @AppStorage("appearance") private var appearance: Appearance = .system

    init() {
        #if DEBUG
        E2ELaunchReset.applyIfRequested()
        #endif
        AppBootstrap.configureAnalytics()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(services)
                .preferredColorScheme(appearance.colorScheme)
                .tint(Theme.Colors.accent)
        }
    }
}
