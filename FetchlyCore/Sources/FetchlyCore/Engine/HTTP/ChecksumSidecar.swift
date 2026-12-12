import Foundation

/// The `<file>.sha256` many download sites publish next to a file: one
/// line of "<hex>  <name>", or several for a folder's files.
enum ChecksumSidecar {
    /// The hash for `fileName` from the file next to `url`; nil when there
    /// is none, it is not a hash list, or it doesn't name this file. A link
    /// with a query (a signed or generated link) has no neighbour to ask.
    static func find(
        next url: URL, fileName: String, headers: [String: String], userAgent: String, timeout: TimeInterval = 5
    ) async -> Checksum? {
        guard url.query == nil, !url.lastPathComponent.isEmpty, url.lastPathComponent != "/",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        components.path += ".sha256"
        components.fragment = nil
        guard let sidecar = components.url else { return nil }
        var request = URLRequest(url: sidecar, timeoutInterval: timeout)
        HTTPRequestHeaders.apply(headers, userAgent: userAgent, to: &request)
        let session = URLSession(configuration: HTTPRequestHeaders.sessionConfiguration())
        defer { session.finishTasksAndInvalidate() }
        guard let (bytes, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              !(http.mimeType ?? "").lowercased().contains("html")
        else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                // A hash list is small; anything bigger is something else.
                if data.count > 64 << 10 { return nil }
            }
        } catch {
            return nil
        }
        return parse(String(decoding: data, as: UTF8.self), fileName: fileName, linkName: url.lastPathComponent)
    }

    /// "<hex>  <name>" lines, with sha256sum's "*" for binary mode, or a
    /// bare hash. A single hash applies to the file; in a list, the line
    /// must name it.
    static func parse(_ text: String, fileName: String, linkName: String) -> Checksum? {
        var entries: [(hex: String, name: String?)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let first = fields.first else { continue }
            let hex = String(first).lowercased()
            guard hex.count == Checksum.Algorithm.sha256.hexLength, hex.allSatisfy(\.isHexDigit) else { return nil }
            var name = fields.count > 1 ? fields[1].trimmingCharacters(in: .whitespaces) : nil
            if name?.hasPrefix("*") == true { name?.removeFirst() }
            entries.append((hex, name.map { ($0 as NSString).lastPathComponent }))
        }
        let match = entries.count == 1
            ? entries.first.flatMap { $0.name == nil || $0.name == fileName || $0.name == linkName ? $0 : nil }
            : entries.first { $0.name == fileName || $0.name == linkName }
        return match.map { Checksum(algorithm: .sha256, expected: $0.hex) }
    }
}
