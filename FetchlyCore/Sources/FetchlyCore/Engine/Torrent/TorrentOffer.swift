import Foundation

/// A torrent about to be added: its metadata, what it holds, and the magnet
/// link that names it.
public struct TorrentOffer: Sendable, Equatable {
    public var metadata: Data
    public var info: TorrentInfo
    /// The link it came from, or one made from the metadata for a file.
    public var magnet: String

    /// libtorrent reads no larger .torrent file.
    static let maxFileSize = 10 << 20

    public init(metadata: Data, magnet: String? = nil, backend: any TorrentBackend) throws {
        let info = try backend.parse(metadata)
        guard let link = magnet ?? backend.magnetLink(for: metadata) else {
            throw TorrentError.rejected("The torrent has no info-hash")
        }
        self.metadata = metadata
        self.info = info
        self.magnet = link
    }

    /// A .torrent file on disk or on a web server. Web requests send
    /// `userAgent` and `headers`, such as a server rule's cookie.
    public static func read(
        from url: URL, userAgent: String, headers: [String: String] = [:], backend: any TorrentBackend
    ) async throws -> TorrentOffer {
        if url.isFileURL {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= maxFileSize else { throw TorrentError.tooLarge }
            return try TorrentOffer(metadata: try Data(contentsOf: url), backend: backend)
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
            throw TorrentError.rejected(HTTPURLResponse.localizedString(forStatusCode: status))
        }
        guard response.expectedContentLength <= Int64(maxFileSize) else { throw TorrentError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxFileSize { throw TorrentError.tooLarge }
        }
        return try TorrentOffer(metadata: data, backend: backend)
    }
}
