import Foundation

#if DEBUG
/// UI tests launch with `-E2EResetLocalState` so each test starts signed out
/// with no local data. It only removes this device's state (the Keychain
/// session, preferences and the app's files); signing in still goes through
/// the real API. Debug builds only.
enum E2ELaunchReset {
    static let argument = "-E2EResetLocalState"

    static func applyIfRequested(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard arguments.contains(argument) else { return }
        try? SessionKeychain.write(nil)
        if let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
        }
        let files = FileManager.default
        for directory in [FileManager.SearchPathDirectory.applicationSupportDirectory, .documentDirectory, .cachesDirectory] {
            guard let folder = files.urls(for: directory, in: .userDomainMask).first,
                  let contents = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { continue }
            for item in contents {
                try? files.removeItem(at: item)
            }
        }
    }
}
#endif
