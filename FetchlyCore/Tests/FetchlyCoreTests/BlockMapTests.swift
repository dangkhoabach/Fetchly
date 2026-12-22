import Foundation
import Testing
@testable import FetchlyCore

struct BlockMapTests {
    private let empty = BlockMap.empty, full = BlockMap.full, live = BlockMap.live

    @Test func segmentsFillTheBlocksTheyWrote() {
        // Two halves of 1000 bytes on 10 blocks of 100.
        let segments = [
            Segment(index: 0, start: 0, end: 499, next: 250),
            Segment(index: 1, start: 500, end: 999, next: 700),
        ]
        let map = BlockMap.segments(segments, total: 1000, active: [], count: 10)
        #expect(map.blocks == [full, full, 2, empty, empty, full, full, empty, empty, empty])
    }

    @Test func aConnectionsBlockIsLive() {
        let segments = [
            Segment(index: 0, start: 0, end: 499, next: 250),
            Segment(index: 1, start: 500, end: 999, next: 700),
        ]
        let map = BlockMap.segments(segments, total: 1000, active: [0, 1], count: 10)
        #expect(map.blocks == [full, full, live, empty, empty, full, full, live, empty, empty])
    }

    @Test func aFinishedSegmentIsNotLive() {
        let segments = [Segment(index: 0, start: 0, end: 999, next: 1000)]
        let map = BlockMap.segments(segments, total: 1000, active: [0], count: 4)
        #expect(map.blocks == [full, full, full, full])
    }

    /// Segments that meet inside a block add up to a full one.
    @Test func neighboursShareABlock() {
        let segments = [
            Segment(index: 0, start: 0, end: 149, next: 150), Segment(index: 1, start: 150, end: 299, next: 300),
        ]
        #expect(BlockMap.segments(segments, total: 300, active: [], count: 3).blocks == [full, full, full])
    }

    @Test func fewerBytesThanBlocks() {
        let segments = [Segment(index: 0, start: 0, end: 2, next: 2)]
        let map = BlockMap.segments(segments, total: 3, active: [0], count: 6)
        #expect(map.blocks == [full, full, full, full, live, empty])
    }

    @Test func nothingToDrawWithoutASize() {
        #expect(BlockMap.segments([], total: 0, active: [], count: 8).blocks.isEmpty)
        #expect(BlockMap.pieces([], count: 8).blocks.isEmpty)
        #expect(BlockMap.fraction(0.5, live: true, count: 0).blocks.isEmpty)
    }

    @Test func piecesShowHowMuchOfEachBlockIsIn() {
        let pieces = [true, true, true, false, false, false, false, true]
        #expect(BlockMap.pieces(pieces, count: 4).blocks == [full, 2, empty, 2])
        // Fewer pieces than blocks: each piece covers several.
        #expect(BlockMap.pieces([true, false], count: 4).blocks == [full, full, empty, empty])
    }

    @Test func aPieceGainedSinceTheLastLookIsLive() {
        let before = [true, false, false, false]
        #expect(BlockMap.pieces([true, false, true, false], before: before, count: 4).blocks == [full, empty, live, empty])
        // Another torrent's map, or none yet, says nothing about what is new.
        #expect(BlockMap.pieces([true, false, true, false], before: [], count: 4).blocks == [full, empty, full, empty])
    }

    @Test(arguments: [
        (0.0, false, [0, 0, 0, 0]), (0.5, false, [4, 4, 0, 0]), (0.6, false, [4, 4, 2, 0]),
        (0.6, true, [4, 4, 5, 0]), (1.0, true, [4, 4, 4, 4]), (1.7, false, [4, 4, 4, 4]), (-1, false, [0, 0, 0, 0]),
    ] as [(Double, Bool, [UInt8])])
    func fractionIsOneRun(value: Double, live: Bool, blocks: [UInt8]) {
        #expect(BlockMap.fraction(value, live: live, count: 4).blocks == blocks)
    }
}
