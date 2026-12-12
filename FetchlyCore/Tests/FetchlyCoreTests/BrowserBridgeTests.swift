import Darwin
import Foundation
import Testing
@testable import FetchlyCore

/// The channel from the browser extension: what a message may carry, how
/// frames are cut, the socket itself and the browsers' manifests.
struct BrowserBridgeTests {
    private func command(_ json: String) -> BrowserCommand? {
        BrowserProtocol.command(from: Data(json.utf8))
    }

    @Test func readsACapturedDownload() throws {
        let captured = command("""
        {"v":1,"type":"capture","url":"https://example.com/f.zip","referrer":"https://example.com/p",
         "fileName":"/Users/x/Downloads/f.zip","size":2048,"mime":"application/zip",
         "cookies":"a=1; b=2","userAgent":"Browser/1","deadline":1700000000000,"launch":false}
        """)
        guard case .capture(let capture) = captured else { Issue.record("not a capture"); return }
        #expect(capture.url == "https://example.com/f.zip")
        #expect(capture.referrer == "https://example.com/p")
        #expect(capture.fileName == "f.zip")
        #expect(capture.size == 2048)
        #expect(capture.deadline == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(capture.headers == ["Cookie": "a=1; b=2", "User-Agent": "Browser/1"])
    }

    @Test func refusesWhatDoesNotCheckOut() {
        // Wrong version, unknown type, not JSON.
        #expect(command(#"{"v":2,"type":"hello"}"#) == nil)
        #expect(command(#"{"v":1,"type":"delete"}"#) == nil)
        #expect(command("hello") == nil)
        // Not a web link, or no deadline.
        #expect(command(#"{"v":1,"type":"capture","url":"file:///etc/hosts","deadline":1}"#) == nil)
        #expect(command(#"{"v":1,"type":"capture","url":"https://example.com/a"}"#) == nil)
        // A header value that would add a header of its own.
        #expect(command(#"{"v":1,"type":"capture","url":"https://e.com/a","deadline":1,"cookies":"a=1\r\nX: y"}"#) == nil)
        // Links: the bad ones go, none left is no message.
        #expect(command(#"{"v":1,"type":"open","urls":["javascript:1","https://e.com/a"]}"#)
            == .open(urls: ["https://e.com/a"], referrer: nil))
        #expect(command(#"{"v":1,"type":"open","urls":["data:text/plain,1"]}"#) == nil)
        #expect(command(#"{"v":1,"type":"pause"}"#) == nil)
        #expect(command(#"{"v":1,"type":"resume","id":7}"#) == .resume(id: 7))
    }

    @Test func cutsFramesAsTheyArrive() throws {
        let first = BrowserFrames.encode(Data("one".utf8))
        let second = BrowserFrames.encode(Data("two!".utf8))
        var reader = BrowserFrames.Reader()
        let bytes = first + second
        #expect(try reader.append(bytes.prefix(5)) == [])
        #expect(try reader.append(bytes.dropFirst(5).prefix(4)) == [Data("one".utf8)])
        #expect(try reader.append(bytes.dropFirst(9)) == [Data("two!".utf8)])

        var tooLarge = BrowserFrames.Reader()
        var length = UInt32(BrowserProtocol.maxMessageBytes + 1).littleEndian
        #expect(throws: BrowserFrames.Reader.Failure.tooLarge) {
            try tooLarge.append(Data(bytes: &length, count: 4))
        }
    }

    @Test func answersEachMessageOnTheSocketInOrder() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("fb-\(UUID().uuidString.prefix(8)).sock").path
        let server = BrowserBridgeServer(path: path) { command, peer in
            #expect(peer.pid == getpid())
            switch command {
            case .hello: return .hello(version: "9.9.9")
            case .pause(let id): return .recent([.init(id: id, title: "t", status: "paused")])
            default: return .failure(.failed)
            }
        }
        try server.start()
        defer { server.stop() }

        var info = stat()
        #expect(stat(path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)

        let fd = try connect(to: path)
        defer { close(fd) }
        let messages = [#"{"v":1,"type":"hello"}"#, "not json", #"{"v":1,"type":"pause","id":3}"#]
        for message in messages { send(BrowserFrames.encode(Data(message.utf8)), to: fd) }
        let replies = try receive(3, from: fd).map { String(decoding: $0, as: UTF8.self) }
        #expect(replies == [
            #"{"app":"Fetchly","ok":true,"v":1,"version":"9.9.9"}"#,
            #"{"error":"invalid","ok":false,"v":1}"#,
            #"{"items":[{"id":3,"status":"paused","title":"t"}],"ok":true,"v":1}"#,
        ])
    }

    @Test func writesManifestsForInstalledBrowsersOnly() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("fb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        for folder in ["Microsoft Edge", "Firefox"] {
            try FileManager.default.createDirectory(
                at: support.appendingPathComponent(folder), withIntermediateDirectories: true
            )
        }
        let installed = NativeHostManifests.install(hostPath: "/Apps/Fetchly.app/Contents/Helpers/fetchly-host", in: support)
        #expect(installed.map(\.name) == ["Microsoft Edge", "Firefox"])

        let edge = try JSONSerialization.jsonObject(with: Data(contentsOf: support.appendingPathComponent(
            "Microsoft Edge/NativeMessagingHosts/com.dangkhoabach.fetchly.json"
        ))) as? [String: Any]
        #expect(edge?["path"] as? String == "/Apps/Fetchly.app/Contents/Helpers/fetchly-host")
        #expect(edge?["allowed_origins"] as? [String] == [
            "chrome-extension://iledmjjdlljklagiimpblmngkfloeobo/", "chrome-extension://ckcdgolpmgmjinbhijdailkaafnaflom/",
            "chrome-extension://dlleneppfgpglhnakgppjhchljnpndie/",
        ])
        let firefox = try JSONSerialization.jsonObject(with: Data(contentsOf: support.appendingPathComponent(
            "Mozilla/NativeMessagingHosts/com.dangkhoabach.fetchly.json"
        ))) as? [String: Any]
        #expect(firefox?["allowed_extensions"] as? [String] == ["fetchly@dangkhoabach.vn"])
        #expect(!FileManager.default.fileExists(atPath: support.appendingPathComponent("Google").path))

        // Moved app: the path follows. Removing takes every manifest away.
        NativeHostManifests.install(hostPath: "/Elsewhere/Fetchly.app/Contents/Helpers/fetchly-host", in: support)
        let moved = try String(contentsOf: support.appendingPathComponent(
            "Microsoft Edge/NativeMessagingHosts/com.dangkhoabach.fetchly.json"
        ), encoding: .utf8)
        #expect(moved.contains("/Elsewhere/"))
        NativeHostManifests.remove(in: support)
        #expect(!FileManager.default.fileExists(atPath: support.appendingPathComponent(
            "Microsoft Edge/NativeMessagingHosts/com.dangkhoabach.fetchly.json"
        ).path))
    }

    // MARK: - Socket helpers

    private func connect(to path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(result == 0)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func send(_ data: Data, to fd: Int32) {
        _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
    }

    private func receive(_ count: Int, from fd: Int32) throws -> [Data] {
        var reader = BrowserFrames.Reader()
        var messages: [Data] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while messages.count < count {
            let read = Darwin.read(fd, &buffer, buffer.count)
            try #require(read > 0)
            messages += try reader.append(Data(buffer[0..<read]))
        }
        return messages
    }
}
