#!/usr/bin/env python3
"""ckpt_sync.py — 在 Colab VM 上把 checkpoint / bundle 增量推到 ostore。

为什么（2026-12-09 事故）：ptrain2 跑完训练后 VM 被回收，bundle 只留在 VM 上，
本机什么都没拿到 → 2 小时 GPU 白烧。此后一律"边训边备份"：

  每 300s 检查 ckpt 是否变了（mtime+size），变了就 gzip 分片 PUT 到
  clipvault/models/ckpt/<tag>/ckpt_latest.pt.gz.partNNN + .manifest.json（含 md5/bytes）
  训练结束（--bundle）再把 export 出来的 bundle 目录打成 tar.gz 同样推上去。

用法（VM 上）:
  python ckpt_sync.py loop  --ckpt /content/checkpoints/ckpt_latest.pt --tag v52 &
  python ckpt_sync.py push  --ckpt /content/checkpoints/ckpt_latest.pt --tag v52
  python ckpt_sync.py bundle --dir /content/exports/<ver> --tag v52
"""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

PUB = "https://xyz69.top/ostore"
CHUNK = 8 * 1024 * 1024
TOKEN_FILE = Path("/content/.ostoken")


def token() -> str:
    return TOKEN_FILE.read_text().strip()


def put(t: str, path: str, data: bytes) -> bool:
    req = urllib.request.Request(f"{PUB}/api/files/{path}", data=data, method="PUT",
                                 headers={"Authorization": f"Bearer {t}", "User-Agent": "curl/8.7.1"})
    with urllib.request.urlopen(req, timeout=600) as r:
        return r.status == 200


def push_file(local: Path, tag: str, name: str) -> dict:
    t = token()
    raw = local.read_bytes()
    md5 = hashlib.md5(raw).hexdigest()
    parts = [raw[i:i + CHUNK] for i in range(0, len(raw), CHUNK)]
    for i, c in enumerate(parts):
        for attempt in range(4):
            try:
                if put(t, f"clipvault/models/ckpt/{tag}/{name}.part{i:03d}", c):
                    break
            except Exception as e:  # noqa: BLE001
                print(f"[sync] part {i} retry {attempt}: {e}", file=sys.stderr)
                time.sleep(3)
    manifest = {"name": name, "bytes": len(raw), "md5": md5, "parts": len(parts),
                "tag": tag, "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
    put(t, f"clipvault/models/ckpt/{tag}/{name}.manifest.json",
        json.dumps(manifest).encode())
    print(f"[sync] pushed {name} ({len(raw)/1e6:.0f}MB, {len(parts)} parts, md5 {md5[:8]})",
          file=sys.stderr)
    return manifest


def push_ckpt(ckpt: Path, tag: str) -> None:
    gz = Path("/tmp/_sync_ckpt.pt.gz")
    with gz.open("wb") as out:
        subprocess.run(["gzip", "-1", "-c", str(ckpt)], stdout=out, check=True)
    push_file(gz, tag, "ckpt_latest.pt.gz")
    gz.unlink(missing_ok=True)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["loop", "push", "bundle"])
    ap.add_argument("--ckpt", default="/content/checkpoints/ckpt_latest.pt")
    ap.add_argument("--dir", default="")
    ap.add_argument("--tag", required=True)
    ap.add_argument("--interval", type=int, default=300)
    args = ap.parse_args()

    if args.cmd == "push":
        push_ckpt(Path(args.ckpt), args.tag)
        return
    if args.cmd == "bundle":
        ver = Path(args.dir).name
        tar = Path(f"/tmp/bundle-{ver}.tar.gz")
        subprocess.run(["tar", "-czf", str(tar), "-C", str(Path(args.dir).parent), ver], check=True)
        push_file(tar, args.tag, f"bundle-{ver}.tar.gz")
        return

    last = (0, 0)
    while True:
        try:
            p = Path(args.ckpt)
            if p.exists():
                st = p.stat()
                if (st.st_mtime, st.st_size) != last:
                    last = (st.st_mtime, st.st_size)
                    push_ckpt(p, args.tag)
        except Exception as e:  # noqa: BLE001
            print(f"[sync] loop error: {e}", file=sys.stderr)
        time.sleep(args.interval)


if __name__ == "__main__":
    main()
