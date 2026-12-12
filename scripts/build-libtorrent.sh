#!/usr/bin/env bash
# Builds the torrent engine into FetchlyCore/Binaries/CLibtorrentShim.xcframework:
# OpenSSL, libtorrent and the C shim in FetchlyCore/TorrentShim, static, for
# arm64 and x86_64, merged into one library behind the shim's C header.
# Not committed to git (see .gitignore): run this once after cloning, and
# again after changing scripts/torrent-pins.sh or the shim.
#
# Needs Xcode's command line tools and perl, both on every Mac with Xcode.
# CMake is downloaded at a pinned version when the Mac has none.
#
# OpenSSL and libtorrent are built again only when the pins or this script
# change; the shim is built every time, which takes seconds.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=torrent-pins.sh
source scripts/torrent-pins.sh

ROOT=$PWD
WORK="$ROOT/build/torrent"
SHIM="$ROOT/FetchlyCore/TorrentShim"
OUT="$ROOT/FetchlyCore/Binaries/CLibtorrentShim.xcframework"
DEPLOYMENT_TARGET="14.0"
JOBS=$(sysctl -n hw.ncpu)
ARCHS=(arm64 x86_64)

mkdir -p "$WORK/downloads" "$WORK/src"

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

if command -v cmake >/dev/null; then
  CMAKE=$(command -v cmake)
else
  CMAKE="$WORK/src/cmake/CMake.app/Contents/bin/cmake"
  [ -x "$CMAKE" ] || unpack cmake "$(fetch "$CMAKE_URL" "$CMAKE_SHA256")"
fi
echo "==> Using $("$CMAKE" --version | head -1)"

STAMP=$(cat scripts/torrent-pins.sh scripts/build-libtorrent.sh | shasum -a 256 | awk '{print $1}')

build_dependencies() {
  local arch=$1 prefix=$2
  local build="$WORK/$arch"
  rm -rf "$build"
  mkdir -p "$build/openssl"

  echo "==> OpenSSL $OPENSSL_VERSION for $arch"
  (
    cd "$build/openssl"
    "$WORK/src/openssl/Configure" "darwin64-$arch-cc" no-shared no-tests no-docs no-apps \
      no-module no-engine no-legacy "--prefix=$prefix" --libdir=lib \
      "-mmacosx-version-min=$DEPLOYMENT_TARGET" >/dev/null
    make -j"$JOBS" >/dev/null
    make install_sw >/dev/null
  )

  echo "==> libtorrent $LIBTORRENT_VERSION for $arch"
  # -w: libtorrent's own warnings are not ours to fix and would bury real errors.
  "$CMAKE" -S "$WORK/src/libtorrent" -B "$build/libtorrent" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_CXX_FLAGS=-w \
    -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DCMAKE_CXX_STANDARD=17 \
    -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DBUILD_SHARED_LIBS=OFF \
    -DOPENSSL_ROOT_DIR="$prefix" \
    -DOPENSSL_USE_STATIC_LIBS=ON \
    -DBoost_INCLUDE_DIR="$WORK/src/boost" \
    -Ddeprecated-functions=OFF \
    -Dwebtorrent=OFF \
    -Di2p=OFF \
    -Dlogging=OFF >/dev/null
  "$CMAKE" --build "$build/libtorrent" --parallel "$JOBS" >/dev/null
  "$CMAKE" --install "$build/libtorrent" >/dev/null

  echo "$STAMP" > "$prefix/stamp"
}

LIBS=()
for arch in "${ARCHS[@]}"; do
  prefix="$WORK/$arch-prefix"
  if [ "$(cat "$prefix/stamp" 2>/dev/null)" != "$STAMP" ]; then
    if [ ! -d "$WORK/src/libtorrent" ] || [ ! -f "$WORK/src/stamp" ] || [ "$(cat "$WORK/src/stamp")" != "$STAMP" ]; then
      unpack libtorrent "$(fetch "$LIBTORRENT_URL" "$LIBTORRENT_SHA256")"
      unpack boost "$(fetch "$BOOST_URL" "$BOOST_SHA256")"
      unpack openssl "$(fetch "$OPENSSL_URL" "$OPENSSL_SHA256")"
      echo "$STAMP" > "$WORK/src/stamp"
    fi
    rm -rf "$prefix"
    build_dependencies "$arch" "$prefix"
  fi

  echo "==> Shim for $arch"
  "$CMAKE" -S "$SHIM" -B "$WORK/$arch-shim" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DCMAKE_PREFIX_PATH="$prefix" \
    -DOPENSSL_ROOT_DIR="$prefix" \
    -DOPENSSL_USE_STATIC_LIBS=ON \
    -DBoost_INCLUDE_DIR="$WORK/src/boost" >/dev/null
  "$CMAKE" --build "$WORK/$arch-shim" --parallel "$JOBS" >/dev/null

  merged="$WORK/$arch-merged/libCLibtorrentShim.a"
  mkdir -p "$(dirname "$merged")"
  libtool -static -no_warning_for_no_symbols -o "$merged" \
    "$WORK/$arch-shim/libCLibtorrentShim.a" \
    "$prefix/lib/libtorrent-rasterbar.a" "$prefix/lib/libssl.a" "$prefix/lib/libcrypto.a"
  LIBS+=("$merged")
done

echo "==> Packaging"
mkdir -p "$WORK/universal"
lipo -create "${LIBS[@]}" -output "$WORK/universal/libCLibtorrentShim.a"
rm -rf "$WORK/headers" "$OUT"
cp -R "$SHIM/include" "$WORK/headers"
xcodebuild -create-xcframework -library "$WORK/universal/libCLibtorrentShim.a" \
  -headers "$WORK/headers" -output "$OUT" >/dev/null
echo "==> $OUT ($(du -sh "$OUT" | awk '{print $1}'))"
