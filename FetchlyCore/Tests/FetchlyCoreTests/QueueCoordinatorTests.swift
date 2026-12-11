import Testing
@testable import FetchlyCore

struct QueueCoordinatorTests {
    private typealias Candidate = QueueCoordinator.Candidate

    @Test func admitsInQueueOrderUpToTheGlobalLimit() {
        let candidates = [
            Candidate(id: 3, kind: .media, position: 3),
            Candidate(id: 1, kind: .media, position: 1),
            Candidate(id: 2, kind: .media, position: 2),
        ]
        let admitted = QueueCoordinator.admissions(candidates: candidates, running: [:], limits: .init(global: 2))
        #expect(admitted == [1, 2])
    }

    @Test func countsWhatIsAlreadyRunning() {
        let candidates = [Candidate(id: 5, kind: .media, position: 5), Candidate(id: 6, kind: .media, position: 6)]
        #expect(QueueCoordinator.admissions(candidates: candidates, running: [.media: 3], limits: .init(global: 3)).isEmpty)
        #expect(QueueCoordinator.admissions(candidates: candidates, running: [.http: 2], limits: .init(global: 3)) == [5])
    }

    @Test func higherPriorityGoesFirstThenPositionThenId() {
        let candidates = [
            Candidate(id: 1, kind: .media, priority: 0, position: 1),
            Candidate(id: 9, kind: .media, priority: 1, position: 9),
            Candidate(id: 4, kind: .media, priority: 0, position: 2),
            Candidate(id: 3, kind: .media, priority: 0, position: 2),
        ]
        let admitted = QueueCoordinator.admissions(candidates: candidates, running: [:], limits: .init(global: 10))
        #expect(admitted == [9, 1, 3, 4])
    }

    /// A kind at its own cap must not hold up a different kind behind it.
    @Test func aKindAtItsCapIsSkippedNotWaitedOn() {
        let candidates = [
            Candidate(id: 1, kind: .torrent, position: 1),
            Candidate(id: 2, kind: .torrent, position: 2),
            Candidate(id: 3, kind: .http, position: 3),
        ]
        let admitted = QueueCoordinator.admissions(
            candidates: candidates, running: [.torrent: 1], limits: .init(global: 5, perKind: [.torrent: 2])
        )
        #expect(admitted == [1, 3])
    }

    @Test func aLimitBelowOneStillRunsOne() {
        let candidates = [Candidate(id: 1, kind: .media, position: 1), Candidate(id: 2, kind: .media, position: 2)]
        #expect(QueueCoordinator.admissions(candidates: candidates, running: [:], limits: .init(global: 0)) == [1])
    }
}
