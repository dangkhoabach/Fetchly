import Foundation

/// Decides which waiting downloads start next. A pure function of the queue
/// and what is already running, so the ordering rules are tested without
/// spawning anything; `DownloadManager` reads the queue from the database
/// and acts on the answer.
public enum QueueCoordinator {
    /// A row waiting in the queue.
    public struct Candidate: Sendable, Equatable {
        public var id: Int64
        public var kind: DownloadKind
        /// Higher runs first.
        public var priority: Int
        /// Lower runs first among equal priorities; new rows go to the end.
        public var position: Int64

        public init(id: Int64, kind: DownloadKind, priority: Int = 0, position: Int64) {
            self.id = id
            self.kind = kind
            self.priority = priority
            self.position = position
        }
    }

    public struct Limits: Sendable, Equatable {
        /// Downloads running at once, all kinds together.
        public var global: Int
        /// An optional lower cap for one kind.
        public var perKind: [DownloadKind: Int]

        public init(global: Int, perKind: [DownloadKind: Int] = [:]) {
            self.global = max(1, global)
            self.perKind = perKind
        }
    }

    /// The ids to start now, in the order to start them. A candidate whose
    /// kind is at its own cap is skipped, not waited on, so a later one of
    /// another kind can still use the free slot.
    public static func admissions(
        candidates: [Candidate], running: [DownloadKind: Int], limits: Limits
    ) -> [Int64] {
        var total = running.values.reduce(0, +)
        var runningByKind = running
        var admitted: [Int64] = []
        let ordered = candidates.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            if lhs.position != rhs.position { return lhs.position < rhs.position }
            return lhs.id < rhs.id
        }
        for candidate in ordered {
            guard total < limits.global else { break }
            if let cap = limits.perKind[candidate.kind], runningByKind[candidate.kind, default: 0] >= cap {
                continue
            }
            admitted.append(candidate.id)
            total += 1
            runningByKind[candidate.kind, default: 0] += 1
        }
        return admitted
    }
}
