#!/usr/bin/env python3
"""D0c: 合并语料 → corpus/all.txt + corpus/manifest.json（统计落盘）。"""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from common import now_iso

OUT = Path(__file__).resolve().parent.parent / "corpus"


def split_docs(text: str) -> list[str]:
    return [d for d in text.split("<|doc|>") if d.strip()]


def dedupe(docs: list[str]) -> list[str]:
    """同组内文档级去重（sha1）：笔记版本/repos/lark 之间重复率高，
    重复文档会在加权里被放大成"同一句话出现 N 次"。"""
    import hashlib

    seen, out = set(), []
    for d in docs:
        h = hashlib.sha1(d.strip().encode()).hexdigest()
        if h in seen:
            continue
        seen.add(h)
        out.append(d)
    return out


def main() -> None:
    weighted = "--weighted" in sys.argv
    parts = {}
    for name in ("clipflow", "nmem", "lark", "repos", "en_arxiv_csdb", "en_papers_classic",
                 "notes", "note_versions", "sessions", "sessions_prompts"):
        p = OUT / f"{name}.txt"
        if not p.exists():
            p = OUT / "categories" / f"{name}.txt"
        parts[name] = p.read_text(encoding="utf-8") if p.exists() else ""
    merged = OUT / "all.txt"
    merged.write_text("\n\n".join(v for v in parts.values() if v.strip()), encoding="utf-8")

    if weighted:
        # 打字面加权：用户手写的 ×4/×3，OCR 噪声 ×0.5，nmem(自己写的精炼记忆) ×2
        cat = OUT / "categories"
        def docs_of(name):
            p = cat / f"{name}.txt"
            if not p.exists():
                p = OUT / f"{name}.txt"
            return split_docs(p.read_text(encoding="utf-8")) if p.exists() else []
        weighted_groups = [
            ("compose", docs_of("compose"), 4),   # 笔记正文 = 最贴近补全目标
            ("note", docs_of("note"), 3),      # 手写笔记
            ("anno", docs_of("anno"), 4),      # 用户批注
            ("text", docs_of("text"), 1),      # 复制文本
            ("ocr", [d for i, d in enumerate(docs_of("ocr")) if i % 2 == 0], 1),  # OCR 减半
            ("notes", docs_of("notes"), 5),          # notebase 手写正文（v5 真源）
            ("note_versions", docs_of("note_versions"), 2),  # 笔记版本演化（同一篇的近似重复，克制加权）
            ("sessions_prompts", docs_of("sessions_prompts"), 4),  # agent 会话里"我的提问"= 真实表达
            ("sessions", docs_of("sessions"), 1),       # 会话全文（助手部分只学结构与术语）
        ]
        nmem_docs = split_docs(parts["nmem"])
        lark_docs = split_docs(parts["lark"])
        repos_docs = split_docs(parts["repos"])
        # 英文域语料：克制加权（词汇/语法骨架，防正式书面语盖过个人风格）
        arxiv_docs = split_docs(parts["en_arxiv_csdb"])
        papers_docs = split_docs(parts["en_papers_classic"])
        chunks = []
        group_stats = {}
        for name, group, w in weighted_groups:
            uniq = dedupe(group)
            group_stats[name] = {"raw": len(group), "uniq": len(uniq), "weight": w}
            chunks.extend(uniq * w)
        for name, docs, w in (("nmem", nmem_docs, 2), ("lark", lark_docs, 2),
                              ("repos", repos_docs, 2), ("arxiv", arxiv_docs, 1),
                              ("papers", papers_docs, 1)):
            uniq = dedupe(docs)
            group_stats[name] = {"raw": len(docs), "uniq": len(uniq), "weight": w}
            chunks.extend(uniq * w)
        merged = OUT / "all_weighted.txt"
        merged.write_text("<|doc|>".join(chunks), encoding="utf-8")

    text = merged.read_text(encoding="utf-8")
    manifest = {
        "built": now_iso(),
        "sources": {k: {"chars": len(v)} for k, v in parts.items()},
        "group_stats": group_stats if weighted else {},
        "total_chars": len(text),
        "approx_tokens_bytes": len(text.encode("utf-8")),
        "files": sorted(p.name for p in OUT.glob("*") if p.is_file()),
    }
    (OUT / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8"
    )
    print(json.dumps(manifest, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
