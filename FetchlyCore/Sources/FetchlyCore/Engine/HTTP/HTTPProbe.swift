import Foundation

/// What a server says about a file before it is downloaded.
struct ProbeResult: Sendable, Equatable {
    var finalURL: URL
    var status: Int
    /// Nil when the server doesn't say (chunked replies).
    var total: Int64?
    /// True only when the server answered the ranged request with 206: a
    /// server that sends 200 to a range request ignores ranges whatever its
    /// `Accept-Ranges` header claims.
    var acceptsRanges: Bool
    var etag: String?
    var lastModified: String?
    var contentType: String?
    var contentDisposition: String?
    /// The whole file's hash when the server sends one.
    var digest: Checksum?

    static func from(_ response: HTTPURLResponse, requestedURL: URL) -> ProbeResult {
        let headers = { (name: String) in response.value(forHTTPHeaderField: name) }
        let ranged = response.statusCode == 206
        let total: Int64? = ranged
            ? ContentRange(headers("Content-Range"))?.total
            : (response.expectedContentLength >= 0 ? response.expectedContentLength : nil)
        return ProbeResult(
            finalURL: response.url ?? requestedURL, status: response.statusCode, total: total,
            acceptsRanges: ranged && total != nil, etag: headers("ETag"), lastModified: headers("Last-Modified"),
            contentType: headers("Content-Type"), contentDisposition: headers("Content-Disposition"),
            digest: digest(headers, status: response.statusCode)
        )
    }

    /// A hash of the bytes as they arrive: none for a compressed reply.
    /// `Repr-Digest` is the whole file's even in a partial reply; the older
    /// `Digest` is trusted only in a full one, as some servers hash the part.
    private static func digest(_ headers: (String) -> String?, status: Int) -> Checksum? {
        let encoding = headers("Content-Encoding")?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        guard encoding.isEmpty || encoding == "identity" else { return nil }
        return Checksum.fromDigestHeader(headers("Repr-Digest"))
            ?? (status == 200 ? Checksum.fromDigestHeader(headers("Digest")) : nil)
    }
}

enum HTTPTransferError: Error, LocalizedError, Equatable {
    case status(Int)
    case notHTTP
    case changedOnServer
    case ignoredRange
    case incomplete(expected: Int64, got: Int64)
    case checksumMismatch(algorithm: String, expected: String, got: String)
    case needsSignIn

    var errorDescription: String? {
        switch self {
        case .status(let code):
            return "The server answered \(code) (\(HTTPURLResponse.localizedString(forStatusCode: code)))."
        case .notHTTP:
            return "The link didn't answer as a web server."
        case .changedOnServer:
            return "The file changed on the server while it was downloading."
        case .ignoredRange:
            return "The server kept sending the whole file instead of the part asked for."
        case .incomplete(let expected, let got):
            return "The download ended early: \(got) of \(expected) bytes."
        case .checksumMismatch(let algorithm, let expected, let got):
            return "The file's \(algorithm) is \(got), not the expected \(expected). It was not kept."
        case .needsSignIn:
            return "The server asks for a user name and password."
        }
    }
}

enum HTTPProbe {
    /// Asks for the first byte only, with `GET` rather than `HEAD`: many
    /// servers answer `HEAD` wrongly or not at all, while a ranged `GET`
    /// shows how they will really serve the file. Redirects are followed;
    /// the body is never read.
    static func probe(
        _ url: URL, headers: [String: String], userAgent: String,
        signIn: HTTPAuthentication.SignIn? = nil, credentials: (any HTTPCredentialProvider)? = nil
    ) async throws -> ProbeResult {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        HTTPRequestHeaders.apply(headers, userAgent: userAgent, to: &request)
        let session = URLSession(configuration: HTTPRequestHeaders.sessionConfiguration())
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(
            for: request, delegate: HTTPChallengeDelegate(signIn: signIn, provider: credentials)
        )
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse else { throw HTTPTransferError.notHTTP }
        if http.statusCode == 401 { throw HTTPTransferError.needsSignIn }
        guard (200..<300).contains(http.statusCode) else { throw HTTPTransferError.status(http.statusCode) }
        return ProbeResult.from(http, requestedURL: url)
    }
}

/// What every request of the HTTP engine carries.
enum HTTPRequestHeaders {
    /// Some servers drop requests whose User-Agent contains "CFNetwork",
    /// URLSession's own; this one names the app instead.
    static let defaultUserAgent = "Fetchly (Macintosh; macOS)"

    static func apply(_ headers: [String: String], userAgent: String, to request: inout URLRequest) {
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        // A compressed body would make byte offsets meaningless.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (name, value) in headers where !name.isEmpty {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
    }

    /// Ephemeral, one connection: a session opens a single HTTP/2 connection
    /// to a host, so each transfer connection needs its own session to be
    /// its own TCP connection.
    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.timeoutIntervalForRequest = 30
        configuration.waitsForConnectivity = true
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }
}

/// `If-Range` for continuing a file: a strong ETag when there is one,
/// otherwise `Last-Modified`. A weak ETag (`W/"…"`) is not allowed there.
enum ResumeValidator {
    static func ifRange(etag: String?, lastModified: String?) -> String? {
        if let etag, !etag.isEmpty, !etag.hasPrefix("W/") { return etag }
        if let lastModified, !lastModified.isEmpty { return lastModified }
        return nil
    }
}
