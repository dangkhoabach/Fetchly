import Testing
@testable import FetchlyCore

struct BatchPatternTests {
    @Test func aRangeKeepsTheWidthOfItsStart() {
        #expect(BatchPattern.expand("https://e.com/file[001-003].zip") == [
            "https://e.com/file001.zip", "https://e.com/file002.zip", "https://e.com/file003.zip",
        ])
        #expect(BatchPattern.expand("https://e.com/p[8-11].jpg") == [
            "https://e.com/p8.jpg", "https://e.com/p9.jpg", "https://e.com/p10.jpg", "https://e.com/p11.jpg",
        ])
        #expect(BatchPattern.expand("https://e.com/v[3-1]") == ["https://e.com/v3", "https://e.com/v2", "https://e.com/v1"])
    }

    @Test func rangesInOneLineMultiply() {
        #expect(BatchPattern.expand("https://e.com/s[1-2]/e[01-02].mp4") == [
            "https://e.com/s1/e01.mp4", "https://e.com/s1/e02.mp4", "https://e.com/s2/e01.mp4", "https://e.com/s2/e02.mp4",
        ])
    }

    @Test func linesWithoutARangeStayAsTheyAre() {
        #expect(BatchPattern.expand("https://[::1]:8080/a") == ["https://[::1]:8080/a"])
        #expect(BatchPattern.expand("https://e.com/a[x-y]") == ["https://e.com/a[x-y]"])
    }

    @Test func tooManyLinksAreRefused() {
        #expect(BatchPattern.expand("https://e.com/[1-10001]") == nil)
        #expect(BatchPattern.expand("https://e.com/[0-999999999999]") == nil)
        #expect(BatchPattern.expand("https://e.com/[1-200]/[1-200]") == nil)
        #expect(BatchPattern.expand("https://e.com/[1-10000]")?.count == 10_000)
    }

    @Test func aBatchDropsBlankLinesAndRepeats() {
        let text = "https://e.com/a\n\n  https://e.com/[1-2]  \nhttps://e.com/a\nhttps://e.com/1\n"
        #expect(BatchPattern.links(in: text) == ["https://e.com/a", "https://e.com/1", "https://e.com/2"])
        #expect(BatchPattern.links(in: "https://e.com/[1-6000]\nhttps://e.com/x[1-6000]") == nil)
    }
}
