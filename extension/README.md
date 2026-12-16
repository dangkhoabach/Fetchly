# Fetchly for the browser

A browser extension that hands downloads and links to the Fetchly app on the same Mac. One
source builds two versions: one for Chrome, Edge, Brave, Vivaldi and Arc, and one for Firefox.

## Install

It needs Fetchly 3.0.3 or later on the same Mac.

- **Chrome, Brave, Vivaldi and Arc**: install it from the
  [Chrome Web Store](https://chromewebstore.google.com/detail/dlleneppfgpglhnakgppjhchljnpndie).
- **Microsoft Edge**: install it from
  [Microsoft Edge Add-ons](https://microsoftedge.microsoft.com/addons/detail/ckcdgolpmgmjinbhijdailkaafnaflom).
- **Firefox** 140 or later: install it from
  [Firefox Add-ons](https://addons.mozilla.org/firefox/addon/fetchly/).

The store keeps it up to date. Then open Fetchly once, click the extension's icon and choose
**Allow on All Sites**. If you loaded the zip in that browser before, remove that copy: both
would take the same downloads.

**By hand**: each GitHub release also has the extension as a zip, for a browser of the Chrome
family without the store or to try a build before the stores have it:

1. Download [Fetchly-Extension-Chromium.zip](https://github.com/dangkhoabach/Fetchly/releases/latest/download/Fetchly-Extension-Chromium.zip)
   and open it. Move the *Fetchly Extension* folder it gives to a place where it can stay, such
   as Documents: the browser loads the extension from that folder every time it starts.
2. Open the browser's extensions page (`chrome://extensions`, `brave://extensions`,
   `vivaldi://extensions` or `arc://extensions`) and turn on **Developer mode**.
3. Choose **Load unpacked** and pick the *Fetchly Extension* folder.
4. Open Fetchly once, then click the extension's icon: it says *Connected* with Fetchly's
   version. Choose **Allow on All Sites** so it can take downloads.

To update it, replace the folder with the one from a newer release and press the reload button
on the extension's card.

## What it does

- **Takes downloads**: when a download starts, the extension pauses it briefly and offers it to
  Fetchly. If Fetchly accepts within about a second and a half, the browser's copy is cancelled
  and the download goes straight into Fetchly's queue, with the page's cookies, so files behind a
  sign-in come along. If Fetchly is closed, or does not answer in time, the browser goes on with
  the download as usual. Nothing is ever downloaded twice.
- **Leaves alone** what Fetchly cannot fetch again by itself: the answer to a form sent with
  POST, `blob:` and `data:` links, downloads in a private window, downloads started by another
  extension, and sites you turn off in the popup. In Chrome-based browsers, holding Option while
  clicking a link keeps that one download in the browser.
- **Which files**: archives, disk images, installers, video and audio at any size, and any other
  file of 20 MB or more. The list of types, the size and the sites left alone are in the
  extension's options.
- **Right-click menu**: *Download Link with Fetchly* on a link, *Download Links on This Page…*
  (a list to filter by type or pattern before sending), and *Download Video of This Page*, which
  Fetchly fetches with yt-dlp (not shown on YouTube in the Chrome-based version). These open
  Fetchly if it is closed, and wait in its New Download window for you to start them.
- **Popup**: whether Fetchly is connected, the five newest downloads with pause and resume, and a
  switch for the current site. In Firefox it also lists the video and audio streams the page
  has played.

## How it talks to the app

The extension uses the browser's native messaging. Fetchly writes a small manifest for each
installed browser that points to a helper inside the app, `Fetchly.app/Contents/Helpers/fetchly-host`.
The helper passes each message to the app over a socket only your user account can open, and
passes the answer back. Nothing leaves the Mac, and the extension makes no network requests of its
own. The manifests are written when the app starts and removed when *Browser integration* is
turned off in Fetchly's Settings.

## Permissions

| Permission | Why |
| --- | --- |
| `downloads` | See a download start, pause it, then cancel or resume it. |
| `nativeMessaging` | Talk to the Fetchly app. |
| `cookies` | Send a taken download's cookies to Fetchly, so a file behind a sign-in still downloads. |
| `webRequest` | Notice which addresses answered a form sent with POST, so those downloads stay in the browser, and, in Firefox, the streams a page plays. |
| `contextMenus` | The right-click items. |
| `scripting`, `activeTab` | Read the links on the current page when you ask for them. |
| `storage` | The extension's options and the sites you turned off. |
| `<all_urls>` (optional) | Asked for in the popup, never at install. Cookies, form detection, Option-click and stream detection need it, so until it is granted every download stays in the browser and the icon shows a "!". The right-click items work without it. |

## Build

Needs Node.js 24 or later (the tests run the TypeScript sources directly).

```sh
npm ci
npm run build       # dist/chromium and dist/firefox
npm test            # the rules, without a browser
npm run typecheck
```

## Load it while developing

- **Chrome, Edge, Brave, Vivaldi, Arc**: open the extensions page (`chrome://extensions`,
  `edge://extensions`, ...), turn on Developer mode, choose *Load unpacked* and pick
  `dist/chromium`. The manifest carries a public key, so the extension keeps the id
  `iledmjjdlljklagiimpblmngkfloeobo`, which Fetchly's manifests allow.
- **Firefox**: open `about:debugging#/runtime/this-firefox`, choose *Load Temporary Add-on* and
  pick `dist/firefox/manifest.json`. Its id is `fetchly@dangkhoabach.vn`.

Then open Fetchly once, so it writes the manifests, and click the extension's icon: it should
say *Connected*.

## License

MIT, like the app.
