# Releasing Fetchly (native, macOS)

This is the release process for the Swift app. Cutover is complete:
the old Tauri tree (`src/`, `src-tauri/`, `release/README.md`'s
admin-panel/per-machine/Windows process) has been removed, and the Swift
project itself was later flattened out of a `native/` wrapper folder to the
repo root (that folder existed only to sit alongside the Tauri tree during
the port). This is now the only release process for this app.

Everything runs locally on this Mac — no CI, no GitHub Actions secrets.
Same manual-publish model the old Tauri app used (build + sign locally,
then upload by hand to admin.dangkhoabach.vn): only the build tooling
changed (`xcodebuild`/`codesign`/Sparkle instead of `cargo tauri build`/
`tauri-plugin-updater`'s minisign).

No Apple Developer Program membership (the $99/year one) exists for this
project, same as the old Tauri build — so there's no Developer ID signing
and no notarization here. Builds are **ad-hoc signed** instead (free,
built into Xcode/`codesign`), which means end users have to allow the first launch in System
Settings → Privacy & Security → Open Anyway (on macOS 15 and later
right-click → Open no longer gets past Gatekeeper's "unidentified
developer" warning). If a paid
membership is ever added later, `scripts/release.sh` would need a real
Developer ID identity + `xcrun notarytool` step added back in.

## One-time setup

1. **Sparkle EdDSA keypair** — already generated, under the `dkb-downloader`
   Keychain account (kept distinct from SignalBar's, which uses the
   default account); `SUPublicEDKey` in `FetchlyApp/Info.plist` is already the real
   public key. Nothing to do here unless that key is ever rotated - if it
   ever needs regenerating, the exact command is:
   ```bash
   .sparkle-tools/bin/generate_keys --account dkb-downloader
   ```
   The `--account dkb-downloader` flag is **required** — omitting it falls
   back to the Keychain's default `ed25519` account, which is already
   occupied by SignalBar's key (Sparkle's own docs: "you only need one
   signing key, no matter how many apps you embed Sparkle in" — true in
   general, but this repo deliberately keeps a separate key per app for
   isolation).
2. **`create-dmg`** — styles the installer DMG's Finder window (icon layout,
   Applications drop link) instead of a bare `hdiutil` copy:
   ```bash
   brew install create-dmg
   ```
   No custom background image — a dark particle-network image was tried
   (`scripts/generate-dmg-background.py`) but Finder always draws icon name
   labels in black with no way to override that, so "Fetchly"/
   "Applications" were essentially unreadable against it. Back to Finder's
   plain default background, where the labels are legible.

`Info.plist` deliberately does not set `SUEnableAutomaticChecks` (same as
SignalBar): leaving it out lets Sparkle show its own first-launch "check
automatically?" prompt and store the answer, which Settings › Updates then
reads and writes. Hardcoding it to `true` would skip that prompt and phone
home daily without asking. `AppDelegate` touches `AppUpdater.shared` at
launch so the scheduled check actually starts — the controller is lazy.

## Cutting a release

```bash
./scripts/release.sh
```

Fetches sidecar binaries if missing. Prompts for the version (e.g. `2.0.1`;
Enter keeps the current one), writes that exact string into both
`CFBundleShortVersionString` and `CFBundleVersion` in
`FetchlyApp/Info.plist`, then runs: `swift test` →
ad-hoc-signed Release build (in a temporary
DerivedData, removed afterwards) → verify (signature, universal
arm64+x86_64) → one copy per chip (`ditto --arch`; `yt-dlp` and `ffmpeg`
are kept as fetched) → a DMG and Sparkle signature for each (under the
`dkb-downloader` account). Output lands in `release-output/<version>/`
(gitignored): a `.dmg` and its `.sig` per chip (`-AppleSilicon`, `-Intel`) (the raw EdDSA signature, ready to paste as-is), plus each DMG's
SHA-256 printed for comparing after upload.

The version must be `MAJOR.MINOR.PATCH` and not lower than the current one
(Sparkle would never offer a lower one). If anything fails after the
version was written, `Info.plist` is restored, so a failed run never
leaves a version behind that was never released.

Both version fields are always set identically — an earlier version of
this script split the input into a 2-component marketing version plus a
separate build number (`2.0.1` → version `2.0`, build `1`), which meant a
second release sharing the same `MAJOR.MINOR` reused the exact same
`CFBundleVersion` as the first, so Sparkle could never tell the two apart
and kept reporting an update as available even once the user was already
on the latest DMG.

## Build settings worth knowing

Set on the project/target in `Fetchly.xcodeproj` (open it in Xcode to change):

- **Sparkle is pinned to an exact version** (`2.9.6`, not a `from:` range) in the package
  reference. `release.sh` runs `swift test` inside `FetchlyCore` before building, which
  rewrites `FetchlyCore/Package.resolved` with only the Core package's own pins; the
  app build then re-resolves Sparkle against the project's requirement, so a range would
  quietly ship whatever 2.x was newest that day — an unreviewed update to the one component
  that installs code on users' machines. Bump it deliberately. (`SPARKLE_VERSION` in
  `release.sh` is the separate CLI-tools download used for signing; the two don't have to
  match — the EdDSA format is stable across 2.x.)
- `ENABLE_HARDENED_RUNTIME = NO` for local/ad-hoc builds: ad-hoc signing has no Team ID, and
  Hardened Runtime's Library Validation rejects loading any embedded framework
  (Sparkle.framework) whose Team ID doesn't match the host's — which ad-hoc-signed frameworks
  never satisfy. Confirmed 2026-09-02: enabling it aborted every launch with a DYLD "Library
  not loaded: Sparkle… different Team IDs" before any app code ran. Flip it only once builds
  are signed with a real Developer ID.
- `SUPublicEDKey` in `Info.plist` is the public half of the EdDSA keypair generated once with
  `generate_keys --account dkb-downloader` (see One-time setup); there is no CI secret for
  the private key, releases are signed locally.

## Uploading a release

Not automated — go to **admin.dangkhoabach.vn → Apps** and use "Publish new
app" (first release — slug `fetchly`) or "Republish" (subsequent
releases), ticking macOS (Apple Silicon) and macOS (Intel), then uploading:

| Platform | Installer file | Sparkle signature (.sig) |
|---|---|---|
| macOS (Apple Silicon) | `Fetchly-<version>-AppleSilicon.dmg` | `Fetchly-<version>-AppleSilicon.dmg.sig` |
| macOS (Intel) | `Fetchly-<version>-Intel.dmg` | `Fetchly-<version>-Intel.dmg.sig` |

Leave "Updater bundle"/"Signature (.sig)" (the Tauri-format fields) empty —
this app never shipped a Tauri auto-updater. The admin panel writes
`updates.dangkhoabach.vn/fetchly/appcast.xml` from the Sparkle
fields, which `SUFeedURL` in `Info.plist` points at.

## Tag and GitHub release

Once the DMG is on the admin panel, tag the commit that set the version (never a later
commit) and publish a GitHub release from that tag:

```bash
git tag v<version> <commit>
git push origin v<version>
```

On github.com/dangkhoabach/Fetchly/releases/new pick that tag, title it
`Fetchly <version>` and write the English release notes, then an Install paragraph
(**Open Anyway** on first launch and **Check for Updates…** for an installed copy) and each
DMG's SHA-256. Attach the same two DMGs (`Fetchly-<version>-AppleSilicon.dmg`, `Fetchly-<version>-Intel.dmg`) that went to the admin panel, not
a rebuild, and check that the SHA-256 GitHub shows for each asset matches. Older versions get
no GitHub release. Sparkle keeps reading the appcast on `updates.dangkhoabach.vn`; the
GitHub release is for people who find the app through the repository.

Attach the browser extension too. `scripts/package-extension.sh` builds it from a clean
install (tests and type check first) and writes `release-output/extension/Fetchly-Extension-Chromium.zip`;
upload it under exactly that name, since `extension/README.md` and the website link to
`releases/latest/download/Fetchly-Extension-Chromium.zip`, and add its SHA-256 to the notes. The
same source always gives the same zip, so a release without extension changes gets an identical file.

The extension's store versions come from the same script. The Chrome Web Store and Microsoft
Edge Add-ons take `Fetchly-Extension-Store.zip` (no `key`: each store gives the extension its own
id, which the app must allow in `NativeHostManifests.chromiumExtensionIDs`). This build offers
nothing on YouTube, to keep clear of the Chrome Web Store's rule against downloading copyrighted
media. Firefox Add-ons takes `Fetchly-Extension-Firefox.zip` with `Fetchly-Extension-Source.zip`
as its source code, since the scripts are compiled from TypeScript: reviewers rebuild it with
`npm ci && npm run build` and get the same `dist/firefox`. A new extension version goes to each
store as an update of the same listing, with the version in `extension/package.json` raised.

## Sidecar binaries (yt-dlp, ffmpeg, Deno)

The "Bundle yt-dlp/ffmpeg sidecar binaries" build phase on the app target
copies `vendor/binaries/yt-dlp-aarch64-apple-darwin`, `ffmpeg`, `ffprobe` and `deno`
into `Contents/Resources/bin/` at build time. `scripts/release.sh` runs
`scripts/fetch-sidecars.sh` automatically if any of them is missing — ffmpeg
and Deno have no self-update path, so a release built without them ships
without a working ffmpeg or YouTube support (yt-dlp self-updates on first
launch via `YtdlpUpdater`, so it's less critical there).

- yt-dlp is checked against the `SHA2-256SUMS` file published with its
  release.
- Deno's two zips (arm64, x86_64) are checked against the SHA-256 pinned in
  `scripts/sidecar-pins.sh` and joined into one file. `release.sh` checks that
  the file on disk holds both chips and the pinned version.
- ffmpeg and ffprobe are built from source by `scripts/build-ffmpeg.sh`, LGPL only, from
  tarballs pinned by SHA-256 in `sidecar-pins.sh` (FFmpeg, LAME, dav1d, and the
  build-only tools NASM, Meson, Ninja and pkgconf). The first build takes about
  five minutes; it runs again only when the pins or the script change.
  `release.sh` runs it every time, then checks that each binary holds both chips
  and the pinned version and was configured without GPL or nonfree parts.

Each per-chip DMG thins Deno, ffmpeg and ffprobe with the app; yt-dlp is copied as it
is, since its PyInstaller payload sits past its Mach-O slices. To move to a
newer ffmpeg or Deno, follow the notes in `sidecar-pins.sh`.
