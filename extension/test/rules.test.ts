import assert from "node:assert/strict";
import { test } from "node:test";
import {
  baseName, defaultSettings, filterLinks, isYouTube, kindOf, leavesYouTubeAlone, mediaHit, shouldCapture, type Context, type DownloadFacts,
} from "../src/rules.ts";

const context = (overrides: Partial<Context> = {}): Context => ({ optionClick: false, postedUrls: new Set(), ...overrides });
const mb = 1024 * 1024;

test("takes chosen types at any size and anything large", () => {
  const zip: DownloadFacts = { url: "https://example.com/a/file.zip?sig=1", totalBytes: 1000 };
  assert.equal(shouldCapture(zip, defaultSettings, context()), true);
  const bigText: DownloadFacts = { url: "https://example.com/log.txt", totalBytes: 25 * mb };
  assert.equal(shouldCapture(bigText, defaultSettings, context()), true);
  const smallText: DownloadFacts = { url: "https://example.com/log.txt", totalBytes: 1 * mb };
  assert.equal(shouldCapture(smallText, defaultSettings, context()), false);
  // The name the browser chose counts over the address.
  const named: DownloadFacts = { url: "https://example.com/get?id=7", filename: "/Users/x/Downloads/setup.dmg" };
  assert.equal(shouldCapture(named, defaultSettings, context()), true);
});

test("leaves to the browser what Fetchly couldn't fetch again or the user kept", () => {
  const zip = (url: string, extra: Partial<DownloadFacts> = {}): DownloadFacts => ({ url, filename: "a.zip", ...extra });
  assert.equal(shouldCapture(zip("blob:https://example.com/1234"), defaultSettings, context()), false);
  assert.equal(shouldCapture(zip("data:application/zip;base64,AAAA"), defaultSettings, context()), false);
  assert.equal(shouldCapture(zip("https://example.com/a.zip", { incognito: true }), defaultSettings, context()), false);
  assert.equal(shouldCapture(zip("https://example.com/a.zip", { byExtensionId: "x" }), defaultSettings, context()), false);
  assert.equal(shouldCapture(zip("https://example.com/a.zip"), defaultSettings, context({ optionClick: true })), false);
  const posted = context({ postedUrls: new Set(["https://example.com/export"]) });
  assert.equal(shouldCapture(zip("https://example.com/export"), defaultSettings, posted), false);
  const excluded = { ...defaultSettings, excludedHosts: ["example.com"] };
  assert.equal(shouldCapture(zip("https://cdn.example.com/a.zip"), excluded, context()), false);
  assert.equal(shouldCapture(zip("https://notexample.com/a.zip"), excluded, context()), true);
  assert.equal(shouldCapture(zip("https://example.com/a.zip"), { ...defaultSettings, capture: false }, context()), false);
});

test("names and links", () => {
  assert.equal(baseName("https://example.com/dir/My%20File.zip?x=1"), "My File.zip");
  assert.equal(baseName("C:\\Users\\x\\a.iso"), "a.iso");
  const links = [
    { url: "https://example.com/a.zip", text: "Archive" },
    { url: "https://example.com/b.mp4", text: "Clip" },
    { url: "https://example.com/a.zip", text: "Again" },
    { url: "javascript:void(0)", text: "Menu" },
    { url: "https://example.com/report-2026.pdf", text: "Report" },
  ];
  assert.deepEqual(filterLinks(links, "all", "").map((link) => link.url), [
    "https://example.com/a.zip", "https://example.com/b.mp4", "https://example.com/report-2026.pdf",
  ]);
  assert.deepEqual(filterLinks(links, "video", "").map((link) => link.text), ["Clip"]);
  assert.deepEqual(filterLinks(links, "all", "report-*.pdf").map((link) => link.text), ["Report"]);
  assert.deepEqual(filterLinks(links, "all", "clip").map((link) => link.text), ["Clip"]);
});

test("media in pages", () => {
  assert.deepEqual(mediaHit("https://cdn.example.com/v/master.m3u8?t=1", "text/plain"), {
    url: "https://cdn.example.com/v/master.m3u8?t=1", mime: "text/plain", stream: true,
  });
  assert.equal(mediaHit("https://cdn.example.com/v/clip.mp4", "video/mp4; codecs=avc1")?.stream, false);
  assert.equal(mediaHit("https://cdn.example.com/v/seg12.ts", "video/mp2t"), undefined);
  assert.equal(mediaHit("https://example.com/page", "text/html"), undefined);
  assert.equal(isYouTube("https://www.youtube.com/watch?v=x"), true);
  assert.equal(isYouTube("https://youtu.be/x"), true);
  assert.equal(isYouTube("https://notyoutube.com/"), false);
  assert.equal(isYouTube("https://www.youtube-nocookie.com/embed/x"), true);
  assert.equal(isYouTube("https://rr3---sn-8qj-i5oe.googlevideo.com/videoplayback?id=x"), true);
  assert.equal(isYouTube("https://m.youtube.com/watch?v=x"), true);
  assert.equal(isYouTube("https://download.blender.org/durian/movies/"), false);
  assert.equal(isYouTube(undefined), false);
});

test("the Chrome Web Store and Edge build leaves YouTube alone, the Firefox build doesn't", () => {
  const video = "https://www.youtube.com/watch?v=x";
  const file = "https://download.blender.org/durian/movies/Sintel.2010.720p.mkv.zip";
  assert.equal(leavesYouTubeAlone("chromium", video), true);
  assert.equal(leavesYouTubeAlone("chromium", file, video), true, "a link on a YouTube page");
  assert.equal(leavesYouTubeAlone("chromium", "https://rr3---sn-8qj-i5oe.googlevideo.com/videoplayback", undefined), true);
  assert.equal(leavesYouTubeAlone("chromium", file, "https://download.blender.org/durian/movies/"), false);
  assert.equal(leavesYouTubeAlone("chromium", undefined), false);
  assert.equal(leavesYouTubeAlone("firefox", video), false);
});

test("kinds of files by name", () => {
  assert.equal(kindOf("Sintel.2010.1080p.mkv"), "video");
  assert.equal(kindOf("debian-13.8.0-amd64-netinst.ISO"), "archive");
  assert.equal(kindOf("https://example.com/a/report.pdf?x=1"), "document");
  assert.equal(kindOf("Big Buck Bunny"), undefined);
  assert.equal(kindOf("notes.unknown"), undefined);
});
