# Fetchly

![A film's link pasted into the Add sheet, then the file downloading on eight connections, its card filling as a grid of blocks](docs/screenshots/add-and-download.webp)

A native macOS download manager: files over HTTP and FTP on several connections at once,
torrents, and video, audio or playlists through [yt-dlp](https://github.com/yt-dlp/yt-dlp).
Every download sits in one list that the sidebar filters by state and by kind. It can also watch
a channel, a playlist or a torrent feed and fetch new items as they appear.

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/downloads-dark.webp"><img src="docs/screenshots/downloads-light.webp" alt="The download list: the total speed on top, then three downloads, each file a grid of blocks that fill as it arrives, and the ones waiting"></picture>

## What it does

- **Quality**: a video offers up to four choices with their size, the largest pictures and the
  sound alone. Up to 1080p that is H.264 when the site has it, merged with AAC sound. Every format
  yt-dlp reports, with frame rate, codec and size, is one click away; a video-only format gets an
  audio track merged in.
- **One list**: downloads in progress, waiting, seeding, finished and failed, filtered from the
  sidebar by state (Downloading, Waiting, Seeding, Finished, Failed) or by kind (video, audio,
  documents, archives, disk images, apps), with a search field. A running download shows its file
  as a grid of blocks, filled from its connections or the pieces of a torrent, with the blocks data
  is arriving in lit up. Several downloads run at once (the limit is a setting), with pause,
  resume, Open, Reveal in Finder and Retry; the ones waiting are put in order by dragging, and
  finished files are tiles that Return opens and Space previews. The list is kept across restarts:
  waiting downloads start by themselves when the app opens again, and a paused or interrupted one
  continues from what it had already fetched. The top of the page shows the speed, the time left, a
  chart of the last minute and the free space; the toolbar has a switch to Download Slowly.
  Optional rate limit and subtitles.
- **Add sheet**: Add Link or ⌘N opens a sheet with three tabs: one link (the quality of a video,
  the files of a torrent, the folder to save in), several links one per line or a playlist that
  expands into its videos for review, and Grab a Site. Links dropped on the window or sent from
  other apps open it too.
- **Recent links**: every link you have fetched, searchable and ready to fetch again.
- **Watch**: a channel or playlist is checked on a schedule and new uploads are downloaded
  automatically. An RSS or Atom feed that lists torrents works the same way: torrents that
  appear in it after you add it download by themselves, filtered by words their titles must or
  must not have.
- **Torrents**: magnet links and .torrent files, with the files to fetch, their priority and an
  in-order mode so a video can play before it is done. The inspector shows the pieces, peers and
  trackers, which can be edited. Finished torrents seed until a ratio or a time limit, 1.0 or an
  hour by default. Torrents can be held to one network interface, such as a VPN's, and wait
  when it is down. Fetchly opens magnet links and .torrent files only after you choose it as
  their app in Settings. File › Create Torrent makes a .torrent file of a file or a folder,
  with trackers, web seeds and a comment, and can seed it at once. Settings can refuse peers
  from a block list (eMule's ipfilter.dat, PeerGuardian text lists or CIDR blocks) and add
  `.fetchlydownload` to files until they are complete.
- **Mirrors and checksums**: a Metalink (`.meta4` or `.metalink`) adds its files with their
  mirrors and hashes; when an address fails, the next mirror goes on from the bytes already
  downloaded. Without a hash of your own, the server's `Repr-Digest` or a `.sha256` file next
  to the download is used, and a file that doesn't match is not kept.
- **FTP and FTPS**: `ftp://` and `ftps://` links download like any file, with pause and resume,
  the speed limits and the same sign-in as web servers (a user name and password in the link,
  else the server's anonymous sign-in, else Fetchly asks).
- **Google Drive and Mega**: a share link downloads the file behind its page, on several
  connections and with pause and resume: a Drive file (large ones without the "can't scan for
  viruses" question), a Google Doc, Sheet or Slides file as its Office file, and a Mega file,
  decrypted as it arrives with the key in its link. A link to a shared folder adds every file
  in it, in the folder's own layout. The file or folder must be shared with everyone who has
  the link; Mega's own limit on free downloads still applies.
- **Grab a site**: Grab a Site, a tab of the Add sheet, reads a page and, as deep as you
  choose, the pages it links to (on the same site unless you say otherwise), then lists the images, documents, audio, video and archives they
  link to. It follows the site's `robots.txt`, waits a moment between pages and reads at most
  200 pages. The files you pick go in a folder named after the site, then the folders of their
  address; files downloaded before are skipped.
- **Browser extension** for Chrome, Edge, Firefox, Brave, Vivaldi and Arc: downloads that start
  in the browser go to Fetchly with the page's sign-in, and the right-click menu sends a link,
  the links of a page or the page's video. Chrome, Brave, Vivaldi and Arc install it from the
  [Chrome Web Store](https://chromewebstore.google.com/detail/dlleneppfgpglhnakgppjhchljnpndie),
  Edge from
  [Microsoft Edge Add-ons](https://microsoftedge.microsoft.com/addons/detail/ckcdgolpmgmjinbhijdailkaafnaflom)
  and Firefox from [Firefox Add-ons](https://addons.mozilla.org/firefox/addon/fetchly/);
  see [how to install it](extension/README.md#install).
- yt-dlp updates itself in the background, independently of the app's own releases. The
  update installs yt-dlp's folder build, which starts in about 0.2 seconds instead of about 5.
- Spotlight finds finished downloads by their title, the site they came from or the file's
  name, and shows them in the download list. Settings › Output turns this off and takes them out of
  Spotlight.
- Notifications, a menu bar panel with the speed, the downloads in progress, each with its row of
  blocks, and a place to drop or paste a link, light and dark appearance, English and Vietnamese.

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/add-dark.webp"><img src="docs/screenshots/add-light.webp" alt="The Add sheet: a video found from its link, with four quality choices and their sizes"></picture>

## Use it responsibly

Fetchly downloads only what yt-dlp can fetch from a public URL. It does not break DRM or
any other copy protection. Download only content you own, content that is licensed for
download, or content you have permission to save, and follow the terms of the site you use.
BitTorrent shares what you download with other people while it runs, and seeding keeps sharing
it afterwards: use torrents only for files you have the right to share, such as free software
and openly licensed media. Private torrents never use DHT, local discovery or peer exchange.
The screenshots show films from the [Blender Foundation](https://studio.blender.org/films/),
released under Creative Commons.

## Requirements

macOS 14 or later.

## Install

Download the latest version from
[apps.dangkhoabach.vn/fetchly](https://apps.dangkhoabach.vn/fetchly).

The app is not signed with an Apple Developer ID, so macOS blocks the first launch. Open it
once from **System Settings → Privacy & Security → Open Anyway**. Updates then arrive through
**Check for Updates…** ([Sparkle](https://sparkle-project.org/), signed with EdDSA).

Fetchly was called MediaCatch up to version 2.2.0, and DKB Downloader up to version 2.1.1. It is
the same app with the same bundle identifier, so an installed copy keeps its library, settings
and updates, and moves itself from `MediaCatch.app` to `Fetchly.app` the first time it opens.

## How it works

- **`FetchlyCore`** (Swift package: Foundation and GRDB): the download engine that runs
  yt-dlp and ffmpeg as child processes and parses their progress, the queue, the library,
  the channel and torrent feed watchers, SQLite storage. It is tested headless.
- **`FetchlyApp`** (SwiftUI and AppKit): the windows, the menu bar, notifications and
  Sparkle.
- **The torrent engine**: [libtorrent](https://libtorrent.org/) 2.1 behind a small C wrapper,
  linked statically, with Boost and OpenSSL. One session runs every torrent; the app's own queue
  decides which ones download. libtorrent runs in an XPC service inside the app
  (`FetchlyTorrentService`, package target `FetchlyTorrent`), so a crash or a hostile peer ends the
  service, not the app: torrents that were downloading stop with an error and continue from their
  saved state when tried again.
- FTP and FTPS go through the libcurl that comes with macOS, behind a small C wrapper
  (`CCurlShim`). FTPS uses TLS 1.2: many servers want the data connection to resume the TLS
  session of the control connection, which the system's TLS library does not do over TLS 1.3.
- yt-dlp, ffmpeg, ffprobe and Deno are bundled in `Contents/Resources/bin`; Deno is the JavaScript
  runtime yt-dlp needs for YouTube, found on the PATH the app sets, so nothing has to be
  installed. See [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for their licenses: yt-dlp is
  public domain (Unlicense), Deno is MIT, ffmpeg is built from source as LGPL only
  (`scripts/build-ffmpeg.sh`; H.264 through the Mac's VideoToolbox) and the notice carries the
  offer of its source. The same notices, with those of the torrent engine, are in the app under
  **About Fetchly → Licenses**.

The first version was built with Tauri and React; it was rewritten in Swift in 2026 and reads
the same database, so the upgrade kept the whole library.

## Build from source

Requirements: Xcode 26 or later.

```zsh
./scripts/fetch-sidecars.sh     # once: downloads yt-dlp and Deno, builds ffmpeg, about five minutes
./scripts/build-libtorrent.sh   # once: builds the torrent engine from pinned sources, about two minutes
open Fetchly.xcodeproj
```

`build-libtorrent.sh` downloads libtorrent, Boost and OpenSSL at the versions pinned in
`scripts/torrent-pins.sh`, checks each by SHA-256, and builds them with the C wrapper in
`FetchlyCore/TorrentShim` into `FetchlyCore/Binaries/CLibtorrentShim.xcframework`, for both chips.
It uses CMake when it is installed and downloads a pinned copy otherwise. Run it again after
changing the pins or the wrapper.

The app target uses automatic signing with no team, so a local build is ad-hoc signed. Run the
`FetchlyApp` scheme.

Tests:

```zsh
cd FetchlyCore && swift test   # RUN_YTDLP_INTEGRATION_TESTS=1 adds tests that run the real yt-dlp over the network
```

Releases are built, signed and published by hand: see [docs/release.md](docs/release.md).

## Forking

Change these before you ship your own build, so it neither replaces itself with the official
release nor shares its data:

- `PRODUCT_BUNDLE_IDENTIFIER` in the Xcode project.
- `SUFeedURL` and `SUPublicEDKey` in `FetchlyApp/Info.plist` (generate your own key with
  Sparkle's `generate_keys`).

## Contributing

Issues are welcome. This is a personal project, so pull requests are read but may not be
merged.

## License

[MIT](LICENSE) for the source code. The bundled yt-dlp, ffmpeg and Deno keep their own licenses
(see [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)). The Fetchly name, app icon and logo
are not covered by the license; use your own for a fork.
