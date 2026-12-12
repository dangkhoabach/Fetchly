// The C shim over libtorrent declared in include/fetchly_torrent.h. Every
// function catches what libtorrent throws: an exception must never cross into
// Swift.

#include "fetchly_torrent.h"

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_status.hpp>

#include <cstring>
#include <map>
#include <mutex>
#include <string>

namespace lt = libtorrent;

struct ft_session {
    lt::session session;
    std::mutex lock;
    std::map<uint32_t, lt::torrent_handle> torrents;
    uint32_t last_id = 0;

    explicit ft_session(lt::session_params params) : session(std::move(params)) {}

    lt::torrent_handle find(uint32_t id) {
        std::lock_guard<std::mutex> guard(lock);
        auto it = torrents.find(id);
        return it == torrents.end() ? lt::torrent_handle() : it->second;
    }
};

namespace {

void copy_text(char *to, size_t size, std::string const &text) {
    if (to == nullptr || size == 0) return;
    size_t n = std::min(size - 1, text.size());
    std::memcpy(to, text.data(), n);
    to[n] = '\0';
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

}  // namespace

extern "C" {

ft_session *ft_session_new(const ft_settings *settings) {
    try {
        lt::settings_pack pack;
        pack.set_str(lt::settings_pack::user_agent, settings->user_agent);
        pack.set_str(lt::settings_pack::peer_fingerprint, settings->peer_fingerprint);
        std::string const port = std::to_string(settings->listen_port);
        pack.set_str(lt::settings_pack::listen_interfaces, "0.0.0.0:" + port + ",[::]:" + port);
        pack.set_int(lt::settings_pack::alert_mask, 0);
        return new ft_session(lt::session_params(std::move(pack)));
    } catch (...) {
        return nullptr;
    }
}

void ft_session_free(ft_session *session) {
    delete session;
}

uint32_t ft_add(ft_session *session, const char *source, const char *save_path,
                char *error, size_t error_size) {
    try {
        lt::error_code ec;
        std::string const text(source);
        lt::add_torrent_params params = text.rfind("magnet:", 0) == 0
            ? lt::parse_magnet_uri(text, ec)
            : lt::load_torrent_file(text, ec, lt::load_torrent_limits{});
        if (ec) {
            copy_text(error, error_size, ec.message());
            return 0;
        }
        params.save_path = save_path;
        lt::torrent_handle handle = session->session.add_torrent(std::move(params), ec);
        if (ec) {
            copy_text(error, error_size, ec.message());
            return 0;
        }
        std::lock_guard<std::mutex> guard(session->lock);
        uint32_t const id = ++session->last_id;
        session->torrents[id] = handle;
        return id;
    } catch (std::exception const &e) {
        copy_text(error, error_size, e.what());
        return 0;
    } catch (...) {
        copy_text(error, error_size, "unknown error");
        return 0;
    }
}

bool ft_get_status(ft_session *session, uint32_t torrent, ft_status *status) {
    try {
        lt::torrent_handle handle = session->find(torrent);
        if (!handle.is_valid()) return false;
        lt::torrent_status const st = handle.status();
        *status = ft_status{};
        status->state = state_of(st.state);
        status->paused = bool(st.flags & lt::torrent_flags::paused);
        status->progress = st.progress;
        status->total_wanted = st.total_wanted;
        status->total_done = st.total_wanted_done;
        status->uploaded = st.all_time_upload;
        status->download_rate = st.download_payload_rate;
        status->upload_rate = st.upload_payload_rate;
        status->peers = st.num_peers;
        status->seeds = st.num_seeds;
        copy_text(status->name, sizeof status->name, st.name);
        if (st.errc) copy_text(status->error, sizeof status->error, st.errc.message());
        return true;
    } catch (...) {
        return false;
    }
}

void ft_pause(ft_session *session, uint32_t torrent) {
    try {
        lt::torrent_handle handle = session->find(torrent);
        if (handle.is_valid()) {
            handle.unset_flags(lt::torrent_flags::auto_managed);
            handle.pause();
        }
    } catch (...) {
    }
}

void ft_resume(ft_session *session, uint32_t torrent) {
    try {
        lt::torrent_handle handle = session->find(torrent);
        if (handle.is_valid()) handle.resume();
    } catch (...) {
    }
}

void ft_remove(ft_session *session, uint32_t torrent, bool delete_files) {
    try {
        lt::torrent_handle handle;
        {
            std::lock_guard<std::mutex> guard(session->lock);
            auto it = session->torrents.find(torrent);
            if (it == session->torrents.end()) return;
            handle = it->second;
            session->torrents.erase(it);
        }
        session->session.remove_torrent(handle, delete_files ? lt::session::delete_files : lt::remove_flags_t{});
    } catch (...) {
    }
}

}  // extern "C"
