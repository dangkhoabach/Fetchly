/// First line of a stand-in "yt-dlp" that downloads nothing real: it
/// refuses to resolve (`-J`), so a media job goes to yt-dlp itself, as it
/// did before resolving existed.
let refuseResolving = #"case " $* " in *" -J "*) echo "ERROR: this stand-in doesn't resolve" >&2; exit 1;; esac"#
