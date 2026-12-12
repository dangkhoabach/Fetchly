#!/usr/bin/env bash
# Fetches yt-dlp and Deno and builds ffmpeg and ffprobe, the tools bundled into the app's
# Contents/Resources/bin (vendor/binaries/). Not committed to git (see
# .gitignore) since they're large and change with every release — yt-dlp
# also self-updates its own copy at runtime, this is only the
# offline-capable seed.
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p vendor/binaries

echo "Downloading yt-dlp_macos (universal arm64+x86_64)..."
curl -L -o vendor/binaries/yt-dlp-aarch64-apple-darwin \
  "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_macos"

# Verify against the checksum file published alongside the same release,
# exactly like the app's own runtime self-updater (YtdlpUpdater) does — this
# binary gets bundled into every build, so a bad download must fail the
# release rather than ship. The `$` anchor keeps the yt-dlp_macos.zip line
# from matching.
echo "Verifying yt-dlp checksum..."
curl -fsSL -o /tmp/yt-dlp-SHA2-256SUMS \
  "https://github.com/yt-dlp/yt-dlp/releases/latest/download/SHA2-256SUMS"
EXPECTED_YTDLP_SHA=$(grep ' yt-dlp_macos$' /tmp/yt-dlp-SHA2-256SUMS | awk '{print $1}')
ACTUAL_YTDLP_SHA=$(shasum -a 256 vendor/binaries/yt-dlp-aarch64-apple-darwin | awk '{print $1}')
rm -f /tmp/yt-dlp-SHA2-256SUMS
if [ -z "$EXPECTED_YTDLP_SHA" ]; then
  echo "Error: no yt-dlp_macos entry in the release's SHA2-256SUMS" >&2
  exit 1
fi
if [ "$EXPECTED_YTDLP_SHA" != "$ACTUAL_YTDLP_SHA" ]; then
  echo "Error: yt-dlp checksum mismatch (expected $EXPECTED_YTDLP_SHA, got $ACTUAL_YTDLP_SHA)" >&2
  rm -f vendor/binaries/yt-dlp-aarch64-apple-darwin
  exit 1
fi

cp vendor/binaries/yt-dlp-aarch64-apple-darwin vendor/binaries/yt-dlp-x86_64-apple-darwin
chmod +x vendor/binaries/yt-dlp-aarch64-apple-darwin vendor/binaries/yt-dlp-x86_64-apple-darwin
echo "  yt-dlp: $(vendor/binaries/yt-dlp-aarch64-apple-darwin --version)"

# shellcheck source=sidecar-pins.sh
source "$(dirname "$0")/sidecar-pins.sh"

# ffmpeg is built from pinned sources rather than downloaded: no one publishes
# an LGPL build for both chips. Skipped when the pins haven't changed.
echo "Building ffmpeg and ffprobe $FFMPEG_VERSION (arm64 and x86_64)..."
./scripts/build-ffmpeg.sh

# Deno: yt-dlp needs a JavaScript runtime for YouTube, and without one some formats are missing.
# Both chips' builds are joined into one file; release.sh thins it with the rest of the app.
echo "Downloading Deno $DENO_VERSION (arm64 and x86_64)..."
rm -rf /tmp/deno-sidecar && mkdir -p /tmp/deno-sidecar
for arch in aarch64:"$DENO_ARM64_ZIP_SHA256" x86_64:"$DENO_X86_64_ZIP_SHA256"; do
  name=${arch%%:*}
  expected=${arch#*:}
  curl -fL -o "/tmp/deno-sidecar/$name.zip" \
    "https://github.com/denoland/deno/releases/download/v$DENO_VERSION/deno-$name-apple-darwin.zip"
  actual=$(shasum -a 256 "/tmp/deno-sidecar/$name.zip" | awk '{print $1}')
  if [ "$expected" != "$actual" ]; then
    echo "Error: Deno checksum mismatch for $name (expected $expected, got $actual)" >&2
    rm -rf /tmp/deno-sidecar
    exit 1
  fi
  mkdir -p "/tmp/deno-sidecar/$name"
  ditto -x -k "/tmp/deno-sidecar/$name.zip" "/tmp/deno-sidecar/$name"
done
lipo -create /tmp/deno-sidecar/aarch64/deno /tmp/deno-sidecar/x86_64/deno -output vendor/binaries/deno
chmod +x vendor/binaries/deno
rm -rf /tmp/deno-sidecar
echo "  deno: $(vendor/binaries/deno --version | head -1)"
