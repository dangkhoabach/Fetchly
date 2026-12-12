import FetchlyCore

/// Starts everything that has to run for the lifetime of the app and wires
/// notification routing — the composition-root work that waited
/// for real destinations (Queue/Library) to exist. Called once
/// from `AppDelegate.applicationDidFinishLaunching`.
enum BackgroundServices {
    @MainActor
    static func start() {
        DownloadEventCenter.shared.start()
        DownloadListStore.shared.start()
        LibrarySpotlight.start()
        // Downloads still waiting when the app last quit start again, under
        // the speed limit and the holds from the start.
        Task {
            await QueuePolicyController.shared.start()
            // Before any torrent starts, so none meets a peer it shouldn't.
            await TorrentIPFilterLoader.shared.load()
            await AppServices.downloadManager.restore()
        }

        Task { await AppServices.channelWatcher.start() }
        Task {
            for await event in AppServices.channelWatcher.events {
                switch event {
                case .newVideoDownloading(let channelTitle, let videoTitle, _):
                    guard AppSettings.notificationsEnabled() else { continue }
                    await NotificationManager.shared.notify(
                        title: t("notification.watchedNewVideo.title", ["channel": channelTitle]),
                        body: videoTitle, route: "queue"
                    )
                }
            }
        }

        Task { await AppServices.torrentFeedWatcher.start() }
        Task {
            for await event in AppServices.torrentFeedWatcher.events {
                switch event {
                case .newTorrent(let feedTitle, let title, _):
                    guard AppSettings.notificationsEnabled() else { continue }
                    await NotificationManager.shared.notify(
                        title: t("notification.feedNewTorrent.title", ["feed": feedTitle]), body: title, route: "queue"
                    )
                }
            }
        }

        NotificationManager.shared.onRouteSelected = { route in
            switch route {
            case "queue": AppNavigationState.shared.selectedSection = .transfers(.all)
            case "library": AppNavigationState.shared.selectedSection = .transfers(.finished)
            default: break
            }
        }

        // Checks for a newer yt-dlp release once per launch, independent of
        // this app's own release cycle — mirrors `ytdlp.rs::update_ytdlp`'s
        // call site in `App.tsx::YtdlpUpdateChecker`.
        Task {
            guard let newVersion = try? await AppServices.ytdlpUpdater.updateIfNeeded(),
                  AppSettings.notificationsEnabled() else { return }
            await NotificationManager.shared.notify(
                title: t("notification.ytdlpUpdated.title"),
                body: t("notification.ytdlpUpdated.body", ["version": newVersion]),
                route: nil
            )
        }
    }
}
