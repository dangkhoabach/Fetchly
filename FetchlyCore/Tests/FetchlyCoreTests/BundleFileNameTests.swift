import Foundation
import Testing
@testable import FetchlyCore

struct BundleFileNameTests {
    @Test func everyOldNameMovesToFetchlyInTheSameFolder() {
        for old in ["MediaCatch.app", "DKB Downloader.app"] {
            let bundle = URL(fileURLWithPath: "/Applications/Tools/\(old)", isDirectory: true)
            #expect(BundleFileName.target(forBundleAt: bundle)?.path == "/Applications/Tools/Fetchly.app")
        }
    }

    @Test func otherNamesStayWhereTheyAre() {
        for name in ["Fetchly.app", "Fetchly 2.app", "DKB Downloader 2.app", "mediacatch.app", "MediaCatch"] {
            #expect(BundleFileName.target(forBundleAt: URL(fileURLWithPath: "/Applications/\(name)")) == nil)
        }
    }
}
