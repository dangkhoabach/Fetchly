#!/usr/bin/env bash
# Pinned sources for the torrent engine, sourced by build-libtorrent.sh, which
# downloads each file, checks it against the hash here and refuses to build
# with anything else. CI keys its cache on this file's hash.
#
# Only variable assignments here: this is sourced, never run.
#
# To bump one: change its version, URL and hash together. Take the hash from
# the project's own checksum file (OpenSSL's .sha256, Boost's .txt, CMake's
# SHA-256.txt) or, for libtorrent, from the digest GitHub shows for the
# release asset.

# libtorrent-rasterbar (BSD-3-Clause). The 2.1 branch, which qBittorrent ships
# by default since 5.3.
LIBTORRENT_VERSION="2.1.3"
LIBTORRENT_URL="https://github.com/arvidn/libtorrent/releases/download/v$LIBTORRENT_VERSION/libtorrent-rasterbar-$LIBTORRENT_VERSION.tar.gz"
LIBTORRENT_SHA256="de05681acc564651211b4351af7d633a7a225587f0604611d657729dec299ae6"

# Boost (BSL-1.0). Only its headers are used: Asio and friends.
BOOST_VERSION="1.92.0"
BOOST_URL="https://github.com/boostorg/boost/releases/download/boost-$BOOST_VERSION/boost-$BOOST_VERSION-b2-nodocs.tar.xz"
BOOST_SHA256="ea7b982002cc9dfbe59b0b217b206f470dc75f3de0bb2973d844118934d82411"

# OpenSSL (Apache-2.0), the 3.5 long-term support branch: HTTPS trackers and
# web seeds, and SHA-1/SHA-256 for piece hashes.
OPENSSL_VERSION="3.5.10"
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"
OPENSSL_SHA256="809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"

# CMake, a build tool only: used when the Mac has no cmake of its own.
CMAKE_VERSION="4.5.1"
CMAKE_URL="https://github.com/Kitware/CMake/releases/download/v$CMAKE_VERSION/cmake-$CMAKE_VERSION-macos-universal.tar.gz"
CMAKE_SHA256="e1fb288543e4eb2a410e385ecebc64323bda51f0205782f2b094ccd5d572ca2d"
