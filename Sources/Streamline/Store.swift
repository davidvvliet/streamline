import Foundation
import SQLite3

struct Dictation: Identifiable {
    let id: Int64
    let date: Date
    let text: String
    let words: Int
    let duration: Double
    let app: String
    var wpm: Int { duration > 0 ? Int((Double(words) / duration * 60).rounded()) : 0 }
}

struct Replacement: Identifiable {
    let id: Int64
    let spoken: String
    let written: String
}

/// Everything is kept in one SQLite file under ~/Library/Application Support/Streamline.
@MainActor
final class Store: ObservableObject {
    @Published private(set) var dictations: [Dictation] = []  // newest first
    @Published private(set) var replacements: [Replacement] = []

    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String? = nil) {
        let file: String
        if let path {
            file = path
        } else {
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Streamline", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            file = dir.appendingPathComponent("streamline.sqlite").path
        }
        sqlite3_open(file, &db)
        sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS dictations(
                id INTEGER PRIMARY KEY, ts REAL NOT NULL, text TEXT NOT NULL,
                words INTEGER NOT NULL, duration REAL NOT NULL, app TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS replacements(
                id INTEGER PRIMARY KEY, spoken TEXT NOT NULL, written TEXT NOT NULL);
            """, nil, nil, nil)
        reload()
    }

    private func run(_ sql: String, _ bind: (OpaquePointer?) -> Void = { _ in }, row: ((OpaquePointer?) -> Void)? = nil) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        while sqlite3_step(stmt) == SQLITE_ROW { row?(stmt) }
    }

    private func reload() {
        var d: [Dictation] = []
        run("SELECT id, ts, text, words, duration, app FROM dictations ORDER BY ts DESC", row: { s in
            d.append(Dictation(
                id: sqlite3_column_int64(s, 0),
                date: Date(timeIntervalSince1970: sqlite3_column_double(s, 1)),
                text: String(cString: sqlite3_column_text(s, 2)),
                words: Int(sqlite3_column_int64(s, 3)),
                duration: sqlite3_column_double(s, 4),
                app: String(cString: sqlite3_column_text(s, 5))))
        })
        var r: [Replacement] = []
        run("SELECT id, spoken, written FROM replacements ORDER BY spoken COLLATE NOCASE", row: { s in
            r.append(Replacement(
                id: sqlite3_column_int64(s, 0),
                spoken: String(cString: sqlite3_column_text(s, 1)),
                written: String(cString: sqlite3_column_text(s, 2))))
        })
        dictations = d
        replacements = r
    }

    func add(text: String, duration: Double, app: String, date: Date = Date()) {
        run("INSERT INTO dictations(ts, text, words, duration, app) VALUES(?,?,?,?,?)", { s in
            sqlite3_bind_double(s, 1, date.timeIntervalSince1970)
            sqlite3_bind_text(s, 2, text, -1, self.transient)
            sqlite3_bind_int64(s, 3, Int64(Cleaner.wordCount(text)))
            sqlite3_bind_double(s, 4, duration)
            sqlite3_bind_text(s, 5, app, -1, self.transient)
        })
        reload()
    }

    func delete(_ dictation: Dictation) {
        run("DELETE FROM dictations WHERE id = ?", { s in sqlite3_bind_int64(s, 1, dictation.id) })
        reload()
    }

    func addReplacement(spoken: String, written: String) {
        run("INSERT INTO replacements(spoken, written) VALUES(?,?)", { s in
            sqlite3_bind_text(s, 1, spoken, -1, self.transient)
            sqlite3_bind_text(s, 2, written, -1, self.transient)
        })
        reload()
    }

    func delete(_ replacement: Replacement) {
        run("DELETE FROM replacements WHERE id = ?", { s in sqlite3_bind_int64(s, 1, replacement.id) })
        reload()
    }

    // MARK: Stats

    var totalWords: Int { dictations.reduce(0) { $0 + $1.words } }

    var averageWPM: Int {
        let seconds = dictations.reduce(0.0) { $0 + $1.duration }
        return seconds > 0 ? Int((Double(totalWords) / seconds * 60).rounded()) : 0
    }

    /// Consecutive days with at least one dictation, ending today or yesterday.
    var streak: Int {
        let cal = Calendar.current
        let days = Set(dictations.map { cal.startOfDay(for: $0.date) })
        var day = cal.startOfDay(for: Date())
        if !days.contains(day) { day = cal.date(byAdding: .day, value: -1, to: day)! }
        var count = 0
        while days.contains(day) {
            count += 1
            day = cal.date(byAdding: .day, value: -1, to: day)!
        }
        return count
    }

    /// Word totals for the last `days` days, oldest first, today last.
    func wordsPerDay(_ days: Int) -> [Int] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var totals = [Int](repeating: 0, count: days)
        for d in dictations {
            let diff = cal.dateComponents([.day], from: cal.startOfDay(for: d.date), to: today).day ?? days
            if diff >= 0, diff < days { totals[days - 1 - diff] += d.words }
        }
        return totals
    }
}
