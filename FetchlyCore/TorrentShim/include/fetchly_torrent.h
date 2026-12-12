// A plain C face for libtorrent, so Swift never sees C++. Torrents are known by
// the caller's own number, given when adding; everything returned is plain
// data, and nothing thrown crosses this line.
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
    /// Listen and connect only through this network interface, such as
    /// "utun4"; NULL or empty uses every interface.
    const char *interface_name;
    /// Bytes per second over every torrent; 0 for no limit.
    int download_limit;
    int upload_limit;
    /// Most peer connections over every torrent; 0 keeps libtorrent's default.
    int connections_limit;
    bool dht;
    bool local_discovery;
    /// UPnP and NAT-PMP port mapping on the router.
    bool port_mapping;
    /// Refuse peers that don't encrypt the connection.
    bool require_encryption;
    /// Files added from now on carry ".fetchlydownload" until they are
    /// complete, then get their own name back. Files already on disk keep
    /// their names, so a torrent added to seed finds them.
    bool partial_extension;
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
    bool has_metadata;
    /// 0 to 1, of the files that are wanted.
    double progress;
    int64_t total_wanted;
    int64_t total_done;
    /// Since the torrent was first added, kept in its resume data.
    int64_t all_time_upload;
    int64_t all_time_download;
    /// Bytes per second of file data.
    int32_t download_rate;
    int32_t upload_rate;
    int32_t peers;
    int32_t seeds;
    int32_t pieces_total;
    int32_t pieces_done;
    int64_t seeding_seconds;
    char name[256];
    /// Empty unless the torrent stopped on an error.
    char error[256];
} ft_status;

typedef struct {
    /// The caller's number for the torrent.
    int64_t id;
    const char *save_path;
    /// A .torrent file's bytes; or else `magnet` is used.
    const void *torrent;
    size_t torrent_size;
    const char *magnet;
    /// Resume data saved earlier; used before `torrent` and `magnet`.
    const void *resume;
    size_t resume_size;
    /// One priority per file, 0 (skip) to 7 (top); NULL leaves them as they are.
    const uint8_t *file_priorities;
    size_t file_priority_count;
    /// Fetch the metadata only: every file starts skipped.
    bool metadata_only;
    bool paused;
    bool sequential;
} ft_add_params;

typedef enum {
    FT_ALERT_METADATA = 1,
    FT_ALERT_FINISHED = 2,
    /// The torrent stopped on an error; `message` says why.
    FT_ALERT_ERROR = 3,
    /// `data` holds resume data to keep.
    FT_ALERT_RESUME_DATA = 4,
    FT_ALERT_RESUME_FAILED = 5,
    /// The session couldn't listen; `id` is 0.
    FT_ALERT_LISTEN_FAILED = 6,
    /// The files are in their new folder, which `message` holds.
    FT_ALERT_STORAGE_MOVED = 7,
    FT_ALERT_STORAGE_MOVE_FAILED = 8,
} ft_alert_type;

typedef struct {
    ft_alert_type type;
    int64_t id;
    /// Valid until the next call to ft_pop_alerts.
    const uint8_t *data;
    size_t size;
    char message[256];
} ft_alert;

typedef struct {
    /// Inside the torrent, with "/" between folders.
    char path[1024];
    int64_t size;
    int64_t done;
    uint8_t priority;
    /// Filler that aligns the next file to a piece; never shown.
    bool pad;
    /// The pieces the file begins and ends in.
    int32_t first_piece;
    int32_t last_piece;
} ft_file;

typedef struct {
    /// "address:port", with brackets around an IPv6 address.
    char address[64];
    /// The program the peer says it runs.
    char client[64];
    /// Bytes per second of file data.
    int32_t download_rate;
    int32_t upload_rate;
    /// 0 to 1 of the torrent the peer has.
    float progress;
    bool seed;
    /// The peer connected to us.
    bool incoming;
    bool encrypted;
    bool utp;
} ft_peer;

typedef enum {
    FT_TRACKER_IDLE = 0,
    FT_TRACKER_WORKING = 1,
    FT_TRACKER_UPDATING = 2,
    FT_TRACKER_ERROR = 3,
} ft_tracker_state;

typedef struct {
    char url[512];
    int32_t tier;
    ft_tracker_state state;
    /// The tracker's own message, or the error.
    char message[256];
    /// From the tracker's last answer; -1 when unknown.
    int32_t seeds;
    int32_t peers;
    /// Seconds until the next announce; -1 when none is planned.
    int64_t next_announce;
} ft_tracker;

typedef struct {
    char name[256];
    int64_t total_size;
    int32_t file_count;
    /// The v1 info-hash in hex, or the v2 one cut to 40 characters.
    char info_hash[41];
    bool is_private;
} ft_info;

ft_session *ft_session_new(const ft_settings *settings);
void ft_apply_settings(ft_session *session, const ft_settings *settings);
/// The port the session listens on, 0 when not listening.
int ft_listen_port(ft_session *session);
void ft_session_free(ft_session *session);

/// False with the reason in `error`.
bool ft_add(ft_session *session, const ft_add_params *params, char *error, size_t error_size);
/// False when the torrent is unknown.
bool ft_get_status(ft_session *session, int64_t id, ft_status *status);
void ft_pause(ft_session *session, int64_t id);
void ft_resume(ft_session *session, int64_t id);
void ft_remove(ft_session *session, int64_t id, bool delete_files);
/// Writes what is still in memory to disk, then hands the torrent's resume
/// data over as FT_ALERT_RESUME_DATA, or FT_ALERT_RESUME_FAILED.
void ft_save_resume(ft_session *session, int64_t id);
/// Bytes per second for one torrent; 0 for no limit.
void ft_set_limits(ft_session *session, int64_t id, int download_limit, int upload_limit);
/// In order, the first and last piece of every wanted file before the rest,
/// so a video can play before it is complete.
void ft_set_sequential(ft_session *session, int64_t id, bool sequential);
void ft_set_file_priorities(ft_session *session, int64_t id, const uint8_t *priorities, size_t count);
/// Checks the files on disk again; the torrent downloads what is missing.
void ft_force_recheck(ft_session *session, int64_t id);
/// Moves the files to `path`, answered by FT_ALERT_STORAGE_MOVED or
/// FT_ALERT_STORAGE_MOVE_FAILED. Fails when a file is already there.
void ft_move_storage(ft_session *session, int64_t id, const char *path);
/// Fills up to `max` peers and returns how many it filled.
int ft_get_peers(ft_session *session, int64_t id, ft_peer *peers, int max);
/// Fills up to `max` trackers and returns how many it filled.
int ft_get_trackers(ft_session *session, int64_t id, ft_tracker *trackers, int max);
/// Replaces the torrent's trackers; a lower tier is asked first.
void ft_set_trackers(ft_session *session, int64_t id, const char *const *urls, const int32_t *tiers, size_t count);
/// Sets `have[i]` to 1 for each piece the torrent has, up to `max`, and
/// returns how many pieces it has in all; 0 before its metadata is known.
int ft_get_pieces(ft_session *session, int64_t id, uint8_t *have, int max);
/// Fills up to `max` files from index `first` and returns how many the
/// torrent has; 0 before its metadata is known.
int ft_get_files(ft_session *session, int64_t id, int first, ft_file *files, int max);
/// The torrent's metadata as .torrent bytes, freed with ft_free; false before
/// it is known.
bool ft_torrent_file(ft_session *session, int64_t id, uint8_t **data, size_t *size);
/// Moves the alerts that came in since the last call into `alerts`; returns
/// how many.
int ft_pop_alerts(ft_session *session, ft_alert *alerts, int max);
/// Refuses peers, and trackers, at these addresses; nothing replaces the
/// list. `v4` holds `v4_count` ranges of 8 bytes, the first address then
/// the last, `v6` holds `v6_count` ranges of 32 bytes, in network order.
void ft_set_ip_filter(ft_session *session, const uint8_t *v4, size_t v4_count, const uint8_t *v6, size_t v6_count);

/// Adds a peer by address, such as a seeder on the same machine.
void ft_connect_peer(ft_session *session, int64_t id, const char *ip, int port);

/// Reads .torrent bytes without a session. Fills up to `max` files from
/// index `first`.
bool ft_parse_torrent(const void *torrent, size_t size, ft_info *info, int first, ft_file *files, int max,
                      char *error, size_t error_size);
/// A magnet link for .torrent bytes, freed with ft_free; NULL when they don't parse.
char *ft_magnet_link(const void *torrent, size_t size);

/// The info-hash a magnet link names, in hex as ft_info gives it, into
/// `hash` (41 bytes). False when the link names none.
bool ft_magnet_info_hash(const char *magnet, char *hash);
typedef struct {
    /// A file or a folder; a folder's .DS_Store and "._" files are left out.
    const char *path;
    /// Tracker addresses, each with its tier.
    const char *const *trackers;
    const int32_t *tracker_tiers;
    size_t tracker_count;
    /// Web servers that have the same files.
    const char *const *web_seeds;
    size_t web_seed_count;
    /// Both may be NULL.
    const char *comment;
    const char *creator;
    bool is_private;
    /// Bytes, a power of two from 16 KiB; 0 lets libtorrent pick.
    int piece_size;
    /// Called after each piece is hashed; returning false stops the work.
    /// May be NULL.
    bool (*progress)(void *context, int done, int total);
    void *context;
} ft_create_params;

/// Makes .torrent bytes for a file or a folder, freed with ft_free.
bool ft_create_torrent(const ft_create_params *params, uint8_t **data, size_t *size, char *error, size_t error_size);
void ft_free(void *pointer);

#ifdef __cplusplus
}
#endif

#endif
