import Foundation

/// The reason a download, a feed or a log line failed, as the database keeps
/// it: a sentence in English with its values already in it. This finds which
/// sentence it is, so it can be shown in another language, whenever it was
/// saved. What yt-dlp, ffmpeg and servers say in their own words stays as is.
public enum FailureText {
    /// Tried in this order: a more exact one stands before a wider one.
    public static let known: [(key: String, english: String)] = [
        ("failure.needsSignIn", "The server asks for a user name and password."),
        ("failure.status403", "The server answered 403 ({name})."),
        ("failure.status404", "The server answered 404 ({name})."),
        ("failure.status", "The server answered {code} ({name})."),
        ("failure.feedStatus", "The server answered {code}"),
        ("failure.notHTTP", "The link didn't answer as a web server."),
        ("failure.changedOnServer", "The file changed on the server while it was downloading."),
        ("failure.ignoredRange", "The server kept sending the whole file instead of the part asked for."),
        ("failure.incomplete", "The download ended early: {got} of {expected} bytes."),
        ("failure.checksum", "The file's {algorithm} is {got}, not the expected {expected}. It was not kept."),
        ("failure.noSpace", "Not enough free space: the file needs {needed}, the disk has {available}."),
        ("failure.cannotCreate", "Couldn't create {path}: {reason}"),
        ("failure.cannotWrite", "Couldn't write the file: {reason}"),
        ("failure.cannotRename", "Couldn't rename the finished file: {reason}"),
        ("failure.cannotMove", "Couldn't move the finished file to {folder}: {reason}"),
        ("failure.notOnServer", "The file is not on the server."),
        ("failure.closedBeforeEnd", "The connection closed before the end of the file."),
        ("failure.stalled", "The connection stopped receiving data."),
        ("failure.closedEarly", "The server closed the connection early."),
        ("failure.notFTP", "Not an FTP link"),
        ("failure.megaNoKey", "The Mega link has no key after the #, so the file can't be decrypted."),
        ("failure.megaWrongKey", "The key in the Mega link doesn't open this file."),
        ("failure.megaGone", "Mega no longer has this file or folder."),
        ("failure.mega", "Mega answered with error {code}."),
        ("failure.driveFolder", "Google Drive doesn't list this folder. It may not be shared with everyone who has the link."),
        ("failure.emptyFolder", "The shared folder has no files."),
        ("failure.pageInsteadOfFile", "The host sent a web page instead of the file. The file may be private, or over its download limit for now."),
        ("failure.notMetalink", "This is not a Metalink file."),
        ("failure.metalinkNoFiles", "The Metalink lists no file with an HTTP or FTP address."),
        ("failure.notFeed", "This address is not an RSS or Atom feed"),
        ("failure.ytdlpNoFile", "yt-dlp exited with code {code} without reporting an output file"),
        ("failure.ytdlpTimeout", "yt-dlp took too long and was stopped"),
        ("failure.exitCode", "exit code {code}"),
        ("failure.torrentEngine", "The torrent engine could not start"),
        ("failure.torrentMetadata", "No peer sent the torrent's details in time"),
        ("failure.torrentTooLarge", "The .torrent file is too large"),
        ("failure.torrentNoHash", "The torrent has no info-hash"),
        ("failure.torrentNoMetadata", "The torrent's metadata is missing"),
        ("failure.torrentUnreadable", "The torrent's metadata could not be read"),
        ("failure.torrentRunning", "This torrent is already running"),
        ("failure.torrentNotRunning", "The torrent is not running"),
        ("failure.torrentMoving", "The torrent's files are already moving"),
        ("failure.torrentStoppedMoving", "The torrent stopped before its files were moved"),
        ("failure.torrentClash", "{name} is already in the new folder"),
        ("failure.notTorrentLink", "Not a torrent link"),
        ("failure.notTracker", "Not a tracker address: {address}"),
        // The system's own words for the network.
        ("failure.timedOut", "The request timed out."),
        ("failure.noHost", "A server with the specified hostname could not be found."),
        ("failure.noConnection", "Could not connect to the server."),
        ("failure.connectionLost", "The network connection was lost."),
        ("failure.offline", "The Internet connection appears to be offline."),
        ("failure.tls", "A TLS error caused the secure connection to fail."),
        ("failure.tlsOld", "An SSL error has occurred and a secure connection to the server cannot be made."),
        (
            "failure.certificateExpired",
            "The certificate for this server has expired. You might be connecting to a server that is pretending "
                + "to be “{host}” which could put your confidential information at risk."
        ),
        (
            "failure.certificateInvalid",
            "The certificate for this server is invalid. You might be connecting to a server that is pretending "
                + "to be “{host}” which could put your confidential information at risk."
        ),
        (
            "failure.certificateUnknown",
            "The certificate for this server was signed by an unknown certifying authority. You might be "
                + "connecting to a server that is pretending to be “{host}” which could put your confidential information at risk."
        ),
        ("failure.badResponse", "There was a bad response from the server."),
        ("failure.cannotParse", "cannot parse response"),
        ("failure.redirects", "too many HTTP redirects"),
        ("failure.badURL", "bad URL"),
        ("failure.unsupportedURL", "unsupported URL"),
        ("failure.systemCode", "The operation couldn’t be completed. ({domain} error {code}.)"),
    ]

    /// `message` in another language. `translate` gets the key of a sentence
    /// and its values. A sentence after a name, such as "A film: The request
    /// timed out." or "#2 (1): …", is found too.
    public static func translated(_ message: String, _ translate: (String, [String: String]) -> String) -> String {
        for (index, pattern) in patterns.enumerated() {
            guard var values = values(in: message, pattern) else { continue }
            if let reason = values["reason"] { values["reason"] = translated(reason, translate) }
            return translate(known[index].key, values)
        }
        // "server.example (The request timed out.)", why a mirror was left.
        if message.hasSuffix(")"), let open = message.range(of: " (") {
            return message[..<open.upperBound] + translated(String(message[open.upperBound...].dropLast()), translate) + ")"
        }
        guard let colon = message.range(of: ": ") else { return message }
        return message[..<colon.upperBound] + translated(String(message[colon.upperBound...]), translate)
    }

    private struct Pattern: Sendable {
        let expression: NSRegularExpression
        let names: [String]
    }

    private static let patterns: [Pattern] = known.map { sentence in
        // "{", the name and "}" in turns with the words around them.
        let pieces = sentence.english.split(omittingEmptySubsequences: false) { $0 == "{" || $0 == "}" }.map(String.init)
        let names = pieces.indices.filter { $0 % 2 == 1 }.map { pieces[$0] }
        let source = pieces.indices.map { $0 % 2 == 1 ? "(.+?)" : NSRegularExpression.escapedPattern(for: pieces[$0]) }.joined()
        // The sentences are fixed and a test builds every one of them.
        let expression = try! NSRegularExpression(pattern: "\\A" + source + "\\z", options: .dotMatchesLineSeparators)
        return Pattern(expression: expression, names: names)
    }

    private static func values(in message: String, _ pattern: Pattern) -> [String: String]? {
        let whole = NSRange(message.startIndex..., in: message)
        guard let match = pattern.expression.firstMatch(in: message, range: whole) else { return nil }
        var values: [String: String] = [:]
        for (index, name) in pattern.names.enumerated() {
            if let range = Range(match.range(at: index + 1), in: message) { values[name] = String(message[range]) }
        }
        return values
    }
}
