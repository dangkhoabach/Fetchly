import Foundation
import Testing
@testable import FetchlyCore

/// Links handed to the app by other apps: they must come out as plain
/// http(s), ftp(s) or magnet links or not at all.
struct IncomingLinksTests {
    private func addRequest(_ link: String) -> IncomingLinks.AddRequest? {
        URL(string: link).flatMap(IncomingLinks.addRequest(from:))
    }

    @Test func readsTheLinkAndThePage() {
        let request = addRequest(
            "fetchly://add?url=https%3A%2F%2Fexample.com%2Ff.zip%3Fa%3D1%26b%3D2&referrer=https%3A%2F%2Fexample.com%2Fpage"
        )
        #expect(request == .init(url: "https://example.com/f.zip?a=1&b=2", referrer: "https://example.com/page"))
        #expect(addRequest("FETCHLY://ADD?url=http://example.com/a")?.url == "http://example.com/a")
    }

    @Test func refusesWhatIsNotAWebLink() {
        #expect(addRequest("fetchly://add?url=file:///etc/passwd") == nil)
        #expect(addRequest("fetchly://add?url=javascript:alert(1)") == nil)
        #expect(addRequest("fetchly://add") == nil)
        #expect(addRequest("fetchly://remove?url=https://example.com/a") == nil)
        #expect(addRequest("https://example.com/?url=https://example.com/a") == nil)
        // A page that isn't a web link is dropped, the download stays.
        #expect(addRequest("fetchly://add?url=https://example.com/a&referrer=file:///tmp")?.referrer == nil)
    }

    @Test func findsLinksInText() {
        let text = """
            Part 1: https://example.com/a.zip, part 2 (http://example.com/b.zip).
            Again https://example.com/a.zip and a name like Fetchly.app or example.com.
            From a server: ftp://example.com/c. Not this: mailto:someone@example.com
            """
        #expect(IncomingLinks.links(in: text) == ["https://example.com/a.zip", "http://example.com/b.zip", "ftp://example.com/c"])
        #expect(IncomingLinks.links(in: "nothing here").isEmpty)
    }

    private static let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=demo"

    @Test func takesMagnetLinksThatNameATorrent() {
        let encoded = Self.magnet.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        #expect(addRequest("fetchly://add?url=\(encoded)")?.url == Self.magnet)
        #expect(IncomingLinks.downloadLink(" \(Self.magnet)\n") == Self.magnet)
        #expect(IncomingLinks.downloadLink("magnet:?dn=no-hash") == nil)
        #expect(IncomingLinks.downloadLink("magnet:?xt=urn:sha1:ABC") == nil)

        let text = "First https://example.com/a.zip then \(Self.magnet) and \"\(Self.magnet)\" again."
        #expect(IncomingLinks.links(in: text) == ["https://example.com/a.zip", Self.magnet])
    }

    @Test func readsWeblocAndTextFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fetchly-incoming-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let webloc = folder.appendingPathComponent("Demo.webloc")
        try PropertyListSerialization.data(fromPropertyList: ["URL": "https://example.com/demo.iso"], format: .xml, options: 0)
            .write(to: webloc)
        #expect(IncomingLinks.links(inFile: webloc) == ["https://example.com/demo.iso"])

        let list = folder.appendingPathComponent("links.txt")
        try "https://example.com/1.bin\nhttps://example.com/2.bin\n".write(to: list, atomically: true, encoding: .utf8)
        #expect(IncomingLinks.links(inFile: list) == ["https://example.com/1.bin", "https://example.com/2.bin"])

        // A .torrent file is opened as itself, whatever its size.
        let torrent = folder.appendingPathComponent("Demo.torrent")
        try Data("d4:infod4:name4:demoee".utf8).write(to: torrent)
        #expect(IncomingLinks.links(inFile: torrent) == [torrent.absoluteString])

        let big = folder.appendingPathComponent("big.txt")
        try Data(repeating: 0x61, count: 1_000_001).write(to: big)
        #expect(IncomingLinks.links(inFile: big).isEmpty)
    }
}
