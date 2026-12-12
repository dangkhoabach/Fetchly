import Foundation

/// The native messaging manifests that tell each browser where Fetchly's
/// host is and which extension may start it. Each browser reads them from
/// its own folder in Application Support; the app writes them for the
/// browsers that are installed, again at every launch since the app may
/// have been moved.
public enum NativeHostManifests {
    public static let hostName = "com.dangkhoabach.fetchly"

    /// The Chromium extension's ids: the one from the public key in the
    /// manifest of the zip on GitHub, then the ones Microsoft Edge Add-ons
    /// and the Chrome Web Store gave the extension they list.
    public static let chromiumExtensionIDs = [
        "iledmjjdlljklagiimpblmngkfloeobo", "ckcdgolpmgmjinbhijdailkaafnaflom", "dlleneppfgpglhnakgppjhchljnpndie",
    ]
    public static let firefoxExtensionID = "fetchly@dangkhoabach.vn"

    public struct Browser: Identifiable, Equatable, Sendable {
        public var id: String { name }
        public var name: String
        /// Present when the browser is installed, relative to Application Support.
        public var dataFolder: String
        /// Where it looks for manifests, relative to Application Support.
        public var manifestFolder: String
        public var isFirefox: Bool
        /// Bundle ids of the browser, to name the one a host was started by.
        public var bundleIDs: [String]
    }

    public static let browsers: [Browser] = [
        chromium("Google Chrome", "Google/Chrome", ["com.google.Chrome"]),
        chromium("Microsoft Edge", "Microsoft Edge", ["com.microsoft.edgemac"]),
        chromium("Brave", "BraveSoftware/Brave-Browser", ["com.brave.Browser"]),
        chromium("Vivaldi", "Vivaldi", ["com.vivaldi.Vivaldi"]),
        chromium("Arc", "Arc/User Data", ["company.thebrowser.Browser"]),
        chromium("Chromium", "Chromium", ["org.chromium.Chromium"]),
        Browser(
            name: "Firefox", dataFolder: "Firefox", manifestFolder: "Mozilla/NativeMessagingHosts", isFirefox: true,
            bundleIDs: ["org.mozilla.firefox"]
        ),
    ]

    private static func chromium(_ name: String, _ folder: String, _ bundleIDs: [String]) -> Browser {
        Browser(
            name: name, dataFolder: folder, manifestFolder: "\(folder)/NativeMessagingHosts", isFirefox: false,
            bundleIDs: bundleIDs
        )
    }

    public static func manifest(for browser: Browser, hostPath: String) -> Data {
        var manifest: [String: Any] = [
            "name": hostName,
            "description": "Fetchly",
            "path": hostPath,
            "type": "stdio",
        ]
        if browser.isFirefox {
            manifest["allowed_extensions"] = [firefoxExtensionID]
        } else {
            manifest["allowed_origins"] = chromiumExtensionIDs.map { "chrome-extension://\($0)/" }
        }
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? JSONSerialization.data(withJSONObject: manifest, options: options)) ?? Data()
    }

    public static func manifestURL(for browser: Browser, in applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent(browser.manifestFolder, isDirectory: true)
            .appendingPathComponent("\(hostName).json")
    }

    public static func isInstalled(_ browser: Browser, in applicationSupport: URL) -> Bool {
        FileManager.default.fileExists(atPath: applicationSupport.appendingPathComponent(browser.dataFolder).path)
    }

    /// Writes the manifest for every installed browser, leaving a file that
    /// already says the same alone. Returns the browsers it is now in place for.
    @discardableResult
    public static func install(hostPath: String, in applicationSupport: URL) -> [Browser] {
        browsers.filter { browser in
            guard isInstalled(browser, in: applicationSupport) else { return false }
            let url = manifestURL(for: browser, in: applicationSupport)
            let data = manifest(for: browser, hostPath: hostPath)
            if (try? Data(contentsOf: url)) == data { return true }
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try data.write(to: url, options: .atomic)
                return true
            } catch {
                return false
            }
        }
    }

    public static func remove(in applicationSupport: URL) {
        for browser in browsers {
            try? FileManager.default.removeItem(at: manifestURL(for: browser, in: applicationSupport))
        }
    }
}
