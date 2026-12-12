import FetchlyCore
import Foundation

/// Composition root: resolves the real sidecar binary paths and wires up
/// every Core type that needs them, shared by Home and
/// Queue/Library/Watch.
enum AppServices {
    static let ytdlpURL = resolvedBinaryURL(name: "yt-dlp")
    static let ffmpegURL = resolvedBinaryURL(name: "ffmpeg")

    static let ytdlpClient = YtdlpClient(ytdlpURL: ytdlpURL)
    static let ytdlpUpdater = YtdlpUpdater(ytdlpURL: ytdlpURL, binDirectory: AppDatabaseLocation.binDirectory())

    static let downloadRepo = DownloadRepository(dbQueue: AppDatabase.shared.dbQueue)
    static let urlHistoryRepo = UrlHistoryRepository(dbQueue: AppDatabase.shared.dbQueue)
    static let watchedChannelRepo = WatchedChannelRepository(dbQueue: AppDatabase.shared.dbQueue)
    static let organizationRepo = OrganizationRepository(dbQueue: AppDatabase.shared.dbQueue)

    static let downloadManager = DownloadManager(
        ytdlpURL: ytdlpURL, ffmpegURL: ffmpegURL, downloadRepo: downloadRepo,
        maxConcurrent: AppSettings.maxConcurrentDownloads(),
        partialsDirectory: AppDatabaseLocation.partialsDirectory(),
        userAgent: userAgent, httpConnections: AppSettings.httpConnections(),
        perHostConnections: AppSettings.perHostConnections(), httpCredentials: KeychainHTTPCredentials(),
        resumeInterrupted: AppSettings.resumeOnLaunch(), torrentSettings: torrentSettings
    )

    private static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// Sent with file downloads, so a server's logs show which app asked.
    static var userAgent: String {
        "Fetchly/\(version) (Macintosh; macOS)"
    }

    /// Trackers see the app's name and peers its "-FE" client code.
    static var torrentSettings: TorrentSettings {
        var settings = TorrentSettings(
            userAgent: "Fetchly/\(version)", peerFingerprint: TorrentSettings.fingerprint(version: version)
        )
        #if DEBUG
        // A development build tried against a seeder on this Mac stays on the
        // loopback interface: nothing goes to the internet or the network.
        if ProcessInfo.processInfo.environment["FETCHLY_TORRENT_LOOPBACK"] == "1" {
            settings.interfaceName = "lo0"
            settings.dht = false
            settings.localDiscovery = false
            settings.portMapping = false
        }
        #endif
        return settings
    }

    static let channelWatcher = ChannelWatcher(
        playlistDumper: ytdlpClient, channelRepo: watchedChannelRepo, downloadStarter: downloadManager
    )

    /// Prefers a copy previously fetched by `YtdlpUpdater` into
    /// `Application Support/<bundle id>/bin/` over the bundled sidecar seed
    /// binary in `Contents/Resources/bin/` — mirrors
    /// `ytdlp.rs::ytdlp_command`'s same preference order.
    private static func resolvedBinaryURL(name: String) -> URL {
        let updated = AppDatabaseLocation.binDirectory().appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: updated.path) {
            return updated
        }
        return Bundle.main.resourceURL!.appendingPathComponent("bin").appendingPathComponent(name)
    }
}
