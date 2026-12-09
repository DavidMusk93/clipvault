#!/usr/bin/env python3
"""D0c: 合并语料 → 加权训练流 + 时间切分验证集（v5）。

v4 的坑：验证集是随机切分，同一篇笔记的前后段分居 train/valid → val_loss 0.1416
是"背下来了"。v5 改成**时间切分**：doc 的时间戳 < cutoff 进 train，否则进 valid。

用法:
  .venv/bin/python data/build_corpus.py --weighted [--cutoff 2026-12-01]
产物:
  corpus/all.txt            全部文档（不切分，供 tokenizer 训练/探针用）
  corpus/all_weighted.txt   仅 train 的加权流（训练用）
  corpus/valid.txt          仅 valid 的文档（评测用，不参与训练）
  corpus/splits.json        切分统计（每源 train/valid 文档数）
"""
import argparse
import hashlib
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from common import now_iso  # noqa: E402

OUT = Path(__file__).resolve().parent.parent / "corpus"
DEFAULT_CUTOFF = "2026-12-01"


def split_docs(text: str) -> list[str]:
    return [d for d in text.split("<|doc|>") if d.strip()]


def sha1(text: str) -> str:
    return hashlib.sha1(text.strip().encode()).hexdigest()


def dedupe(docs: list[str]) -> list[str]:
    """同组内文档级去重：笔记版本/repos/lark 重复率高，重复文档会把同一句话放大。"""
    seen, out = set(), []
    for d in docs:
        h = sha1(d)
        if h in seen:
            continue
        seen.add(h)
        out.append(d)
    return out


def sample_docs(docs: list[str], frac: float) -> list[str]:
    """确定性抽样（doc sha1 取模）：用于控制代码/文档的曝光量。

    注意与"按字节截断"的区别：这里每个进入的文档都是**完整文件**，
    抽样只决定"哪些文件参与"，且结果可复现（sha1 决定，不看顺序）。
    """
    if frac >= 1.0:
        return docs
    keep = []
    threshold = int(frac * 1000)
    for d in docs:
        h = int(sha1(d)[:8], 16) % 1000
        if h < threshold:
            keep.append(d)
    return keep


def load_ts() -> dict[str, float]:
    """corpus/ts_*.jsonl → {doc sha1: unix 秒}。"""
    m: dict[str, float] = {}
    for p in OUT.glob("ts_*.jsonl"):
        with p.open(encoding="utf-8") as f:
            for line in f:
                try:
                    r = json.loads(line)
                except Exception:
                    continue
                if r.get("sha1") and r.get("ts"):
                    m[r["sha1"]] = float(r["ts"])
    return m


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--weighted", action="store_true")
    ap.add_argument("--cutoff", default=DEFAULT_CUTOFF, help="YYYY-MM-DD（UTC，含当天之后为 valid）")
    ap.add_argument("--code-frac", type=float, default=1.0,
                    help="标准实现/文档的确定性抽样比例（1.0=全量；0.5=按 doc hash 取一半）")
    ap.add_argument("--stage", choices=["all", "personal"], default="all",
                    help="all=完整加权流；personal=只保留个人写作面（第二阶段 anneal 用）")
    args = ap.parse_args()
    cutoff = datetime.fromisoformat(args.cutoff).replace(tzinfo=timezone.utc).timestamp()

    parts = {}
    for name in ("clipflow", "nmem", "lark", "repos", "en_arxiv_csdb", "en_papers_classic",
                 "notes", "note_versions", "sessions", "sessions_prompts"):
        p = OUT / f"{name}.txt"
        if not p.exists():
            p = OUT / "categories" / f"{name}.txt"
        parts[name] = p.read_text(encoding="utf-8") if p.exists() else ""
    # 标准实现/权威文档（v5.1）：SQLite / Rust ref+book / Zig std / Linux 内核
    for cp in sorted(OUT.glob("code_*.txt")):
        parts[cp.stem] = cp.read_text(encoding="utf-8")
    (OUT / "all.txt").write_text("\n\n".join(v for v in parts.values() if v.strip()),
                                 encoding="utf-8")

    group_stats = {}
    split_stats = {}
    valid_docs: list[str] = []
    train_chars = 0
    if args.weighted:
        cat = OUT / "categories"
        ts = load_ts()

        def docs_of(name):
            p = cat / f"{name}.txt"
            if not p.exists():
                p = OUT / f"{name}.txt"
            return split_docs(p.read_text(encoding="utf-8")) if p.exists() else []

        weighted_groups = [
            ("compose", docs_of("compose"), 4),   # 笔记正文 = 最贴近补全目标
            ("note", docs_of("note"), 3),         # 手写笔记
            ("anno", docs_of("anno"), 4),         # 用户批注
            ("text", docs_of("text"), 1),         # 复制文本
            ("ocr", [d for i, d in enumerate(docs_of("ocr")) if i % 2 == 0], 1),  # OCR 减半
            ("notes", docs_of("notes"), 5),              # notebase 手写正文（v5 真源）
            ("note_versions", docs_of("note_versions"), 2),  # 版本演化（近似重复，克制）
            ("sessions_prompts", docs_of("sessions_prompts"), 4),  # 我的提问
            ("sessions", docs_of("sessions"), 1),        # 会话全文
            ("nmem", split_docs(parts["nmem"]), 2),
            ("lark", split_docs(parts["lark"]), 2),
            ("repos", split_docs(parts["repos"]), 2),
            ("code", sample_docs(sum((split_docs(parts[k]) for k in parts if k.startswith("code_")), []),
                                 args.code_frac), 1),
            ("arxiv", split_docs(parts["en_arxiv_csdb"]), 1),
            ("papers", split_docs(parts["en_papers_classic"]), 1),
        ]

        chunks = []
        seen_valid = set()
        for name, group, w in weighted_groups:
            uniq = dedupe(group)
            tr, va = [], []
            for d in uniq:
                t = ts.get(sha1(d))
                # 无时间戳的源（lark/arxiv/papers）没有"未来"概念 → 全进 train
                if t is not None and t >= cutoff:
                    va.append(d)
                else:
                    tr.append(d)
            for d in va:
                h = sha1(d)
                if h not in seen_valid:
                    seen_valid.add(h)
                    valid_docs.append(d)
            group_stats[name] = {"raw": len(group), "uniq": len(uniq), "weight": w}
            split_stats[name] = {"train": len(tr), "valid": len(va), "chars_train": sum(map(len, tr))}
            chunks.extend(tr * w)
            train_chars += sum(map(len, tr)) * w

        if args.stage == "personal":
            keep_names = {"compose", "note", "anno", "notes", "note_versions",
                          "sessions_prompts", "sessions"}
            chunks = []
            for name, group, w in weighted_groups:
                if name not in keep_names:
                    continue
                uniq = dedupe(group)
                chunks.extend(uniq * w)
            out_name = "personal_weighted.txt"
        else:
            out_name = "all_weighted.txt"
        (OUT / out_name).write_text("<|doc|>".join(chunks), encoding="utf-8")
        (OUT / "valid.txt").write_text("\n\n<|doc|>\n\n".join(valid_docs), encoding="utf-8")
        (OUT / "splits.json").write_text(json.dumps({
            "built": now_iso(), "cutoff": args.cutoff,
            "groups": split_stats,
            "valid_docs": len(valid_docs),
            "valid_chars": sum(map(len, valid_docs)),
            "train_weighted_chars": train_chars,
        }, ensure_ascii=False, indent=1), encoding="utf-8")

    merged = OUT / ("personal_weighted.txt" if (args.weighted and args.stage == "personal")
                    else "all_weighted.txt" if args.weighted else "all.txt")
    text = merged.read_text(encoding="utf-8")
    manifest = {
        "built": now_iso(),
        "sources": {k: {"chars": len(v)} for k, v in parts.items()},
        "group_stats": group_stats,
        "split": split_stats,
        "total_chars": len(text),
        "approx_tokens_bytes": len(text.encode("utf-8")),
        "files": sorted(p.name for p in OUT.glob("*") if p.is_file()),
    }
    (OUT / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8")
    print(json.dumps({k: manifest[k] for k in ("built", "total_chars", "approx_tokens_bytes")},
                     ensure_ascii=False, indent=1))
    for name, st in split_stats.items():
        print(f"  {name:18s} train={st['train']:>6}  valid={st['valid']:>5}"
              f"  train_chars={st['chars_train']:>10,}")
    print(f"  valid docs={len(valid_docs)} chars={sum(map(len, valid_docs)):,}")


if __name__ == "__main__":
    main()
