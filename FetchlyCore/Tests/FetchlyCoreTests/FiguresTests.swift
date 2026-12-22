import Testing
@testable import FetchlyCore

struct FiguresTests {
    @Test(arguments: [
        (0, "0 B"), (512, "512 B"), (62_400, "62 KB"), (999_700, "1.0 MB"), (8_100_000, "8.1 MB"), (412_000_000, "412 MB"),
        (999_900_000, "1.00 GB"), (1_090_000_000, "1.09 GB"), (18_240_000_000, "18.2 GB"), (182_300_000_000, "182 GB"),
        (2_000_000_000_000, "2.00 TB"), (-5, "0 B"),
    ] as [(Double, String)])
    func sizes(bytes: Double, text: String) {
        #expect(Figures.size(bytes) == text)
    }

    @Test(arguments: [
        (0, "0 B/s"), (310_000, "310 KB/s"), (999_800, "1.0 MB/s"), (8_400_000, "8.4 MB/s"), (21_640_000, "21.6 MB/s"),
        (112_400_000, "112 MB/s"),
    ] as [(Double, String)])
    func speeds(bytes: Double, text: String) {
        #expect(Figures.speed(bytes) == text)
    }

    @Test(arguments: [
        ("4.00MiB/s", 4_194_304), (" 512.0KiB/s", 524_288), ("12B/s", 12), ("1.5MB/s", 1_500_000), ("Unknown B/s", nil), ("", nil),
    ] as [(String, Double?)])
    func speedTextIsReadBack(text: String, bytes: Double?) {
        #expect(DownloadProgress(percent: "", speed: text, eta: "").bytesPerSecond == bytes)
    }

    @Test(arguments: [("01:05", 65), ("2:10:00", 7800), ("Unknown", nil), ("", nil), ("--:--", nil)] as [(String, Int?)])
    func timeLeftIsReadBack(text: String, seconds: Int?) {
        #expect(DownloadProgress(percent: "", speed: "", eta: text).secondsLeft == seconds)
    }

    @Test func axisValuesAreRoundInDecimalUnits() {
        #expect(Figures.ticks(upTo: 0, count: 2) == [0, 1000])
        #expect(Figures.ticks(upTo: 21_600_000, count: 2) == [0, 20_000_000, 40_000_000])
        #expect(Figures.ticks(upTo: 1_000_000, count: 4) == [0, 500_000, 1_000_000])
        #expect(Figures.ticks(upTo: 1, count: 4) == [0, 1])
        #expect([0, 2_500_000, 8_000_000_000].map(Figures.tick) == ["0 B", "2.5 MB", "8 GB"])
    }
}
