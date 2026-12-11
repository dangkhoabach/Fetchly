import Foundation
import GRDB

/// What the user set for one server. Empty fields mean the app's defaults.
public struct HostRule: Codable, Equatable, Sendable, Identifiable {
    /// Lowercased; the rule also covers its subdomains.
    public var host: String
    public var maxConnections: Int?
    /// Bytes per second over every download from the host.
    public var rateLimit: Int64?
    /// Sent with every request to the host; a download's own headers win.
    public var headers: [String: String]

    public var id: String { host }

    public init(host: String, maxConnections: Int? = nil, rateLimit: Int64? = nil, headers: [String: String] = [:]) {
        self.host = host
        self.maxConnections = maxConnections
        self.rateLimit = rateLimit
        self.headers = headers
    }

    /// The most specific rule for `host`: its own, else its closest parent's.
    public static func matching(_ host: String, in rules: [HostRule]) -> HostRule? {
        let host = host.lowercased()
        return rules.filter { host == $0.host || host.hasSuffix("." + $0.host) }.max { $0.host.count < $1.host.count }
    }
}

/// Categories and server rules, both edited in Settings.
public struct OrganizationRepository: Sendable {
    private let dbQueue: DatabaseQueue

    public init(dbQueue: DatabaseQueue) {
        self.dbQueue = dbQueue
    }

    // MARK: - Categories

    public func categoryRules() throws -> CategoryRules {
        try dbQueue.read { db in
            var settings = CategoryRules.defaults
            for row in try Row.fetchAll(db, sql: "SELECT key, settings_json FROM categories") {
                guard let category = FileCategory(rawValue: row["key"]),
                      let json: String = row["settings_json"],
                      let saved = try? JSONDecoder().decode(CategorySettings.self, from: Data(json.utf8))
                else { continue }
                settings[category] = saved
            }
            return CategoryRules(settings: settings)
        }
    }

    /// Stores a category as edited; the defaults are stored as nothing.
    public func save(_ settings: CategorySettings, for category: FileCategory) throws {
        try dbQueue.write { db in
            if settings == CategoryRules.defaults[category] {
                try db.execute(sql: "DELETE FROM categories WHERE key = ?", arguments: [category.rawValue])
                return
            }
            let json = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
            try db.execute(sql: """
                INSERT INTO categories (key, settings_json) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET settings_json = excluded.settings_json
                """, arguments: [category.rawValue, json])
        }
    }

    // MARK: - Server rules

    public func hostRules() throws -> [HostRule] {
        try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT host, max_connections, rate_limit, headers_json FROM host_rules
                WHERE note IS NOT NULL OR max_connections IS NOT NULL OR rate_limit IS NOT NULL OR headers_json IS NOT NULL
                ORDER BY host
                """).map { row in
                let json: String? = row["headers_json"]
                let headers = json.flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
                return HostRule(host: row["host"], maxConnections: row["max_connections"], rateLimit: row["rate_limit"], headers: headers)
            }
        }
    }

    /// Adds or replaces the rule, kept even with nothing set (a sign-in
    /// saved for the server lives in the Keychain). A number of connections set by the user
    /// replaces the one the app learned from the host's refusals.
    public func save(_ rule: HostRule) throws {
        let host = rule.host.trimmingCharacters(in: .whitespaces).lowercased()
        let headers = rule.headers.isEmpty ? nil : String(decoding: try JSONEncoder().encode(rule.headers), as: UTF8.self)
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO host_rules (host, max_connections, rate_limit, headers_json, note) VALUES (?, ?, ?, ?, '')
                ON CONFLICT(host) DO UPDATE SET max_connections = excluded.max_connections, note = COALESCE(note, ''),
                    rate_limit = excluded.rate_limit, headers_json = excluded.headers_json,
                    learned_connections = CASE WHEN excluded.max_connections IS NULL THEN learned_connections END
                """, arguments: [host, rule.maxConnections, rule.rateLimit, headers])
        }
    }

    public func deleteHostRule(host: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                UPDATE host_rules SET max_connections = NULL, rate_limit = NULL, headers_json = NULL, note = NULL WHERE host = ?
                """, arguments: [host])
            try db.execute(sql: "DELETE FROM host_rules WHERE host = ? AND learned_connections IS NULL", arguments: [host])
        }
    }
}
