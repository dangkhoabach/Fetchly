import Foundation

/// The file names the app had before it was Fetchly. An update installs in
/// place, so a copy that updated itself keeps its old file name: "DKB
/// Downloader.app" up to 2.1.1, "MediaCatch.app" up to 2.2.0.
public enum BundleFileName {
    public static let current = "Fetchly.app"
    public static let old: Set<String> = ["DKB Downloader.app", "MediaCatch.app"]

    /// Where the bundle at `bundleURL` should live, or nil when its file name
    /// is not an old one.
    public static func target(forBundleAt bundleURL: URL) -> URL? {
        guard old.contains(bundleURL.lastPathComponent) else { return nil }
        return bundleURL.deletingLastPathComponent().appendingPathComponent(current)
    }
}
