import Darwin
import Foundation

/// Reads a block list as torrent apps share them, one entry per line: eMule's
/// ipfilter.dat ("first - last , level , name"), the PeerGuardian text
/// format ("name:first-last"), a CIDR block or one address. Lines starting
/// with # or // are comments.
public enum IPFilterList {
    public struct Result: Sendable, Equatable {
        public var filter: TorrentIPFilter
        /// Lines that name no address, other than comments.
        public var skipped: Int
    }

    public static func parse(_ text: String) -> Result {
        var v4 = Data()
        var v6 = Data()
        var skipped = 0
        text.enumerateLines { raw, _ in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix("//") else { return }
            switch range(line) {
            case .block(let first, let last):
                if first.count == 4 { v4 += first + last } else { v6 += first + last }
            case .allow:
                break
            case nil:
                skipped += 1
            }
        }
        return Result(filter: TorrentIPFilter(v4: v4, v6: v6), skipped: skipped)
    }

    enum Entry: Equatable {
        case block(first: [UInt8], last: [UInt8])
        /// An ipfilter.dat line whose level lets the address through.
        case allow
    }

    static func range(_ line: String) -> Entry? {
        var body = Substring(line)
        // ipfilter.dat, told by its number in the second field: a level
        // above 127 lets the range through. A PeerGuardian name may hold
        // commas too.
        let fields = body.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
        if fields.count >= 2, let level = Int(fields[1].trimmingCharacters(in: .whitespaces)) {
            if level > 127 { return .allow }
            body = fields[0]
        }
        if let dash = body.lastIndex(of: "-") {
            guard let last = address(body[body.index(after: dash)...]) else { return nil }
            var left = body[..<dash]
            // A PeerGuardian name before the first address, itself perhaps
            // with colons: drop up to each colon until an address remains.
            while true {
                if let first = address(left), first.count == last.count {
                    return first.lexicographicallyPrecedes(last) || first == last ? .block(first: first, last: last) : nil
                }
                guard let colon = left.firstIndex(of: ":") else { return nil }
                left = left[left.index(after: colon)...]
            }
        }
        if let slash = body.firstIndex(of: "/") {
            guard let base = address(body[..<slash]),
                  let bits = Int(body[body.index(after: slash)...].trimmingCharacters(in: .whitespaces)),
                  (0...base.count * 8).contains(bits)
            else { return nil }
            var first = base
            var last = base
            for bit in bits..<(base.count * 8) {
                let mask = UInt8(0x80) >> UInt8(bit % 8)
                first[bit / 8] &= ~mask
                last[bit / 8] |= mask
            }
            return .block(first: first, last: last)
        }
        return address(body).map { .block(first: $0, last: $0) }
    }

    /// 4 or 16 bytes in network order. IPv4 parts may have leading zeros,
    /// as ipfilter.dat writes them.
    static func address(_ text: Substring) -> [UInt8]? {
        let text = text.trimmingCharacters(in: .whitespaces)
        if text.contains(":") {
            var raw = in6_addr()
            guard inet_pton(AF_INET6, text, &raw) == 1 else { return nil }
            return withUnsafeBytes(of: raw) { Array($0) }
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let bytes = parts.compactMap { part -> UInt8? in
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber) else { return nil }
            return UInt8(exactly: Int(part) ?? 256)
        }
        return bytes.count == 4 ? bytes : nil
    }
}
