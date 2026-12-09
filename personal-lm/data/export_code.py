#!/usr/bin/env python3
"""D0m v2: 官方发布版源码/手册入语料（可复现、完整子树、不做字节截断）。

v1 的问题（用户 2026-12-09 指出"半吊子"）：拿 GitHub master 快照 + 按字节上限
截断 → 选材随机（截在目录中间）、版本不可复现、内容是"半吊子"。

v2 原则：
1. **只用官方发布物**：kernel.org / sqlite.org / ftp.gnu.org / ziglang.org；
   GitHub 仓库用 `git ls-remote` 取 commit SHA 固定（不用 GitHub API，已 403）。
2. **完整子树选择**：按目录/后缀选，整文件进入，不做"到 X 字节就停"。
3. **可复现**：manifest 记录 version/url/sha256/files/chars；sha256 官方给了就校验。
4. **许可证**：GPL-2.0（Linux/GCC/glibc）、公共领域（SQLite）、MIT（Zig）、
   MIT/Apache-2.0（Rust 文档）。仅用于**本地私有模型**，产物按 PRIVACY.md 不外发。

用法:
  .venv/bin/python data/export_code.py [--only linux,sqlite,gcc,glibc,zig,rust] [--force]
产物:
  corpus/code_<name>.txt + corpus/code_manifest.json（原件缓存 Keepsake/code-cache）
"""
import argparse
import hashlib
import io
import json
import shutil
import subprocess
import sys
import tarfile
import urllib.request
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from common import DOC_SEPARATOR, clean_text, is_promising, now_iso  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "corpus"
CACHE = Path.home() / "Library/Application Support/Keepsake/code-cache"
MAX_FILE_BYTES = 800_000
SKIP_PARTS = ("/test/", "/tests/", "/testsuite/", "/fuzz", "/third_party/",
              "/vendor/", "/.git/", "/po/", "/locale/", "/doc/translations/")

# ---------------------------------------------------------------- 源定义
# select: 目录前缀（完整子树）；suffix: 文件后缀；exclude: 额外排除片段
SOURCES = {
    "linux": {
        "version": "6.12",
        "url": "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.tar.xz",
        "sha256": "b1a2562be56e42afb3f8489d4c2a7ac472ac23098f1ef1c1e40da601f54625eb",
        "kind": "tar.xz",
        "select": ["fs/", "mm/", "block/", "lib/", "include/linux/",
                   "Documentation/core-api/", "Documentation/filesystems/",
                   "Documentation/mm/", "Documentation/block/"],
        "suffix": (".c", ".h", ".rst", ".txt"),
        "license": "GPL-2.0",
        "why": "内核文档 + fs/mm/block/lib/include 核心实现（完整子树，非截断）",
    },
    "sqlite": {
        "version": "3550000",
        "url": "https://www.sqlite.org/2026/sqlite-src-3550000.zip",
        "sha256": None,          # 官方未在下载页给 sha256；记录 bytes 作为身份
        "kind": "zip",
        "select": ["src/", "ext/fts5/", "ext/rtree/", "ext/misc/", "tool/", "doc/"],
        "suffix": (".c", ".h", ".in", ".y", ".tcl", ".txt", ".md"),
        "license": "Public Domain",
        "why": "SQLite 官方 srC（含 fts5/rtree/misc 扩展与工具、文档）",
    },
    "gcc": {
        "version": "14.2.0",
        "url": "https://ftp.gnu.org/gnu/gcc/gcc-14.2.0/gcc-14.2.0.tar.xz",
        "sha256": None,
        "kind": "tar.xz",
        "select": ["gcc/doc/", "libstdc++-v3/doc/xml/manual/",
                   "libgomp/", "libstdc++-v3/src/c++17/"],
        "suffix": (".texi", ".xml", ".c", ".h", ".cc"),
        "license": "GPL-3.0 / GFDL",
        "why": "GCC 官方手册源（C/C++ 前端、invoke 选项）+ libstdc++ 手册与实现",
    },
    "glibc": {
        "version": "2.40",
        "url": "https://ftp.gnu.org/gnu/glibc/glibc-2.40.tar.xz",
        "sha256": None,
        "kind": "tar.xz",
        "select": ["manual/", "string/", "malloc/"],
        "suffix": (".texi", ".c", ".h"),
        "license": "LGPL-2.1",
        "why": "glibc 手册（libc 语义权威）+ string/malloc 实现",
    },
    "zig": {
        "version": "0.17.1",
        "url": "https://ziglang.org/download/0.17.1/zig-0.17.1.tar.xz",
        "sha256": None,
        "kind": "tar.xz",
        "select": ["lib/std/", "doc/"],
        "suffix": (".zig", ".html", ".md"),
        "license": "MIT",
        "why": "Zig 官方发行版标准库 + 语言参考",
    },
    "rust": {
        "version": "pinned",
        # Rust 语言规范 / Book 没有官方 tarball；用 git ls-remote 固定 commit，
        # 再用 codeload 按 SHA 下载（结果可复现，且不算 GitHub API 限流）。
        "repos": [
            ("rust_reference", "https://github.com/rust-lang/reference", "src/", (".md",)),
            ("rust_book", "https://github.com/rust-lang/book", "src/", (".md",)),
        ],
        "license": "MIT / Apache-2.0",
        "why": "Rust Reference（规范）+ The Rust Book（教学）",
    },
}


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def download(url: str, dest: Path, expected_sha: str | None = None) -> dict:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists() and dest.stat().st_size > 1024:
        got = sha256_of(dest)
        if not expected_sha or got == expected_sha:
            return {"cached": True, "bytes": dest.stat().st_size, "sha256": got}
        dest.unlink()
    print(f"[code] 下载 {url}", file=sys.stderr)
    req = urllib.request.Request(url, headers={"User-Agent": "curl/8.7.1"})
    with urllib.request.urlopen(req, timeout=900) as r, dest.open("wb") as f:
        shutil.copyfileobj(r, f, 1 << 20)
    got = sha256_of(dest)
    if expected_sha and got != expected_sha:
        raise SystemExit(f"sha256 不匹配: {url}\n  want {expected_sha}\n  got  {got}")
    return {"cached": False, "bytes": dest.stat().st_size, "sha256": got}


def git_sha(repo: str) -> str:
    out = subprocess.run(["git", "ls-remote", repo, "HEAD"],
                         capture_output=True, text=True, timeout=120)
    if out.returncode != 0 or not out.stdout.strip():
        raise SystemExit(f"git ls-remote 失败: {repo}: {out.stderr[:200]}")
    return out.stdout.split()[0]


def iter_members(path: Path, kind: str, select: list[str], suffix: tuple,
                 exclude=(), strip_top: bool = False):
    """产出 (相对路径, 文本)。只取 select 前缀下的完整文件，不做字节截断。

    strip_top=True 用于 GitHub codeload 包（顶层是 `<repo>-<sha>/`）。
    """
    prefix = select[0].split("/")[0] if select else ""
    if kind == "zip":
        zf = zipfile.ZipFile(path)
        for info in zf.infolist():
            if info.is_dir() or info.file_size == 0 or info.file_size > MAX_FILE_BYTES:
                continue
            name = info.filename
            if strip_top:
                name = name.split("/", 1)[-1]
            if not any(name.startswith(s) for s in select):
                continue
            if not name.endswith(suffix) or any(x in name for x in SKIP_PARTS + tuple(exclude)):
                continue
            try:
                text = zf.read(info).decode("utf-8", errors="ignore")
            except Exception:
                continue
            yield name[len(prefix):].lstrip("/"), text
        return
    mode = "r:xz" if kind == "tar.xz" else "r:gz"
    with tarfile.open(path, mode) as tf:
        for m in tf:
            if not m.isfile() or m.size == 0 or m.size > MAX_FILE_BYTES:
                continue
            name = m.name
            if strip_top:
                name = name.split("/", 1)[-1]
            if not any(name.startswith(s) for s in select):
                continue
            if not name.endswith(suffix) or any(x in name for x in SKIP_PARTS + tuple(exclude)):
                continue
            try:
                text = tf.extractfile(m).read().decode("utf-8", errors="ignore")
            except Exception:
                continue
            yield name[len(prefix):].lstrip("/"), text


def export_one(name: str, spec: dict, force: bool) -> dict:
    docs, chars, files = [], 0, 0
    prov = []
    if "repos" in spec:  # Rust：按 commit 固定
        for sub, repo, prefix, suffix in spec["repos"]:
            sha = git_sha(repo)
            tarball = CACHE / f"{sub}-{sha[:12]}.tar.gz"
            info = download(f"https://codeload.github.com/{repo.split('github.com/')[1]}"
                            f"/tar.gz/{sha}", tarball)
            prov.append({"repo": repo, "commit": sha, **info})
            for rel, text in iter_members(tarball, "tar.gz", (prefix,), suffix, strip_top=True):
                text = clean_text(text)
                if is_promising(text, 60):
                    doc = f"## {sub}/{rel}\n\n{text}"
                    docs.append(doc)
                    chars += len(doc)
                    files += 1
        stats = {"version": "commit-pinned", "files": files, "chars": chars,
                 "sources": prov, "license": spec["license"], "why": spec["why"]}
    else:
        dest = CACHE / f"{name}-{spec['version']}"
        info = download(spec["url"], dest, spec.get("sha256"))
        for rel, text in iter_members(dest, spec["kind"], spec["select"], spec["suffix"],
                                      strip_top=True):
            text = clean_text(text)
            if not is_promising(text, 60):
                continue
            doc = f"## {name}/{rel}\n\n{text}"
            docs.append(doc)
            chars += len(doc)
            files += 1
        stats = {"version": spec["version"], "url": spec["url"], **info,
                 "files": files, "chars": chars, "select": spec["select"],
                 "license": spec["license"], "why": spec["why"]}
    (OUT / f"code_{name}.txt").write_text(DOC_SEPARATOR.join(docs), encoding="utf-8")
    print(f"[code] {name}: {files} files / {chars/1e6:.1f}M chars", file=sys.stderr)
    return stats


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--force", action="store_true")
    args = ap.parse_args()
    want = [s for s in (args.only.split(",") if args.only else SOURCES) if s]

    OUT.mkdir(parents=True, exist_ok=True)
    CACHE.mkdir(parents=True, exist_ok=True)
    manifest = {"built": now_iso(), "sources": {}}
    for name in want:
        spec = SOURCES.get(name)
        if not spec:
            print(f"[code] 未知源 {name}", file=sys.stderr)
            continue
        if args.force:
            for p in CACHE.glob(f"{name}-*"):
                p.unlink()
        manifest["sources"][name] = export_one(name, spec, args.force)
    (OUT / "code_manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8")
    total = sum(v["chars"] for v in manifest["sources"].values())
    print(json.dumps({"sources": {k: {"files": v["files"], "chars": v["chars"],
                                      "version": v.get("version")}
                                  for k, v in manifest["sources"].items()},
                      "total_chars": total}, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
