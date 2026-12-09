#!/usr/bin/env python3
"""notebase 体检（只读）：逐篇回放 snapshot + updates，找出会毒化引擎的坏 update。

背景（2026-12-09 实修）：notebase.db 里一篇笔记的某条 update 与库内状态不兼容
（`crdt: Decode error: (text diff retains 49 items but state only has 0)`），
引擎整篇加载失败 → 该笔记**所有保存都被取消**（UI 里就是"保存异常"，每 30s 重试）。
删掉那条坏 update 后保存立刻恢复正常（1ms, ok:true）。

本工具只读：不修、不删。输出每篇的回放结果，坏 update 单独列出，供人工确认后再删。

用法:
  .venv/bin/python data/check_notebase.py [--db PATH] [--json OUT] [--limit N]
"""
import argparse
import json
import sqlite3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from export_notes import _doc_to_text, decode_blob  # noqa: E402

DEFAULT_DB = Path.home() / "Library/Application Support/Keepsake/notebase.db"


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--db", default=str(DEFAULT_DB))
    ap.add_argument("--json", default="")
    ap.add_argument("--limit", type=int, default=0, help="只查前 N 篇（0=全部）")
    ap.add_argument("--quiet", action="store_true", help="只在一行里输出汇总")
    ap.add_argument("--fail-on-bad", action="store_true", help="有坏 update/加载失败时退出码 1")
    args = ap.parse_args()

    import loro

    con = sqlite3.connect(f"file:{args.db}?mode=ro", uri=True)
    notes = con.execute("SELECT id, title, length(plain), snapshot_seq, seq_hi FROM notes").fetchall()
    if args.limit:
        notes = notes[: args.limit]

    report = {"db": str(args.db), "notes": len(notes), "ok": 0, "bad_update": [], "load_fail": []}
    for nid, title, plen, snap_seq, seq_hi in notes:
        snaps = con.execute(
            "SELECT seq, bytes FROM note_snapshots WHERE note_id=? ORDER BY seq DESC", (nid,)
        ).fetchall()
        if not snaps:
            report["load_fail"].append({"id": nid, "why": "no snapshot", "title": (title or "")[:40]})
            continue
        seq, blob = snaps[0]
        try:
            doc = loro.LoroDoc()
            doc.import_batch([decode_blob(blob)])
        except BaseException as e:
            report["load_fail"].append({"id": nid, "why": f"snapshot: {e}", "seq": seq,
                                        "title": (title or "")[:40]})
            continue
        applied = 0
        bad = []
        for useq, ublob in con.execute(
                "SELECT seq, bytes FROM note_updates WHERE note_id=? AND seq>? ORDER BY seq", (nid, seq)):
            try:
                doc.import_batch([decode_blob(ublob)])
                applied += 1
            except BaseException as e:
                bad.append({"seq": useq, "version": ublob[4] if ublob[:4] == b"IKS1" else None,
                            "bytes": len(ublob), "error": str(e)[:120]})
        if bad:
            report["bad_update"].append({"id": nid, "title": (title or "")[:40],
                                         "plain_len": plen, "seq_hi": seq_hi,
                                         "snapshot_seq": seq, "applied": applied, "bad": bad})
        else:
            report["ok"] += 1
    con.close()

    summary = {k: (v if not isinstance(v, list) else len(v)) for k, v in report.items()}
    if args.quiet:
        print(json.dumps(summary, ensure_ascii=False))
    else:
        print(json.dumps(summary, ensure_ascii=False, indent=1))
    for item in report["bad_update"]:
        print(f"  BAD {item['id']} {item['title']!r} plain={item['plain_len']} "
              f"applied={item['applied']} bad={[(b['seq'], b['version'], b['bytes']) for b in item['bad']]}")
    for item in report["load_fail"]:
        print(f"  FAIL {item['id']} {item['title']!r} {item['why']}")
    if args.json:
        Path(args.json).write_text(json.dumps(report, ensure_ascii=False, indent=1), encoding="utf-8")
    if args.fail_on_bad and (report["bad_update"] or report["load_fail"]):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
