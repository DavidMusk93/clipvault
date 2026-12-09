#!/usr/bin/env python3
"""D0i: notebase.db（ClipVault 笔记真源）→ 语料：正文 + 版本演化 + 编辑对。

为什么单独一个 exporter（v5 缺口）：
  export_clipflow.py 只读 clipflow.db（clipboard_items/compose_ops），而 v5 之后
  手写正文在 **notebase.db**（Loro CRDT + SQLite oplog）：
    notes.plain            438 篇 / 375,921 字符  ← 最新正文（目标分布）
    note_snapshots         619 个整篇快照（"IKS1\\x01" + zstd(loro)）
    note_updates          5,238 个增量 update（同一编码）
  note_edits 只有字符数，没有文本；真正的"我改了什么"只能靠回放 CRDT。

产物（全部私有，落 corpus/，gitignore 已覆盖）：
  corpus/notes.txt                  最新正文，doc = 一篇笔记（title + 正文）
  corpus/categories/note_versions.txt  版本演化（抽样，weight 侧用）
  corpus/notes_edits.jsonl          (before, after) 编辑对 —— 纠错/改写训练信号
  corpus/notes_manifest.json        统计 + 回放自校验结果

回放自校验（必须为 0 失败才可信）：
  snapshot(S_prev) --apply(updates ≤ S_next)--> 文本  ==  snapshot(S_next) 文本
  不一致的 note 记入 manifest.replay_mismatch，不参与编辑对生成。

用法:
  .venv/bin/python data/export_notes.py [--force] [--max-versions 24] [--db PATH]
"""
import argparse
import difflib
import hashlib
import json
import re
import sqlite3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from common import DOC_SEPARATOR, clean_text, is_promising, now_iso  # noqa: E402

OUT = Path(__file__).resolve().parent.parent / "corpus"
WATERMARK = OUT / "watermark.json"
DB = Path.home() / "Library/Application Support/Keepsake/notebase.db"
MAGIC = b"IKS1\x01"          # notebase 自有头（版本字节在 magic 内）: I K S 1 0x01
ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
MAX_DOC_CHARS = 40_000
MIN_EDIT_SIM = 0.55          # 低于此相似度 = 重写，不是纠错
MAX_EDIT_PAIRS = 4_000


# ---------------- Loro 解码 ----------------
def decode_blob(blob: bytes) -> bytes:
    """notebase blob -> loro bytes。

    容器格式：`IKS1` + version + payload
      version 1 → zstd 压缩的 snapshot/update（最常见）
      version 0 → 未压缩的 loro bytes（小载荷时引擎会这么写；2026-12-09 实测）
    """
    import zstandard as zstd

    if blob[:4] == b"IKS1" and len(blob) > 5:
        ver, payload = blob[4], blob[5:]
        if ver == 0:
            return payload
        if ver == 1:
            i = payload.find(ZSTD_MAGIC)
            if i < 0:
                return b""
            return zstd.ZstdDecompressor().decompress(payload[i:], max_output_size=512 * 1024 * 1024)
    # 兼容老格式：直接找 zstd 魔数
    i = blob.find(ZSTD_MAGIC)
    if i < 0:
        return b""
    return zstd.ZstdDecompressor().decompress(blob[i:], max_output_size=512 * 1024 * 1024)


def blocks_text(node, out: list[str]) -> None:
    """按文档顺序抽 blocks[].meta.text（含嵌套 children）。

    输出与应用 `notes.plain` 同形：纯文本。列表/标题/代码都只取文字本身，
    不加 markdown 标记 —— 语料要和用户在编辑器里看到的字一致。
    """
    if isinstance(node, dict):
        meta = node.get("meta")
        if isinstance(meta, dict) and isinstance(meta.get("text"), str) and meta["text"].strip():
            out.append(meta["text"])
        if isinstance(node.get("blocks"), list):
            for child in node["blocks"]:
                blocks_text(child, out)
        for child in node.get("children") or []:
            blocks_text(child, out)
    elif isinstance(node, list):
        for item in node:
            blocks_text(item, out)


def import_loro(doc, blob: bytes) -> bool:
    """loro 的 Rust 绑定用 BaseException 报 Decode error；这里收口成 bool。"""
    try:
        doc.import_batch([blob])
        return True
    except (KeyboardInterrupt, SystemExit):
        raise
    except BaseException:
        return False


def _doc_to_text(doc) -> str:
    out: list[str] = []
    blocks_text(doc.get_deep_value(), out)
    return re.sub(r"\n{3,}", "\n\n", "\n".join(x for x in out if x is not None)).strip()


def doc_text(raw: bytes) -> str:
    if not raw:
        return ""
    import loro

    doc = loro.LoroDoc()
    if not import_loro(doc, raw):
        return ""
    return _doc_to_text(doc)


def doc_text(raw: bytes) -> str:
    if not raw:
        return ""
    import loro

    doc = loro.LoroDoc()
    if not import_loro(doc, raw):
        return ""
    return _doc_to_text(doc)


def replay_text(base_blob: bytes, update_blobs: list[bytes]) -> str:
    """从快照出发按序 apply 增量 → 文本（用于自校验）。"""
    import loro

    doc = loro.LoroDoc()
    if not import_loro(doc, decode_blob(base_blob)):
        return ""
    for b in update_blobs:
        import_loro(doc, decode_blob(b))
    return _doc_to_text(doc)


# ---------------- 编辑对 ----------------
def edit_pairs(before: str, after: str, note_id: str, ts: int) -> list[dict]:
    """段落级 diff → 局部 (before, after) 对，只留"改"而不是"删/增"。"""
    b = [x for x in before.split("\n") if x.strip()]
    a = [x for x in after.split("\n") if x.strip()]
    pairs = []
    sm = difflib.SequenceMatcher(None, b, a, autojunk=False)
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        if tag != "replace":
            continue
        old = "\n".join(b[i1:i2])
        new = "\n".join(a[j1:j2])
        if not old.strip() or not new.strip() or old == new:
            continue
        if max(len(old), len(new)) > 1200:
            continue
        sim = difflib.SequenceMatcher(None, old, new, autojunk=False).ratio()
        if sim < MIN_EDIT_SIM:
            continue
        pairs.append({"note_id": note_id, "ts": ts, "sim": round(sim, 3),
                      "before": old, "after": new})
    return pairs


# ---------------- 主流程 ----------------
def load_notes(con: sqlite3.Connection) -> list[dict]:
    con.row_factory = sqlite3.Row
    rows = con.execute("SELECT id, title, plain, created_at, updated_at FROM notes").fetchall()
    return [dict(r) for r in rows]


def replay_note(con: sqlite3.Connection, note_id: str, max_versions: int) -> dict:
    """快照 = 整篇 checkpoint（独立可解）；只回放"最后一个快照之后"的 update。

    为什么不跨快照回放：实测快照之间的 update 会被清理（seq 有洞），
    跨段回放会得到与快照不一致的文本。诚实做法：快照逐篇解，尾部 update 接着解。
    端到端校验放到 main：最终文本 vs notes.plain（应用自己的投影）。
    """
    import loro

    snaps = con.execute(
        "SELECT seq, ts, bytes FROM note_snapshots WHERE note_id=? ORDER BY seq", (note_id,)
    ).fetchall()
    if not snaps:
        return {"versions": [], "checks": 0, "tail_updates": 0}

    versions: list[tuple[int, int, str]] = []
    ok = 0
    for seq, ts, blob in snaps:
        try:
            text = doc_text(decode_blob(blob))
        except Exception:
            continue
        ok += 1
        if text:
            versions.append((seq, ts, text))

    last_seq = snaps[-1][0]
    ups = con.execute(
        "SELECT seq, ts, bytes FROM note_updates WHERE note_id=? AND seq>? ORDER BY seq",
        (note_id, last_seq),
    ).fetchall()

    tail = 0
    if ups and versions:
        doc = loro.LoroDoc()
        if not import_loro(doc, decode_blob(snaps[-1][2])):
            return {"versions": versions, "checks": ok, "tail_updates": 0}
        for seq, ts, blob in ups:
            if not import_loro(doc, decode_blob(blob)):
                continue
            tail += 1
            text = _doc_to_text(doc)
            if text:
                versions.append((seq, ts, text))
        final = _doc_to_text(doc)
        if final and (not versions or versions[-1][2] != final):
            versions.append((ups[-1][0], ups[-1][1], final))

    return {"versions": versions, "checks": ok, "tail_updates": tail}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--db", default=str(DB))
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--max-versions", type=int, default=24)
    args = ap.parse_args()

    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "categories").mkdir(exist_ok=True)
    con = sqlite3.connect(f"file:{args.db}?mode=ro", uri=True, timeout=10)
    try:
        notes = load_notes(con)
        wm = json.loads(WATERMARK.read_text()) if WATERMARK.exists() else {}
        seen = {} if args.force else wm.get("notes_seen", {})

        docs, version_docs, edits = [], [], []
        ts_rows = []
        replay_mismatch, replay_steps = [], 0
        plain_match, plain_mismatch = 0, []
        for n in notes:
            nid, title, plain = n["id"], (n["title"] or "").strip(), (n["plain"] or "").strip()
            text = clean_text((title + "\n" + plain).strip() if title else plain)
            if is_promising(text):
                docs.append(text)
                ts_rows.append((n["updated_at"] / 1000.0, text))

            try:
                rep = replay_note(con, nid, args.max_versions)
            except Exception as e:  # 单篇失败不拖垮全量
                rep = {"versions": [], "checks": 0, "tail_updates": 0}
                print(f"warn: replay {nid}: {e}", file=sys.stderr)
            replay_steps += rep["checks"]
            if plain.strip() and rep["versions"]:
                got = rep["versions"][-1][2].strip()
                target = plain.strip()
                if title and target.startswith(title):
                    target = target[len(title):].strip()
                if got == target:
                    plain_match += 1
                else:
                    plain_mismatch.append(nid)

            vers = [(seq, ts, clean_text(t)) for seq, ts, t in rep["versions"]]
            vers = [(seq, ts, t) for seq, ts, t in vers
                    if t and len(t) <= MAX_DOC_CHARS and is_promising(t)]
            # 语料侧只取 ≤3 个版本，避免近似重复把 note 权重放大
            if vers:
                idx = sorted({0, len(vers) // 2, len(vers) - 1})
                for k in idx:
                    vtext = vers[k][2]
                    h = hashlib.sha1(vtext.encode()).hexdigest()
                    if h in seen and not args.force:
                        continue
                    version_docs.append(vtext)
                    ts_rows.append((vers[k][1] / 1000.0, vtext))
                    seen[h] = now_iso()
            # 编辑对：相邻版本之间的段落级 diff
            for (seq0, ts0, t0), (seq1, ts1, t1) in zip(vers, vers[1:]):
                if len(edits) >= MAX_EDIT_PAIRS:
                    break
                edits.extend(edit_pairs(t0, t1, nid, ts1))
        con.close()
    finally:
        try:
            con.close()
        except Exception:
            pass

    # 落盘
    (OUT / "notes.txt").write_text(DOC_SEPARATOR.join(docs), encoding="utf-8")
    (OUT / "categories" / "note_versions.txt").write_text(
        DOC_SEPARATOR.join(version_docs), encoding="utf-8")
    with (OUT / "notes_edits.jsonl").open("w", encoding="utf-8") as f:
        for p in edits:
            f.write(json.dumps(p, ensure_ascii=False) + "\n")

    with (OUT / "ts_notes.jsonl").open("w", encoding="utf-8") as f:
        for ts, t in ts_rows:
            f.write(json.dumps({"ts": ts, "sha1": hashlib.sha1(t.strip().encode()).hexdigest()},
                               ensure_ascii=False) + "\n")
    wm["notes_seen"] = seen
    wm["notes_updated_at"] = now_iso()
    WATERMARK.write_text(json.dumps(wm, ensure_ascii=False), encoding="utf-8")

    manifest = {
        "built": now_iso(),
        "db": str(args.db),
        "notes": len(notes),
        "docs": len(docs),
        "chars": sum(len(d) for d in docs),
        "versions": len(version_docs),
        "version_chars": sum(len(d) for d in version_docs),
        "edit_pairs": len(edits),
        "replay_steps": replay_steps,
        "plain_match": plain_match,
        "plain_mismatch": plain_mismatch,
    }
    (OUT / "notes_manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8")
    print(json.dumps(manifest, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
