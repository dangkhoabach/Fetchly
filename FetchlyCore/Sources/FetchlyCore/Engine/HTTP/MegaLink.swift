import CommonCrypto
import Foundation

/// A link to a file or folder on Mega. Mega stores every file encrypted and
/// never has the key: it is the part of the link after the `#`. Its API
/// gives the address of the encrypted bytes, and the key decrypts them here.
struct MegaLink: Sendable, Equatable {
    static let api = URL(string: "https://g.api.mega.co.nz/cs")!
    private static let hosts = ["mega.nz", "www.mega.nz", "mega.co.nz", "www.mega.co.nz"]

    /// The file's handle, or the shared folder's.
    var handle: String
    /// The key as the link writes it.
    var keyText: String
    /// 32 bytes for a file, 16 for a folder.
    var key: Data
    var inFolder: Bool
    /// A folder link can name one file or one subfolder of the folder.
    var file: String?
    var subfolder: String?

    var isFolder: Bool { inFolder && file == nil }

    /// Reads mega.nz/file/<handle>#<key>, mega.nz/folder/<handle>#<key> with
    /// an optional /file/<handle> or /folder/<handle> after the key, and the
    /// older mega.nz/#!<handle>!<key> and mega.nz/#F!<handle>!<key>. Nil for
    /// a link to anything else; a file or folder link without a usable key
    /// throws, as nothing can decrypt it.
    static func parse(_ link: String) throws -> MegaLink? {
        guard let components = URLComponents(string: link), let host = components.host?.lowercased(), hosts.contains(host) else {
            return nil
        }
        let path = components.path.split(separator: "/").map(String.init)
        let fragment = components.fragment ?? ""
        var found: MegaLink
        if path.count == 2, path[0] == "file" || path[0] == "folder" {
            let rest = fragment.split(separator: "/").map(String.init)
            found = MegaLink(handle: path[1], keyText: rest.first ?? "", key: Data(), inFolder: path[0] == "folder")
            if found.inFolder, rest.count == 3 {
                if rest[1] == "file" { found.file = rest[2] }
                if rest[1] == "folder" { found.subfolder = rest[2] }
            }
        } else if path.isEmpty, fragment.hasPrefix("!") || fragment.hasPrefix("F!") {
            let rest = fragment.split(separator: "!", omittingEmptySubsequences: false).map(String.init)
            let keyAndFile = (rest.count > 2 ? rest[2] : "").split(separator: "?", maxSplits: 1).map(String.init)
            found = MegaLink(handle: rest.count > 1 ? rest[1] : "", keyText: keyAndFile.first ?? "", key: Data(), inFolder: rest[0] == "F")
            if found.inFolder {
                found.file = keyAndFile.count > 1 ? keyAndFile[1] : nil
                found.subfolder = rest.count > 3 ? rest[3] : nil
            }
        } else {
            return nil
        }
        guard let key = base64(found.keyText), key.count == (found.inFolder ? 16 : 32), !found.handle.isEmpty else {
            throw ShareLinkError.megaNoKey
        }
        found.key = key
        return found
    }

    // MARK: - Files

    /// Where the file's encrypted bytes are, with its name, its size and
    /// what decrypts it.
    func source(api: URL, userAgent: String) async throws -> ShareLink.Source {
        var fileKey = key
        var command: [String: Any] = ["a": "g", "g": 1, "ssl": 2]
        if let file {
            guard let node = try await nodes(api: api, userAgent: userAgent).first(where: { $0.handle == file && !$0.isFolder }) else {
                throw ShareLinkError.megaGone
            }
            fileKey = node.key
            command["n"] = file
        } else {
            command["p"] = handle
        }
        let reply: FileReply = try await Self.call(command, folder: inFolder ? handle : nil, api: api, userAgent: userAgent)
        guard let address = reply.g.flatMap(URL.init(string:)) else { throw ShareLinkError.megaGone }
        let aesKey = Self.aesKey(ofFile: fileKey)
        return ShareLink.Source(
            url: address, fileName: try Self.name(reply.at, key: aesKey), size: reply.s,
            cipher: AESCounter(key: aesKey, nonce: Data(fileKey.dropFirst(16).prefix(8)))
        )
    }

    // MARK: - Folders

    /// The folder's files, each with a link of its own, those of its
    /// subfolders included. A link to one subfolder gives only that part.
    func entries(api: URL, userAgent: String) async throws -> [ShareLink.Entry] {
        let nodes = try await nodes(api: api, userAgent: userAgent)
        let byHandle = Dictionary(nodes.map { ($0.handle, $0) }) { first, _ in first }
        guard let top = subfolder ?? nodes.first(where: { byHandle[$0.parent] == nil })?.handle else { return [] }
        return nodes.filter { !$0.isFolder }.compactMap { file in
            // The folders from the file's own up to the shared one.
            var names: [String] = []
            var parent = file.parent
            while let folder = byHandle[parent], names.count < nodes.count {
                names.insert(folder.name, at: 0)
                if parent == top {
                    return ShareLink.Entry(
                        url: "https://mega.nz/folder/\(handle)#\(keyText)/file/\(file.handle)",
                        fileName: file.name, size: file.size, folder: ShareLink.path(names)
                    )
                }
                parent = folder.parent
            }
            return nil
        }
    }

    private struct Node {
        var handle: String
        var parent: String
        var isFolder: Bool
        var size: Int64?
        var name: String
        /// A file's 32 bytes, as in a file link, or a folder's 16.
        var key: Data
    }

    /// Everything in the shared folder. Each file and folder has a key of
    /// its own, stored encrypted with the folder link's key.
    private func nodes(api: URL, userAgent: String) async throws -> [Node] {
        let reply: TreeReply = try await Self.call(["a": "f", "c": 1, "ca": 1, "r": 1], folder: handle, api: api, userAgent: userAgent)
        return reply.f.compactMap { node in
            // "<share>:<key>", once for each share the node is in.
            let pairs = (node.k ?? "").split(separator: "/").map { $0.split(separator: ":").map(String.init) }.filter { $0.count == 2 }
            guard let pair = pairs.first(where: { $0[0] == reply.f.first?.h }) ?? pairs.first,
                  let nodeKey = Self.base64(pair[1]).flatMap({ AES128.decrypt($0, key: key, chained: false) }),
                  nodeKey.count == (node.t == 0 ? 32 : 16), node.t == 0 || node.t == 1,
                  let name = try? Self.name(node.a ?? "", key: node.t == 0 ? Self.aesKey(ofFile: nodeKey) : nodeKey)
            else { return nil }
            return Node(handle: node.h, parent: node.p, isFolder: node.t == 1, size: node.s, name: name, key: nodeKey)
        }
    }

    // MARK: - Keys and names

    /// Mega writes base64 with "-" and "_" and without padding.
    static func base64(_ text: String) -> Data? {
        let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: standard + String(repeating: "=", count: (4 - standard.count % 4) % 4))
    }

    /// A file's 32 bytes hold its AES key folded over the counter's first
    /// half and a check value: the two halves XORed are the key.
    static func aesKey(ofFile key: Data) -> Data {
        Data(zip(key.prefix(16), key.dropFirst(16)).map { $0 ^ $1 })
    }

    /// The name from a file's or folder's attributes: "MEGA" followed by
    /// JSON, encrypted with its key. Anything else means the key is wrong.
    static func name(_ attributes: String, key: Data) throws -> String {
        struct Attributes: Decodable { var n: String }
        guard let plain = base64(attributes).flatMap({ AES128.decrypt($0, key: key, chained: true) }),
              plain.starts(with: Data("MEGA{".utf8)),
              let json = plain.dropFirst(4).split(separator: 0, maxSplits: 1, omittingEmptySubsequences: false).first,
              let decoded = try? JSONDecoder().decode(Attributes.self, from: Data(json))
        else { throw ShareLinkError.megaWrongKey }
        return decoded.n
    }

    // MARK: - API

    private struct FileReply: Decodable {
        var s: Int64
        var at: String
        var g: String?
    }

    private struct TreeReply: Decodable {
        struct Node: Decodable {
            var h: String
            var p: String
            var t: Int
            var a: String?
            var k: String?
            var s: Int64?
        }

        var f: [Node]
    }

    /// One command to Mega's API. It answers with a list of one reply, or
    /// with a negative number for an error.
    private static func call<Reply: Decodable>(
        _ command: [String: Any], folder: String?, api: URL, userAgent: String
    ) async throws -> Reply {
        var components = URLComponents(url: api, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "id", value: "\(UInt32.random(in: 1...UInt32.max))")]
            + (folder.map { [URLQueryItem(name: "n", value: $0)] } ?? [])
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: [command])
        let session = URLSession(configuration: HTTPRequestHeaders.sessionConfiguration())
        defer { session.finishTasksAndInvalidate() }
        var attempt = 0
        while true {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw ShareLinkError.mega(status) }
            if let replies = try? JSONDecoder().decode([Reply].self, from: data), let reply = replies.first { return reply }
            let code = (try? JSONDecoder().decode([Int].self, from: data))?.first ?? (try? JSONDecoder().decode(Int.self, from: data)) ?? 0
            attempt += 1
            // -3 is "busy, ask again".
            if code == -3, attempt < 4 {
                try await Task.sleep(for: .seconds(attempt))
                continue
            }
            // -9: no such file; -16: taken down.
            throw code == -9 || code == -16 ? ShareLinkError.megaGone : ShareLinkError.mega(code)
        }
    }
}

/// AES-128 without padding, as Mega uses it for keys and names.
enum AES128 {
    /// `chained` is CBC with a zero first block, otherwise ECB. Nil when
    /// the key is not 16 bytes or the data not whole blocks.
    static func decrypt(_ data: Data, key: Data, chained: Bool) -> Data? {
        guard key.count == kCCKeySizeAES128, !data.isEmpty, data.count % kCCBlockSizeAES128 == 0 else { return nil }
        var output = Data(count: data.count)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    CCCrypt(
                        CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(chained ? 0 : kCCOptionECBMode),
                        keyBytes.baseAddress, key.count, nil, input.baseAddress, data.count, out.baseAddress, data.count, &moved
                    )
                }
            }
        }
        return status == kCCSuccess && moved == data.count ? output : nil
    }
}

/// AES-128 in counter mode, which decrypts any part of a file on its own:
/// where a byte is in the file says which part of the key stream it takes.
/// So the pieces of a file can arrive in any order, over several
/// connections, and continue after a pause.
struct AESCounter: Sendable, Equatable {
    /// 16 bytes.
    var key: Data
    /// The first 8 bytes of every counter block; the other 8 count the
    /// file's 16-byte blocks from zero.
    var nonce: Data

    /// Decrypts `data`, which starts at `offset` in the file.
    func apply(_ data: Data, at offset: Int64) -> Data {
        var counter = nonce
        withUnsafeBytes(of: UInt64(offset / 16).bigEndian) { counter.append(contentsOf: $0) }
        var cryptor: CCCryptorRef?
        _ = key.withUnsafeBytes { keyBytes in
            counter.withUnsafeBytes { counterBytes in
                CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                    counterBytes.baseAddress, keyBytes.baseAddress, key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor
                )
            }
        }
        defer { CCCryptorRelease(cryptor) }
        // Inside a block, the bytes before `offset` take their part of the
        // key stream first.
        let skip = Int(offset % 16)
        let input = Data(count: skip) + data
        var output = Data(count: input.count)
        var moved = 0
        _ = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { CCCryptorUpdate(cryptor, $0.baseAddress, input.count, out.baseAddress, input.count, &moved) }
        }
        return skip == 0 ? output : Data(output.dropFirst(skip))
    }
}
