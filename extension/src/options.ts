// Which downloads go to Fetchly. Saved as they are changed.

import { localize } from "./i18n.ts";
import { defaultSettings, type Settings } from "./rules.ts";

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
localize();

const settings = { ...defaultSettings, ...(await chrome.storage.local.get(defaultSettings)) } as Settings;
const capture = $<HTMLInputElement>("capture");
const minSize = $<HTMLInputElement>("minSizeMB");
const types = $<HTMLTextAreaElement>("types");
const hosts = $<HTMLTextAreaElement>("excludedHosts");
capture.checked = settings.capture;
minSize.value = String(settings.minSizeMB);
types.value = settings.types.join(", ");
hosts.value = settings.excludedHosts.join("\n");

const words = (text: string) => text.split(/[\s,]+/).map((word) => word.replace(/^\./, "").toLowerCase()).filter(Boolean);

capture.addEventListener("change", () => void chrome.storage.local.set({ capture: capture.checked }));
minSize.addEventListener("change", () => {
  const value = Math.max(0, Math.round(Number(minSize.value) || 0));
  minSize.value = String(value);
  void chrome.storage.local.set({ minSizeMB: value });
});
types.addEventListener("change", () => void chrome.storage.local.set({ types: words(types.value) }));
hosts.addEventListener("change", () => void chrome.storage.local.set({ excludedHosts: words(hosts.value) }));
