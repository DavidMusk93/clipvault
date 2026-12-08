#!/usr/bin/env python3
"""D0k: 文档时间戳索引 —— 让语料能按时间切分（train ≤ 截止 / valid > 截止）。

为什么需要：v4 的 autocomplete 评测 gold 取自 compose 最新版，而同一批文本又在
训练语料里 → 指标是"记忆"不是"泛化"（98M val_loss 0.1416 即证据）。v5 用时间
切分做验证集，先要有"每个 doc 来自什么时候"。

做法：每个源按 exporter 完全相同的拼装规则重算 doc 文本，落
  corpus/ts_<source>.jsonl   {"ts": <unix 秒>, "sha1": <doc sha1>}
（notes / sessions 由各自 exporter 直接写；这里补 clipflow / nmem / repos。）

用法: .venv/bin/python data/build_ts_index.py
"""
import hashlib
import json
import sqlite3
import sys
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from common import clean_text, is_promising, now_iso  # noqa: E402

OUT = Path(__file__).resolve().parent.parent / "corpus"
KEEPSAKE = Path.home() / "Library/Application Support/Keepsake"
CLIPFLOW = KEEPSAKE / "clipflow.db"
NMEM_DB = Path(__file__).resolve().parent.parent.parent / ".tmp" / "nmem_store_ro.sqlite3"


def sha1(text: str) -> str:
    return hashlib.sha1(text.strip().encode()).hexdigest()


def iso_ts(s: str | None) -> float | None:
    if not s:
        return None
    try:
        return datetime.fromisoformat(str(s).replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


def write(name: str, rows: list[tuple[float, str]]) -> int:
    seen, out = set(), []
    for ts, text in rows:
        if not text or ts is None:
            continue
        h = sha1(text)
        if h in seen:
            continue
        seen.add(h)
        out.append({"ts": ts, "sha1": h})
    p = OUT / f"ts_{name}.jsonl"
    with p.open("w", encoding="utf-8") as f:
        for r in out:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    return len(out)


def clipflow_rows() -> dict[str, list[tuple[float, str]]]:
    con = sqlite3.connect(f"file:{CLIPFLOW}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    out: dict[str, list] = {k: [] for k in ("compose", "note", "text", "ocr", "anno")}

    # compose：同 item_id 最新版（与 export_clipflow 一致）
    for r in con.execute(
        """SELECT title, body, ts FROM compose_ops c
           WHERE ts = (SELECT MAX(ts) FROM compose_ops c2 WHERE c2.item_id = c.item_id)"""
    ):
        body = clean_text(r["body"] or "")
        full = f"# {(r['title'] or '').strip()}\n\n{body}" if (r["title"] or "").strip() else body
        if is_promising(full, 20):
            out["compose"].append((r["ts"], full))

    # note / text / ocr / anno
    seen_hash = set()
    for r in con.execute(
        """SELECT content_hash, timestamp, type, text_content, ocr_text, user_note, judgment_text
           FROM clipboard_items WHERE deleted_at IS NULL"""
    ):
        ts = r["timestamp"]
        if r["type"] in ("note", "text") and r["text_content"]:
            if r["type"] == "text":
                if r["content_hash"] in seen_hash:
                    continue
                seen_hash.add(r["content_hash"])
            t = clean_text(r["text_content"])
            if t:
                out[r["type"]].append((ts, t))
        if r["ocr_text"]:
            t = clean_text(r["ocr_text"])
            if is_promising(t, 40):
                out["ocr"].append((ts, t))
        for col in ("user_note", "judgment_text"):
            if r[col] and len(r[col]) > 10:
                t = clean_text(r[col])
                if t:
                    out["anno"].append((ts, t))
    con.close()
    return out


def nmem_rows() -> list[tuple[float, str]]:
    if not NMEM_DB.exists():
        return []
    con = sqlite3.connect(f"file:{NMEM_DB}?mode=ro&immutable=1", uri=True)
    tomb = {r[0] for r in con.execute("SELECT edge_id FROM tombstones")}
    rows = []
    seen = set()
    for edge_id, cj in con.execute(
        "SELECT edge_id, canonical_json FROM canonical_objects WHERE object_type='Memory'"
    ):
        if edge_id in tomb:
            continue
        try:
            m = json.loads(cj)
        except Exception:
            continue
        mid = m.get("id") or edge_id
        if mid in seen:
            continue
        seen.add(mid)
        text = clean_text(f"{(m.get('title') or '')}\n{(m.get('content') or '')}".strip())
        if not is_promising(text):
            continue
        ts = iso_ts(m.get("updated_at") or m.get("created_at"))
        rows.append((ts, text))
    con.close()
    return rows


def repos_rows() -> list[tuple[float, str]]:
    sys.path.insert(0, str(Path(__file__).parent))
    import export_repos as ER

    rows = []
    for root in ER.REPOS:
        if not root.exists():
            continue
        for p in ER.iter_docs(root):
            try:
                text = clean_text(p.read_text(encoding="utf-8", errors="ignore"))
            except Exception:
                continue
            if not is_promising(text, 40):
                continue
            rel = str(p).replace(str(Path.home()), "~")
            rows.append((p.stat().st_mtime, f"## {rel}\n\n{text}"))
    return rows


def main() -> None:
    OUT.mkdir(parents=True, exist_ok=True)
    stats = {}
    for name, rows in clipflow_rows().items():
        stats[f"clipflow_{name}"] = write(f"clipflow_{name}", rows)
    stats["nmem"] = write("nmem", nmem_rows())
    stats["repos"] = write("repos", repos_rows())
    (OUT / "doc_ts_manifest.json").write_text(
        json.dumps({"built": now_iso(), "sources": stats}, ensure_ascii=False, indent=1),
        encoding="utf-8")
    print(json.dumps(stats, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
