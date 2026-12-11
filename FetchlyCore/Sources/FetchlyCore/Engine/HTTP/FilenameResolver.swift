import Foundation
import UniformTypeIdentifiers

/// Names a downloaded file the way a browser would: the server's
/// `Content-Disposition` first, then the last part of the final URL, then a
/// name made from the content type. The result is safe to create on macOS.
enum FilenameResolver {
    static let fallbackName = "download"
    /// APFS and HFS+ both limit a name to 255 UTF-8 bytes.
    static let maxBytes = 255

    static func resolve(contentDisposition: String?, finalURL: URL, contentType: String?) -> String {
        if let name = HTTPHeaderParsing.dispositionFilename(contentDisposition).map(sanitize), !name.isEmpty {
            return withExtension(name, contentType: contentType)
        }
        let last = finalURL.lastPathComponent
        if !last.isEmpty, last != "/", let decoded = last.removingPercentEncoding.map(sanitize), !decoded.isEmpty {
            return withExtension(decoded, contentType: contentType)
        }
        return withExtension(fallbackName, contentType: contentType)
    }

    /// Adds the content type's usual extension to a name that has none.
    /// HTML and plain text are left alone: those types are what servers send
    /// when they don't know, so they say nothing about the file.
    static func withExtension(_ name: String, contentType: String?) -> String {
        guard (name as NSString).pathExtension.isEmpty,
              let mime = contentType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased(),
              !mime.isEmpty, mime != "application/octet-stream", mime != "text/html", mime != "text/plain",
              let ext = UTType(mimeType: mime)?.preferredFilenameExtension
        else { return name }
        return sanitize("\(name).\(ext)")
    }

    /// Removes what macOS or Finder can't take in a name: path separators,
    /// control characters, a leading dot (which would hide the file) and
    /// surrounding spaces, then trims to 255 bytes keeping the extension.
    static func sanitize(_ raw: String) -> String {
        var name = String(raw.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == ":" || scalar == "\\" { return "_" }
            if CharacterSet.controlCharacters.contains(scalar) { return " " }
            return Character(scalar)
        })
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespaces)
        return truncate(name)
    }

    private static func truncate(_ name: String) -> String {
        guard name.utf8.count > maxBytes else { return name }
        let ext = (name as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 16 ? "" : "." + ext
        var base = suffix.isEmpty ? name : String(name.dropLast(suffix.count))
        while base.utf8.count + suffix.utf8.count > maxBytes { base.removeLast() }
        return base + suffix
    }
}
