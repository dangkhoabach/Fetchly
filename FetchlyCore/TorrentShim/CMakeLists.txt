# The C shim over libtorrent, built by scripts/build-libtorrent.sh against the
# libtorrent it just built, so both share the same compile definitions.
cmake_minimum_required(VERSION 3.20)
project(CLibtorrentShim LANGUAGES CXX)

find_package(LibtorrentRasterbar REQUIRED)

add_library(CLibtorrentShim STATIC fetchly_torrent.cpp)
target_include_directories(CLibtorrentShim PRIVATE include)
target_link_libraries(CLibtorrentShim PRIVATE LibtorrentRasterbar::torrent-rasterbar)
set_target_properties(CLibtorrentShim PROPERTIES CXX_STANDARD 17 CXX_STANDARD_REQUIRED ON)
