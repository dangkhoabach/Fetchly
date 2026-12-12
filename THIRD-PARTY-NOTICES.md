# Third-Party Notices

This app bundles the following third-party binaries as sidecars
(`vendor/binaries/`, fetched via `scripts/fetch-sidecars.sh`, not part of
this repo's own source), and links the torrent engine listed after them.

## yt-dlp

- Source: https://github.com/yt-dlp/yt-dlp
- License: [Unlicense](https://github.com/yt-dlp/yt-dlp/blob/master/LICENSE) (public domain)
- No redistribution obligations.

## ffmpeg

- Build source: https://evermeet.cx/ffmpeg/ (static macOS binary, x86_64 —
  evermeet.cx does not publish arm64 builds; runs via Rosetta 2 on Apple
  Silicon)
- Pinned version: **9.0.1**, fetched from its versioned URL and checked against
  a SHA-256 recorded in `scripts/fetch-sidecars.sh`, so the bundled binary is
  always a known, reproducible build rather than whatever was current that day
- Upstream project: https://ffmpeg.org/
- **License: GPL v3** (this specific build is compiled with `--enable-gpl
  --enable-version3` and includes GPL-licensed components such as libx264/libx265)

Because this build is GPL-licensed, redistributing it requires making the
corresponding source available. FFmpeg's source is public
(https://ffmpeg.org/download.html, https://git.ffmpeg.org/ffmpeg.git) and
evermeet.cx documents the exact build configuration used for each release at
https://evermeet.cx/ffmpeg/ — this notice serves as the required offer of
source access for the exact ffmpeg binary bundled with this app.

**If Fetchly is ever distributed as closed-source or under a
non-GPL-compatible license, this ffmpeg dependency needs to either be
swapped for an LGPL-only build (drop `--enable-gpl`/`--enable-version3`
components like libx264) or be re-evaluated with legal advice before
release.**

## Torrent engine

`scripts/build-libtorrent.sh` builds these from source at the versions and
SHA-256 pinned in `scripts/torrent-pins.sh`, and the app links them
statically. None of their source is part of this repo.

### libtorrent

- Source: https://github.com/arvidn/libtorrent
- Pinned version: **2.1.3**
- License: BSD 3-Clause, below. libtorrent's
  [LICENSE](https://github.com/arvidn/libtorrent/blob/v2.1.3/LICENSE) also
  carries the notices of the small parts it includes from others, each under
  its own terms: puff (zlib license), ed25519 (zlib license), SHA-1 and
  SHA-256 (public domain), and a macOS routing header (`route.h`, Apple
  Public Source License 2.0), which is used unmodified.

```
Copyright (c) 2003-2020, Arvid Norberg
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

    * Redistributions of source code must retain the above copyright
      notice, this list of conditions and the following disclaimer.
    * Redistributions in binary form must reproduce the above copyright
      notice, this list of conditions and the following disclaimer in
      the documentation and/or other materials provided with the distribution.
    * Neither the name of the author nor the names of its
      contributors may be used to endorse or promote products derived
      from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE
LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.
```

### Boost

- Source: https://www.boost.org/
- Pinned version: **1.92.0**, headers only
- License: [Boost Software License 1.0](https://www.boost.org/LICENSE_1_0.txt).
  It asks nothing of copies that are only machine code, such as this app.

### OpenSSL

- Source: https://github.com/openssl/openssl
- Pinned version: **3.5.10** (long-term support)
- License: [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0)
- Copyright (c) 1998-2026 The OpenSSL Project Authors. Copyright (c)
  1995-1998 Eric A. Young, Tim J. Hudson. All rights reserved.
