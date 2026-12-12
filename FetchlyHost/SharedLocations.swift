import Foundation

/// Paths the app and its browser host must agree on; both targets build
/// this file.
enum SharedLocations {
    /// The app's data folder: `~/Library/Application Support/<bundle id>`.
    static func dataDirectory(bundleID: String) -> URL {
        #if DEBUG
        // A development build shares the bundle id, and so the data, of the
        // installed app; this keeps test runs out of the real library.
        if let override = ProcessInfo.processInfo.environment["FETCHLY_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        #endif
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(bundleID, isDirectory: true)
    }

    /// The socket the app listens on for the host. A socket path can't be
    /// longer than 103 bytes; with a long user name the per-user temporary
    /// folder, whose path doesn't depend on the name, is used instead.
    static func hostSocketPath(bundleID: String) -> String {
        let path = dataDirectory(bundleID: bundleID).appendingPathComponent("browser.sock").path
        if path.utf8.count <= 103 { return path }
        return (NSTemporaryDirectory() as NSString).appendingPathComponent("\(bundleID).browser.sock")
    }
}
