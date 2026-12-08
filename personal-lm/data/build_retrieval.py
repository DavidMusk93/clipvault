#!/usr/bin/env python3
"""构建检索索引（行级）：compose 最新版正文 + 手写笔记 + 复制文本 + nmem。
私有声像：输出 corpus/retrieval_lines.jsonl，只落本地（.gitignore 已含 corpus/）。
评测诚实性：排除 autocomplete 评测用的最新 60 条 compose item（与 eval 同 SQL）。
"""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from common import clean_line, now_iso  # noqa: E402

DB = Path.home() / "Library/Application Support/Keepsake/clipflow.db"
NMEM_CFG = Path.home() / ".nowledge-mem/config.json"
OUT = Path(__file__).resolve().parent.parent / "corpus" / "retrieval_lines.jsonl"
EVAL_EXCLUDE = 60


def add_doc(out: set, doc: str):
    for raw in doc.splitlines():
        line = clean_line(raw.strip())
        if line and 6 <= len(line) <= 200 and not line.startswith("<|"):
            out.add(line)


def main():
    import sqlite3
    con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
    lines: set[str] = set()

    # compose：评测排除集之外的全部最新版正文
    rows = con.execute(
        """SELECT body FROM compose_ops c
           WHERE c.item_id NOT IN (
             SELECT item_id FROM compose_ops c3
             WHERE c3.ts = (SELECT MAX(ts) FROM compose_ops c2 WHERE c2.item_id = c3.item_id)
             ORDER BY c3.ts DESC LIMIT ?
           )
             AND c.ts = (SELECT MAX(ts) FROM compose_ops c2 WHERE c2.item_id = c.item_id)""",
        (EVAL_EXCLUDE,),
    ).fetchall()
    for (body,) in rows:
        add_doc(lines, body or "")

    # 手写笔记 + 复制文本（去重后）
    for r in con.execute(
        """SELECT text_content FROM clipboard_items
           WHERE deleted_at IS NULL AND type IN ('note','text')
             AND text_content IS NOT NULL AND length(text_content) > 20
           GROUP BY content_hash"""
    ).fetchall():
        add_doc(lines, r[0])

    # notebase 手写正文 + agent 会话提问（v5 新增）：排除时间切分 valid（防评测泄漏）
    import hashlib
    ts_map = {}
    for tf in OUT.parent.glob("ts_*.jsonl"):
        for line in tf.read_text(encoding="utf-8").splitlines():
            try:
                r = json.loads(line)
            except Exception:
                continue
            if r.get("sha1"):
                ts_map[r["sha1"]] = r.get("ts", 0)
    cutoff = 1764547200.0  # 2026-12-01T00:00Z
    for name in ("notes.txt", "sessions_prompts.txt"):
        fp = OUT.parent / name
        if not fp.exists():
            continue
        for doc in fp.read_text(encoding="utf-8").split("<|doc|>"):
            doc = doc.strip()
            if not doc:
                continue
            if ts_map.get(hashlib.sha1(doc.encode()).hexdigest(), 0) >= cutoff:
                continue  # valid 文档不进检索（否则等于把答案提前塞给模型）
            add_doc(lines, doc)

    # 用户批注
    for r in con.execute(
        """SELECT user_note FROM clipboard_items
           WHERE deleted_at IS NULL AND user_note IS NOT NULL AND length(user_note) > 10"""
    ).fetchall():
        add_doc(lines, r[0])
    con.close()

    # nmem（自己的精炼记忆）：直读本地 store 快照（HTTP /memories 已下线）
    import sqlite3 as _sq
    nmem_db = Path(__file__).resolve().parent.parent.parent / ".tmp" / "nmem_store_ro.sqlite3"
    if nmem_db.exists():
        nc = _sq.connect(f"file:{nmem_db}?mode=ro&immutable=1", uri=True)
        tomb = {r[0] for r in nc.execute("SELECT edge_id FROM tombstones")}
        for edge_id, cj in nc.execute(
                "SELECT edge_id, canonical_json FROM canonical_objects WHERE object_type='Memory'"):
            if edge_id in tomb:
                continue
            try:
                m = json.loads(cj)
            except Exception:
                continue
            add_doc(lines, (m.get("title") or "") + "\n" + (m.get("content") or ""))
        nc.close()
    else:
        print(f"[retrieval] skip nmem（无快照 {nmem_db}）", file=sys.stderr)

    # 行级去泄漏：valid 文档里的行绝不进检索索引（含同篇旧版本、repos 重复行）。
    # 实测未去重时 valid 行有 30.5% 出现在索引里，会把 completion/semantic 分数抬高。
    vp = OUT.parent / "valid.txt"
    if vp.exists():
        vlines = {l.strip() for l in vp.read_text(encoding="utf-8").splitlines() if l.strip()}
        before = len(lines)
        lines = {l for l in lines if l not in vlines}
        print(json.dumps({"leak_dropped": before - len(lines)}, ensure_ascii=False))

    out_lines = sorted(lines)
    OUT.write_text("\n".join(out_lines), encoding="utf-8")
    print(json.dumps({"lines": len(out_lines), "built": now_iso()}, ensure_ascii=False))


if __name__ == "__main__":
    main()
