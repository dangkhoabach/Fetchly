import Foundation

/// The download list in the groups the window shows, each in the order the
/// rows came in; the finished ones by when they finished, the latest first.
public struct TransferGroups: Equatable, Sendable {
    /// Downloading, finishing or paused.
    public var running: [Download] = []
    public var waiting: [Download] = []
    public var seeding: [Download] = []
    /// Failed or canceled.
    public var failed: [Download] = []
    public var finished: [Download] = []

    /// A seeding torrent has finished too: where only finished ones are
    /// asked for, `seedingApart` false keeps it among them.
    public init(_ rows: [Download], seeding ids: Set<Int64>, seedingApart: Bool = true) {
        for row in rows {
            switch row.status {
            case .downloading, .finishing, .paused: running.append(row)
            case .queued: waiting.append(row)
            case .error, .canceled: failed.append(row)
            case .completed:
                if seedingApart, let id = row.id, ids.contains(id) { seeding.append(row) } else { finished.append(row) }
            }
        }
        finished.sort { ($0.completedAt ?? $0.createdAt) > ($1.completedAt ?? $1.createdAt) }
    }

    public var isEmpty: Bool { running.isEmpty && waiting.isEmpty && seeding.isEmpty && failed.isEmpty && finished.isEmpty }

    /// The rows that finished on `day`.
    public func finished(on day: Date, calendar: Calendar = .current) -> [Download] {
        finished.filter { calendar.isDate($0.completedAt ?? $0.createdAt, inSameDayAs: day) }
    }
}

/// Moving the selection with the arrow keys through a list with a grid of
/// `columns` under it.
public enum SelectionMove: Sendable {
    case up, down, left, right

    /// The place to go to from `index`, or nil to stay. The first `list`
    /// places are rows; the other `grid` fill the grid row by row.
    public func from(_ index: Int, list: Int, grid: Int, columns: Int) -> Int? {
        let columns = max(1, columns)
        let count = list + grid
        guard index >= 0, index < count else { return nil }
        let place = index - list
        switch self {
        case .left: return place > 0 ? index - 1 : nil
        case .right: return place >= 0 && index + 1 < count ? index + 1 : nil
        case .up:
            if place < 0 { return index > 0 ? index - 1 : nil }
            if place >= columns { return index - columns }
            return list > 0 ? list - 1 : nil
        case .down:
            if place < 0 { return index + 1 < count ? index + 1 : nil }
            if index + columns < count { return index + columns }
            // From a full row to a shorter last one: its last place.
            return place / columns < (grid - 1) / columns ? count - 1 : nil
        }
    }
}
