#!/usr/bin/env python3
"""D0l: 拼音 → 汉字候选表（pinyin_phrases.jsonl）。

为什么：Loro 编辑对里 963 条只有 61 条是"就地纠错"，而这 61 条绝大多数是
**拼音转汉字**（ci→词、shi→是、you→由、pin jing→瓶颈、xia→吓）。用户的"纠错"
在中文输入里首先是 IME 回转，不是英文拼写。

产物（私有，落 bundle）：
  pinyin_phrases.jsonl   {"p": "<无调拼音>", "h": [["词", 1234], ...top8]}
  pinyin_stats.json      覆盖率/候选数/门控建议

用法: .venv/bin/python data/build_pinyin_phrases.py [--top 8] [--min-count 3]
"""
import argparse
import json
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

from pypinyin import Style, lazy_pinyin

ROOT = Path(__file__).resolve().parent.parent
CORPUS = ROOT / "corpus"
BUNDLE = Path.home() / "Library/Application Support/Keepsake/models/personal-lm"
CJK_RUN = re.compile(r"[\u4e00-\u9fff]{1,6}")
# 只看真正的中文写作面：笔记、会话提问、compose、检索行
SOURCES = ["notes.txt", "sessions_prompts.txt", "retrieval_lines.jsonl"]


def lines():
    for name in SOURCES:
        p = CORPUS / name
        if not p.exists():
            continue
        text = p.read_text(encoding="utf-8", errors="ignore")
        for line in text.splitlines():
            line = line.strip()
            if 2 <= len(line) <= 400:
                yield line


def build_context_ngrams(args) -> dict:
    """带上下文的拼音 n-gram：pinyin 串 + 前一个汉字 → 候选汉字词。

    动机（2026-12-09 实测）：51 条真·纠错里绝大多数是 pinyin→hanzi，
    而一对一多表分不清 `哪xie→哪些` 和 `哪xie→哪类`；上下文（前一个字）能分开。
    """
    from collections import Counter, defaultdict

    table: dict[tuple[str, str], Counter] = defaultdict(Counter)
    for line in lines():
        for m in CJK_RUN.finditer(line):
            run = m.group(0)
            prev = line[m.start() - 1] if m.start() > 0 else ""
            if len(run) < 1:
                continue
            py = "".join(lazy_pinyin(run, style=Style.NORMAL))
            if 1 <= len(py) <= 12:
                table[(py, prev)][run] += 1
    out = {}
    for (py, prev), counter in table.items():
        total = sum(counter.values())
        if total < args.ctx_min_count:
            continue
        out[f"{py}\t{prev}"] = [[h, c] for h, c in counter.most_common(args.top)]
    return out


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--top", type=int, default=8)
    ap.add_argument("--min-count", type=int, default=3)
    ap.add_argument("--out", default=str(BUNDLE / "pinyin_phrases.jsonl"))
    ap.add_argument("--ctx-out", default=str(BUNDLE / "pinyin_context.json"))
    ap.add_argument("--ctx-min-count", type=int, default=2)
    args = ap.parse_args()

    table: dict[str, Counter] = defaultdict(Counter)
    n_lines = 0
    for line in lines():
        n_lines += 1
        for run in CJK_RUN.findall(line):
            py = "".join(lazy_pinyin(run, style=Style.NORMAL))
            if 1 <= len(py) <= 12:
                table[py][run] += 1

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    kept = 0
    with out.open("w", encoding="utf-8") as f:
        for py, counter in sorted(table.items(), key=lambda kv: -sum(kv[1].values())):
            total = sum(counter.values())
            if total < args.min_count:
                continue
            top = [[h, c] for h, c in counter.most_common(args.top)]
            f.write(json.dumps({"p": py, "n": total, "h": top}, ensure_ascii=False) + "\n")
            kept += 1

    ctx = build_context_ngrams(args)
    Path(args.ctx_out).write_text(json.dumps(ctx, ensure_ascii=False), encoding="utf-8")

    stats = {"lines": n_lines, "pinyin_keys": len(table), "kept": kept,
             "context_keys": len(ctx), "context_bytes": Path(args.ctx_out).stat().st_size,
             "bundle": str(out), "size": out.stat().st_size}
    (out.parent / "pinyin_stats.json").write_text(
        json.dumps(stats, ensure_ascii=False, indent=1), encoding="utf-8")
    print(json.dumps(stats, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
