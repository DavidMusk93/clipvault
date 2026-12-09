import Foundation
import SQLite3
import CryptoKit

enum DatabaseError: Error {
    case connectionFailed
    case statementFailed(String)
    case queryFailed(String)
}

/// Cursor for keyset pagination: (timestamp DESC, id DESC).
///
/// Wire format: `{hex(Double.bitPattern)}:{uuid}` so the timestamp round-trips **bit-exact**
/// through JSON/URL. Default `"\(double)"` / short decimal forms can round **up** and make
/// `timestamp < ?` re-include the previous page's last row (first-scroll duplicates).
struct ClipCursor: Equatable {
    let timestamp: Double
    let id: String
    /// Relevance mode (`order=relevance`): bm25 order has no (timestamp, id) keyset,
    /// so ranked search pages by offset. Encoded as `o:<n>`.
    var offset: Int? = nil

    func encode() -> String {
        if let offset { return "o:\(offset)" }
        let bits = String(timestamp.bitPattern, radix: 16)
        return "\(bits):\(id)"
    }

    static func decode(_ raw: String) -> ClipCursor? {
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[1].isEmpty else { return nil }
        if parts[0] == "o", let n = Int(parts[1]) { return ClipCursor(timestamp: 0, id: "", offset: n) }
        let id = parts[1]
        // Preferred: hex IEEE-754 bits
        if let bits = UInt64(parts[0], radix: 16) {
            return ClipCursor(timestamp: Double(bitPattern: bits), id: id)
        }
        // Backward compat: legacy decimal timestamp strings
        guard let ts = Double(parts[0]) else { return nil }
        return ClipCursor(timestamp: ts, id: id)
    }
}

struct ClipPage {
    let items: [ClipboardItem]
    let nextCursor: ClipCursor?
}

/// SQLite store for ClipVault.
/// Runtime: `sqlite-runtime-tricks` — WAL, busy_timeout, ANALYZE, FTS5 trigram,
/// writer queue + WAL read connection, latest-alive upsert, batched cleanup, online backup.
/// Never full-scan `html_content` with LIKE; never VACUUM the live writer (skill §3/§4).
/// Serial writer queue that times every block. A block over `slowMs` emits
/// `db_write(kind=dbq)` naming the DatabaseManager method that submitted it
/// (captured on the submitting thread, then demangled) — so a stall explains
/// itself instead of only showing up as a point-sample queue wait.
final class InstrumentedQueue {
    private let q: DispatchQueue
    private static let slowMs = 250.0

    init(label: String, qos: DispatchQoS = .unspecified) {
        q = DispatchQueue(label: label, qos: qos)
    }

    /// First ClipVault frame on the *submitting* thread, demangled to "Class.method".
    private static func callerReason() -> String {
        // Skip the instrumenter's own frames; the first real ClipVault frame is the
        // DatabaseManager method that submitted the block.
        guard let frame = Thread.callStackSymbols.first(where: {
            $0.contains("ClipVault") && !$0.contains("InstrumentedQueue")
        }) else { return "dbq" }
        let comps = frame.split(separator: " ", omittingEmptySubsequences: true)
        guard comps.count >= 4 else { return "dbq" }
        var sym = String(comps[3])
        if let r = sym.range(of: "ClipVault") { sym = String(sym[r.upperBound...]) }
        var parts: [String] = []
        var i = sym.startIndex
        while i < sym.endIndex, parts.count < 3 {
            var j = i
            while j < sym.endIndex, sym[j].isNumber { j = sym.index(after: j) }
            guard j > i, let n = Int(sym[i..<j]), n > 0, n < 64,
                  let end = sym.index(j, offsetBy: n, limitedBy: sym.endIndex) else { break }
            parts.append(String(sym[j..<end]))
            i = end
            while i < sym.endIndex, !sym[i].isNumber { i = sym.index(after: i) }
        }
        let name = parts.isEmpty ? String(comps[3].suffix(30)) : parts.joined(separator: ".")
        return String(name.prefix(32))
    }

    private func report(since t0: UInt64, reason: String) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000
        guard ms >= Self.slowMs else { return }
        UiMetrics.shared.emit("db_write", durMs: ms, ok: true, payload: ["kind": "dbq", "reason": reason])
    }

    func async(execute work: @escaping () -> Void) {
        let reason = Self.callerReason()
        q.async {
            let t0 = DispatchTime.now().uptimeNanoseconds
            work()
            self.report(since: t0, reason: reason)
        }
    }

    func asyncAfter(deadline: DispatchTime, execute work: @escaping () -> Void) {
        let reason = Self.callerReason()
        q.asyncAfter(deadline: deadline) {
            let t0 = DispatchTime.now().uptimeNanoseconds
            work()
            self.report(since: t0, reason: reason)
        }
    }

    func sync<T>(execute work: () -> T) -> T {
        let reason = Self.callerReason()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let out = q.sync(execute: work)
        report(since: t0, reason: reason)
        return out
    }

    var raw: DispatchQueue { q }
}

final class DatabaseManager: ObservableObject {
    private let appDir: URL
    private let dbPath: URL
    /// Content-addressed blob store: `blobs/{content_hash}.bin` (images/pdf/rtf out of SQLite).
    private let blobsDir: URL
    private let dbQueue = InstrumentedQueue(label: "com.clipvault.database", qos: .userInitiated)
    /// WAL readers must not share the writer handle or sit behind VACUUM/backup on dbQueue.
    private let readQueue = DispatchQueue(label: "com.clipvault.database.read", qos: .userInitiated)
    private var db: OpaquePointer?
    private var readDB: OpaquePointer?
    private var maintenanceTimer: DispatchSourceTimer?
    private let fm = FileManager.default

    private static let deleteBatchSize = 500
    /// Per maintenance tick: max stale rows removed (jvns: short writer batches).
    private static let dedupeBatchSize = 50
    /// How often to run light maintenance (dedupe batch + orphan FTS).
    private static let maintenanceIntervalSeconds: Double = 10 * 60
    /// Heavy optimize cadence (also runs on some maintenance ticks).
    private static let optimizeEveryNMaintenances = 36 // ~6h at 10min
    /// Inline BLOB larger than this is written to CAS and nulled in SQLite.
    private static let inlineBlobMaxBytes = 0 // always externalize image/pdf/rtf payloads
    private var maintenanceTicks = 0

    /// Active FTS tokenizer: "trigram" (fuzzy substring) or "unicode61".
    private var ftsTokenizer: String = "unicode61"
    /// Extra FTS column `judgment_text`. Bump to DROP+rebuild clipboard_fts.
    private static let ftsSchemaVersion = "judgment_v1"

    init() {
        appDir = Self.resolveDataRoot()
        try? fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        dbPath = appDir.appendingPathComponent("clipflow.db")
        blobsDir = appDir.appendingPathComponent("blobs", isDirectory: true)
        materializeBlobsIfSymlinked()
        try? fm.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: appDir.appendingPathComponent("config", isDirectory: true), withIntermediateDirectories: true)
        try? fm.createDirectory(at: appDir.appendingPathComponent("logs", isDirectory: true), withIntermediateDirectories: true)
        print("[Database] data root: \(appDir.path)")

        initializeDatabase()
        assertDataHomeSaneOrExit()
        startMaintenanceTimer()
    }

    /// Local data root (db + CAS blobs + config).
    /// - `CLIPVAULT_HOME` or legacy `KEEPSAKE_HOME` env wins (LaunchAgent **must** set one).
    /// - Never silently open an empty App Support library when `~/Documents/ClipFlow/clipflow.db`
    ///   already holds the real corpus (incident 2026-08-11: bare `nohup` → wrong home → “history lost”).
    /// - Under launchd without env: refuse empty App Support fallback; prefer Documents if a
    ///   non-trivial db is visible, else exit so KeepAlive cannot serve a blank UI.
    static func resolveDataRoot() -> URL {
        let fm = FileManager.default
        let appSupport = (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support"))
            .appendingPathComponent("Keepsake", isDirectory: true)
        let docs = (fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Documents"))
            .appendingPathComponent("ClipFlow", isDirectory: true)

        func dbFileSize(_ root: URL) -> Int {
            let url = root.appendingPathComponent("clipflow.db")
            guard fm.fileExists(atPath: url.path) else { return 0 }
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        /// Empty / freshly created SQLite is ~4KB; real libraries are multi‑MB.
        let nontrivial = 65_536

        if let raw = (ProcessInfo.processInfo.environment["CLIPVAULT_HOME"]
            ?? ProcessInfo.processInfo.environment["KEEPSAKE_HOME"])?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let chosen = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
            let chosenSize = dbFileSize(chosen)
            let docsSize = dbFileSize(docs)
            let asSize = dbFileSize(appSupport)
            // If env points at a tiny/new db but another known home holds the corpus, hard-fail.
            if chosenSize < nontrivial {
                if docsSize >= nontrivial && chosen.standardizedFileURL != docs.standardizedFileURL {
                    fputs("[Database] FATAL: \(chosen.path) looks empty (clipflow.db \(chosenSize)B) but \(docs.path) has \(docsSize)B. Fix CLIPVAULT_HOME/KEEPSAKE_HOME (incident 2026-08-11).\n", stderr)
                    exit(1)
                }
                if asSize >= nontrivial && chosen.standardizedFileURL != appSupport.standardizedFileURL {
                    fputs("[Database] FATAL: \(chosen.path) looks empty (clipflow.db \(chosenSize)B) but \(appSupport.path) has \(asSize)B. Fix CLIPVAULT_HOME/KEEPSAKE_HOME.\n", stderr)
                    exit(1)
                }
            }
            return chosen
        }

        let docsSize = dbFileSize(docs)
        let asSize = dbFileSize(appSupport)
        // Prefer whichever known root already holds the larger non-trivial library.
        if docsSize >= nontrivial || asSize >= nontrivial {
            if docsSize >= asSize {
                print("[Database] resolveDataRoot: prefer Documents/ClipFlow (db \(docsSize)B >= AppSupport \(asSize)B)")
                return docs
            }
            print("[Database] resolveDataRoot: prefer App Support/Keepsake (db \(asSize)B > Documents \(docsSize)B)")
            return appSupport
        }

        let underLaunchd = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] != nil
        if underLaunchd {
            fputs("[Database] FATAL: under launchd without CLIPVAULT_HOME/KEEPSAKE_HOME and no non-trivial clipflow.db found. Refusing to create empty App Support library (incident 2026-08-11). Set env in LaunchAgent plist.\n", stderr)
            exit(1)
        }
        if fm.fileExists(atPath: docs.appendingPathComponent("clipflow.db").path) {
            return docs
        }
        return appSupport
    }

    /// Boot-time corpus sanity: log path + refuse to serve a blank library when alternate home has data.
    func assertDataHomeSaneOrExit() {
        var itemCount: Int = -1
        dbQueue.sync {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM clipboard_items;", -1, &stmt, nil) == SQLITE_OK {
                if sqlite3_step(stmt) == SQLITE_ROW {
                    itemCount = Int(sqlite3_column_int(stmt, 0))
                }
            }
            sqlite3_finalize(stmt)
        }
        let size = (try? dbPath.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        print("[Database] open ok path=\(appDir.path) dbBytes=\(size) items=\(itemCount)")
        // If this home is essentially empty, check the other canonical path.
        if itemCount >= 0 && itemCount < 5 {
            let fm = FileManager.default
            let docs = (fm.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Documents"))
                .appendingPathComponent("ClipFlow", isDirectory: true)
            let appSupport = (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support"))
                .appendingPathComponent("Keepsake", isDirectory: true)
            let altRoots = [docs, appSupport].filter { $0.standardizedFileURL != appDir.standardizedFileURL }
            for alt in altRoots {
                let altDb = alt.appendingPathComponent("clipflow.db")
                let altSize = (try? altDb.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if altSize >= 65_536 {
                    fputs("[Database] FATAL: this data root has only \(itemCount) items but \(altDb.path) is \(altSize)B — wrong home (incident 2026-08-11). Set KEEPSAKE_HOME to the real library and restart via LaunchAgent.\n", stderr)
                    exit(1)
                }
            }
        }
    }

    var dbFileURL: URL { dbPath }
    /// Public for CloudDocs backup CAS sync.
    var blobsDirectoryURL: URL { blobsDir }

    // MARK: - Content-addressed blobs (sqlite skill §6)

    func blobFileURL(hash: String) -> URL {
        blobsDir.appendingPathComponent(hash + ".bin")
    }

    /// LaunchAgent + TCC cannot read historical CAS through a Documents symlink.
    /// Copy into CLIPVAULT_HOME/blobs (real directory) once.
    private func materializeBlobsIfSymlinked() {
        let path = blobsDir.path
        guard let dest = try? fm.destinationOfSymbolicLink(atPath: path) else { return }
        let src = (dest as NSString).isAbsolutePath
            ? URL(fileURLWithPath: dest, isDirectory: true)
            : blobsDir.deletingLastPathComponent().appendingPathComponent(dest, isDirectory: true)
        print("[Database] blobs is symlink -> \(src.path); materializing into data home")
        let tmp = appDir.appendingPathComponent("blobs.materialize-tmp", isDirectory: true)
        try? fm.removeItem(at: tmp)
        do {
            try fm.copyItem(at: src, to: tmp)
            let bak = appDir.appendingPathComponent("blobs.symlink.bak")
            try? fm.removeItem(at: bak)
            try fm.moveItem(at: blobsDir, to: bak)
            try fm.moveItem(at: tmp, to: blobsDir)
            print("[Database] blobs materialized at \(blobsDir.path)")
        } catch {
            print("[Database] blobs materialize failed: \(error)")
            try? fm.removeItem(at: tmp)
        }
    }

    @discardableResult
    func writeBlobFile(hash: String, data: Data) -> Bool {
        let url = blobFileURL(hash: hash)
        // Existence check must NOT read the whole blob (this is called on dbQueue for
        // image/rtf/pdf captures; a full File read used to stall the writer for seconds).
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 16 { return true }
        do {
            try fm.createDirectory(at: blobsDir, withIntermediateDirectories: true)
            try? fm.removeItem(at: url)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            print("[DatabaseManager] blob write failed: \(error)")
            return false
        }
    }

    func readBlobFile(hash: String) -> Data? {
        guard let h = BlobCAS.storageKey(hash) else { return nil }
        var urls: [URL] = [blobFileURL(hash: h)]
        let docs = (fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Documents"))
            .appendingPathComponent("ClipFlow/blobs", isDirectory: true)
        if docs.standardizedFileURL != blobsDir.resolvingSymlinksInPath().standardizedFileURL {
            urls.append(docs.appendingPathComponent(h + ".bin"))
        }
        for url in urls {
            guard let data = try? Data(contentsOf: url), data.count > 16 else { continue }
            if url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                != blobsDir.resolvingSymlinksInPath().standardizedFileURL {
                _ = writeBlobFile(hash: h, data: data)
            }
            return data
        }
        return nil
    }

    /// Import a blob from backup CAS into local store (restore path).
    /// Existence is not enough — symlink/TCC can exist and still be unreadable.
    func importBlobIfNeeded(hash: String, from source: URL) {
        let dest = blobFileURL(hash: hash)
        if let attrs = try? fm.attributesOfItem(atPath: dest.path),
           let size = attrs[.size] as? Int, size > 16 { return }
        try? fm.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: dest)
        try? fm.copyItem(at: source, to: dest)
    }

    /// Living archive roots (HTML sha). Used to repair incomplete `web_archive` closures.
    func archivedPointers() -> [(id: UUID, sha: String)] {
        performReadSync {
            guard let db = self.readDB ?? self.db else { return [] }
            var stmt: OpaquePointer?
            let sql = """
            SELECT id, archive_html_sha FROM clipboard_items
            WHERE archive_html_sha IS NOT NULL AND TRIM(archive_html_sha) != ''
              AND deleted_at IS NULL;
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            var out: [(UUID, String)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let idStr = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let sha = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                if let id = UUID(uuidString: idStr), ArchiveImageInliner.isAssetSHA(sha.lowercased()) {
                    out.append((id, sha.lowercased()))
                }
            }
            sqlite3_finalize(stmt)
            return out
        }
    }

    // MARK: - Open / pragmas / schema

    private func initializeDatabase() {
        if openAndConfigure() {
            createTables()
            migrateSchema()
            bootstrapFTSIfNeeded()
            let exploded = repairExplodedComposeNotesLocked()
            if exploded > 0 {
                print("[DatabaseManager] flattened exploded compose notes=\(exploded)")
            }
            runAnalyze()
            // Blob peel off the request path. Never full VACUUM here (skill §3).
            dbQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self = self else { return }
                self.migrateInlineBlobsToFiles(maxBatches: 200)
                self.peelArchiveHtmlOutOfRow()
                self.demoteDecorativeHtmlRows()
                self.backfillTextHashes(limit: 2000)
                self.drainDuplicates(maxBatches: 40)
                // Undo any substr_fold soft-deletes (feature removed — too aggressive).
                let restored = self.restoreSubstrFoldVictims(limit: 5000)
                if restored > 0 {
                    print("[DatabaseManager] restored substr_fold victims=\(restored)")
                }
                let tsRestored = self.restoreCaptureTimestampsIfNeeded()
                if tsRestored > 0 {
                    print("[DatabaseManager] restored capture timestamps=\(tsRestored)")
                }
                self.runAnalyze()
            }
        } else {
            print("Failed to open SQLite database at \(dbPath.path)")
        }
    }

    @discardableResult
    private func openAndConfigure() -> Bool {
        closeReadConnection()
        if sqlite3_open(dbPath.path, &db) != SQLITE_OK {
            return false
        }
        applyConnectionPragmas(db)
        // auto_vacuum only takes effect on an empty file (or after VACUUM). Never VACUUM live.
        let tables = scalarInt64("SELECT COUNT(*) FROM sqlite_master WHERE type='table';") ?? 1
        if tables == 0 {
            execQuiet("PRAGMA auto_vacuum=INCREMENTAL;")
        }
        _ = openReadConnection()
        return true
    }

    private func applyConnectionPragmas(_ handle: OpaquePointer?) {
        guard let handle else { return }
        execQuiet("PRAGMA journal_mode=WAL;", on: handle)
        execQuiet("PRAGMA synchronous=NORMAL;", on: handle)
        execQuiet("PRAGMA busy_timeout=5000;", on: handle)
        execQuiet("PRAGMA temp_store=MEMORY;", on: handle)
        execQuiet("PRAGMA foreign_keys=ON;", on: handle)
        execQuiet("PRAGMA mmap_size=268435456;", on: handle)
        execQuiet("PRAGMA cache_size=-64000;", on: handle)
        execQuiet("PRAGMA wal_autocheckpoint=1000;", on: handle)
    }

    @discardableResult
    private func openReadConnection() -> Bool {
        closeReadConnection()
        guard db != nil else { return false }
        let flags = SQLITE_OPEN_READONLY
        if sqlite3_open_v2(dbPath.path, &readDB, flags, nil) != SQLITE_OK {
            print("[DatabaseManager] read connection failed — list/search share writer queue")
            readDB = nil
            return false
        }
        applyConnectionPragmas(readDB)
        execQuiet("PRAGMA query_only=ON;", on: readDB)
        return true
    }

    private func closeReadConnection() {
        if let h = readDB {
            sqlite3_close(h)
            readDB = nil
        }
    }

    /// Emit a `db_read` row only for slow reads, so the metric stays cheap but
    /// still surfaces lock waits / big scans.
    private func timedRead(_ work: () -> Void) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        work()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000
        if ms >= 10 { UiMetrics.shared.emit("db_read", durMs: ms, ok: true) }
    }

    private func performRead(_ work: @escaping () -> Void) {
        let timed = { self.timedRead(work) }
        if readDB != nil {
            readQueue.async(execute: timed)
        } else {
            dbQueue.async(execute: timed)
        }
    }

    /// Write-queue congestion probe: time to enqueue a no-op on dbQueue. Called from a
    /// different queue so a backed-up writer shows up as `db_write` (kind=queue).
    func writeQueueWaitMs() -> Double {
        let t0 = DispatchTime.now().uptimeNanoseconds
        dbQueue.sync {}
        return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000
    }

    private func performReadSync<T>(_ work: () -> T) -> T {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let out = readDB != nil ? readQueue.sync(execute: work) : dbQueue.sync(execute: work)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000
        if ms >= 10 { UiMetrics.shared.emit("db_read", durMs: ms, ok: true) }
        return out
    }

    /// List/search never ship archive-sized HTML (skill §7). Use html_bytes so we
    /// do not `length()` overflow pages on every page fetch.
    /// html/rtf clipboard snippets (Lark tables, Chrome copy) are often 8–48KB;
    /// those must reach the wall renderer. Bigger bodies hydrate via GET ?id=.
    private static let listHtmlLimitRich = 49152
    private static let listHtmlLimitOther = 8192
    private static let listHtmlSQL = """
        CASE
          WHEN html_content IS NULL THEN NULL
          WHEN type IN ('html','rtf') AND html_bytes IS NOT NULL AND html_bytes > \(listHtmlLimitRich) THEN NULL
          WHEN type IN ('html','rtf') AND html_bytes IS NOT NULL THEN html_content
          WHEN type IN ('html','rtf') AND length(html_content) <= \(listHtmlLimitRich) THEN html_content
          WHEN type IN ('html','rtf') THEN NULL
          WHEN html_bytes IS NOT NULL AND html_bytes > \(listHtmlLimitOther) THEN NULL
          WHEN html_bytes IS NOT NULL THEN html_content
          WHEN length(html_content) <= \(listHtmlLimitOther) THEN html_content
          ELSE NULL
        END
        """
    private static let listHtmlSQLAliased = """
        CASE
          WHEN c.html_content IS NULL THEN NULL
          WHEN c.type IN ('html','rtf') AND c.html_bytes IS NOT NULL AND c.html_bytes > \(listHtmlLimitRich) THEN NULL
          WHEN c.type IN ('html','rtf') AND c.html_bytes IS NOT NULL THEN c.html_content
          WHEN c.type IN ('html','rtf') AND length(c.html_content) <= \(listHtmlLimitRich) THEN c.html_content
          WHEN c.type IN ('html','rtf') THEN NULL
          WHEN c.html_bytes IS NOT NULL AND c.html_bytes > \(listHtmlLimitOther) THEN NULL
          WHEN c.html_bytes IS NOT NULL THEN c.html_content
          WHEN length(c.html_content) <= \(listHtmlLimitOther) THEN c.html_content
          ELSE NULL
        END
        """
    /// Mirrors `listHtmlSQL`'s trimming so a list row can say *why* it has no body:
    /// 1 = body exists but was trimmed for budget; 0 = no body to hydrate.
    private static let listHtmlOmittedSQL = """
        CASE
          WHEN html_content IS NULL THEN 0
          WHEN type IN ('html','rtf') AND html_bytes IS NOT NULL AND html_bytes > \(listHtmlLimitRich) THEN 1
          WHEN type IN ('html','rtf') AND html_bytes IS NULL AND length(html_content) > \(listHtmlLimitRich) THEN 1
          WHEN type NOT IN ('html','rtf') AND html_bytes IS NOT NULL AND html_bytes > \(listHtmlLimitOther) THEN 1
          WHEN type NOT IN ('html','rtf') AND html_bytes IS NULL AND length(html_content) > \(listHtmlLimitOther) THEN 1
          ELSE 0
        END
        """
    private static let listHtmlOmittedSQLAliased = """
        CASE
          WHEN c.html_content IS NULL THEN 0
          WHEN c.type IN ('html','rtf') AND c.html_bytes IS NOT NULL AND c.html_bytes > \(listHtmlLimitRich) THEN 1
          WHEN c.type IN ('html','rtf') AND c.html_bytes IS NULL AND length(c.html_content) > \(listHtmlLimitRich) THEN 1
          WHEN c.type NOT IN ('html','rtf') AND c.html_bytes IS NOT NULL AND c.html_bytes > \(listHtmlLimitOther) THEN 1
          WHEN c.type NOT IN ('html','rtf') AND c.html_bytes IS NULL AND length(c.html_content) > \(listHtmlLimitOther) THEN 1
          ELSE 0
        END
        """
    /// Shared list tail: `link_count` then `shared`. Never insert columns in the middle
    /// (a missed SELECT would shift archive sha).
    private static let listTailSQL = """
        COALESCE(copy_count, 1), deleted_at, first_seen_at,
        user_note, user_stage, user_rating, user_context_updated_at,
        pinned_at, archive_html_sha, COALESCE(link_count, 0),
        EXISTS(SELECT 1 FROM share_links sl WHERE sl.item_id = id AND sl.revoked_at IS NULL)
        """
    private static let listTailSQLAliased = """
        COALESCE(c.copy_count, 1), c.deleted_at, c.first_seen_at,
        c.user_note, c.user_stage, c.user_rating, c.user_context_updated_at,
        c.pinned_at, c.archive_html_sha, COALESCE(c.link_count, 0),
        EXISTS(SELECT 1 FROM share_links sl WHERE sl.item_id = c.id AND sl.revoked_at IS NULL)
        """

    private func createTables() {
        let createSQL = """
        CREATE TABLE IF NOT EXISTS clipboard_items (
            id TEXT PRIMARY KEY,
            timestamp REAL NOT NULL,
            type TEXT NOT NULL,
            content_hash TEXT NOT NULL,
            text_content TEXT,
            image_data BLOB,
            file_urls TEXT,
            url TEXT,
            rtf_data BLOB,
            pdf_data BLOB,
            html_content TEXT,
            raw_data BLOB,
            source_app TEXT,
            ocr_text TEXT
        );
        CREATE TABLE IF NOT EXISTS keepsake_meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS clipboard_events (
            id TEXT PRIMARY KEY,
            item_id TEXT NOT NULL,
            content_hash TEXT NOT NULL,
            event_ts REAL NOT NULL,
            type TEXT NOT NULL,
            source_app TEXT,
            kind TEXT NOT NULL DEFAULT 'capture',
            detail TEXT
        );
        CREATE TABLE IF NOT EXISTS operation_logs (
            id TEXT PRIMARY KEY,
            ts REAL NOT NULL,
            action TEXT NOT NULL,
            item_id TEXT,
            content_hash TEXT,
            detail TEXT,
            source TEXT NOT NULL DEFAULT 'system',
            dur_ms REAL
        );
        CREATE INDEX IF NOT EXISTS idx_timestamp ON clipboard_items(timestamp);
        CREATE INDEX IF NOT EXISTS idx_ts_id ON clipboard_items(timestamp DESC, id DESC);
        CREATE INDEX IF NOT EXISTS idx_content_hash ON clipboard_items(content_hash);
        CREATE INDEX IF NOT EXISTS idx_events_hash_ts ON clipboard_events(content_hash, event_ts DESC);
        CREATE INDEX IF NOT EXISTS idx_events_item_ts ON clipboard_events(item_id, event_ts DESC);
        CREATE INDEX IF NOT EXISTS idx_events_ts ON clipboard_events(event_ts DESC);
        CREATE INDEX IF NOT EXISTS idx_oplogs_ts ON operation_logs(ts DESC);
        """
        execQuiet(createSQL)
    }

    /// Soft-delete TTL (seconds). Default 30 days.
    private static let trashTTLSeconds: Double = 30 * 24 * 3600

    private func migrateSchema() {
        // copy_count: how many times this exact content was re-copied (latest-alive).
        if !columnExists("clipboard_items", "copy_count") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN copy_count INTEGER NOT NULL DEFAULT 1;")
        }
        if !columnExists("clipboard_items", "deleted_at") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN deleted_at REAL;")
        }
        if !columnExists("clipboard_items", "first_seen_at") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN first_seen_at REAL;")
            // Backfill from timestamp for existing rows.
            execQuiet("UPDATE clipboard_items SET first_seen_at = timestamp WHERE first_seen_at IS NULL;")
        }
        if !columnExists("clipboard_events", "detail") {
            execQuiet("ALTER TABLE clipboard_events ADD COLUMN detail TEXT;")
        }
        // User judgment projections (payload remains immutable — see applyUserContext).
        if !columnExists("clipboard_items", "user_note") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN user_note TEXT;")
        }
        if !columnExists("clipboard_items", "user_stage") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN user_stage TEXT;")
        }
        if !columnExists("clipboard_items", "user_rating") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN user_rating INTEGER;")
        }
        if !columnExists("clipboard_items", "user_context_updated_at") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN user_context_updated_at REAL;")
        }
        // Archive body is not clipboard html_content. Prefer CAS pointer, then TEXT.
        if !columnExists("clipboard_items", "archive_html") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN archive_html TEXT;")
        }
        if !columnExists("clipboard_items", "archive_html_sha") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN archive_html_sha TEXT;")
        }
        if !columnExists("clipboard_items", "html_bytes") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN html_bytes INTEGER;")
            // One-time: avoid length() on list scans. 752 rows is cheap.
            execQuiet("UPDATE clipboard_items SET html_bytes = length(html_content) WHERE html_content IS NOT NULL AND html_bytes IS NULL;")
        }
        if !columnExists("clipboard_items", "text_hash") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN text_hash TEXT;")
        }
        execQuiet("CREATE INDEX IF NOT EXISTS idx_text_hash ON clipboard_items(text_hash);")
        execQuiet("CREATE INDEX IF NOT EXISTS idx_list_alive ON clipboard_items(timestamp DESC, id DESC) WHERE deleted_at IS NULL AND pinned_at IS NULL;")
        // Personal learning layer: projected snapshot + append-only ops.
        if !columnExists("clipboard_items", "pinned_at") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN pinned_at REAL;")
        }
        execQuiet("CREATE INDEX IF NOT EXISTS idx_pinned_at ON clipboard_items(pinned_at DESC) WHERE pinned_at IS NOT NULL;")
        if !columnExists("clipboard_items", "reader_state") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN reader_state TEXT;")
        }
        // Searchable user-authored text (eval notes + View comments/quotes). Not capture payload.
        if !columnExists("clipboard_items", "judgment_text") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN judgment_text TEXT;")
        }
        execQuiet("""
        CREATE TABLE IF NOT EXISTS reader_ops (
            id TEXT PRIMARY KEY,
            item_id TEXT NOT NULL,
            ts REAL NOT NULL,
            kind TEXT NOT NULL,
            payload TEXT,
            source TEXT NOT NULL DEFAULT 'web'
        );
        """)
        execQuiet("CREATE INDEX IF NOT EXISTS idx_reader_ops_item_ts ON reader_ops(item_id, ts ASC);")
        // Append-only user evaluations (each submit = one history row).
        execQuiet("""
        CREATE TABLE IF NOT EXISTS user_evaluations (
            id TEXT PRIMARY KEY,
            item_id TEXT NOT NULL,
            content_hash TEXT,
            ts REAL NOT NULL,
            rating INTEGER,
            note TEXT,
            source TEXT NOT NULL DEFAULT 'web'
        );
        CREATE INDEX IF NOT EXISTS idx_eval_item_ts ON user_evaluations(item_id, ts DESC);
        """)
        execQuiet("""
        CREATE TABLE IF NOT EXISTS compose_ops (
            id TEXT PRIMARY KEY,
            item_id TEXT NOT NULL,
            ts REAL NOT NULL,
            title TEXT,
            body TEXT NOT NULL,
            ref_item_id TEXT,
            blob_keys TEXT,
            source TEXT NOT NULL DEFAULT 'web',
            parent_hash TEXT,
            content_hash TEXT
        );
        """)
        execQuiet("CREATE INDEX IF NOT EXISTS idx_compose_ops_item_ts ON compose_ops(item_id, ts ASC);")
        if !columnExists("compose_ops", "parent_hash") {
            execQuiet("ALTER TABLE compose_ops ADD COLUMN parent_hash TEXT;")
        }
        if !columnExists("compose_ops", "content_hash") {
            execQuiet("ALTER TABLE compose_ops ADD COLUMN content_hash TEXT;")
        }
        // Judgment: clip link ops (true source) + undirected projection. Capture payload unchanged.
        execQuiet("""
        CREATE TABLE IF NOT EXISTS clip_link_ops (
            id TEXT PRIMARY KEY,
            ts REAL NOT NULL,
            action TEXT NOT NULL,
            from_item_id TEXT NOT NULL,
            to_content_hash TEXT,
            to_item_id TEXT,
            to_is_note INTEGER NOT NULL DEFAULT 0,
            kind TEXT NOT NULL DEFAULT 'related',
            pair_key TEXT NOT NULL,
            source TEXT NOT NULL DEFAULT 'web'
        );
        """)
        execQuiet("CREATE INDEX IF NOT EXISTS idx_clip_link_ops_from_ts ON clip_link_ops(from_item_id, ts ASC);")
        execQuiet("CREATE INDEX IF NOT EXISTS idx_clip_link_ops_pair_ts ON clip_link_ops(pair_key, ts DESC);")
        execQuiet("""
        CREATE TABLE IF NOT EXISTS clip_links (
            pair_key TEXT PRIMARY KEY,
            from_item_id TEXT NOT NULL,
            to_content_hash TEXT,
            to_item_id TEXT,
            to_is_note INTEGER NOT NULL DEFAULT 0,
            kind TEXT NOT NULL DEFAULT 'related',
            last_op_id TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        """)
        execQuiet("CREATE INDEX IF NOT EXISTS idx_clip_links_from ON clip_links(from_item_id);")
        execQuiet("CREATE INDEX IF NOT EXISTS idx_clip_links_to_hash ON clip_links(to_content_hash) WHERE to_content_hash IS NOT NULL;")
        execQuiet("CREATE INDEX IF NOT EXISTS idx_clip_links_to_item ON clip_links(to_item_id) WHERE to_item_id IS NOT NULL;")
        // Agent notes API (P1): server-side tag projection over notes.
        // Lowercase tags; display case stays the web panel's business.
        execQuiet("""
        CREATE TABLE IF NOT EXISTS note_tags (
            item_id TEXT NOT NULL,
            tag TEXT NOT NULL,
            ts REAL NOT NULL,
            PRIMARY KEY (item_id, tag)
        );
        """)
        execQuiet("CREATE INDEX IF NOT EXISTS idx_note_tags_tag ON note_tags(tag, item_id);")
        if metaGet("note_tags_backfill") != "1" {
            backfillNoteTags()
            metaSet("note_tags_backfill", "1")
        }
        // Agent notes API (P2a): idempotency ledger. One row per accepted agent op;
        // replay of the same op id answers from here without writing again.
        execQuiet("""
        CREATE TABLE IF NOT EXISTS agent_note_ops (
            op_id TEXT PRIMARY KEY,
            item_id TEXT NOT NULL,
            content_hash TEXT,
            ts REAL NOT NULL
        );
        """)
        execQuiet("CREATE INDEX IF NOT EXISTS idx_agent_note_ops_item ON agent_note_ops(item_id, ts DESC);")
        execQuiet("""
        CREATE TABLE IF NOT EXISTS share_links (
            token TEXT PRIMARY KEY,
            item_id TEXT NOT NULL,
            kind TEXT NOT NULL,
            created_at REAL NOT NULL,
            revoked_at REAL,
            snapshot_title TEXT,
            snapshot_body TEXT,
            snapshot_type TEXT,
            archive_sha TEXT,
            blob_keys TEXT
        );
        """)
        execQuiet("CREATE INDEX IF NOT EXISTS idx_share_links_item ON share_links(item_id, revoked_at);")
        if !columnExists("clipboard_items", "link_count") {
            execQuiet("ALTER TABLE clipboard_items ADD COLUMN link_count INTEGER NOT NULL DEFAULT 0;")
        }
        // Operation cost. Only operations that time themselves carry it; NULL means
        // "not instrumented", never "0ms", so the ops drawer can say so honestly.
        if !columnExists("operation_logs", "dur_ms") {
            execQuiet("ALTER TABLE operation_logs ADD COLUMN dur_ms REAL;")
        }
        // The drawer aggregates by action over a time window; an index on ts alone
        // would scan the whole table for every per-action rollup.
        execQuiet("CREATE INDEX IF NOT EXISTS idx_oplogs_action_ts ON operation_logs(action, ts DESC);")
        // Ensure aux tables exist on upgraded DBs.
        execQuiet("""
        CREATE TABLE IF NOT EXISTS clipboard_events (
            id TEXT PRIMARY KEY,
            item_id TEXT NOT NULL,
            content_hash TEXT NOT NULL,
            event_ts REAL NOT NULL,
            type TEXT NOT NULL,
            source_app TEXT,
            kind TEXT NOT NULL DEFAULT 'capture',
            detail TEXT
        );
        CREATE TABLE IF NOT EXISTS operation_logs (
            id TEXT PRIMARY KEY,
            ts REAL NOT NULL,
            action TEXT NOT NULL,
            item_id TEXT,
            content_hash TEXT,
            detail TEXT,
            source TEXT NOT NULL DEFAULT 'system',
            dur_ms REAL
        );
        CREATE INDEX IF NOT EXISTS idx_events_hash_ts ON clipboard_events(content_hash, event_ts DESC);
        CREATE INDEX IF NOT EXISTS idx_events_item_ts ON clipboard_events(item_id, event_ts DESC);
        CREATE INDEX IF NOT EXISTS idx_events_ts ON clipboard_events(event_ts DESC);
        CREATE INDEX IF NOT EXISTS idx_oplogs_ts ON operation_logs(ts DESC);
        CREATE INDEX IF NOT EXISTS idx_deleted_at ON clipboard_items(deleted_at);
        """)
        // Bootstrap events for existing items that have no history yet (one seed event).
        execQuiet("""
        INSERT INTO clipboard_events (id, item_id, content_hash, event_ts, type, source_app, kind)
        SELECT lower(hex(randomblob(16))), c.id, c.content_hash, c.timestamp, c.type, c.source_app, 'seed'
        FROM clipboard_items c
        WHERE NOT EXISTS (SELECT 1 FROM clipboard_events e WHERE e.item_id = c.id)
        LIMIT 5000;
        """)
    }

    /// Pull image/pdf/rtf out of SQLite into `blobs/{hash}.bin` (content-addressed).
    @discardableResult
    private func migrateInlineBlobsToFiles(maxBatches: Int) -> Int {
        guard db != nil else { return 0 }
        var total = 0
        for _ in 0..<maxBatches {
            let n = migrateInlineBlobsBatch(limit: 8)
            total += n
            if n == 0 { break }
        }
        if total > 0 {
            print("[DatabaseManager] migrated \(total) inline BLOBs → \(blobsDir.path)")
        }
        return total
    }

    private func migrateInlineBlobsBatch(limit: Int) -> Int {
        guard let db = db else { return 0 }
        // Prefer images (dominant size); also peel pdf/rtf.
        let sql = """
        SELECT id, content_hash, image_data, rtf_data, pdf_data FROM clipboard_items
        WHERE (image_data IS NOT NULL AND length(image_data) > 0)
           OR (rtf_data IS NOT NULL AND length(rtf_data) > 0)
           OR (pdf_data IS NOT NULL AND length(pdf_data) > 0)
        LIMIT \(limit);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        var ids: [(String, String, Data?, Data?, Data?)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }),
                  let hash = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }) else { continue }
            var img: Data?
            var rtf: Data?
            var pdf: Data?
            if let p = sqlite3_column_blob(stmt, 2) {
                let n = Int(sqlite3_column_bytes(stmt, 2))
                if n > 0 { img = Data(bytes: p, count: n) }
            }
            if let p = sqlite3_column_blob(stmt, 3) {
                let n = Int(sqlite3_column_bytes(stmt, 3))
                if n > 0 { rtf = Data(bytes: p, count: n) }
            }
            if let p = sqlite3_column_blob(stmt, 4) {
                let n = Int(sqlite3_column_bytes(stmt, 4))
                if n > 0 { pdf = Data(bytes: p, count: n) }
            }
            ids.append((id, hash, img, rtf, pdf))
        }
        sqlite3_finalize(stmt)

        guard !ids.isEmpty else { return 0 }
        // Blob file writes are I/O; do them off dbQueue, then clear the columns back on it.
        backupQueue.async { [weak self] in
            guard let self = self else { return }
            for (_, hash, img, rtf, pdf) in ids {
                if let img = img { _ = self.writeBlobFile(hash: hash, data: img) }
                if let rtf = rtf { _ = self.writeBlobFile(hash: hash + ".rtf", data: rtf) }
                if let pdf = pdf { _ = self.writeBlobFile(hash: hash + ".pdf", data: pdf) }
            }
            self.dbQueue.async {
                guard let db = self.db else { return }
                let upd = "UPDATE clipboard_items SET image_data=NULL, rtf_data=NULL, pdf_data=NULL WHERE id=?;"
                var u: OpaquePointer?
                guard sqlite3_prepare_v2(db, upd, -1, &u, nil) == SQLITE_OK else { return }
                for (id, _, _, _, _) in ids {
                    sqlite3_reset(u)
                    sqlite3_clear_bindings(u)
                    self.bindText(u, 1, id)
                    _ = sqlite3_step(u)
                }
                sqlite3_finalize(u)
            }
        }
        return ids.count
    }

    /// Archive bodies live in CAS. Drop the duplicate TEXT so list scans stay narrow.
    @discardableResult
    private func peelArchiveHtmlOutOfRow() -> Int {
        guard db != nil else { return 0 }
        let sql = """
        UPDATE clipboard_items
        SET html_content = NULL, html_bytes = 0
        WHERE archive_html_sha IS NOT NULL
          AND html_content IS NOT NULL;
        """
        guard execQuiet(sql) else { return 0 }
        let n = Int(sqlite3_changes(db))
        if n > 0 {
            print("[DatabaseManager] peeled \(n) archive html_content rows → CAS pointer only")
        }
        return n
    }

    /// One-shot: pasteboard wrappers stored as type=html become plain text.
    /// Structural HTML stays. content_hash and timestamp stay. RTF is not selected.
    /// Idempotent if the process dies before the meta key is set.
    @discardableResult
    private func demoteDecorativeHtmlRows() -> Int {
        guard let db = db else { return 0 }
        let metaKey = "demote_decorative_html_v1"
        if metaGet(metaKey) == "1" { return 0 }

        let selectSQL = """
        SELECT id, text_content, html_content, ocr_text, source_app
        FROM clipboard_items
        WHERE type = 'html' AND html_content IS NOT NULL;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        var rows: [(id: String, text: String?, html: String, ocr: String?, source: String?)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            guard !id.isEmpty else { continue }
            let text = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let html = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let ocr = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            let source = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
            if ClipboardItem.htmlIsDecorative(html) {
                rows.append((id: id, text: text, html: html, ocr: ocr, source: source))
            }
        }
        sqlite3_finalize(stmt)

        guard execQuiet("BEGIN IMMEDIATE;") else { return 0 }
        let updateSQL = """
        UPDATE clipboard_items
        SET type = 'text',
            html_content = NULL,
            html_bytes = 0,
            text_content = ?
        WHERE id = ? AND type = 'html';
        """
        var update: OpaquePointer?
        guard sqlite3_prepare_v2(db, updateSQL, -1, &update, nil) == SQLITE_OK else {
            execQuiet("ROLLBACK;")
            return 0
        }
        defer { sqlite3_finalize(update) }

        var n = 0
        for row in rows {
            let hadText = row.text.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
            let kept = ClipboardItem.plainKeepingDecorativeHTML(row.html, companion: row.text)
            sqlite3_reset(update)
            sqlite3_clear_bindings(update)
            bindText(update, 1, kept)
            bindText(update, 2, row.id)
            guard sqlite3_step(update) == SQLITE_DONE else {
                execQuiet("ROLLBACK;")
                return 0
            }
            if sqlite3_changes(db) == 0 { continue }
            if !hadText, let kept,
               let th = ClipboardItem.semanticTextHash(plain: kept, html: nil) {
                setTextHash(id: row.id, hash: th)
            }
            upsertFTS(id: row.id, text: kept, ocr: row.ocr, source: row.source, html: nil)
            n += 1
        }
        metaSet(metaKey, "1")
        guard execQuiet("COMMIT;") else {
            execQuiet("ROLLBACK;")
            return 0
        }
        if n > 0 {
            print("[DatabaseManager] demoted decorative html rows=\(n)")
            _ = appendOperationLogSync(
                action: "demote_decorative_html",
                itemId: nil,
                contentHash: nil,
                detail: "rows=\(n)",
                source: "migrate"
            )
        }
        return n
    }

    /// List content hashes that still have a local blob file (for backup CAS sync).
    func listLocalBlobHashes() -> [String] {
        guard let files = try? fm.contentsOfDirectory(at: blobsDir, includingPropertiesForKeys: nil) else {
            return []
        }
        return files.compactMap { url -> String? in
            let name = url.lastPathComponent
            guard name.hasSuffix(".bin") else { return nil }
            return String(name.dropLast(4))
        }
    }

    private func columnExists(_ table: String, _ column: String) -> Bool {
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        let sql = "PRAGMA table_info(\(table));"
        defer { if stmt != nil { sqlite3_finalize(stmt) } }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }), name == column {
                return true
            }
        }
        return false
    }

    private func metaGet(_ key: String, on handle: OpaquePointer? = nil) -> String? {
        guard let db = handle ?? db else { return nil }
        var stmt: OpaquePointer?
        defer { if stmt != nil { sqlite3_finalize(stmt) } }
        guard sqlite3_prepare_v2(db, "SELECT value FROM keepsake_meta WHERE key = ?;", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private func metaDelete(_ key: String) {
        guard let db = db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM keepsake_meta WHERE key = ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, key)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    private func metaSet(_ key: String, _ value: String) {
        guard let db = db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "INSERT INTO keepsake_meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;",
            -1, &stmt, nil
        ) == SQLITE_OK {
            bindText(stmt, 1, key)
            bindText(stmt, 2, value)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    // MARK: - FTS (trigram when available → substring / fuzzy)

    private func probeTrigramSupport() -> Bool {
        guard let db = db else { return false }
        // Temp virtual table; drop immediately.
        var err: UnsafeMutablePointer<CChar>?
        let create = "CREATE VIRTUAL TABLE IF NOT EXISTS _keepsake_trigram_probe USING fts5(x, tokenize='trigram');"
        let rc = sqlite3_exec(db, create, nil, nil, &err)
        if let err { sqlite3_free(err) }
        sqlite3_exec(db, "DROP TABLE IF EXISTS _keepsake_trigram_probe;", nil, nil, nil)
        return rc == SQLITE_OK
    }

    private func bootstrapFTSIfNeeded() {
        guard db != nil else { return }

        let wantTrigram = probeTrigramSupport()
        let target = wantTrigram ? "trigram" : "unicode61"
        let stored = metaGet("fts_tokenizer")
        let storedSchema = metaGet("fts_schema")
        let ftsExists = tableExists("clipboard_fts")
        if metaGet("judgment_backfill") != "1" {
            backfillJudgmentText()
            metaSet("judgment_backfill", "1")
        }

        let needRebuild = !ftsExists || stored != target || storedSchema != Self.ftsSchemaVersion
        if needRebuild {
            if ftsExists {
                execQuiet("DROP TABLE IF EXISTS clipboard_fts;")
                print("[DatabaseManager] Rebuilding FTS tokenizer=\(target) schema=\(Self.ftsSchemaVersion)")
            }
            let tokClause = target == "trigram"
                ? "tokenize = 'trigram'"
                : "tokenize = 'unicode61 remove_diacritics 2'"
            let ftsSQL = """
            CREATE VIRTUAL TABLE clipboard_fts USING fts5(
                id UNINDEXED,
                text_content,
                ocr_text,
                source_app,
                html_content,
                judgment_text,
                \(tokClause)
            );
            """
            if execQuiet(ftsSQL) {
                metaSet("fts_tokenizer", target)
                metaSet("fts_schema", Self.ftsSchemaVersion)
                ftsTokenizer = target
                backfillFTS()
            }
        } else {
            ftsTokenizer = target
            // Backfill if empty but base has rows
            let ftsCount = scalarInt64("SELECT COUNT(*) FROM clipboard_fts;") ?? 0
            let baseCount = scalarInt64("SELECT COUNT(*) FROM clipboard_items;") ?? 0
            if ftsCount == 0 && baseCount > 0 {
                backfillFTS()
            }
            // Not only on rebuild: a DB built before `repairArchiveFTS` existed (or
            // one whose FTS was rebuilt by an older binary) still has archived pages
            // with an empty html column, so they are unsearchable until re-indexed.
            // Cheap and idempotent — the query only matches rows that need healing.
            repairArchiveFTS()
        }
    }

    private func tableExists(_ name: String) -> Bool {
        let n = name.replacingOccurrences(of: "'", with: "''")
        return (scalarInt64("SELECT COUNT(*) FROM sqlite_master WHERE type IN ('table','view') AND name='\(n)';") ?? 0) > 0
    }

    private func backfillFTS() {
        let backfill = """
        INSERT INTO clipboard_fts(id, text_content, ocr_text, source_app, html_content, judgment_text)
        SELECT id,
               IFNULL(text_content,''),
               IFNULL(ocr_text,''),
               IFNULL(source_app,''),
               IFNULL(html_content,''),
               IFNULL(judgment_text,'')
        FROM clipboard_items;
        """
        if execQuiet(backfill) {
            let n = scalarInt64("SELECT COUNT(*) FROM clipboard_fts;") ?? 0
            print("[DatabaseManager] FTS5 backfill: \(n) rows tokenizer=\(ftsTokenizer)")
        }
        repairArchiveFTS()
    }

    /// Restore archived-page bodies into FTS after a table rebuild.
    ///
    /// `applyWebArchive` keeps archive HTML in CAS and only a pointer
    /// (`archive_html_sha`) in the row — `clipboard_items.html_content` is NULL.
    /// A plain `backfillFTS` therefore rebuilds an archive row with an *empty*
    /// html column, silently dropping the article body from search until it is
    /// re-archived. Re-read the blob for any archived row whose FTS html is
    /// missing, so the index is self-healing rather than quietly lossy.
    ///
    /// Idempotent and cheap: only rows with a non-empty `archive_html_sha` and a
    /// too-short indexed body are touched (single digits in practice).
    @discardableResult
    func repairArchiveFTS() -> Int {
        guard let db = db else { return 0 }
        var stmt: OpaquePointer?
        let sql = """
        SELECT c.id, c.archive_html_sha, c.text_content, c.ocr_text, c.source_app, c.url
        FROM clipboard_items c
        LEFT JOIN clipboard_fts f ON f.id = c.id
        WHERE c.deleted_at IS NULL
          AND c.archive_html_sha IS NOT NULL
          AND TRIM(c.archive_html_sha) != ''
          AND IFNULL(length(f.html_content), 0) <= 200;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        var pending: [(id: String, sha: String, text: String?, ocr: String?, source: String?, url: String?)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }),
                  let sha = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }) else { continue }
            pending.append((
                id: id,
                sha: sha,
                text: sqlite3_column_text(stmt, 2).map { String(cString: $0) },
                ocr: sqlite3_column_text(stmt, 3).map { String(cString: $0) },
                source: sqlite3_column_text(stmt, 4).map { String(cString: $0) },
                url: sqlite3_column_text(stmt, 5).map { String(cString: $0) }
            ))
        }
        sqlite3_finalize(stmt)
        guard !pending.isEmpty else { return 0 }

        var healed = 0
        for row in pending {
            guard let data = readBlobFile(hash: row.sha),
                  let html = String(data: data, encoding: .utf8),
                  html.count > 40 else { continue }
            // Mirror `applyWebArchive`: title (the URL row's text) and the source
            // URL front the body so a title-only search still lands on the page.
            let title = (row.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let url = (row.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var head = title
            if !url.isEmpty && url != title { head = head.isEmpty ? url : head + "\n" + url }
            upsertFTS(id: row.id, text: head, ocr: row.ocr, source: row.source, html: html)
            healed += 1
        }
        if healed > 0 {
            print("[DatabaseManager] FTS5 archive repair: \(healed) rows re-indexed from CAS")
        }
        return healed
    }

    private func runAnalyze() { execQuiet("ANALYZE;") }
    private func runOptimize() { execQuiet("PRAGMA optimize;") }

    private func startMaintenanceTimer() {
        let timer = DispatchSource.makeTimerSource(queue: dbQueue.raw)
        timer.schedule(
            deadline: .now() + Self.maintenanceIntervalSeconds,
            repeating: Self.maintenanceIntervalSeconds
        )
        timer.setEventHandler { [weak self] in
            self?.runMaintenanceTick(forceOptimize: false)
        }
        timer.resume()
        maintenanceTimer = timer
    }

    /// Periodic work: batched latest-alive collapse + FTS orphan prune + optional optimize.
    /// Never deletes the whole table in one shot (sqlite-runtime-tricks §3).
    private func runMaintenanceTick(forceOptimize: Bool) {
        guard db != nil else { return }
        maintenanceTicks += 1
        let tickStart = Date().timeIntervalSince1970

        // Fast, bounded steps only — keep the contiguous dbQueue block short so user writes
        // interleave instead of waiting behind a multi-second maintenance run.
        let removed = drainDuplicates(maxBatches: 2)
        if removed > 0 {
            print("[DatabaseManager] maintenance: dedupe_removed=\(removed)")
        }

        let purged = purgeExpiredTrash(limit: Self.deleteBatchSize)
        if purged > 0 {
            print("[DatabaseManager] maintenance: trash_purged=\(purged)")
        }
        let pruned = pruneOperationLogs(maxAgeDays: 90, limit: 500)

        // Passive WAL checkpoint every tick (cheap; never blocks writers).
        execQuiet("PRAGMA wal_checkpoint(PASSIVE);")
        _ = migrateInlineBlobsBatch(limit: 2)

        // Heavier row-scan / vacuum work is a separate queue block so a write can run between.
        dbQueue.async { [weak self] in
            guard let self, self.db != nil else { return }
            _ = self.peelArchiveHtmlOutOfRow()
            let autoVac = self.scalarInt64("PRAGMA auto_vacuum;") ?? 0
            if autoVac == 2 {
                _ = self.execQuiet("PRAGMA incremental_vacuum(32);")
            }
            let ms = (Date().timeIntervalSince1970 - tickStart) * 1000
            if ms >= 200 {
                UiMetrics.shared.emit("db_maint", durMs: ms, ok: true,
                                      payload: ["kind": "tick", "n": removed + purged + pruned])
            }
        }

        if forceOptimize || maintenanceTicks % Self.optimizeEveryNMaintenances == 0 {
            // FTS/ANALYZE are the most expensive maintenance steps — own block, own metric.
            dbQueue.async { [weak self] in
                guard let self, self.db != nil else { return }
                let o0 = Date().timeIntervalSince1970
                self.runOptimize()
                self.execQuiet("INSERT INTO clipboard_fts(clipboard_fts) VALUES('optimize');")
                self.runAnalyze()
                let ms = (Date().timeIntervalSince1970 - o0) * 1000
                if ms >= 200 {
                    UiMetrics.shared.emit("db_maint", durMs: ms, ok: true, payload: ["kind": "optimize"])
                }
            }
        }
    }

    /// Run up to `maxBatches` short DELETE batches until no more stale dups.
    @discardableResult
    private func drainDuplicates(maxBatches: Int) -> Int {
        var total = 0
        for _ in 0..<maxBatches {
            let n = dedupeStaleBatch(limit: Self.dedupeBatchSize)
            total += n
            if n == 0 { break }
            // FTS orphans for this batch
            _ = pruneOrphanFTS(limit: Self.dedupeBatchSize)
        }
        if total > 0 {
            print("[DatabaseManager] drainDuplicates total=\(total)")
        }
        return total
    }

    /// Collapse duplicates only inside today's capture bucket. Older days are immutable.
    ///
    /// Hard deletes are auditable: every removal writes `dedupe_delete` into
    /// `operation_logs`. Candidates exclude notes and anything carrying compose history,
    /// and excluded rows never serve as the keeper either — a capture that merely looks
    /// like a duplicate must not be able to take a note down. Trash rows are left to the
    /// TTL purge, which logs too.
    @discardableResult
    private func dedupeStaleBatch(limit: Int) -> Int {
        guard let db = db, limit > 0 else { return 0 }
        let day = WallClockPolicy.captureDayInterval(containing: Date(), zone: ClipTimeFormat.displayTimeZone)
        // Never select an older day's row as a loser or a keeper.
        let selectSQL = """
        SELECT c.id, c.content_hash
        FROM clipboard_items c
        WHERE c.timestamp >= ? AND c.timestamp < ?
          AND c.pinned_at IS NULL
          AND c.archive_html_sha IS NULL
          AND c.reader_state IS NULL
          AND c.deleted_at IS NULL
          AND c.type != 'note'
          AND NOT EXISTS (SELECT 1 FROM compose_ops o WHERE o.item_id = c.id)
          AND NOT EXISTS (SELECT 1 FROM reader_ops r WHERE r.item_id = c.id)
          AND NOT EXISTS (SELECT 1 FROM clip_links L
                          WHERE L.from_item_id = c.id OR L.to_item_id = c.id)
          AND NOT EXISTS (SELECT 1 FROM clip_link_ops O
                          WHERE O.from_item_id = c.id OR O.to_item_id = c.id)
          AND EXISTS (
            SELECT 1 FROM clipboard_items k
            WHERE k.id != c.id
              AND k.timestamp >= ? AND k.timestamp < ?
              AND k.deleted_at IS NULL
              AND k.type != 'note'
              AND NOT EXISTS (SELECT 1 FROM compose_ops o WHERE o.item_id = k.id)
              AND (
                k.content_hash = c.content_hash
                OR (
                    c.text_hash IS NOT NULL AND k.text_hash IS NOT NULL
                    AND k.text_hash = c.text_hash
                )
              )
              AND (
                k.pinned_at IS NOT NULL
                OR k.archive_html_sha IS NOT NULL
                OR k.reader_state IS NOT NULL
                OR EXISTS (SELECT 1 FROM reader_ops r WHERE r.item_id = k.id)
                OR k.timestamp > c.timestamp
                OR (k.timestamp = c.timestamp AND k.id > c.id)
              )
          )
        LIMIT \(limit);
        """
        var victims: [(String, String)] = []
        var sel: OpaquePointer?
        guard sqlite3_prepare_v2(db, selectSQL, -1, &sel, nil) == SQLITE_OK else { return 0 }
        sqlite3_bind_double(sel, 1, day.start.timeIntervalSince1970)
        sqlite3_bind_double(sel, 2, day.end.timeIntervalSince1970)
        sqlite3_bind_double(sel, 3, day.start.timeIntervalSince1970)
        sqlite3_bind_double(sel, 4, day.end.timeIntervalSince1970)
        while sqlite3_step(sel) == SQLITE_ROW {
            if let id = sqlite3_column_text(sel, 0).map({ String(cString: $0) }),
               let hash = sqlite3_column_text(sel, 1).map({ String(cString: $0) }) {
                victims.append((id, hash))
            }
        }
        sqlite3_finalize(sel)
        guard !victims.isEmpty else { return 0 }

        var removed = 0
        for (id, hash) in victims {
            var del: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM clipboard_items WHERE id = ?;", -1, &del, nil) == SQLITE_OK {
                bindText(del, 1, id)
                if sqlite3_step(del) == SQLITE_DONE {
                    removed += 1
                    deleteFTS(id: id)
                    gcBlobIfUnreferenced(hash: hash)
                    appendOperationLogSync(
                        action: "dedupe_delete",
                        itemId: id,
                        contentHash: hash,
                        detail: "duplicate_of_live_capture",
                        source: "maintenance"
                    )
                }
            }
            sqlite3_finalize(del)
        }
        return removed
    }

    @discardableResult
    private func pruneOrphanFTS(limit: Int) -> Int {
        guard let db = db, limit > 0 else { return 0 }
        let sql = """
        DELETE FROM clipboard_fts WHERE id IN (
            SELECT f.id FROM clipboard_fts f
            WHERE NOT EXISTS (SELECT 1 FROM clipboard_items c WHERE c.id = f.id)
            LIMIT \(limit)
        );
        """
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            if let err { sqlite3_free(err) }
            return 0
        }
        return Int(sqlite3_changes(db))
    }

    // MARK: - Helpers

    private func touchHtmlBytes(id: String) {
        guard let db = db else { return }
        var stmt: OpaquePointer?
        let sql = """
        UPDATE clipboard_items
        SET html_bytes = CASE WHEN html_content IS NULL THEN 0 ELSE length(html_content) END
        WHERE id = ?;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, id)
        _ = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    private func execQuiet(_ sql: String, on handle: OpaquePointer? = nil) -> Bool {
        guard let db = handle ?? db else { return false }
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "rc=\(rc)"
            if let err { sqlite3_free(err) }
            print("[DatabaseManager] SQL error: \(msg) | \(sql.prefix(140))")
            return false
        }
        return true
    }

    private func scalarInt64(_ sql: String) -> Int64? {
        guard let db = db else { return nil }
        var stmt: OpaquePointer?
        defer { if stmt != nil { sqlite3_finalize(stmt) } }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }

    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value = value {
            sqlite3_bind_text(stmt, idx, (value as NSString).utf8String, -1, Self.SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func findIdByContentHash(_ hash: String, captureDate: Date? = nil) -> String? {
        findIdByHash(hash, column: "content_hash", captureDate: captureDate)
    }

    private func findIdByTextHash(_ hash: String, captureDate: Date? = nil) -> String? {
        findIdByHash(hash, column: "text_hash", captureDate: captureDate)
    }

    /// Capture dedupe is per day; hash locators for links/archives may still search all days.
    private func findIdByHash(_ hash: String, column: String, captureDate: Date?) -> String? {
        guard let db = db else { return nil }
        var stmt: OpaquePointer?
        defer { if stmt != nil { sqlite3_finalize(stmt) } }
        let dayFilter = captureDate == nil ? "" : """
         AND timestamp >= ? AND timestamp < ? AND type != 'note'
         AND NOT EXISTS (SELECT 1 FROM compose_ops o WHERE o.item_id = clipboard_items.id)
        """
        let sql = """
        SELECT id FROM clipboard_items
        WHERE \(column) = ?\(dayFilter)
        ORDER BY CASE WHEN deleted_at IS NULL THEN 0 ELSE 1 END, timestamp DESC, id DESC LIMIT 1;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        bindText(stmt, 1, hash)
        if let captureDate {
            let day = WallClockPolicy.captureDayInterval(containing: captureDate, zone: ClipTimeFormat.displayTimeZone)
            sqlite3_bind_double(stmt, 2, day.start.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 3, day.end.timeIntervalSince1970)
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private func persistTextHash(id: String, item: ClipboardItem) {
        guard let th = ClipboardItem.semanticTextHash(plain: item.textContent, html: item.htmlContent) else { return }
        setTextHash(id: id, hash: th)
    }

    private func setTextHash(id: String, hash: String) {
        guard let db = db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE clipboard_items SET text_hash = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, hash)
            bindText(stmt, 2, id)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    @discardableResult
    private func backfillTextHashes(limit: Int) -> Int {
        guard let db = db, limit > 0 else { return 0 }
        let sql = """
        SELECT id, text_content, html_content FROM clipboard_items
        WHERE text_hash IS NULL AND type IN ('text','html','rtf')
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var rows: [(String, String?, String?)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let t = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let h = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            if !id.isEmpty { rows.append((id, t, h)) }
        }
        sqlite3_finalize(stmt)
        var n = 0
        for (id, t, h) in rows {
            guard let th = ClipboardItem.semanticTextHash(plain: t, html: h) else { continue }
            setTextHash(id: id, hash: th)
            n += 1
        }
        if n > 0 {
            print("[DatabaseManager] backfill text_hash rows=\(n)")
        }
        return n
    }

    private func upsertFTS(id: String, text: String?, ocr: String?, source: String?, html: String?) {
        var del: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM clipboard_fts WHERE id = ?;", -1, &del, nil) == SQLITE_OK {
            bindText(del, 1, id)
            _ = sqlite3_step(del)
        }
        sqlite3_finalize(del)

        let judgment = fetchJudgmentTextColumn(id) ?? ""
        let sql = """
        INSERT INTO clipboard_fts(id, text_content, ocr_text, source_app, html_content, judgment_text)
        VALUES (?, ?, ?, ?, ?, ?);
        """
        var ins: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &ins, nil) == SQLITE_OK {
            bindText(ins, 1, id)
            bindText(ins, 2, text ?? "")
            bindText(ins, 3, ocr ?? "")
            bindText(ins, 4, source ?? "")
            bindText(ins, 5, html ?? "")
            bindText(ins, 6, judgment)
            _ = sqlite3_step(ins)
        }
        sqlite3_finalize(ins)
    }

    private func fetchJudgmentTextColumn(_ id: String) -> String? {
        guard let db = db else { return nil }
        var stmt: OpaquePointer?
        defer { if stmt != nil { sqlite3_finalize(stmt) } }
        guard sqlite3_prepare_v2(db, "SELECT judgment_text FROM clipboard_items WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    @discardableResult
    private func refreshJudgmentTextLocked(_ id: String) -> String {
        let text = assembleJudgmentTextLocked(id)
        guard let db = db else { return text }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE clipboard_items SET judgment_text = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, text.isEmpty ? nil : text)
            bindText(stmt, 2, id)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        return text
    }

    private func assembleJudgmentTextLocked(_ id: String) -> String {
        guard let db = db else { return "" }
        var parts: [String] = []
        var noteStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT user_note FROM clipboard_items WHERE id = ?;", -1, &noteStmt, nil) == SQLITE_OK {
            bindText(noteStmt, 1, id)
            if sqlite3_step(noteStmt) == SQLITE_ROW,
               let note = sqlite3_column_text(noteStmt, 0).map({ String(cString: $0) }) {
                parts.append(note)
            }
        }
        sqlite3_finalize(noteStmt)
        var evalStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT note FROM user_evaluations WHERE item_id = ? AND note IS NOT NULL AND length(note) > 0 ORDER BY ts ASC;",
            -1, &evalStmt, nil
        ) == SQLITE_OK {
            bindText(evalStmt, 1, id)
            while sqlite3_step(evalStmt) == SQLITE_ROW {
                if let note = sqlite3_column_text(evalStmt, 0).map({ String(cString: $0) }) {
                    parts.append(note)
                }
            }
        }
        sqlite3_finalize(evalStmt)
        var state: [String: Any] = [:]
        var opStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT kind, payload, ts FROM reader_ops WHERE item_id = ? ORDER BY ts ASC;",
            -1, &opStmt, nil
        ) == SQLITE_OK {
            bindText(opStmt, 1, id)
            while sqlite3_step(opStmt) == SQLITE_ROW {
                let kind = sqlite3_column_text(opStmt, 0).map { String(cString: $0) } ?? ""
                let ts = sqlite3_column_double(opStmt, 2)
                var payload: [String: Any] = [:]
                if let raw = sqlite3_column_text(opStmt, 1).map({ String(cString: $0) }),
                   let data = raw.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    payload = obj
                }
                applyReaderOp(&state, kind: kind, payload: payload, ts: ts)
            }
        }
        sqlite3_finalize(opStmt)
        if let highlights = state["highlights"] as? [[String: Any]] {
            for h in highlights {
                for key in ["comment", "quote", "text"] {
                    if let s = h[key] as? String { parts.append(s) }
                }
            }
        }
        var seen = Set<String>()
        var out: [String] = []
        var bytes = 0
        for raw in parts {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || seen.contains(t) { continue }
            seen.insert(t)
            let add = t.utf8.count + (out.isEmpty ? 0 : 1)
            if bytes + add > 32_000 { break }
            out.append(t)
            bytes += add
        }
        return out.joined(separator: "\n")
    }

    private func backfillJudgmentText() {
        guard let db = db else { return }
        var ids: [String] = []
        let sql = """
        SELECT id FROM clipboard_items
        WHERE IFNULL(user_note,'') != ''
           OR (reader_state IS NOT NULL AND length(reader_state) > 2)
           OR EXISTS (SELECT 1 FROM user_evaluations e WHERE e.item_id = clipboard_items.id AND e.note IS NOT NULL AND length(e.note) > 0)
           OR EXISTS (SELECT 1 FROM reader_ops r WHERE r.item_id = clipboard_items.id AND r.kind IN ('comment','highlight_add','highlight_update'))
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let id = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) {
                    ids.append(id)
                }
            }
        }
        sqlite3_finalize(stmt)
        for id in ids { _ = refreshJudgmentTextLocked(id) }
        if !ids.isEmpty {
            print("[DatabaseManager] judgment_text backfill n=\(ids.count)")
        }
    }

    private func reindexFTSRowLocked(_ id: String) {
        guard let db = db else { return }
        var t: String?
        var o: String?
        var s: String?
        var h: String?
        var q: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT text_content, ocr_text, source_app, html_content FROM clipboard_items WHERE id = ?;",
            -1, &q, nil
        ) == SQLITE_OK {
            bindText(q, 1, id)
            if sqlite3_step(q) == SQLITE_ROW {
                t = sqlite3_column_text(q, 0).map { String(cString: $0) }
                o = sqlite3_column_text(q, 1).map { String(cString: $0) }
                s = sqlite3_column_text(q, 2).map { String(cString: $0) }
                h = sqlite3_column_text(q, 3).map { String(cString: $0) }
            }
        }
        sqlite3_finalize(q)
        upsertFTS(id: id, text: t, ocr: o, source: s, html: h)
    }

    private func deleteFTS(id: String) {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM clipboard_fts WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, id)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    /// FTS5 MATCH string. Trigram: substring-friendly phrase. unicode61: prefix tokens.
    private func ftsMatchQuery(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if ftsTokenizer == "trigram" {
            // Trigram needs ≥3 chars. Multi-word: AND of substrings so
            // "ssh localhost" hits `ssh -R 3001:localhost:22` (and RTF/HTML bodies).
            let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let terms = parts.filter { $0.count >= 3 }
            if terms.count >= 2 {
                return terms.map { t -> String in
                    let e = t.replacingOccurrences(of: "\"", with: "\"\"")
                    return "\"\(e)\""
                }.joined(separator: " AND ")
            }
            guard trimmed.count >= 3 else { return nil }
            let escaped = trimmed.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }

        let cleaned = trimmed.unicodeScalars.map { s -> Character in
            if CharacterSet.alphanumerics.contains(s) || s == "_" || s == "-" || s.value > 0x7F {
                return Character(s)
            }
            return " "
        }
        let tokens = String(cleaned)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty && $0.count <= 64 }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { tok -> String in
            let isAscii = tok.unicodeScalars.allSatisfy { $0.isASCII }
            if isAscii { return "\(tok)*" }
            return "\"\(tok.replacingOccurrences(of: "\"", with: ""))\""
        }.joined(separator: " ")
    }

    // MARK: - CRUD (latest-alive)

    /// Outcome of a local capture write (for multi-device op-log).
    enum ItemSaveResult: Equatable {
        case failed
        case inserted
        case bumped(existingId: UUID)
    }

    /// Insert a new daily capture, or bump the same content within its capture day.
    func saveItem(_ item: ClipboardItem, completion: ((Bool) -> Void)? = nil) {
        saveItemDetailed(item) { result in
            completion?(result != .failed)
        }
    }

    /// Persist an item's CAS blobs (file I/O) before it reaches the DB writer queue.
    func persistItemBlobs(_ item: ClipboardItem) {
        if let img = item.imageData, !img.isEmpty { _ = writeBlobFile(hash: item.contentHash, data: img) }
        if let rtf = item.rtfData, !rtf.isEmpty { _ = writeBlobFile(hash: item.contentHash + ".rtf", data: rtf) }
        if let pdf = item.pdfData, !pdf.isEmpty { _ = writeBlobFile(hash: item.contentHash + ".pdf", data: pdf) }
    }

    func saveItemDetailed(_ item: ClipboardItem, completion: ((ItemSaveResult) -> Void)? = nil) {
        // Unknown formats are kept as a typed envelope in CAS and shipped with the op.
        // Never create an apparently valid card if its only payload could not be saved.
        if item.type == .other {
            guard let data = item.rawData, !data.isEmpty, let type = item.rawType, !type.isEmpty,
                  let encoded = try? JSONEncoder().encode(RawClipboardPayload(type: type, data: data)),
                  writeBlobFile(hash: item.contentHash + ".raw", data: encoded) else {
                DispatchQueue.main.async { completion?(.failed) }
                return
            }
        }
        // File I/O first, off dbQueue, so the writer only does SQLite work.
        persistItemBlobs(item)
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else {
                DispatchQueue.main.async { completion?(.failed) }
                return
            }
            let t0 = Date().timeIntervalSince1970

            var existingId = self.findIdByContentHash(item.contentHash, captureDate: item.timestamp)
            if existingId == nil,
               ClipboardItem.textLikeTypes.contains(item.type),
               let th = ClipboardItem.semanticTextHash(plain: item.textContent, html: item.htmlContent) {
                existingId = self.findIdByTextHash(th, captureDate: item.timestamp)
            }
            if let existingId = existingId {
                let ok = self.bumpLatestAlive(id: existingId, item: item)
                let uuid = UUID(uuidString: existingId)
                DispatchQueue.main.async {
                    if ok, let uuid {
                        completion?(.bumped(existingId: uuid))
                    } else {
                        completion?(ok ? .inserted : .failed)
                    }
                }
                return
            }

            let ok = self.insertNewItem(item, db: db)
            let ms = (Date().timeIntervalSince1970 - t0) * 1000
            if ms >= 100 {
                UiMetrics.shared.emit("db_write", durMs: ms, ok: true, payload: ["kind": "capture"])
            }
            DispatchQueue.main.async { completion?(ok ? .inserted : .failed) }
        }
    }

    // MARK: - Multi-device sync helpers


    func metaValue(forKey key: String, completion: @escaping (String?) -> Void) {
        dbQueue.async { [weak self] in
            let v = self?.metaGet(key)
            DispatchQueue.main.async { completion(v) }
        }
    }

    func setMetaValue(_ key: String, _ value: String, completion: (() -> Void)? = nil) {
        dbQueue.async { [weak self] in
            self?.metaSet(key, value)
            DispatchQueue.main.async { completion?() }
        }
    }

    /// Synchronous meta access — **must** be called on `dbQueue` only (sync service workers).
    func metaGetSync(_ key: String) -> String? { metaGet(key) }
    func metaSetSync(_ key: String, _ value: String) { metaSet(key, value) }

    /// Run work on the database serial queue (sync apply / bootstrap).
    func performSyncWork(_ body: @escaping () -> Void) {
        dbQueue.async(execute: body)
    }

    /// Blob keys present locally for a content hash (image / rtf / pdf suffixes).
    func existingBlobKeys(for contentHash: String) -> [String] {
        var keys: [String] = []
        let candidates = [contentHash, contentHash + ".rtf", contentHash + ".pdf", contentHash + ".raw"]
        for k in candidates {
            if fm.fileExists(atPath: blobFileURL(hash: k).path) {
                keys.append(k)
            }
        }
        return keys
    }

    /// Keyset export of metadata rows (no BLOBs) for one-shot sync bootstrap.
    func exportItemsForSync(
        limit: Int,
        cursor: ClipCursor?,
        completion: @escaping (_ items: [ClipboardItem], _ next: ClipCursor?) -> Void
    ) {
        fetchPage(limit: limit, cursor: cursor, query: nil, completion: { page in
            completion(page.items, page.nextCursor)
        })
    }

    /// Apply remote capture in its civil-day bucket; OCR follows the original row id.
    /// `bumpTimestamp` only for kind=touch (peer recopied). OCR/replica upsert must not move the wall.
    @discardableResult
    func applySyncUpsertLocked(
        id: UUID,
        timestamp: Date,
        typeRaw: String,
        contentHash: String,
        textContent: String?,
        htmlContent: String?,
        ocrText: String?,
        sourceApp: String?,
        urlString: String?,
        fileURLPaths: [String]?,
        copyCount: Int,
        bumpTimestamp: Bool
    ) -> Bool {
        guard let db = db else { return false }
        // A peer can still send a span/meta wrapper as type=html. Demote before
        // COALESCE, or refreshRemoteFields would put the wrapper back.
        var typeRaw = typeRaw
        var textContent = textContent
        var htmlContent = htmlContent
        if typeRaw == "html", let html = htmlContent, ClipboardItem.htmlIsDecorative(html) {
            typeRaw = "text"
            textContent = ClipboardItem.plainKeepingDecorativeHTML(html, companion: textContent)
            htmlContent = nil
        }
        // Preserve row identity for derived upserts. Legacy peers may still touch an old
        // id on a new day; fork that capture deterministically instead of rewriting history.
        var id = id
        var copyCount = copyCount
        if let oldTs = captureTimestampLocked(id: id.uuidString) {
            if !bumpTimestamp || WallClockPolicy.isSameCaptureDay(oldTs, as: timestamp, zone: ClipTimeFormat.displayTimeZone) {
                return refreshRemoteFields(
                    id: id.uuidString, timestamp: timestamp, sourceApp: sourceApp,
                    ocrText: ocrText, textContent: textContent, htmlContent: htmlContent,
                    copyCount: copyCount, bumpTimestamp: bumpTimestamp
                )
            }
            let day = WallClockPolicy.captureDayInterval(containing: timestamp, zone: ClipTimeFormat.displayTimeZone)
            let digest = SHA256.hash(data: Data("daily-capture:\(id.uuidString):\(day.start.timeIntervalSince1970)".utf8))
            let bytes = Array(digest.prefix(16))
            id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                             bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
            copyCount = 1
        }
        let idStr = id.uuidString
        let type = ClipboardType(rawValue: typeRaw) ?? .other

        // Only same-day captures can coalesce across hosts.
        var existing = findIdByContentHash(contentHash, captureDate: timestamp)
        if existing == nil, ClipboardItem.textLikeTypes.contains(type),
           let th = ClipboardItem.semanticTextHash(plain: textContent, html: htmlContent) {
            existing = findIdByTextHash(th, captureDate: timestamp)
        }
        if let existing = existing {
            if existing == idStr {
                return refreshRemoteFields(
                    id: idStr,
                    timestamp: timestamp,
                    sourceApp: sourceApp,
                    ocrText: ocrText,
                    textContent: textContent,
                    htmlContent: htmlContent,
                    copyCount: copyCount,
                    bumpTimestamp: bumpTimestamp
                )
            }
            // Different id, same daily body: merge counters idempotently across hosts.
            return refreshRemoteFields(
                id: existing,
                timestamp: timestamp,
                sourceApp: sourceApp,
                ocrText: ocrText,
                textContent: textContent,
                htmlContent: htmlContent,
                copyCount: copyCount,
                bumpTimestamp: bumpTimestamp
            )
        }

        // Row with this id already? (re-delivery)
        if rowExists(id: idStr) {
            return refreshRemoteFields(
                id: idStr,
                timestamp: timestamp,
                sourceApp: sourceApp,
                ocrText: ocrText,
                textContent: textContent,
                htmlContent: htmlContent,
                copyCount: copyCount,
                bumpTimestamp: bumpTimestamp
            )
        }

        let urls = fileURLPaths?.compactMap { URL(fileURLWithPath: $0) }
        let url = urlString.flatMap { URL(string: $0) }
        let item = ClipboardItem(
            id: id,
            timestamp: timestamp,
            type: type,
            contentHash: contentHash,
            textContent: textContent,
            fileURLs: urls,
            url: url,
            htmlContent: htmlContent,
            ocrText: ocrText,
            sourceApp: sourceApp,
            firstSeenAt: Date()
        )
        guard insertNewItem(item, db: db) else { return false }
        if copyCount > 1 {
            _ = setCopyCount(id: idStr, count: copyCount)
        }
        return true
    }

    @discardableResult
    /// Sync tombstone：capture 行硬删（去重/折叠契约）；**note 行软删**（回收箱可撤销）
    /// —— note 是创作内容，硬消失违反「记忆不可丢」，且曾让 agent 侧删除后
    /// 用户墙留幽灵卡（2026-11-18）。两种都广播 ClipVaultItemRemoved 给 SSE。
    func applySyncTombstoneLocked(id: UUID, source: String = "sync") -> Bool {
        guard let db = db else { return false }
        let idStr = id.uuidString
        var hash: String?
        var typeRaw: String?
        var hStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT content_hash, type FROM clipboard_items WHERE id = ?;", -1, &hStmt, nil) == SQLITE_OK {
            bindText(hStmt, 1, idStr)
            if sqlite3_step(hStmt) == SQLITE_ROW {
                hash = sqlite3_column_text(hStmt, 0).map { String(cString: $0) }
                typeRaw = sqlite3_column_text(hStmt, 1).map { String(cString: $0) }
            }
        }
        sqlite3_finalize(hStmt)

        let isNote = typeRaw == ClipboardType.note.rawValue
        if isNote {
            // 软删：与用户 deleteItem 同语义（deleted_at + FTS 摘除 + oplog + 链接计数）。
            let now = Date().timeIntervalSince1970
            let sql = "UPDATE clipboard_items SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
            sqlite3_bind_double(stmt, 1, now)
            bindText(stmt, 2, idStr)
            let rc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard rc == SQLITE_DONE else { return false }
            let changed = sqlite3_changes(db) > 0
            if changed {
                deleteFTS(id: idStr)
                _ = appendOperationLogSync(
                    action: "soft_delete",
                    itemId: idStr,
                    contentHash: hash,
                    detail: "ttl_days=30 via sync tombstone",
                    source: source
                )
                touchLinkCountsForItem(id: idStr, hash: hash)
                // A tombstone that stops at clipflow leaves the note in the
                // primary engine — the notes list would show the ghost
                // forever. Same projection rule as pulled compose ops.
                NotebaseShadow.shared.forget(id: idStr)
            }
            NotificationCenter.default.post(
                name: CloudDocsBackupService.itemRemovedNotification,
                object: nil,
                userInfo: ["itemId": idStr]
            )
            return true
        }

        let sql = "DELETE FROM clipboard_items WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        bindText(stmt, 1, idStr)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        guard rc == SQLITE_DONE else { return false }
        // sqlite3_changes: 0 means already gone — still success for idempotent tombstone.
        deleteFTS(id: idStr)
        if let hash { gcBlobIfUnreferenced(hash: hash) }
        touchLinkCountsForItem(id: idStr, hash: hash)
        return true
    }

    private func rowExists(id: String) -> Bool {
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        defer { if stmt != nil { sqlite3_finalize(stmt) } }
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM clipboard_items WHERE id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        bindText(stmt, 1, id)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func setCopyCount(id: String, count: Int) -> Bool {
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        let sql = "UPDATE clipboard_items SET copy_count = MAX(COALESCE(copy_count, 1), ?) WHERE id = ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_int(stmt, 1, Int32(max(1, count)))
        bindText(stmt, 2, id)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        return rc == SQLITE_DONE
    }

    private func refreshRemoteFields(
        id: String,
        timestamp: Date,
        sourceApp: String?,
        ocrText: String?,
        textContent: String?,
        htmlContent: String?,
        copyCount: Int,
        bumpTimestamp: Bool
    ) -> Bool {
        guard let db = db else { return false }
        let sql: String
        if bumpTimestamp {
            sql = """
            UPDATE clipboard_items SET
                timestamp = ?,
                source_app = COALESCE(?, source_app),
                ocr_text = CASE WHEN ? IS NOT NULL AND length(?) > length(COALESCE(ocr_text, '')) THEN ? ELSE ocr_text END,
                text_content = COALESCE(text_content, ?),
                html_content = COALESCE(html_content, ?),
                copy_count = MAX(COALESCE(copy_count, 1), ?)
            WHERE id = ?;
            """
        } else {
            sql = """
            UPDATE clipboard_items SET
                source_app = COALESCE(?, source_app),
                ocr_text = CASE WHEN ? IS NOT NULL AND length(?) > length(COALESCE(ocr_text, '')) THEN ? ELSE ocr_text END,
                text_content = COALESCE(text_content, ?),
                html_content = COALESCE(html_content, ?),
                copy_count = MAX(COALESCE(copy_count, 1), ?)
            WHERE id = ?;
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        var bind = 1
        if bumpTimestamp {
            sqlite3_bind_double(stmt, Int32(bind), timestamp.timeIntervalSince1970); bind += 1
        }
        bindText(stmt, Int32(bind), sourceApp); bind += 1
        bindText(stmt, Int32(bind), ocrText); bind += 1
        bindText(stmt, Int32(bind), ocrText); bind += 1
        bindText(stmt, Int32(bind), ocrText); bind += 1
        bindText(stmt, Int32(bind), textContent); bind += 1
        bindText(stmt, Int32(bind), htmlContent); bind += 1
        sqlite3_bind_int(stmt, Int32(bind), Int32(max(1, copyCount))); bind += 1
        bindText(stmt, Int32(bind), id)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        guard rc == SQLITE_DONE else { return false }
        touchHtmlBytes(id: id)
        // Refresh FTS with best-known fields
        var t: String?
        var o: String?
        var s: String?
        var h: String?
        var q: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT text_content, ocr_text, source_app, html_content FROM clipboard_items WHERE id = ?;",
            -1, &q, nil
        ) == SQLITE_OK {
            bindText(q, 1, id)
            if sqlite3_step(q) == SQLITE_ROW {
                t = sqlite3_column_text(q, 0).map { String(cString: $0) }
                o = sqlite3_column_text(q, 1).map { String(cString: $0) }
                s = sqlite3_column_text(q, 2).map { String(cString: $0) }
                h = sqlite3_column_text(q, 3).map { String(cString: $0) }
            }
        }
        sqlite3_finalize(q)
        upsertFTS(id: id, text: t, ocr: o, source: s, html: h)
        // applySyncUpsertLocked same-id path: target may have arrived after a dangling hash edge.
        var hash: String?
        var hStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT content_hash FROM clipboard_items WHERE id = ?;", -1, &hStmt, nil) == SQLITE_OK {
            bindText(hStmt, 1, id)
            if sqlite3_step(hStmt) == SQLITE_ROW {
                hash = sqlite3_column_text(hStmt, 0).map { String(cString: $0) }
            }
        }
        sqlite3_finalize(hStmt)
        touchLinkCountsForItem(id: id, hash: hash)
        return true
    }

    /// Same-day recopy: refresh timestamp / source / count while keeping stable identity.
    /// If row was soft-deleted, re-copy restores the **URL capture** only — user-made
    /// web archive is derivative and must not auto-revive (save useful, not ghost archive).
    private func bumpLatestAlive(id: String, item: ClipboardItem) -> Bool {
        guard let db = db else { return false }
        var wasDeleted = false
        var q: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT deleted_at FROM clipboard_items WHERE id = ?;", -1, &q, nil) == SQLITE_OK {
            bindText(q, 1, id)
            if sqlite3_step(q) == SQLITE_ROW {
                wasDeleted = sqlite3_column_type(q, 0) != SQLITE_NULL
            }
        }
        sqlite3_finalize(q)

        // Capture bump never carries html. Reviving from trash: strip archive overlay.
        let sql: String
        if wasDeleted {
            sql = """
            UPDATE clipboard_items SET
                timestamp = ?,
                source_app = COALESCE(?, source_app),
                copy_count = COALESCE(copy_count, 1) + 1,
                deleted_at = NULL,
                html_content = NULL
            WHERE id = ?;
            """
        } else {
            sql = """
            UPDATE clipboard_items SET
                timestamp = ?,
                source_app = COALESCE(?, source_app),
                copy_count = COALESCE(copy_count, 1) + 1,
                deleted_at = NULL
            WHERE id = ?;
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_double(stmt, 1, item.timestamp.timeIntervalSince1970)
        bindText(stmt, 2, item.sourceApp)
        bindText(stmt, 3, id)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        guard rc == SQLITE_DONE else { return false }
        if wasDeleted {
            metaDelete("archive.\(id)")
            touchHtmlBytes(id: id)
        }
        persistTextHash(id: id, item: item)
        if !wasDeleted, let incomingHtml = item.htmlContent, incomingHtml.utf8.count <= 8192 {
            var fill: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "UPDATE clipboard_items SET html_content = COALESCE(html_content, ?) WHERE id = ?;",
                -1, &fill, nil
            ) == SQLITE_OK {
                bindText(fill, 1, incomingHtml)
                bindText(fill, 2, id)
                _ = sqlite3_step(fill)
            }
            sqlite3_finalize(fill)
            touchHtmlBytes(id: id)
        }
        if let rtf = item.rtfData, !rtf.isEmpty {
            _ = writeBlobFile(hash: item.contentHash + ".rtf", data: rtf)
        }
        // Alive bump: keep existing archive HTML in row; FTS must re-read it.
        var htmlForFts = item.htmlContent
        if !wasDeleted {
            var hStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT html_content FROM clipboard_items WHERE id = ?;", -1, &hStmt, nil) == SQLITE_OK {
                bindText(hStmt, 1, id)
                if sqlite3_step(hStmt) == SQLITE_ROW {
                    htmlForFts = sqlite3_column_text(hStmt, 0).map { String(cString: $0) }
                }
            }
            sqlite3_finalize(hStmt)
        } else {
            htmlForFts = nil
        }
        upsertFTS(
            id: id,
            text: item.textContent,
            ocr: item.ocrText,
            source: item.sourceApp,
            html: htmlForFts
        )
        recordClipboardEvent(
            itemId: id,
            contentHash: item.contentHash,
            eventTs: item.timestamp,
            type: item.type.rawValue,
            sourceApp: item.sourceApp,
            kind: "capture"
        )
        appendOperationLogSync(
            action: "capture_bump",
            itemId: id,
            contentHash: item.contentHash,
            detail: "source=\(item.sourceApp ?? "-")",
            source: "clipboard"
        )
        touchLinkCountsForItem(id: id, hash: item.contentHash)
        return true
    }

    private func insertNewItem(_ item: ClipboardItem, db: OpaquePointer) -> Bool {
        // Ingest cost = blob write + SQLite upsert + FTS + event row. Timed here so
        // the ops drawer can separate "clipboard is slow" from "there is a lot".
        let ingestT0 = DispatchTime.now().uptimeNanoseconds
        let sql = """
        INSERT INTO clipboard_items
        (id, timestamp, type, content_hash, text_content, image_data, file_urls, url, rtf_data, pdf_data, html_content, raw_data, source_app, ocr_text, copy_count)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1);
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }

        let idStr = item.id.uuidString
        bindText(stmt, 1, idStr)
        sqlite3_bind_double(stmt, 2, item.timestamp.timeIntervalSince1970)
        bindText(stmt, 3, item.type.rawValue)
        bindText(stmt, 4, item.contentHash)

        if let text = item.textContent { bindText(stmt, 5, text) } else { sqlite3_bind_null(stmt, 5) }

        // Images/pdf/rtf live in CAS files (skill §6) — keep SQLite lean for backups.
        if let imgData = item.imageData, !imgData.isEmpty {
            _ = writeBlobFile(hash: item.contentHash, data: imgData)
        }
        sqlite3_bind_null(stmt, 6)

        let fileURLsStr = item.fileURLs?.map { $0.path }.joined(separator: "|")
        if let fUrls = fileURLsStr { bindText(stmt, 7, fUrls) } else { sqlite3_bind_null(stmt, 7) }

        if let urlStr = item.url?.absoluteString { bindText(stmt, 8, urlStr) } else { sqlite3_bind_null(stmt, 8) }

        if let rtfData = item.rtfData, !rtfData.isEmpty {
            _ = writeBlobFile(hash: item.contentHash + ".rtf", data: rtfData)
        }
        sqlite3_bind_null(stmt, 9)

        if let pdfData = item.pdfData, !pdfData.isEmpty {
            _ = writeBlobFile(hash: item.contentHash + ".pdf", data: pdfData)
        }
        sqlite3_bind_null(stmt, 10)

        if let html = item.htmlContent { bindText(stmt, 11, html) } else { sqlite3_bind_null(stmt, 11) }
        sqlite3_bind_null(stmt, 12)
        if let srcApp = item.sourceApp { bindText(stmt, 13, srcApp) } else { sqlite3_bind_null(stmt, 13) }
        if let ocr = item.ocrText { bindText(stmt, 14, ocr) } else { sqlite3_bind_null(stmt, 14) }

        let stepRes = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        guard stepRes == SQLITE_DONE else { return false }
        touchHtmlBytes(id: idStr)
        persistTextHash(id: idStr, item: item)

        // first_seen_at on insert
        let fsSQL = "UPDATE clipboard_items SET first_seen_at = COALESCE(first_seen_at, ?) WHERE id = ?;"
        var fs: OpaquePointer?
        if sqlite3_prepare_v2(db, fsSQL, -1, &fs, nil) == SQLITE_OK {
            sqlite3_bind_double(fs, 1, (item.firstSeenAt ?? Date()).timeIntervalSince1970)
            bindText(fs, 2, idStr)
            _ = sqlite3_step(fs)
        }
        sqlite3_finalize(fs)

        upsertFTS(
            id: idStr,
            text: item.textContent,
            ocr: item.ocrText,
            source: item.sourceApp,
            html: item.htmlContent
        )
        recordClipboardEvent(
            itemId: idStr,
            contentHash: item.contentHash,
            eventTs: item.timestamp,
            type: item.type.rawValue,
            sourceApp: item.sourceApp,
            kind: "capture"
        )
        appendOperationLogSync(
            action: "capture_insert",
            itemId: idStr,
            contentHash: item.contentHash,
            detail: "type=\(item.type.rawValue)",
            source: "clipboard",
            durMs: Double(DispatchTime.now().uptimeNanoseconds - ingestT0) / 1_000_000
        )
        touchLinkCountsForItem(id: idStr, hash: item.contentHash)
        return true
    }

    func fetchItems(limit: Int = 100, completion: @escaping ([ClipboardItem]) -> Void) {
        fetchPage(limit: limit, cursor: nil, query: nil) { page in
            completion(page.items)
        }
    }

    /// Keyset pagination. Search: FTS5 (trigram substring when available) → LIKE fallback.
    func fetchPage(
        limit: Int = 30,
        cursor: ClipCursor? = nil,
        query: String? = nil,
        trashOnly: Bool = false,
        typeFilter: String? = nil,
        excludeType: String? = nil,
        order: String? = nil,
        completion: @escaping (ClipPage) -> Void
    ) {
        let run: () -> Void = { [weak self] in
            guard let self = self, let db = self.readDB ?? self.db else {
                completion(ClipPage(items: [], nextCursor: nil))
                return
            }

            let pageLimit = max(1, min(limit, 100))
            let fetchLimit = pageLimit + 1
            let q = query?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasQuery = !(q ?? "").isEmpty
            let ftsMatch = hasQuery ? self.ftsMatchQuery(from: q!) : nil
            let typeEq = typeFilter.flatMap { ClipboardType(rawValue: $0) }?.rawValue
            let excludeEq = typeEq == nil ? excludeType.flatMap { ClipboardType(rawValue: $0) }?.rawValue : nil
            // `order=relevance` ranks by bm25 (pinned float first). bm25 has no
            // (timestamp, id) keyset, so it pages by offset cursor instead.
            let ranked = (order == "relevance") && hasQuery && !trashOnly

            var items: [ClipboardItem] = []

            if ranked {
                let offset = cursor?.offset ?? 0
                if let match = ftsMatch {
                    items = self.runSearchFTSRanked(db: db, match: match, offset: offset, fetchLimit: fetchLimit, typeFilter: typeEq, excludeType: excludeEq)
                }
                if items.isEmpty, let q = q {
                    let narrow = self.ftsTokenizer == "trigram" && q.count >= 3
                    items = self.runSearchLike(db: db, q: q, cursor: nil, fetchLimit: fetchLimit, narrowFields: narrow, typeFilter: typeEq, excludeType: excludeEq, offset: offset)
                }
            } else if trashOnly {
                // Trash view: no FTS; optional LIKE on alive fields of deleted rows.
                if hasQuery, let q = q {
                    items = self.runSearchLike(db: db, q: q, cursor: cursor, fetchLimit: fetchLimit, trashOnly: true, typeFilter: typeEq, excludeType: excludeEq)
                } else {
                    items = self.runList(db: db, cursor: cursor, fetchLimit: fetchLimit, trashOnly: true, typeFilter: typeEq, excludeType: excludeEq)
                }
            } else if hasQuery, let match = ftsMatch {
                // skill §5: FTS first. LIKE only if FTS empty — never unindexed html scan.
                items = self.runSearchFTS(db: db, match: match, cursor: cursor, fetchLimit: fetchLimit, typeFilter: typeEq, excludeType: excludeEq)
                if items.isEmpty, let q = q {
                    // Trigram already covers text/ocr/html. LIKE only fields not in FTS.
                    let narrow = self.ftsTokenizer == "trigram" && q.count >= 3
                    items = self.runSearchLike(db: db, q: q, cursor: cursor, fetchLimit: fetchLimit, narrowFields: narrow, typeFilter: typeEq, excludeType: excludeEq)
                }
            } else if hasQuery, let q = q {
                // Short query (<3) with trigram: LIKE path (see `runSearchLike`).
                items = self.runSearchLike(db: db, q: q, cursor: cursor, fetchLimit: fetchLimit, typeFilter: typeEq, excludeType: excludeEq)
            } else {
                items = self.runList(db: db, cursor: cursor, fetchLimit: fetchLimit, trashOnly: trashOnly, typeFilter: typeEq, excludeType: excludeEq)
                if !trashOnly, cursor == nil {
                    let pins = self.runPinned(db: db, fetchLimit: 40, typeFilter: typeEq, excludeType: excludeEq)
                    if !pins.isEmpty {
                        let pinIds = Set(pins.map(\.id))
                        items = pins + items.filter { !pinIds.contains($0.id) }
                    }
                }
            }
            if hasQuery && !trashOnly && !ranked {
                items.sort { Self.pinThenRecency($0, $1) }
            }

            var next: ClipCursor? = nil
            if items.count > pageLimit {
                items = Array(items.prefix(pageLimit))
                if ranked {
                    next = ClipCursor(timestamp: 0, id: "", offset: (cursor?.offset ?? 0) + pageLimit)
                } else if let last = items.last {
                    next = ClipCursor(
                        timestamp: last.timestamp.timeIntervalSince1970,
                        id: last.id.uuidString
                    )
                }
            }

            DispatchQueue.main.async {
                completion(ClipPage(items: items, nextCursor: next))
            }
        }
        if readDB != nil {
            readQueue.async(execute: run)
        } else {
            dbQueue.async(execute: run)
        }
    }

    /// Rows backing the wall's day header: `(timestamp, type)` for **every** item
    /// the current wall filter set matches. The client builds each day head from
    /// this aggregate, never from painted cards (AGENTS.md · 墙): lazy rendering
    /// must not decide what a header claims.
    ///
    /// The predicate mirrors `/api/clips` (`type` / `exclude` / `view=trash` /
    /// `q`, pinned excluded from the wall view) so a day head and the cards it
    /// labels can never disagree.
    func fetchDayIndexRows(
        typeFilter: String? = nil,
        excludeType: String? = nil,
        trashOnly: Bool = false,
        query: String? = nil,
        completion: @escaping (_ rows: [(timestamp: Double, type: String)]) -> Void
    ) {
        let run: () -> Void = { [weak self] in
            guard let self = self, let db = self.readDB ?? self.db else {
                completion([])
                return
            }
            let q = query?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasQuery = !(q ?? "").isEmpty
            let match = hasQuery ? self.ftsMatchQuery(from: q!) : nil
            var rows: [(Double, String)] = []
            if hasQuery, !trashOnly, let match = match {
                rows = self.runDayIndexSQL(db: db, match: match, trashOnly: false, typeFilter: typeFilter, excludeType: excludeType, like: nil, likeSlots: 0)
                if rows.isEmpty {
                    // Same rule as the page path: FTS empty → LIKE over non-html fields.
                    let narrow = self.ftsTokenizer == "trigram" && (q?.count ?? 0) >= 3
                    rows = self.runDayIndexSQL(db: db, match: nil, trashOnly: false, typeFilter: typeFilter, excludeType: excludeType, like: "%\(q!)%", likeSlots: narrow ? 3 : 8)
                }
            } else if hasQuery {
                // No FTS match possible (short / trigram-unfriendly): broad LIKE.
                let narrow = self.ftsTokenizer == "trigram" && (q?.count ?? 0) >= 3
                rows = self.runDayIndexSQL(db: db, match: nil, trashOnly: trashOnly, typeFilter: typeFilter, excludeType: excludeType, like: "%\(q!)%", likeSlots: narrow ? 3 : 8)
            } else {
                rows = self.runDayIndexSQL(db: db, match: nil, trashOnly: trashOnly, typeFilter: typeFilter, excludeType: excludeType, like: nil, likeSlots: 0)
            }
            DispatchQueue.main.async { completion(rows) }
        }
        if readDB != nil {
            readQueue.async(execute: run)
        } else {
            dbQueue.async(execute: run)
        }
    }

    /// One `(timestamp, type)` scan for the day index. `match` joins the FTS
    /// table; `like` (when present) reproduces `runSearchLike`'s field set.
    private func runDayIndexSQL(
        db: OpaquePointer,
        match: String?,
        trashOnly: Bool,
        typeFilter: String?,
        excludeType: String?,
        like: String?,
        likeSlots: Int
    ) -> [(Double, String)] {
        var sql: String
        if match != nil {
            sql = "SELECT c.timestamp, c.type FROM clipboard_fts f JOIN clipboard_items c ON c.id = f.id WHERE clipboard_fts MATCH ? AND c.deleted_at IS NULL"
            sql += Self.typePredicateSQL(alias: "c", typeFilter: typeFilter, excludeType: excludeType)
        } else {
            // No LEFT JOIN on clipboard_fts (FTS5 join shifts column affinity).
            // Archived page bodies live only in FTS, reached via EXISTS.
            sql = "SELECT c.timestamp, c.type FROM clipboard_items c WHERE "
            if trashOnly {
                sql += "c.deleted_at IS NOT NULL"
            } else {
                // Wall view = the day sections: pinned rows live in the pin rail.
                sql += "c.deleted_at IS NULL AND c.pinned_at IS NULL"
            }
            sql += Self.typePredicateSQL(alias: "c", typeFilter: typeFilter, excludeType: excludeType)
            if like != nil {
                if likeSlots <= 3 {
                    sql += " AND (IFNULL(c.judgment_text,'') LIKE ? OR IFNULL(c.user_stage,'') LIKE ? OR IFNULL(c.url,'') LIKE ?)"
                } else {
                    // Must mirror `runSearchLike`'s broad set, html mirror included.
                    sql += " AND (IFNULL(c.text_content,'') LIKE ? OR IFNULL(c.ocr_text,'') LIKE ? OR IFNULL(c.source_app,'') LIKE ? OR IFNULL(c.user_note,'') LIKE ? OR IFNULL(c.user_stage,'') LIKE ? OR IFNULL(c.url,'') LIKE ? OR IFNULL(c.judgment_text,'') LIKE ?"
                    sql += " OR c.id IN \(Self.ftsHtmlMatchSQL))"
                }
            }
        }
        sql += ";"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            print("[DatabaseManager] day index prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return []
        }
        var bind = 1
        if let match = match {
            bindText(stmt, Int32(bind), match); bind += 1
        }
        bindTypePredicate(stmt, bind: &bind, typeFilter: typeFilter, excludeType: excludeType)
        if match == nil, let like = like {
            for _ in 0..<likeSlots {
                bindText(stmt, Int32(bind), like); bind += 1
            }
        }
        var rows: [(Double, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let ts = sqlite3_column_double(stmt, 0)
            let type = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "other"
            rows.append((ts, type))
        }
        sqlite3_finalize(stmt)
        return rows
    }

    private static func pinThenRecency(_ a: ClipboardItem, _ b: ClipboardItem) -> Bool {
        let ap = a.pinnedAt != nil
        let bp = b.pinnedAt != nil
        if ap != bp { return ap && !bp }
        if let at = a.pinnedAt, let bt = b.pinnedAt, at != bt { return at > bt }
        if a.timestamp != b.timestamp { return a.timestamp > b.timestamp }
        return a.id.uuidString > b.id.uuidString
    }

    /// Exclusive keyset: strictly older than (timestamp, id) in DESC order.
    private func bindKeysetCursor(_ stmt: OpaquePointer?, startBind: Int, cursor: ClipCursor) -> Int {
        var bind = startBind
        sqlite3_bind_double(stmt, Int32(bind), cursor.timestamp); bind += 1
        sqlite3_bind_double(stmt, Int32(bind), cursor.timestamp); bind += 1
        bindText(stmt, Int32(bind), cursor.id); bind += 1
        // Extra guard: never re-emit the boundary row even if float compare glitches.
        bindText(stmt, Int32(bind), cursor.id); bind += 1
        return bind
    }

    /// FTS-mirror html probe used by the LIKE fallback.
    ///
    /// A **non-correlated** subquery on purpose: `EXISTS(SELECT 1 FROM
    /// clipboard_fts f WHERE f.id = c.id ...)` re-scans the FTS body per row
    /// (measured ~9.5 s on 7.3k rows), while `IN (SELECT ...)` materialises once
    /// (~14 ms). Also never a `LEFT JOIN clipboard_fts`: joining the FTS5 table
    /// shifts the tail columns' affinity and the read dies with
    /// `datatype mismatch`.
    private static let ftsHtmlMatchSQL = "(SELECT id FROM clipboard_fts WHERE IFNULL(html_content,'') LIKE ?)"

    private static let keysetSQL =
        "(timestamp < ? OR (timestamp = ? AND id < ?)) AND id != ?"
    private static let keysetSQLAliased =
        "(c.timestamp < ? OR (c.timestamp = ? AND c.id < ?)) AND c.id != ?"

    private static func typePredicateSQL(alias: String? = nil, typeFilter: String?, excludeType: String?) -> String {
        let col = alias.map { "\($0).type" } ?? "type"
        // Wall chip 「富文本/HTML」includes RTF (Notes paste).
        if typeFilter == "html" { return " AND \(col) IN ('html', 'rtf')" }
        if typeFilter != nil { return " AND \(col) = ?" }
        if excludeType != nil { return " AND \(col) != ?" }
        return ""
    }

    private func bindTypePredicate(_ stmt: OpaquePointer?, bind: inout Int, typeFilter: String?, excludeType: String?) {
        if typeFilter == "html" {
            return
        } else if let typeFilter {
            bindText(stmt, Int32(bind), typeFilter); bind += 1
        } else if let excludeType {
            bindText(stmt, Int32(bind), excludeType); bind += 1
        }
    }

    private func runSearchFTS(
        db: OpaquePointer,
        match: String,
        cursor: ClipCursor?,
        fetchLimit: Int,
        typeFilter: String? = nil,
        excludeType: String? = nil
    ) -> [ClipboardItem] {
        var sql = """
        SELECT c.id, c.timestamp, c.type, c.content_hash, c.text_content, c.file_urls, c.url, \(Self.listHtmlSQLAliased), c.source_app, c.ocr_text,
               \(Self.listTailSQLAliased), \(Self.listHtmlOmittedSQLAliased)
        FROM clipboard_fts f
        JOIN clipboard_items c ON c.id = f.id
        WHERE clipboard_fts MATCH ? AND c.deleted_at IS NULL
        """
        sql += Self.typePredicateSQL(alias: "c", typeFilter: typeFilter, excludeType: excludeType)
        if cursor != nil {
            sql += " AND \(Self.keysetSQLAliased)"
        }
        sql += " ORDER BY bm25(clipboard_fts), c.timestamp DESC, c.id DESC LIMIT ?;"

        var stmt: OpaquePointer?
        var items: [ClipboardItem] = []
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            print("[DatabaseManager] FTS prepare failed: \(msg)")
            return []
        }
        var bind = 1
        bindText(stmt, Int32(bind), match); bind += 1
        bindTypePredicate(stmt, bind: &bind, typeFilter: typeFilter, excludeType: excludeType)
        if let cursor = cursor {
            bind = bindKeysetCursor(stmt, startBind: bind, cursor: cursor)
        }
        sqlite3_bind_int(stmt, Int32(bind), Int32(fetchLimit))
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = rowToItem(stmt: stmt) { items.append(item) }
        }
        sqlite3_finalize(stmt)
        return items
    }

    /// Relevance search (`order=relevance`): pinned float first, then bm25.
    /// Offset-paginated because bm25 order has no keyset.
    private func runSearchFTSRanked(
        db: OpaquePointer,
        match: String,
        offset: Int,
        fetchLimit: Int,
        typeFilter: String? = nil,
        excludeType: String? = nil
    ) -> [ClipboardItem] {
        var sql = """
        SELECT c.id, c.timestamp, c.type, c.content_hash, c.text_content, c.file_urls, c.url, \(Self.listHtmlSQLAliased), c.source_app, c.ocr_text,
               \(Self.listTailSQLAliased), \(Self.listHtmlOmittedSQLAliased)
        FROM clipboard_fts f
        JOIN clipboard_items c ON c.id = f.id
        WHERE clipboard_fts MATCH ? AND c.deleted_at IS NULL
        """
        sql += Self.typePredicateSQL(alias: "c", typeFilter: typeFilter, excludeType: excludeType)
        // Pinned float first; everything else is pure relevance. Single ORDER BY
        // (no re-sort) so offset pagination stays consistent across pages.
        sql += " ORDER BY (c.pinned_at IS NOT NULL) DESC, bm25(clipboard_fts), c.timestamp DESC, c.id DESC LIMIT ? OFFSET ?;"

        var stmt: OpaquePointer?
        var items: [ClipboardItem] = []
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            print("[DatabaseManager] FTS ranked prepare failed: \(msg)")
            return []
        }
        var bind = 1
        bindText(stmt, Int32(bind), match); bind += 1
        bindTypePredicate(stmt, bind: &bind, typeFilter: typeFilter, excludeType: excludeType)
        sqlite3_bind_int(stmt, Int32(bind), Int32(fetchLimit)); bind += 1
        sqlite3_bind_int(stmt, Int32(bind), Int32(max(0, offset)))
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = rowToItem(stmt: stmt) { items.append(item) }
        }
        sqlite3_finalize(stmt)
        return items
    }

    private func runSearchLike(
        db: OpaquePointer,
        q: String,
        cursor: ClipCursor?,
        fetchLimit: Int,
        trashOnly: Bool = false,
        narrowFields: Bool = false,
        typeFilter: String? = nil,
        excludeType: String? = nil,
        offset: Int? = nil
    ) -> [ClipboardItem] {
        // No LEFT JOIN on clipboard_fts: an FTS5 virtual table cannot be joined
        // without the column affinity shifting (`datatype mismatch` on the tail
        // columns). The archive body is reached with an EXISTS subquery instead.
        var sql = "SELECT c.id, c.timestamp, c.type, c.content_hash, c.text_content, c.file_urls, c.url, \(Self.listHtmlSQLAliased), c.source_app, c.ocr_text, \(Self.listTailSQLAliased), \(Self.listHtmlOmittedSQLAliased) FROM clipboard_items c WHERE "
        if trashOnly {
            sql += "c.deleted_at IS NOT NULL"
        } else {
            sql += "c.deleted_at IS NULL"
        }
        sql += Self.typePredicateSQL(alias: "c", typeFilter: typeFilter, excludeType: excludeType)
        // `narrowFields` runs when the trigram tokenizer cannot answer the query
        // (short strings). trigram needs >=3 chars, so a 2-glyph CJK word like
        // 「楔子」never matches FTS — the only way to reach an archived article body
        // is this LIKE. The body lives only in `clipboard_fts.html_content` (the
        // row keeps a CAS pointer), so it is matched through an EXISTS subquery;
        // a LEFT JOIN on the FTS5 table corrupts the tail columns' affinity.
        if narrowFields {
            sql += " AND (IFNULL(c.judgment_text,'') LIKE ? OR IFNULL(c.user_stage,'') LIKE ? OR IFNULL(c.url,'') LIKE ?"
            sql += " OR IFNULL(c.text_content,'') LIKE ?"
            sql += " OR c.id IN \(Self.ftsHtmlMatchSQL))"
        } else {
            sql += " AND (IFNULL(c.text_content,'') LIKE ? OR IFNULL(c.ocr_text,'') LIKE ? OR IFNULL(c.source_app,'') LIKE ? OR IFNULL(c.user_note,'') LIKE ? OR IFNULL(c.user_stage,'') LIKE ? OR IFNULL(c.url,'') LIKE ? OR IFNULL(c.judgment_text,'') LIKE ?"
            sql += " OR c.id IN \(Self.ftsHtmlMatchSQL))"
        }
        if offset == nil && cursor != nil {
            sql += " AND " + Self.keysetSQLAliased
        }
        if offset != nil {
            sql += " ORDER BY (c.pinned_at IS NOT NULL) DESC, c.timestamp DESC, c.id DESC LIMIT ? OFFSET ?;"
        } else if trashOnly {
            sql += " ORDER BY c.deleted_at DESC, c.id DESC LIMIT ?;"
        } else {
            sql += " ORDER BY c.timestamp DESC, c.id DESC LIMIT ?;"
        }

        var stmt: OpaquePointer?
        var items: [ClipboardItem] = []
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            print("[DatabaseManager] LIKE search prepare failed: \(String(cString: sqlite3_errmsg(db))) sql=\(sql)")
            return []
        }
        var bind = 1
        bindTypePredicate(stmt, bind: &bind, typeFilter: typeFilter, excludeType: excludeType)
        let like = "%\(q)%"
        // narrow = FTS already covered text/ocr/html, so only the non-indexed
        // columns need LIKE (5, incl. text/html for the trigram-short case).
        // broad = FTS could not answer at all, so the FTS html mirror joins the
        // set (8). The counts MUST match the placeholder counts above.
        let likeSlots = narrowFields ? 5 : 8
        for _ in 0..<likeSlots {
            bindText(stmt, Int32(bind), like); bind += 1
        }
        if offset == nil, let cursor = cursor {
            bind = bindKeysetCursor(stmt, startBind: bind, cursor: cursor)
        }
        sqlite3_bind_int(stmt, Int32(bind), Int32(fetchLimit)); bind += 1
        if let offset = offset {
            sqlite3_bind_int(stmt, Int32(bind), Int32(max(0, offset)))
        }
        var rc: Int32 = SQLITE_OK
        while true {
            rc = sqlite3_step(stmt)
            if rc != SQLITE_ROW { break }
            if let item = rowToItem(stmt: stmt) { items.append(item) }
        }
        if rc != SQLITE_DONE {
            print("[DatabaseManager] LIKE search step failed rc=\(rc): \(String(cString: sqlite3_errmsg(db)))")
        }
        sqlite3_finalize(stmt)
        return items
    }

    private func runList(db: OpaquePointer, cursor: ClipCursor?, fetchLimit: Int, trashOnly: Bool = false, typeFilter: String? = nil, excludeType: String? = nil) -> [ClipboardItem] {
        var sql = "SELECT id, timestamp, type, content_hash, text_content, file_urls, url, \(Self.listHtmlSQL), source_app, ocr_text, \(Self.listTailSQL), \(Self.listHtmlOmittedSQL) FROM clipboard_items WHERE "
        if trashOnly {
            sql += "deleted_at IS NOT NULL"
        } else {
            sql += "deleted_at IS NULL AND pinned_at IS NULL"
        }
        sql += Self.typePredicateSQL(typeFilter: typeFilter, excludeType: excludeType)
        if cursor != nil {
            sql += " AND " + Self.keysetSQL
        }
        if trashOnly {
            sql += " ORDER BY deleted_at DESC, id DESC LIMIT ?;"
        } else {
            sql += " ORDER BY timestamp DESC, id DESC LIMIT ?;"
        }

        var stmt: OpaquePointer?
        var items: [ClipboardItem] = []
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var bind = 1
        bindTypePredicate(stmt, bind: &bind, typeFilter: typeFilter, excludeType: excludeType)
        if let cursor = cursor {
            bind = bindKeysetCursor(stmt, startBind: bind, cursor: cursor)
        }
        sqlite3_bind_int(stmt, Int32(bind), Int32(fetchLimit))
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = rowToItem(stmt: stmt) { items.append(item) }
        }
        sqlite3_finalize(stmt)
        return items
    }

    private func runPinned(db: OpaquePointer, fetchLimit: Int, typeFilter: String? = nil, excludeType: String? = nil) -> [ClipboardItem] {
        var sql = """
        SELECT id, timestamp, type, content_hash, text_content, file_urls, url, \(Self.listHtmlSQL), source_app, ocr_text, \(Self.listTailSQL), \(Self.listHtmlOmittedSQL)
        FROM clipboard_items
        WHERE deleted_at IS NULL AND pinned_at IS NOT NULL
        """
        sql += Self.typePredicateSQL(typeFilter: typeFilter, excludeType: excludeType)
        sql += " ORDER BY pinned_at DESC, id DESC LIMIT ?;"
        var stmt: OpaquePointer?
        var items: [ClipboardItem] = []
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var bind = 1
        bindTypePredicate(stmt, bind: &bind, typeFilter: typeFilter, excludeType: excludeType)
        sqlite3_bind_int(stmt, Int32(bind), Int32(max(1, min(fetchLimit, 40))))
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = rowToItem(stmt: stmt) { items.append(item) }
        }
        sqlite3_finalize(stmt)
        return items
    }

    /// Columns: id, timestamp, type, content_hash, text, file_urls, url, html, source, ocr,
    /// copy_count … archive_html_sha, link_count (col 19; >=20), shared EXISTS (col 20; >=21).
    private func rowToItem(stmt: OpaquePointer?) -> ClipboardItem? {
        guard let stmt = stmt,
              let idStr = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }),
              let uuid = UUID(uuidString: idStr),
              let typeStr = sqlite3_column_text(stmt, 2).map({ String(cString: $0) }),
              let hash = sqlite3_column_text(stmt, 3).map({ String(cString: $0) }) else {
            return nil
        }

        let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
        let textContent = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
        let fileURLs: [URL]? = {
            guard let raw = sqlite3_column_text(stmt, 5).map({ String(cString: $0) }),
                  !raw.isEmpty else { return nil }
            let urls = raw.split(separator: "|").map { URL(fileURLWithPath: String($0)) }
            return urls.isEmpty ? nil : urls
        }()
        let url: URL? = sqlite3_column_text(stmt, 6).map { String(cString: $0) }.flatMap { URL(string: $0) }
        let htmlContent = sqlite3_column_text(stmt, 7).map { String(cString: $0) }
        let sourceApp = sqlite3_column_text(stmt, 8).map { String(cString: $0) }
        let ocrText = sqlite3_column_text(stmt, 9).map { String(cString: $0) }

        let colCount = sqlite3_column_count(stmt)
        var copyCount = 1
        var deletedAt: Date? = nil
        var firstSeenAt: Date? = nil
        var userNote: String? = nil
        var userStage: String? = nil
        var userRating: Double? = nil
        var userContextUpdatedAt: Date? = nil
        if colCount >= 11 {
            copyCount = max(1, Int(sqlite3_column_int(stmt, 10)))
        }
        if colCount >= 12, sqlite3_column_type(stmt, 11) != SQLITE_NULL {
            deletedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
        }
        if colCount >= 13, sqlite3_column_type(stmt, 12) != SQLITE_NULL {
            firstSeenAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))
        }
        if colCount >= 14, sqlite3_column_type(stmt, 13) != SQLITE_NULL {
            userNote = sqlite3_column_text(stmt, 13).map { String(cString: $0) }
        }
        if colCount >= 15, sqlite3_column_type(stmt, 14) != SQLITE_NULL {
            userStage = sqlite3_column_text(stmt, 14).map { String(cString: $0) }
        }
        if colCount >= 16, sqlite3_column_type(stmt, 15) != SQLITE_NULL {
            userRating = sqlite3_column_double(stmt, 15)
        }
        if colCount >= 17, sqlite3_column_type(stmt, 16) != SQLITE_NULL {
            userContextUpdatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 16))
        }
        var pinnedAt: Date? = nil
        if colCount >= 18, sqlite3_column_type(stmt, 17) != SQLITE_NULL {
            pinnedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 17))
        }
        var archiveHtmlSha: String? = nil
        if colCount >= 19, sqlite3_column_type(stmt, 18) != SQLITE_NULL {
            archiveHtmlSha = sqlite3_column_text(stmt, 18).map { String(cString: $0) }
        }
        var linkCount = 0
        if colCount >= 20 {
            linkCount = max(0, Int(sqlite3_column_int(stmt, 19)))
        }
        var shared = false
        if colCount >= 21 {
            shared = sqlite3_column_int(stmt, 20) != 0
        }
        var htmlOmitted: Bool? = nil
        if colCount >= 22 {
            htmlOmitted = sqlite3_column_int(stmt, 21) != 0
        }

        return ClipboardItem(
            id: uuid,
            timestamp: timestamp,
            type: ClipboardType(rawValue: typeStr) ?? .text,
            contentHash: hash,
            textContent: textContent,
            imageData: nil,
            fileURLs: fileURLs,
            url: url,
            htmlContent: htmlContent,
            ocrText: ocrText,
            sourceApp: sourceApp,
            copyCount: copyCount,
            deletedAt: deletedAt,
            firstSeenAt: firstSeenAt,
            userNote: userNote,
            userStage: userStage,
            userRating: userRating,
            userContextUpdatedAt: userContextUpdatedAt,
            pinnedAt: pinnedAt,
            archiveHtmlSha: archiveHtmlSha,
            linkCount: linkCount,
            shared: shared,
            htmlOmitted: htmlOmitted
        )
    }

    // MARK: - User evaluations (append-only history; never mutates capture payload)

    enum UserContextError: Error, LocalizedError {
        case notFound
        case invalidRating(Double)
        case ratingLocked
        case needRating
        case emptyUpdate
        case db

        var errorDescription: String? {
            switch self {
            case .notFound: return "条目不存在"
            case .invalidRating(let r): return "评分须为 0.5–5 星（半星步进）: \(r)"
            case .ratingLocked: return "评分更新失败"
            case .needRating: return "请选择星级或填写备注"
            case .emptyUpdate: return "请填写评分或备注"
            case .db: return "数据库写入失败"
            }
        }
    }

    /// One evaluation submission. Always inserts a history row (even if values match latest).
    /// Updates projection columns to latest note/rating only. **Never** touches capture payload.
    func submitEvaluation(
        id: UUID,
        rating: Double?,
        note: String?,
        evaluationId: UUID? = nil,
        source: String = "web",
        completion: @escaping (Result<(item: ClipboardItem, evaluationId: String), Error>) -> Void
    ) {
        dbQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(.failure(UserContextError.db)) }
                return
            }
            do {
                let r = try self.submitEvaluationLocked(
                    id: id, rating: rating, note: note,
                    evaluationId: evaluationId, source: source
                )
                DispatchQueue.main.async { completion(.success(r)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    @discardableResult
    func submitEvaluationLocked(
        id: UUID,
        rating: Double?,
        note: String?,
        evaluationId: UUID? = nil,
        source: String
    ) throws -> (item: ClipboardItem, evaluationId: String) {
        guard let db = db else { throw UserContextError.db }
        let idStr = id.uuidString

        var contentHash = ""
        var typeRaw = "text"
        var q: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT content_hash, type FROM clipboard_items WHERE id = ? LIMIT 1;",
            -1, &q, nil
        ) == SQLITE_OK else { throw UserContextError.db }
        bindText(q, 1, idStr)
        guard sqlite3_step(q) == SQLITE_ROW else {
            sqlite3_finalize(q)
            throw UserContextError.notFound
        }
        contentHash = sqlite3_column_text(q, 0).map { String(cString: $0) } ?? ""
        typeRaw = sqlite3_column_text(q, 1).map { String(cString: $0) } ?? "text"
        sqlite3_finalize(q)

        let noteNorm: String? = {
            guard let n = note?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { return nil }
            return String(n.prefix(4000))
        }()
        let ratingNorm: Double?
        if let rating {
            guard let n = ClipboardItem.normalizeRating(rating) else {
                throw UserContextError.invalidRating(rating)
            }
            ratingNorm = n
        } else {
            ratingNorm = nil
        }
        // Stars may be re-set any time (half-star steps); each submit is still one history row.
        guard ratingNorm != nil || noteNorm != nil else { throw UserContextError.emptyUpdate }

        let eid = (evaluationId ?? UUID()).uuidString
        let now = Date()

        // Idempotent insert by id (multi-device re-delivery).
        var exists = false
        var eChk: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT 1 FROM user_evaluations WHERE id = ? LIMIT 1;", -1, &eChk, nil) == SQLITE_OK {
            bindText(eChk, 1, eid)
            exists = sqlite3_step(eChk) == SQLITE_ROW
        }
        sqlite3_finalize(eChk)

        if !exists {
            let ins = """
            INSERT INTO user_evaluations (id, item_id, content_hash, ts, rating, note, source)
            VALUES (?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, ins, -1, &stmt, nil) == SQLITE_OK else { throw UserContextError.db }
            bindText(stmt, 1, eid)
            bindText(stmt, 2, idStr)
            bindText(stmt, 3, contentHash)
            sqlite3_bind_double(stmt, 4, now.timeIntervalSince1970)
            if let ratingNorm { sqlite3_bind_double(stmt, 5, ratingNorm) }
            else { sqlite3_bind_null(stmt, 5) }
            bindText(stmt, 6, noteNorm)
            bindText(stmt, 7, source)
            let rc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard rc == SQLITE_DONE else { throw UserContextError.db }
        }

        // Projection: latest rating (if any) + latest note; always latest row ts.
        var latestRating: Double?
        var latestNote: String?
        var latestTs = now.timeIntervalSince1970
        var lq: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT note, rating, ts FROM user_evaluations WHERE item_id = ? ORDER BY ts DESC LIMIT 1;",
            -1, &lq, nil
        ) == SQLITE_OK {
            bindText(lq, 1, idStr)
            if sqlite3_step(lq) == SQLITE_ROW {
                if sqlite3_column_type(lq, 0) != SQLITE_NULL {
                    latestNote = sqlite3_column_text(lq, 0).map { String(cString: $0) }
                }
                if sqlite3_column_type(lq, 1) != SQLITE_NULL {
                    latestRating = sqlite3_column_double(lq, 1)
                }
                latestTs = sqlite3_column_double(lq, 2)
            }
        }
        sqlite3_finalize(lq)
        // If latest row has no rating, keep last non-null rating for header display.
        if latestRating == nil {
            var rq: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT rating FROM user_evaluations WHERE item_id = ? AND rating IS NOT NULL ORDER BY ts DESC LIMIT 1;",
                -1, &rq, nil
            ) == SQLITE_OK {
                bindText(rq, 1, idStr)
                if sqlite3_step(rq) == SQLITE_ROW {
                    latestRating = sqlite3_column_double(rq, 0)
                }
            }
            sqlite3_finalize(rq)
        }
        if latestNote == nil {
            var nq: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT note FROM user_evaluations WHERE item_id = ? AND note IS NOT NULL AND length(note) > 0 ORDER BY ts DESC LIMIT 1;",
                -1, &nq, nil
            ) == SQLITE_OK {
                bindText(nq, 1, idStr)
                if sqlite3_step(nq) == SQLITE_ROW {
                    latestNote = sqlite3_column_text(nq, 0).map { String(cString: $0) }
                }
            }
            sqlite3_finalize(nq)
        }

        let up = """
        UPDATE clipboard_items SET
            user_note = ?,
            user_rating = ?,
            user_context_updated_at = ?,
            user_stage = NULL
        WHERE id = ?;
        """
        var u: OpaquePointer?
        guard sqlite3_prepare_v2(db, up, -1, &u, nil) == SQLITE_OK else { throw UserContextError.db }
        bindText(u, 1, latestNote)
        if let latestRating { sqlite3_bind_double(u, 2, latestRating) }
        else { sqlite3_bind_null(u, 2) }
        sqlite3_bind_double(u, 3, latestTs)
        bindText(u, 4, idStr)
        let urc = sqlite3_step(u)
        sqlite3_finalize(u)
        guard urc == SQLITE_DONE else { throw UserContextError.db }

        var detailObj: [String: Any] = [
            "evaluationId": eid,
            "rating": ratingNorm as Any
        ]
        if let noteNorm { detailObj["note"] = noteNorm }
        let detailStr = String(
            data: (try? JSONSerialization.data(withJSONObject: detailObj)) ?? Data(),
            encoding: .utf8
        )

        if !exists {
            _ = appendOperationLogSync(
                action: "user_evaluation",
                itemId: idStr,
                contentHash: contentHash,
                detail: detailStr,
                source: source
            )
            _ = recordClipboardEvent(
                itemId: idStr,
                contentHash: contentHash,
                eventTs: now,
                type: typeRaw,
                sourceApp: source,
                kind: "user_evaluation",
                detail: detailStr
            )
        }

        refreshJudgmentTextLocked(idStr)
        reindexFTSRowLocked(idStr)
        guard let item = fetchItemByIdLocked(idStr) else { throw UserContextError.db }
        return (item, eid)
    }

    /// Sync path: apply peer evaluation as a history row (idempotent by evaluationId).
    @discardableResult
    func applyUserContextLocked(
        id: UUID,
        note: String?,
        rating: Double?,
        evaluationId: UUID?,
        source: String
    ) throws -> ClipboardItem {
        try submitEvaluationLocked(
            id: id,
            rating: rating,
            note: note,
            evaluationId: evaluationId,
            source: source
        ).item
    }

    private func fetchItemByIdLocked(_ idStr: String, on handle: OpaquePointer? = nil) -> ClipboardItem? {
        guard let db = handle ?? db else { return nil }
        var f: OpaquePointer?
        let fetchSQL = """
        SELECT id, timestamp, type, content_hash, text_content, file_urls, url, html_content, source_app, ocr_text,
               \(Self.listTailSQL)
        FROM clipboard_items WHERE id = ? LIMIT 1;
        """
        var out: ClipboardItem?
        if sqlite3_prepare_v2(db, fetchSQL, -1, &f, nil) == SQLITE_OK {
            bindText(f, 1, idStr)
            if sqlite3_step(f) == SQLITE_ROW {
                out = rowToItem(stmt: f)
            }
        }
        sqlite3_finalize(f)
        return out
    }

    func fetchEvaluations(itemId: UUID, limit: Int = 50, completion: @escaping ([[String: Any]]) -> Void) {
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let lim = max(1, min(limit, 200))
            let sql = """
            SELECT id, item_id, content_hash, ts, rating, note, source
            FROM user_evaluations WHERE item_id = ?
            ORDER BY ts DESC LIMIT ?;
            """
            var stmt: OpaquePointer?
            var rows: [[String: Any]] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                self.bindText(stmt, 1, itemId.uuidString)
                sqlite3_bind_int(stmt, 2, Int32(lim))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    var row: [String: Any] = [:]
                    row["id"] = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                    row["itemId"] = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                    row["contentHash"] = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                    let ets = sqlite3_column_double(stmt, 3)
                    row["ts"] = ets
                    row["timeLocal"] = ClipTimeFormat.displayWall(unix: ets)
                    if sqlite3_column_type(stmt, 4) != SQLITE_NULL {
                        row["rating"] = sqlite3_column_double(stmt, 4)
                    }
                    if sqlite3_column_type(stmt, 5) != SQLITE_NULL {
                        row["note"] = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
                    }
                    row["source"] = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""
                    rows.append(row)
                }
            }
            sqlite3_finalize(stmt)
            DispatchQueue.main.async { completion(rows) }
        }
    }

    // MARK: - Compose (authored notes; not capture)

    func saveComposeNote(
        id: UUID?,
        title: String?,
        body: String,
        refId: String?,
        parentHash: String? = nil,
        source: String = "web",
        merge: Bool = true,
        completion: @escaping (ComposeNotes.SaveResult?, String?) -> Void
    ) {
        dbQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(nil, "internal") }
                return
            }
            do {
                let item = try self.saveComposeNoteLocked(
                    id: id, title: title, body: body, refId: refId, parentHash: parentHash, source: source, merge: merge
                )
                DispatchQueue.main.async { completion(item, nil) }
            } catch {
                DispatchQueue.main.async { completion(nil, error.localizedDescription) }
            }
        }
    }

    enum ComposeError: LocalizedError {
        case empty
        case notANote
        case missing
        case engine
        /// Agent merge=false path: CAS base is stale; carries the live hash for rebase.
        case casConflict(currentHash: String)
        /// merge=false 且新正文看起来是 plain 投影：会抹掉结构，拒绝并提示传 markdown。
        case plainOverMarkdown
        var errorDescription: String? {
            switch self {
            case .empty: return "先写点什么"
            case .notANote: return "只能改自己写下的笔记"
            case .missing: return "笔记不存在"
            case .engine: return "笔记引擎写入失败，本次保存已取消（旧内容仍在）"
            case .casConflict: return "内容已被并行修改（CAS 冲突）"
            case .plainOverMarkdown:
                return "疑似传入纯文本：现有笔记有 markdown 结构，本次正文没有任何标记。"
                    + "请传 markdown（标题/列表/代码围栏）。确需降级为纯文本请带 force:true。"
            }
        }
        /// Machine-readable code for the agent API: "cas_conflict:<currentHash>".
        var agentCode: String? {
            switch self {
            case .casConflict(let hash): return "cas_conflict:\(hash)"
            case .plainOverMarkdown: return "markdown_expected"
            default: return nil
            }
        }
    }

    @discardableResult
    func saveComposeNoteLocked(
        id existingId: UUID?,
        title: String?,
        body rawBody: String,
        refId: String?,
        parentHash: String? = nil,
        source: String,
        merge: Bool = true,
        force: Bool = false
    ) throws -> ComposeNotes.SaveResult {
        guard let db = db else { throw ComposeError.missing }
        let incoming = ComposeNotes.normalizedBody(title: title, body: rawBody)
        guard !incoming.isEmpty else { throw ComposeError.empty }
        let now = Date()
        let id: UUID
        let current: ClipboardItem?
        let isUpdate: Bool
        if let existingId {
            guard let row = fetchItemByIdLocked(existingId.uuidString, on: db) else {
                throw ComposeError.missing
            }
            guard row.type == .note else { throw ComposeError.notANote }
            id = existingId
            current = row
            isUpdate = true
        } else {
            id = UUID()
            current = nil
            isUpdate = false
        }
        // 写入门禁（2026-12-09 事故）：merge=false 的 agent 写入若把 plain 投影当 markdown，
        // 会静默抹掉全部结构。结构显著（≥5 行标记）且新正文零标记 → 拒绝。
        if isUpdate, !merge, !force, let current, let curBody = current.textContent,
           ComposeNotes.looksLikePlainOverMarkdown(current: curBody, incoming: rawBody) {
            throw ComposeError.plainOverMarkdown
        }
        // Agent merge=false：CAS 必须严格命中（parentHash == 当前 hash），否则拒绝并带回 live hash。
        // 用户路径（merge=true）不进这个分支，语义逐字节不变。
        if isUpdate, !merge, let current, let parentHash, !parentHash.isEmpty {
            if current.contentHash != parentHash {
                throw ComposeError.casConflict(currentHash: current.contentHash)
            }
        }
        let plan = planComposeWrite(
            noteId: id,
            incoming: incoming,
            parentHash: parentHash,
            current: current
        )
        let body = plan.body
        let hash = plan.hash
        let enginePrimary = NotebaseShadow.shared.isPrimary
        if enginePrimary {
            // Fail closed: the projection must never accept a body the engine
            // did not take, or the two would drift with no way to tell which is
            // right.
            let engineWrite = NotebaseShadow.shared.writePrimaryRepairing(
                id: id.uuidString,
                markdown: body,
                updatedAt: now
            )
            if engineWrite.repaired {
                // 自愈成功：引擎侧该篇状态被重建（坏 update 毒化整篇 → 一次性修复）
                fputs("[notebase] save self-repaired note=\(id.uuidString) chars=\(body.count)\n", stderr)
            }
            guard engineWrite.ok else {
                throw ComposeError.engine
            }
        }
        let refURL = ComposeNotes.refURL(from: refId)
        let keys = ComposeNotes.blobKeys(in: body)
        let keysJSON = (try? JSONSerialization.data(withJSONObject: keys)).flatMap { String(data: $0, encoding: .utf8) }

        if isUpdate {
            if current?.contentHash != hash || current?.textContent != body {
                let sql = """
                UPDATE clipboard_items SET
                    timestamp = ?, content_hash = ?, text_content = ?, url = ?, source_app = ?
                WHERE id = ? AND type = 'note';
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw ComposeError.missing }
                sqlite3_bind_double(stmt, 1, now.timeIntervalSince1970)
                bindText(stmt, 2, hash)
                bindText(stmt, 3, body)
                if let refURL { bindText(stmt, 4, refURL.absoluteString) } else { sqlite3_bind_null(stmt, 4) }
                bindText(stmt, 5, ComposeNotes.sourceApp)
                bindText(stmt, 6, id.uuidString)
                let rc = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
                guard rc == SQLITE_DONE, sqlite3_changes(db) > 0 else { throw ComposeError.missing }
            }
        } else {
            let item = ClipboardItem(
                id: id,
                timestamp: now,
                type: .note,
                contentHash: hash,
                textContent: body,
                url: refURL,
                sourceApp: ComposeNotes.sourceApp,
                firstSeenAt: now
            )
            guard insertNewItem(item, db: db) else { throw ComposeError.missing }
        }
        persistTextHash(
            id: id.uuidString,
            item: ClipboardItem(id: id, timestamp: now, type: .note, contentHash: hash, textContent: body)
        )
        upsertFTS(id: id.uuidString, text: body, ocr: nil, source: ComposeNotes.sourceApp, html: nil)
        // Tag projection (P1): same semantics as the web panel's extractNoteTags.
        refreshNoteTagsLocked(itemId: id.uuidString, body: body, ts: now.timeIntervalSince1970, on: db)
        // With the engine primary, per-save whole-body history is exactly what
        // the log+sessions replace; keep the table for legacy/rollback only.
        if !enginePrimary {
            insertComposeOpLocked(
                itemId: id.uuidString,
                ts: now.timeIntervalSince1970,
                title: title,
                body: body,
                refItemId: refId,
                blobKeys: keysJSON,
                source: source,
                parentHash: plan.parentHash,
                contentHash: hash
            )
        }
        _ = recordClipboardEvent(
            itemId: id.uuidString,
            contentHash: hash,
            eventTs: now,
            type: ClipboardType.note.rawValue,
            sourceApp: ComposeNotes.sourceApp,
            kind: isUpdate ? "compose_edit" : "compose",
            detail: isUpdate ? "edit" : "create"
        )
        _ = appendOperationLogSync(
            action: isUpdate ? "compose_edit" : "compose_create",
            itemId: id.uuidString,
            contentHash: hash,
            detail: "keys=\(keys.count)",
            source: source
        )
        touchLinkCountsForItem(id: id.uuidString, hash: hash)
        guard let out = fetchItemByIdLocked(id.uuidString, on: db) else { throw ComposeError.missing }
        return ComposeNotes.SaveResult(
            item: out,
            conflict: plan.conflict,
            merged: plan.merged,
            parentHash: plan.parentHash
        )
    }

    private struct ComposeWritePlan {
        var body: String
        var hash: String
        var parentHash: String?
        var conflict: Bool
        var merged: Bool
    }

    // MARK: - note tags (agent notes API, P1)

    struct AgentNoteRow {
        let item: ClipboardItem
        let tags: [String]
    }

    /// Agent 保存结果：CAS 冲突单独携带 live hash，不走 errorDescription 字符串。
    struct AgentSaveOutcome {
        let result: ComposeNotes.SaveResult?
        let casConflictHash: String?
        let message: String?
        /// 机器可读错误码（markdown_expected 等），供 agent 判断是否可重试。
        var code: String? = nil
    }

    /// Agent 写入：仍走 saveComposeNoteLocked 唯一管线，只是把 ComposeError
    /// 拆成结构化结果（casConflict 带回 live hash 供 rebase）。默认 merge=true 与用户路径一致。
    func saveAgentNote(
        id: UUID?,
        title: String?,
        body: String,
        refId: String?,
        parentHash: String?,
        merge: Bool,
        source: String,
        force: Bool = false,
        completion: @escaping (AgentSaveOutcome) -> Void
    ) {
        dbQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async {
                    completion(AgentSaveOutcome(result: nil, casConflictHash: nil, message: "internal"))
                }
                return
            }
            do {
                let r = try self.saveComposeNoteLocked(
                    id: id, title: title, body: body, refId: refId,
                    parentHash: parentHash, source: source, merge: merge, force: force
                )
                DispatchQueue.main.async {
                    completion(AgentSaveOutcome(result: r, casConflictHash: nil, message: nil))
                }
            } catch let e as ComposeError {
                switch e {
                case .casConflict(let hash):
                    DispatchQueue.main.async {
                        completion(AgentSaveOutcome(result: nil, casConflictHash: hash, message: nil))
                    }
                default:
                    DispatchQueue.main.async {
                        completion(AgentSaveOutcome(result: nil, casConflictHash: nil,
                                                    message: e.errorDescription ?? "error",
                                                    code: e.agentCode))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    completion(AgentSaveOutcome(result: nil, casConflictHash: nil, message: error.localizedDescription))
                }
            }
        }
    }

    /// 幂等台账：同 opId 已接受过 → 返回当时那篇（现状读）。
    func agentNoteOpLookup(_ opId: String, completion: @escaping (AgentNoteRow?) -> Void) {
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT item_id FROM agent_note_ops WHERE op_id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            bindText(stmt, 1, opId)
            var itemId: String?
            if sqlite3_step(stmt) == SQLITE_ROW {
                itemId = sqlite3_column_text(stmt, 0).map { String(cString: $0) }
            }
            sqlite3_finalize(stmt)
            guard let itemId, let uuid = UUID(uuidString: itemId) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            self.fetchAgentNote(id: uuid) { row, _ in
                completion(row)
            }
        }
    }

    /// 幂等台账登记（INSERT OR IGNORE；并发同 opId 只留一条）。
    /// 折叠：同一篇只保留最近 maxOpsPerItem 条，agent 高频写不无限堆账。
    func recordAgentNoteOp(_ opId: String, itemId: UUID, contentHash: String?) {
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "INSERT OR IGNORE INTO agent_note_ops (op_id, item_id, content_hash, ts) VALUES (?, ?, ?, ?);",
                -1, &stmt, nil
            ) == SQLITE_OK else { return }
            bindText(stmt, 1, opId)
            bindText(stmt, 2, itemId.uuidString)
            if let contentHash {
                bindText(stmt, 3, contentHash)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            // 同一篇保留最近 32 条；旧行折叠删除（含本次重放命中的旧 op）。
            execQuiet(
                """
                DELETE FROM agent_note_ops WHERE item_id = '\(itemId.uuidString)' AND op_id NOT IN
                (SELECT op_id FROM agent_note_ops WHERE item_id = '\(itemId.uuidString)' ORDER BY ts DESC LIMIT 32);
                """
            )
        }
    }

    /// One-time backfill of note_tags from existing notes.
    private func backfillNoteTags() {
        guard let db = db else { return }
        execQuiet("DELETE FROM note_tags;")
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT id, text_content, timestamp FROM clipboard_items WHERE type = 'note' AND deleted_at IS NULL;",
            -1, &stmt, nil
        ) == SQLITE_OK else { return }
        var rows: [(id: String, body: String, ts: Double)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idText = sqlite3_column_text(stmt, 0) else { continue }
            let id = String(cString: idText)
            let body = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            rows.append((id, body, sqlite3_column_double(stmt, 2)))
        }
        sqlite3_finalize(stmt)
        var insert: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "INSERT OR IGNORE INTO note_tags (item_id, tag, ts) VALUES (?, ?, ?);",
            -1, &insert, nil
        ) == SQLITE_OK else { return }
        var tagged = 0
        for row in rows {
            for tag in NoteTags.extract(from: row.body) {
                bindText(insert, 1, row.id)
                bindText(insert, 2, tag.lowercased())
                sqlite3_bind_double(insert, 3, row.ts)
                if sqlite3_step(insert) == SQLITE_DONE { tagged += 1 }
                sqlite3_reset(insert)
                sqlite3_clear_bindings(insert)
            }
        }
        sqlite3_finalize(insert)
        print("[DatabaseManager] note_tags backfill: \(tagged) tags over \(rows.count) notes")
    }

    /// Save-time projection refresh. Lowercase; empty body clears all tags.
    @discardableResult
    func refreshNoteTagsLocked(itemId: String, body: String?, ts: Double, on handle: OpaquePointer?) -> Bool {
        guard let db = handle else { return false }
        var del: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM note_tags WHERE item_id = ?;", -1, &del, nil) == SQLITE_OK else { return false }
        bindText(del, 1, itemId)
        sqlite3_step(del)
        sqlite3_finalize(del)
        guard let body, !body.isEmpty else { return true }
        var insert: OpaquePointer?
        guard sqlite3_prepare_v2(
            db, "INSERT OR IGNORE INTO note_tags (item_id, tag, ts) VALUES (?, ?, ?);", -1, &insert, nil
        ) == SQLITE_OK else { return false }
        for tag in NoteTags.extract(from: body) {
            bindText(insert, 1, itemId)
            bindText(insert, 2, tag.lowercased())
            sqlite3_bind_double(insert, 3, ts)
            sqlite3_step(insert)
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
        }
        sqlite3_finalize(insert)
        return true
    }

    private func noteTagsLocked(itemId: String, on handle: OpaquePointer?) -> [String] {
        guard let db = handle else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT tag FROM note_tags WHERE item_id = ? ORDER BY tag;", -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        bindText(stmt, 1, itemId)
        var tags: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            tags.append(String(cString: sqlite3_column_text(stmt, 0)))
        }
        sqlite3_finalize(stmt)
        return tags
    }

    /// Same SELECT shape as the FTS list (rowToItem-compatible), without FTS.
    private func agentNoteSelectSQL(where clauses: [String]) -> String {
        """
        SELECT c.id, c.timestamp, c.type, c.content_hash, c.text_content, c.file_urls, c.url, \(Self.listHtmlSQLAliased), c.source_app, c.ocr_text,
               \(Self.listTailSQLAliased), \(Self.listHtmlOmittedSQLAliased)
        FROM clipboard_items c
        WHERE \(clauses.joined(separator: " AND "))
        """
    }

    /// GET /api/notes — agent note list. q → FTS (note rows only), tag → note_tags,
    /// since → strictly newer than the unix ts. Newest first.
    func fetchAgentNotes(
        q: String?,
        tag: String?,
        since: Double?,
        limit: Int,
        completion: @escaping ([AgentNoteRow]?, String?) -> Void
    ) {
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else {
                DispatchQueue.main.async { completion(nil, "internal") }
                return
            }
            var clauses = ["c.type = 'note'", "c.deleted_at IS NULL"]
            var binds: [(OpaquePointer?, Int32) -> Void] = []
            if let tag = tag?.trimmingCharacters(in: .whitespaces), !tag.isEmpty {
                clauses.append("EXISTS (SELECT 1 FROM note_tags t WHERE t.item_id = c.id AND t.tag = ?)")
                binds.append { stmt, idx in self.bindText(stmt, idx, tag.lowercased()) }
            }
            if let since {
                clauses.append("c.timestamp > ?")
                binds.append { stmt, idx in sqlite3_bind_double(stmt, idx, since) }
            }
            var match: String?
            if let q = q?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                match = self.ftsMatchQuery(from: q)
                if match != nil {
                    clauses.append("c.id IN (SELECT id FROM clipboard_fts WHERE clipboard_fts MATCH ?)")
                }
            }
            var sql = self.agentNoteSelectSQL(where: clauses)
            sql += " ORDER BY c.timestamp DESC, c.id DESC LIMIT ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                DispatchQueue.main.async { completion(nil, String(cString: sqlite3_errmsg(db))) }
                return
            }
            var idx: Int32 = 1
            for bind in binds { bind(stmt, idx); idx += 1 }
            if let match {
                bindText(stmt, idx, match)
                idx += 1
            }
            sqlite3_bind_int(stmt, idx, Int32(min(max(limit, 1), 200)))
            var rows: [AgentNoteRow] = []
            var ids: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let item = self.rowToItem(stmt: stmt) {
                    rows.append(AgentNoteRow(item: item, tags: []))
                    ids.append(item.id.uuidString)
                }
            }
            sqlite3_finalize(stmt)
            // One grouped tag lookup keeps this off the per-row query path.
            var tagsByItem: [String: [String]] = [:]
            if !ids.isEmpty {
                let placeholders = ids.map { _ in "?" }.joined(separator: ",")
                let tagSQL = "SELECT item_id, tag FROM note_tags WHERE item_id IN (\(placeholders)) ORDER BY item_id, tag;"
                var tstmt: OpaquePointer?
                if sqlite3_prepare_v2(db, tagSQL, -1, &tstmt, nil) == SQLITE_OK {
                    for (i, id) in ids.enumerated() { bindText(tstmt, Int32(i + 1), id) }
                    while sqlite3_step(tstmt) == SQLITE_ROW {
                        let itemId = String(cString: sqlite3_column_text(tstmt, 0))
                        tagsByItem[itemId, default: []].append(String(cString: sqlite3_column_text(tstmt, 1)))
                    }
                    sqlite3_finalize(tstmt)
                }
            }
            let out = rows.map { row in AgentNoteRow(item: row.item, tags: tagsByItem[row.item.id.uuidString] ?? []) }
            DispatchQueue.main.async { completion(out, nil) }
        }
    }

    /// GET /api/notes/{id} — single note + tags.
    func fetchAgentNote(id: UUID, completion: @escaping (AgentNoteRow?, String?) -> Void) {
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else {
                DispatchQueue.main.async { completion(nil, "internal") }
                return
            }
            let clauses = ["c.type = 'note'", "c.deleted_at IS NULL", "c.id = ?"]
            var sql = self.agentNoteSelectSQL(where: clauses)
            sql += " LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                DispatchQueue.main.async { completion(nil, "笔记不存在") }
                return
            }
            bindText(stmt, 1, id.uuidString)
            var row: AgentNoteRow?
            if sqlite3_step(stmt) == SQLITE_ROW, let item = self.rowToItem(stmt: stmt) {
                row = AgentNoteRow(item: item, tags: self.noteTagsLocked(itemId: id.uuidString, on: db))
            }
            sqlite3_finalize(stmt)
            DispatchQueue.main.async {
                completion(row, row == nil ? "笔记不存在" : nil)
            }
        }
    }

    /// GET /api/notes/{id}/related — 推荐：用本篇 tags 作 FTS 词（AND 语义），
    /// 排除自身与已链接对端，时间倒序。纯增量读端点，无用户面影响。
    func fetchAgentNoteRelated(id: UUID, limit: Int, completion: @escaping (AgentNoteRow?, [AgentNoteRow]?, String?) -> Void) {
        fetchAgentNote(id: id) { [weak self] row, err in
            guard let self else { return }
            guard let row else {
                DispatchQueue.main.async { completion(nil, nil, err ?? "笔记不存在") }
                return
            }
            let tags = row.tags
            guard !tags.isEmpty else {
                DispatchQueue.main.async { completion(row, [], nil) }
                return
            }
            self.fetchAgentNotes(q: tags.joined(separator: " "), tag: nil, since: nil, limit: 30) { candidates, qerr in
                guard let candidates else {
                    DispatchQueue.main.async { completion(row, nil, qerr ?? "internal") }
                    return
                }
                self.fetchAgentNoteLinks(id: id, kind: nil) { view, _ in
                    let linkedPeers = Set((view?.outgoing ?? []).map { $0.peer.id }
                        + (view?.backlinks ?? []).map { $0.peer.id })
                    let me = id.uuidString
                    let related = candidates
                        .filter { $0.item.id.uuidString != me && !linkedPeers.contains($0.item.id.uuidString) }
                        .prefix(limit)
                        .map { AgentNoteRow(item: $0.item, tags: $0.tags) }
                    DispatchQueue.main.async { completion(row, Array(related), nil) }
                }
            }
        }
    }

    /// GET /api/notes/tags — counts over live notes.
    func fetchAgentNoteTags(completion: @escaping ([[String: Any]]?, String?) -> Void) {
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else {
                DispatchQueue.main.async { completion(nil, "internal") }
                return
            }
            let sql = """
            SELECT t.tag, COUNT(*) AS n
            FROM note_tags t
            JOIN clipboard_items c ON c.id = t.item_id AND c.deleted_at IS NULL
            GROUP BY t.tag
            ORDER BY n DESC, t.tag ASC
            LIMIT 200;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                DispatchQueue.main.async { completion(nil, String(cString: sqlite3_errmsg(db))) }
                return
            }
            var tags: [[String: Any]] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                tags.append(["tag": String(cString: sqlite3_column_text(stmt, 0)), "count": Int(sqlite3_column_int(stmt, 1))])
            }
            sqlite3_finalize(stmt)
            DispatchQueue.main.async { completion(tags, nil) }
        }
    }

    // MARK: - agent note links (agent notes API, P3a)

    /// 链接对端的 head 形状（轻）：id/type/preview/timestamp。
    struct AgentLinkPeerHead {
        let id: String
        let type: String
        let preview: String?
        let timestamp: Double
    }

    struct AgentLinkEdge {
        let kind: String
        let pairKey: String
        let peer: AgentLinkPeerHead
    }

    struct AgentNoteLinkView {
        let outgoing: [AgentLinkEdge]
        let backlinks: [AgentLinkEdge]
    }

    private func agentLinkEdgeHead(
        stmt: OpaquePointer?,
        textCol: Int32,
        base: Int32
    ) -> AgentLinkPeerHead? {
        guard let idText = sqlite3_column_text(stmt, base) else { return nil }
        let type = sqlite3_column_text(stmt, base + 1).map { String(cString: $0) } ?? ""
        let preview = sqlite3_column_text(stmt, textCol).map { String(cString: $0) }
        return AgentLinkPeerHead(
            id: String(cString: idText),
            type: type,
            preview: preview?.prefix(200).description,
            timestamp: sqlite3_column_double(stmt, base + 3)
        )
    }

    /// 同一 SELECT 取出链与回链：pair_key 唯一，投影与用户 UI 共用 clip_links。
    private func agentLinkEdges(
        direction: String,
        itemId: String,
        kind: String?,
        on db: OpaquePointer?
    ) -> [AgentLinkEdge] {
        // direction="out": l.from_item_id = 我，对端在 to；"back": l.to_item_id = 我，对端在 from。
        let joinCol = direction == "out" ? "l.to_item_id" : "l.from_item_id"
        let myCol = direction == "out" ? "l.from_item_id" : "l.to_item_id"
        var sql = """
        SELECT l.kind, l.pair_key, c.id, c.type, c.text_content, c.timestamp
        FROM clip_links l
        JOIN clipboard_items c ON c.id = \(joinCol) AND c.deleted_at IS NULL
        WHERE \(myCol) = ?
        """
        if let kind {
            sql += " AND l.kind = ?"
        }
        sql += "\n ORDER BY l.updated_at DESC\n LIMIT 100;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        bindText(stmt, 1, itemId)
        if let kind {
            bindText(stmt, 2, kind)
        }
        var edges: [AgentLinkEdge] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let kind = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "related"
            let pairKey = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            // c.id 在 col2，text_content 在 col4，timestamp 在 col5。
            guard let peer = agentLinkEdgeHead(stmt: stmt, textCol: 4, base: 2) else { continue }
            edges.append(AgentLinkEdge(kind: kind, pairKey: pairKey, peer: peer))
        }
        sqlite3_finalize(stmt)
        return edges
    }

    /// GET /api/notes/{id}/links + /backlinks — 有向读：出链与回链分开，可选 ?kind= 过滤。
    func fetchAgentNoteLinks(id: UUID, kind: String?, completion: @escaping (AgentNoteLinkView?, String?) -> Void) {
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else {
                DispatchQueue.main.async { completion(nil, "internal") }
                return
            }
            let clauses = ["c.type = 'note'", "c.deleted_at IS NULL", "c.id = ?"]
            var sql = self.agentNoteSelectSQL(where: clauses)
            sql += " LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                DispatchQueue.main.async { completion(nil, "笔记不存在") }
                return
            }
            bindText(stmt, 1, id.uuidString)
            let exists = sqlite3_step(stmt) == SQLITE_ROW
            sqlite3_finalize(stmt)
            guard exists else {
                DispatchQueue.main.async { completion(nil, "笔记不存在") }
                return
            }
            let view = AgentNoteLinkView(
                outgoing: self.agentLinkEdges(direction: "out", itemId: id.uuidString, kind: kind, on: db),
                backlinks: self.agentLinkEdges(direction: "back", itemId: id.uuidString, kind: kind, on: db)
            )
            DispatchQueue.main.async { completion(view, nil) }
        }
    }

    private func planComposeWrite(
        noteId: UUID,
        incoming: String,
        parentHash: String?,
        current: ClipboardItem?
    ) -> ComposeWritePlan {
        let newHash = ComposeNotes.contentHash(id: noteId, body: incoming)
        guard let current, let currentBody = current.textContent else {
            return ComposeWritePlan(body: incoming, hash: newHash, parentHash: nil, conflict: false, merged: false)
        }
        let currentHash = current.contentHash
        if newHash == currentHash || incoming == currentBody {
            return ComposeWritePlan(
                body: currentBody,
                hash: currentHash,
                parentHash: parentHash ?? currentHash,
                conflict: ComposeMerge.hasConflictMarkers(currentBody),
                merged: false
            )
        }
        let baseHash = parentHash ?? currentHash
        if baseHash == currentHash {
            return ComposeWritePlan(
                body: incoming,
                hash: newHash,
                parentHash: currentHash,
                conflict: ComposeMerge.hasConflictMarkers(incoming),
                merged: false
            )
        }
        if let base = lookupComposeBody(itemId: current.id.uuidString, hash: baseHash, noteId: noteId) {
            let r = ComposeMerge.threeWay(base: base, a: currentBody, b: incoming)
            return ComposeWritePlan(
                body: r.body,
                hash: ComposeNotes.contentHash(id: noteId, body: r.body),
                parentHash: baseHash,
                conflict: r.conflict,
                merged: r.body != incoming
            )
        }
        // Missing parent snapshot must not wrap two whole notes (incident: 1.2M nested <<<<<<<).
        let r = ComposeMerge.threeWay(base: "", a: currentBody, b: incoming)
        return ComposeWritePlan(
            body: r.body,
            hash: ComposeNotes.contentHash(id: noteId, body: r.body),
            parentHash: baseHash,
            conflict: r.conflict,
            merged: true
        )
    }

    /// Nested `<<<<<<<` wraps from `both()` of an already-conflicted note. Do not bump timestamp.
    @discardableResult
    private func repairExplodedComposeNotesLocked() -> Int {
        guard let db else { return 0 }
        let sql = """
        SELECT id, text_content FROM clipboard_items
        WHERE type = 'note' AND deleted_at IS NULL AND text_content LIKE '%<<<<<<< %';
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        var rows: [(String, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let body = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            if !id.isEmpty { rows.append((id, body)) }
        }
        sqlite3_finalize(stmt)
        var n = 0
        for (idStr, body) in rows {
            guard ComposeMerge.isExploded(body), let uuid = UUID(uuidString: idStr) else { continue }
            let r = ComposeMerge.flatten(body)
            if r.body.isEmpty || r.body == body { continue }
            if r.body.count >= body.count { continue }
            let hash = ComposeNotes.contentHash(id: uuid, body: r.body)
            let upd = "UPDATE clipboard_items SET content_hash = ?, text_content = ? WHERE id = ? AND type = 'note';"
            var us: OpaquePointer?
            guard sqlite3_prepare_v2(db, upd, -1, &us, nil) == SQLITE_OK else { continue }
            bindText(us, 1, hash)
            bindText(us, 2, r.body)
            bindText(us, 3, idStr)
            let rc = sqlite3_step(us)
            sqlite3_finalize(us)
            guard rc == SQLITE_DONE, sqlite3_changes(db) > 0 else { continue }
            upsertFTS(id: idStr, text: r.body, ocr: nil, source: ComposeNotes.sourceApp, html: nil)
            persistTextHash(
                id: idStr,
                item: ClipboardItem(id: uuid, timestamp: Date(), type: .note, contentHash: hash, textContent: r.body)
            )
            n += 1
        }
        return n
    }

    private func lookupComposeBody(itemId: String, hash: String, noteId: UUID) -> String? {
        if let cur = fetchItemByIdLocked(itemId, on: db), cur.contentHash == hash {
            return cur.textContent
        }
        guard let db else { return nil }
        let sql = """
        SELECT body, content_hash FROM compose_ops
        WHERE item_id = ?
        ORDER BY ts DESC
        LIMIT 512;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, itemId)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let body = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let stored = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            if stored == hash { return body }
            if ComposeNotes.contentHash(id: noteId, body: body) == hash { return body }
        }
        return nil
    }

    private func insertComposeOpLocked(
        itemId: String,
        ts: Double,
        title: String?,
        body: String,
        refItemId: String?,
        blobKeys: String?,
        source: String,
        parentHash: String? = nil,
        contentHash: String? = nil
    ) {
        guard let db = db else { return }
        let sql = """
        INSERT OR IGNORE INTO compose_ops (
            id, item_id, ts, title, body, ref_item_id, blob_keys, source, parent_hash, content_hash
        )
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, UUID().uuidString)
        bindText(stmt, 2, itemId)
        sqlite3_bind_double(stmt, 3, ts)
        bindText(stmt, 4, title)
        bindText(stmt, 5, body)
        bindText(stmt, 6, refItemId)
        bindText(stmt, 7, blobKeys)
        bindText(stmt, 8, source)
        bindText(stmt, 9, parentHash)
        bindText(stmt, 10, contentHash)
        _ = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    @discardableResult
    func applySyncComposeLocked(
        id: UUID,
        opId: String,
        timestamp: Date,
        contentHash: String,
        body: String,
        refURLString: String?,
        blobKeysJSON: String?,
        source: String,
        parentHash: String? = nil
    ) -> Bool {
        guard let db = db else { return false }
        let incoming = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !incoming.isEmpty else { return false }
        if let existing = fetchItemByIdLocked(id.uuidString, on: db), existing.type != .note {
            return false
        }
        var body = incoming
        var contentHash = contentHash
        if rowExists(id: id.uuidString) {
            let existing = fetchItemByIdLocked(id.uuidString, on: db)
            let currentBody = existing?.textContent ?? ""
            let currentHash = existing?.contentHash ?? ""
            let incomingHash = contentHash.isEmpty
                ? ComposeNotes.contentHash(id: id, body: incoming)
                : contentHash
            if incomingHash != currentHash && incoming != currentBody {
                // Idle replica of a single writer: sequential autosaves are a log,
                // not two-machine forks. threeWay/both here nested <<<<<<< into 1.2M notes.
                if timestamp >= (existing?.timestamp ?? .distantPast) {
                    body = incoming
                    contentHash = incomingHash
                } else {
                    body = currentBody
                    contentHash = currentHash
                }
            }
            // Synced compose ops must land in the engine too, or a primary
            // engine serves stale markdown while clipflow holds the truth —
            // the exact drift the fail-closed user path exists to prevent.
            // Engine-first, fail closed: a refused write fails the op and the
            // pull retries it (compose is not an idempotent success).
            if NotebaseShadow.shared.isPrimary {
                guard NotebaseShadow.shared.writePrimary(
                    id: id.uuidString,
                    markdown: body,
                    updatedAt: timestamp
                ) else {
                    print("[Sync] compose engine write refused \(id.uuidString)")
                    return false
                }
            }
            let sql = """
            UPDATE clipboard_items SET
                timestamp = MAX(timestamp, ?), content_hash = ?, text_content = ?, url = COALESCE(?, url),
                source_app = ?, type = 'note'
            WHERE id = ? AND type = 'note';
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
            sqlite3_bind_double(stmt, 1, timestamp.timeIntervalSince1970)
            bindText(stmt, 2, contentHash)
            bindText(stmt, 3, body)
            bindText(stmt, 4, refURLString)
            bindText(stmt, 5, ComposeNotes.sourceApp)
            bindText(stmt, 6, id.uuidString)
            let rc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard rc == SQLITE_DONE else { return false }
        } else {
            let url = refURLString.flatMap { URL(string: $0) }
            let item = ClipboardItem(
                id: id,
                timestamp: timestamp,
                type: .note,
                contentHash: contentHash,
                textContent: body,
                url: url,
                sourceApp: ComposeNotes.sourceApp,
                firstSeenAt: timestamp
            )
            guard insertNewItem(item, db: db) else { return false }
        }
        upsertFTS(id: id.uuidString, text: body, ocr: nil, source: ComposeNotes.sourceApp, html: nil)
        // Tag projection parity with saveComposeNoteLocked: notes arriving via sync
        // must refresh note_tags too, or agent-written tags only exist on the writer.
        refreshNoteTagsLocked(
            itemId: id.uuidString,
            body: body,
            ts: timestamp.timeIntervalSince1970,
            on: db
        )
        // Agent 归因透传：cc 侧 agent 写入在 mac oplog 留 agent:<name>；
        // 普通设备同步不落（避免每条笔记一条 oplog 噪声）。
        if source.hasPrefix("agent:") {
            _ = appendOperationLogSync(
                action: "compose_create",
                itemId: id.uuidString,
                contentHash: contentHash,
                detail: "via sync",
                source: source
            )
        }
        let sql = """
        INSERT OR IGNORE INTO compose_ops (
            id, item_id, ts, title, body, ref_item_id, blob_keys, source, parent_hash, content_hash
        )
        VALUES (?, ?, ?, NULL, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, opId)
            bindText(stmt, 2, id.uuidString)
            sqlite3_bind_double(stmt, 3, timestamp.timeIntervalSince1970)
            bindText(stmt, 4, body)
            bindText(stmt, 5, ComposeNotes.refId(from: refURLString.flatMap { URL(string: $0) }))
            bindText(stmt, 6, blobKeysJSON)
            bindText(stmt, 7, source)
            bindText(stmt, 8, parentHash)
            bindText(stmt, 9, contentHash)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        touchLinkCountsForItem(id: id.uuidString, hash: contentHash)
        return true
    }

    // MARK: - Web archive (manual, useful-first)

    /// Persist readable archive onto an existing clip. Capture URL/hash stays immutable.
    /// Derived field only — capture image bytes stay immutable.
    func updateOCR(id: UUID, text: String?) {
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else { return }
            let sql = "UPDATE clipboard_items SET ocr_text = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            if let text {
                self.bindText(stmt, 1, text)
            } else {
                sqlite3_bind_null(stmt, 1)
            }
            self.bindText(stmt, 2, id.uuidString)
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            var t: String?
            var s: String?
            var h: String?
            var q: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT text_content, source_app, html_content FROM clipboard_items WHERE id = ?;",
                -1, &q, nil
            ) == SQLITE_OK {
                self.bindText(q, 1, id.uuidString)
                if sqlite3_step(q) == SQLITE_ROW {
                    t = sqlite3_column_text(q, 0).map { String(cString: $0) }
                    s = sqlite3_column_text(q, 1).map { String(cString: $0) }
                    h = sqlite3_column_text(q, 2).map { String(cString: $0) }
                }
            }
            sqlite3_finalize(q)
            self.upsertFTS(id: id.uuidString, text: t, ocr: text, source: s, html: h)
        }
    }

    struct OCRSyncPayload {
        let id: UUID
        let hash: String
        let ocr: String
        let typeRaw: String
        let sourceApp: String?
    }

    /// Capture-clock for an existing row. OCR follow-up trx must reuse this, never Date().
    func captureTimestampLocked(id: String) -> Double? {
        guard let db = db else { return nil }
        var stmt: OpaquePointer?
        defer { if stmt != nil { sqlite3_finalize(stmt) } }
        guard sqlite3_prepare_v2(db, "SELECT timestamp FROM clipboard_items WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_double(stmt, 0)
    }

    /// Sync queue reads the saved daily counter before publishing a capture.
    func captureCopyCountLocked(id: String) -> Int {
        guard let db else { return 1 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COALESCE(copy_count, 1) FROM clipboard_items WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return 1 }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 1 }
        return max(1, Int(sqlite3_column_int(stmt, 0)))
    }

    /// Sync-queue helper: every alive row that already has OCR text. Call on `dbQueue`.
    func listOCRPayloadsForSyncLocked() -> [OCRSyncPayload] {
        guard let db = db else { return [] }
        let sql = """
        SELECT id, content_hash, ocr_text, type, source_app
        FROM clipboard_items
        WHERE deleted_at IS NULL
          AND ocr_text IS NOT NULL AND length(ocr_text) > 0
          AND content_hash IS NOT NULL AND length(content_hash) > 0
        ORDER BY timestamp ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [OCRSyncPayload] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idStr = sqlite3_column_text(stmt, 0).map { String(cString: $0) }
            let hash = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let ocr = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            let typeRaw = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ClipboardType.image.rawValue
            let sourceApp = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
            guard let idStr, let uuid = UUID(uuidString: idStr),
                  let hash, !hash.isEmpty,
                  let ocr else { continue }
            let text = ocr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            out.append(OCRSyncPayload(id: uuid, hash: hash, ocr: text, typeRaw: typeRaw, sourceApp: sourceApp))
        }
        return out
    }

    func listImageHashes(limit: Int = 40, completion: @escaping ([(id: UUID, hash: String)]) -> Void) {
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            var out: [(UUID, String)] = []
            let sql = """
            SELECT id, content_hash FROM clipboard_items
            WHERE type = 'image' AND deleted_at IS NULL
            ORDER BY timestamp DESC LIMIT ?;
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let idStr = sqlite3_column_text(stmt, 0).map { String(cString: $0) }
                    let hash = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                    if let idStr, let uuid = UUID(uuidString: idStr), let hash, !hash.isEmpty {
                        out.append((uuid, hash))
                    }
                }
            }
            sqlite3_finalize(stmt)
            DispatchQueue.main.async { completion(out) }
        }
    }

    func fetchItem(id: UUID, completion: @escaping (ClipboardItem?) -> Void) {
        performRead { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let item = self.fetchItemByIdLocked(id.uuidString, on: self.readDB ?? self.db)
            DispatchQueue.main.async { completion(item) }
        }
    }

    /// Batch hydrate by id — one queue hop for a page of omitted HTML bodies.
    /// Uses the full `html_content` column, never the list cap.
    func fetchItems(ids: [UUID], completion: @escaping ([ClipboardItem]) -> Void) {
        performRead { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let handle = self.readDB ?? self.db
            var items: [ClipboardItem] = []
            items.reserveCapacity(ids.count)
            for id in ids {
                if let item = self.fetchItemByIdLocked(id.uuidString, on: handle) {
                    items.append(item)
                }
            }
            DispatchQueue.main.async { completion(items) }
        }
    }

    /// Exact `content_hash` locator. Does **not** fall back to `text_hash`.
    func fetchItemByContentHash(_ hash: String, completion: @escaping (ClipboardItem?) -> Void) {
        let h = hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        performRead { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let ok = h.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
            let id = ok ? self.findIdByContentHash(h) : nil
            let item = id.flatMap { self.fetchItemByIdLocked($0, on: self.readDB ?? self.db) }
            DispatchQueue.main.async { completion(item) }
        }
    }

    /// Pin / unpin a card. Projection only — capture payload unchanged.
    func setPinned(id: UUID, pinned: Bool, completion: @escaping (ClipboardItem?) -> Void) {
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let idStr = id.uuidString
            let sql = "UPDATE clipboard_items SET pinned_at = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            if pinned {
                sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            } else {
                sqlite3_bind_null(stmt, 1)
            }
            self.bindText(stmt, 2, idStr)
            let rc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard rc == SQLITE_DONE, sqlite3_changes(db) > 0 else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            _ = self.appendOperationLogSync(
                action: pinned ? "pin" : "unpin",
                itemId: idStr,
                contentHash: nil,
                detail: nil,
                source: "web"
            )
            let item = self.fetchItemByIdLocked(idStr)
            DispatchQueue.main.async { completion(item) }
        }
    }

    func lookupShare(token: String) -> ShareLinks.Record? {
        var rec: ShareLinks.Record?
        performReadSync {
            rec = self.lookupShareLocked(token: token)
        }
        return rec
    }

    func createOrGetShare(item: ClipboardItem, completion: @escaping (ShareLinks.Record?) -> Void) {
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let idStr = item.id.uuidString
            if let existing = self.lookupActiveShareLocked(itemId: idStr) {
                DispatchQueue.main.async { completion(existing) }
                return
            }
            let built = self.buildShareSnapshotLocked(item: item)
            let token = ShareLinks.newToken()
            let now = Date().timeIntervalSince1970
            let keysJSON: String
            if let data = try? JSONSerialization.data(withJSONObject: built.keys),
               let s = String(data: data, encoding: .utf8) {
                keysJSON = s
            } else {
                keysJSON = "[]"
            }
            let sql = """
            INSERT INTO share_links(token, item_id, kind, created_at, snapshot_title, snapshot_body, snapshot_type, archive_sha, blob_keys)
            VALUES(?,?,?,?,?,?,?,?,?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            self.bindText(stmt, 1, token)
            self.bindText(stmt, 2, idStr)
            self.bindText(stmt, 3, built.kind)
            sqlite3_bind_double(stmt, 4, now)
            self.bindText(stmt, 5, built.title)
            self.bindText(stmt, 6, built.body)
            self.bindText(stmt, 7, item.type.rawValue)
            if let sha = built.archiveSha { self.bindText(stmt, 8, sha) } else { sqlite3_bind_null(stmt, 8) }
            self.bindText(stmt, 9, keysJSON)
            let rc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard rc == SQLITE_DONE else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            _ = self.appendOperationLogSync(
                action: "share",
                itemId: idStr,
                contentHash: nil,
                detail: built.kind,
                source: "web"
            )
            let rec = ShareLinks.Record(
                token: token,
                itemId: idStr,
                kind: built.kind,
                createdAt: now,
                snapshotTitle: built.title,
                snapshotBody: built.body,
                snapshotType: item.type.rawValue,
                archiveSha: built.archiveSha,
                blobKeys: built.keys
            )
            DispatchQueue.main.async { completion(rec) }
        }
    }

    func revokeShares(itemId: UUID, completion: @escaping (Int) -> Void) {
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else {
                DispatchQueue.main.async { completion(0) }
                return
            }
            let sql = "UPDATE share_links SET revoked_at = ? WHERE item_id = ? AND revoked_at IS NULL;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                DispatchQueue.main.async { completion(0) }
                return
            }
            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            self.bindText(stmt, 2, itemId.uuidString)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            let n = Int(sqlite3_changes(db))
            if n > 0 {
                _ = self.appendOperationLogSync(
                    action: "share_revoke",
                    itemId: itemId.uuidString,
                    contentHash: nil,
                    detail: String(n),
                    source: "web"
                )
            }
            DispatchQueue.main.async { completion(n) }
        }
    }

    private func lookupShareLocked(token: String) -> ShareLinks.Record? {
        guard let db = readDB ?? db else { return nil }
        let sql = """
        SELECT token, item_id, kind, created_at, snapshot_title, snapshot_body, snapshot_type, archive_sha, blob_keys
        FROM share_links WHERE token = ? AND revoked_at IS NULL LIMIT 1;
        """
        var stmt: OpaquePointer?
        var rec: ShareLinks.Record?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, token)
            if sqlite3_step(stmt) == SQLITE_ROW {
                rec = shareRow(stmt)
            }
        }
        sqlite3_finalize(stmt)
        return rec
    }

    private func lookupActiveShareLocked(itemId: String) -> ShareLinks.Record? {
        guard let db = db else { return nil }
        let sql = """
        SELECT token, item_id, kind, created_at, snapshot_title, snapshot_body, snapshot_type, archive_sha, blob_keys
        FROM share_links WHERE item_id = ? AND revoked_at IS NULL ORDER BY created_at DESC LIMIT 1;
        """
        var stmt: OpaquePointer?
        var rec: ShareLinks.Record?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, itemId)
            if sqlite3_step(stmt) == SQLITE_ROW {
                rec = shareRow(stmt)
            }
        }
        sqlite3_finalize(stmt)
        return rec
    }

    private func shareRow(_ stmt: OpaquePointer?) -> ShareLinks.Record? {
        guard let stmt else { return nil }
        func col(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        let keysRaw = col(8)
        var keys: [String] = []
        if let data = keysRaw.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [String] {
            keys = arr
        }
        let sha = col(7)
        return ShareLinks.Record(
            token: col(0),
            itemId: col(1),
            kind: col(2),
            createdAt: sqlite3_column_double(stmt, 3),
            snapshotTitle: col(4),
            snapshotBody: col(5),
            snapshotType: col(6),
            archiveSha: sha.isEmpty ? nil : sha,
            blobKeys: keys
        )
    }

    private func buildShareSnapshotLocked(item: ClipboardItem) -> (kind: String, title: String, body: String, archiveSha: String?, keys: [String]) {
        let title: String
        if item.type == .note {
            let raw = item.textContent ?? ""
            title = raw.split(whereSeparator: \.isNewline).first.map { line in
                var s = String(line)
                if s.hasPrefix("# ") { s = String(s.dropFirst(2)) }
                return s.trimmingCharacters(in: .whitespaces)
            } ?? "笔记"
            let keys = ComposeNotes.blobKeys(in: raw)
            return ("note", title.isEmpty ? "笔记" : title, raw, nil, keys)
        }
        var archiveSha: String?
        var archiveHTML: String?
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT archive_html_sha, archive_html FROM clipboard_items WHERE id = ?;",
            -1, &stmt, nil
        ) == SQLITE_OK {
            bindText(stmt, 1, item.id.uuidString)
            if sqlite3_step(stmt) == SQLITE_ROW {
                archiveSha = sqlite3_column_text(stmt, 0).map { String(cString: $0) }
                archiveHTML = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            }
        }
        sqlite3_finalize(stmt)
        var html: String?
        if let sha = archiveSha, !sha.isEmpty, let data = readBlobFile(hash: sha) {
            html = String(data: data, encoding: .utf8)
        }
        if html == nil || (html?.count ?? 0) < 40 { html = archiveHTML }
        if let html, html.count > 40 {
            var keys = ArchiveBlobClosure.refs(inHTML: html)
            if let sha = archiveSha, !sha.isEmpty, !keys.contains(sha) { keys.insert(sha, at: 0) }
            let t = (item.textContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return ("archive", t.isEmpty ? "归档" : String(t.prefix(80)), html, archiveSha, keys)
        }
        let body = item.textContent ?? item.ocrText ?? ""
        let t = body.split(whereSeparator: \.isNewline).first.map(String.init) ?? "卡片"
        return ("clip", String(t.prefix(80)), body, nil, [])
    }

    func applyWebArchive(
        id: UUID,
        html: String,
        textSnippet: String,
        title: String,
        metaJSON: String,
        completion: ((Bool) -> Void)? = nil
    ) {
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let idStr = id.uuidString
            let archiveT0 = DispatchTime.now().uptimeNanoseconds
            let htmlData = Data(html.utf8)
            let sha = SHA256.hash(data: htmlData).map { String(format: "%02x", $0) }.joined()
            _ = self.writeBlobFile(hash: sha, data: htmlData)
            // Pointer only — do not park archive HTML in the list-scan TEXT column.
            let sql = "UPDATE clipboard_items SET archive_html_sha = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.bindText(stmt, 1, sha)
            self.bindText(stmt, 2, idStr)
            let rc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard rc == SQLITE_DONE, sqlite3_changes(db) > 0 else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.metaSet("archive.\(idStr)", metaJSON)
            var t: String?
            var o: String?
            var s: String?
            var q: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT text_content, ocr_text, source_app FROM clipboard_items WHERE id = ?;",
                -1, &q, nil
            ) == SQLITE_OK {
                self.bindText(q, 1, idStr)
                if sqlite3_step(q) == SQLITE_ROW {
                    t = sqlite3_column_text(q, 0).map { String(cString: $0) }
                    o = sqlite3_column_text(q, 1).map { String(cString: $0) }
                    s = sqlite3_column_text(q, 2).map { String(cString: $0) }
                }
            }
            sqlite3_finalize(q)
            let searchText: String
            if let t, !t.isEmpty {
                searchText = title.isEmpty ? t : (title + "\n" + t)
            } else {
                searchText = title
            }
            self.upsertFTS(id: idStr, text: searchText, ocr: o, source: s, html: html)
            self.appendOperationLogSync(
                action: "web_archive",
                itemId: idStr,
                contentHash: nil,
                detail: "mode=readable title=\(title.prefix(80)) bytes=\(html.utf8.count)",
                source: "web",
                durMs: Double(DispatchTime.now().uptimeNanoseconds - archiveT0) / 1_000_000
            )
            _ = textSnippet
            DispatchQueue.main.async { completion?(true) }
        }
    }

    /// Remove archive overlay only. URL capture row stays.
    func clearWebArchive(id: UUID, completion: ((Bool) -> Void)? = nil) {
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let idStr = id.uuidString
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "UPDATE clipboard_items SET html_content = NULL, html_bytes = 0, archive_html_sha = NULL, archive_html = NULL WHERE id = ?;",
                -1, &stmt, nil
            ) == SQLITE_OK else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.bindText(stmt, 1, idStr)
            let rc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard rc == SQLITE_DONE else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.metaDelete("archive.\(idStr)")
            var t: String?
            var o: String?
            var s: String?
            var q: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT text_content, ocr_text, source_app FROM clipboard_items WHERE id = ?;",
                -1, &q, nil
            ) == SQLITE_OK {
                self.bindText(q, 1, idStr)
                if sqlite3_step(q) == SQLITE_ROW {
                    t = sqlite3_column_text(q, 0).map { String(cString: $0) }
                    o = sqlite3_column_text(q, 1).map { String(cString: $0) }
                    s = sqlite3_column_text(q, 2).map { String(cString: $0) }
                }
            }
            sqlite3_finalize(q)
            self.upsertFTS(id: idStr, text: t, ocr: o, source: s, html: nil)
            self.appendOperationLogSync(
                action: "web_archive_clear",
                itemId: idStr,
                contentHash: nil,
                detail: "clear overlay, keep url",
                source: "web"
            )
            DispatchQueue.main.async { completion?(true) }
        }
    }

    func webArchiveMetaJSON(id: UUID) -> String? {
        performReadSync {
            self.metaGet("archive.\(id.uuidString)", on: self.readDB ?? self.db)
        }
    }

    /// Archive HTML for the View document. Never the clipboard capture payload.
    /// Order: CAS `archive_html_sha` → `archive_html` → meta `htmlKey` → `html_content` (legacy overlay).
    func fetchArchiveHTML(id: UUID) -> String? {
        var sha: String?
        var inline: String?
        var legacy: String?
        performReadSync {
            guard let db = self.readDB ?? self.db else { return }
            let idStr = id.uuidString
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT archive_html_sha, archive_html, html_content FROM clipboard_items WHERE id = ?;",
                -1, &stmt, nil
            ) == SQLITE_OK {
                self.bindText(stmt, 1, idStr)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    sha = sqlite3_column_text(stmt, 0).map { String(cString: $0) }
                    inline = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                    legacy = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
                }
            }
            sqlite3_finalize(stmt)
            if (sha == nil || sha?.isEmpty == true),
               let metaStr = self.metaGet("archive.\(idStr)", on: db),
               let data = metaStr.data(using: .utf8),
               let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let key = meta["htmlKey"] as? String, !key.isEmpty {
                sha = key
            }
        }
        // File IO stays off the DB read queue — CloudDocs open() can stall for minutes.
        if let sha, !sha.isEmpty, let blob = readBlobFile(hash: sha),
           let s = String(data: blob, encoding: .utf8), s.count > 40 {
            return s
        }
        if let inline, inline.count > 40 { return inline }
        if let legacy, legacy.count > 40 { return legacy }
        return nil
    }

    struct NotebaseAuditRow {
        /// Compare what the two sides *mean*, not how they print it.
        ///
        /// The engine renders markdown canonically: blank lines before lists and
        /// fences come and go, and every ordered-list item prints as `1.`
        /// (CommonMark). None of that is drift, so normalise it away — anything
        /// left is a real difference in content.
        static func equalIgnoringWhitespace(_ a: String, _ b: String) -> Bool {
            func canonical(_ text: String) -> String {
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
                    let trimmed = line.drop { $0 == " " || $0 == "\t" }
                    var body = String(trimmed)
                    if let dot = body.firstIndex(of: "."), body[body.startIndex..<dot].allSatisfy({ $0.isNumber }),
                       !body[body.startIndex..<dot].isEmpty {
                        let after = body[body.index(after: dot)...]
                        if after.first == " " { body = "- " + after.dropFirst() }
                    }
                    return body
                }
                // Empty inline markup (`\u{60}\u{60}`, `**`) carries no meaning
                // and the engine round-trip provably drops it — that is not
                // drift. Strip before the whitespace collapse.
                let collapsed = lines.joined(separator: " ")
                    .split(whereSeparator: { $0.isWhitespace })
                    .joined(separator: " ")
                return collapsed
                    .replacingOccurrences(of: "`\u{60}", with: "")
                    .replacingOccurrences(of: "**", with: "")
            }
            return canonical(a) == canonical(b)
        }

        var id: String
        var matches: Bool
        var projectionPrefix: String
        var enginePrefix: String
    }

    /// Write an engine-side change back into ClipVault's own tables — the
    /// entry point for notes that changed on another device.
    ///
    /// The projection is derived from the engine here, so the row is upserted:
    /// a note that arrives from a peer for the first time has to appear in the
    /// list, not vanish because "we do not have that id".
    func applyEngineUpdate(
        id: UUID,
        markdown: String,
        completion: @escaping (Bool) -> Void
    ) {
        dbQueue.async { [weak self] in
            guard let self, let db = self.db else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let body = ComposeNotes.normalizedBody(title: nil, body: markdown)
            guard !body.isEmpty else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let hash = ComposeNotes.contentHash(id: id, body: body)
            let now = Date()
            var existing: ClipboardItem?
            existing = self.fetchItemByIdLocked(id.uuidString, on: db)
            if let existing, existing.textContent == body, existing.contentHash == hash {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let ok: Bool
            if existing != nil {
                let sql = """
                UPDATE clipboard_items SET
                    content_hash = ?, text_content = ?, timestamp = ?, source_app = ?
                WHERE id = ? AND type = 'note';
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    DispatchQueue.main.async { completion(false) }
                    return
                }
                self.bindText(stmt, 1, hash)
                self.bindText(stmt, 2, body)
                sqlite3_bind_double(stmt, 3, now.timeIntervalSince1970)
                self.bindText(stmt, 4, ComposeNotes.sourceApp)
                self.bindText(stmt, 5, id.uuidString)
                ok = sqlite3_step(stmt) == SQLITE_DONE
                sqlite3_finalize(stmt)
            } else {
                let item = ClipboardItem(
                    id: id,
                    timestamp: now,
                    type: .note,
                    contentHash: hash,
                    textContent: body,
                    url: nil,
                    sourceApp: ComposeNotes.sourceApp,
                    firstSeenAt: now
                )
                ok = self.insertNewItem(item, db: db)
            }
            if ok {
                self.persistTextHash(id: id.uuidString, item: ClipboardItem(
                    id: id,
                    timestamp: now,
                    type: .note,
                    contentHash: hash,
                    textContent: body
                ))
                self.upsertFTS(id: id.uuidString, text: body, ocr: nil, source: ComposeNotes.sourceApp, html: nil)
                _ = self.recordClipboardEvent(
                    itemId: id.uuidString,
                    contentHash: hash,
                    eventTs: now,
                    type: ClipboardType.note.rawValue,
                    sourceApp: ComposeNotes.sourceApp,
                    kind: existing == nil ? "compose" : "compose_edit",
                    detail: existing == nil ? "create" : "sync_in"
                )
            }
            DispatchQueue.main.async { completion(ok) }
        }
    }

    /// Rewrite every note in the projection from the engine.
    func notebaseReconcile(completion: @escaping (Int, Int) -> Void) {
        var bodies: [(String, String, TimeInterval)] = []
        performReadSync {
            guard let db = self.readDB ?? self.db else { return }
            var stmt: OpaquePointer?
            let sql = "SELECT id, COALESCE(text_content, ''), timestamp FROM clipboard_items WHERE type = 'note' AND deleted_at IS NULL;"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let body = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                let ts = sqlite3_column_double(stmt, 2)
                if !id.isEmpty { bodies.append((id, body, ts)) }
            }
        }
        var written = 0
        var failed = 0
        for (id, body, ts) in bodies {
            if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            if NotebaseShadow.shared.writePrimary(
                id: id,
                markdown: body,
                updatedAt: Date(timeIntervalSince1970: ts)
            ) {
                written += 1
            } else {
                failed += 1
            }
        }
        // A mirror, not an append: notes the engine holds without an alive
        // clipflow row are ghosts (tombstones from before the engine
        // projection existed). Remove them or the list shows them forever.
        let alive = Set(bodies.map { $0.0 })
        var removed = 0
        if let engineIds = NotebaseShadow.shared.listNoteIds() {
            for id in engineIds where !alive.contains(id) {
                NotebaseShadow.shared.forget(id: id)
                removed += 1
            }
            if removed > 0 {
                print("[notebase] reconcile removed \(removed) engine-only note(s)")
            }
        }
        DispatchQueue.main.async { completion(written, failed) }
    }

    /// Walk notes and compare what ClipVault serves with what the engine holds.
    func notebaseAudit(limit: Int, completion: @escaping ([NotebaseAuditRow]) -> Void) {
        var bodies: [(String, String)] = []
        performReadSync {
            guard let db = self.readDB ?? self.db else { return }
            var stmt: OpaquePointer?
            let sql = "SELECT id, COALESCE(text_content, '') FROM clipboard_items WHERE type = 'note' AND deleted_at IS NULL LIMIT ?;"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let body = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                if !id.isEmpty { bodies.append((id, body)) }
            }
        }
        let rows = bodies.map { (id, body) -> NotebaseAuditRow in
            let engine = NotebaseShadow.shared.engineMarkdown(id: id) ?? ""
            let matches = NotebaseAuditRow.equalIgnoringWhitespace(body, engine)
            return NotebaseAuditRow(
                id: id,
                matches: matches,
                projectionPrefix: String(body.prefix(80)),
                enginePrefix: String(engine.prefix(80))
            )
        }
        DispatchQueue.main.async { completion(rows) }
    }

    // MARK: - Reader learning layer (personal, durable)

    private static let readerKinds: Set<String> = [
        "scroll_checkpoint", "highlight_add", "highlight_update", "highlight_delete", "comment",
    ]

    /// One note-page query; no per-row history requests or mutable counters.
    ///
    /// With the engine primary the reading comes from the engine's edit-session
    /// log, which survives compaction — the same 3-minute-session rule, kept
    /// where the edits actually live.
    func noteEditCounts(ids: [UUID]) -> [String: Int] {
        guard !ids.isEmpty else { return [:] }
        if NotebaseShadow.shared.isPrimary {
            // One query for the page, not one document load per note.
            let page = NotebaseShadow.shared.activities(notes: ids.map { $0.uuidString })
            var merged: [String: Int] = [:]
            for (note, activity) in page {
                let sessions = activity["sessions"] as? Int ?? 0
                let inProgress = activity["inProgress"] as? Bool ?? false
                merged[note] = sessions + (inProgress ? 1 : 0)
            }
            // The engine only knows the edits that reached it: the seed replay,
            // local saves since cutover, and synced compose ops since af47327.
            // compose_ops still carries the burst log for the rest — remote
            // edits synced while the engine write was broken, plus any peer
            // history the seed missed — so take the larger of the two readings
            // per note instead of trusting the engine alone. max() avoids
            // double-counting the overlap; the union is approximated, not summed.
            for (key, value) in legacyNoteEditCounts(ids: ids) {
                merged[key] = max(merged[key] ?? 0, value)
            }
            return merged
        }
        return legacyNoteEditCounts(ids: ids)
    }

    private func legacyNoteEditCounts(ids: [UUID]) -> [String: Int] {
        guard !ids.isEmpty else { return [:] }
        var out: [String: Int] = [:]
        performReadSync {
            guard let db = self.readDB ?? self.db else { return }
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, NoteEditActivity.countSQL(placeholders: placeholders), -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            for (i, id) in ids.enumerated() { self.bindText(stmt, Int32(i + 1), id.uuidString) }
            // Trailing `?`: a save burst only becomes an edit after it goes quiet.
            sqlite3_bind_double(stmt, Int32(ids.count + 1), Date().timeIntervalSince1970)
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let id = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) else { continue }
                out[id] = max(0, Int(sqlite3_column_int64(stmt, 1)))
            }
        }
        return out
    }

    /// Wall resume affordance: last scroll position per item, read from the
    /// `reader_state` cache in one IN(...) query. Missing row = never opened in
    /// the View. Only returns entries worth resuming (3%–96%) so a card that was
    /// merely peeked at stays a plain「查看」.
    func readerProgressMap(ids: [UUID]) -> [String: [String: Any]] {
        guard !ids.isEmpty else { return [:] }
        var out: [String: [String: Any]] = [:]
        performReadSync {
            guard let db = self.readDB ?? self.db else { return }
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            var stmt: OpaquePointer?
            let sql = "SELECT id, reader_state FROM clipboard_items WHERE id IN (\(placeholders));"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            for (i, id) in ids.enumerated() { self.bindText(stmt, Int32(i + 1), id.uuidString) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }),
                      let raw = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }),
                      let data = raw.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let pos = obj["pos"] as? [String: Any] else { continue }
                let ratio = (pos["ratio"] as? Double) ?? (pos["ratio"] as? NSNumber)?.doubleValue ?? 0
                let pct = Int((ratio * 100).rounded())
                guard pct >= 3, pct <= 96 else { continue }
                var entry: [String: Any] = ["pct": pct]
                if let h = pos["headingText"] as? String, !h.isEmpty { entry["heading"] = h }
                else if let q = pos["quote"] as? String, !q.isEmpty { entry["quote"] = q }
                out[idStr] = entry
            }
        }
        return out
    }

    func fetchReaderBundle(id: UUID) -> (state: [String: Any], ops: [[String: Any]]) {
        var state: [String: Any] = [:]
        var ops: [[String: Any]] = []
        performReadSync {
            guard let db = self.readDB ?? self.db else { return }
            let idStr = id.uuidString
            // reader_state is a cache. Ops are the source of truth — a stale
            // snapshot (e.g. restored from an older backup) must not hide highlights.
            var oStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT id, ts, kind, payload, source FROM reader_ops WHERE item_id = ? ORDER BY ts ASC;",
                -1, &oStmt, nil
            ) == SQLITE_OK {
                self.bindText(oStmt, 1, idStr)
                while sqlite3_step(oStmt) == SQLITE_ROW {
                    var row: [String: Any] = [:]
                    row["id"] = sqlite3_column_text(oStmt, 0).map { String(cString: $0) } ?? ""
                    let ots = sqlite3_column_double(oStmt, 1)
                    row["ts"] = ots
                    row["timeLocal"] = ClipTimeFormat.displayWall(unix: ots)
                    row["kind"] = sqlite3_column_text(oStmt, 2).map { String(cString: $0) } ?? ""
                    if let payload = sqlite3_column_text(oStmt, 3).map({ String(cString: $0) }) {
                        if let data = payload.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: data) {
                            row["payload"] = obj
                        } else {
                            row["payload"] = payload
                        }
                    }
                    row["source"] = sqlite3_column_text(oStmt, 4).map { String(cString: $0) } ?? "web"
                    ops.append(row)
                }
            }
            sqlite3_finalize(oStmt)
            var rebuilt: [String: Any] = [:]
            for row in ops {
                let kind = row["kind"] as? String ?? ""
                let ts = row["ts"] as? Double ?? 0
                let payload = row["payload"] as? [String: Any] ?? [:]
                self.applyReaderOp(&rebuilt, kind: kind, payload: payload, ts: ts)
            }
            state = rebuilt
        }
        return (state, ops)
    }

    /// Append one reader op and refresh the projected snapshot. Scroll is cheap; highlights persist.
    func appendReaderOp(
        itemId: UUID,
        kind: String,
        payload: [String: Any],
        source: String,
        completion: @escaping (_ state: [String: Any]?, _ opId: String?, _ storedPayload: [String: Any]?) -> Void
    ) {
        dbQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(nil, nil, nil) }
                return
            }
            let result = self.appendReaderOpLocked(itemId: itemId, kind: kind, payload: payload, source: source)
            DispatchQueue.main.async { completion(result?.state, result?.opId, result?.payload) }
        }
    }

    @discardableResult
    private func appendReaderOpLocked(
        itemId: UUID,
        kind: String,
        payload: [String: Any],
        source: String,
        forcedOpId: String? = nil,
        forcedTs: Double? = nil
    ) -> (state: [String: Any], opId: String, payload: [String: Any])? {
        guard let db = db else { return nil }
        guard Self.readerKinds.contains(kind) else { return nil }
        let idStr = itemId.uuidString
        // Always persist the op. If the clip row was deleted (bad dedupe),
        // ops must still land so restore can replay them.

        var payloadObj = payload
        // highlight_add may reuse the highlight UUID as the row id (idempotent add).
        // delete / comment / update MUST get a fresh row id — payload.id is the highlight, not the op.
        let highlightId = (payloadObj["id"] as? String).flatMap { UUID(uuidString: $0)?.uuidString }
        let opId: String
        if let forced = forcedOpId, !forced.isEmpty {
            opId = forced
        } else if kind == "highlight_add" {
            opId = highlightId ?? UUID().uuidString
            payloadObj["id"] = opId
        } else {
            opId = UUID().uuidString
        }
        if let highlightId { payloadObj["id"] = highlightId }
        let ts = forcedTs ?? Date().timeIntervalSince1970
        let payloadData = (try? JSONSerialization.data(withJSONObject: payloadObj, options: [])) ?? Data("{}".utf8)
        let payloadStr = String(data: payloadData, encoding: .utf8) ?? "{}"

        let sql = "INSERT OR IGNORE INTO reader_ops (id, item_id, ts, kind, payload, source) VALUES (?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        bindText(stmt, 1, opId)
        bindText(stmt, 2, idStr)
        sqlite3_bind_double(stmt, 3, ts)
        bindText(stmt, 4, kind)
        bindText(stmt, 5, payloadStr)
        bindText(stmt, 6, source.isEmpty ? "web" : source)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        guard rc == SQLITE_DONE else { return nil }
        if sqlite3_changes(db) == 0 {
            // Idempotent re-delivery.
            if let existing = fetchReaderStateLocked(idStr) {
                return (existing, opId, payloadObj)
            }
            return ([:], opId, payloadObj)
        }

        var state: [String: Any] = [:]
        var sStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT reader_state FROM clipboard_items WHERE id = ?;", -1, &sStmt, nil) == SQLITE_OK {
            bindText(sStmt, 1, idStr)
            if sqlite3_step(sStmt) == SQLITE_ROW,
               let raw = sqlite3_column_text(sStmt, 0).map({ String(cString: $0) }),
               let data = raw.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                state = obj
            }
        }
        sqlite3_finalize(sStmt)
        applyReaderOp(&state, kind: kind, payload: payloadObj, ts: ts)
        let stateData = (try? JSONSerialization.data(withJSONObject: state, options: [])) ?? Data("{}".utf8)
        let stateStr = String(data: stateData, encoding: .utf8) ?? "{}"
        var uStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE clipboard_items SET reader_state = ? WHERE id = ?;", -1, &uStmt, nil) == SQLITE_OK {
            bindText(uStmt, 1, stateStr)
            bindText(uStmt, 2, idStr)
            _ = sqlite3_step(uStmt)
        }
        sqlite3_finalize(uStmt)
        if kind != "scroll_checkpoint" {
            refreshJudgmentTextLocked(idStr)
            reindexFTSRowLocked(idStr)
        }
        if kind != "scroll_checkpoint" && !source.hasPrefix("sync:") {
            _ = appendOperationLogSync(
                action: "reader.\(kind)",
                itemId: idStr,
                contentHash: nil,
                detail: String(payloadStr.prefix(240)),
                source: source
            )
        }
        return (state, opId, payloadObj)
    }

    private func fetchReaderStateLocked(_ idStr: String) -> [String: Any]? {
        guard let db = db else { return nil }
        var sStmt: OpaquePointer?
        var state: [String: Any]?
        if sqlite3_prepare_v2(db, "SELECT reader_state FROM clipboard_items WHERE id = ?;", -1, &sStmt, nil) == SQLITE_OK {
            bindText(sStmt, 1, idStr)
            if sqlite3_step(sStmt) == SQLITE_ROW,
               let raw = sqlite3_column_text(sStmt, 0).map({ String(cString: $0) }),
               let data = raw.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                state = obj
            }
        }
        sqlite3_finalize(sStmt)
        return state
    }

    @discardableResult
    func applySyncPinLocked(id: UUID, pinned: Bool, pinnedAt: Date) -> Bool {
        guard let db = db else { return false }
        let idStr = id.uuidString
        let sql = "UPDATE clipboard_items SET pinned_at = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        if pinned {
            sqlite3_bind_double(stmt, 1, pinnedAt.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        bindText(stmt, 2, idStr)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        return rc == SQLITE_DONE && sqlite3_changes(db) > 0
    }

    @discardableResult
    func applySyncArchiveLocked(id: UUID, htmlSHA: String?, metaJSON: String?, htmlFallback: String?) -> Bool {
        guard let db = db else { return false }
        let idStr = id.uuidString
        var html = htmlFallback
        if (html == nil || (html?.count ?? 0) < 40), let sha = htmlSHA, let data = readBlobFile(hash: sha) {
            html = String(data: data, encoding: .utf8)
        }
        guard let html, html.count > 40 else { return false }
        let htmlData = Data(html.utf8)
        let sha = htmlSHA ?? SHA256.hash(data: htmlData).map { String(format: "%02x", $0) }.joined()
        _ = writeBlobFile(hash: sha, data: htmlData)
        let sql = "UPDATE clipboard_items SET archive_html_sha = ?, html_content = NULL, html_bytes = 0 WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        bindText(stmt, 1, sha)
        bindText(stmt, 2, idStr)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        guard rc == SQLITE_DONE, sqlite3_changes(db) > 0 else { return false }
        if let metaJSON, !metaJSON.isEmpty {
            metaSet("archive.\(idStr)", metaJSON)
        }
        var t: String?
        var o: String?
        var s: String?
        var q: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT text_content, ocr_text, source_app FROM clipboard_items WHERE id = ?;",
            -1, &q, nil
        ) == SQLITE_OK {
            bindText(q, 1, idStr)
            if sqlite3_step(q) == SQLITE_ROW {
                t = sqlite3_column_text(q, 0).map { String(cString: $0) }
                o = sqlite3_column_text(q, 1).map { String(cString: $0) }
                s = sqlite3_column_text(q, 2).map { String(cString: $0) }
            }
        }
        sqlite3_finalize(q)
        upsertFTS(id: idStr, text: t, ocr: o, source: s, html: html)
        return true
    }

    @discardableResult
    func applySyncReaderOpLocked(
        itemId: UUID,
        opId: String,
        noteJSON: String?,
        wallTs: Double,
        source: String
    ) -> Bool {
        guard let raw = noteJSON, let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = obj["kind"] as? String else { return false }
        let payload = obj["payload"] as? [String: Any] ?? [:]
        let ts = (obj["ts"] as? Double) ?? wallTs
        let src = (obj["source"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? source
        return appendReaderOpLocked(
            itemId: itemId,
            kind: kind,
            payload: payload,
            source: src,
            forcedOpId: opId,
            forcedTs: ts
        ) != nil
    }

    private func applyReaderOp(_ state: inout [String: Any], kind: String, payload: [String: Any], ts: Double) {
        var highlights = state["highlights"] as? [[String: Any]] ?? []
        switch kind {
        case "scroll_checkpoint":
            let y = (payload["y"] as? Double) ?? (payload["y"] as? NSNumber)?.doubleValue ?? 0
            let ratio = (payload["ratio"] as? Double) ?? (payload["ratio"] as? NSNumber)?.doubleValue ?? 0
            let degenerate = y < 1 && ratio < 0.001
            if !degenerate || state["pos"] == nil {
                state["pos"] = payload
            }
        case "highlight_add":
            if let hid = payload["id"] as? String,
               let idx = highlights.firstIndex(where: {
                   ($0["id"] as? String)?.caseInsensitiveCompare(hid) == .orderedSame
               }) {
                highlights[idx] = payload
            } else {
                highlights.append(payload)
            }
            state["highlights"] = highlights
        case "highlight_update", "comment":
            if let hid = payload["id"] as? String {
                highlights = highlights.map { row in
                    guard (row["id"] as? String)?.caseInsensitiveCompare(hid) == .orderedSame else { return row }
                    var next = row
                    for (k, v) in payload where k != "id" { next[k] = v }
                    return next
                }
                state["highlights"] = highlights
            }
        case "highlight_delete":
            if let hid = payload["id"] as? String {
                highlights.removeAll {
                    ($0["id"] as? String)?.caseInsensitiveCompare(hid) == .orderedSame
                }
                state["highlights"] = highlights
            }
        default:
            break
        }
        state["highlightCount"] = (state["highlights"] as? [[String: Any]])?.count ?? 0
        state["updatedAt"] = ts
    }

    // MARK: - Clip link (judgment: append-only ops + fold projection)

    static let clipLinkDegreeCap = 32

    enum ClipLinkError: Error, LocalizedError {
        case notFound(String)
        case badRequest(String)
        case db
        var errorDescription: String? {
            switch self {
            case .notFound(let m), .badRequest(let m): return m
            case .db: return "无法写入关联"
            }
        }
    }

    struct ClipLinkSubmitResult {
        let item: ClipboardItem
        let peerItem: ClipboardItem?
        let link: [String: Any]?
        let changed: Bool
        let opId: String?
        let action: String?
        let fromId: UUID
        let toContentHash: String?
        let toItemId: String?
        let toIsNote: Bool
        let kind: String
        let pairKey: String
        let ts: Double
    }

    private struct ClipLinkTarget {
        let id: UUID
        let contentHash: String?
        let isNote: Bool
        let type: ClipboardType
        let item: ClipboardItem
    }

    static func normalizeHash(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let h = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard h.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return nil }
        return h
    }

    static func jsonFlag(_ value: Any?) -> Bool {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.intValue != 0 }
        if let i = value as? Int { return i != 0 }
        if let s = value as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return t == "1" || t == "true"
        }
        return false
    }

    func makePairKey(from: ClipboardItem, toIsNote: Bool, toId: UUID, toHash: String?) -> String {
        let fromNote = from.type == .note
        let toNote = toIsNote
        let fromId = from.id.uuidString
        let toIdStr = toId.uuidString
        if fromNote && toNote {
            let a = min(fromId, toIdStr)
            let b = max(fromId, toIdStr)
            return "nn:\(a):\(b)"
        }
        if fromNote != toNote {
            let noteId = fromNote ? fromId : toIdStr
            let capHash = (fromNote ? (toHash ?? "") : from.contentHash).lowercased()
            return "nh:\(noteId):\(capHash)"
        }
        let ha = from.contentHash.lowercased()
        let hb = (toHash ?? "").lowercased()
        return "hh:\(min(ha, hb)):\(max(ha, hb))"
    }

    func submitClipLink(
        fromId: UUID,
        toId: UUID?,
        toHash: String?,
        kind: String?,
        linked: Bool,
        source: String = "web",
        completion: @escaping (Result<ClipLinkSubmitResult, ClipLinkError>) -> Void
    ) {
        dbQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failure(.db)) }
                return
            }
            let result = self.submitClipLinkLocked(
                fromId: fromId, toId: toId, toHash: toHash, kind: kind, linked: linked, source: source
            )
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Link kind 词汇表（P3b-1，业界封闭谓词集：RDF/Neo4j 动词 + 记忆系统实践）。
    /// 写路径白名单拒绝未知谓词；web chip 不显示 kind，新增值对用户零视觉回归。
    static let linkKinds: Set<String> = [
        "related", "mentions", "explains", "follows", "supersedes", "contradicts",
    ]

    func submitClipLinkLocked(
        fromId: UUID,
        toId: UUID?,
        toHash: String?,
        kind rawKind: String?,
        linked: Bool,
        source: String
    ) -> Result<ClipLinkSubmitResult, ClipLinkError> {
        let trimmed = rawKind?.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind: String
        if let trimmed, !trimmed.isEmpty {
            let lowered = trimmed.lowercased()
            guard Self.linkKinds.contains(lowered) else {
                return .failure(.badRequest("kind 仅支持: \(Self.linkKinds.sorted().joined(separator: "|"))"))
            }
            kind = lowered
        } else {
            kind = "related"
        }
        guard let from = fetchItemByIdLocked(fromId.uuidString) else {
            return .failure(.notFound("找不到卡片"))
        }
        if from.deletedAt != nil {
            return .failure(.badRequest("回收箱里不能关联"))
        }
        let to: ClipLinkTarget
        switch resolvePostTarget(toId: toId, toHash: toHash) {
        case .failure(let err):
            return .failure(err)
        case .success(let target):
            to = target
        }
        if to.id == from.id {
            return .failure(.badRequest("不能关联自己"))
        }
        if !to.isNote, let th = to.contentHash, th == from.contentHash {
            return .failure(.badRequest("不能关联自己"))
        }
        let pairKey = makePairKey(from: from, toIsNote: to.isNote, toId: to.id, toHash: to.contentHash)
        let current = latestClipLinkAction(pairKey: pairKey)
        if linked {
            if current == "link" {
                let link = clipLinkJSON(pairKey: pairKey, relativeTo: from.id.uuidString)
                return .success(unchangedSubmit(from: from, to: to.item, link: link, pairKey: pairKey, kind: kind))
            }
            if from.linkCount >= Self.clipLinkDegreeCap || to.item.linkCount >= Self.clipLinkDegreeCap {
                return .failure(.badRequest("最多 32 条关联"))
            }
        } else {
            if current == nil || current == "unlink" {
                return .success(unchangedSubmit(from: from, to: to.item, link: nil, pairKey: pairKey, kind: kind))
            }
        }
        let opId = UUID().uuidString
        let ts = Date().timeIntervalSince1970
        let action = linked ? "link" : "unlink"
        let toHashStored: String? = to.isNote ? nil : to.contentHash
        insertClipLinkOpLocked(
            opId: opId,
            ts: ts,
            action: action,
            fromItemId: from.id.uuidString,
            toContentHash: toHashStored,
            toItemId: to.id.uuidString,
            toIsNote: to.isNote,
            kind: kind,
            pairKey: pairKey,
            source: source
        )
        foldPairKeyIntoLinks(pairKey)
        recomputeLinkCountLocked(id: from.id.uuidString, hash: from.contentHash)
        recomputeLinkCountLocked(id: to.id.uuidString, hash: to.contentHash)
        _ = appendOperationLogSync(
            action: linked ? "clip_link" : "clip_unlink",
            itemId: from.id.uuidString,
            contentHash: toHashStored,
            detail: "pair=\(pairKey) peer=\(to.id.uuidString.prefix(8))",
            source: source
        )
        guard let item = fetchItemByIdLocked(from.id.uuidString) else { return .failure(.db) }
        let peer = fetchItemByIdLocked(to.id.uuidString)
        let link = linked ? clipLinkJSON(pairKey: pairKey, relativeTo: from.id.uuidString) : nil
        return .success(ClipLinkSubmitResult(
            item: item,
            peerItem: peer,
            link: link,
            changed: true,
            opId: opId,
            action: action,
            fromId: from.id,
            toContentHash: toHashStored,
            toItemId: to.id.uuidString,
            toIsNote: to.isNote,
            kind: kind,
            pairKey: pairKey,
            ts: ts
        ))
    }

    private func unchangedSubmit(
        from: ClipboardItem,
        to: ClipboardItem,
        link: [String: Any]?,
        pairKey: String,
        kind: String
    ) -> ClipLinkSubmitResult {
        ClipLinkSubmitResult(
            item: from,
            peerItem: to,
            link: link,
            changed: false,
            opId: nil,
            action: nil,
            fromId: from.id,
            toContentHash: to.type == .note ? nil : to.contentHash,
            toItemId: to.id.uuidString,
            toIsNote: to.type == .note,
            kind: kind,
            pairKey: pairKey,
            ts: Date().timeIntervalSince1970
        )
    }

    private func resolvePostTarget(toId: UUID?, toHash: String?) -> Result<ClipLinkTarget, ClipLinkError> {
        if let toId, let row = fetchItemByIdLocked(toId.uuidString) {
            if row.type == .note {
                return .success(ClipLinkTarget(id: row.id, contentHash: nil, isNote: true, type: row.type, item: row))
            }
            return .success(ClipLinkTarget(id: row.id, contentHash: row.contentHash, isNote: false, type: row.type, item: row))
        }
        guard let hash = Self.normalizeHash(toHash) else {
            if toHash != nil {
                return .failure(.badRequest("hash 格式不对"))
            }
            return .failure(.notFound("找不到要关联的卡片"))
        }
        guard let id = findIdByContentHash(hash), let row = fetchItemByIdLocked(id) else {
            return .failure(.notFound("找不到要关联的卡片"))
        }
        if row.type == .note {
            return .failure(.badRequest("笔记请用条目关联"))
        }
        return .success(ClipLinkTarget(id: row.id, contentHash: row.contentHash, isNote: false, type: row.type, item: row))
    }

    /// Apply remote clip_link. Five-step order is load-bearing: missing from must not INSERT.
    @discardableResult
    func applySyncClipLinkLocked(
        opId: String,
        itemId: UUID,
        noteJSON: String?,
        contentHash: String?,
        wallTs: Double,
        source: String
    ) -> Bool {
        // 1. parse note JSON
        guard let noteJSON,
              let data = noteJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            print("[Sync] clip_link quarantine malformed note")
            return true
        }
        let pairKey = (obj["pair_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let action = (obj["action"] as? String) ?? ""
        if pairKey.isEmpty || (action != "link" && action != "unlink") {
            print("[Sync] clip_link quarantine pair_key=\(pairKey) action=\(action)")
            return true
        }
        let fromRaw = (obj["from_item_id"] as? String) ?? itemId.uuidString
        let fromIdStr = UUID(uuidString: fromRaw)?.uuidString ?? fromRaw
        // 2. if fetchItemById(from) == nil: return false — 不 INSERT
        if fetchItemByIdLocked(fromIdStr) == nil {
            print("[Sync] clip_link apply failed missing from \(fromIdStr.prefix(8))")
            return false
        }
        // 3. INSERT OR IGNORE clip_link_ops (op_id)
        let toIsNote = Self.jsonFlag(obj["to_is_note"])
        let toItemRaw = obj["to_item_id"] as? String
        let toItemId = toItemRaw.flatMap { UUID(uuidString: $0)?.uuidString ?? $0 }
        let toHash = Self.normalizeHash(obj["to_content_hash"] as? String) ?? Self.normalizeHash(contentHash)
        let kind = (obj["kind"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "related"
        insertClipLinkOpLocked(
            opId: opId,
            ts: wallTs,
            action: action,
            fromItemId: fromIdStr,
            toContentHash: toIsNote ? nil : toHash,
            toItemId: toItemId,
            toIsNote: toIsNote,
            kind: kind,
            pairKey: pairKey,
            source: source
        )
        // 4. foldPairKeyIntoLinks; touchLinkCountsForItem
        foldPairKeyIntoLinks(pairKey)
        touchLinkCountsForItem(id: fromIdStr, hash: nil)
        if let toItemId {
            touchLinkCountsForItem(id: toItemId, hash: toHash)
        } else if let toHash, let tid = findIdByContentHash(toHash) {
            touchLinkCountsForItem(id: tid, hash: toHash)
        }
        // 5. return true
        return true
    }

    func ingestClipLinkReplayLocked(
        opId: String,
        ts: Double,
        action: String,
        fromItemId: String,
        toContentHash: String?,
        toItemId: String?,
        toIsNote: Bool,
        kind: String,
        pairKey: String,
        source: String
    ) -> String? {
        let key = pairKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, action == "link" || action == "unlink" else { return nil }
        let from = UUID(uuidString: fromItemId)?.uuidString ?? fromItemId
        insertClipLinkOpLocked(
            opId: opId,
            ts: ts,
            action: action,
            fromItemId: from,
            toContentHash: toIsNote ? nil : Self.normalizeHash(toContentHash),
            toItemId: toItemId.flatMap { UUID(uuidString: $0)?.uuidString ?? $0 },
            toIsNote: toIsNote,
            kind: kind.isEmpty ? "related" : kind,
            pairKey: key,
            source: source
        )
        return key
    }

    func finishClipLinkReplayLocked(pairKeys: Set<String>, itemIds: Set<String>, hashes: Set<String>) {
        for key in pairKeys {
            foldPairKeyIntoLinks(key)
        }
        for id in itemIds {
            recomputeLinkCountLocked(id: id, hash: nil)
        }
        for hash in hashes {
            if let id = findIdByContentHash(hash) {
                recomputeLinkCountLocked(id: id, hash: hash)
            }
        }
    }

    private func insertClipLinkOpLocked(
        opId: String,
        ts: Double,
        action: String,
        fromItemId: String,
        toContentHash: String?,
        toItemId: String?,
        toIsNote: Bool,
        kind: String,
        pairKey: String,
        source: String
    ) {
        guard let db = db else { return }
        let sql = """
        INSERT OR IGNORE INTO clip_link_ops
        (id, ts, action, from_item_id, to_content_hash, to_item_id, to_is_note, kind, pair_key, source)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, opId)
        sqlite3_bind_double(stmt, 2, ts)
        bindText(stmt, 3, action)
        bindText(stmt, 4, fromItemId)
        bindText(stmt, 5, toContentHash)
        bindText(stmt, 6, toItemId)
        sqlite3_bind_int(stmt, 7, toIsNote ? 1 : 0)
        bindText(stmt, 8, kind)
        bindText(stmt, 9, pairKey)
        bindText(stmt, 10, source)
        _ = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    func foldPairKeyIntoLinks(_ pairKey: String) {
        guard let db = db else { return }
        let sql = """
        SELECT action, from_item_id, to_content_hash, to_item_id, to_is_note, kind, id, ts
        FROM clip_link_ops
        WHERE pair_key = ?
        ORDER BY ts DESC, id DESC
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, pairKey)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            sqlite3_finalize(stmt)
            deleteClipLinkProjection(pairKey)
            return
        }
        let action = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        let fromId = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
        let toHash = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
        let toItem = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
        let toIsNote = sqlite3_column_int(stmt, 4) != 0
        let kind = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? "related"
        let opId = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""
        let ts = sqlite3_column_double(stmt, 7)
        sqlite3_finalize(stmt)
        if action != "link" {
            deleteClipLinkProjection(pairKey)
            return
        }
        let upsert = """
        INSERT OR REPLACE INTO clip_links
        (pair_key, from_item_id, to_content_hash, to_item_id, to_is_note, kind, last_op_id, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """
        var u: OpaquePointer?
        guard sqlite3_prepare_v2(db, upsert, -1, &u, nil) == SQLITE_OK else { return }
        bindText(u, 1, pairKey)
        bindText(u, 2, fromId)
        bindText(u, 3, toHash)
        bindText(u, 4, toItem)
        sqlite3_bind_int(u, 5, toIsNote ? 1 : 0)
        bindText(u, 6, kind)
        bindText(u, 7, opId)
        sqlite3_bind_double(u, 8, ts)
        _ = sqlite3_step(u)
        sqlite3_finalize(u)
    }

    private func deleteClipLinkProjection(_ pairKey: String) {
        guard let db = db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM clip_links WHERE pair_key = ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, pairKey)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    private func latestClipLinkAction(pairKey: String) -> String? {
        guard let db = db else { return nil }
        var stmt: OpaquePointer?
        defer { if stmt != nil { sqlite3_finalize(stmt) } }
        let sql = """
        SELECT action FROM clip_link_ops
        WHERE pair_key = ?
        ORDER BY ts DESC, id DESC
        LIMIT 1;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        bindText(stmt, 1, pairKey)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    func touchLinkCountsForItem(id: String, hash: String?) {
        let selfHash = hash ?? itemContentHashLocked(id)
        recomputeLinkCountLocked(id: id, hash: selfHash)
        guard let db = db else { return }
        var stmt: OpaquePointer?
        let sql = """
        SELECT from_item_id, to_item_id, to_content_hash, to_is_note
        FROM clip_links
        WHERE from_item_id = ?
           OR to_item_id = ?
           OR (to_is_note = 0 AND to_content_hash = ?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, id)
        bindText(stmt, 2, id)
        bindText(stmt, 3, selfHash)
        var peerIds = Set<String>()
        var peerHashes = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let from = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }), from != id {
                peerIds.insert(from)
            }
            if sqlite3_column_type(stmt, 1) != SQLITE_NULL,
               let toItem = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }),
               toItem != id {
                peerIds.insert(toItem)
            }
            if sqlite3_column_int(stmt, 3) == 0,
               sqlite3_column_type(stmt, 2) != SQLITE_NULL,
               let h = sqlite3_column_text(stmt, 2).map({ String(cString: $0) }) {
                peerHashes.insert(h)
            }
        }
        sqlite3_finalize(stmt)
        for peer in peerIds {
            recomputeLinkCountLocked(id: peer, hash: nil)
        }
        for h in peerHashes {
            if let pid = findIdByContentHash(h), pid != id {
                recomputeLinkCountLocked(id: pid, hash: h)
            }
        }
    }

    private func recomputeLinkCountLocked(id: String, hash: String?) {
        guard let db = db else { return }
        let hash = hash ?? itemContentHashLocked(id) ?? ""
        var stmt: OpaquePointer?
        let sql = """
        SELECT COUNT(*) FROM clip_links
        WHERE from_item_id = ?
           OR to_item_id = ?
           OR (to_is_note = 0 AND to_content_hash = ?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, id)
        bindText(stmt, 2, id)
        bindText(stmt, 3, hash)
        var n = 0
        if sqlite3_step(stmt) == SQLITE_ROW {
            n = Int(sqlite3_column_int(stmt, 0))
        }
        sqlite3_finalize(stmt)
        var u: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE clipboard_items SET link_count = ? WHERE id = ?;", -1, &u, nil) == SQLITE_OK {
            sqlite3_bind_int(u, 1, Int32(max(0, n)))
            bindText(u, 2, id)
            _ = sqlite3_step(u)
        }
        sqlite3_finalize(u)
    }

    private func itemContentHashLocked(_ id: String) -> String? {
        guard let db = db else { return nil }
        var stmt: OpaquePointer?
        defer { if stmt != nil { sqlite3_finalize(stmt) } }
        guard sqlite3_prepare_v2(db, "SELECT content_hash FROM clipboard_items WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    func fetchClipLinks(
        itemId: UUID,
        limit: Int = 32,
        completion: @escaping (_ item: ClipboardItem?, _ links: [[String: Any]]) -> Void
    ) {
        dbQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(nil, []) }
                return
            }
            let item = self.fetchItemByIdLocked(itemId.uuidString)
            let links = self.fetchClipLinksLocked(itemId: itemId.uuidString, hash: item?.contentHash, limit: limit)
            DispatchQueue.main.async { completion(item, links) }
        }
    }

    private func fetchClipLinksLocked(itemId: String, hash: String?, limit: Int) -> [[String: Any]] {
        guard let db = db else { return [] }
        let cap = max(1, min(limit, Self.clipLinkDegreeCap))
        let sql = """
        SELECT pair_key, from_item_id, to_content_hash, to_item_id, to_is_note, kind, last_op_id, updated_at
        FROM clip_links
        WHERE from_item_id = ?
           OR to_item_id = ?
           OR (to_is_note = 0 AND to_content_hash = ?)
        ORDER BY updated_at DESC, pair_key DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        var rows: [[String: Any]] = []
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        bindText(stmt, 1, itemId)
        bindText(stmt, 2, itemId)
        bindText(stmt, 3, hash)
        sqlite3_bind_int(stmt, 4, Int32(cap))
        while sqlite3_step(stmt) == SQLITE_ROW {
            let pairKey = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            if let json = clipLinkJSONFromRow(
                pairKey: pairKey,
                fromId: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
                toHash: sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_text(stmt, 2).map { String(cString: $0) },
                toItemId: sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : sqlite3_column_text(stmt, 3).map { String(cString: $0) },
                toIsNote: sqlite3_column_int(stmt, 4) != 0,
                kind: sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? "related",
                opId: sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? "",
                ts: sqlite3_column_double(stmt, 7),
                relativeTo: itemId
            ) {
                rows.append(json)
            }
        }
        sqlite3_finalize(stmt)
        return rows
    }

    private func clipLinkJSON(pairKey: String, relativeTo itemId: String) -> [String: Any]? {
        guard let db = db else { return nil }
        var stmt: OpaquePointer?
        defer { if stmt != nil { sqlite3_finalize(stmt) } }
        let sql = """
        SELECT from_item_id, to_content_hash, to_item_id, to_is_note, kind, last_op_id, updated_at
        FROM clip_links WHERE pair_key = ? LIMIT 1;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        bindText(stmt, 1, pairKey)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return clipLinkJSONFromRow(
            pairKey: pairKey,
            fromId: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            toHash: sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : sqlite3_column_text(stmt, 1).map { String(cString: $0) },
            toItemId: sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_text(stmt, 2).map { String(cString: $0) },
            toIsNote: sqlite3_column_int(stmt, 3) != 0,
            kind: sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? "related",
            opId: sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? "",
            ts: sqlite3_column_double(stmt, 6),
            relativeTo: itemId
        )
    }

    private func clipLinkJSONFromRow(
        pairKey: String,
        fromId: String,
        toHash: String?,
        toItemId: String?,
        toIsNote: Bool,
        kind: String,
        opId: String,
        ts: Double,
        relativeTo itemId: String
    ) -> [String: Any]? {
        let fromCanon = UUID(uuidString: fromId)?.uuidString ?? fromId
        let selfCanon = UUID(uuidString: itemId)?.uuidString ?? itemId
        let outbound = fromCanon.caseInsensitiveCompare(selfCanon) == .orderedSame
        let peer = outbound
            ? resolveLinkTarget(toIsNote: toIsNote, toItemId: toItemId, toHash: toHash)
            : fetchItemByIdLocked(fromCanon)
        let direction = outbound ? "out" : "in"
        var json: [String: Any] = [
            "opId": opId,
            "kind": kind,
            "pairKey": pairKey,
            "fromId": fromCanon,
            "toHash": toHash as Any? ?? NSNull(),
            "toId": toItemId as Any? ?? NSNull(),
            "toIsNote": toIsNote,
            "direction": direction,
            "ts": ts,
        ]
        if let peer {
            json["resolved"] = [
                "id": peer.id.uuidString,
                "type": peer.type.rawValue,
                "preview": String(peer.preview().prefix(80)),
                "contentHash": peer.contentHash,
                "missing": false,
                "inTrash": peer.deletedAt != nil,
                "isCompose": peer.type == .note,
            ] as [String: Any]
        } else {
            json["resolved"] = [
                "id": NSNull(),
                "type": NSNull(),
                "preview": "（已不在库中）",
                "contentHash": toHash as Any? ?? NSNull(),
                "missing": true,
                "inTrash": false,
                "isCompose": toIsNote,
            ] as [String: Any]
        }
        return json
    }

    private func resolveLinkTarget(toIsNote: Bool, toItemId: String?, toHash: String?) -> ClipboardItem? {
        if toIsNote {
            guard let toItemId else { return nil }
            return fetchItemByIdLocked(UUID(uuidString: toItemId)?.uuidString ?? toItemId)
        }
        if let toItemId {
            let canon = UUID(uuidString: toItemId)?.uuidString ?? toItemId
            if let row = fetchItemByIdLocked(canon),
               row.deletedAt == nil,
               let toHash, row.contentHash.lowercased() == toHash.lowercased() {
                return row
            }
        }
        guard let hash = Self.normalizeHash(toHash), let id = findIdByContentHash(hash) else { return nil }
        return fetchItemByIdLocked(id)
    }

    // MARK: - Soft delete / recycle bin (TTL 30d)

    func deleteItem(_ item: ClipboardItem, completion: ((Bool) -> Void)? = nil) {
        deleteItem(id: item.id, completion: completion)
    }

    /// Soft-delete: set deleted_at; keep row + CAS until TTL purge.
    func deleteItem(id: UUID, source: String = "web", completion: ((Bool) -> Void)? = nil) {
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let idStr = id.uuidString
            var hash: String?
            var isNote = false
            var hStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT content_hash, type FROM clipboard_items WHERE id = ?;", -1, &hStmt, nil) == SQLITE_OK {
                self.bindText(hStmt, 1, idStr)
                if sqlite3_step(hStmt) == SQLITE_ROW {
                    hash = sqlite3_column_text(hStmt, 0).map { String(cString: $0) }
                    isNote = sqlite3_column_text(hStmt, 1).map { String(cString: $0) } == ClipboardType.note.rawValue
                }
            }
            sqlite3_finalize(hStmt)

            let sql = "UPDATE clipboard_items SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let now = Date().timeIntervalSince1970
            sqlite3_bind_double(stmt, 1, now)
            self.bindText(stmt, 2, idStr)
            let stepRes = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            let changed = sqlite3_changes(db) > 0
            if stepRes == SQLITE_DONE && changed {
                // Hide from main FTS; trash uses LIKE only.
                self.deleteFTS(id: idStr)
                self.appendOperationLogSync(
                    action: "soft_delete",
                    itemId: idStr,
                    contentHash: hash,
                    detail: "ttl_days=30",
                    source: source
                )
                self.touchLinkCountsForItem(id: idStr, hash: hash)
                if isNote {
                    // Engine-first store: a user deletion must reach the
                    // engine too, or the note lives on in the editor.
                    NotebaseShadow.shared.forget(id: idStr)
                }
                // Deletions must reach peers: a local-only soft delete leaves
                // the note alive on every other machine forever
                // (recordLocalTombstone had zero call sites). Peers soft-delete
                // into their own trash — restorable, TTL-bounded.
                CloudDocsSyncService.shared?.recordLocalTombstone(id: id)
            }
            DispatchQueue.main.async { completion?(stepRes == SQLITE_DONE && changed) }
        }
    }

    /// Restore from recycle bin.
    func restoreItem(id: UUID, completion: ((Bool) -> Void)? = nil) {
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let idStr = id.uuidString
            // Load fields for FTS reindex
            var text: String?
            var ocr: String?
            var source: String?
            var html: String?
            var hash: String?
            var typeRaw: String?
            var q: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT text_content, ocr_text, source_app, html_content, content_hash, type FROM clipboard_items WHERE id = ? AND deleted_at IS NOT NULL;",
                -1, &q, nil
            ) == SQLITE_OK {
                self.bindText(q, 1, idStr)
                if sqlite3_step(q) == SQLITE_ROW {
                    text = sqlite3_column_text(q, 0).map { String(cString: $0) }
                    ocr = sqlite3_column_text(q, 1).map { String(cString: $0) }
                    source = sqlite3_column_text(q, 2).map { String(cString: $0) }
                    html = sqlite3_column_text(q, 3).map { String(cString: $0) }
                    hash = sqlite3_column_text(q, 4).map { String(cString: $0) }
                    typeRaw = sqlite3_column_text(q, 5).map { String(cString: $0) }
                } else {
                    sqlite3_finalize(q)
                    DispatchQueue.main.async { completion?(false) }
                    return
                }
            } else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            sqlite3_finalize(q)

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE clipboard_items SET deleted_at = NULL WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.bindText(stmt, 1, idStr)
            let rc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard rc == SQLITE_DONE else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.upsertFTS(id: idStr, text: text, ocr: ocr, source: source, html: html)
            self.appendOperationLogSync(
                action: "restore",
                itemId: idStr,
                contentHash: hash,
                detail: nil,
                source: "web"
            )
            self.touchLinkCountsForItem(id: idStr, hash: hash)
            // Restore must resurrect the engine note the delete removed.
            NotebaseShadow.shared.mirror(id: idStr, markdown: text ?? "", updatedAt: Date())
            // The delete may already have tombstoned this note on peers;
            // republish the restored body so they resurrect it too.
            if typeRaw == ClipboardType.note.rawValue, let text, !text.isEmpty {
                let item = ClipboardItem(
                    id: id,
                    timestamp: Date(),
                    type: .note,
                    contentHash: hash ?? ComposeNotes.contentHash(id: id, body: text),
                    textContent: text,
                    sourceApp: ComposeNotes.sourceApp
                )
                CloudDocsSyncService.shared?.recordLocalCompose(item: item, parentHash: nil)
            }
            DispatchQueue.main.async { completion?(true) }
        }
    }

    /// Hard-delete rows past trash TTL (batched).
    @discardableResult
    private func purgeExpiredTrash(limit: Int) -> Int {
        guard let db = db else { return 0 }
        let cutoff = Date().timeIntervalSince1970 - Self.trashTTLSeconds
        // Collect ids + hashes first
        var victims: [(String, String)] = []
        var sel: OpaquePointer?
        let sql = "SELECT id, content_hash FROM clipboard_items WHERE deleted_at IS NOT NULL AND deleted_at < ? ORDER BY deleted_at ASC LIMIT ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &sel, nil) == SQLITE_OK else { return 0 }
        sqlite3_bind_double(sel, 1, cutoff)
        sqlite3_bind_int(sel, 2, Int32(limit))
        while sqlite3_step(sel) == SQLITE_ROW {
            if let id = sqlite3_column_text(sel, 0).map({ String(cString: $0) }),
               let hash = sqlite3_column_text(sel, 1).map({ String(cString: $0) }) {
                victims.append((id, hash))
            }
        }
        sqlite3_finalize(sel)
        guard !victims.isEmpty else { return 0 }

        var purged = 0
        for (id, hash) in victims {
            var del: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM clipboard_items WHERE id = ?;", -1, &del, nil) == SQLITE_OK {
                bindText(del, 1, id)
                if sqlite3_step(del) == SQLITE_DONE {
                    purged += 1
                    deleteFTS(id: id)
                    gcBlobIfUnreferenced(hash: hash)
                    // Keep events for frequency? Drop item-scoped events on hard purge.
                    execQuiet("DELETE FROM clipboard_events WHERE item_id = '\(id.replacingOccurrences(of: "'", with: "''"))';")
                    appendOperationLogSync(
                        action: "purge_trash",
                        itemId: id,
                        contentHash: hash,
                        detail: "ttl_expired",
                        source: "maintenance"
                    )
                    touchLinkCountsForItem(id: id, hash: hash)
                }
            }
            sqlite3_finalize(del)
        }
        return purged
    }

    private func gcBlobIfUnreferenced(hash: String) {
        let safe = hash.replacingOccurrences(of: "'", with: "''")
        let n = scalarInt64("SELECT COUNT(*) FROM clipboard_items WHERE content_hash = '\(safe)';") ?? 0
        guard n == 0 else { return }
        try? fm.removeItem(at: blobFileURL(hash: hash))
        try? fm.removeItem(at: blobFileURL(hash: hash + ".rtf"))
        try? fm.removeItem(at: blobFileURL(hash: hash + ".pdf"))
        try? fm.removeItem(at: blobFileURL(hash: hash + ".raw"))
    }

    func searchItems(query: String, limit: Int = 100, completion: @escaping ([ClipboardItem]) -> Void) {
        fetchPage(limit: limit, cursor: nil, query: query) { page in
            completion(page.items)
        }
    }

    func fetchImageData(id: UUID, completion: @escaping (Data?) -> Void) {
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else { completion(nil); return }
            let sql = "SELECT content_hash, image_data FROM clipboard_items WHERE id = ?;"
            var stmt: OpaquePointer?
            var data: Data?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                self.bindText(stmt, 1, id.uuidString)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    let hash = sqlite3_column_text(stmt, 0).map { String(cString: $0) }
                    if let hash = hash, let fileData = self.readBlobFile(hash: hash) {
                        data = fileData
                    } else if let blobPtr = sqlite3_column_blob(stmt, 1) {
                        let size = Int(sqlite3_column_bytes(stmt, 1))
                        if size > 0 {
                            let inline = Data(bytes: blobPtr, count: size)
                            data = inline
                            if let hash = hash {
                                _ = self.writeBlobFile(hash: hash, data: inline)
                                let clear = "UPDATE clipboard_items SET image_data=NULL WHERE id=?;"
                                var u: OpaquePointer?
                                if sqlite3_prepare_v2(db, clear, -1, &u, nil) == SQLITE_OK {
                                    self.bindText(u, 1, id.uuidString)
                                    _ = sqlite3_step(u)
                                }
                                sqlite3_finalize(u)
                            }
                        }
                    }
                }
                sqlite3_finalize(stmt)
            }
            DispatchQueue.main.async { completion(data) }
        }
    }

    /// Soft-delete all alive rows (into trash); does not hard-wipe.
    func clearAll(completion: ((Bool) -> Void)? = nil) {
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let now = Date().timeIntervalSince1970
            var ok = true
            var guardLoops = 0
            while ok && guardLoops < 1_000_000 {
                guardLoops += 1
                let batchSQL = """
                UPDATE clipboard_items SET deleted_at = \(now)
                WHERE id IN (
                    SELECT id FROM clipboard_items WHERE deleted_at IS NULL LIMIT \(Self.deleteBatchSize)
                );
                """
                if !self.execQuiet(batchSQL) {
                    ok = false
                    break
                }
                if sqlite3_changes(db) == 0 { break }
            }
            // Drop FTS for trashed items (full rebuild is simpler for clearAll)
            _ = self.execQuiet("DELETE FROM clipboard_fts;")
            self.appendOperationLogSync(
                action: "clear_all_to_trash",
                itemId: nil,
                contentHash: nil,
                detail: "soft_delete_all_alive",
                source: "app"
            )
            self.execQuiet("PRAGMA wal_checkpoint(PASSIVE);")
            DispatchQueue.main.async { completion?(ok) }
        }
    }


    /// Wall order is capture time. OCR replay / replica upsert used Date() as wall_ts
    /// and MAX(timestamp) moved cards to sync-clock. first_seen_at still holds capture.
    /// copy_count=1 means never recopied — restore timestamp.
    @discardableResult
    private func restoreCaptureTimestampsIfNeeded() -> Int {
        guard let db = db else { return 0 }
        let flag = "wall.restore_capture_ts_v1"
        if metaGet(flag) == "1" { return 0 }
        let sql = """
        UPDATE clipboard_items
        SET timestamp = first_seen_at
        WHERE first_seen_at IS NOT NULL
          AND timestamp > first_seen_at + 0.5
          AND COALESCE(copy_count, 1) = 1
          AND deleted_at IS NULL;
        """
        let ok = execQuiet(sql)
        let n = ok ? Int(sqlite3_changes(db)) : 0
        metaSet(flag, "1")
        return n
    }

    // MARK: - Undo substr fold (feature removed)

    /// Soft-deleted by substr_fold / historical absorb — restore once and reindex FTS.
    @discardableResult
    private func restoreSubstrFoldVictims(limit: Int) -> Int {
        guard let db = db else { return 0 }
        // Prefer ids recorded in operation_logs; also match detail prefixes.
        let sql = """
        SELECT DISTINCT item_id FROM operation_logs
        WHERE source = 'substr_fold' AND action = 'soft_delete' AND item_id IS NOT NULL
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        var ids: [String] = []
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int(stmt, 1, Int32(max(1, min(limit, 10000))))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let id = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) {
                    ids.append(id)
                }
            }
        }
        sqlite3_finalize(stmt)

        // Fallback: detail markers if source missing on older rows
        if ids.isEmpty {
            let sql2 = """
            SELECT DISTINCT item_id FROM operation_logs
            WHERE action = 'soft_delete'
              AND (detail LIKE 'historical_absorbed_by=%' OR detail LIKE 'absorbed_by=%')
              AND item_id IS NOT NULL
            LIMIT ?;
            """
            if sqlite3_prepare_v2(db, sql2, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, Int32(max(1, min(limit, 10000))))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let id = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) {
                        ids.append(id)
                    }
                }
            }
            sqlite3_finalize(stmt)
        }

        var restored = 0
        for id in ids {
            var u: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "UPDATE clipboard_items SET deleted_at = NULL WHERE id = ? AND deleted_at IS NOT NULL;",
                -1, &u, nil
            ) == SQLITE_OK {
                bindText(u, 1, id)
                _ = sqlite3_step(u)
            }
            sqlite3_finalize(u)
            if sqlite3_changes(db) > 0 {
                // Reindex FTS
                var t: String?; var o: String?; var s: String?; var h: String?
                var q: OpaquePointer?
                if sqlite3_prepare_v2(
                    db,
                    "SELECT text_content, ocr_text, source_app, html_content FROM clipboard_items WHERE id = ?;",
                    -1, &q, nil
                ) == SQLITE_OK {
                    bindText(q, 1, id)
                    if sqlite3_step(q) == SQLITE_ROW {
                        t = sqlite3_column_text(q, 0).map { String(cString: $0) }
                        o = sqlite3_column_text(q, 1).map { String(cString: $0) }
                        s = sqlite3_column_text(q, 2).map { String(cString: $0) }
                        h = sqlite3_column_text(q, 3).map { String(cString: $0) }
                    }
                }
                sqlite3_finalize(q)
                upsertFTS(id: id, text: t, ocr: o, source: s, html: h)
                restored += 1
            }
        }
        if restored > 0 {
            appendOperationLogSync(
                action: "substr_fold_rollback",
                itemId: nil,
                contentHash: nil,
                detail: "restored=\(restored)",
                source: "maintenance"
            )
        }
        return restored
    }

    // MARK: - Clipboard events + frequency

    @discardableResult
    private func recordClipboardEvent(
        itemId: String,
        contentHash: String,
        eventTs: Date,
        type: String,
        sourceApp: String?,
        kind: String,
        detail: String? = nil
    ) -> Bool {
        guard let db = db else { return false }
        let sql = """
        INSERT INTO clipboard_events (id, item_id, content_hash, event_ts, type, source_app, kind, detail)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        let eid = UUID().uuidString
        bindText(stmt, 1, eid)
        bindText(stmt, 2, itemId)
        bindText(stmt, 3, contentHash)
        sqlite3_bind_double(stmt, 4, eventTs.timeIntervalSince1970)
        bindText(stmt, 5, type)
        bindText(stmt, 6, sourceApp)
        bindText(stmt, 7, kind)
        bindText(stmt, 8, detail)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        return rc == SQLITE_DONE
    }

    func fetchItemEvents(itemId: UUID, limit: Int = 50, completion: @escaping ([[String: Any]]) -> Void) {
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let lim = max(1, min(limit, 500))
            let sql = """
            SELECT id, item_id, content_hash, event_ts, type, source_app, kind, detail
            FROM clipboard_events WHERE item_id = ?
            ORDER BY event_ts DESC LIMIT ?;
            """
            var stmt: OpaquePointer?
            var rows: [[String: Any]] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                self.bindText(stmt, 1, itemId.uuidString)
                sqlite3_bind_int(stmt, 2, Int32(lim))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    var row: [String: Any] = [:]
                    row["id"] = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                    row["itemId"] = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                    row["contentHash"] = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                    let ets = sqlite3_column_double(stmt, 3)
                    row["eventTs"] = ets
                    row["timeLocal"] = ClipTimeFormat.displayWall(unix: ets)
                    row["type"] = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
                    row["sourceApp"] = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
                    row["kind"] = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""
                    row["detail"] = sqlite3_column_text(stmt, 7).map { String(cString: $0) } ?? ""
                    rows.append(row)
                }
            }
            sqlite3_finalize(stmt)
            DispatchQueue.main.async { completion(rows) }
        }
    }

    func contentFrequency(contentHash: String, completion: @escaping ([String: Any]) -> Void) {
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else {
                DispatchQueue.main.async { completion([:]) }
                return
            }
            var eventCount: Int64 = 0
            var firstTs: Double?
            var lastTs: Double?
            var stmt: OpaquePointer?
            let sql = """
            SELECT COUNT(*), MIN(event_ts), MAX(event_ts)
            FROM clipboard_events WHERE content_hash = ?;
            """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                self.bindText(stmt, 1, contentHash)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    eventCount = sqlite3_column_int64(stmt, 0)
                    if sqlite3_column_type(stmt, 1) != SQLITE_NULL {
                        firstTs = sqlite3_column_double(stmt, 1)
                    }
                    if sqlite3_column_type(stmt, 2) != SQLITE_NULL {
                        lastTs = sqlite3_column_double(stmt, 2)
                    }
                }
            }
            sqlite3_finalize(stmt)

            var copyCount = 1
            var itemId: String?
            var cStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db,
                "SELECT id, COALESCE(copy_count,1) FROM clipboard_items WHERE content_hash = ? ORDER BY timestamp DESC LIMIT 1;",
                -1, &cStmt, nil
            ) == SQLITE_OK {
                self.bindText(cStmt, 1, contentHash)
                if sqlite3_step(cStmt) == SQLITE_ROW {
                    itemId = sqlite3_column_text(cStmt, 0).map { String(cString: $0) }
                    copyCount = Int(sqlite3_column_int(cStmt, 1))
                }
            }
            sqlite3_finalize(cStmt)

            var out: [String: Any] = [
                "contentHash": contentHash,
                "eventCount": eventCount,
                "copyCount": copyCount
            ]
            if let itemId { out["itemId"] = itemId }
            if let firstTs { out["firstEventTs"] = firstTs }
            if let lastTs { out["lastEventTs"] = lastTs }
            DispatchQueue.main.async { completion(out) }
        }
    }

    // MARK: - Operation logs (audit)

    /// Public async append (UI / backup / web).
    /// `durMs` is the measured wall time of the operation; leave it nil when the
    /// operation is not timed (a 0 would read as "instant", which is a lie).
    func appendOperationLog(
        action: String,
        itemId: String?,
        contentHash: String?,
        detail: String?,
        source: String = "system",
        durMs: Double? = nil,
        completion: (() -> Void)? = nil
    ) {
        dbQueue.async { [weak self] in
            self?.appendOperationLogSync(
                action: action,
                itemId: itemId,
                contentHash: contentHash,
                detail: detail,
                source: source,
                durMs: durMs
            )
            DispatchQueue.main.async { completion?() }
        }
    }

    @discardableResult
    private func appendOperationLogSync(
        action: String,
        itemId: String?,
        contentHash: String?,
        detail: String?,
        source: String,
        durMs: Double? = nil
    ) -> Bool {
        guard let db = db else { return false }
        let sql = """
        INSERT INTO operation_logs (id, ts, action, item_id, content_hash, detail, source, dur_ms)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        bindText(stmt, 1, UUID().uuidString)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        bindText(stmt, 3, action)
        bindText(stmt, 4, itemId)
        bindText(stmt, 5, contentHash)
        bindText(stmt, 6, detail)
        bindText(stmt, 7, source)
        if let durMs, durMs.isFinite, durMs >= 0 {
            sqlite3_bind_double(stmt, 8, durMs)
        } else {
            sqlite3_bind_null(stmt, 8)
        }
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        return rc == SQLITE_DONE
    }

    /// Raw rows for the ops drawer aggregate (`GET /api/oplogs/stats`). One read for
    /// the whole window; the analytics module turns it into buckets and signals.
    func fetchOpLogRows(since: Double, completion: @escaping ([OpsAnalytics.Row]) -> Void) {
        let run: () -> Void = { [weak self] in
            guard let self = self, let db = self.readDB ?? self.db else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let sql = """
            SELECT ts, action, source, item_id, dur_ms FROM operation_logs
            WHERE ts >= ? ORDER BY ts ASC;
            """
            var stmt: OpaquePointer?
            var rows: [OpsAnalytics.Row] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_double(stmt, 1, since)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    rows.append(OpsAnalytics.Row(
                        ts: sqlite3_column_double(stmt, 0),
                        action: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
                        source: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "system",
                        itemId: sqlite3_column_text(stmt, 3).map { String(cString: $0) },
                        durMs: sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 4)
                    ))
                }
            }
            sqlite3_finalize(stmt)
            let out = rows
            DispatchQueue.main.async { completion(out) }
        }
        if readDB != nil { readQueue.async(execute: run) } else { dbQueue.async(execute: run) }
    }

    /// Filtered audit rows for the drawer's drill-down. Reading the 500 newest rows
    /// out of an unfiltered log is a census, not a lookup — every filter the drawer
    /// offers is applied in SQL against the same window as the aggregate.
    func fetchOperationLogs(
        limit: Int = 100,
        action: String? = nil,
        source: String? = nil,
        since: Double? = nil,
        completion: @escaping ([[String: Any]]) -> Void
    ) {
        let run: () -> Void = { [weak self] in
            guard let self = self, let db = self.readDB ?? self.db else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let lim = max(1, min(limit, 500))
            var clauses: [String] = []
            if since != nil { clauses.append("ts >= ?") }
            if action?.isEmpty == false { clauses.append("action = ?") }
            if source?.isEmpty == false { clauses.append("source = ?") }
            let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let sql = """
            SELECT id, ts, action, item_id, content_hash, detail, source, dur_ms
            FROM operation_logs \(whereSQL) ORDER BY ts DESC LIMIT ?;
            """
            var stmt: OpaquePointer?
            var rows: [[String: Any]] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                var idx: Int32 = 1
                if let since { sqlite3_bind_double(stmt, idx, since); idx += 1 }
                if let action, !action.isEmpty { self.bindText(stmt, idx, action); idx += 1 }
                if let source, !source.isEmpty { self.bindText(stmt, idx, source); idx += 1 }
                sqlite3_bind_int(stmt, idx, Int32(lim))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    var row: [String: Any] = [:]
                    row["id"] = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                    let ots = sqlite3_column_double(stmt, 1)
                    row["ts"] = ots
                    row["timeLocal"] = ClipTimeFormat.displayWall(unix: ots)
                    row["action"] = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                    row["itemId"] = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? NSNull()
                    row["contentHash"] = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? NSNull()
                    row["detail"] = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? NSNull()
                    row["source"] = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""
                    row["durMs"] = sqlite3_column_type(stmt, 7) == SQLITE_NULL
                        ? NSNull()
                        : sqlite3_column_double(stmt, 7)
                    rows.append(row)
                }
            }
            sqlite3_finalize(stmt)
            let out = rows
            DispatchQueue.main.async { completion(out) }
        }
        if readDB != nil { readQueue.async(execute: run) } else { dbQueue.async(execute: run) }
    }

    @discardableResult
    private func pruneOperationLogs(maxAgeDays: Int, limit: Int) -> Int {
        guard let db = db else { return 0 }
        let cutoff = Date().timeIntervalSince1970 - Double(maxAgeDays) * 86400
        let sql = "DELETE FROM operation_logs WHERE id IN (SELECT id FROM operation_logs WHERE ts < ? ORDER BY ts ASC LIMIT ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        sqlite3_bind_double(stmt, 1, cutoff)
        sqlite3_bind_int(stmt, 2, Int32(limit))
        _ = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        return Int(sqlite3_changes(db))
    }

    // MARK: - Online backup / restore

    enum DBFileError: LocalizedError {
        case notOpen
        case openFailed(String)
        case backupFailed(String)
        case replaceFailed(String)

        var errorDescription: String? {
            switch self {
            case .notOpen: return "数据库未打开"
            case .openFailed(let s): return "打开失败: \(s)"
            case .backupFailed(let s): return "备份失败: \(s)"
            case .replaceFailed(let s): return "替换失败: \(s)"
            }
        }
    }

    private let backupQueue = DispatchQueue(label: "com.clipvault.database.backup", qos: .utility)

    func onlineBackup(to destURL: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        // Copy from a dedicated READ-ONLY connection on its own queue: WAL gives the reader
        // a consistent snapshot, so a 40MB+ backup no longer blocks user writes on dbQueue
        // (that was the db_write 1–3s spike).
        backupQueue.async { [weak self] in
            guard let self = self else {
                completion(.failure(DBFileError.notOpen))
                return
            }
            let started = Date().timeIntervalSince1970
            var src: OpaquePointer?
            if sqlite3_open_v2(self.dbPath.path, &src, SQLITE_OPEN_READONLY, nil) != SQLITE_OK || src == nil {
                if let s = src { sqlite3_close(s) }
                self.dbQueue.async {
                    self.onlineBackupCopy(from: self.db, destURL: destURL, startedAt: started, completion: completion)
                }
                return
            }
            self.onlineBackupCopy(from: src, destURL: destURL, startedAt: started) { result in
                if let s = src { sqlite3_close(s) }
                completion(result)
            }
        }
    }

    /// Copy `src` into `destURL`. Deliberately queue-agnostic: the source may be a read-only
    /// snapshot connection, so this must not assume it owns dbQueue.
    private func onlineBackupCopy(
        from src: OpaquePointer?,
        destURL: URL,
        startedAt: Double,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard let src else {
            completion(.failure(DBFileError.notOpen))
            return
        }
        try? FileManager.default.createDirectory(
            at: destURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: destURL.path) {
            try? FileManager.default.removeItem(at: destURL)
        }
        var dest: OpaquePointer?
        if sqlite3_open(destURL.path, &dest) != SQLITE_OK {
            let msg = dest.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            if let dest { sqlite3_close(dest) }
            completion(.failure(DBFileError.openFailed(msg)))
            return
        }
        guard let destDB = dest else {
            completion(.failure(DBFileError.openFailed("nil handle")))
            return
        }
        guard let backup = sqlite3_backup_init(destDB, "main", src, "main") else {
            let msg = String(cString: sqlite3_errmsg(destDB))
            sqlite3_close(destDB)
            completion(.failure(DBFileError.backupFailed(msg)))
            return
        }
        var rc: Int32 = SQLITE_OK
        repeat {
            rc = sqlite3_backup_step(backup, 64)
            if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                sqlite3_sleep(25)
                continue
            }
        } while rc == SQLITE_OK || rc == SQLITE_BUSY || rc == SQLITE_LOCKED
        let finishRC = sqlite3_backup_finish(backup)
        if rc != SQLITE_DONE {
            let msg = String(cString: sqlite3_errmsg(destDB))
            sqlite3_close(destDB)
            try? FileManager.default.removeItem(at: destURL)
            completion(.failure(DBFileError.backupFailed("step=\(rc) finish=\(finishRC) \(msg)")))
            return
        }
        // Checkpoint the DESTINATION only — never the live source.
        sqlite3_exec(destDB, "PRAGMA wal_checkpoint(FULL);", nil, nil, nil)
        sqlite3_close(destDB)
        let ms = (Date().timeIntervalSince1970 - startedAt) * 1000
        if ms >= 200 {
            UiMetrics.shared.emit("db_write", durMs: ms, ok: true, payload: ["kind": "backup"])
        }
        self.dbQueue.async {
            _ = self.appendOperationLogSync(
                action: "backup",
                itemId: nil,
                contentHash: nil,
                detail: "dest=\(destURL.lastPathComponent)",
                source: "backup",
                durMs: ms
            )
        }
        completion(.success(()))
    }

    func itemCount(completion: @escaping (Int) -> Void) {
        performRead { [weak self] in
            guard let self = self, let db = self.readDB ?? self.db else {
                completion(0)
                return
            }
            var stmt: OpaquePointer?
            var count = 0
            if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM clipboard_items WHERE deleted_at IS NULL;", -1, &stmt, nil) == SQLITE_OK {
                if sqlite3_step(stmt) == SQLITE_ROW {
                    count = Int(sqlite3_column_int64(stmt, 0))
                }
                sqlite3_finalize(stmt)
            }
            completion(count)
            _ = db
        }
    }

    func replaceDatabaseFile(with sourceURL: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        dbQueue.async { [weak self] in
            guard let self = self else {
                completion(.failure(DBFileError.notOpen))
                return
            }
            // Whole-file swap + reopen + FTS/migration: the one operation whose cost
            // really matters here, so it is timed end to end.
            let restoreT0 = DispatchTime.now().uptimeNanoseconds
            guard FileManager.default.fileExists(atPath: sourceURL.path) else {
                completion(.failure(DBFileError.replaceFailed("source missing")))
                return
            }

            self.closeReadConnection()
            if let db = self.db {
                self.runOptimize()
                sqlite3_close(db)
                self.db = nil
            }

            let dest = self.dbPath
            let bak = dest.deletingLastPathComponent().appendingPathComponent("clipflow.pre-restore.db")
            do {
                if FileManager.default.fileExists(atPath: bak.path) {
                    try FileManager.default.removeItem(at: bak)
                }
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.moveItem(at: dest, to: bak)
                }
                for ext in ["-wal", "-shm"] {
                    let side = URL(fileURLWithPath: dest.path + ext)
                    try? FileManager.default.removeItem(at: side)
                }
                try FileManager.default.copyItem(at: sourceURL, to: dest)
            } catch {
                _ = self.openAndConfigure()
                completion(.failure(DBFileError.replaceFailed(error.localizedDescription)))
                return
            }

            if !self.openAndConfigure() {
                let msg = self.db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "reopen failed"
                completion(.failure(DBFileError.openFailed(msg)))
                return
            }
            self.createTables()
            self.migrateSchema()
            self.bootstrapFTSIfNeeded()
            self.migrateInlineBlobsToFiles(maxBatches: 200)
            self.peelArchiveHtmlOutOfRow()
            self.demoteDecorativeHtmlRows()
            self.backfillTextHashes(limit: 2000)
            self.runAnalyze()
            self.appendOperationLogSync(
                action: "restore_db",
                itemId: nil,
                contentHash: nil,
                detail: "from=\(sourceURL.lastPathComponent)",
                source: "backup",
                durMs: Double(DispatchTime.now().uptimeNanoseconds - restoreT0) / 1_000_000
            )
            completion(.success(()))
        }
    }

    deinit {
        maintenanceTimer?.cancel()
        maintenanceTimer = nil
        closeReadConnection()
        if let db = db {
            sqlite3_exec(db, "PRAGMA optimize;", nil, nil, nil)
            sqlite3_close(db)
        }
    }
}
