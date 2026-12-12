import Foundation
import GRDB

/// Opens (or creates) the app's SQLite database and keeps it migrated.
///
/// This reads the **same file** the Tauri app already used (same bundle
/// id), so `migrator` must both (a) create the
/// full schema from scratch on a brand-new install, and (b) be a correct
/// no-op against an existing Tauri-created DB (which predates GRDB
/// entirely). Both paths are exercised in `AppDatabaseTests`.
public struct AppDatabase: Sendable {
    public let dbQueue: DatabaseQueue

    public init(path: String) throws {
        dbQueue = try DatabaseQueue(path: path)
        try Self.migrator.migrate(dbQueue)
    }

    /// In-memory database for tests/previews.
    public init(inMemory: DatabaseQueue) throws {
        dbQueue = inMemory
        try Self.migrator.migrate(dbQueue)
    }

    /// Same thing without making the caller construct a `DatabaseQueue`
    /// itself — the App layer's last-resort fallback when no database file
    /// can be opened *or* created (a full disk), so downloads keep working
    /// for the session instead of taking the whole app down.
    public static func inMemory() throws -> AppDatabase {
        try AppDatabase(inMemory: DatabaseQueue())
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        // Mirrors db.rs::init_db exactly, so this step is a correct no-op
        // against an existing Tauri-created DB and a correct fresh create
        // otherwise.
        migrator.registerMigration("v1_baselineSchema") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS downloads (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    url TEXT NOT NULL,
                    title TEXT NOT NULL,
                    format_selector TEXT NOT NULL,
                    output_dir TEXT NOT NULL,
                    output_path TEXT,
                    status TEXT NOT NULL DEFAULT 'downloading',
                    error_message TEXT,
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );

                CREATE TABLE IF NOT EXISTS watched_channels (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    url TEXT NOT NULL,
                    title TEXT NOT NULL,
                    enabled INTEGER NOT NULL DEFAULT 1,
                    interval_minutes INTEGER NOT NULL DEFAULT 30,
                    output_dir TEXT NOT NULL,
                    output_format TEXT NOT NULL,
                    last_checked_at TEXT,
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );

                CREATE TABLE IF NOT EXISTS watched_channel_videos (
                    channel_id INTEGER NOT NULL,
                    video_id TEXT NOT NULL,
                    PRIMARY KEY (channel_id, video_id)
                );

                CREATE TABLE IF NOT EXISTS url_history (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    url TEXT NOT NULL UNIQUE,
                    title TEXT NOT NULL,
                    fetch_count INTEGER NOT NULL DEFAULT 1,
                    last_fetched_at TEXT NOT NULL DEFAULT (datetime('now'))
                );
                """)
        }

        // Columns are only ever added, each with a default or NULL, so every
        // row of an existing library stays as it was: a `media` download at
        // the queue position of its id.
        migrator.registerMigration("v2_engineState") { db in
            try db.execute(sql: """
                ALTER TABLE downloads ADD COLUMN kind TEXT NOT NULL DEFAULT 'media';
                ALTER TABLE downloads ADD COLUMN engine TEXT;
                ALTER TABLE downloads ADD COLUMN request_json TEXT;
                ALTER TABLE downloads ADD COLUMN total_bytes INTEGER;
                ALTER TABLE downloads ADD COLUMN downloaded_bytes INTEGER;
                ALTER TABLE downloads ADD COLUMN position INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE downloads ADD COLUMN priority INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE downloads ADD COLUMN source_page_url TEXT;
                ALTER TABLE downloads ADD COLUMN work_dir TEXT;
                ALTER TABLE downloads ADD COLUMN completed_at TEXT;
                UPDATE downloads SET position = id;
                CREATE INDEX downloads_by_queue ON downloads(status, priority, position);

                CREATE TABLE download_parts (
                    download_id INTEGER NOT NULL REFERENCES downloads(id) ON DELETE CASCADE,
                    part INTEGER NOT NULL,
                    path TEXT NOT NULL,
                    total INTEGER,
                    etag TEXT,
                    last_modified TEXT,
                    PRIMARY KEY (download_id, part)
                );

                CREATE TABLE download_segments (
                    download_id INTEGER NOT NULL REFERENCES downloads(id) ON DELETE CASCADE,
                    part INTEGER NOT NULL DEFAULT 0,
                    idx INTEGER NOT NULL,
                    start_offset INTEGER NOT NULL,
                    end_offset INTEGER NOT NULL,
                    done_bytes INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (download_id, part, idx)
                );

                CREATE TABLE host_rules (
                    host TEXT PRIMARY KEY,
                    max_connections INTEGER,
                    rate_limit INTEGER,
                    headers_json TEXT,
                    note TEXT
                );
                """)
        }

        // Categories and server rules. Only what the user changes is stored:
        // a category's defaults live in code (`CategoryRules.defaults`).
        // What a server's 429s taught moves to its own column, apart from the
        // number of connections the user sets for it.
        migrator.registerMigration("v3_organization") { db in
            try db.execute(sql: """
                ALTER TABLE downloads ADD COLUMN category TEXT;

                CREATE TABLE categories (
                    key TEXT PRIMARY KEY,
                    settings_json TEXT NOT NULL
                );

                ALTER TABLE host_rules ADD COLUMN learned_connections INTEGER;
                UPDATE host_rules SET learned_connections = max_connections, max_connections = NULL;
                """)
        }

        // What happened to each download, for its log, and how much was
        // downloaded each day, for the statistics.
        migrator.registerMigration("v4_activity") { db in
            try db.execute(sql: """
                CREATE TABLE download_log (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    download_id INTEGER NOT NULL REFERENCES downloads(id) ON DELETE CASCADE,
                    at TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    detail TEXT
                );
                CREATE INDEX download_log_by_download ON download_log(download_id, id);

                CREATE TABLE daily_stats (
                    day TEXT PRIMARY KEY,
                    bytes INTEGER NOT NULL DEFAULT 0,
                    seconds INTEGER NOT NULL DEFAULT 0
                );
                """)
        }

        // A torrent's metadata and libtorrent's resume data, so it continues
        // without checking its files again, and whether it is still seeding
        // after it finished. Limits are set only when the user changed them.
        migrator.registerMigration("v5_torrents") { db in
            try db.execute(sql: """
                CREATE TABLE torrents (
                    download_id INTEGER PRIMARY KEY REFERENCES downloads(id) ON DELETE CASCADE,
                    info_hash TEXT,
                    metadata BLOB,
                    resume_data BLOB,
                    seeding INTEGER NOT NULL DEFAULT 0,
                    ratio_limit REAL,
                    seed_minutes_limit INTEGER,
                    download_limit INTEGER,
                    upload_limit INTEGER
                );
                """)
        }

        // RSS and Atom feeds whose new torrents download by themselves, and
        // the items each one has seen.
        migrator.registerMigration("v6_torrentFeeds") { db in
            try db.execute(sql: """
                CREATE TABLE torrent_feeds (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    url TEXT NOT NULL,
                    title TEXT NOT NULL,
                    enabled INTEGER NOT NULL DEFAULT 1,
                    interval_minutes INTEGER NOT NULL DEFAULT 30,
                    must_contain TEXT NOT NULL DEFAULT '',
                    must_not_contain TEXT NOT NULL DEFAULT '',
                    output_dir TEXT NOT NULL,
                    last_checked_at TEXT,
                    last_error TEXT,
                    created_at TEXT NOT NULL
                );
                CREATE TABLE torrent_feed_items (
                    feed_id INTEGER NOT NULL REFERENCES torrent_feeds(id) ON DELETE CASCADE,
                    item_id TEXT NOT NULL,
                    PRIMARY KEY (feed_id, item_id)
                );
                """)
        }

        return migrator
    }
}
