import FetchlyTorrent

// libtorrent runs here, apart from the app: a crash or a hostile peer ends
// this service, and the app opens a new session when it needs one.
TorrentService.run()
