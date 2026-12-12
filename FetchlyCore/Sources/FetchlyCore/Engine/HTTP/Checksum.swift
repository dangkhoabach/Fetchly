import CryptoKit
import Foundation

/// A hash to check a finished file against: pasted by the user, listed in
/// a Metalink, or found on the server.
public struct Checksum: Sendable, Equatable {
    public enum Algorithm: String, Sendable, CaseIterable {
        case md5, sha1, sha256, sha512

        var hexLength: Int {
            switch self {
            case .md5: 32
            case .sha1: 40
            case .sha256: 64
            case .sha512: 128
            }
        }
    }

    public var algorithm: Algorithm
    /// Lowercase hex.
    public var expected: String

    /// Reads "sha256:<hex>", "sha-256 <hex>", or a bare hex string whose
    /// length says which hash it is. Nil for anything else.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var hex = trimmed
        var named: Algorithm?
        if let separator = trimmed.firstIndex(where: { $0 == ":" || $0 == "=" || $0 == " " }) {
            let name = trimmed[..<separator].replacingOccurrences(of: "-", with: "")
            guard let algorithm = Algorithm(rawValue: name) else { return nil }
            named = algorithm
            hex = trimmed[trimmed.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        }
        guard !hex.isEmpty, hex.allSatisfy(\.isHexDigit),
              let algorithm = named ?? Algorithm.allCases.first(where: { $0.hexLength == hex.count }),
              hex.count == algorithm.hexLength
        else { return nil }
        self.algorithm = algorithm
        self.expected = hex
    }

    public init(algorithm: Algorithm, expected: String) {
        self.algorithm = algorithm
        self.expected = expected.lowercased()
    }

    /// As the request stores it: "sha256:<hex>".
    public var text: String {
        "\(algorithm.rawValue):\(expected)"
    }

    /// The strongest hash in a `Repr-Digest` header (RFC 9530,
    /// `sha-256=:<base64>:`) or an older `Digest` header (RFC 3230,
    /// `SHA-256=<base64>`).
    static func fromDigestHeader(_ value: String?) -> Checksum? {
        guard let value else { return nil }
        var found: [Algorithm: String] = [:]
        for member in value.split(separator: ",") {
            guard let equals = member.firstIndex(of: "=") else { continue }
            let name = member[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            var encoded = member[member.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if encoded.hasPrefix(":"), encoded.hasSuffix(":"), encoded.count >= 2 { encoded = String(encoded.dropFirst().dropLast()) }
            let algorithm: Algorithm? = switch name {
            case "sha-512": .sha512
            case "sha-256": .sha256
            case "sha", "sha-1": .sha1
            case "md5": .md5
            default: nil
            }
            guard let algorithm, let bytes = Data(base64Encoded: encoded), bytes.count * 2 == algorithm.hexLength else { continue }
            found[algorithm] = bytes.map { String(format: "%02x", $0) }.joined()
        }
        for algorithm in [Algorithm.sha512, .sha256, .sha1, .md5] {
            if let hex = found[algorithm] { return Checksum(algorithm: algorithm, expected: hex) }
        }
        return nil
    }

    /// The file's hash in lowercase hex, read a megabyte at a time.
    public static func hash(of url: URL, algorithm: Algorithm) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var md5 = Insecure.MD5()
        var sha1 = Insecure.SHA1()
        var sha256 = SHA256()
        var sha512 = SHA512()
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: 1 << 20) }
            guard let chunk, !chunk.isEmpty else { break }
            switch algorithm {
            case .md5: md5.update(data: chunk)
            case .sha1: sha1.update(data: chunk)
            case .sha256: sha256.update(data: chunk)
            case .sha512: sha512.update(data: chunk)
            }
        }
        let digest: any Digest = switch algorithm {
        case .md5: md5.finalize()
        case .sha1: sha1.finalize()
        case .sha256: sha256.finalize()
        case .sha512: sha512.finalize()
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
