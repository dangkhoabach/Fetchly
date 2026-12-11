import Foundation

/// What kind of file a download is, for filtering, its folder and what to
/// do once it finishes.
public enum FileCategory: String, Codable, CaseIterable, Sendable, Identifiable {
    case video, audio, document, archive, application, diskImage, other

    public var id: String { rawValue }

    /// One a later version added reads as `other`, as statuses do.
    public init(from decoder: any Decoder) throws {
        self = FileCategory(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }
}

/// What the user can change about a category. Defaults live in code, so a
/// later version can add extensions; the database keeps only what was
/// changed (`OrganizationRepository`).
public struct CategorySettings: Codable, Equatable, Sendable {
    /// Lowercased, without the dot.
    public var extensions: [String]
    /// A link to one of these hosts, or a subdomain of one, belongs to the
    /// category whatever the file is.
    public var hosts: [String]
    /// Where new downloads of the category go; nil is the download folder.
    public var folder: String?
    public var actions: PostActions

    public init(extensions: [String], hosts: [String] = [], folder: String? = nil, actions: PostActions = PostActions()) {
        self.extensions = extensions
        self.hosts = hosts
        self.folder = folder
        self.actions = actions
    }
}

/// What happens to a finished file. All off unless the user turns them on.
public struct PostActions: Codable, Equatable, Sendable {
    public var open = false
    public var reveal = false
    /// Archives only (`PostProcessor.canExtract`), into a folder next to them.
    public var extract = false
    /// After a successful extract.
    public var deleteArchive = false
    public var convert: ConvertPreset?
    /// The name of a Shortcut, run with the file as input.
    public var shortcut: String?

    public init(
        open: Bool = false, reveal: Bool = false, extract: Bool = false, deleteArchive: Bool = false,
        convert: ConvertPreset? = nil, shortcut: String? = nil
    ) {
        self.open = open
        self.reveal = reveal
        self.extract = extract
        self.deleteArchive = deleteArchive
        self.convert = convert
        self.shortcut = shortcut
    }

    public var isEmpty: Bool { self == PostActions() }
}

/// Conversions with the bundled ffmpeg; the original file is kept.
public enum ConvertPreset: String, Codable, CaseIterable, Sendable {
    /// H.264 video and AAC audio, which every Apple device plays.
    case mp4
    case mp3
    case m4a
}

/// Sorts downloads into categories: a host the user named, then a media
/// page, then the file's extension, then its MIME type.
public struct CategoryRules: Equatable, Sendable {
    public var settings: [FileCategory: CategorySettings]

    public init(settings: [FileCategory: CategorySettings] = CategoryRules.defaults) {
        self.settings = settings
    }

    public static let defaults: [FileCategory: CategorySettings] = [
        .video: CategorySettings(extensions: [
            "mp4", "m4v", "mkv", "webm", "mov", "avi", "wmv", "flv", "mpg", "mpeg", "ts", "m2ts", "3gp", "ogv",
        ]),
        .audio: CategorySettings(extensions: [
            "mp3", "m4a", "aac", "flac", "wav", "ogg", "oga", "opus", "wma", "aiff", "aif", "alac",
        ]),
        .document: CategorySettings(extensions: [
            "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "rtf", "txt", "md", "csv",
            "epub", "pages", "numbers", "key",
        ]),
        .archive: CategorySettings(extensions: ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "tbz", "xz", "txz", "zst"]),
        // Mac apps ship as disk images and installers, so those count as apps.
        .application: CategorySettings(extensions: ["dmg", "pkg", "app", "exe", "msi", "apk", "ipa", "deb", "rpm", "appimage"]),
        .diskImage: CategorySettings(extensions: ["iso", "img", "vhd", "vhdx", "vmdk", "qcow2", "cue", "toast"]),
        .other: CategorySettings(extensions: []),
    ]

    public func settings(for category: FileCategory) -> CategorySettings {
        settings[category] ?? Self.defaults[category] ?? CategorySettings(extensions: [])
    }

    public func classify(
        fileName: String?, url: String, contentType: String? = nil, isMedia: Bool = false, audioOnly: Bool = false
    ) -> FileCategory {
        if let host = URL(string: url)?.host?.lowercased() {
            for category in FileCategory.allCases
            where settings(for: category).hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
                return category
            }
        }
        if isMedia { return audioOnly ? .audio : .video }
        let name = fileName.flatMap { $0.isEmpty ? nil : $0 } ?? URL(string: url)?.lastPathComponent ?? ""
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty {
            for category in FileCategory.allCases where settings(for: category).extensions.contains(ext) {
                return category
            }
        }
        return Self.category(ofMIME: contentType) ?? .other
    }

    /// The category of a row: the user's choice, or what its file says.
    public func category(of download: Download) -> FileCategory {
        if let chosen = download.category { return chosen }
        let name = download.outputPath.map { ($0 as NSString).lastPathComponent } ?? download.title
        // A finished media download is judged by its file: an .mp3 is audio.
        let isMedia = download.kind == .media && download.outputPath == nil
        return classify(fileName: name, url: download.url, isMedia: isMedia)
    }

    private static func category(ofMIME type: String?) -> FileCategory? {
        guard let type = type?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() else {
            return nil
        }
        if type.hasPrefix("video/") { return .video }
        if type.hasPrefix("audio/") { return .audio }
        if type.hasPrefix("text/") || type == "application/pdf" || type.contains("officedocument") || type == "application/msword" {
            return .document
        }
        if ["application/zip", "application/x-7z-compressed", "application/x-rar-compressed", "application/vnd.rar",
            "application/x-tar", "application/gzip", "application/x-xz", "application/x-bzip2"].contains(type) {
            return .archive
        }
        if ["application/x-apple-diskimage", "application/vnd.apple.installer+xml"].contains(type) { return .application }
        if type == "application/x-iso9660-image" { return .diskImage }
        return nil
    }
}
