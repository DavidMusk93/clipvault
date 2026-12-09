#!/usr/bin/env python3
"""restore_note.py — 把一篇 notebase 笔记还原到某个历史快照（受支持的操作）。

为什么需要（2026-12-09 事故）：那篇笔记被我手工用 plain 覆盖成纯文本、标题被截断，
只能靠临时脚本解码 CRDT 快照 + 手写 HTTP 才救回来。现在把它固化成工具：

  # 列出这篇的历史快照（seq / 时间 / 字符数）
  scripts/cv-note-restore --list --note <id>

  # 预览某个快照（不写）
  scripts/cv-note-restore --note <id> --seq 1600 --dry-run

  # 还原（agent API，merge=false + force=true；先拉当前 hash 保证 CAS 命中）
  scripts/cv-note-restore --note <id> --seq 1600

实现要点：
- 快照解码：`notebase.db` → `IKS1` 容器（version 1=zstd，version 0=未压缩）→ loro snapshot。
- markdown 由 blocks 的 kind 渲染（heading/bullet/code/divider/quote），
  与 app 的 markdown 约定一致；标题写成首行 `# title`。
- 写入走 `/api/notes`（CLIPVAULT_AGENT_API），token 读 `config/agent-token`。
- 写后校验：GET 回来的 `textContent` 必须与还原文本一致，否则报错退出。
"""
import argparse
import json
import os
import sqlite3
import sys
import urllib.error
import urllib.request
from pathlib import Path

HOME = Path.home()
KS = HOME / "Library/Application Support/Keepsake"
DEFAULT_DB = KS / "notebase.db"
TOKEN_FILE = KS / "config/agent-token"
BASE = os.environ.get("CLIPVAULT_API", "http://127.0.0.1:8080")


def decode_blob(blob: bytes) -> bytes:
    import zstandard as zstd

    if blob[:4] == b"IKS1" and len(blob) > 5:
        ver, payload = blob[4], blob[5:]
        if ver == 0:
            return payload
        if ver == 1:
            i = payload.find(b"\x28\xb5\x2f\xfd")
            if i < 0:
                return b""
            return zstd.ZstdDecompressor().decompress(payload[i:], max_output_size=512 * 1024 * 1024)
    return b""


def render(blocks, depth=0, out=None):
    out = [] if out is None else out
    for b in blocks:
        m = b.get("meta") or {}
        kind, text = m.get("kind"), m.get("text") or ""
        ind = "    " * depth
        if kind == "heading_1":
            out.append(f"{ind}# {text}")
        elif kind == "heading_2":
            out.append(f"{ind}## {text}")
        elif kind == "heading_3":
            out.append(f"{ind}### {text}")
        elif kind == "bulleted_list_item":
            out.append(f"{ind}- {text}")
        elif kind == "numbered_list_item":
            out.append(f"{ind}1. {text}")
        elif kind == "code":
            out.append(f"{ind}```{m.get('lang', '')}\n{text}\n{ind}```")
        elif kind == "divider":
            out.append(f"{ind}---")
        elif kind == "quote":
            out.append(f"{ind}> {text}")
        else:
            out.append(f"{ind}{text}")
        if b.get("children"):
            render(b["children"], depth + 1, out)
    return out


def load_snapshot(con, note_id: str, seq: int):
    import loro

    row = con.execute(
        "SELECT bytes FROM note_snapshots WHERE note_id=? AND seq=?", (note_id, seq)
    ).fetchone()
    if not row:
        raise SystemExit(f"快照不存在: note={note_id} seq={seq}")
    doc = loro.LoroDoc()
    doc.import_batch([decode_blob(row[0])])
    return doc.get_deep_value()


def api(method: str, path: str, payload=None, token=None):
    req = urllib.request.Request(
        BASE + path,
        data=(json.dumps(payload).encode() if payload is not None else None),
        headers={"content-type": "application/json", "authorization": f"Bearer {token}"},
        method=method,
    )
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read())
        except Exception:
            return e.code, {}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--note", required=True, help="笔记 id（UUID）")
    ap.add_argument("--seq", type=int, default=None, help="目标快照 seq（用 --list 查）")
    ap.add_argument("--list", action="store_true", help="只列历史快照")
    ap.add_argument("--dry-run", action="store_true", help="只打印还原后的 markdown，不写")
    ap.add_argument("--db", default=str(DEFAULT_DB))
    args = ap.parse_args()

    con = sqlite3.connect(f"file:{args.db}?mode=ro", uri=True)
    rows = con.execute(
        "SELECT seq, ts, bytes FROM note_snapshots WHERE note_id=? ORDER BY seq DESC",
        (args.note,),
    ).fetchall()
    if not rows:
        raise SystemExit(f"无快照: {args.note}")

    if args.list:
        for seq, ts, blob in rows:
            try:
                doc = load_snapshot(con, args.note, seq)
                chars = len("\n".join(render(doc.get("blocks") or [])))
                title = doc.get("title") or ""
            except Exception as e:  # noqa: BLE001
                chars, title = -1, f"<decode failed: {e}>"
            import datetime

            when = datetime.datetime.fromtimestamp(ts / 1000).strftime("%Y-%m-%d %H:%M:%S")
            print(f"seq={seq:<6} {when}  chars={chars:<6} {title[:48]}")
        return

    if args.seq is None:
        raise SystemExit("需要 --seq（或 --list 先看有哪些）")
    doc = load_snapshot(con, args.note, args.seq)
    title = doc.get("title") or ""
    body = "\n\n".join(render(doc.get("blocks") or []))
    markdown = f"# {title}\n\n{body}" if title else body
    print(f"[restore] seq={args.seq} title={title!r} chars={len(markdown)}")
    if args.dry_run:
        print(markdown[:2000])
        return

    token = TOKEN_FILE.read_text().strip()
    st, cur = api("GET", f"/api/notes/{args.note}", token=token)
    if st != 200:
        raise SystemExit(f"拉当前笔记失败: {st} {cur}")
    item = cur.get("item") or cur.get("note") or {}
    st, res = api(
        "POST",
        "/api/notes",
        {"body": body, "title": title or None, "id": args.note,
         "parentHash": item.get("contentHash"), "merge": False, "force": True},
        token=token,
    )
    print("[restore] save", st, res.get("ok"), res.get("message") or res.get("status") or "")
    if st != 200 or not res.get("ok"):
        raise SystemExit(1)

    st, after = api("GET", f"/api/notes/{args.note}", token=token)
    got = (after.get("item") or {}).get("textContent") or ""
    if got.strip() != markdown.strip():
        print(f"[restore] 校验不一致：want {len(markdown)} got {len(got)}", file=sys.stderr)
        raise SystemExit(2)
    print(f"[restore] OK 校验一致 ({len(got)} 字符)")


if __name__ == "__main__":
    main()
