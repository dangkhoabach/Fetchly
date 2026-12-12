import Foundation
import Testing
@testable import FetchlyCore

/// Pages served from memory, by address.
private struct FakeSite: PageFetching {
    var pages: [String: (type: String, body: String)]

    func fetch(_ url: URL, userAgent: String, limit: Int) async -> (finalURL: URL, contentType: String?, body: Data?)? {
        guard let page = pages[url.absoluteString] else { return nil }
        let text = page.type.hasPrefix("text/")
        return (url, page.type, text ? Data(page.body.utf8) : nil)
    }
}

struct SiteGrabberTests {
    private let base = URL(string: "https://example.com/docs/")!

    @Test func linksComeFromTheAttributesThatPointSomewhere() {
        let found = HTMLLinks.extract(from: """
            <html><head><base href="https://example.com/root/">
            <link rel="stylesheet" href="style.css"><link rel="canonical" href="/x"><link rel="next" href="page2">
            </head><body>
            <a href="guide.html#part">Guide</a> <A HREF='/files/a.pdf'>A</A> <a href=b.zip>B</a>
            <a href="mailto:x@example.com">m</a> <a href="javascript:void(0)">j</a> <a href="#top">t</a>
            <img src="img/1.png" srcset="img/1@2x.png 2x, img/1@3x.png 3x" alt="">
            <a href="list?a=1&amp;b=2">list</a> <video poster="p.jpg"><source src="v.mp4"></video>
            <iframe src="https://other.example.org/embed"></iframe>
            </body></html>
            """, base: base)
        #expect(found.pages.map(\.absoluteString) == [
            "https://example.com/root/page2", "https://example.com/root/guide.html", "https://example.com/files/a.pdf",
            "https://example.com/root/b.zip", "https://example.com/root/list?a=1&b=2", "https://other.example.org/embed",
        ])
        #expect(found.resources.map(\.absoluteString) == [
            "https://example.com/root/style.css", "https://example.com/root/img/1.png", "https://example.com/root/img/1@2x.png",
            "https://example.com/root/img/1@3x.png", "https://example.com/root/p.jpg", "https://example.com/root/v.mp4",
        ])
    }

    @Test func robotsRulesFollowTheStandard() {
        let rules = RobotsRules.parse("""
            User-agent: SomeBot
            Disallow: /

            User-agent: *
            Disallow: /private/
            Disallow: /*.cgi$
            Allow: /private/open/
            """)
        #expect(rules.allows("/docs/a.html"))
        #expect(!rules.allows("/private/x"))
        #expect(rules.allows("/private/open/y"))
        #expect(!rules.allows("/bin/run.cgi"))
        #expect(rules.allows("/bin/run.cgi?x"))
        let own = RobotsRules.parse("User-agent: *\nDisallow: /\n\nUser-agent: Fetchly\nDisallow: /tmp\n")
        #expect(own.allows("/docs"))
        #expect(!own.allows("/tmp/x"))
        #expect(RobotsRules.parse("").allows("/anything"))
    }

    @Test func filesGoUnderTheSitesFolderWithSafeNames() {
        let page = SiteGrabber.file(URL(string: "https://www.example.com/a/b/")!, page: true)
        #expect((page.folder, page.name, page.kind) == ("www.example.com/a/b", "index.html", .pages))
        let query = SiteGrabber.file(URL(string: "https://example.com/list.php?id=2")!, page: true)
        #expect(query.name == "list_id=2.php.html")
        let file = SiteGrabber.file(URL(string: "https://example.com/../x/%2E%2E/report.PDF")!, page: false)
        #expect(!file.folder.contains(".."))
        #expect(file.name == "report.PDF")
        #expect(file.kind == .documents)
        #expect(SiteGrabber.file(URL(string: "https://example.com/app.js")!, page: false).kind == .other)
    }

    private var site: FakeSite {
        FakeSite(pages: [
            "https://example.com/robots.txt": ("text/plain", "User-agent: *\nDisallow: /secret/\n"),
            "https://example.com/": ("text/html", """
                <a href="/one.html">1</a> <a href="/secret/s.html">s</a> <a href="https://elsewhere.org/p.html">x</a>
                <a href="/files/top.zip">z</a> <img src="https://cdn.example.net/logo.png"> <a href="/download">d</a>
                """),
            "https://example.com/one.html": ("text/html", #"<a href="/two.html">2</a> <a href="/files/one.pdf">p</a>"#),
            "https://example.com/two.html": ("text/html", #"<img src="/img/deep.jpg">"#),
            "https://example.com/secret/s.html": ("text/html", #"<a href="/files/secret.pdf">p</a>"#),
            "https://elsewhere.org/p.html": ("text/html", #"<a href="/files/far.pdf">p</a>"#),
            "https://example.com/download": ("application/octet-stream", ""),
        ])
    }

    @Test func depthDecidesHowFarPagesAreFollowed() async {
        let grabber = SiteGrabber(fetcher: site)
        let options = { (depth: Int) in SiteGrabOptions(depth: depth, userAgent: "Fetchly/test", pause: .zero) }

        let top = await grabber.scan(URL(string: "https://example.com")!, options: options(0))
        #expect(top.map(\.url.absoluteString) == [
            "https://example.com/", "https://cdn.example.net/logo.png", "https://example.com/files/top.zip",
        ])

        let one = await grabber.scan(URL(string: "https://example.com/")!, options: options(1)).map(\.url.absoluteString)
        #expect(one.contains("https://example.com/files/one.pdf"))
        #expect(one.contains("https://example.com/download"), "a page-like address that is a file")
        #expect(!one.contains("https://example.com/img/deep.jpg"))
        #expect(!one.contains("https://example.com/files/secret.pdf"), "robots.txt keeps it out")
        #expect(!one.contains("https://elsewhere.org/files/far.pdf"), "another site's pages aren't read")

        let two = await grabber.scan(URL(string: "https://example.com/")!, options: options(2)).map(\.url.absoluteString)
        #expect(two.contains("https://example.com/img/deep.jpg"))

        var wide = options(1)
        wide.sameSite = false
        #expect(await grabber.scan(URL(string: "https://example.com/")!, options: wide).contains {
            $0.url.absoluteString == "https://elsewhere.org/files/far.pdf"
        })

        var few = options(2)
        few.maxPages = 1
        #expect(await grabber.scan(URL(string: "https://example.com/")!, options: few).filter { $0.kind == .pages }.count == 1)
    }
}
