import Foundation
import SQLite3

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct Metric: Sendable {
    public var key: String, t: Double, v: Double
    public init(_ key: String, _ t: Double, _ v: Double) { self.key = key; self.t = t; self.v = v }
}

/// Local SQLite storage: raw samples, one-minute rollups, events and timeline states.
/// Samples are buffered and written in one transaction per flush to keep disk wakeups rare.
public actor Store {
    public struct Failure: Error, CustomStringConvertible { public let description: String }

    private nonisolated(unsafe) let db: OpaquePointer
    private var seriesIDs: [String: Int64] = [:]
    private var pending: [Metric] = []
    public nonisolated let url: URL

    public static var defaultURL: URL {
        URL.applicationSupportDirectory.appending(path: "BetterVitals/vitals.sqlite")
    }

    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            throw Failure(description: "Cannot open \(url.path)")
        }
        db = handle
        sqlite3_busy_timeout(handle, 2000)
        let schema = """
        PRAGMA auto_vacuum=INCREMENTAL; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS series(id INTEGER PRIMARY KEY, key TEXT UNIQUE NOT NULL);
        CREATE TABLE IF NOT EXISTS samples(series INTEGER, ts REAL, v REAL, PRIMARY KEY(series, ts)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS rollup(series INTEGER, ts REAL, n INTEGER, lost INTEGER, lo REAL, avg REAL, hi REAL,
            PRIMARY KEY(series, ts)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS events(id INTEGER PRIMARY KEY, ts REAL, category TEXT, kind TEXT, state TEXT,
            interface TEXT, title TEXT, detail TEXT, source TEXT, UNIQUE(ts, kind, title, source));
        CREATE TABLE IF NOT EXISTS states(lane TEXT, ts REAL, state INTEGER, PRIMARY KEY(lane, ts)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value REAL);
        """
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else {
            throw Failure(description: String(cString: sqlite3_errmsg(handle)))
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    deinit { sqlite3_close_v2(db) }

    // MARK: Statement helpers

    private enum Bind { case i(Int64), d(Double), s(String), null }

    @discardableResult
    private func run(_ sql: String, _ args: [Bind] = [], row: ((OpaquePointer) -> Void)? = nil) -> Int {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else {
            assertionFailure(String(cString: sqlite3_errmsg(db))); return 0
        }
        defer { sqlite3_finalize(st) }
        bind(st, args)
        while sqlite3_step(st) == SQLITE_ROW { row?(st) }
        return Int(sqlite3_changes(db))
    }

    private func bind(_ st: OpaquePointer, _ args: [Bind]) {
        for (n, a) in args.enumerated() {
            let i = Int32(n + 1)
            switch a {
            case .i(let v): sqlite3_bind_int64(st, i, v)
            case .d(let v): sqlite3_bind_double(st, i, v)
            case .s(let v): sqlite3_bind_text(st, i, v, -1, transient)
            case .null: sqlite3_bind_null(st, i)
            }
        }
    }

    private static func text(_ st: OpaquePointer, _ c: Int32) -> String {
        sqlite3_column_text(st, c).map { String(cString: $0) } ?? ""
    }

    private func seriesID(_ key: String, create: Bool) -> Int64? {
        if let id = seriesIDs[key] { return id }
        if create { run("INSERT OR IGNORE INTO series(key) VALUES(?)", [.s(key)]) }
        var id: Int64?
        run("SELECT id FROM series WHERE key=?", [.s(key)]) { id = sqlite3_column_int64($0, 0) }
        if let id { seriesIDs[key] = id }
        return id
    }

    // MARK: Samples

    public func append(_ batch: [Metric]) {
        pending += batch
        if pending.count > 4000 { flush() }
    }

    public func flush() {
        guard !pending.isEmpty else { return }
        run("BEGIN")
        var st: OpaquePointer?
        if sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO samples VALUES(?,?,?)", -1, &st, nil) == SQLITE_OK, let st {
            for m in pending {
                guard let id = seriesID(m.key, create: true) else { continue }
                bind(st, [.i(id), .d(m.t), m.v.isNaN ? .null : .d(m.v)])
                sqlite3_step(st)
                sqlite3_reset(st)
            }
            sqlite3_finalize(st)
        }
        setMeta("alive", Date.now.timeIntervalSince1970)
        run("COMMIT")
        pending.removeAll(keepingCapacity: true)
    }

    public func meta(_ key: String) -> Double? {
        var v: Double?
        run("SELECT value FROM meta WHERE key=?", [.s(key)]) { v = sqlite3_column_double($0, 0) }
        return v
    }

    public func setMeta(_ key: String, _ value: Double) {
        run("INSERT OR REPLACE INTO meta VALUES(?,?)", [.s(key), .d(value)])
    }

    public func seriesKeys() -> [String] {
        flush()
        var out: [String] = []
        run("SELECT key FROM series ORDER BY key") { out.append(Self.text($0, 0)) }
        return out
    }

    public func rawSamples(_ key: String, from: Double, to: Double) -> [Sample] {
        flush()
        guard let id = seriesID(key, create: false) else { return [] }
        var out: [Sample] = []
        run("SELECT ts, v FROM samples WHERE series=? AND ts BETWEEN ? AND ? ORDER BY ts", [.i(id), .d(from), .d(to)]) {
            out.append(Sample(t: sqlite3_column_double($0, 0),
                              v: sqlite3_column_type($0, 1) == SQLITE_NULL ? .nan : sqlite3_column_double($0, 1)))
        }
        return out
    }

    /// Bucketed min/avg/max. Buckets of a minute or more read the rollups for everything already rolled up.
    public func history(_ key: String, from: Double, to: Double, maxPoints: Int) -> [Sample] {
        flush()
        guard let id = seriesID(key, create: false) else { return [] }
        let bucket = max(1, ((to - from) / Double(max(1, maxPoints))).rounded(.up))
        let mark = bucket >= 60 ? min(meta("rolled") ?? 0, to) : 0
        var out: [Sample] = []
        let read: (OpaquePointer) -> Void = { st in
            let t = sqlite3_column_double(st, 0)
            if sqlite3_column_type(st, 2) == SQLITE_NULL { out.append(Sample(t: t, v: .nan)) } else {
                out.append(Sample(t: t, v: sqlite3_column_double(st, 2), lo: sqlite3_column_double(st, 1),
                                  hi: sqlite3_column_double(st, 3)))
            }
        }
        if mark > from {
            run("""
                SELECT CAST(ts/?1 AS INTEGER)*?1 + ?1/2, min(lo), sum(avg*(n-lost))/nullif(sum(n-lost),0), max(hi)
                FROM rollup WHERE series=?2 AND ts>=?3 AND ts<?4 GROUP BY CAST(ts/?1 AS INTEGER) ORDER BY 1
                """, [.d(bucket), .i(id), .d(from), .d(mark)], row: read)
        }
        run("""
            SELECT CAST(ts/?1 AS INTEGER)*?1 + ?1/2, min(v), avg(v), max(v)
            FROM samples WHERE series=?2 AND ts>=?3 AND ts<=?4 GROUP BY CAST(ts/?1 AS INTEGER) ORDER BY 1
            """, [.d(bucket), .i(id), .d(max(from, mark)), .d(to)], row: read)
        return out
    }

    /// Aggregates complete minutes into `rollup`, then applies retention.
    public func maintain(now: Double = Date.now.timeIntervalSince1970, rawDays: Int, rollupDays: Int, eventDays: Int) {
        flush()
        let upto = (now / 60).rounded(.down) * 60
        run("BEGIN")
        run("""
            INSERT OR REPLACE INTO rollup
            SELECT series, CAST(ts/60 AS INTEGER)*60, count(*), count(*)-count(v), min(v), avg(v), max(v)
            FROM samples WHERE ts>=? AND ts<? GROUP BY series, CAST(ts/60 AS INTEGER)
            """, [.d(meta("rolled") ?? 0), .d(upto)])
        setMeta("rolled", upto)
        run("DELETE FROM samples WHERE ts<?", [.d(now - Double(rawDays) * 86400)])
        run("DELETE FROM rollup WHERE ts<?", [.d(now - Double(rollupDays) * 86400)])
        run("DELETE FROM events WHERE ts<?", [.d(now - Double(eventDays) * 86400)])
        run("DELETE FROM states WHERE ts<?", [.d(now - Double(eventDays) * 86400)])
        run("COMMIT")
        run("PRAGMA incremental_vacuum(500)")
    }

    // MARK: Events

    /// Returns the stored event with its row id, or nil if the same observation was already recorded.
    public func insert(_ e: NetEvent) -> NetEvent? {
        let n = run("""
            INSERT OR IGNORE INTO events(ts,category,kind,state,interface,title,detail,source) VALUES(?,?,?,?,?,?,?,?)
            """, [.d(e.date.timeIntervalSince1970), .s(e.category.rawValue), .s(e.kind.rawValue), .s(e.state.rawValue),
                  .s(e.interface), .s(e.title), .s(e.detail), .s(e.source)])
        guard n > 0 else { return nil }
        var out = e
        out.id = sqlite3_last_insert_rowid(db)
        return out
    }

    public func events(from: Double, to: Double, limit: Int = 5000) -> [NetEvent] {
        var out: [NetEvent] = []
        run("""
            SELECT id,ts,category,kind,state,interface,title,detail,source FROM events
            WHERE ts BETWEEN ? AND ? ORDER BY ts DESC, id DESC LIMIT ?
            """, [.d(from), .d(to), .i(Int64(limit))]) { st in
            guard let c = EventCategory(rawValue: Self.text(st, 2)), let k = EventKind(rawValue: Self.text(st, 3)),
                  let s = EventState(rawValue: Self.text(st, 4)) else { return }
            out.append(NetEvent(id: sqlite3_column_int64(st, 0),
                                date: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)),
                                category: c, kind: k, state: s, interface: Self.text(st, 5), title: Self.text(st, 6),
                                detail: Self.text(st, 7), source: Self.text(st, 8)))
        }
        return out
    }

    // MARK: Timeline states

    public func record(_ s: LaneTransition) {
        run("INSERT OR REPLACE INTO states VALUES(?,?,?)", [.s(s.lane.rawValue), .d(s.t), .i(Int64(s.state.rawValue))])
    }

    /// Transitions in the window, preceded by each lane's state as of `from`.
    public func states(from: Double, to: Double) -> [LaneTransition] {
        var out: [LaneTransition] = []
        for lane in Lane.allCases {
            let read: (OpaquePointer) -> Void = {
                out.append(LaneTransition(lane: lane, t: sqlite3_column_double($0, 0),
                                          state: LaneState(rawValue: Int(sqlite3_column_int64($0, 1))) ?? .noData))
            }
            run("SELECT ts,state FROM states WHERE lane=? AND ts<? ORDER BY ts DESC LIMIT 1",
                [.s(lane.rawValue), .d(from)], row: read)
            run("SELECT ts,state FROM states WHERE lane=? AND ts BETWEEN ? AND ? ORDER BY ts",
                [.s(lane.rawValue), .d(from), .d(to)], row: read)
        }
        return out
    }

    public func eraseAll() {
        pending.removeAll()
        for t in ["samples", "rollup", "events", "states", "meta"] { run("DELETE FROM \(t)") }
        run("VACUUM")
    }

    public nonisolated var sizeOnDisk: Int64 {
        ["", "-wal"].reduce(0) { sum, suffix in
            let a = try? FileManager.default.attributesOfItem(atPath: url.path + suffix)
            return sum + ((a?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }
}
