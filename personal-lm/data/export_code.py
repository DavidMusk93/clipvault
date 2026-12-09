#!/usr/bin/env python3
"""D0m: 标准实现 / 权威文档入语料（SQLite、Rust reference/book、Zig std、Linux 内核）。

为什么（用户裁决 2026-12-09）：标准的实现与文档"很有价值"——它们是领域词汇、
API 惯用法、错误处理范式的**高密度真源**，比仓库里零散的设计稿更"教科书"。

约束（不这么做会把个人风格冲掉）：
- **有界取材**：每个源按字符上限截断（默认 25M 字），只取核心目录/后缀；
- **不用 GitHub API**（限流 403），全部走 codeload tarball；
- **不落 git**：抓下来的原件缓存在 Keepsake/code-cache（不在仓库内），
  corpus/ 本来就 gitignore；
- **权重 ×1**：代码/文档只补充领域骨架，个人写作面仍是主力（notes×5、compose×4）。

用法:
  .venv/bin/python data/export_code.py [--only sqlite,rust_ref,rust_book,zig_std,linux] [--cap-mb 25]
产物:
  corpus/code_<name>.txt + corpus/code_manifest.json
"""
import argparse
import io
import json
import os
import subprocess
import sys
import tarfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from common import DOC_SEPARATOR, clean_text, is_promising, now_iso  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "corpus"
CACHE = Path.home() / "Library/Application Support/Keepsake/code-cache"

# name → (tarball url, member 谓词, 后缀, 说明)
SOURCES = {
    "sqlite": {
        "url": "https://codeload.github.com/sqlite/sqlite/tar.gz/refs/heads/{branch}",
        "match": lambda p: p.startswith("src/") or p == "src/sqlite.h.in",
        "suffix": (".c", ".h", ".in", ".y", ".txt"),
        "why": "SQLite 官方镜像源码（公共领域，C 语言教材级实现）",
    },
    "rust_ref": {
        "url": "https://codeload.github.com/rust-lang/reference/tar.gz/refs/heads/{branch}",
        "match": lambda p: p.startswith("src/") or "/src/" in p,
        "suffix": (".md",),
        "why": "Rust Reference（语言规范，MIT/Apache-2.0）",
    },
    "rust_book": {
        "url": "https://codeload.github.com/rust-lang/book/tar.gz/refs/heads/{branch}",
        "match": lambda p: p.startswith("src/") or "/src/" in p,
        "suffix": (".md",),
        "why": "The Rust Book（教学最佳实践）",
    },
    "zig_std": {
        "url": "https://codeload.github.com/ziglang/zig/tar.gz/refs/heads/{branch}",
        "match": lambda p: p.startswith("lib/std/") or p == "doc/langref.html.in",
        "suffix": (".zig", ".html.in"),
        "why": "Zig 标准库 + 语言参考（MIT）",
    },
    "linux": {
        "url": "https://codeload.github.com/torvalds/linux/tar.gz/refs/heads/{branch}",
        # 只取文档 + 少数核心子系统：全内核 1.3GB 文本会直接淹没个人语料
        "match": lambda p: p.startswith("Documentation/") or p.startswith("mm/")
        or p.startswith("kernel/sched/") or p.startswith("fs/")
        or p.startswith("include/linux/"),
        "suffix": (".rst", ".c", ".h", ".txt"),
        "why": "Linux 内核文档 + mm/sched/fs 核心实现（GPL-2.0，仅供本地私有模型）",
    },
}

SKIP_PARTS = ("/test", "/tests/", "/fuzz", "/third_party/", "/vendor/", "/.git")
MAX_FILE_BYTES = 600_000


def fetch(name: str, spec: dict, cap_chars: int) -> tuple[list[str], dict]:
    import urllib.request

    CACHE.mkdir(parents=True, exist_ok=True)
    tarball = CACHE / f"{name}.tar.gz"
    if not tarball.exists() or tarball.stat().st_size < 1024:
        print(f"[code] 下载 {name} …", file=sys.stderr)
        last = None
        for branch in ("main", "master"):
            url = spec["url"].format(branch=branch)
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "curl/8.7.1"})
                with urllib.request.urlopen(req, timeout=900) as r, tarball.open("wb") as f:
                    while True:
                        buf = r.read(1 << 20)
                        if not buf:
                            break
                        f.write(buf)
                last = None
                break
            except Exception as e:  # noqa: BLE001
                last = e
                print(f"[code] {name}: branch {branch} 失败 {e}", file=sys.stderr)
        if last is not None:
            raise last
    print(f"[code] {name}: tarball {tarball.stat().st_size/1e6:.1f}MB", file=sys.stderr)

    docs: list[str] = []
    chars = 0
    files = 0
    skipped = 0
    with tarfile.open(tarball, "r:gz") as tf:
        for m in tf:
            if not m.isfile() or m.size == 0 or m.size > MAX_FILE_BYTES:
                continue
            rel = m.name.split("/", 1)[-1]  # 去掉顶层目录
            if any(s in rel for s in SKIP_PARTS):
                continue
            if not spec["match"](rel) or not rel.endswith(spec["suffix"]):
                continue
            if chars >= cap_chars:
                skipped += 1
                continue
            try:
                raw = tf.extractfile(m).read()
                text = raw.decode("utf-8", errors="ignore")
            except Exception:
                continue
            text = clean_text(text)
            if not is_promising(text, 60):
                continue
            doc = f"## {name}/{rel}\n\n{text}"
            docs.append(doc)
            chars += len(doc)
            files += 1
    return docs, {"files": files, "chars": chars, "cap": cap_chars, "skipped_after_cap": skipped,
                  "tarball_mb": round(tarball.stat().st_size / 1e6, 1), "why": spec["why"]}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="", help="逗号分隔的源名（默认全部）")
    ap.add_argument("--cap-mb", type=float, default=25.0, help="每个源的字符上限（MB≈1e6 字符）")
    args = ap.parse_args()
    want = [s for s in (args.only.split(",") if args.only else SOURCES.keys()) if s]
    cap = int(args.cap_mb * 1_000_000)

    OUT.mkdir(parents=True, exist_ok=True)
    manifest = {"built": now_iso(), "cap_chars": cap, "sources": {}}
    for name in want:
        spec = SOURCES.get(name)
        if not spec:
            print(f"[code] 未知源 {name}", file=sys.stderr)
            continue
        docs, stats = fetch(name, spec, cap)
        (OUT / f"code_{name}.txt").write_text(DOC_SEPARATOR.join(docs), encoding="utf-8")
        manifest["sources"][name] = stats
        print(f"[code] {name}: {stats['files']} files / {stats['chars']/1e6:.1f}M chars", file=sys.stderr)
    (OUT / "code_manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8")
    print(json.dumps(manifest, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
