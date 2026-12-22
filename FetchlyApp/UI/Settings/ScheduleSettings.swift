import FetchlyCore
import ServiceManagement
import SwiftUI

/// Download hours and the slow speed.
struct ScheduleSection: View {
    @State private var schedule = AppSettings.schedule()
    @State private var slow = AppSettings.slowMode()

    var body: some View {
        Section {
            Toggle(t("settings.schedule.enabled"), isOn: $schedule.enabled)
            if schedule.enabled {
                WeeklyWindowEditor(window: $schedule.window)
            }
            Text(t("settings.schedule.hint")).font(.caption).foregroundStyle(Theme.tertiary)

            LimitPicker(t("settings.slow.speed"), .megabytesPerSecond, [1, 2, 5, 10, 20], selection: Binding(
                get: { slow.bytesPerSecond },
                set: { if let speed = $0 { slow.bytesPerSecond = speed } }
            ))
            Toggle(t("settings.slow.on"), isOn: $slow.on)
            Toggle(t("settings.slow.scheduled"), isOn: $slow.scheduled)
            if slow.scheduled {
                WeeklyWindowEditor(window: $slow.window)
            }
            Text(t("settings.slow.hint")).font(.caption).foregroundStyle(Theme.tertiary)
        } header: {
            Text(t("settings.section.schedule"))
        }
        .onChange(of: schedule) { _, value in
            AppSettings.setSchedule(value)
            QueuePolicyController.shared.evaluate()
        }
        .onChange(of: slow) { _, value in
            AppSettings.setSlowMode(value)
            QueuePolicyController.shared.evaluate()
        }
        // The menu bar can switch the slow speed on and off too.
        .onChange(of: QueuePolicyController.shared.slowManual) { _, value in
            if slow.on != value { slow.on = value }
        }
    }
}

/// Network and power conditions, the disk, the end of the queue, login.
struct ConditionsSection: View {
    @State private var policy = AppSettings.networkPolicy()
    @State private var minimumFree = AppSettings.minimumFreeBytes()
    @AppStorage("dkb-downloader:afterQueue") private var afterQueue = AfterQueueAction.nothing.rawValue
    @State private var loginStatus = LoginItem.status
    @State private var loginError: String?

    var body: some View {
        Section {
            conditionPicker(t("settings.condition.expensiveNetwork"), $policy.expensiveNetwork)
            conditionPicker(t("settings.condition.lowDataMode"), $policy.lowDataMode)
            conditionPicker(t("settings.condition.lowPowerMode"), $policy.lowPowerMode)
            conditionPicker(t("settings.condition.lowBattery"), $policy.lowBattery)
            if policy.lowBattery != .nothing {
                RowPicker(t("settings.condition.batteryThreshold"), selection: $policy.batteryThreshold) {
                    ForEach([10, 20, 30, 50], id: \.self) { Text("\($0)%").tag($0) }
                }
            }
            Text(t("settings.condition.hint")).font(.caption).foregroundStyle(Theme.tertiary)

            LimitPicker(
                t("settings.minimumFree"), .gigabytes, [1, 2, 5, 10, 20], none: t("settings.minimumFree.off"), selection: $minimumFree
            )
            Text(t("settings.minimumFree.hint")).font(.caption).foregroundStyle(Theme.tertiary)

            RowPicker(t("settings.afterQueue"), selection: $afterQueue) {
                Text(t("settings.afterQueue.nothing")).tag(AfterQueueAction.nothing.rawValue)
                Text(t("settings.afterQueue.sleep")).tag(AfterQueueAction.sleep.rawValue)
                Text(t("settings.afterQueue.quit")).tag(AfterQueueAction.quit.rawValue)
            }
            Text(t("settings.afterQueue.hint")).font(.caption).foregroundStyle(Theme.tertiary)

            Toggle(t("settings.openAtLogin"), isOn: Binding(
                get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                set: { setOpenAtLogin($0) }
            ))
            if loginStatus == .requiresApproval {
                HStack {
                    Text(t("settings.openAtLogin.approve")).font(.caption).foregroundStyle(Theme.tertiary)
                    Spacer()
                    Button(t("settings.openAtLogin.openSettings")) { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            if let loginError {
                Text(loginError).font(.caption).foregroundStyle(Theme.bad)
            }
            Text(t("settings.openAtLogin.hint")).font(.caption).foregroundStyle(Theme.tertiary)
        } header: {
            Text(t("settings.section.conditions"))
        }
        .onChange(of: policy) { _, value in
            AppSettings.setNetworkPolicy(value)
            QueuePolicyController.shared.evaluate()
        }
        .onChange(of: minimumFree) { _, value in
            AppSettings.setMinimumFreeBytes(value)
            QueuePolicyController.shared.evaluate()
        }
        .onAppear { loginStatus = LoginItem.status }
    }

    private func conditionPicker(_ title: String, _ selection: Binding<ConditionAction>) -> some View {
        RowPicker(title, selection: selection) {
            Text(t("settings.condition.nothing")).tag(ConditionAction.nothing)
            Text(t("settings.condition.slow")).tag(ConditionAction.slow)
            Text(t("settings.condition.pause")).tag(ConditionAction.pause)
        }
    }

    private func setOpenAtLogin(_ on: Bool) {
        do {
            try LoginItem.set(on)
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        loginStatus = LoginItem.status
    }
}

/// A menu of round limits, and the one it opened with when that isn't one.
struct LimitPicker: View {
    let title: String
    let unit: LimitUnit
    let counts: [Int]
    /// The name of the choice without a limit, where there is one.
    let none: String?
    @Binding var selection: Int64?
    @State private var saved: Int64?

    init(_ title: String, _ unit: LimitUnit, _ counts: [Int], none: String? = nil, selection: Binding<Int64?>) {
        self.title = title
        self.unit = unit
        self.counts = counts
        self.none = none
        _selection = selection
        _saved = State(initialValue: selection.wrappedValue)
    }

    var body: some View {
        RowPicker(title, selection: $selection) {
            if let none { Text(none).tag(Int64?.none) }
            ForEach(unit.choices(counts, saved: saved), id: \.self) { Text(unit.label($0)).tag(Int64?.some($0)) }
        }
    }
}

/// Days of the week and a span of the day.
private struct WeeklyWindowEditor: View {
    @Binding var window: WeeklyWindow

    /// Monday first, as the week is read in Vietnam and most of Europe.
    private static let order = [2, 3, 4, 5, 6, 7, 1]

    var body: some View {
        LabeledContent(t("settings.schedule.days")) {
            HStack(spacing: 4) {
                ForEach(Self.order, id: \.self) { day in
                    Toggle(t("weekday.short.\(day)"), isOn: Binding(
                        get: { window.days.contains(day) },
                        set: { on in
                            if on { window.days.insert(day) } else { window.days.remove(day) }
                        }
                    ))
                    .toggleStyle(.button)
                    .accessibilityLabel(t("weekday.\(day)"))
                }
            }
        }
        time(t("settings.schedule.from"), \.start)
        time(t("settings.schedule.to"), \.end)
        if window.end <= window.start, window.end != window.start {
            Text(t("settings.schedule.overnight")).font(.caption).foregroundStyle(Theme.tertiary)
        }
    }

    private func time(_ title: String, _ keyPath: WritableKeyPath<WeeklyWindow, Int>) -> some View {
        LabeledContent(title) {
            DatePicker(title, selection: minutes(keyPath), displayedComponents: .hourAndMinute).labelsHidden()
        }
    }

    /// A time of day as minutes after midnight.
    private func minutes(_ keyPath: WritableKeyPath<WeeklyWindow, Int>) -> Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(byAdding: .minute, value: window[keyPath: keyPath], to: Calendar.current.startOfDay(for: Date()))
                    ?? Date()
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                window[keyPath: keyPath] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            }
        )
    }
}
