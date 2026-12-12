#!/usr/bin/env bash
# Builds the browser extension from a clean install and packs the Chrome-family
# version into release-output/extension/Fetchly-Extension-Chromium.zip, the file
# attached to each GitHub release. The zip holds one folder, "Fetchly Extension",
# which is what Load unpacked asks for. It also writes Fetchly-Extension-Edge.zip
# for Microsoft Edge Add-ons. Needs Node.js 24 or later and jq.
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

# The same build for Microsoft Edge Add-ons: the manifest at the top of the zip
# and no key, since the store gives the extension its own id.
store="$stage/store"
mkdir -p "$store"
cp -R dist/chromium/ "$store/"
jq 'del(.key)' dist/chromium/manifest.json > "$store/manifest.json"
find "$store" -exec touch -h -t 202601010000 {} +
rm -f "$out/Fetchly-Extension-Edge.zip"
(cd "$store" && find . -type f -print | sed 's|^\./||' | LC_ALL=C sort | zip -X -q "$out/Fetchly-Extension-Edge.zip" -@)

echo "==> $out/Fetchly-Extension-Edge.zip"
shasum -a 256 "$out/Fetchly-Extension-Edge.zip"
