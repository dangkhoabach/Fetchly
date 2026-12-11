import CryptoKit
import Foundation

/// A hash the user pasted for a file, checked once the file is complete.
public struct Checksum: Sendable, Equatable {
    public enum Algorithm: String, Sendable, CaseIterable {
        case md5, sha1, sha256

        var hexLength: Int {
            switch self {
            case .md5: 32
            case .sha1: 40
            case .sha256: 64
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

    /// The file's hash in lowercase hex, read a megabyte at a time.
    public static func hash(of url: URL, algorithm: Algorithm) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var md5 = Insecure.MD5()
        var sha1 = Insecure.SHA1()
        var sha256 = SHA256()
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: 1 << 20) }
            guard let chunk, !chunk.isEmpty else { break }
            switch algorithm {
            case .md5: md5.update(data: chunk)
            case .sha1: sha1.update(data: chunk)
            case .sha256: sha256.update(data: chunk)
            }
        }
        let digest: any Digest = switch algorithm {
        case .md5: md5.finalize()
        case .sha1: sha1.finalize()
        case .sha256: sha256.finalize()
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
