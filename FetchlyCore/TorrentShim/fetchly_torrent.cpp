// The C shim over libtorrent declared in include/fetchly_torrent.h. Every
// function catches what libtorrent throws: an exception must never cross into
// Swift.

#include "fetchly_torrent.h"

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/address.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/peer_info.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/write_resume_data.hpp>

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <mutex>
#include <string>
#include <vector>

namespace lt = libtorrent;

namespace {

struct pending_alert {
    ft_alert_type type;
    int64_t id;
    std::string message;
    std::vector<char> data;
};

void copy_text(char *to, size_t size, std::string const &text) {
    if (to == nullptr || size == 0) return;
    size_t n = std::min(size - 1, text.size());
    std::memcpy(to, text.data(), n);
    to[n] = '\0';
}

lt::settings_pack pack_of(ft_settings const *s) {
    lt::settings_pack pack;
    pack.set_str(lt::settings_pack::user_agent, s->user_agent ? s->user_agent : "");
    pack.set_str(lt::settings_pack::peer_fingerprint, s->peer_fingerprint ? s->peer_fingerprint : "");
    std::string const port = std::to_string(s->listen_port);
    std::string const device = s->interface_name ? s->interface_name : "";
    if (device.empty()) {
        pack.set_str(lt::settings_pack::listen_interfaces, "0.0.0.0:" + port + ",[::]:" + port);
        pack.set_str(lt::settings_pack::outgoing_interfaces, "");
    } else {
        // Bound to the device: when it goes away nothing listens or connects,
        // so traffic never falls back to another network.
        pack.set_str(lt::settings_pack::listen_interfaces, device + ":" + port);
        pack.set_str(lt::settings_pack::outgoing_interfaces, device);
    }
    pack.set_int(lt::settings_pack::download_rate_limit, s->download_limit);
    pack.set_int(lt::settings_pack::upload_rate_limit, s->upload_limit);
    if (s->connections_limit > 0) pack.set_int(lt::settings_pack::connections_limit, s->connections_limit);
    pack.set_bool(lt::settings_pack::enable_dht, s->dht);
    pack.set_bool(lt::settings_pack::enable_lsd, s->local_discovery);
    pack.set_bool(lt::settings_pack::enable_upnp, s->port_mapping);
    pack.set_bool(lt::settings_pack::enable_natpmp, s->port_mapping);
    int const policy = s->require_encryption ? lt::settings_pack::pe_forced : lt::settings_pack::pe_enabled;
    pack.set_int(lt::settings_pack::out_enc_policy, policy);
    pack.set_int(lt::settings_pack::in_enc_policy, policy);
    pack.set_int(lt::settings_pack::alert_mask,
                 lt::alert_category::error | lt::alert_category::status | lt::alert_category::storage);
    return pack;
}

ft_state state_of(lt::torrent_status::state_t state) {
    switch (state) {
    case lt::torrent_status::downloading_metadata: return FT_STATE_METADATA;
    case lt::torrent_status::downloading: return FT_STATE_DOWNLOADING;
    case lt::torrent_status::finished: return FT_STATE_FINISHED;
    case lt::torrent_status::seeding: return FT_STATE_SEEDING;
    default: return FT_STATE_CHECKING;
    }
}

std::string hex_of(lt::sha1_hash const &hash) {
    static char const digits[] = "0123456789abcdef";
    std::string out;
    for (char c : hash) {
        auto const byte = static_cast<unsigned char>(c);
        out += digits[byte >> 4];
        out += digits[byte & 15];
    }
    return out;
}

void fill_file(ft_file *file, lt::file_storage const &fs, lt::file_index_t index) {
    *file = ft_file{};
    copy_text(file->path, sizeof file->path, fs.file_path(index));
    file->size = fs.file_size(index);
    file->pad = fs.pad_file_at(index);
    file->priority = 4;
    std::int64_t const length = fs.piece_length();
    std::int64_t const offset = fs.file_offset(index);
    std::int64_t const last_piece = std::max(0, fs.num_pieces() - 1);
    file->first_piece = std::int32_t(std::min(last_piece, offset / length));
    file->last_piece = std::int32_t(std::min(last_piece, (offset + std::max<std::int64_t>(file->size, 1) - 1) / length));
}

// With in-order download on, the first and last piece of every wanted file
// come before the rest: a player reads both ends of a video first.
void prioritize_edges(lt::torrent_handle const &handle) {
    if (!(handle.flags() & lt::torrent_flags::sequential_download)) return;
    auto const info = handle.torrent_file();
    if (!info) return;
    lt::file_storage const &fs = info->layout();
    std::vector<lt::download_priority_t> const files = handle.get_file_priorities();
    std::vector<std::pair<lt::piece_index_t, lt::download_priority_t>> pieces;
    for (int i = 0; i < fs.num_files(); ++i) {
        lt::file_index_t const index(i);
        if (fs.pad_file_at(index) || fs.file_size(index) == 0) continue;
        if (size_t(i) < files.size() && files[size_t(i)] == lt::dont_download) continue;
        ft_file file;
        fill_file(&file, fs, index);
        pieces.emplace_back(lt::piece_index_t(file.first_piece), lt::top_priority);
        pieces.emplace_back(lt::piece_index_t(file.last_piece), lt::top_priority);
    }
    if (!pieces.empty()) handle.prioritize_pieces(pieces);
}

bool copy_out(std::vector<char> const &bytes, uint8_t **data, size_t *size) {
    auto *copy = static_cast<uint8_t *>(std::malloc(bytes.size()));
    if (copy == nullptr) return false;
    std::memcpy(copy, bytes.data(), bytes.size());
    *data = copy;
    *size = bytes.size();
    return true;
}

}  // namespace

struct ft_session {
    lt::session session;
    std::mutex lock;
    std::map<int64_t, lt::torrent_handle> handles;
    std::map<lt::torrent_handle, int64_t> ids;
    std::deque<pending_alert> waiting;
    /// The alerts handed out last, whose data the caller may still read.
    std::vector<pending_alert> handed;

    explicit ft_session(lt::settings_pack pack) : session(lt::session_params(std::move(pack))) {}

    lt::torrent_handle find(int64_t id) {
        std::lock_guard<std::mutex> guard(lock);
        auto it = handles.find(id);
        return it == handles.end() ? lt::torrent_handle() : it->second;
    }

    int64_t id_of(lt::torrent_handle const &handle) {
        std::lock_guard<std::mutex> guard(lock);
        auto it = ids.find(handle);
        return it == ids.end() ? 0 : it->second;
    }
};

extern "C" {

ft_session *ft_session_new(const ft_settings *settings) {
    try {
        return new ft_session(pack_of(settings));
    } catch (...) {
        return nullptr;
    }
}

void ft_apply_settings(ft_session *session, const ft_settings *settings) {
    try {
        session->session.apply_settings(pack_of(settings));
    } catch (...) {
    }
}

int ft_listen_port(ft_session *session) {
    try {
        return session->session.listen_port();
    } catch (...) {
        return 0;
    }
}

void ft_session_free(ft_session *session) {
    delete session;
}

bool ft_add(ft_session *session, const ft_add_params *params, char *error, size_t error_size) {
    try {
        lt::error_code ec;
        lt::add_torrent_params p;
        bool from_link = false;
        bool const from_resume = params->resume != nullptr && params->resume_size > 0;
        if (from_resume) {
            p = lt::read_resume_data({static_cast<char const *>(params->resume), long(params->resume_size)}, ec);
        } else if (params->torrent != nullptr && params->torrent_size > 0) {
            p = lt::load_torrent_buffer({static_cast<char const *>(params->torrent), long(params->torrent_size)},
                                        ec, lt::load_torrent_limits{});
        } else if (params->magnet != nullptr) {
            p = lt::parse_magnet_uri(params->magnet, ec);
            from_link = true;
        } else {
            copy_text(error, error_size, "nothing to add");
            return false;
        }
        if (ec) {
            copy_text(error, error_size, ec.message());
            return false;
        }
        // Added from metadata or resume data: the link's peers still count,
        // and so do its trackers, such as one the .torrent file doesn't
        // list. Resume data already holds the trackers as the user left them.
        if (params->magnet != nullptr && !from_link) {
            lt::error_code magnet_ec;
            lt::add_torrent_params const link = lt::parse_magnet_uri(params->magnet, magnet_ec);
            if (!magnet_ec) {
                for (size_t i = 0; i < link.trackers.size() && !from_resume; ++i) {
                    if (std::find(p.trackers.begin(), p.trackers.end(), link.trackers[i]) != p.trackers.end()) continue;
                    p.trackers.push_back(link.trackers[i]);
                    p.tracker_tiers.resize(p.trackers.size() - 1, 0);
                    p.tracker_tiers.push_back(i < link.tracker_tiers.size() ? link.tracker_tiers[i] : 0);
                }
                p.peers.insert(p.peers.end(), link.peers.begin(), link.peers.end());
            }
        }
        p.save_path = params->save_path;
        if (params->file_priorities != nullptr) {
            p.file_priorities.clear();
            for (size_t i = 0; i < params->file_priority_count; ++i) {
                p.file_priorities.emplace_back(params->file_priorities[i]);
            }
        }
        // The app keeps its own queue, so libtorrent's queueing stays out of it.
        p.flags &= ~(lt::torrent_flags::auto_managed | lt::torrent_flags::paused |
                     lt::torrent_flags::sequential_download);
        p.flags |= lt::torrent_flags::duplicate_is_error;
        if (params->paused) p.flags |= lt::torrent_flags::paused;
        if (params->sequential) p.flags |= lt::torrent_flags::sequential_download;
        if (params->metadata_only) p.flags |= lt::torrent_flags::default_dont_download;

        lt::torrent_handle handle = session->session.add_torrent(std::move(p), ec);
        if (ec) {
            copy_text(error, error_size, ec.message());
            return false;
        }
        {
            std::lock_guard<std::mutex> guard(session->lock);
            session->handles[params->id] = handle;
            session->ids[handle] = params->id;
        }
        prioritize_edges(handle);
        return true;
    } catch (std::exception const &e) {
        copy_text(error, error_size, e.what());
        return false;
    } catch (...) {
        copy_text(error, error_size, "unknown error");
        return false;
    }
}

bool ft_get_status(ft_session *session, int64_t id, ft_status *status) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (!handle.is_valid()) return false;
        lt::torrent_status const st = handle.status();
        *status = ft_status{};
        status->state = state_of(st.state);
        status->paused = bool(st.flags & lt::torrent_flags::paused);
        status->has_metadata = st.has_metadata;
        status->progress = st.progress;
        status->total_wanted = st.total_wanted;
        status->total_done = st.total_wanted_done;
        status->all_time_upload = st.all_time_upload;
        status->all_time_download = st.all_time_download;
        status->download_rate = st.download_payload_rate;
        status->upload_rate = st.upload_payload_rate;
        status->peers = st.num_peers;
        status->seeds = st.num_seeds;
        status->pieces_total = st.pieces.size();
        status->pieces_done = st.num_pieces;
        status->seeding_seconds = st.seeding_duration.count();
        copy_text(status->name, sizeof status->name, st.name);
        if (st.errc) copy_text(status->error, sizeof status->error, st.errc.message());
        return true;
    } catch (...) {
        return false;
    }
}

void ft_pause(ft_session *session, int64_t id) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (handle.is_valid()) handle.pause();
    } catch (...) {
    }
}

void ft_resume(ft_session *session, int64_t id) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (handle.is_valid()) handle.resume();
    } catch (...) {
    }
}

void ft_remove(ft_session *session, int64_t id, bool delete_files) {
    try {
        lt::torrent_handle handle;
        {
            std::lock_guard<std::mutex> guard(session->lock);
            auto it = session->handles.find(id);
            if (it == session->handles.end()) return;
            handle = it->second;
            session->handles.erase(it);
            session->ids.erase(handle);
        }
        session->session.remove_torrent(handle, delete_files ? lt::session::delete_files : lt::remove_flags_t{});
    } catch (...) {
    }
}

void ft_save_resume(ft_session *session, int64_t id) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (handle.is_valid()) handle.save_resume_data(lt::torrent_handle::save_info_dict | lt::torrent_handle::flush_disk_cache);
    } catch (...) {
    }
}

void ft_set_limits(ft_session *session, int64_t id, int download_limit, int upload_limit) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (!handle.is_valid()) return;
        handle.set_download_limit(download_limit > 0 ? download_limit : -1);
        handle.set_upload_limit(upload_limit > 0 ? upload_limit : -1);
    } catch (...) {
    }
}

void ft_set_sequential(ft_session *session, int64_t id, bool sequential) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (!handle.is_valid()) return;
        if (sequential) {
            handle.set_flags(lt::torrent_flags::sequential_download);
            prioritize_edges(handle);
        } else {
            handle.unset_flags(lt::torrent_flags::sequential_download);
            // Back to what the files ask for, without the raised edges.
            handle.prioritize_files(handle.get_file_priorities());
        }
    } catch (...) {
    }
}

void ft_set_file_priorities(ft_session *session, int64_t id, const uint8_t *priorities, size_t count) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (!handle.is_valid()) return;
        std::vector<lt::download_priority_t> list;
        for (size_t i = 0; i < count; ++i) list.emplace_back(priorities[i]);
        handle.prioritize_files(list);
        prioritize_edges(handle);
    } catch (...) {
    }
}

void ft_force_recheck(ft_session *session, int64_t id) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (handle.is_valid()) handle.force_recheck();
    } catch (...) {
    }
}

void ft_move_storage(ft_session *session, int64_t id, const char *path) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (handle.is_valid()) handle.move_storage(path, lt::move_flags_t::fail_if_exist);
    } catch (...) {
    }
}

int ft_get_peers(ft_session *session, int64_t id, ft_peer *peers, int max) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (!handle.is_valid()) return 0;
        std::vector<lt::peer_info> list;
        handle.get_peer_info(list);
        int const count = std::min(max, int(list.size()));
        for (int i = 0; i < count; ++i) {
            lt::peer_info const &info = list[size_t(i)];
            ft_peer *peer = &peers[i];
            *peer = ft_peer{};
            lt::tcp::endpoint const remote = info.remote_endpoint();
            lt::address const ip = remote.address();
            std::string const host = ip.is_v6() ? "[" + ip.to_string() + "]" : ip.to_string();
            copy_text(peer->address, sizeof peer->address, host + ":" + std::to_string(remote.port()));
            copy_text(peer->client, sizeof peer->client, info.client);
            peer->download_rate = info.payload_down_speed;
            peer->upload_rate = info.payload_up_speed;
            peer->progress = info.progress;
            peer->seed = bool(info.flags & lt::peer_info::seed);
            peer->incoming = !(info.flags & lt::peer_info::outgoing_connection);
            peer->encrypted = bool(info.flags & (lt::peer_info::rc4_encrypted | lt::peer_info::plaintext_encrypted));
            peer->utp = bool(info.flags & lt::peer_info::utp_socket);
        }
        return count;
    } catch (...) {
        return 0;
    }
}

int ft_get_trackers(ft_session *session, int64_t id, ft_tracker *trackers, int max) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (!handle.is_valid()) return 0;
        std::vector<lt::announce_entry> const list = handle.trackers();
        auto const now = lt::clock_type::now();
        int const count = std::min(max, int(list.size()));
        for (int i = 0; i < count; ++i) {
            lt::announce_entry const &entry = list[size_t(i)];
            ft_tracker *tracker = &trackers[i];
            *tracker = ft_tracker{};
            copy_text(tracker->url, sizeof tracker->url, entry.url);
            tracker->tier = entry.tier;
            tracker->seeds = -1;
            tracker->peers = -1;
            tracker->next_announce = -1;
            bool working = false, updating = false;
            std::string message, error;
            // One answer per listen address and protocol version; the best
            // of them describes the tracker.
            for (lt::announce_endpoint const &endpoint : entry.endpoints) {
                for (lt::announce_infohash const &hash : endpoint.info_hashes) {
                    // Answered since it was last asked, without an error.
                    working = working || (hash.start_sent && hash.fails == 0);
                    updating = updating || hash.updating;
                    if (message.empty() && !hash.message.empty()) message = hash.message;
                    if (error.empty() && hash.last_error) error = hash.last_error.message();
                    tracker->seeds = std::max(tracker->seeds, hash.scrape_complete);
                    tracker->peers = std::max(tracker->peers, hash.scrape_incomplete);
                    if (hash.next_announce > now) {
                        auto const seconds = std::chrono::duration_cast<std::chrono::seconds>(hash.next_announce - now).count();
                        if (tracker->next_announce < 0 || seconds < tracker->next_announce) tracker->next_announce = seconds;
                    }
                }
            }
            if (updating) tracker->state = FT_TRACKER_UPDATING;
            else if (working) tracker->state = FT_TRACKER_WORKING;
            else if (!error.empty()) tracker->state = FT_TRACKER_ERROR;
            else tracker->state = FT_TRACKER_IDLE;
            copy_text(tracker->message, sizeof tracker->message, working || error.empty() ? message : error);
        }
        return count;
    } catch (...) {
        return 0;
    }
}

void ft_set_trackers(ft_session *session, int64_t id, const char *const *urls, const int32_t *tiers, size_t count) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (!handle.is_valid()) return;
        std::vector<lt::announce_entry> list;
        for (size_t i = 0; i < count; ++i) {
            lt::announce_entry entry(urls[i]);
            entry.tier = std::uint8_t(std::clamp(tiers[i], 0, 255));
            list.push_back(std::move(entry));
        }
        handle.replace_trackers(list);
    } catch (...) {
    }
}

int ft_get_pieces(ft_session *session, int64_t id, uint8_t *have, int max) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (!handle.is_valid()) return 0;
        lt::torrent_status const st = handle.status(lt::torrent_handle::query_pieces);
        if (!st.has_metadata) return 0;
        int const count = st.pieces.size();
        for (int i = 0; i < std::min(count, max); ++i) have[i] = st.pieces[lt::piece_index_t(i)] ? 1 : 0;
        return count;
    } catch (...) {
        return 0;
    }
}

int ft_get_files(ft_session *session, int64_t id, int first, ft_file *files, int max) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (!handle.is_valid()) return 0;
        auto const info = handle.torrent_file();
        if (!info) return 0;
        lt::file_storage const &fs = info->layout();
        std::vector<std::int64_t> const done = handle.file_progress(lt::torrent_handle::piece_granularity);
        std::vector<lt::download_priority_t> const priorities = handle.get_file_priorities();
        int const count = fs.num_files();
        for (int i = first; i < std::min(count, first + max); ++i) {
            ft_file *file = &files[i - first];
            fill_file(file, fs, lt::file_index_t(i));
            if (size_t(i) < done.size()) file->done = done[size_t(i)];
            if (size_t(i) < priorities.size()) file->priority = static_cast<std::uint8_t>(priorities[size_t(i)]);
        }
        return count;
    } catch (...) {
        return 0;
    }
}

bool ft_torrent_file(ft_session *session, int64_t id, uint8_t **data, size_t *size) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (!handle.is_valid()) return false;
        auto const info = handle.torrent_file();
        if (!info) return false;
        lt::add_torrent_params p;
        p.ti = std::make_shared<lt::torrent_info>(*info);
        // A magnet's metadata holds no trackers; keep the ones it came with.
        for (lt::announce_entry const &tracker : handle.trackers()) {
            p.trackers.push_back(tracker.url);
            p.tracker_tiers.push_back(tracker.tier);
        }
        return copy_out(lt::write_torrent_file_buf(p, lt::write_flags::allow_missing_piece_layer), data, size);
    } catch (...) {
        return false;
    }
}

int ft_pop_alerts(ft_session *session, ft_alert *alerts, int max) {
    try {
        session->handed.clear();
        std::vector<lt::alert *> popped;
        session->session.pop_alerts(&popped);
        for (lt::alert *a : popped) {
            pending_alert item{};
            if (auto *ta = dynamic_cast<lt::torrent_alert *>(a)) item.id = session->id_of(ta->handle);
            if (auto *m = lt::alert_cast<lt::metadata_received_alert>(a)) {
                item.type = FT_ALERT_METADATA;
                prioritize_edges(m->handle);
            } else if (lt::alert_cast<lt::torrent_finished_alert>(a)) {
                item.type = FT_ALERT_FINISHED;
            } else if (auto *e = lt::alert_cast<lt::torrent_error_alert>(a)) {
                item.type = FT_ALERT_ERROR;
                item.message = e->error.message();
                if (std::strlen(e->filename()) > 0) item.message += std::string(" (") + e->filename() + ")";
            } else if (auto *e = lt::alert_cast<lt::file_error_alert>(a)) {
                item.type = FT_ALERT_ERROR;
                item.message = e->error.message() + " (" + e->filename() + ")";
            } else if (auto *r = lt::alert_cast<lt::save_resume_data_alert>(a)) {
                item.type = FT_ALERT_RESUME_DATA;
                item.data = lt::write_resume_data_buf(r->params);
            } else if (auto *f = lt::alert_cast<lt::save_resume_data_failed_alert>(a)) {
                item.type = FT_ALERT_RESUME_FAILED;
                item.message = f->error.message();
            } else if (auto *m = lt::alert_cast<lt::storage_moved_alert>(a)) {
                item.type = FT_ALERT_STORAGE_MOVED;
                item.message = m->storage_path();
            } else if (auto *m = lt::alert_cast<lt::storage_moved_failed_alert>(a)) {
                item.type = FT_ALERT_STORAGE_MOVE_FAILED;
                item.message = m->error.message();
                if (std::strlen(m->file_path()) > 0) item.message += std::string(" (") + m->file_path() + ")";
            } else if (auto *l = lt::alert_cast<lt::listen_failed_alert>(a)) {
                item.type = FT_ALERT_LISTEN_FAILED;
                item.id = 0;
                item.message = l->error.message() + " (" + l->listen_interface() + ")";
            } else {
                continue;
            }
            // Torrents already removed are no longer the caller's business.
            if (item.id == 0 && item.type != FT_ALERT_LISTEN_FAILED) continue;
            session->waiting.push_back(std::move(item));
        }
        while (!session->waiting.empty() && int(session->handed.size()) < max) {
            session->handed.push_back(std::move(session->waiting.front()));
            session->waiting.pop_front();
        }
        for (size_t i = 0; i < session->handed.size(); ++i) {
            pending_alert const &item = session->handed[i];
            alerts[i] = ft_alert{};
            alerts[i].type = item.type;
            alerts[i].id = item.id;
            alerts[i].data = reinterpret_cast<uint8_t const *>(item.data.data());
            alerts[i].size = item.data.size();
            copy_text(alerts[i].message, sizeof alerts[i].message, item.message);
        }
        return int(session->handed.size());
    } catch (...) {
        return 0;
    }
}

void ft_connect_peer(ft_session *session, int64_t id, const char *ip, int port) {
    try {
        lt::torrent_handle handle = session->find(id);
        if (handle.is_valid()) handle.connect_peer(lt::tcp::endpoint(lt::make_address(ip), std::uint16_t(port)));
    } catch (...) {
    }
}

bool ft_parse_torrent(const void *torrent, size_t size, ft_info *info, int first, ft_file *files, int max,
                      char *error, size_t error_size) {
    try {
        lt::error_code ec;
        lt::add_torrent_params p = lt::load_torrent_buffer(
            {static_cast<char const *>(torrent), long(size)}, ec, lt::load_torrent_limits{});
        if (ec || !p.ti) {
            copy_text(error, error_size, ec ? ec.message() : "no metadata");
            return false;
        }
        lt::file_storage const &fs = p.ti->layout();
        *info = ft_info{};
        copy_text(info->name, sizeof info->name, p.ti->name());
        info->total_size = p.ti->total_size();
        info->file_count = fs.num_files();
        copy_text(info->info_hash, sizeof info->info_hash, hex_of(p.ti->info_hashes().get_best()));
        info->is_private = p.ti->priv();
        for (int i = first; i < std::min(fs.num_files(), first + max); ++i) {
            fill_file(&files[i - first], fs, lt::file_index_t(i));
        }
        return true;
    } catch (std::exception const &e) {
        copy_text(error, error_size, e.what());
        return false;
    } catch (...) {
        return false;
    }
}

char *ft_magnet_link(const void *torrent, size_t size) {
    try {
        lt::error_code ec;
        lt::add_torrent_params p = lt::load_torrent_buffer(
            {static_cast<char const *>(torrent), long(size)}, ec, lt::load_torrent_limits{});
        if (ec) return nullptr;
        return strdup(lt::make_magnet_uri(p).c_str());
    } catch (...) {
        return nullptr;
    }
}

bool ft_magnet_info_hash(const char *magnet, char *hash) {
    try {
        lt::error_code ec;
        lt::add_torrent_params const p = lt::parse_magnet_uri(magnet, ec);
        if (ec || (!p.info_hashes.has_v1() && !p.info_hashes.has_v2())) return false;
        copy_text(hash, 41, hex_of(p.info_hashes.get_best()));
        return true;
    } catch (...) {
        return false;
    }
}

bool ft_create_torrent(const char *path, const char *web_seed, bool is_private, uint8_t **data, size_t *size,
                       char *error, size_t error_size) {
    try {
        std::string const full(path);
        std::string const parent = full.substr(0, full.find_last_of('/'));
        lt::create_torrent maker(lt::list_files(full));
        if (web_seed != nullptr && *web_seed != '\0') maker.add_url_seed(web_seed);
        maker.set_priv(is_private);
        lt::error_code ec;
        lt::set_piece_hashes(maker, parent, ec);
        if (ec) {
            copy_text(error, error_size, ec.message());
            return false;
        }
        return copy_out(maker.generate_buf(), data, size);
    } catch (std::exception const &e) {
        copy_text(error, error_size, e.what());
        return false;
    } catch (...) {
        return false;
    }
}

void ft_free(void *pointer) {
    std::free(pointer);
}

}  // extern "C"
