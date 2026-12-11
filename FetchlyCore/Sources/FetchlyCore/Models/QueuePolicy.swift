import Foundation

/// Why the queue is held: nothing new starts, and what was running waits
/// in the queue, until every reason is gone.
public enum HoldReason: String, Codable, CaseIterable, Sendable, Hashable {
    /// Outside the hours set for downloading.
    case schedule
    /// A network the system marks as expensive, such as a phone's hotspot.
    case expensiveNetwork
    /// Low Data Mode is on for the network in use.
    case lowDataMode
    case lowPowerMode
    /// Running on battery below the level set in Settings.
    case lowBattery
    /// A download folder's disk has less free space than Settings asks for.
    case diskSpace
}

/// Hours in the week: the same span of the day on each chosen weekday. A
/// span that ends before it starts runs past midnight into the next day;
/// one that ends where it starts covers the whole day.
public struct WeeklyWindow: Codable, Sendable, Equatable {
    /// Weekdays as `Calendar` numbers them: 1 is Sunday, 7 is Saturday.
    public var days: Set<Int>
    /// Minutes after midnight.
    public var start: Int
    public var end: Int

    public init(days: Set<Int> = Set(1...7), start: Int, end: Int) {
        self.days = days
        self.start = start
        self.end = end
    }

    public func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard let weekday = parts.weekday else { return false }
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        let yesterday = weekday == 1 ? 7 : weekday - 1
        if start == end { return days.contains(weekday) }
        if start < end { return days.contains(weekday) && minute >= start && minute < end }
        return (days.contains(weekday) && minute >= start) || (days.contains(yesterday) && minute < end)
    }

    /// The first moment after `date` when `contains` changes, within the
    /// next eight days; nil when it never does (every day, all day, or no
    /// day at all).
    public func nextChange(after date: Date, calendar: Calendar = .current) -> Date? {
        let now = contains(date, calendar: calendar)
        let today = calendar.startOfDay(for: date)
        var boundaries: [Date] = []
        for offset in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
            for minute in Set([start, end]) {
                if let moment = calendar.date(byAdding: .minute, value: minute, to: day), moment > date {
                    boundaries.append(moment)
                }
            }
        }
        return boundaries.sorted().first { contains($0, calendar: calendar) != now }
    }
}

/// What to do while a network or power condition holds.
public enum ConditionAction: String, Codable, CaseIterable, Sendable {
    case nothing
    /// Download at the slow speed.
    case slow
    case pause
}

/// The state of the network and the power source, as the app reads it.
public struct DeviceConditions: Sendable, Equatable {
    public var expensiveNetwork = false
    public var lowDataMode = false
    public var lowPowerMode = false
    public var onBattery = false
    /// Percent; nil when there is no battery.
    public var batteryLevel: Int?

    public init(
        expensiveNetwork: Bool = false, lowDataMode: Bool = false, lowPowerMode: Bool = false,
        onBattery: Bool = false, batteryLevel: Int? = nil
    ) {
        self.expensiveNetwork = expensiveNetwork
        self.lowDataMode = lowDataMode
        self.lowPowerMode = lowPowerMode
        self.onBattery = onBattery
        self.batteryLevel = batteryLevel
    }
}

/// One action per condition, each off unless set.
public struct NetworkPolicy: Codable, Sendable, Equatable {
    public var expensiveNetwork: ConditionAction
    public var lowDataMode: ConditionAction
    public var lowPowerMode: ConditionAction
    public var lowBattery: ConditionAction
    /// Percent at or below which `lowBattery` applies, on battery only.
    public var batteryThreshold: Int

    public init(
        expensiveNetwork: ConditionAction = .nothing, lowDataMode: ConditionAction = .nothing,
        lowPowerMode: ConditionAction = .nothing, lowBattery: ConditionAction = .nothing, batteryThreshold: Int = 20
    ) {
        self.expensiveNetwork = expensiveNetwork
        self.lowDataMode = lowDataMode
        self.lowPowerMode = lowPowerMode
        self.lowBattery = lowBattery
        self.batteryThreshold = batteryThreshold
    }

    /// The conditions that hold now, split by what they ask for.
    public func evaluate(_ conditions: DeviceConditions) -> (pause: Set<HoldReason>, slow: Set<HoldReason>) {
        let lowBatteryNow = conditions.onBattery && (conditions.batteryLevel.map { $0 <= batteryThreshold } ?? false)
        let active: [(HoldReason, Bool, ConditionAction)] = [
            (.expensiveNetwork, conditions.expensiveNetwork, expensiveNetwork),
            (.lowDataMode, conditions.lowDataMode, lowDataMode),
            (.lowPowerMode, conditions.lowPowerMode, lowPowerMode),
            (.lowBattery, lowBatteryNow, lowBattery),
        ]
        var pause = Set<HoldReason>()
        var slow = Set<HoldReason>()
        for (reason, holds, action) in active where holds {
            switch action {
            case .nothing: break
            case .slow: slow.insert(reason)
            case .pause: pause.insert(reason)
            }
        }
        return (pause, slow)
    }
}
