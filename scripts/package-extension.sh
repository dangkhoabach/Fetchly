#!/usr/bin/env bash
# Builds the browser extension from a clean install and packs the Chrome-family
# version into release-output/extension/Fetchly-Extension-Chromium.zip, the file
# attached to each GitHub release. The zip holds one folder, "Fetchly Extension",
# which is what Load unpacked asks for. It also writes Fetchly-Extension-Store.zip
# for the Chrome Web Store and Microsoft Edge Add-ons, and Fetchly-Extension-Firefox.zip with
# Fetchly-Extension-Source.zip for Firefox Add-ons, whose reviewers rebuild the
# extension from its sources. Needs Node.js 24 or later and jq.
set -euo pipefail

cd "$(dirname "$0")/../extension"
npm ci --no-audit --no-fund
npm test
npm run typecheck
npm run build

out="$(cd .. && pwd)/release-output/extension"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$out" "$stage/Fetchly Extension"
cp -R dist/chromium/ "$stage/Fetchly Extension/"
# Fixed times and sorted names, so the same source always gives the same zip.
find "$stage" -exec touch -h -t 202601010000 {} +
rm -f "$out/Fetchly-Extension-Chromium.zip"
(cd "$stage" && find "Fetchly Extension" -print | LC_ALL=C sort | zip -X -q -D "$out/Fetchly-Extension-Chromium.zip" -@)

echo "==> $out/Fetchly-Extension-Chromium.zip"
shasum -a 256 "$out/Fetchly-Extension-Chromium.zip"

# The same build for the Chrome Web Store and Microsoft Edge Add-ons: the
# manifest at the top of the zip and no key, since each store gives the
# extension its own id.
store="$stage/store"
mkdir -p "$store"
cp -R dist/chromium/ "$store/"
jq 'del(.key)' dist/chromium/manifest.json > "$store/manifest.json"
find "$store" -exec touch -h -t 202601010000 {} +
rm -f "$out/Fetchly-Extension-Store.zip"
(cd "$store" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort | zip -X -q "$out/Fetchly-Extension-Store.zip" -@)

echo "==> $out/Fetchly-Extension-Store.zip"
shasum -a 256 "$out/Fetchly-Extension-Store.zip"

# The Firefox version for Firefox Add-ons, the manifest at the top of the zip.
firefox="$stage/firefox"
mkdir -p "$firefox"
cp -R dist/firefox/ "$firefox/"
find "$firefox" -exec touch -h -t 202601010000 {} +
rm -f "$out/Fetchly-Extension-Firefox.zip"
(cd "$firefox" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort | zip -X -q "$out/Fetchly-Extension-Firefox.zip" -@)

echo "==> $out/Fetchly-Extension-Firefox.zip"
shasum -a 256 "$out/Fetchly-Extension-Firefox.zip"

# The sources Firefox Add-ons asks for, since the scripts are compiled from
# TypeScript: the extension's files under git, with README.md's Build section
# saying how to get dist/firefox from them.
source="$stage/source"
mkdir -p "$source"
git ls-files -z . | while IFS= read -r -d '' file; do
  mkdir -p "$source/$(dirname "$file")"
  cp "$file" "$source/$file"
done
find "$source" -exec touch -h -t 202601010000 {} +
rm -f "$out/Fetchly-Extension-Source.zip"
(cd "$source" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort | zip -X -q "$out/Fetchly-Extension-Source.zip" -@)

echo "==> $out/Fetchly-Extension-Source.zip"
shasum -a 256 "$out/Fetchly-Extension-Source.zip"
