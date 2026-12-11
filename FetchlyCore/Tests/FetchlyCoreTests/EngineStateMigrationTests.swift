import Foundation
import GRDB
import Testing
@testable import FetchlyCore

/// The engine columns arrive by migration over a library that already has
/// history in it. Every existing row must come through unchanged.
struct EngineStateMigrationTests {
    /// A database as version 2.2.0 left it: the baseline schema only, with
    /// rows written the way that version wrote them.
    private func databaseFrom220() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v1_baselineSchema")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO downloads (url, title, format_selector, output_dir, output_path, status, error_message, created_at)
                VALUES ('https://example.com/a', 'A', 'best', '/out', '/out/A.mp4', 'completed', NULL, '2026-11-20 10:00:00.000'),
                       ('https://example.com/b', 'B', 'best', '/out', NULL, 'error', 'HTTP Error 403', '2026-11-21 10:00:00.000'),
                       ('https://example.com/c', 'C', 'bestaudio', '/out', NULL, 'canceled', NULL, '2026-11-22 10:00:00.000');
                INSERT INTO watched_channels (url, title, output_dir, output_format) VALUES ('https://example.com/ch', 'Ch', '/out', 'mp4');
                INSERT INTO url_history (url, title) VALUES ('https://example.com/a', 'A');
                """)
        }
        return queue
    }

    @Test func aLibraryFrom220OpensWithEveryRowAndTheNewDefaults() throws {
        let db = try AppDatabase(inMemory: try databaseFrom220())
        let rows = try DownloadRepository(dbQueue: db.dbQueue).list()

        #expect(rows.map(\.title) == ["C", "B", "A"])
        #expect(rows.map(\.status) == [.canceled, .error, .completed])
        #expect(rows.first { $0.title == "A" }?.outputPath == "/out/A.mp4")
        #expect(rows.first { $0.title == "B" }?.errorMessage == "HTTP Error 403")
        #expect(rows.allSatisfy { $0.kind == .media && $0.priority == 0 && $0.completedAt == nil })
        #expect(rows.allSatisfy { $0.position == $0.id }, "existing rows keep their order in the queue")

        try db.dbQueue.read { conn in
            #expect(try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM watched_channels") == 1)
            #expect(try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM url_history") == 1)
            #expect(try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM downloads WHERE request_json IS NOT NULL") == 0)
            try #expect(conn.tableExists("download_segments"))
            try #expect(conn.tableExists("host_rules"))
        }
    }

    @Test func aNewRowGoesAfterTheMigratedOnes() throws {
        let db = try AppDatabase(inMemory: try databaseFrom220())
        let repo = DownloadRepository(dbQueue: db.dbQueue)
        let id = try repo.insertQueued(
            request: StartDownloadRequest(url: "https://example.com/d", title: "D", formatSelector: "best", outputDir: "/out", outputFormat: "mp4"),
            kind: .media, engine: "ytdlp"
        )
        #expect(try repo.list().first { $0.id == id }?.position == 4)
    }

    /// Segments belong to their download: deleting the row from the library
    /// must not leave them behind.
    @Test func deletingADownloadDeletesItsSegments() throws {
        let db = try AppDatabase(inMemory: try DatabaseQueue())
        let repo = DownloadRepository(dbQueue: db.dbQueue)
        let id = try repo.insert(url: "u", title: "t", formatSelector: "best", outputDir: "/tmp")
        try db.dbQueue.write { conn in
            try conn.execute(
                sql: "INSERT INTO download_segments (download_id, idx, start_offset, end_offset) VALUES (?, 0, 0, 99)",
                arguments: [id]
            )
        }
        try repo.delete(id: id)
        #expect(try db.dbQueue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM download_segments") } == 0)
    }
}
