import AppKit
import FetchlyCore
import IOKit.ps
import IOKit.pwr_mgt
import Network
import Observation

/// Holds the queue or slows it down as Settings asks: outside the download
/// hours, on an expensive or Low Data network, in Low Power Mode, on a low
/// battery, or when a disk runs short of space. Reads the network, the
/// power source and the clock, and tells the download manager what holds.
@Observable
@MainActor
final class QueuePolicyController {
    static let shared = QueuePolicyController()

    /// What holds the queue now, as the download manager reports it.
    private(set) var holds: Set<HoldReason> = []
    /// When the download hours start again, while the schedule holds.
    private(set) var scheduleOpensAt: Date?
    /// Conditions that ask for the slow speed now.
    private(set) var slowReasons: Set<HoldReason> = []
    private(set) var slowScheduled = false
    private(set) var slowManual = false

    var slowActive: Bool { slowManual || slowScheduled || !slowReasons.isEmpty }

    private var conditions = DeviceConditions()
    private let pathMonitor = NWPathMonitor()
    private var firstPath: CheckedContinuation<Void, Never>?
    private var sawPath = false
    private var timer: Timer?
    private var applying: Task<Void, Never>?
    private var appliedLimit: Int64??
    private var countingDown = false

    private init() {}

    /// Reads the network once before returning, so the downloads restored at
    /// launch already start under the right holds.
    func start() async {
        guard timer == nil else { return }
        pathMonitor.pathUpdateHandler = { path in
            let expensive = path.isExpensive
            let constrained = path.isConstrained
            Task { @MainActor in
                QueuePolicyController.shared.pathChanged(expensive: expensive, constrained: constrained)
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "fetchly.queue-policy"))
        NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { QueuePolicyController.shared.evaluate() }
        }
        // The clock, the battery and the disks have no cheap notification
        // that covers them all; every 15 seconds is soon enough for each.
        let timer = Timer(timeInterval: 15, repeats: true) { _ in
            MainActor.assumeIsolated { QueuePolicyController.shared.evaluate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        if !sawPath {
            await withCheckedContinuation { firstPath = $0 }
        }
        evaluate()
        await applying?.value
    }

    private func pathChanged(expensive: Bool, constrained: Bool) {
        conditions.expensiveNetwork = expensive
        conditions.lowDataMode = constrained
        sawPath = true
        if let firstPath {
            self.firstPath = nil
            firstPath.resume()
        } else {
            evaluate()
        }
    }

    /// Works out the holds and the speed from Settings and the conditions
    /// now; also called when a setting changes.
    func evaluate() {
        let now = Date()
        let schedule = AppSettings.schedule()
        let outsideHours = schedule.enabled && !schedule.window.contains(now)
        scheduleOpensAt = outsideHours ? schedule.window.nextChange(after: now) : nil

        let slow = AppSettings.slowMode()
        slowManual = slow.on
        slowScheduled = slow.scheduled && slow.window.contains(now)

        conditions.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        (conditions.onBattery, conditions.batteryLevel) = Self.battery()
        let result = AppSettings.networkPolicy().evaluate(conditions)
        slowReasons = result.slow

        var wanted = result.pause
        if outsideHours { wanted.insert(.schedule) }
        let normal = AppSettings.speedLimitBytes()
        let limit = slowActive ? min(normal ?? .max, slow.bytesPerSecond) : normal
        let changedLimit = appliedLimit.map { $0 != limit } ?? true
        appliedLimit = .some(limit)
        let minimumFree = AppSettings.minimumFreeBytes()

        let previous = applying
        applying = Task {
            await previous?.value
            let manager = AppServices.downloadManager
            for reason in HoldReason.allCases where reason != .diskSpace {
                await manager.setHold(reason, wanted.contains(reason))
            }
            if changedLimit { await manager.setSpeedLimit(limit) }
            await manager.setMinimumFreeSpace(minimumFree)
        }
    }

    func setSlowManual(_ on: Bool) {
        var slow = AppSettings.slowMode()
        slow.on = on
        AppSettings.setSlowMode(slow)
        evaluate()
    }

    /// From the download manager's events.
    func holdsChanged(_ holds: Set<HoldReason>) {
        let diskNewlyFull = holds.contains(.diskSpace) && !self.holds.contains(.diskSpace)
        self.holds = holds
        if diskNewlyFull, AppSettings.notificationsEnabled() {
            Task {
                await NotificationManager.shared.notify(
                    title: t("notification.diskFull.title"),
                    body: t("notification.diskFull.body", ["size": LimitUnit.gigabytes.label(AppSettings.minimumFreeBytes() ?? 0)]),
                    route: "queue"
                )
            }
        }
    }

    /// The reason in a few words, for the queue and the menu bar.
    func describe(_ reason: HoldReason) -> String {
        switch reason {
        case .schedule:
            guard let scheduleOpensAt else { return t("hold.schedule") }
            let style = Date.FormatStyle(date: .omitted, time: .shortened)
            let time = Calendar.current.isDate(scheduleOpensAt, inSameDayAs: Date())
                ? scheduleOpensAt.formatted(style)
                : scheduleOpensAt.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            return t("hold.scheduleUntil", ["time": time])
        case .expensiveNetwork: return t("hold.expensiveNetwork")
        case .lowDataMode: return t("hold.lowDataMode")
        case .lowPowerMode: return t("hold.lowPowerMode")
        case .lowBattery: return t("hold.lowBattery")
        case .diskSpace: return t("hold.diskSpace")
        }
    }

    /// One line for everything that holds or slows the queue; nil when
    /// nothing does.
    var summary: String? {
        if !holds.isEmpty {
            let reasons = HoldReason.allCases.filter(holds.contains).map(describe)
            return t("hold.summary", ["reasons": reasons.joined(separator: " · ")])
        }
        if slowActive {
            return t("hold.slow", ["speed": LimitUnit.megabytesPerSecond.label(AppSettings.slowMode().bytesPerSecond)])
        }
        return nil
    }

    // MARK: - Power

    private static func battery() -> (onBattery: Bool, level: Int?) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return (false, nil) }
        let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        let onBattery = providing == kIOPSBatteryPowerValue
        let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0
            else { continue }
            return (onBattery, current * 100 / maximum)
        }
        return (onBattery, nil)
    }

    // MARK: - When the queue is done

    /// After a download ends: once nothing is left running or waiting, does
    /// what Settings asks, unless cancelled within 30 seconds.
    func downloadEnded() {
        let action = AppSettings.afterQueue()
        guard action != .nothing, !countingDown else { return }
        let rows = (try? AppServices.downloadRepo.list()) ?? []
        guard !rows.contains(where: { [.queued, .downloading, .finishing].contains($0.status) }) else { return }
        countingDown = true
        // From the run loop, not the main queue: a modal loop inside a main
        // queue block holds every main actor task back, the downloads'
        // events and the reply that lets the app quit among them.
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                let confirmed = Self.countDown(action)
                self.countingDown = false
                guard confirmed else { return }
                switch action {
                case .nothing: break
                case .sleep: Self.sleepNow()
                case .quit: NSApp.terminate(nil)
                }
            }
        }
    }

    /// An alert counting down from 30; true when it ran out or the action
    /// button was pressed, false when cancelled.
    private static func countDown(_ action: AfterQueueAction) -> Bool {
        let alert = NSAlert()
        alert.messageText = t("afterQueue.done.title")
        let key = action == .sleep ? "afterQueue.sleepIn" : "afterQueue.quitIn"
        alert.informativeText = t(key, ["seconds": "30"])
        alert.addButton(withTitle: t("settings.cancel"))
        alert.addButton(withTitle: t(action == .sleep ? "afterQueue.sleepNow" : "afterQueue.quitNow"))
        let remaining = Counter(30)
        let timer = Timer(timeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                remaining.value -= 1
                alert.informativeText = t(key, ["seconds": "\(remaining.value)"])
                if remaining.value <= 0 { NSApp.abortModal() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        timer.invalidate()
        return response != .alertFirstButtonReturn
    }

    @MainActor
    private final class Counter {
        var value: Int
        init(_ value: Int) { self.value = value }
    }

    /// The console user may ask the system to sleep; `pmset` is the way
    /// left if that is refused.
    private static func sleepNow() {
        let port = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
        let result = IOPMSleepSystem(port)
        IOServiceClose(port)
        guard result != kIOReturnSuccess else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["sleepnow"]
        try? process.run()
    }
}
