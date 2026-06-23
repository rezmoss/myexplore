import Foundation
import CoreLocation
import SQLite3

/// One calendar day that has recorded data, for the history list.
struct DaySummary: Identifiable, Hashable {
    let day: String        // "2026-06-23" (local time)
    let pointCount: Int
    var id: String { day }

    var displayDate: String {
        let parser = DateFormatter()
        parser.dateFormat = "yyyy-MM-dd"
        parser.locale = Locale(identifier: "en_US_POSIX")
        guard let date = parser.date(from: day) else { return day }
        let pretty = DateFormatter()
        pretty.dateFormat = "EEE, MMM d, yyyy"
        return pretty.string(from: date)
    }
}

/// Local on-device storage. No network, no accounts — just a SQLite file in
/// the app's Application Support directory.
///
/// Two tables:
///   visited_hex  — one row per explored hexagon (the map you see)
///   track_point  — raw GPS breadcrumbs, kept so you could re-grid later
final class Database {
    static let shared = Database()

    private var db: OpaquePointer?
    private let path: String

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("explore.sqlite").path
        open()
        migrate()
    }

    /// Used by tests to run against a throwaway database file.
    init(path: String) {
        self.path = path
        open()
        migrate()
    }

    private func open() {
        if sqlite3_open(path, &db) != SQLITE_OK {
            print("DB open error: \(String(cString: sqlite3_errmsg(db)))")
        }
        exec("PRAGMA journal_mode = WAL;")
    }

    private func migrate() {
        exec("""
        CREATE TABLE IF NOT EXISTS visited_hex (
          q           INTEGER NOT NULL,
          r           INTEGER NOT NULL,
          first_seen  REAL    NOT NULL,
          last_seen   REAL    NOT NULL,
          visit_count INTEGER NOT NULL DEFAULT 1,
          PRIMARY KEY (q, r)
        );
        """)
        exec("""
        CREATE TABLE IF NOT EXISTS track_point (
          ts       REAL NOT NULL,
          lat      REAL NOT NULL,
          lon      REAL NOT NULL,
          accuracy REAL,
          speed    REAL
        );
        """)
        // Makes imports idempotent: re-importing the same breadcrumb is ignored.
        exec("CREATE UNIQUE INDEX IF NOT EXISTS idx_track_unique ON track_point(ts, lat, lon);")

        // Tags you create (e.g. "Interesting", "Café"), each with a colour.
        exec("""
        CREATE TABLE IF NOT EXISTS tag (
          id         INTEGER PRIMARY KEY AUTOINCREMENT,
          name       TEXT NOT NULL,
          color      TEXT NOT NULL,
          created_at REAL NOT NULL
        );
        """)
        // Which tags are applied to which hexes.
        exec("""
        CREATE TABLE IF NOT EXISTS hex_tag (
          q INTEGER NOT NULL, r INTEGER NOT NULL, tag_id INTEGER NOT NULL,
          PRIMARY KEY (q, r, tag_id)
        );
        """)
        // A free-text note per hex.
        exec("CREATE TABLE IF NOT EXISTS hex_note (q INTEGER NOT NULL, r INTEGER NOT NULL, note TEXT, PRIMARY KEY (q, r));")
        // Reference only: which Photos-library asset is attached to which hex.
        // The actual photo/video lives in the normal phone gallery — we store
        // just its localIdentifier here, never a copy.
        exec("""
        CREATE TABLE IF NOT EXISTS hex_media (
          id         INTEGER PRIMARY KEY AUTOINCREMENT,
          q INTEGER NOT NULL, r INTEGER NOT NULL,
          asset_id   TEXT NOT NULL,
          type       TEXT NOT NULL,
          created_at REAL NOT NULL
        );
        """)
        exec("CREATE UNIQUE INDEX IF NOT EXISTS idx_media_unique ON hex_media(q, r, asset_id);")
    }

    private func exec(_ sql: String) {
        var err: UnsafeMutablePointer<Int8>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK, let err {
            print("SQL error: \(String(cString: err))")
            sqlite3_free(err)
        }
    }

    func recordVisit(_ hex: Hex, at ts: Double) {
        let sql = """
        INSERT INTO visited_hex (q, r, first_seen, last_seen, visit_count)
        VALUES (?, ?, ?, ?, 1)
        ON CONFLICT(q, r) DO UPDATE SET
          last_seen   = excluded.last_seen,
          visit_count = visit_count + 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(stmt, 1, Int64(hex.q))
        sqlite3_bind_int64(stmt, 2, Int64(hex.r))
        sqlite3_bind_double(stmt, 3, ts)
        sqlite3_bind_double(stmt, 4, ts)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    func recordTrack(lat: Double, lon: Double, accuracy: Double, speed: Double, ts: Double) {
        let sql = "INSERT OR IGNORE INTO track_point (ts, lat, lon, accuracy, speed) VALUES (?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_double(stmt, 1, ts)
        sqlite3_bind_double(stmt, 2, lat)
        sqlite3_bind_double(stmt, 3, lon)
        sqlite3_bind_double(stmt, 4, accuracy)
        sqlite3_bind_double(stmt, 5, speed)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    func allVisited() -> [Hex] {
        var result: [Hex] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT q, r FROM visited_hex;", -1, &stmt, nil) == SQLITE_OK
        else { return result }
        while sqlite3_step(stmt) == SQLITE_ROW {
            result.append(Hex(q: Int(sqlite3_column_int64(stmt, 0)),
                              r: Int(sqlite3_column_int64(stmt, 1))))
        }
        sqlite3_finalize(stmt)
        return result
    }

    /// Every local calendar day that has GPS data, newest first.
    func daysWithData() -> [DaySummary] {
        var out: [DaySummary] = []
        let sql = """
        SELECT strftime('%Y-%m-%d', ts, 'unixepoch', 'localtime') AS day, COUNT(*)
        FROM track_point
        GROUP BY day
        ORDER BY day DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) {
                out.append(DaySummary(day: String(cString: c),
                                      pointCount: Int(sqlite3_column_int64(stmt, 1))))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Ordered GPS breadcrumbs for one local day — the route you walked/drove.
    func trackPath(onDay day: String) -> [CLLocationCoordinate2D] {
        var out: [CLLocationCoordinate2D] = []
        let sql = """
        SELECT lat, lon FROM track_point
        WHERE strftime('%Y-%m-%d', ts, 'unixepoch', 'localtime') = ?
        ORDER BY ts;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        sqlite3_bind_text(stmt, 1, day, -1, SQLITE_TRANSIENT)
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(CLLocationCoordinate2D(latitude: sqlite3_column_double(stmt, 0),
                                              longitude: sqlite3_column_double(stmt, 1)))
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Row counts, for the export/import UI.
    func dataCounts() -> (hexes: Int, points: Int) {
        func count(_ sql: String) -> Int {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            let n = sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
            sqlite3_finalize(stmt)
            return n
        }
        return (count("SELECT COUNT(*) FROM visited_hex;"),
                count("SELECT COUNT(*) FROM track_point;"))
    }

    // MARK: - Tags

    func tags() -> [Tag] {
        var out: [Tag] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, name, color FROM tag ORDER BY created_at;",
                                 -1, &stmt, nil) == SQLITE_OK else { return out }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(Tag(id: Int(sqlite3_column_int64(stmt, 0)),
                           name: String(cString: sqlite3_column_text(stmt, 1)),
                           colorHex: String(cString: sqlite3_column_text(stmt, 2))))
        }
        sqlite3_finalize(stmt)
        return out
    }

    @discardableResult
    func addTag(name: String, colorHex: String) -> Tag? {
        guard let id = insertTag(name: name, color: colorHex,
                                 createdAt: Date().timeIntervalSince1970) else { return nil }
        return Tag(id: id, name: name, colorHex: colorHex)
    }

    private func insertTag(name: String, color: String, createdAt: Double) -> Int? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO tag (name, color, created_at) VALUES (?, ?, ?);",
                                 -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, name, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, color, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 3, createdAt)
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok ? Int(sqlite3_last_insert_rowid(db)) : nil
    }

    func deleteTag(_ id: Int) {
        for sql in ["DELETE FROM hex_tag WHERE tag_id = \(id);", "DELETE FROM tag WHERE id = \(id);"] {
            exec(sql)
        }
    }

    func setHexTag(_ hex: Hex, tagID: Int, on: Bool) {
        let sql = on
            ? "INSERT OR IGNORE INTO hex_tag (q, r, tag_id) VALUES (?, ?, ?);"
            : "DELETE FROM hex_tag WHERE q = ? AND r = ? AND tag_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(stmt, 1, Int64(hex.q))
        sqlite3_bind_int64(stmt, 2, Int64(hex.r))
        sqlite3_bind_int64(stmt, 3, Int64(tagID))
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    /// Every hex→tag-ids mapping, for colouring the whole map at once.
    func allHexTags() -> [Hex: Set<Int>] {
        var out: [Hex: Set<Int>] = [:]
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT q, r, tag_id FROM hex_tag;", -1, &stmt, nil) == SQLITE_OK
        else { return out }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let hex = Hex(q: Int(sqlite3_column_int64(stmt, 0)), r: Int(sqlite3_column_int64(stmt, 1)))
            out[hex, default: []].insert(Int(sqlite3_column_int64(stmt, 2)))
        }
        sqlite3_finalize(stmt)
        return out
    }

    func tagIDs(forHex hex: Hex) -> Set<Int> {
        var out: Set<Int> = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT tag_id FROM hex_tag WHERE q = ? AND r = ?;",
                                 -1, &stmt, nil) == SQLITE_OK else { return out }
        sqlite3_bind_int64(stmt, 1, Int64(hex.q))
        sqlite3_bind_int64(stmt, 2, Int64(hex.r))
        while sqlite3_step(stmt) == SQLITE_ROW { out.insert(Int(sqlite3_column_int64(stmt, 0))) }
        sqlite3_finalize(stmt)
        return out
    }

    // MARK: - Notes

    func note(forHex hex: Hex) -> String {
        var out = ""
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT note FROM hex_note WHERE q = ? AND r = ?;",
                                 -1, &stmt, nil) == SQLITE_OK else { return out }
        sqlite3_bind_int64(stmt, 1, Int64(hex.q))
        sqlite3_bind_int64(stmt, 2, Int64(hex.r))
        if sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) {
            out = String(cString: c)
        }
        sqlite3_finalize(stmt)
        return out
    }

    func setNote(_ text: String, forHex hex: Hex) {
        let sql = """
        INSERT INTO hex_note (q, r, note) VALUES (?, ?, ?)
        ON CONFLICT(q, r) DO UPDATE SET note = excluded.note;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(stmt, 1, Int64(hex.q))
        sqlite3_bind_int64(stmt, 2, Int64(hex.r))
        sqlite3_bind_text(stmt, 3, text, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    // MARK: - Media

    func media(forHex hex: Hex) -> [MediaItem] {
        var out: [MediaItem] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, asset_id, type, created_at FROM hex_media WHERE q = ? AND r = ? ORDER BY created_at;",
                                 -1, &stmt, nil) == SQLITE_OK else { return out }
        sqlite3_bind_int64(stmt, 1, Int64(hex.q))
        sqlite3_bind_int64(stmt, 2, Int64(hex.r))
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(MediaItem(id: Int(sqlite3_column_int64(stmt, 0)),
                                 assetID: String(cString: sqlite3_column_text(stmt, 1)),
                                 type: String(cString: sqlite3_column_text(stmt, 2)),
                                 createdAt: sqlite3_column_double(stmt, 3)))
        }
        sqlite3_finalize(stmt)
        return out
    }

    func addMedia(forHex hex: Hex, assetID: String, type: String) {
        addMedia(forHex: hex, assetID: assetID, type: type, createdAt: Date().timeIntervalSince1970)
    }

    private func addMedia(forHex hex: Hex, assetID: String, type: String, createdAt: Double) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO hex_media (q, r, asset_id, type, created_at) VALUES (?, ?, ?, ?, ?);",
                                 -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(stmt, 1, Int64(hex.q))
        sqlite3_bind_int64(stmt, 2, Int64(hex.r))
        sqlite3_bind_text(stmt, 3, assetID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, type, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 5, createdAt)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    /// All hexes that have at least one photo/video (to badge them on the map).
    func hexesWithMedia() -> Set<Hex> {
        var out: Set<Hex> = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT DISTINCT q, r FROM hex_media;", -1, &stmt, nil) == SQLITE_OK
        else { return out }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.insert(Hex(q: Int(sqlite3_column_int64(stmt, 0)), r: Int(sqlite3_column_int64(stmt, 1))))
        }
        sqlite3_finalize(stmt)
        return out
    }

    // MARK: - Export / Import

    /// Serialises the whole database to a portable JSON backup.
    func exportData() -> Data? {
        var hexes: [HexRow] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT q, r, first_seen, last_seen, visit_count FROM visited_hex;",
                              -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                hexes.append(HexRow(q: Int(sqlite3_column_int64(stmt, 0)),
                                    r: Int(sqlite3_column_int64(stmt, 1)),
                                    first_seen: sqlite3_column_double(stmt, 2),
                                    last_seen: sqlite3_column_double(stmt, 3),
                                    visit_count: Int(sqlite3_column_int64(stmt, 4))))
            }
        }
        sqlite3_finalize(stmt)

        var tracks: [TrackRow] = []
        stmt = nil
        if sqlite3_prepare_v2(db, "SELECT ts, lat, lon, accuracy, speed FROM track_point ORDER BY ts;",
                              -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                tracks.append(TrackRow(ts: sqlite3_column_double(stmt, 0),
                                       lat: sqlite3_column_double(stmt, 1),
                                       lon: sqlite3_column_double(stmt, 2),
                                       accuracy: sqlite3_column_double(stmt, 3),
                                       speed: sqlite3_column_double(stmt, 4)))
            }
        }
        sqlite3_finalize(stmt)

        var tagRows: [TagRow] = []
        stmt = nil
        if sqlite3_prepare_v2(db, "SELECT id, name, color, created_at FROM tag;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                tagRows.append(TagRow(id: Int(sqlite3_column_int64(stmt, 0)),
                                      name: String(cString: sqlite3_column_text(stmt, 1)),
                                      color: String(cString: sqlite3_column_text(stmt, 2)),
                                      created_at: sqlite3_column_double(stmt, 3)))
            }
        }
        sqlite3_finalize(stmt)

        var hexTagRows: [HexTagRow] = []
        stmt = nil
        if sqlite3_prepare_v2(db, "SELECT q, r, tag_id FROM hex_tag;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                hexTagRows.append(HexTagRow(q: Int(sqlite3_column_int64(stmt, 0)),
                                            r: Int(sqlite3_column_int64(stmt, 1)),
                                            tag_id: Int(sqlite3_column_int64(stmt, 2))))
            }
        }
        sqlite3_finalize(stmt)

        var noteRows: [NoteRow] = []
        stmt = nil
        if sqlite3_prepare_v2(db, "SELECT q, r, note FROM hex_note;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                noteRows.append(NoteRow(q: Int(sqlite3_column_int64(stmt, 0)),
                                        r: Int(sqlite3_column_int64(stmt, 1)),
                                        note: String(cString: sqlite3_column_text(stmt, 2))))
            }
        }
        sqlite3_finalize(stmt)

        var mediaRows: [MediaRow] = []
        stmt = nil
        if sqlite3_prepare_v2(db, "SELECT q, r, asset_id, type, created_at FROM hex_media;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                mediaRows.append(MediaRow(q: Int(sqlite3_column_int64(stmt, 0)),
                                          r: Int(sqlite3_column_int64(stmt, 1)),
                                          asset_id: String(cString: sqlite3_column_text(stmt, 2)),
                                          type: String(cString: sqlite3_column_text(stmt, 3)),
                                          created_at: sqlite3_column_double(stmt, 4)))
            }
        }
        sqlite3_finalize(stmt)

        let file = ExportFile(exported_at: Date().timeIntervalSince1970,
                              visited_hex: hexes, track_point: tracks,
                              tags: tagRows, hex_tags: hexTagRows,
                              notes: noteRows, media: mediaRows)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(file)
    }

    /// Merges a JSON backup into the current database. Idempotent: importing the
    /// same file twice does not duplicate or inflate anything.
    /// Returns the number of hexes and points contained in the file.
    @discardableResult
    func importData(from data: Data) -> (hexes: Int, points: Int, tags: Int, media: Int)? {
        guard let file = try? JSONDecoder().decode(ExportFile.self, from: data),
              file.format == "myexplore" else { return nil }

        exec("BEGIN;")
        let hexSQL = """
        INSERT INTO visited_hex (q, r, first_seen, last_seen, visit_count)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(q, r) DO UPDATE SET
          first_seen  = MIN(first_seen, excluded.first_seen),
          last_seen   = MAX(last_seen, excluded.last_seen),
          visit_count = MAX(visit_count, excluded.visit_count);
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, hexSQL, -1, &stmt, nil) == SQLITE_OK {
            for h in file.visited_hex {
                sqlite3_bind_int64(stmt, 1, Int64(h.q))
                sqlite3_bind_int64(stmt, 2, Int64(h.r))
                sqlite3_bind_double(stmt, 3, h.first_seen)
                sqlite3_bind_double(stmt, 4, h.last_seen)
                sqlite3_bind_int64(stmt, 5, Int64(h.visit_count))
                sqlite3_step(stmt)
                sqlite3_reset(stmt)
            }
        }
        sqlite3_finalize(stmt)

        let trackSQL = "INSERT OR IGNORE INTO track_point (ts, lat, lon, accuracy, speed) VALUES (?, ?, ?, ?, ?);"
        stmt = nil
        if sqlite3_prepare_v2(db, trackSQL, -1, &stmt, nil) == SQLITE_OK {
            for t in file.track_point {
                sqlite3_bind_double(stmt, 1, t.ts)
                sqlite3_bind_double(stmt, 2, t.lat)
                sqlite3_bind_double(stmt, 3, t.lon)
                sqlite3_bind_double(stmt, 4, t.accuracy)
                sqlite3_bind_double(stmt, 5, t.speed)
                sqlite3_step(stmt)
                sqlite3_reset(stmt)
            }
        }
        sqlite3_finalize(stmt)

        // Tags — merge by name so the same tag from two devices doesn't clash.
        // Remember how each imported tag id maps to the local id.
        var tagIDMap: [Int: Int] = [:]
        if let importedTags = file.tags {
            var byName = Dictionary(tags().map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first })
            for t in importedTags {
                if let existing = byName[t.name] {
                    tagIDMap[t.id] = existing
                } else if let newID = insertTag(name: t.name, color: t.color, createdAt: t.created_at) {
                    tagIDMap[t.id] = newID
                    byName[t.name] = newID
                }
            }
        }
        for ht in file.hex_tags ?? [] {
            if let local = tagIDMap[ht.tag_id] {
                setHexTag(Hex(q: ht.q, r: ht.r), tagID: local, on: true)
            }
        }
        for n in file.notes ?? [] {
            setNote(n.note, forHex: Hex(q: n.q, r: n.r))
        }
        for m in file.media ?? [] {
            addMedia(forHex: Hex(q: m.q, r: m.r), assetID: m.asset_id, type: m.type, createdAt: m.created_at)
        }

        exec("COMMIT;")

        return (file.visited_hex.count, file.track_point.count,
                file.tags?.count ?? 0, file.media?.count ?? 0)
    }
}

// MARK: - Backup file format

struct ExportFile: Codable {
    var format = "myexplore"
    var version = 2
    var exported_at: Double
    var visited_hex: [HexRow]
    var track_point: [TrackRow]
    // Added in v2 — optional so older v1 backups still import cleanly.
    var tags: [TagRow]?
    var hex_tags: [HexTagRow]?
    var notes: [NoteRow]?
    var media: [MediaRow]?
}

struct HexRow: Codable {
    let q: Int, r: Int
    let first_seen: Double, last_seen: Double
    let visit_count: Int
}

struct TrackRow: Codable {
    let ts: Double, lat: Double, lon: Double
    let accuracy: Double, speed: Double
}

struct TagRow: Codable {
    let id: Int
    let name: String, color: String
    let created_at: Double
}

struct HexTagRow: Codable {
    let q: Int, r: Int, tag_id: Int
}

struct NoteRow: Codable {
    let q: Int, r: Int
    let note: String
}

struct MediaRow: Codable {
    let q: Int, r: Int
    let asset_id: String, type: String
    let created_at: Double
}

/// SQLite needs this to copy bound strings immediately (Swift String memory is
/// temporary across the bind/step calls).
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
