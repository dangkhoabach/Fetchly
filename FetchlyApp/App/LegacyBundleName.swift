import AppKit

/// The app was called MediaCatch up to 2.2.0, and Sparkle installs an update
/// in place, so a copy that updated itself still sits in its folder as
/// `MediaCatch.app`, and Finder, Launchpad and Spotlight keep showing the old
/// name. On the first launch under the new name the bundle moves itself to
/// `Fetchly.app` in the same folder and starts again from there.
///
/// Nothing happens when `Fetchly.app` already exists there or the folder can't
/// be written to (a read-only disk image, App Translocation): the app then
/// runs on under the old file name, exactly as before.
@MainActor
enum LegacyBundleName {
    nonisolated static let oldFileName = "MediaCatch.app"
    nonisolated static let newFileName = "Fetchly.app"

    /// True once this process has moved its bundle and asked for the copy at
    /// the new path to start; it must then quit without starting anything.
    private(set) static var isRelaunching = false

    static func moveIfNeeded() {
        let bundleURL = Bundle.main.bundleURL
        guard let target = target(forBundleAt: bundleURL),
              !FileManager.default.fileExists(atPath: target.path),
              (try? FileManager.default.moveItem(at: bundleURL, to: target)) != nil
        else { return }

        isRelaunching = true
        LSRegisterURL(target as CFURL, true)
        let configuration = NSWorkspace.OpenConfiguration()
        // Same bundle id as this process: without a new instance,
        // LaunchServices would only bring this one forward.
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: target, configuration: configuration) { _, _ in
            DispatchQueue.main.async { exit(0) }
        }
    }

    /// Where the bundle at `bundleURL` should live, or nil when its file name
    /// is not the old one.
    nonisolated static func target(forBundleAt bundleURL: URL) -> URL? {
        guard bundleURL.lastPathComponent == oldFileName else { return nil }
        return bundleURL.deletingLastPathComponent().appendingPathComponent(newFileName)
    }
}
