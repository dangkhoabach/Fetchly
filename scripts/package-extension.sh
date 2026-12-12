#!/usr/bin/env bash
# Builds the browser extension from a clean install and packs the Chrome-family
# version into release-output/extension/Fetchly-Extension-Chromium.zip, the file
# attached to each GitHub release. The zip holds one folder, "Fetchly Extension",
# which is what Load unpacked asks for. Needs Node.js 24 or later.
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
