#!/usr/bin/env bash
# Builds the ffmpeg and ffprobe bundled in Contents/Resources/bin from pinned
# sources (scripts/sidecar-pins.sh) into vendor/binaries/: each one file
# holding an arm64 and an x86_64 build, so it runs natively on both chips.
# yt-dlp needs ffprobe beside ffmpeg for some steps, such as putting a
# thumbnail into an MKV.
#
# LGPL only: no --enable-gpl, no nonfree parts, nothing found on the Mac by
# itself (--disable-autodetect). H.264 is encoded by Apple's VideoToolbox, AAC
# by ffmpeg's own encoder, MP3 by LAME, HTTPS through Secure Transport; AV1
# is decoded by dav1d.
#
# Needs Xcode's command line tools, which bring python3 for Meson. Run by fetch-sidecars.sh; built again only
# when the pins or this script change.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=sidecar-pins.sh
source scripts/sidecar-pins.sh

ROOT=$PWD
WORK="$ROOT/build/ffmpeg"
OUT="$ROOT/vendor/binaries"
PROGRAMS=(ffmpeg ffprobe)
DEPLOYMENT_TARGET="14.0"
JOBS=$(sysctl -n hw.ncpu)
ARCHS=(arm64 x86_64)

STAMP=$(cat scripts/sidecar-pins.sh scripts/build-ffmpeg.sh | shasum -a 256 | awk '{print $1}')
if [ -x "$OUT/ffmpeg" ] && [ -x "$OUT/ffprobe" ] && [ "$(cat "$WORK/stamp" 2>/dev/null)" = "$STAMP" ]; then
  echo "  ffmpeg: up to date ($("$OUT/ffmpeg" -version | head -1))"
  exit 0
fi

mkdir -p "$WORK/downloads" "$WORK/src" "$OUT"

# Downloads a file once and checks it against its pinned hash every time.
fetch() {
  local url=$1 sha=$2
  local file="$WORK/downloads/$(basename "$url")"
  if [ ! -f "$file" ] || [ "$(shasum -a 256 "$file" | awk '{print $1}')" != "$sha" ]; then
    echo "==> Downloading $(basename "$url")" >&2
    curl -fL --retry 3 -o "$file.part" "$url"
    local actual
    actual=$(shasum -a 256 "$file.part" | awk '{print $1}')
    if [ "$actual" != "$sha" ]; then
      rm -f "$file.part"
      echo "Error: $(basename "$url") has SHA-256 $actual, expected $sha" >&2
      exit 1
    fi
    mv "$file.part" "$file"
  fi
  echo "$file"
}

# Unpacks a tarball into src/<name>, dropping its top folder.
unpack() {
  local name=$1 tarball=$2
  rm -rf "$WORK/src/$name"
  mkdir -p "$WORK/src/$name"
  tar -xf "$tarball" -C "$WORK/src/$name" --strip-components 1
}

unpack ffmpeg "$(fetch "$FFMPEG_URL" "$FFMPEG_SHA256")"
unpack lame "$(fetch "$LAME_URL" "$LAME_SHA256")"
unpack dav1d "$(fetch "$DAV1D_URL" "$DAV1D_SHA256")"
unpack nasm "$(fetch "$NASM_URL" "$NASM_SHA256")"
unpack meson "$(fetch "$MESON_URL" "$MESON_SHA256")"
unpack ninja "$(fetch "$NINJA_URL" "$NINJA_SHA256")"
unpack pkgconf "$(fetch "$PKGCONF_URL" "$PKGCONF_SHA256")"

# Runs a build step quietly, showing its output only when it fails: the
# sources' own warnings are not ours to fix and would bury real errors.
quiet() {
  local log
  log=$(mktemp)
  "$@" >"$log" 2>&1 || { tail -40 "$log" >&2; rm -f "$log"; exit 1; }
  rm -f "$log"
}

echo "==> Build tools for this Mac"
TOOLS="$WORK/tools"
rm -rf "$TOOLS"
mkdir -p "$TOOLS"
(
  cd "$WORK/src/nasm"
  quiet ./configure
  quiet make -j"$JOBS" nasm
)
(
  cd "$WORK/src/ninja"
  quiet python3 configure.py --bootstrap
)
(
  cd "$WORK/src/pkgconf"
  quiet ./configure --disable-shared
  quiet make -j"$JOBS"
)
ln -s "$WORK/src/nasm/nasm" "$WORK/src/ninja/ninja" "$WORK/src/pkgconf/pkgconf" "$TOOLS/"
# Found on the PATH rather than by their full paths, which ffmpeg would record.
export PATH="$TOOLS:$PATH"

for arch in "${ARCHS[@]}"; do
  prefix="$WORK/$arch-prefix"
  build="$WORK/$arch"
  rm -rf "$prefix" "$build"
  mkdir -p "$build/lame" "$build/ffmpeg"
  case $arch in
    arm64) host=aarch64-apple-darwin cpu=aarch64 ;;
    x86_64) host=x86_64-apple-darwin cpu=x86_64 ;;
  esac
  flags="-arch $arch -mmacosx-version-min=$DEPLOYMENT_TARGET"

  echo "==> dav1d $DAV1D_VERSION for $arch"
  cat > "$build/cross.txt" <<CROSS
[binaries]
c = ['clang', '-arch', '$arch']
ar = 'ar'
strip = 'strip'
nasm = 'nasm'

[built-in options]
c_args = ['-mmacosx-version-min=$DEPLOYMENT_TARGET']
c_link_args = ['-arch', '$arch', '-mmacosx-version-min=$DEPLOYMENT_TARGET']

[host_machine]
system = 'darwin'
cpu_family = '$cpu'
cpu = '$cpu'
endian = 'little'
CROSS
  quiet python3 "$WORK/src/meson/meson.py" setup "$build/dav1d" "$WORK/src/dav1d" \
    --cross-file "$build/cross.txt" --prefix "$prefix" --libdir lib \
    --buildtype release --default-library static -Denable_tools=false -Denable_tests=false
  quiet ninja -C "$build/dav1d" install

  echo "==> LAME $LAME_VERSION for $arch"
  (
    cd "$build/lame"
    quiet "$WORK/src/lame/configure" --host="$host" --prefix="$prefix" \
      --disable-shared --enable-static --disable-frontend --disable-decoder \
      CC=clang CFLAGS="$flags -O2" LDFLAGS="$flags"
    quiet make -j"$JOBS"
    quiet make install
  )

  # Built inside its own copy of the source and pointed at LAME by a relative
  # path: ffmpeg -buildconf shows its configure line to anyone, so it must
  # not carry this Mac's folders. No --prefix for the same reason; nothing is
  # installed. -liconv: macOS keeps iconv in its own library, which configure
  # misses when cross-compiling.
  echo "==> FFmpeg $FFMPEG_VERSION for $arch"
  cp -R "$WORK/src/ffmpeg/." "$build/ffmpeg"
  (
    cd "$build/ffmpeg"
    PKG_CONFIG_PATH="$prefix/lib/pkgconfig" quiet ./configure \
      --enable-cross-compile --target-os=darwin --arch="$arch" --cc=clang \
      --extra-cflags="$flags -I../../$arch-prefix/include" --extra-ldflags="$flags -L../../$arch-prefix/lib" \
      --extra-libs=-liconv --pkg-config=pkgconf --pkg-config-flags=--static \
      --disable-autodetect --disable-debug --disable-doc --disable-ffplay \
      --enable-static --disable-shared \
      --enable-pthreads --enable-zlib --enable-bzlib --enable-iconv \
      --enable-videotoolbox --enable-audiotoolbox --enable-securetransport \
      --enable-libmp3lame --enable-libdav1d
    quiet make -j"$JOBS" "${PROGRAMS[@]}"
  )
  for program in "${PROGRAMS[@]}"; do
    strip -x "$build/ffmpeg/$program"
    [ "$(lipo -archs "$build/ffmpeg/$program")" = "$arch" ] || {
      echo "Error: the $arch $program is not $arch only." >&2
      exit 1
    }
  done
done

for program in "${PROGRAMS[@]}"; do
  lipo -create "$WORK/arm64/ffmpeg/$program" "$WORK/x86_64/ffmpeg/$program" -output "$OUT/$program"
  chmod +x "$OUT/$program"
  # A GPL or nonfree part could not be shipped the way the app ships ffmpeg.
  if "$OUT/$program" -hide_banner -buildconf | grep -qE -- '--enable-(gpl|nonfree)'; then
    echo "Error: $program was configured with GPL or nonfree parts." >&2
    exit 1
  fi
  if strings -a "$OUT/$program" | grep -qF "$ROOT"; then
    echo "Error: $program holds this Mac's folder $ROOT." >&2
    exit 1
  fi
done
echo "$STAMP" > "$WORK/stamp"
echo "  ffmpeg: $("$OUT/ffmpeg" -version | head -1) ($(lipo -archs "$OUT/ffmpeg"), with ffprobe)"
