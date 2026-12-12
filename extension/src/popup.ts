// The toolbar popup: whether Fetchly is there, the switches for taking
// downloads, the media of the page (Firefox build) and the latest downloads.

import { flavor } from "./flavor.ts";
import { localize, t } from "./i18n.ts";
import { HOST, send, type Item, type Reply } from "./native.ts";
import { defaultSettings, hostOf, isExcluded, isWebLink, type MediaHit, type Settings } from "./rules.ts";

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;

localize();

let tab: chrome.tabs.Tab | undefined;

async function start(): Promise<void> {
  [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  await showSwitches();
  await showPermission();
  await showMedia();
  connect();
}

// MARK: - The app

let port: chrome.runtime.Port | undefined;
const waiting: ((reply: Reply) => void)[] = [];
let refresh: ReturnType<typeof setInterval> | undefined;

/** One question on the open connection; answers come in order. */
function ask(message: Record<string, unknown>): Promise<Reply> {
  if (!port) return Promise.resolve({ ok: false, error: "notRunning" });
  return new Promise((resolve) => {
    waiting.push(resolve);
    port!.postMessage({ v: 1, ...message });
  });
}

function connect(): void {
  port = chrome.runtime.connectNative(HOST);
  port.onMessage.addListener((reply: Reply) => waiting.shift()?.(reply));
  port.onDisconnect.addListener(() => {
    // Firefox reports why on the port, Chrome in lastError.
    const why = String(chrome.runtime.lastError?.message ?? (port as { error?: { message?: string } })?.error?.message ?? "");
    port = undefined;
    clearInterval(refresh);
    for (const resolve of waiting.splice(0)) resolve({ ok: false, error: why ? "noHost" : "notRunning" });
  });
  void ask({ type: "hello" }).then((reply) => {
    showApp(reply);
    if (!reply.ok) return;
    void showRecent();
    refresh = setInterval(() => void showRecent(), 1000);
  });
}

function showApp(reply: Reply): void {
  const missing = !reply.ok;
  $("app-missing").hidden = !missing;
  $("status").textContent = reply.ok ? t("connected", reply.version ?? "") : "";
  $("open-app").hidden = reply.error !== "notRunning";
  $("get-app").hidden = reply.error === "notRunning";
  $("app-missing-text").textContent = reply.error === "notRunning" ? t("appNotRunning") : t("appMissing");
}

$("open-app").addEventListener("click", async () => {
  $("open-app").setAttribute("disabled", "");
  const reply = await send({ type: "hello", launch: true }, 25_000);
  $("open-app").removeAttribute("disabled");
  if (reply.ok) connect();
  else showApp(reply);
});

async function showRecent(): Promise<void> {
  const reply = await ask({ type: "recent" });
  const items = reply.items ?? [];
  $("recent-section").hidden = items.length === 0;
  $("recent").replaceChildren(...items.map(recentRow));
}

function recentRow(item: Item): HTMLLIElement {
  const row = document.createElement("li");
  const title = document.createElement("div");
  title.className = "title";
  title.textContent = item.title;
  const bar = document.createElement("progress");
  bar.max = 100;
  if (item.percent !== undefined) bar.value = item.percent;
  const line = document.createElement("div");
  line.className = "line muted";
  const state = document.createElement("span");
  const percent = item.percent !== undefined && item.status !== "completed" ? ` ${Math.floor(item.percent)}%` : "";
  state.textContent = t(`status_${item.status}`) + percent + (item.speed ? ` · ${item.speed}` : "");
  line.append(state);
  const action = ["downloading", "queued"].includes(item.status) ? "pause" : item.status === "paused" ? "resume" : undefined;
  if (action) {
    const button = document.createElement("button");
    button.className = "small";
    button.textContent = t(action);
    button.addEventListener("click", async () => {
      await ask({ type: action, id: item.id });
      await showRecent();
    });
    line.append(button);
  }
  row.append(title, bar, line);
  return row;
}

// MARK: - Switches

async function settings(): Promise<Settings> {
  return { ...defaultSettings, ...(await chrome.storage.local.get(defaultSettings)) } as Settings;
}

async function showSwitches(): Promise<void> {
  const current = await settings();
  const capture = $<HTMLInputElement>("capture");
  capture.checked = current.capture;
  capture.addEventListener("change", () => void chrome.storage.local.set({ capture: capture.checked }));

  const host = isWebLink(tab?.url) ? hostOf(tab!.url!) : "";
  if (host === "") return;
  $("site-row").hidden = false;
  $("site-label").textContent = t("captureSite", host);
  const site = $<HTMLInputElement>("site");
  site.checked = !isExcluded(host, current.excludedHosts);
  site.addEventListener("change", async () => {
    const hosts = (await settings()).excludedHosts.filter((name) => name !== host);
    if (!site.checked) hosts.push(host);
    await chrome.storage.local.set({ excludedHosts: hosts });
  });
}

/** Without access to every site there are no cookies and no Option-click. */
async function showPermission(): Promise<void> {
  const granted = await chrome.permissions.contains({ origins: ["<all_urls>"] });
  $("permission").hidden = granted;
  $("grant").addEventListener("click", async () => {
    if (await chrome.permissions.request({ origins: ["<all_urls>"] })) $("permission").hidden = true;
  });
}

// MARK: - Media (Firefox build)

async function showMedia(): Promise<void> {
  if (flavor !== "firefox" || tab?.id === undefined || !isWebLink(tab.url)) return;
  const key = `media:${tab.id}`;
  const hits = ((await chrome.storage.session.get(key))[key] ?? []) as MediaHit[];
  $("media").hidden = false;
  // A player with media keys plays protected content: offer nothing.
  const [check] = await chrome.scripting
    .executeScript({
      target: { tabId: tab.id },
      func: () => Array.from(document.querySelectorAll("video, audio")).some((media) => (media as HTMLMediaElement).mediaKeys),
    })
    .catch(() => []);
  if (check?.result === true) {
    $("protected").hidden = false;
    $("send-page").hidden = true;
    return;
  }
  $("media-list").replaceChildren(
    ...hits.map((hit) => {
      const row = document.createElement("li");
      const name = document.createElement("span");
      name.className = "title";
      name.textContent = `${hit.stream ? t("stream") : hit.mime} · ${new URL(hit.url).pathname.split("/").pop()}`;
      name.title = hit.url;
      const button = document.createElement("button");
      button.className = "small";
      button.textContent = t("sendToApp");
      button.addEventListener("click", () => void sendLinks([hit.url], tab!.url));
      row.append(name, button);
      return row;
    }),
  );
}

$("send-page").addEventListener("click", () => {
  if (isWebLink(tab?.url)) void sendLinks([tab!.url!]);
});

async function sendLinks(urls: string[], referrer?: string): Promise<void> {
  const reply = await send({ type: "open", urls, referrer, launch: true }, 25_000);
  if (reply.ok) window.close();
  else showApp(reply);
}

$("settings").addEventListener("click", (event) => {
  event.preventDefault();
  void chrome.runtime.openOptionsPage();
});

void start();
