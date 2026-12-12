// Builds the extension into dist/chromium (Chrome, Edge, Brave, Vivaldi,
// Arc) and dist/firefox from one source: compiles src with tsc, copies
// static, and writes each build's manifest and flavor.
import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";

const version = JSON.parse(readFileSync("package.json", "utf8")).version;

// The public half of a key that only fixes the extension's id while it is
// loaded unpacked, so the app's manifests can name it. A store gives the
// extension its own id and drops this field.
const chromiumKey = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAtd/p/LTKbJrakCNKp2K5cDWp1zaIY4+MtzKUOh/etZLJxtCSmYPIZx8rdHOc+34tNiMKIFUcEd70kmLta2oFiWsaMztTQFK512x+vpBpjz1MR1JpSpkb69aOOqwx/YcGpenbK0jdOcRuyOVox8ZJHcP6dwyFY/X4+OsTpMXmW03ExlfOi63ltYZ4iYenvgdtXC6MqS/0bXLm9lvtIXoMJFy1nAh/18UCnk7IyWUE/yEUxNx3DeKn0Lsu9cRFKxbiRINXRDEQdw5temjdox1jZDsgGsmsnF4iqNfZx6yLCjP0gGmnorp38jVKtamI9gWbT6iC9+xNYZH55egvBJ2imQIDAQAB";

const icons = { 16: "icons/16.png", 32: "icons/32.png", 48: "icons/48.png", 128: "icons/128.png" };

const common = {
  manifest_version: 3,
  name: "__MSG_name__",
  description: "__MSG_description__",
  version,
  default_locale: "en",
  icons,
  action: { default_popup: "popup.html", default_icon: { 16: icons[16], 32: icons[32] } },
  options_ui: { page: "options.html" },
  permissions: ["downloads", "contextMenus", "nativeMessaging", "storage", "cookies", "scripting", "activeTab", "webRequest"],
  optional_host_permissions: ["<all_urls>"],
};

const builds = {
  chromium: {
    ...common,
    key: chromiumKey,
    minimum_chrome_version: "116",
    background: { service_worker: "background.js", type: "module" },
  },
  firefox: {
    ...common,
    background: { scripts: ["background.js"], type: "module" },
    browser_specific_settings: {
      gecko: {
        id: "fetchly@dangkhoabach.vn",
        // Firefox 140 is the first to show the data a new extension declares below when it is
        // installed, so it needs no consent screen of its own.
        strict_min_version: "140.0",
        // Firefox Add-ons counts what goes to the app over native messaging as data leaving the
        // browser, even though it stays on the Mac: the links of a download or a page (browsing
        // activity), the downloads it takes over (website activity) and the site's cookies sent
        // with them (website content). Without them the extension has nothing to do, so they are
        // required.
        data_collection_permissions: { required: ["browsingActivity", "websiteActivity", "websiteContent"] },
      },
    },
  },
};

rmSync("build", { recursive: true, force: true });
execFileSync("node_modules/.bin/tsc", ["-p", "."], { stdio: "inherit" });

for (const [flavor, manifest] of Object.entries(builds)) {
  const out = `dist/${flavor}`;
  rmSync(out, { recursive: true, force: true });
  mkdirSync(out, { recursive: true });
  cpSync("static", out, { recursive: true });
  cpSync("build", out, { recursive: true });
  writeFileSync(`${out}/flavor.js`, readFileSync("build/flavor.js", "utf8").replace('= "chromium"', `= "${flavor}"`));
  writeFileSync(`${out}/manifest.json`, JSON.stringify(manifest, null, 2) + "\n");
  console.log(`built ${out}`);
}
