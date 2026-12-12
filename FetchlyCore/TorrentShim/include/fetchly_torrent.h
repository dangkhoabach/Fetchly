// A plain C face for libtorrent, so Swift never sees C++. Torrents are known by
// a small number the shim hands out; everything returned is plain data.
#ifndef FETCHLY_TORRENT_H
#define FETCHLY_TORRENT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ft_session ft_session;

typedef struct {
    /// Sent to trackers and peers, such as "Fetchly/3.3.0".
    const char *user_agent;
    /// The start of the peer id, such as "-FE3300-".
    const char *peer_fingerprint;
    /// 0 picks a free port.
    int listen_port;
} ft_settings;

typedef enum {
    FT_STATE_CHECKING = 0,
    FT_STATE_METADATA = 1,
    FT_STATE_DOWNLOADING = 2,
    FT_STATE_FINISHED = 3,
    FT_STATE_SEEDING = 4,
} ft_state;

typedef struct {
    ft_state state;
    bool paused;
    /// 0 to 1, of the files that are wanted.
    double progress;
    int64_t total_wanted;
    int64_t total_done;
    int64_t uploaded;
    /// Bytes per second of file data.
    int32_t download_rate;
    int32_t upload_rate;
    int32_t peers;
    int32_t seeds;
    char name[256];
    /// Empty unless the torrent stopped on an error.
    char error[256];
} ft_status;

ft_session *ft_session_new(const ft_settings *settings);
void ft_session_free(ft_session *session);

/// Adds a magnet link or the path of a .torrent file, saving into `save_path`.
/// Returns the torrent's number, or 0 with the reason in `error`.
uint32_t ft_add(ft_session *session, const char *source, const char *save_path,
                char *error, size_t error_size);

/// False when the number is unknown.
bool ft_get_status(ft_session *session, uint32_t torrent, ft_status *status);

void ft_pause(ft_session *session, uint32_t torrent);
void ft_resume(ft_session *session, uint32_t torrent);
void ft_remove(ft_session *session, uint32_t torrent, bool delete_files);

#ifdef __cplusplus
}
#endif

#endif
