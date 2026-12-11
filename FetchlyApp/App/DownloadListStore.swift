import FetchlyCore
import Foundation
import Observation

/// Every download row, kept current by observing the database rather than
/// reading it on a timer: Queue, Library and the menu bar read from here, so
/// a change shows everywhere the moment it is written.
///
/// It also keeps the Mac from sleeping while something downloads, when the
/// setting allows, since that is the one place that knows.
@Observable
@MainActor
final class DownloadListStore {
    static let shared = DownloadListStore()

    private(set) var all: [Download] = []
    private var observing: Task<Void, Never>?
    private var sleepActivity: (any NSObjectProtocol)?

    private init() {}

    func start() {
        guard observing == nil else { return }
        observing = Task {
            for await list in AppServices.downloadRepo.listUpdates() {
                all = list
                updateSleepActivity()
            }
        }
    }

    /// Running, waiting and paused rows.
    var active: [Download] { all.filter(\.status.isActive) }

    var transferring: [Download] {
        all.filter { $0.status == .downloading || $0.status == .finishing }
    }

    /// Also called when the setting changes.
    func updateSleepActivity() {
        let wanted = AppSettings.preventSleep() && !transferring.isEmpty
        if wanted, sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                reason: "Downloading"
            )
        } else if !wanted, let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }
}
