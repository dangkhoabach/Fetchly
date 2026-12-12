// The extension's background: hands downloads to Fetchly, answers the
// context menu, and (Firefox build) notes the media a page plays.

import { flavor } from "./flavor.ts";
import { cookieHeader, send } from "./native.ts";
import {
  baseName, defaultSettings, isWebLink, isYouTube, leavesYouTubeAlone, mediaHit, shouldCapture, type MediaHit, type Settings,
} from "./rules.ts";

/** The app has this long to take a download before the browser carries on. */
const answerTimeoutMs = 2000;

async function loadSettings(): Promise<Settings> {
  return { ...defaultSettings, ...(await chrome.storage.local.get(defaultSettings)) } as Settings;
}

// MARK: - Downloads

/** When the user last Option-clicked a link; the next download is theirs. */
let optionClickAt = 0;

/** Answers to forms sent with POST, for a minute. */
const postedUrls = new Set<string>();

chrome.runtime.onMessage.addListener((message: { type?: string }) => {
  if (message?.type === "optionClick") optionClickAt = Date.now();
});

chrome.webRequest.onBeforeRequest.addListener(
  (details) => {
    if (details.method !== "POST") return;
    postedUrls.add(details.url);
    setTimeout(() => postedUrls.delete(details.url), 60_000);
  },
  { urls: ["<all_urls>"], types: ["main_frame", "sub_frame"] },
);

chrome.downloads.onCreated.addListener(async (item) => {
  const settings = await loadSettings();
  const optionClick = Date.now() - optionClickAt < 10_000;
  if (optionClick) optionClickAt = 0;
  if (!shouldCapture(item, settings, { optionClick, postedUrls })) return;
  if (leavesYouTubeAlone(flavor, item.finalUrl || item.url, item.referrer)) return;
  // Without access to every site there are no cookies and no sight of forms
  // sent with POST, so the app could not be sure to fetch the same file.
  if (!(await chrome.permissions.contains({ origins: ["<all_urls>"] }))) return;

  // Firefox can report a form's request just after the download it started.
  // Wait for it before touching the download: pausing a form's download in
  // Firefox ends it, since it can only be asked for again with a GET.
  const url = item.finalUrl || item.url;
  await new Promise((resolve) => setTimeout(resolve, 250));
  if (postedUrls.has(url) || postedUrls.has(item.url)) return;

  // Paused while the app answers, so nothing is lost if it says no.
  try {
    await chrome.downloads.pause(item.id);
  } catch {
    return; // Already finished or gone.
  }
  const cookies = await cookieHeader(url);
  const size = Math.max(item.totalBytes ?? 0, item.fileSize ?? 0);
  const reply = await send(
    {
      type: "capture",
      url,
      referrer: isWebLink(item.referrer) ? item.referrer : undefined,
      fileName: baseName(item.filename) || undefined,
      size: size > 0 ? size : undefined,
      mime: item.mime || undefined,
      cookies,
      userAgent: navigator.userAgent,
      // Earlier than the wait here, so the app never takes a download that
      // the browser has already gone on with.
      deadline: Date.now() + answerTimeoutMs - 500,
    },
    answerTimeoutMs,
  );
  if (reply.ok) {
    await chrome.downloads.cancel(item.id).catch(() => {});
    await chrome.downloads.erase({ id: item.id }).catch(() => {});
    flashBadge("✓", "#2e7d32");
  } else {
    await chrome.downloads.resume(item.id).catch(() => {});
  }
});

function flashBadge(text: string, color: string): void {
  void chrome.action.setBadgeBackgroundColor({ color });
  void chrome.action.setBadgeText({ text });
  setTimeout(() => void chrome.action.setBadgeText({ text: "" }), 3000);
}

// MARK: - Context menu

const webPages = ["http://*/*", "https://*/*"];

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.removeAll(() => {
    chrome.contextMenus.create({
      id: "link", title: chrome.i18n.getMessage("menuLink"), contexts: ["link"], targetUrlPatterns: webPages,
    });
    chrome.contextMenus.create({
      id: "links", title: chrome.i18n.getMessage("menuAllLinks"), contexts: ["page"], documentUrlPatterns: webPages,
    });
    chrome.contextMenus.create({
      id: "page", title: chrome.i18n.getMessage("menuPage"), contexts: ["page"], documentUrlPatterns: webPages,
    });
  });
  void registerOptionClickScript();
});

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  switch (info.menuItemId) {
    case "link":
      // Chrome can't hide the item for one link, so a YouTube link gets nothing.
      if (leavesYouTubeAlone(flavor, info.linkUrl, info.pageUrl)) {
        flashBadge("✕", "#c62828");
      } else if (isWebLink(info.linkUrl)) {
        await openInApp([info.linkUrl], info.pageUrl);
      }
      break;
    case "page":
      if (isWebLink(info.pageUrl) && !leavesYouTubeAlone(flavor, info.pageUrl)) {
        await openInApp([info.pageUrl]);
      }
      break;
    case "links":
      // The click always carries the page's address; the tab only does once the
      // extension is allowed on all sites.
      if (tab?.id !== undefined && !leavesYouTubeAlone(flavor, info.pageUrl, tab.url)) await showLinks(tab);
      break;
  }
});

/** Opens Fetchly if needed; the links wait in New Download there. */
async function openInApp(urls: string[], referrer?: string): Promise<void> {
  const reply = await send({ type: "open", urls, referrer: isWebLink(referrer) ? referrer : undefined, launch: true }, 25_000);
  if (reply.ok) {
    flashBadge("✓", "#2e7d32");
  } else {
    await chrome.storage.session.set({ lastError: reply.error ?? "failed" });
    flashBadge("!", "#c62828");
  }
}

/** The page's links in a tab of their own, to pick from. */
async function showLinks(tab: chrome.tabs.Tab): Promise<void> {
  const [result] = await chrome.scripting.executeScript({
    target: { tabId: tab.id! },
    func: () =>
      Array.from(document.querySelectorAll<HTMLAnchorElement>("a[href]"), (anchor) => ({
        url: anchor.href,
        text: (anchor.textContent ?? "").trim().slice(0, 200),
      })),
  });
  const key = `links:${Date.now()}`;
  await chrome.storage.session.set({ [key]: { page: tab.url, links: result?.result ?? [] } });
  await chrome.tabs.create({ url: chrome.runtime.getURL(`links.html#${key}`), index: tab.index + 1 });
}

// The Chrome Web Store and Edge build offers nothing on YouTube. The menu items
// hide there once the extension is allowed on all sites, since only then does
// the browser give it the tab's address; before that, a click on them on
// YouTube does nothing.
if (flavor === "chromium") {
  const update = (url: string | undefined) => {
    for (const id of ["link", "links", "page"]) {
      chrome.contextMenus.update(id, { visible: !isYouTube(url) }, () => void chrome.runtime.lastError);
    }
  };
  chrome.tabs.onActivated.addListener(async ({ tabId }) => update((await chrome.tabs.get(tabId)).url));
  chrome.tabs.onUpdated.addListener((_, change, tab) => {
    if (change.url && tab.active) update(change.url);
  });
}

// MARK: - Option-click

/**
 * Notes Option-clicks on links in every page. Registered only once the
 * user has allowed the extension on all sites, which it asks for itself.
 */
async function registerOptionClickScript(): Promise<void> {
  if (!(await chrome.permissions.contains({ origins: ["<all_urls>"] }))) return;
  const registered = await chrome.scripting.getRegisteredContentScripts({ ids: ["keys"] });
  if (registered.length > 0) return;
  await chrome.scripting.registerContentScripts([
    { id: "keys", js: ["keys.js"], matches: ["<all_urls>"], runAt: "document_start", allFrames: true },
  ]);
}

/** A "!" on the icon until the popup's request for all sites is granted. */
async function markMissingPermission(): Promise<void> {
  const granted = await chrome.permissions.contains({ origins: ["<all_urls>"] });
  await chrome.action.setBadgeBackgroundColor({ color: "#c62828" });
  await chrome.action.setBadgeText({ text: granted ? "" : "!" });
}

chrome.permissions.onAdded.addListener(() => {
  void registerOptionClickScript();
  void markMissingPermission();
});
chrome.permissions.onRemoved.addListener(() => void markMissingPermission());
chrome.runtime.onStartup.addListener(() => {
  void registerOptionClickScript();
  void markMissingPermission();
});
chrome.runtime.onInstalled.addListener(() => void markMissingPermission());

// MARK: - Media in pages (Firefox build)

if (flavor === "firefox") {
  chrome.webRequest.onHeadersReceived.addListener(
    (details) => {
      if (details.tabId < 0) return;
      const type = details.responseHeaders?.find((header) => header.name.toLowerCase() === "content-type")?.value;
      const hit = mediaHit(details.url, type);
      if (hit) void noteMedia(details.tabId, hit);
    },
    { urls: ["<all_urls>"], types: ["media", "xmlhttprequest", "other", "object"] },
    ["responseHeaders"],
  );
  chrome.tabs.onUpdated.addListener((tabId, change) => {
    if (change.status === "loading" && change.url) void clearMedia(tabId);
  });
  chrome.tabs.onRemoved.addListener((tabId) => void chrome.storage.session.remove(`media:${tabId}`));
}

async function noteMedia(tabId: number, hit: MediaHit): Promise<void> {
  const key = `media:${tabId}`;
  const list = ((await chrome.storage.session.get(key))[key] ?? []) as MediaHit[];
  if (list.some((known) => known.url === hit.url) || list.length >= 50) return;
  list.push(hit);
  await chrome.storage.session.set({ [key]: list });
  await chrome.action.setBadgeBackgroundColor({ color: "#1565c0", tabId });
  await chrome.action.setBadgeText({ text: String(list.length), tabId });
}

async function clearMedia(tabId: number): Promise<void> {
  await chrome.storage.session.remove(`media:${tabId}`);
  await chrome.action.setBadgeText({ text: "", tabId });
}
