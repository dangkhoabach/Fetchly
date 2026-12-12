// The links of a page, to pick from and send to Fetchly's batch box.

import { fileIcon, icon } from "./icons.ts";
import { localize, t } from "./i18n.ts";
import { flavor } from "./flavor.ts";
import { send } from "./native.ts";
import { baseName, filterLinks, leavesYouTubeAlone, type LinkKind, type PageLink } from "./rules.ts";

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
localize();
$<HTMLInputElement>("pattern").placeholder = t("patternHint");

const key = decodeURIComponent(location.hash.slice(1));
const stored: { page?: string; links?: PageLink[] } = (await chrome.storage.session.get(key))[key] ?? {};
await chrome.storage.session.remove(key);
// The Chrome Web Store and Edge build leaves YouTube links out.
const all = (stored.links ?? []).filter((link) => !leavesYouTubeAlone(flavor, link.url));
$("page").textContent = stored.page ?? "";
/** Unticked by the user; the rest of what the filters show is sent. */
const unticked = new Set<string>();
let shown: PageLink[] = [];

function render(): void {
  shown = filterLinks(all, $<HTMLSelectElement>("kind").value as LinkKind, $<HTMLInputElement>("pattern").value);
  $("links").replaceChildren(
    ...shown.map((link) => {
      const row = document.createElement("li");
      const label = document.createElement("label");
      const box = document.createElement("input");
      box.type = "checkbox";
      box.checked = !unticked.has(link.url);
      box.addEventListener("change", () => {
        if (box.checked) unticked.delete(link.url);
        else unticked.add(link.url);
        count();
      });
      const kind = document.createElement("span");
      kind.className = "kind";
      kind.append(icon(fileIcon(link.url)));
      const name = baseName(link.url) || link.url;
      const text = document.createElement("span");
      text.className = "text";
      const title = document.createElement("span");
      title.className = "title";
      title.textContent = link.text && link.text !== link.url && link.text !== name ? `${name} · ${link.text}` : name;
      const url = document.createElement("span");
      url.className = "url";
      url.textContent = link.url;
      url.title = link.url;
      text.append(title, url);
      label.append(box, kind, text);
      row.append(label);
      return row;
    }),
  );
  count();
}

function chosen(): string[] {
  return shown.filter((link) => !unticked.has(link.url)).map((link) => link.url);
}

function count(): void {
  const number = chosen().length;
  $("send").textContent = t("sendLinks", String(number));
  $("send").toggleAttribute("disabled", number === 0);
}

$("kind").addEventListener("change", render);
$("pattern").addEventListener("input", render);
$<HTMLInputElement>("all").addEventListener("change", (event) => {
  const on = (event.target as HTMLInputElement).checked;
  for (const link of shown) {
    if (on) unticked.delete(link.url);
    else unticked.add(link.url);
  }
  render();
});

$("send").addEventListener("click", async () => {
  $("send").setAttribute("disabled", "");
  const reply = await send({ type: "open", urls: chosen(), referrer: stored.page, launch: true }, 25_000);
  if (reply.ok) {
    window.close();
    return;
  }
  $("error").hidden = false;
  $("error").textContent = reply.error === "noHost" ? t("appMissing") : t("sendFailed");
  count();
});

render();
