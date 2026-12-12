// Decisions that need no browser: which downloads Fetchly takes, which
// links a filter keeps. Kept apart so they can be tested on their own.

export interface Settings {
  /** Downloads go to Fetchly at all. */
  capture: boolean;
  /** Any file at least this large goes to Fetchly, whatever its type. */
  minSizeMB: number;
  /** File extensions that go to Fetchly at any size. */
  types: string[];
  /** Sites whose downloads stay in the browser, subdomains included. */
  excludedHosts: string[];
}

export const defaultSettings: Settings = {
  capture: true,
  minSizeMB: 20,
  types: [
    "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz",
    "dmg", "iso", "img", "pkg", "exe", "msi", "apk",
    "mp4", "mkv", "avi", "mov", "m4v", "webm",
    "mp3", "flac", "wav", "m4a", "aac", "ogg",
  ],
  excludedHosts: [],
};

/** What the browser says about a download as it starts. */
export interface DownloadFacts {
  url: string;
  finalUrl?: string;
  filename?: string;
  totalBytes?: number;
  fileSize?: number;
  byExtensionId?: string;
  incognito?: boolean;
}

/** What else is known when it starts. */
export interface Context {
  /** The user held Option while clicking the link: the browser keeps it. */
  optionClick: boolean;
  /** Addresses that answered a form sent with POST: a GET can't repeat them. */
  postedUrls: Set<string>;
}

export function isWebLink(url: string | undefined): url is string {
  if (!url) return false;
  try {
    const parsed = new URL(url);
    return (parsed.protocol === "http:" || parsed.protocol === "https:") && parsed.hostname !== "";
  } catch {
    return false;
  }
}

export function hostOf(url: string): string {
  try {
    return new URL(url).hostname.toLowerCase();
  } catch {
    return "";
  }
}

/** The host or one of its parent domains is in the list. */
export function isExcluded(host: string, excludedHosts: string[]): boolean {
  return excludedHosts.some((excluded) => {
    const name = excluded.trim().toLowerCase();
    return name !== "" && (host === name || host.endsWith(`.${name}`));
  });
}

/** The last part of a path or address, without a query. */
export function baseName(pathOrUrl: string | undefined): string {
  if (!pathOrUrl) return "";
  let path = pathOrUrl;
  if (isWebLink(pathOrUrl)) path = new URL(pathOrUrl).pathname;
  const name = path.split(/[\\/]/).pop() ?? "";
  try {
    return decodeURIComponent(name);
  } catch {
    return name;
  }
}

export function extensionOf(name: string): string {
  const dot = name.lastIndexOf(".");
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : "";
}

/**
 * Fetchly takes a download only when it can fetch the same file itself: a
 * web address it can request again, not a blob or a form's answer, and not
 * from a private window. Everything else, and anything the user kept in the
 * browser, downloads there as usual.
 */
export function shouldCapture(item: DownloadFacts, settings: Settings, context: Context): boolean {
  const url = item.finalUrl || item.url;
  if (!settings.capture || context.optionClick || item.incognito || item.byExtensionId) return false;
  if (!isWebLink(url) || !isWebLink(item.url)) return false;
  if (context.postedUrls.has(url) || context.postedUrls.has(item.url)) return false;
  if (isExcluded(hostOf(url), settings.excludedHosts)) return false;
  const type = extensionOf(baseName(item.filename) || baseName(url));
  if (type !== "" && settings.types.includes(type)) return true;
  const size = Math.max(item.totalBytes ?? 0, item.fileSize ?? 0);
  return size >= settings.minSizeMB * 1024 * 1024;
}

// MARK: - Links on a page

export type LinkKind = "all" | "archive" | "video" | "audio" | "image" | "document" | "program";

const kinds: Record<Exclude<LinkKind, "all">, string[]> = {
  archive: ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "dmg", "iso", "img"],
  video: ["mp4", "mkv", "avi", "mov", "m4v", "webm", "flv", "wmv", "ts"],
  audio: ["mp3", "flac", "wav", "m4a", "aac", "ogg", "opus", "wma"],
  image: ["jpg", "jpeg", "png", "gif", "webp", "heic", "tif", "tiff", "bmp", "svg", "raw"],
  document: ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "txt", "rtf", "epub", "csv"],
  program: ["pkg", "exe", "msi", "apk", "deb", "rpm", "appimage"],
};

/** The kind of a file by the extension in its name, if it is one of the kinds above. */
export function kindOf(name: string): Exclude<LinkKind, "all"> | undefined {
  const type = extensionOf(baseName(name));
  return (Object.keys(kinds) as Exclude<LinkKind, "all">[]).find((kind) => kinds[kind].includes(type));
}

export interface PageLink {
  url: string;
  text: string;
}

/** A pattern with `*` for any run of characters, matched anywhere. */
function patternMatcher(pattern: string): (value: string) => boolean {
  const trimmed = pattern.trim().toLowerCase();
  if (trimmed === "") return () => true;
  const escaped = trimmed.split("*").map((part) => part.replace(/[.+?^${}()|[\]\\]/g, "\\$&"));
  const regex = new RegExp(escaped.join(".*"));
  return (value) => regex.test(value.toLowerCase());
}

/** Web links of the kind and matching the pattern, each once, in page order. */
export function filterLinks(links: PageLink[], kind: LinkKind, pattern: string): PageLink[] {
  const matches = patternMatcher(pattern);
  const seen = new Set<string>();
  return links.filter((link) => {
    if (!isWebLink(link.url) || seen.has(link.url)) return false;
    seen.add(link.url);
    if (kind !== "all" && !kinds[kind].includes(extensionOf(baseName(link.url)))) return false;
    return matches(baseName(link.url)) || matches(link.text) || matches(link.url);
  });
}

// MARK: - Media in a page

export interface MediaHit {
  url: string;
  mime: string;
  /** A stream's manifest rather than a whole file. */
  stream: boolean;
}

/** A response that is a video or sound file, or a stream manifest. */
export function mediaHit(url: string, contentType: string | undefined): MediaHit | undefined {
  if (!isWebLink(url)) return undefined;
  const mime = (contentType ?? "").split(";")[0].trim().toLowerCase();
  const path = new URL(url).pathname.toLowerCase();
  const stream =
    path.endsWith(".m3u8") || path.endsWith(".mpd") ||
    ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "application/dash+xml"].includes(mime);
  if (stream) return { url, mime, stream: true };
  // Pieces of a stream, not something to download on its own.
  if (["video/mp2t", "audio/mp2t", "video/iso.segment", "audio/iso.segment"].includes(mime)) return undefined;
  if (mime.startsWith("video/") || mime.startsWith("audio/")) return { url, mime, stream: false };
  return undefined;
}

/**
 * youtube.com, youtu.be and YouTube's video servers, where the Chrome Web Store
 * and Edge build offers nothing, to keep clear of the Chrome Web Store's rule
 * against downloading copyrighted media.
 */
export function isYouTube(url: string | undefined): boolean {
  const host = hostOf(url ?? "");
  return isExcluded(host, ["youtube.com", "youtu.be", "youtube-nocookie.com", "googlevideo.com"]);
}

/** Whether this build leaves a download, link or page alone because it is on YouTube. */
export function leavesYouTubeAlone(build: "chromium" | "firefox", ...urls: (string | undefined)[]): boolean {
  return build === "chromium" && urls.some(isYouTube);
}
