import Foundation
import Testing
@testable import FetchlyCore

struct ContentRangeTests {
    @Test(arguments: [
        ("bytes 0-0/12345", ContentRange(start: 0, end: 0, total: 12345)),
        ("bytes 100-199/*", ContentRange(start: 100, end: 199, total: nil)),
        ("bytes */5000", ContentRange(start: nil, end: nil, total: 5000)),
        ("  Bytes 5-9/10 ", ContentRange(start: 5, end: 9, total: 10)),
    ])
    func parses(header: String, expected: ContentRange) {
        #expect(ContentRange(header) == expected)
    }

    @Test(arguments: ["", "items 0-1/2", "bytes 9-5/10", "bytes 0-1", "bytes a-b/10", "bytes 0-1/x"])
    func rejects(header: String) {
        #expect(ContentRange(header) == nil)
    }
}

struct HeaderParsingTests {
    @Test func retryAfterInSecondsOrAsADate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(HTTPHeaderParsing.retryAfter("120") == 120)
        #expect(HTTPHeaderParsing.retryAfter(nil) == nil)
        #expect(HTTPHeaderParsing.retryAfter("soon") == nil)
        let base = ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!
        #expect(HTTPHeaderParsing.retryAfter("Fri, 15 Jan 2027 08:01:00 GMT", now: base) == 60)
        #expect(HTTPHeaderParsing.retryAfter("Thu, 01 Jan 1970 00:00:00 GMT", now: now) == 0)
    }

    @Test(arguments: [
        ("attachment; filename=\"report.pdf\"", "report.pdf"),
        ("attachment; filename=plain.zip", "plain.zip"),
        ("attachment; filename=\"fallback.txt\"; filename*=UTF-8''na%C3%AFve%20file.txt", "naïve file.txt"),
        ("attachment; filename*=utf-8''%E6%97%A5%E6%9C%AC.zip", "日本.zip"),
        ("attachment; filename*=iso-8859-1''caf%E9.txt", "café.txt"),
        ("inline; filename=\"semi;colon.txt\"", "semi;colon.txt"),
        ("attachment; filename=\"quote\\\"d.txt\"", "quote\"d.txt"),
        // UTF-8 bytes that arrived read as Latin-1, one character a byte.
        ("attachment; filename=\"Ti\u{E1}\u{BA}\u{BF}ng Vi\u{E1}\u{BB}\u{87}t.zip\"", "Tiếng Việt.zip"),
        // Latin-1 that is not UTF-8 stays as it came.
        ("attachment; filename=\"caf\u{E9}.txt\"", "café.txt"),
    ])
    func dispositionFilenames(header: String, expected: String) {
        #expect(HTTPHeaderParsing.dispositionFilename(header) == expected)
    }

    @Test func noFilenameInTheHeader() {
        #expect(HTTPHeaderParsing.dispositionFilename("attachment") == nil)
        #expect(HTTPHeaderParsing.dispositionFilename(nil) == nil)
        #expect(HTTPHeaderParsing.dispositionFilename("attachment; filename=\"\"") == nil)
    }
}

struct FilenameResolverTests {
    private let url = URL(string: "https://example.com/files/archive%20v2.tar.gz?token=abc")!

    @Test func prefersContentDisposition() {
        #expect(FilenameResolver.resolve(contentDisposition: "attachment; filename=\"server.zip\"", finalURL: url, contentType: nil) == "server.zip")
    }

    @Test func fallsBackToTheDecodedLastPathComponent() {
        #expect(FilenameResolver.resolve(contentDisposition: nil, finalURL: url, contentType: "application/gzip") == "archive v2.tar.gz")
    }

    @Test func namesByContentTypeWhenTheURLHasNoName() {
        let root = URL(string: "https://example.com/")!
        #expect(FilenameResolver.resolve(contentDisposition: nil, finalURL: root, contentType: "application/pdf") == "download.pdf")
        #expect(FilenameResolver.resolve(contentDisposition: nil, finalURL: root, contentType: "text/html; charset=utf-8") == "download")
        let noExtension = URL(string: "https://example.com/get/12345")!
        #expect(FilenameResolver.resolve(contentDisposition: nil, finalURL: noExtension, contentType: "image/png") == "12345.png")
    }

    @Test(arguments: [
        ("../../etc/passwd", "_.._etc_passwd"),
        (".hidden", "hidden"),
        ("  spaced  ", "spaced"),
        ("a:b/c\\d", "a_b_c_d"),
        ("tab\there", "tab here"),
    ])
    func sanitizes(raw: String, expected: String) {
        #expect(FilenameResolver.sanitize(raw) == expected)
    }

    @Test func trimsLongNamesKeepingTheExtension() {
        let long = String(repeating: "é", count: 200) + ".mkv"
        let result = FilenameResolver.sanitize(long)
        #expect(result.utf8.count <= 255)
        #expect(result.hasSuffix(".mkv"))
    }
}

struct SegmentPlannerTests {
    private let mib: Int64 = 1 << 20

    @Test func splitsIntoEqualSegmentsCoveringEveryByte() {
        let segments = SegmentPlanner.initial(total: 100 * mib + 3, connections: 4)
        #expect(segments.count == 4)
        #expect(segments.first?.start == 0)
        #expect(segments.last?.end == 100 * mib + 2)
        for (a, b) in zip(segments, segments.dropFirst()) {
            #expect(a.end + 1 == b.start)
        }
    }

    @Test func aSmallFileGetsFewerSegments() {
        #expect(SegmentPlanner.initial(total: 6 * mib, connections: 8).count == 1)
        #expect(SegmentPlanner.initial(total: 9 * mib, connections: 8).count == 2)
        #expect(SegmentPlanner.initial(total: 1, connections: 8) == [Segment(index: 0, start: 0, end: 0)])
        #expect(SegmentPlanner.initial(total: 0, connections: 8).isEmpty)
    }

    @Test func anIdleSegmentIsHandedOutBeforeAnySplit() {
        var segments = [
            Segment(index: 0, start: 0, end: 99 * mib, next: 10 * mib),
            Segment(index: 1, start: 99 * mib + 1, end: 100 * mib),
        ]
        #expect(SegmentPlanner.nextWork(segments: &segments, busy: [0]) == 1)
        #expect(segments.count == 2)
    }

    @Test func splitsTheLargestBusySegmentInHalfOfWhatIsLeft() {
        var segments = [
            Segment(index: 0, start: 0, end: 49 * mib, next: 49 * mib + 1),
            Segment(index: 1, start: 50 * mib, end: 100 * mib - 1, next: 60 * mib),
            Segment(index: 2, start: 100 * mib, end: 120 * mib - 1, next: 110 * mib),
        ]
        let picked = SegmentPlanner.nextWork(segments: &segments, busy: [1, 2])
        #expect(picked == 3)
        #expect(segments[1].end == 80 * mib - 1)
        #expect(segments[3] == Segment(index: 3, start: 80 * mib, end: 100 * mib - 1))
        #expect(SegmentPlanner.written(segments) == 49 * mib + 1 + 10 * mib + 10 * mib)
    }

    @Test func doesNotSplitWhatIsTooSmall() {
        var segments = [Segment(index: 0, start: 0, end: 7 * mib, next: 0)]
        #expect(SegmentPlanner.nextWork(segments: &segments, busy: [0]) == nil)
        #expect(segments.count == 1)
    }

    @Test func nothingLeftMeansNoWork() {
        var segments = [Segment(index: 0, start: 0, end: 9, next: 10)]
        #expect(SegmentPlanner.nextWork(segments: &segments, busy: []) == nil)
    }
}

struct TransferPolicyTests {
    @Test func retryDelaysGrowAndStop() {
        let policy = RetryPolicy(maxAttempts: 3, base: 1, cap: 60)
        #expect(policy.delay(attempt: 1, retryAfter: nil, random: 1) == 1)
        #expect(policy.delay(attempt: 2, retryAfter: nil, random: 1) == 2)
        #expect(policy.delay(attempt: 3, retryAfter: nil, random: 0) == 2)
        #expect(policy.delay(attempt: 4, retryAfter: nil) == nil)
        #expect(policy.delay(attempt: 1, retryAfter: 30, random: 1) == 30, "the server asked for longer")
    }

    @Test func throttlingStatuses() {
        #expect(RetryPolicy.isThrottling(429))
        #expect(RetryPolicy.isThrottling(503))
        #expect(!RetryPolicy.isThrottling(404))
    }

    @Test func tokenBucketHoldsTheRate() {
        var bucket = TokenBucket(rate: 1000)
        #expect(bucket.consume(0, now: 0) == 0)
        #expect(bucket.consume(500, now: 0) == 0.5)
        // Half a second later the debt is paid, and a quarter second of
        // burst at most has built up.
        #expect(bucket.consume(250, now: 1.5) == 0)
        #expect(bucket.consume(250, now: 1.5) == 0.25)
        var unlimited = TokenBucket(rate: nil)
        #expect(unlimited.consume(1 << 30, now: 0) == 0)
    }

    @Test func theSlowerLimitWins() {
        let limiter = RateLimiter()
        limiter.setGlobalRate(10_000)
        limiter.setRate(1_000, for: 7)
        #expect(limiter.consume(2_000, for: 7, now: 0) == 2)
        #expect(limiter.consume(2_000, for: 8, now: 0) == 0.4)
    }

    @Test func hostCapIsSharedAndLoweredWhenThrottled() {
        let policy = HostPolicy(defaultCap: 3)
        #expect(policy.acquire("a.example"))
        #expect(policy.acquire("a.example"))
        #expect(policy.acquire("a.example"))
        #expect(!policy.acquire("a.example"))
        #expect(policy.acquire("b.example"), "another host has its own slots")

        #expect(policy.throttled("a.example") == 2)
        policy.release("a.example")
        #expect(!policy.acquire("a.example"), "two still held against a cap of two")
        policy.release("a.example")
        #expect(policy.acquire("a.example"))
        #expect(policy.throttled("a.example") == 1)
        #expect(policy.throttled("a.example") == nil, "never below one")
    }

    @Test func aTransferWithoutAConnectionGoesFirst() {
        let policy = HostPolicy(defaultCap: 2)
        let transfers = (NSObject(), NSObject())
        let busy = ObjectIdentifier(transfers.0), late = ObjectIdentifier(transfers.1)
        #expect(policy.acquire("a.example", for: busy, alone: true))
        #expect(policy.acquire("a.example", for: busy))
        #expect(!policy.acquire("a.example", for: late, alone: true), "full: the late one waits in line")
        #expect(policy.othersWait("a.example", besides: busy))
        #expect(!policy.othersWait("a.example", besides: late))
        policy.release("a.example")
        #expect(!policy.acquire("a.example", for: busy), "a busy transfer can't take the slot from the line")
        #expect(policy.acquire("a.example", for: late, alone: true))
        #expect(!policy.othersWait("a.example", besides: busy), "served, out of the line")

        #expect(!policy.acquire("a.example", for: late, alone: true), "full again: back in line")
        policy.stopWaiting("a.example", for: late)
        #expect(!policy.othersWait("a.example", besides: busy), "a transfer that ends leaves the line")
        withExtendedLifetime(transfers) {}
    }

    @Test func progressLooksLikeYtdlp() {
        let progress = DownloadProgress.transfer(written: 512 << 20, total: 1 << 30, bytesPerSecond: Double(8 << 20))
        #expect(progress.percent == "50.0%")
        #expect(progress.speed == "8.00MiB/s")
        #expect(progress.eta == "01:04")
        #expect(DownloadProgress.transfer(written: 10, total: nil, bytesPerSecond: 0) == DownloadProgress(percent: "", speed: "", eta: ""))
        #expect(DownloadProgress.transfer(written: 0, total: 100 << 30, bytesPerSecond: Double(1 << 20)).eta == "28:26:40")
    }
}

struct ChecksumTests {
    @Test(arguments: [
        ("sha256:" + String(repeating: "a", count: 64), Checksum.Algorithm.sha256),
        ("SHA-1 " + String(repeating: "B", count: 40), .sha1),
        ("md5=" + String(repeating: "c", count: 32), .md5),
        (String(repeating: "d", count: 64), .sha256),
        ("  " + String(repeating: "e", count: 40) + "\n", .sha1),
    ])
    func readsWhatUsersPaste(text: String, algorithm: Checksum.Algorithm) {
        #expect(Checksum(text)?.algorithm == algorithm)
        #expect(Checksum(text)?.expected == Checksum(text)?.expected.lowercased())
    }

    @Test(arguments: ["", "sha256:abc", "crc32:deadbeef", String(repeating: "z", count: 64), String(repeating: "a", count: 50)])
    func refusesWhatIsNotAHash(text: String) {
        #expect(Checksum(text) == nil)
    }

    @Test func hashesAFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("checksum-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)
        #expect(try Checksum.hash(of: url, algorithm: .md5) == "900150983cd24fb0d6963f7d28e17f72")
        #expect(try Checksum.hash(of: url, algorithm: .sha1) == "a9993e364706816aba3e25717850c26c9cd0d89d")
        #expect(try Checksum.hash(of: url, algorithm: .sha256) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}
