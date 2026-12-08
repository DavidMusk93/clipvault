#!/usr/bin/env python3
"""D0j: ClipVault session plane（PG）→ 语料：真实对话（提示 + 助手回复）。

为什么（v5 缺口）：agent 会话是用户「怎么想、怎么要求、怎么纠偏」的原始记录，
v4 语料里完全没有。1.44M hook_events 里真正有文本的只有两类：
  UserPromptSubmit.prompt          2,986 条 / 523,063 字符
  Stop.last_assistant_message      2,406 条 / 2,155,651 字符
tool_input / tool_response 是工具噪声（JSON、日志、diff），不整段入语料。

产物（私有，corpus/ 已 gitignore）：
  corpus/sessions.txt          doc = 一个会话（按时间序的「用户:/助手:」行）
  corpus/sessions.jsonl        中间层（一行一个消息，去重与增量用）
  corpus/sessions_manifest.json

用法:
  .venv/bin/python data/export_sessions.py [--force] [--min-chars 800] [--max-doc-chars 120000]
环境：
  CLIPVAULT_PG_DSN 或 CLIPVAULT_PG_PASSWORD_FILE（默认 ~/.config/clipvault/pg.password）
  默认连 127.0.0.1:55432（LaunchAgent 的 ssh -L 隧道）
"""
import argparse
import hashlib
import json
import os
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from common import DOC_SEPARATOR, clean_text, is_promising, now_iso  # noqa: E402

OUT = Path(__file__).resolve().parent.parent / "corpus"
WATERMARK = OUT / "watermark.json"
PG_PWFILE = Path.home() / ".config/clipvault/pg.password"
MAX_MSG_CHARS = 8_000
# 明显是工具输出/机器噪声开头的段落，不当作人话
NOISE_HEAD = re.compile(
    r"^\s*(\{|\[|<|diff --git|commit [0-9a-f]{7,}|\+\+\+|--- |Traceback|at [\w.$]+\(|"
    r"\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}|ERROR|WARN|INFO|DEBUG)", re.I)


def connect():
    import psycopg

    dsn = os.environ.get("CLIPVAULT_PG_DSN")
    if dsn:
        return psycopg.connect(dsn)
    pw_file = Path(os.environ.get("CLIPVAULT_PG_PASSWORD_FILE", PG_PWFILE))
    pw = pw_file.read_text().strip() if pw_file.exists() else ""
    return psycopg.connect(
        host=os.environ.get("CLIPVAULT_PG_HOST", "127.0.0.1"),
        port=int(os.environ.get("CLIPVAULT_PG_PORT", "55432")),
        dbname=os.environ.get("CLIPVAULT_PG_DB", "clipvault"),
        user=os.environ.get("CLIPVAULT_PG_USER", "clipvault"),
        password=pw,
        connect_timeout=8,
    )


def keep(text: str) -> str:
    """消息级门禁：清洗 → 去噪声 → 限长。"""
    text = clean_text(text or "").strip()
    if not text or len(text) < 2:
        return ""
    head = text.split("\n", 1)[0]
    if NOISE_HEAD.match(head) and len(text.split("\n", 1)[0]) < 200:
        # 只在首行明显是日志/JSON 且整条不长时才丢；长段落里的代码仍有价值
        if len(text) < 400:
            return ""
    if len(text) > MAX_MSG_CHARS:
        text = text[:MAX_MSG_CHARS] + "\n…[truncated]"
    return text


def fetch(since_ts=None):
    con = connect()
    try:
        cur = con.execute(
            """
            SELECT session_id, ts, hook_event, source, cwd, instance_id,
                   COALESCE(prompt, ''), COALESCE(last_assistant_message, '')
            FROM hook_events
            WHERE (prompt IS NOT NULL AND prompt <> '')
               OR (last_assistant_message IS NOT NULL AND last_assistant_message <> '')
            ORDER BY session_id, ts
            """
        )
        return cur.fetchall()
    finally:
        con.close()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--min-chars", type=int, default=800, help="会话总字符下限")
    ap.add_argument("--max-doc-chars", type=int, default=120_000)
    ap.add_argument("--max-docs", type=int, default=0, help="0 = 不限")
    args = ap.parse_args()

    OUT.mkdir(parents=True, exist_ok=True)
    wm = json.loads(WATERMARK.read_text()) if WATERMARK.exists() else {}
    seen: set[str] = set() if args.force else set(wm.get("session_msgs", []))

    rows = fetch()
    sessions: dict[str, dict] = {}
    new_msgs: list[str] = []
    dup = 0
    for sid, ts, kind, source, cwd, inst, prompt, asst in rows:
        text = keep(prompt) if prompt else keep(asst)
        if not text:
            continue
        h = hashlib.sha1(f"{sid}|{ts}|{kind}|{text}".encode()).hexdigest()
        if h in seen:
            dup += 1
            continue
        seen.add(h)
        new_msgs.append(h)
        s = sessions.setdefault(sid or "no-session", {
            "session_id": sid or "no-session", "cwd": cwd or "", "instance": inst or "",
            "first_ts": ts, "last_ts": ts, "msgs": []})
        s["last_ts"] = max(s["last_ts"], ts)
        s["first_ts"] = min(s["first_ts"], ts)
        s["msgs"].append({"ts": ts, "role": "用户" if prompt else "助手",
                          "source": source or "", "text": text})

    docs, user_docs, ts_rows, kept, dropped = [], [], [], 0, 0
    for s in sessions.values():
        msgs = s["msgs"]
        total = sum(len(m["text"]) for m in msgs)
        if total < args.min_chars or not is_promising("\n".join(m["text"] for m in msgs)):
            dropped += 1
            continue
        day = datetime.fromtimestamp(s["first_ts"].timestamp(), tz=timezone.utc).strftime("%Y-%m-%d")
        head = f"## 会话 {day} {s['instance']} {s['cwd']}".rstrip()
        body, used = [head], len(head)
        user_lines, user_used = [head], len(head)
        for m in msgs:
            line = f"{m['role']}：{m['text']}"
            if used + len(line) > args.max_doc_chars:
                body.append("…[truncated]")
                break
            body.append(line)
            used += len(line)
            if m["role"] == "用户" and user_used + len(line) <= args.max_doc_chars:
                user_lines.append(line)
                user_used += len(line)
        docs.append((s["last_ts"], "\n".join(body)))
        ts_rows.append((s["last_ts"].timestamp(), "\n".join(body)))
        if len(user_lines) > 1:
            user_docs.append((s["last_ts"], "\n".join(user_lines)))
            ts_rows.append((s["last_ts"].timestamp(), "\n".join(user_lines)))
        kept += 1

    docs.sort(key=lambda x: x[0])
    user_docs.sort(key=lambda x: x[0])
    if args.max_docs:
        docs = docs[-args.max_docs:]
        user_docs = user_docs[-args.max_docs:]
    text = DOC_SEPARATOR.join(d for _ts, d in docs)
    user_text = DOC_SEPARATOR.join(d for _ts, d in user_docs)

    (OUT / "sessions.txt").write_text(text, encoding="utf-8")
    (OUT / "sessions_prompts.txt").write_text(user_text, encoding="utf-8")
    with (OUT / "sessions.jsonl").open("w", encoding="utf-8") as f:
        for sid, s in sessions.items():
            s = dict(s)
            s["first_ts"] = s["first_ts"].isoformat()
            s["last_ts"] = s["last_ts"].isoformat()
            s["msgs"] = [dict(m, ts=m["ts"].isoformat()) for m in s["msgs"]]
            f.write(json.dumps(s, ensure_ascii=False) + "\n")

    with (OUT / "ts_sessions.jsonl").open("w", encoding="utf-8") as f:
        for ts, t in ts_rows:
            f.write(json.dumps({"ts": ts, "sha1": hashlib.sha1(t.strip().encode()).hexdigest()},
                               ensure_ascii=False) + "\n")
    wm["session_msgs"] = sorted(seen)[-200_000:]
    wm["sessions_updated_at"] = now_iso()
    WATERMARK.write_text(json.dumps(wm, ensure_ascii=False), encoding="utf-8")

    manifest = {
        "built": now_iso(),
        "rows_with_text": len(rows),
        "duplicates_skipped": dup,
        "sessions_total": len(sessions),
        "sessions_kept": kept,
        "sessions_dropped": dropped,
        "docs": len(docs),
        "chars": len(text),
        "prompt_docs": len(user_docs),
        "prompt_chars": len(user_text),
        "cwd_top": sorted(
            {s["cwd"] for s in sessions.values() if s["cwd"]},
        )[:20],
    }
    (OUT / "sessions_manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8")
    print(json.dumps(manifest, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
