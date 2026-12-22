import FetchlyCore
import Foundation

/// Plain `UserDefaults`-backed settings storage — mirrors `settings.ts`'s
/// localStorage keys/defaults exactly. The Settings UI reads and writes
/// through these same functions; the Add sheet only needs the read side (with
/// sensible defaults).
enum AppSettings {
    // UserDefaults is documented by Apple as thread-safe; Swift 6 just can't
    // verify that itself since the type predates Sendable.
    private nonisolated(unsafe) static let defaults = UserDefaults.standard

    private enum Keys {
        static let outputDir = "dkb-downloader:outputDir"
        static let outputFormat = "dkb-downloader:outputFormat"
        static let embedMetadata = "dkb-downloader:embedMetadata"
        static let cookiesBrowser = "dkb-downloader:cookiesBrowser"
        static let cookiesFile = "dkb-downloader:cookiesFile"
        static let notificationsEnabled = "dkb-downloader:notificationsEnabled"
        static let spotlightLibrary = "dkb-downloader:spotlightLibrary"
        static let maxConcurrentDownloads = "dkb-downloader:maxConcurrentDownloads"
        static let clipboardSuggestions = "dkb-downloader:clipboardSuggestions"
        /// Up to 3.0.5, in units of 1024 × 1024 bytes; still written for those
        /// versions, as `minimumFreeGB` is.
        static let rateLimitMBs = "dkb-downloader:rateLimitMBs"
        static let rateLimitBytes = "dkb-downloader:rateLimitBytes"
        static let subtitleLanguages = "dkb-downloader:subtitleLanguages"
        static let httpConnections = "dkb-downloader:httpConnections"
        static let perHostConnections = "dkb-downloader:perHostConnections"
        static let resumeOnLaunch = "dkb-downloader:resumeOnLaunch"
        static let preventSleep = "dkb-downloader:preventSleep"
        static let schedule = "dkb-downloader:schedule"
        static let slowMode = "dkb-downloader:slowMode"
        static let networkPolicy = "dkb-downloader:networkPolicy"
        static let minimumFreeGB = "dkb-downloader:minimumFreeGB"
        static let minimumFreeBytes = "dkb-downloader:minimumFreeBytes"
        static let afterQueue = "dkb-downloader:afterQueue"
        static let browserIntegration = "dkb-downloader:browserIntegration"
        static let browsersSeen = "dkb-downloader:browsersSeen"
        static let askBeforeQuittingTorrents = "dkb-downloader:askBeforeQuittingTorrents"
        static let torrents = "dkb-downloader:torrents"
    }

    /// Falls back to the OS Downloads folder and persists it the first time
    /// the app runs — mirrors `settings.ts::ensureOutputDir`.
    static func ensureOutputDir() -> String {
        if let current = defaults.string(forKey: Keys.outputDir), !current.isEmpty {
            return current
        }
        let fallback = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].path
        defaults.set(fallback, forKey: Keys.outputDir)
        return fallback
    }

    /// Why the download folder can't take a finished file right now.
    enum OutputDirProblem: Equatable {
        /// macOS (TCC) refused the write — the user clicked "Don't Allow" on
        /// the Downloads/Desktop/Documents prompt, or the grant was lost.
        /// Only System Settings › Privacy & Security › Files and Folders can
        /// undo that; the app can't re-ask.
        case accessDenied
        /// The folder lives on an external drive that isn't mounted. Kept
        /// apart from `accessDenied` because creating anything under the
        /// root-owned `/Volumes` also fails with EACCES, and "open System
        /// Settings" would be the wrong advice for a drive that's unplugged.
        case volumeMissing
        /// Anything else, with the filesystem's own wording.
        case unreachable(String)
    }

    /// Probes the folder the way a finished download will: creates it if it
    /// went missing, then writes and removes a marker file. Cheap, and worth
    /// running before a download rather than after — the move at the end
    /// used to be the first time anyone found out the folder was unusable,
    /// by which point the file had already been downloaded. Blocks while
    /// macOS shows its folder-access prompt, so call it off the main thread.
    static func outputDirProblem(_ path: String) -> OutputDirProblem? {
        let fm = FileManager.default
        let components = URL(fileURLWithPath: path).pathComponents  // ["/", "Volumes", "<name>", ...]
        if components.count > 2, components[1] == "Volumes", !fm.fileExists(atPath: "/Volumes/" + components[2]) {
            return .volumeMissing
        }
        let marker = URL(fileURLWithPath: path).appendingPathComponent(".dkb-downloader-write-test")
        do {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            try Data().write(to: marker)
            try? fm.removeItem(at: marker)
            return nil
        } catch {
            return isPermissionDenied(error) ? .accessDenied : .unreachable(error.localizedDescription)
        }
    }

    /// Foundation wraps the POSIX EPERM/EACCES from a TCC refusal in a Cocoa
    /// "no permission" error, so both layers are checked.
    private static func isPermissionDenied(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileWriteNoPermissionError || nsError.code == NSFileReadNoPermissionError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == EPERM || nsError.code == EACCES {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isPermissionDenied(underlying)
        }
        return false
    }

    static func outputFormat() -> String {
        defaults.string(forKey: Keys.outputFormat) ?? "mp4"
    }

    /// Off by default — embedding subs/chapters/thumbnail adds post-processing time.
    static func embedMetadata() -> Bool {
        defaults.bool(forKey: Keys.embedMetadata)
    }

    /// `nil` means "don't read any browser's cookies" — omit the yt-dlp arg
    /// entirely rather than pass the literal string "none".
    static func cookiesBrowser() -> String? {
        let value = defaults.string(forKey: Keys.cookiesBrowser)
        return (value == nil || value == "none") ? nil : value
    }

    /// An exported cookies.txt, used instead of reading a browser's store.
    ///
    /// A path that no longer resolves is treated as unset. Handing it to
    /// yt-dlp anyway isn't an error — verified against 2026.08.19, which just
    /// carries on without cookies. It doesn't even warn: re-checked with
    /// warnings fully enabled, the way fetches now run, and it says nothing at
    /// all. So this check is the only thing standing between the user and a
    /// setting that silently stopped working; Settings flags the broken path.
    static func cookiesFile() -> String? {
        guard let path = defaults.string(forKey: Keys.cookiesFile), !path.isEmpty,
              FileManager.default.fileExists(atPath: path)
        else { return nil }
        return path
    }


    /// How many downloads run at once; the rest wait in `DownloadManager`'s
    /// queue. 3 by default — enough to keep the link saturated without
    /// splitting it so many ways that every download crawls. Absent means
    /// "never set", not `Bool`-style zero.
    static func maxConcurrentDownloads() -> Int {
        let stored = defaults.integer(forKey: Keys.maxConcurrentDownloads)
        return stored > 0 ? stored : 3
    }

    /// A yt-dlp rate in bytes, or `nil` for no cap — 0/absent means
    /// unlimited, which is the default. Its own "5M" would be 5 MiB.
    static func rateLimit() -> String? {
        speedLimitBytes().map(String.init)
    }

    /// The same limit in bytes per second, over all downloads together.
    static func speedLimitBytes() -> Int64? {
        limit(.megabytesPerSecond, Keys.rateLimitBytes, older: Keys.rateLimitMBs)
    }

    static func setSpeedLimitBytes(_ value: Int64?) {
        setLimit(value, .megabytesPerSecond, Keys.rateLimitBytes, older: Keys.rateLimitMBs)
    }

    /// Connections per file download; nil (0 or absent) adjusts them.
    static func httpConnections() -> Int? {
        let stored = defaults.integer(forKey: Keys.httpConnections)
        return stored > 0 ? stored : nil
    }

    /// Most connections to one server over all downloads; 8 by default.
    static func perHostConnections() -> Int {
        let stored = defaults.integer(forKey: Keys.perHostConnections)
        return stored > 0 ? stored : 8
    }

    /// Downloads running when the app quit continue at the next launch. On
    /// by default; absent means "never set".
    static func resumeOnLaunch() -> Bool {
        defaults.object(forKey: Keys.resumeOnLaunch) == nil ? true : defaults.bool(forKey: Keys.resumeOnLaunch)
    }

    /// Browsers may hand downloads to the app through the extension. On by
    /// default; off takes the browsers' manifests away.
    static func browserIntegration() -> Bool {
        defaults.object(forKey: Keys.browserIntegration) == nil ? true : defaults.bool(forKey: Keys.browserIntegration)
    }

    static func setBrowserIntegration(_ on: Bool) {
        defaults.set(on, forKey: Keys.browserIntegration)
    }

    /// When each browser's extension last talked to the app, by browser name.
    static func browsersSeen() -> [String: Date] {
        (defaults.dictionary(forKey: Keys.browsersSeen) as? [String: Double] ?? [:])
            .mapValues { Date(timeIntervalSince1970: $0) }
    }

    /// Kept to the minute: the popup asks every second.
    static func setBrowserSeen(_ name: String, at date: Date) {
        var seen = defaults.dictionary(forKey: Keys.browsersSeen) as? [String: Double] ?? [:]
        guard date.timeIntervalSince1970 - (seen[name] ?? 0) >= 60 else { return }
        seen[name] = date.timeIntervalSince1970
        defaults.set(seen, forKey: Keys.browsersSeen)
    }

    static func torrentPreferences() -> TorrentPreferences {
        load(TorrentPreferences.self, Keys.torrents) ?? TorrentPreferences()
    }

    static func setTorrentPreferences(_ value: TorrentPreferences) {
        store(value, Keys.torrents)
    }

    /// Finished downloads appear in Spotlight. On by default.
    static func spotlightLibrary() -> Bool {
        defaults.object(forKey: Keys.spotlightLibrary) == nil ? true : defaults.bool(forKey: Keys.spotlightLibrary)
    }

    /// Quitting while torrents download or share asks first. On by default.
    static func askBeforeQuittingTorrents() -> Bool {
        defaults.object(forKey: Keys.askBeforeQuittingTorrents) == nil
            ? true : defaults.bool(forKey: Keys.askBeforeQuittingTorrents)
    }

    static func setAskBeforeQuittingTorrents(_ on: Bool) {
        defaults.set(on, forKey: Keys.askBeforeQuittingTorrents)
    }

    /// The Mac stays awake while something downloads. On by default.
    static func preventSleep() -> Bool {
        defaults.object(forKey: Keys.preventSleep) == nil ? true : defaults.bool(forKey: Keys.preventSleep)
    }

    /// Only used when metadata embedding is on, which is what pulls subtitles
    /// in at all. Empty falls back to the previous hardcoded pair.
    static func subtitleLanguages() -> String {
        let stored = defaults.string(forKey: Keys.subtitleLanguages)?.trimmingCharacters(in: .whitespaces)
        return (stored?.isEmpty == false ? stored : nil) ?? "en,vi"
    }

    /// On by default — it's the point of the feature, and it only ever fills
    /// an empty URL field with a full http(s) link; nothing is fetched until
    /// the user presses Fetch. Absent means "never set", not `Bool`'s zero.
    static func clipboardSuggestions() -> Bool {
        defaults.object(forKey: Keys.clipboardSuggestions) == nil ? true : defaults.bool(forKey: Keys.clipboardSuggestions)
    }

    /// On by default (mirrors `settings.ts::getNotificationsEnabled`'s
    /// `!== "false"` — absent means "on", not "off" like `Bool`'s zero value).
    static func notificationsEnabled() -> Bool {
        defaults.object(forKey: Keys.notificationsEnabled) == nil ? true : defaults.bool(forKey: Keys.notificationsEnabled)
    }

    // MARK: - Schedule, slow mode, conditions

    /// Off by default; on, downloads run only inside the window.
    static func schedule() -> DownloadSchedule {
        load(DownloadSchedule.self, Keys.schedule) ?? DownloadSchedule()
    }

    static func setSchedule(_ value: DownloadSchedule) {
        store(value, Keys.schedule)
    }

    static func slowMode() -> SlowMode {
        load(SlowMode.self, Keys.slowMode) ?? SlowMode()
    }

    static func setSlowMode(_ value: SlowMode) {
        store(value, Keys.slowMode)
    }

    /// Every condition does nothing until set.
    static func networkPolicy() -> NetworkPolicy {
        load(NetworkPolicy.self, Keys.networkPolicy) ?? NetworkPolicy()
    }

    static func setNetworkPolicy(_ value: NetworkPolicy) {
        store(value, Keys.networkPolicy)
    }

    /// The free space a download folder's disk keeps; nil is off, and 1 GB
    /// until it is set.
    static func minimumFreeBytes() -> Int64? {
        defaults.object(forKey: Keys.minimumFreeGB) == nil
            ? LimitUnit.gigabytes.bytes : limit(.gigabytes, Keys.minimumFreeBytes, older: Keys.minimumFreeGB)
    }

    static func setMinimumFreeBytes(_ value: Int64?) {
        setLimit(value, .gigabytes, Keys.minimumFreeBytes, older: Keys.minimumFreeGB)
    }

    private static func limit(_ unit: LimitUnit, _ key: String, older: String) -> Int64? {
        unit.saved(bytes: (defaults.object(forKey: key) as? NSNumber)?.int64Value, olderCount: defaults.integer(forKey: older))
    }

    private static func setLimit(_ value: Int64?, _ unit: LimitUnit, _ key: String, older: String) {
        defaults.set(value.map { NSNumber(value: $0) }, forKey: key)
        defaults.set(unit.olderCount(value), forKey: older)
    }

    static func afterQueue() -> AfterQueueAction {
        defaults.string(forKey: Keys.afterQueue).flatMap(AfterQueueAction.init(rawValue:)) ?? .nothing
    }

    private static func load<Value: Decodable>(_ type: Value.Type, _ key: String) -> Value? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    private static func store(_ value: some Encodable, _ key: String) {
        defaults.set(try? JSONEncoder().encode(value), forKey: key)
    }
}

/// Settings › Torrents. Stored as one value: a field added later must be
/// optional, or what an older version stored would no longer load.
struct TorrentPreferences: Codable, Equatable {
    /// 0 picks a free port each time the torrent session opens.
    var port = 0
    /// UPnP and NAT-PMP on the router.
    var portMapping = true
    var dht = true
    var localDiscovery = true
    var requireEncryption = false
    /// Over every torrent; 0 keeps libtorrent's own limit.
    var maxConnections = 0
    /// The limits over every torrent as versions up to 3.0.5 saved them, in
    /// units of 1024 bytes with 0 for none. Still written, because those
    /// versions can't load the settings without them.
    private var downloadKB = 0
    private var uploadKB = 0
    /// The same in bytes per second.
    private var downloadBytes: Int64?
    private var uploadBytes: Int64?
    /// Finished torrents share what they downloaded, until a limit is met.
    var seeds = true
    /// nil for no limit.
    var ratio: Double? = 1.0
    var seedingMinutes: Int? = 60
    /// Torrents use only this network interface, such as a VPN's; nil for any.
    var interfaceName: String?
    /// Where torrents are saved; nil follows the categories' folders.
    var folder: String?
    /// Unfinished files are named "<name>.fetchlydownload"; off when nil.
    var partialNames: Bool?
    /// A block list of addresses that peers and trackers can't come from;
    /// nil when none is used.
    var ipFilterPath: String?

    /// Bytes per second over every torrent; nil for no limit.
    var downloadLimit: Int64? {
        get { LimitUnit.kilobytesPerSecond.saved(bytes: downloadBytes, olderCount: downloadKB) }
        set { (downloadBytes, downloadKB) = (newValue, LimitUnit.kilobytesPerSecond.olderCount(newValue)) }
    }
    var uploadLimit: Int64? {
        get { LimitUnit.kilobytesPerSecond.saved(bytes: uploadBytes, olderCount: uploadKB) }
        set { (uploadBytes, uploadKB) = (newValue, LimitUnit.kilobytesPerSecond.olderCount(newValue)) }
    }
}

/// The hours downloads may run in.
struct DownloadSchedule: Codable, Equatable {
    var enabled = false
    /// Every night, 22:00 to 06:00.
    var window = WeeklyWindow(start: 22 * 60, end: 6 * 60)
}

/// A lower speed for when the connection is needed for other things: on by
/// hand, during set hours, or while a condition asks for it.
struct SlowMode: Codable, Equatable {
    var on = false
    /// As versions up to 3.0.5 saved the speed, and need it, in units of
    /// 1024 × 1024 bytes.
    private var megabytesPerSecond = 1
    /// The speed itself; those versions leave it out.
    private var speedBytes: Int64? = LimitUnit.megabytesPerSecond.bytes
    var scheduled = false
    /// Working hours on weekdays.
    var window = WeeklyWindow(days: [2, 3, 4, 5, 6], start: 9 * 60, end: 17 * 60)

    var bytesPerSecond: Int64 {
        get { LimitUnit.megabytesPerSecond.saved(bytes: speedBytes, olderCount: max(1, megabytesPerSecond)) ?? LimitUnit.megabytesPerSecond.bytes }
        set { (speedBytes, megabytesPerSecond) = (newValue, LimitUnit.megabytesPerSecond.olderCount(newValue)) }
    }
}

/// What happens once nothing is left to download.
enum AfterQueueAction: String, CaseIterable {
    case nothing, sleep, quit
}
