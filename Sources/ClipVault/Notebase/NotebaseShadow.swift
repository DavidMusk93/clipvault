import Foundation
import SQLite3

#if NOTEBASE
import NotebaseFFI
#endif

/// Shadow copy of the note set in the notebase engine.
///
/// The authoritative path stays ClipVault's own storage: this mirrors every
/// saved note into an notebase vault so the engine can be exercised on real
/// data (search, warmth, backup) before it becomes the writer. It is:
///
/// * **opt-in** — `CLIPVAULT_NOTEBASE_SHADOW=1`, otherwise every call is a no-op;
/// * **off the request path** — work happens on its own serial queue, and a
///   failure is logged once, never surfaced to the editor;
/// * **projection-only** — it writes the markdown ClipVault already stores, so a
///   shadow vault can be thrown away and rebuilt at any time.
final class NotebaseShadow {
    static let shared = NotebaseShadow()

    /// Vault file, or nil when the shadow is disabled.
    let path: String?

    /// `CLIPVAULT_NOTEBASE_PRIMARY=1` moves the note write path into the engine:
    /// a note is written to the vault **first**, and only then projected into
    /// ClipVault's own tables. Off means the old path stays authoritative.
    let isPrimary: Bool

    private let queue = DispatchQueue(label: "clipvault.notebase.shadow", qos: .utility)
    private var vault: AnyObject?
    private var openFailed = false
    private var lastError: String?
    private var errorCount = 0
    private var syncSessions: [String: AnyObject] = [:]

    private init() {
        let env = ProcessInfo.processInfo.environment
        isPrimary = env["CLIPVAULT_NOTEBASE_PRIMARY"] == "1"
        guard isPrimary || env["CLIPVAULT_NOTEBASE_SHADOW"] == "1" else {
            path = nil
            return
        }
        let home = env["CLIPVAULT_HOME"]
            ?? (NSHomeDirectory() + "/Library/Application Support/Keepsake")
        path = env["CLIPVAULT_NOTEBASE_PATH"] ?? (home + "/notebase.db")
    }

    var enabled: Bool { path != nil }

    /// Mirror one note. `markdown` is ClipVault's stored body, `updatedAt` its
    /// timestamp.
    func mirror(id: String, markdown: String, updatedAt: Date) {
        #if NOTEBASE
        guard enabled, let path else { return }
        let ms = Int64(updatedAt.timeIntervalSince1970 * 1000)
        queue.async { [weak self] in
            guard let self, let vault = self.openVault(path) else { return }
            do {
                if let existing = try vault.load(id: id) {
                    try existing.setMarkdown(markdown: markdown)
                    _ = try vault.saveAndIndex(note: existing)
                } else {
                    _ = try vault.importMarkdown(
                        markdown: markdown,
                        id: id,
                        createdAt: ms,
                        updatedAt: ms
                    )
                }
            } catch {
                self.record(error)
            }
        }
        #else
        _ = (id, markdown, updatedAt)
        #endif
    }

    /// Engine-first write. Returns false when the engine refused, and the caller
    /// must then fail the save instead of letting the projection drift.
    func writePrimary(id: String, markdown: String, updatedAt: Date) -> Bool {
        #if NOTEBASE
        guard isPrimary, let path, let vault = openVault(path) else { return false }
        let ms = Int64(updatedAt.timeIntervalSince1970 * 1000)
        do {
            if let existing = try vault.load(id: id) {
                try existing.setMarkdown(markdown: markdown)
                _ = try vault.saveAndIndex(note: existing)
            } else {
                _ = try vault.importMarkdown(
                    markdown: markdown,
                    id: id,
                    createdAt: ms,
                    updatedAt: ms
                )
            }
            return true
        } catch {
            record(error)
            return false
        }
        #else
        _ = (id, markdown, updatedAt)
        return false
        #endif
    }

    /// Engine-first write with a self-repair attempt.
    ///
    /// 2026-12-09 事故：notebase 里**一条**不兼容的 update 会让引擎整篇加载失败
    /// （`crdt: Decode error: text diff retains 49 items but state only has 0`），
    /// 于是这篇笔记的**每一次保存都被取消**，用户只看到"保存异常"。
    ///
    /// 自愈：写入失败 → 删掉引擎侧的这篇 doc → 用同一份 markdown 重新 import
    /// → 读回校验 markdown 一致。成功则本次保存继续（repaired=true 供日志/指标）。
    func writePrimaryRepairing(id: String, markdown: String, updatedAt: Date) -> (ok: Bool, repaired: Bool) {
        #if NOTEBASE
        if writePrimary(id: id, markdown: markdown, updatedAt: updatedAt) {
            return (true, false)
        }
        guard enabled, let path, let vault = openVault(path) else {
            fputs("[notebase] repair skipped (vault unavailable) id=\(id)\n", stderr)
            return (false, false)
        }
        let ms = Int64(updatedAt.timeIntervalSince1970 * 1000)
        do {
            let deleted = try vault.delete(id: id)
            guard let fresh = try vault.importMarkdown(
                markdown: markdown,
                id: id,
                createdAt: ms,
                updatedAt: ms
            ) else {
                fputs("[notebase] repair failed (import returned nil) id=\(id) deleted=\(deleted)\n", stderr)
                return (false, false)
            }
            _ = try vault.saveAndIndex(note: fresh)
            // 读回校验：引擎真的能以"干净状态"重新加载这篇（normalize 后比较）
            guard let reloaded = try vault.load(id: id) else {
                fputs("[notebase] repair failed (reload nil) id=\(id)\n", stderr)
                return (false, false)
            }
            let got = reloaded.markdown().trimmingCharacters(in: .whitespacesAndNewlines)
            let want = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            guard got == want else {
                fputs("[notebase] repair verify mismatch id=\(id) want=\(want.count) got=\(got.count)\n", stderr)
                return (false, false)
            }
            fputs("[notebase] repaired note \(id) (dropped incompatible state, re-imported \(markdown.count) chars)\n", stderr)
            return (true, true)
        } catch {
            record(error)
            return (false, false)
        }
        #else
        _ = (id, markdown, updatedAt)
        return (false, false)
        #endif
    }

    /// 这篇笔记在引擎库里的历史快照（seq 从大到小）。
    ///
    /// 只读打开 notebase.db（`mode=ro`），不碰写入路径。还原本身需要解 loro blob，
    /// 由 `scripts/restore_note.py` 负责（它解码后用 agent API 整篇写回）。
    func noteHistory(id: String) -> [[String: Any]] {
        guard enabled, let path else { return [] }
        var db: OpaquePointer?
        let uri = "file:\(path)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            if db != nil { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = """
        SELECT seq, ts, length(bytes) FROM note_snapshots
        WHERE note_id = ? ORDER BY seq DESC LIMIT 50;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append([
                "seq": Int(sqlite3_column_int64(stmt, 0)),
                "ts": sqlite3_column_int64(stmt, 1),
                "bytes": Int(sqlite3_column_int64(stmt, 2)),
            ])
        }
        return out
    }

    /// 只读体检：逐篇 `vault.load(id:)`，把加载失败的 id 报出来。
    ///
    /// 一条不兼容的 update 会让引擎整篇加载失败（2026-12-09 事故）。写入路径现在
    /// 会自愈，但还需要**主动发现**：`GET /api/notes/_audit` 由 launchd 每小时打一次。
    func audit() -> [String: Any] {
        #if NOTEBASE
        guard enabled, let path, let vault = openVault(path), let ids = listNoteIds() else {
            return ["ok": false, "reason": "engine unavailable"]
        }
        let t0 = Date()
        var failed: [String] = []
        var loaded = 0
        for id in ids {
            do {
                if let note = try vault.load(id: id) {
                    loaded += 1
                    _ = note.markdown()   // 强制物化文本：坏 update 会在这里抛
                } else {
                    failed.append(id)
                }
            } catch {
                failed.append(id)
            }
        }
        return [
            "ok": failed.isEmpty,
            "engine": path,
            "notes": ids.count,
            "loaded": loaded,
            "failed": failed,
            "ms": Int(Date().timeIntervalSince(t0) * 1000),
        ]
        #else
        return ["ok": false, "reason": "notebase not compiled"]
        #endif
    }

    /// Every note id the engine currently holds (reconcile drift cleanup).
    func listNoteIds() -> [String]? {
        #if NOTEBASE
        guard let path, let vault = openVault(path) else { return nil }
        guard let notes = try? vault.list(limit: 100_000, offset: 0) else { return nil }
        return notes.map { $0.id }
        #else
        return nil
        #endif
    }

    /// The engine's markdown for a note (audit / repair).
    func engineMarkdown(id: String) -> String? {
        #if NOTEBASE
        guard let path, let vault = openVault(path) else { return nil }
        guard let note = try? vault.load(id: id) else { return nil }
        return note.markdown()
        #else
        _ = id
        return nil
        #endif
    }

    /// Writing sessions the engine recorded — the warmth reading once the engine
    /// owns the write path.
    func editSessions(id: String) -> Int? {
        #if NOTEBASE
        guard let path, let vault = openVault(path) else { return nil }
        guard let activity = try? vault.activity(id: id) else { return nil }
        return Int(activity.sessions) + (activity.inProgress ? 1 : 0)
        #else
        _ = id
        return nil
        #endif
    }

    /// Consistent copy of the vault, for the snapshot taken before a flip.
    func backup(to path: String) -> UInt64? {
        #if NOTEBASE
        guard let vaultPath = self.path, let vault = openVault(vaultPath) else { return nil }
        return try? vault.backupTo(path: path)
        #else
        _ = path
        return nil
        #endif
    }

    /// First message of a note sync ("here is what this vault has").
    func syncHello(note: String) -> Data? {
        #if NOTEBASE
        guard enabled, let session = self.session(note) else { return nil }
        return try? session.hello()
        #else
        _ = note
        return nil
        #endif
    }

    /// One step of a sync exchange. `changed` means the engine already holds
    /// new content that the host must project into its own tables.
    struct SyncOutcome {
        var outbound: [Data]
        var changed: Bool
        var markdown: String
        var title: String
    }

    func syncReceive(note: String, message: Data) -> SyncOutcome? {
        #if NOTEBASE
        guard enabled, let session = self.session(note) else { return nil }
        guard let step = try? session.receiveStep(message: message) else { return nil }
        return SyncOutcome(
            outbound: step.outbound,
            changed: step.changed,
            markdown: step.markdown,
            title: step.title
        )
        #else
        _ = (note, message)
        return nil
        #endif
    }

    /// Activity for a page of notes, in one engine query. Returns saves,
    /// sessions, in-progress flag and the newest edit time.
    func activities(notes: [String]) -> [String: [String: Any]] {
        #if NOTEBASE
        guard !notes.isEmpty, let path, let vault = openVault(path) else { return [:] }
        guard let rows = try? vault.activities(notes: notes) else { return [:] }
        var out: [String: [String: Any]] = [:]
        for row in rows {
            out[row.note] = [
                "saves": Int(row.activity.saves),
                "sessions": Int(row.activity.sessions),
                "inProgress": row.activity.inProgress,
                "lastEditAt": row.activity.lastEditAt,
            ]
        }
        return out
        #else
        _ = notes
        return [:]
        #endif
    }

    /// Drop a note from the shadow copy.
    /// Remove one note. Best effort: the tombstone must not fail on engine
    /// trouble — a reconcile pass removes whatever this misses.
    func forget(id: String) {
        #if NOTEBASE
        guard enabled, let path else { return }
        queue.async { [weak self] in
            guard let self, let vault = self.openVault(path) else { return }
            do {
                _ = try vault.delete(id: id)
            } catch {
                self.record(error)
            }
        }
        #else
        _ = id
        #endif
    }

    /// Notes whose body contains `query`, straight from the engine's index.
    func probe(query: String, limit: UInt32 = 10) -> [[String: Any]]? {
        #if NOTEBASE
        guard enabled, let path else { return nil }
        var out: [[String: Any]] = []
        queue.sync {
            guard let vault = openVault(path) else { return }
            guard let hits = try? vault.search(query: query, limit: limit) else { return }
            out = hits.map { ["id": $0.noteId, "title": $0.title, "snippet": $0.snippet] }
        }
        return out
        #else
        _ = (query, limit)
        return nil
        #endif
    }

    func stats() -> [String: Any]? {
        #if NOTEBASE
        guard enabled, let path else { return nil }
        var out: [String: Any]?
        queue.sync {
            guard let vault = openVault(path) else { return }
            guard let json = try? vault.statsJson() else { return }
            var payload = (try? JSONSerialization.jsonObject(with: Data(json.utf8)))
                as? [String: Any] ?? [:]
            payload["path"] = path
            payload["lastError"] = lastError
            payload["errorCount"] = errorCount
            out = payload
        }
        return out
        #else
        return nil
        #endif
    }

    #if NOTEBASE
    /// Sessions live per note; a transport may open, use and drop one per request.
    private func session(_ note: String) -> SyncHandle? {
        if let existing = syncSessions[note] as? SyncHandle { return existing }
        guard let path, let vault = openVault(path) else { return nil }
        guard let handle = try? vault.syncHandle(note: note) else { return nil }
        syncSessions[note] = handle as AnyObject
        return handle
    }

    private func openVault(_ path: String) -> VaultHandle? {
        if let vault = self.vault as? VaultHandle { return vault }
        if openFailed { return nil }
        do {
            let handle = try VaultHandle.open(path: path)
            self.vault = handle
            return handle
        } catch {
            openFailed = true
            fputs("[notebase-shadow] open failed (\(path)): \(error)\n", stderr)
            return nil
        }
    }

    private func record(_ error: Error) {
        errorCount += 1
        if lastError == nil {
            lastError = String(describing: error)
            fputs("[notebase-shadow] mirror failed: \(error)\n", stderr)
        }
    }
    #endif
}
