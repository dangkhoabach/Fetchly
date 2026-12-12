# Fetchly Browser Extension: Privacy Policy

Effective 13 December 2026.

The Fetchly browser extension hands downloads and links from your browser to the Fetchly app on
the same Mac. It has no server, no account, no analytics and no ads. It never sends anything to
the developer or to anyone else.

## What the extension handles

- **A download's address, the page it came from and its file name**, when a download starts in
  the browser, or when you send a link, the links of a page or a page's video from the
  right-click menu or the toolbar button.
- **The cookies your browser holds for that download's address.** They go with the download so
  that files behind a sign-in come down the same way they would in the browser.
- **The links of the current page**, read only when you choose to see them, so you can pick which
  ones to send.
- **Your settings**: whether downloads go to Fetchly, the sites you turned off, the size from
  which any file goes to Fetchly and the file types that always do.

## Where it goes

- Everything above goes only to the Fetchly app on your Mac, through the browser's native
  messaging. Native messaging talks to a program on the same computer; nothing leaves your Mac
  this way.
- The extension makes no network requests of its own. Fetchly then downloads the file straight
  from the site it came from, as the browser would have.
- Nothing is sold, shared with third parties, or used for anything other than downloading the
  files you asked for.

## What is kept, and for how long

- Your settings stay in the browser's extension storage until you change them or remove the
  extension.
- A page's links and the last error are kept in the browser's session storage, which the browser
  clears when it closes.
- The Fetchly app keeps each download's address, page and request headers, including the cookies
  it was given, in its database on your Mac, so the download can pause and resume. They are
  deleted when you remove the download from Fetchly's list.

## Permissions

| Permission | Why |
| :--- | :--- |
| `downloads` | See a download start, pause it while Fetchly takes it, then remove it from the browser. |
| `nativeMessaging` | Talk to the Fetchly app on the same Mac. |
| `cookies` | Give Fetchly the cookies for a download's address, so files behind a sign-in work. |
| `contextMenus` | The right-click items that send a link, the links of a page or a page's video. |
| `scripting`, `activeTab` | Read the links of the current page when you ask for them, and notice Option-clicks on links. |
| `webRequest` | Leave downloads that answer a form sent with POST to the browser, since they can't be fetched again; in Firefox, also notice the video and audio a page plays. |
| `storage` | Keep your settings. |
| Access to all sites (optional, asked for in the extension) | Read the cookies of any site you download from, and see forms and Option-clicks on every page. |

## Chrome Web Store

The use of information received from Chrome APIs adheres to the
[Chrome Web Store User Data Policy](https://developer.chrome.com/docs/webstore/program-policies/),
including the Limited Use requirements. The extension uses the data above only to hand your
downloads and links to Fetchly on your Mac, which is its single purpose. It does not transfer it
to anyone, use it for advertising, or let anyone read it.

## Contact

Questions and reports: <https://github.com/dangkhoabach/Fetchly/issues>
