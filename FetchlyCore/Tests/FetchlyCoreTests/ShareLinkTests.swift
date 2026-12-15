import CommonCrypto
import Foundation
import Testing
@testable import FetchlyCore

/// A file as Mega holds it, made here: its key, its encrypted bytes and
/// what Mega's API answers about it.
struct MegaFixture {
    /// The AES key, the counter's first half and a check value.
    let fileKey = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })
    let plain: Data
    let name: String

    var aesKey: Data { MegaLink.aesKey(ofFile: fileKey) }
    var cipher: AESCounter { AESCounter(key: aesKey, nonce: Data(fileKey.dropFirst(16).prefix(8))) }
    /// Counter mode encrypts the way it decrypts.
    var encrypted: Data { cipher.apply(plain, at: 0) }
    var link: URL { URL(string: "https://mega.nz/file/AbCd1234#\(Self.text(fileKey))")! }

    /// The API's answer to a request for the file, served from `address`.
    func fileReply(address: URL) -> String {
        #"[{"s":\#(plain.count),"at":"\#(Self.attributes(name: name, key: aesKey))","g":"\#(address.absoluteString)"}]"#
    }

    /// Mega's base64: "-" and "_", no padding.
    static func text(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// A name as Mega stores it: "MEGA" and JSON, padded with zeros.
    static func attributes(name: String, key: Data) -> String {
        var plain = Data(#"MEGA{"n":"\#(name)"}"#.utf8)
        plain.append(Data(count: (16 - plain.count % 16) % 16))
        return text(encrypt(plain, key: key, chained: true))
    }

    /// AES-128 without padding: CBC with a zero first block, or ECB.
    static func encrypt(_ data: Data, key: Data, chained: Bool) -> Data {
        var output = Data(count: data.count)
        var moved = 0
        _ = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    CCCrypt(
                        CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(chained ? 0 : kCCOptionECBMode),
                        keyBytes.baseAddress, key.count, nil, input.baseAddress, data.count, out.baseAddress, data.count, &moved
                    )
                }
            }
        }
        return output
    }
}

/// Share pages of file hosts: which links are read as one, and what Mega's
/// API, on the loopback interface, makes of them.
@Suite(.serialized)
struct ShareLinkTests {
    private func direct(_ link: String) -> String? {
        GoogleDrive.directURL(of: URL(string: link)!)?.absoluteString
    }

    private func hex(_ text: String) -> Data {
        var data = Data()
        var rest = Substring(text)
        while !rest.isEmpty {
            data.append(UInt8(rest.prefix(2), radix: 16)!)
            rest = rest.dropFirst(2)
        }
        return data
    }

    // MARK: - Google Drive

    @Test func aDriveSharePageBecomesItsDownloadAddress() {
        let address = "https://drive.usercontent.google.com/download?id=1aB-c_D2&export=download&confirm=t"
        #expect(direct("https://drive.google.com/file/d/1aB-c_D2/view?usp=sharing") == address)
        #expect(direct("https://drive.google.com/file/d/1aB-c_D2/edit") == address)
        #expect(direct("https://drive.google.com/file/d/1aB-c_D2") == address)
        #expect(direct("https://drive.google.com/open?id=1aB-c_D2") == address)
        #expect(direct("https://drive.google.com/uc?id=1aB-c_D2&export=download") == address)
        #expect(direct("https://docs.google.com/file/d/1aB-c_D2/edit") == address)
        #expect(direct("https://drive.google.com/file/d/1aB-c_D2/view?resourcekey=0-Xy_Z") == address + "&resourcekey=0-Xy_Z")
    }

    /// What the browser's address bar holds on the "can't scan for viruses" page.
    @Test func theQuestionPageOfALargeDriveFileBecomesTheFile() {
        let page = "https://drive.usercontent.google.com/download?id=1aB-c_D2&export=download&authuser=0"
        #expect(direct(page) == page + "&confirm=t")
        #expect(direct("https://drive.usercontent.google.com/download?id=1aB-c_D2") == "https://drive.usercontent.google.com/download?id=1aB-c_D2&confirm=t")
        // Already answered: the file itself, fetched as it is.
        #expect(direct(page + "&confirm=t&uuid=0f1e") == nil)
        #expect(direct("https://drive.usercontent.google.com/download") == nil)
    }

    @Test func aDocsFileExportsToItsOfficeFormat() {
        #expect(direct("https://docs.google.com/document/d/1aB-c_D2/edit?usp=sharing") == "https://docs.google.com/document/d/1aB-c_D2/export?format=docx")
        #expect(direct("https://docs.google.com/spreadsheets/d/1aB-c_D2/edit#gid=0") == "https://docs.google.com/spreadsheets/d/1aB-c_D2/export?format=xlsx")
        #expect(direct("https://docs.google.com/presentation/d/1aB-c_D2/") == "https://docs.google.com/presentation/d/1aB-c_D2/export?format=pptx")
    }

    @Test func otherGoogleLinksAreLeftAlone() {
        // Already an export, a published document, a form, a folder, another site.
        #expect(direct("https://docs.google.com/document/d/1aB-c_D2/export?format=pdf") == nil)
        #expect(direct("https://docs.google.com/document/d/e/2PACX-1vT/pub") == nil)
        #expect(direct("https://docs.google.com/forms/d/1aB-c_D2/viewform") == nil)
        #expect(direct("https://drive.google.com/drive/folders/1aB-c_D2") == nil)
        #expect(direct("https://drive.google.com/open") == nil)
        #expect(direct("https://example.com/file/d/1aB-c_D2/view") == nil)
    }

    @Test func aDriveFolderLinkIsRecognised() {
        #expect(GoogleDrive.Folder(URL(string: "https://drive.google.com/drive/folders/1aB-c_D2?usp=sharing")!)?.id == "1aB-c_D2")
        #expect(GoogleDrive.Folder(URL(string: "https://drive.google.com/drive/u/0/folders/1aB-c_D2")!)?.id == "1aB-c_D2")
        #expect(GoogleDrive.Folder(URL(string: "https://drive.google.com/file/d/1aB-c_D2/view")!) == nil)
    }

    // MARK: - Mega links

    @Test func megaLinksAreReadInEveryForm() throws {
        let fileKey = MegaFixture.text(Data(repeating: 7, count: 32))
        let folderKey = MegaFixture.text(Data(repeating: 9, count: 16))

        let file = try #require(try MegaLink.parse("https://mega.nz/file/AbCd1234#\(fileKey)"))
        #expect(file.handle == "AbCd1234" && file.key == Data(repeating: 7, count: 32) && !file.isFolder)
        #expect(try MegaLink.parse("https://mega.co.nz/#!AbCd1234!\(fileKey)") == file)

        let folder = try #require(try MegaLink.parse("https://mega.nz/folder/EfGh5678#\(folderKey)"))
        #expect(folder.handle == "EfGh5678" && folder.key == Data(repeating: 9, count: 16) && folder.isFolder)
        #expect(try MegaLink.parse("https://mega.nz/#F!EfGh5678!\(folderKey)") == folder)

        let inFolder = try #require(try MegaLink.parse("https://mega.nz/folder/EfGh5678#\(folderKey)/file/IjKl9012"))
        #expect(inFolder.file == "IjKl9012" && !inFolder.isFolder)
        #expect(try MegaLink.parse("https://mega.nz/#F!EfGh5678!\(folderKey)?IjKl9012") == inFolder)

        let subfolder = try #require(try MegaLink.parse("https://mega.nz/folder/EfGh5678#\(folderKey)/folder/MnOp3456"))
        #expect(subfolder.subfolder == "MnOp3456" && subfolder.isFolder)

        #expect(try MegaLink.parse("https://mega.nz/pro") == nil)
        #expect(try MegaLink.parse("https://example.com/file/AbCd1234#\(fileKey)") == nil)
    }

    @Test func aMegaLinkWithoutItsKeyCannotBeDecrypted() {
        #expect(throws: ShareLinkError.megaNoKey) { try MegaLink.parse("https://mega.nz/file/AbCd1234") }
        #expect(throws: ShareLinkError.megaNoKey) { try MegaLink.parse("https://mega.nz/file/AbCd1234#tooShort") }
        // A folder's key where a file's belongs.
        #expect(throws: ShareLinkError.megaNoKey) {
            try MegaLink.parse("https://mega.nz/file/AbCd1234#\(MegaFixture.text(Data(repeating: 9, count: 16)))")
        }
    }

    // MARK: - Decrypting

    @Test func anyPartOfAFileDecryptsOnItsOwn() {
        let fixture = MegaFixture(plain: TestHTTPServer.content(size: 70_001), name: "a")
        let encrypted = fixture.encrypted
        #expect(encrypted != fixture.plain)
        // Pieces that start and end inside 16-byte blocks, out of order.
        for (start, end) in [(40_000, 70_001), (0, 5), (5, 17), (17, 4099), (4099, 40_000)] {
            let piece = fixture.cipher.apply(encrypted.subdata(in: start..<end), at: Int64(start))
            #expect(piece == fixture.plain.subdata(in: start..<end), "bytes \(start) to \(end)")
        }
    }

    /// The first bytes of a public PNG as Mega serves them, with the key of
    /// its link: they decrypt to the PNG signature.
    @Test func bytesServedByMegaDecryptWithTheKeyOfTheirLink() throws {
        let key = try #require(MegaLink.base64("r0d0-WRnFwulR_shhuEDwrY1Vo103-am1MyUy8oV6Ps"))
        let cipher = AESCounter(key: MegaLink.aesKey(ofFile: key), nonce: Data(key.dropFirst(16).prefix(8)))
        #expect(cipher.apply(hex("f76d7ac6c3ad4b82b46807058dc1611b"), at: 0) == hex("89504e470d0a1a0a0000000d49484452"))
    }

    // MARK: - Mega's API

    private func megaServer(_ reply: String, body: Data = Data()) throws -> (server: TestHTTPServer, api: URL) {
        let server = try TestHTTPServer(body: body)
        server.update { $0.texts["/cs"] = reply }
        return (server, URL(string: "http://127.0.0.1:\(server.port)/cs")!)
    }

    @Test func megaSaysWhereAFileIsAndWhatItIsCalled() async throws {
        let fixture = MegaFixture(plain: TestHTTPServer.content(size: 4096), name: "holiday photos.zip")
        let (server, api) = try megaServer("")
        defer { server.stop() }
        server.update { $0.texts["/cs"] = fixture.fileReply(address: server.url) }

        let source = try #require(try await ShareLink.source(of: fixture.link.absoluteString, userAgent: "Fetchly/test", megaAPI: api))
        #expect(source.url == server.url)
        #expect(source.fileName == "holiday photos.zip")
        #expect(source.size == 4096)
        #expect(source.cipher == fixture.cipher)
        #expect(try await ShareLink.folder(of: fixture.link.absoluteString, userAgent: "Fetchly/test", megaAPI: api) == nil)
    }

    @Test func megaErrorsAreNamed() async throws {
        let fixture = MegaFixture(plain: Data(), name: "a")
        let (server, api) = try megaServer("[-9]")
        defer { server.stop() }
        func source() async throws -> ShareLink.Source? {
            try await ShareLink.source(of: fixture.link.absoluteString, userAgent: "Fetchly/test", megaAPI: api)
        }

        await #expect(throws: ShareLinkError.megaGone) { try await source() }
        server.update { $0.texts["/cs"] = "-16" }
        await #expect(throws: ShareLinkError.megaGone) { try await source() }
        server.update { $0.texts["/cs"] = "[-11]" }
        await #expect(throws: ShareLinkError.mega(-11)) { try await source() }
        // Attributes that the link's key doesn't open.
        let other = MegaFixture.attributes(name: "a", key: Data(repeating: 1, count: 16))
        server.update { $0.texts["/cs"] = #"[{"s":1,"at":"\#(other)","g":"http://127.0.0.1/file"}]"# }
        await #expect(throws: ShareLinkError.megaWrongKey) { try await source() }
    }

    /// A shared folder "Trip" with a file, and a subfolder "Day 1" with another.
    private func folderReply(folderKey: Data, extra: String = "") -> String {
        func node(_ handle: String, parent: String, name: String, fileKey: Data?) -> String {
            let key = fileKey ?? Data((0..<16).map { UInt8($0) ^ UInt8(handle.utf8.first!) })
            let aesKey = fileKey.map(MegaLink.aesKey) ?? key
            let stored = MegaFixture.text(MegaFixture.encrypt(key, key: folderKey, chained: false))
            let size = fileKey == nil ? "" : #","s":1234"#
            return #"{"h":"\#(handle)","p":"\#(parent)","t":\#(fileKey == nil ? 1 : 0),"a":"\#(MegaFixture.attributes(name: name, key: aesKey))","k":"rootHndl:\#(stored)"\#(size)}"#
        }
        let fileKey = MegaFixture(plain: Data(), name: "").fileKey
        let nodes = [
            node("rootHndl", parent: "outside1", name: "Trip", fileKey: nil),
            node("fileOne1", parent: "rootHndl", name: "map.pdf", fileKey: fileKey),
            node("subFldr1", parent: "rootHndl", name: "Day 1", fileKey: nil),
            node("fileTwo2", parent: "subFldr1", name: "../beach.jpg", fileKey: fileKey),
        ]
        return #"[{"f":[\#(nodes.joined(separator: ","))]\#(extra)}]"#
    }

    @Test func aMegaFolderListsItsFilesWithTheirFolders() async throws {
        let folderKey = Data(repeating: 5, count: 16)
        let link = "https://mega.nz/folder/EfGh5678#\(MegaFixture.text(folderKey))"
        let (server, api) = try megaServer(folderReply(folderKey: folderKey))
        defer { server.stop() }

        let entries = try #require(try await ShareLink.folder(of: link, userAgent: "Fetchly/test", megaAPI: api))
        #expect(entries == [
            ShareLink.Entry(url: link + "/file/fileOne1", fileName: "map.pdf", size: 1234, folder: "Trip"),
            ShareLink.Entry(url: link + "/file/fileTwo2", fileName: "../beach.jpg", size: 1234, folder: "Trip/Day 1"),
        ])
        #expect(server.requests.allSatisfy { $0.path.contains("n=EfGh5678") })
        #expect(try await ShareLink.source(of: link, userAgent: "Fetchly/test", megaAPI: api) == nil)

        // A link to the subfolder gives only what is in it.
        let part = try #require(try await ShareLink.folder(of: link + "/folder/subFldr1", userAgent: "Fetchly/test", megaAPI: api))
        #expect(part.map(\.folder) == ["Day 1"])
        #expect(part.map(\.url) == [link + "/file/fileTwo2"])
    }

    @Test func aFileOfAMegaFolderIsFoundByItsOwnLink() async throws {
        let folderKey = Data(repeating: 5, count: 16)
        let fixture = MegaFixture(plain: TestHTTPServer.content(size: 64), name: "map.pdf")
        let link = "https://mega.nz/folder/EfGh5678#\(MegaFixture.text(folderKey))/file/fileOne1"
        // One answer for both questions: the folder's list and the file's address.
        let file = #","s":64,"at":"\#(MegaFixture.attributes(name: "map.pdf", key: fixture.aesKey))","g":"http://127.0.0.1:1/file""#
        let (server, api) = try megaServer(folderReply(folderKey: folderKey, extra: file))
        defer { server.stop() }

        let source = try #require(try await ShareLink.source(of: link, userAgent: "Fetchly/test", megaAPI: api))
        #expect(source.fileName == "map.pdf")
        #expect(source.cipher == fixture.cipher)

        let missing = "https://mega.nz/folder/EfGh5678#\(MegaFixture.text(folderKey))/file/notThere"
        await #expect(throws: ShareLinkError.megaGone) {
            try await ShareLink.source(of: missing, userAgent: "Fetchly/test", megaAPI: api)
        }
    }

    @Test func aSharedFolderIsItsFirstFileWithTheOthers() {
        let entries = [
            ShareLink.Entry(url: "https://mega.nz/folder/a#b/file/1", fileName: "map.pdf", size: 10, folder: "Trip"),
            ShareLink.Entry(url: "https://mega.nz/folder/a#b/file/2", fileName: "beach.jpg", size: nil, folder: "Trip/Day 1"),
        ]
        let first = LinkResolver.sharedFolder(entries)
        #expect(first?.url == entries[0].url && first?.fileName == "map.pdf" && first?.size == 10 && first?.folder == "Trip")
        #expect(first?.otherFiles.map(\.url) == [entries[1].url])
        #expect(first?.otherFiles.first?.folder == "Trip/Day 1")
        #expect(LinkResolver.sharedFolder([]) == nil)
    }

    @Test func folderNamesFromAHostStayInsideTheDownloadFolder() {
        #expect(ShareLink.path(["Trip", "..", "a/b", ".hidden"]) == "Trip/_/a_b/hidden")
    }
}
