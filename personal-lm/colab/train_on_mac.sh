#!/usr/bin/env bash
# train_on_mac.sh — 在另一台 Mac（M 系）上跑 personal-lm epoch3+ LoRA 训练。
# 数据/底座/脚本全从 ostore 拉，产物（adapter）推回 ostore，任何机器可部署。
#
# 前置：本机有 ssh cc 别名（token 经它临时读取）；python3 + pip。
# 用法: bash train_on_mac.sh [iters=8000]
set -euo pipefail
WORK="${CVLM_TRAIN_WORK:-$HOME/tmp/personal-lm-train}"
ITERS="${1:-8000}"
PLM="https://xyz69.top/ostore/api/files/clipvault/models/personal-lm"
mkdir -p "$WORK" && cd "$WORK"

# 0) token（只在内存/本文件系统临时）
ssh -o BatchMode=yes cc 'grep OSTORE_TOKEN /etc/ostore.env | cut -d= -f2' > .ostoken
TOK="$(cat .ostoken)"

# 1) 依赖
python3 -m pip install -q --user mlx "mlx-lm" 2>/dev/null || python3 -m pip install -q --user mlx-lm
PY="$(command -v python3)"

# 2) 拉训练脚本（本脚本自身也可从 ostore 更新）
curl -sf -H "Authorization: Bearer $TOK" "$PLM/cloud/epoch3/fetch_from_ostore.py" -o fetch_from_ostore.py

# 3) 拉数据 + 底座（md5 校验内建于脚本）
$PY fetch_from_ostore.py clipvault/models/personal-lm/cloud/epoch3/train.jsonl train.jsonl 8
$PY fetch_from_ostore.py clipvault/models/personal-lm/cloud/epoch3/valid.jsonl valid.jsonl 4
mkdir -p base
for f in config.json generation_config.json tokenizer.json tokenizer_config.json chat_template.jinja; do
  curl -sf -H "Authorization: Bearer $TOK" "$PLM/cloud/epoch2/base/$f" -o "base/$f"
done
$PY fetch_from_ostore.py clipvault/models/personal-lm/cloud/epoch2/base/model.safetensors base/model.safetensors 8
echo "== 数据与底座就绪 =="

# 4) 训练（mlx lora；16 层全投影风格：--num-layers 16；产物 = adapter，小文件）
$PY -m mlx_lm lora \
  --model base \
  --data . \
  --fine-tune-type lora \
  --num-layers 16 \
  --iters "$ITERS" \
  --batch-size 2 \
  --learning-rate 5e-5 \
  --steps-per-eval 200 \
  --adapter-path adapters_v4 \
  --save-every 500 \
  2>&1 | tee train.log
echo "== 训练完成 =="

# 5) 冒烟：adapter 加载试写
$PY -m mlx_lm generate --model base --adapter-file adapters_v4/adapters.safetensors \
  --prompt "## cf 迭代复盘\n- " --max-tokens 60 | tail -5

# 6) 推回 ostore（adapter 目录很小，几十 MB）
$PY - <<'EOF'
import json, sys, time, hashlib
from pathlib import Path
sys.path.insert(0, '.')
# 复用 fetch 的 token 读取方式
TOK = Path('.ostoken').read_text().strip()
PUB = "https://xyz69.top/ostore/api/files"
CHUNK = 8 * 1024 * 1024
name = "personal-adapter-v4"
version = time.strftime("%Y%m%d-%H%M%S")
base = f"clipvault/models/personal-lm/model_versions/{name}/{version}"
files = []
for p in sorted(Path('adapters_v4').rglob('*')):
    if not p.is_file(): continue
    rel = p.relative_to('adapters_v4').as_posix()
    data = p.read_bytes()
    n = (len(data) + CHUNK - 1) // CHUNK
    parts = []
    for i in range(n):
        c = data[i*CHUNK:(i+1)*CHUNK]
        pp = f"{base}/{rel}.part{i:03d}"
        req = __import__('urllib.request', fromlist=['x']).Request(
            f"{PUB}/{pp}", data=c, method="PUT",
            headers={"Authorization": f"Bearer {TOK}", "User-Agent": "curl/8.7.1"})
        __import__('urllib.request', fromlist=['x']).urlopen(req, timeout=300).read()
        parts.append({"path": f"{rel}.part{i:03d}", "bytes": len(c), "md5": hashlib.md5(c).hexdigest()})
    files.append({"path": rel, "bytes": len(data), "md5": hashlib.md5(data).hexdigest(),
                  "chunk": CHUNK, "parts": parts})
    print("[push]", rel, len(data)//1024//1024, "MB")
man = {"name": name, "version": version, "files": files,
       "total_bytes": sum(f["bytes"] for f in files),
       "pushed_at": time.strftime("%Y-%m-%dT%H:%M:%SZ")}
req = __import__('urllib.request', fromlist=['x']).Request(
    f"{PUB}/{base}/manifest.json", data=json.dumps(man).encode(), method="PUT",
    headers={"Authorization": f"Bearer {TOK}", "User-Agent": "curl/8.7.1"})
__import__('urllib.request', fromlist=['x']).urlopen(req, timeout=120).read()
req = __import__('urllib.request', fromlist=['x']).Request(
    f"clipvault/models/personal-lm/model_versions/{name}/latest.json".replace(
        "clipvault/models/personal-lm/model_versions", PUB + "/clipvault/models/personal-lm/model_versions"),
    data=json.dumps({"version": version, "manifest": f"{base}/manifest.json",
                     "total_bytes": man["total_bytes"], "pushed_at": man["pushed_at"]}).encode(),
    method="PUT", headers={"Authorization": f"Bearer {TOK}", "User-Agent": "curl/8.7.1"})
__import__('urllib.request', fromlist=['x']).urlopen(req, timeout=120).read()
print("[push] latest.json ->", name, version)
EOF
echo "== 完成：adapter 已推 ostore（latest.json 已更新），任意机器 model_sync.py pull 即得 =="
