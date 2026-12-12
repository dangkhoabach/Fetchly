import Foundation
import Testing
@testable import FetchlyCore

struct IPFilterListTests {
    private func ranges(_ data: Data, size: Int) -> [[UInt8]] {
        stride(from: 0, to: data.count, by: size).map { Array(data[$0..<($0 + size)]) }
    }

    /// Every format block lists come in, comments left out, ipfilter.dat's
    /// allowed levels let through and lines without an address counted.
    @Test func blockListsReadInEveryCommonFormat() {
        let text = """
        # made-up ranges for the test
        // another comment

        001.002.003.004 - 001.002.003.255 , 000 , Some network
        005.006.007.008 - 005.006.007.009 , 200 , Allowed network
        Foo, Inc. - office:10.0.0.0-10.0.0.255
        Example:2001:db8::-2001:db8::ffff
        192.168.0.0/16
        2001:db8:1::/48
        8.8.8.8
        hello
        1.2.3.4-1.2.3
        10.0.0.5-10.0.0.1
        300.1.1.1
        """
        let result = IPFilterList.parse(text)
        #expect(result.skipped == 4)
        #expect(ranges(result.filter.v4, size: 8) == [
            [1, 2, 3, 4, 1, 2, 3, 255],
            [10, 0, 0, 0, 10, 0, 0, 255],
            [192, 168, 0, 0, 192, 168, 255, 255],
            [8, 8, 8, 8, 8, 8, 8, 8],
        ])
        let v6 = ranges(result.filter.v6, size: 32)
        #expect(v6.count == 2)
        #expect(v6[0] == [0x20, 0x01, 0x0d, 0xb8] + Array(repeating: 0, count: 12)
            + [0x20, 0x01, 0x0d, 0xb8] + Array(repeating: 0, count: 10) + [0xff, 0xff])
        #expect(v6[1] == [0x20, 0x01, 0x0d, 0xb8, 0, 1] + Array(repeating: 0, count: 10)
            + [0x20, 0x01, 0x0d, 0xb8, 0, 1] + Array(repeating: 0xff, count: 10))
        #expect(result.filter.rangeCount == 6)
    }

    @Test func anEmptyListRefusesNothing() {
        let result = IPFilterList.parse("# nothing here\n\n")
        #expect(result.filter == .none)
        #expect(result.skipped == 0)
    }
}
