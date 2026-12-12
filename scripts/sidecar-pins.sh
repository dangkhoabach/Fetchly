#!/usr/bin/env bash
# Pinned versions and checksums of the tools bundled in Contents/Resources/bin,
# sourced by fetch-sidecars.sh, build-ffmpeg.sh and release.sh, so the three
# can't drift apart.
#
# Only variable assignments here — this is sourced, never run.

# ffmpeg is built from source by build-ffmpeg.sh, LGPL only, for both chips.
# Hashes match Homebrew's formulas for the same tarballs (Meson's, its GitHub release). To bump:
# set the version, URL and hash, then run scripts/build-ffmpeg.sh.
FFMPEG_VERSION="9.1"
FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz"
FFMPEG_SHA256="1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433"
# LAME, the MP3 encoder (LGPL), linked into ffmpeg.
LAME_VERSION="4.1"
LAME_URL="https://downloads.sourceforge.net/project/lame/lame/$LAME_VERSION/lame-$LAME_VERSION.tar.gz"
LAME_SHA256="9e429838b6f7d222c1c8b13aba22adf51a3dbb5e85ef835a1a9dc3d17967bb11"
# dav1d, the AV1 decoder (BSD), linked into ffmpeg: yt-dlp picks AV1 first, and
# converting it to H.264 needs it decoded.
DAV1D_VERSION="1.5.5"
DAV1D_URL="https://code.videolan.org/videolan/dav1d/-/archive/$DAV1D_VERSION/dav1d-$DAV1D_VERSION.tar.bz2"
DAV1D_SHA256="afc5378daba30eafd11d7b4f0ec863270d7b175f38393a2e1e0ff76f3a45c8b9"
# Used only while building, never bundled: NASM assembles the Intel code,
# Meson and Ninja build dav1d, pkgconf tells ffmpeg's configure where it is.
NASM_URL="https://www.nasm.us/pub/nasm/releasebuilds/3.02/nasm-3.02.tar.xz"
NASM_SHA256="87336eba53b4acfe917424ab5d500d2b0054d9f5148d35c2273ccf2cfb712f0d"
# Meson 1.11 is the last to run on the python3 Xcode brings (3.9); 1.12 needs 3.10.
MESON_URL="https://github.com/mesonbuild/meson/releases/download/1.11.2/meson-1.11.2.tar.gz"
MESON_SHA256="698feae069cef3ecd4d7aaf281d7df359bdfcf555a9a1564383d3b913fa8a736"
NINJA_URL="https://github.com/ninja-build/ninja/archive/refs/tags/v1.13.2.tar.gz"
NINJA_SHA256="974d6b2f4eeefa25625d34da3cb36bdcebe7fbce40f4c16ac0835fd1c0cbae17"
PKGCONF_URL="https://distfiles.ariadne.space/pkgconf/pkgconf-3.0.11.tar.xz"
PKGCONF_SHA256="d0cd841bc8e55b9da888106c00dc256d05b7d1d8e5a46f4be4eb4c5125bd2dc4"

# Deno, the JavaScript runtime yt-dlp uses for YouTube; it finds it on the PATH the app sets.
# One zip per chip, joined into one file by fetch-sidecars.sh. Hashes from the release's own
# .sha256sum files. To bump: set DENO_VERSION and both hashes from
# https://github.com/denoland/deno/releases/tag/v$DENO_VERSION.
DENO_VERSION="2.9.9"
DENO_ARM64_ZIP_SHA256="09a92f9c78ae8f6215631156dd5585f038aa81f9e20d185d6f8a7dcfe925e17f"
DENO_X86_64_ZIP_SHA256="a9b39ef1fb1839eb3a5c37573f3967ce43be4ea0cc0592cacec7a924b2f9e6cb"
