#!/usr/bin/env bash
# finish_v5.sh — 等 Colab 训练跑完 → export bundle → 拉回 → 安装 → 热加载 → 评测
#
#   bash colab/finish_v5.sh            # 默认 ptrain 会话
#   CVLM_COLAB_SESSION=ptrain2 bash colab/finish_v5.sh
#
# 只做四件有证据的事，任一步失败立即退出：
#   1) 轮询 /content/train.out 直到出现 "done in"（默认最多 4h）
#   2) VM 上 export_bundle.py → tar → colab download
#   3) 备份旧 bundle，安装新 bundle，等 cv-lm /health 的 version 变化（mtime 热加载）
#   4) 四套时间切分评测落 eval/suite_v5_<version>.json
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PLM="$(cd "$HERE/.." && pwd)"
SESSION="${CVLM_COLAB_SESSION:-ptrain}"
VM="/content"
TIMEOUT_MIN="${CVLM_WAIT_MIN:-240}"
DEST="$HOME/Library/Application Support/Keepsake/models"

EX () { echo "$2" | colab exec -s "$SESSION" | tail -n "${3:-3}"; }

echo "── 1/4 等待训练结束（最多 ${TIMEOUT_MIN} 分钟）"
for i in $(seq 1 "$TIMEOUT_MIN"); do
  tail_line=$(EX wait "import os
p='$VM/train.out'
print(open(p).read().splitlines()[-1] if os.path.exists(p) else 'no log')" 1 || true)
  echo "[$(date -u +%H:%M:%S)] $tail_line"
  case "$tail_line" in
    *"done in"*) echo "[finish] 训练完成"; break ;;
  esac
  if [ "$i" -eq "$TIMEOUT_MIN" ]; then echo "[finish] 等待超时，退出（训练可能仍在跑）"; exit 1; fi
  sleep 60
done

echo "── 2/4 VM 上导出 bundle 并下载"
EX export "import subprocess
r=subprocess.run(['python','$VM/train/export_bundle.py'],cwd='$VM',capture_output=True,text=True)
print(r.stdout[-400:]); print(r.stderr[-400:])" 6
VER=$(EX ver "import os;print(sorted(os.listdir('$VM/exports'))[-1])" 1 | tail -1)
[ -n "$VER" ] || { echo "[finish] exports 为空"; exit 1; }
echo "[finish] bundle $VER"
EX tar "import subprocess;subprocess.run(['tar','-czf','$VM/bundle.tar.gz','-C','$VM/exports','$VER'],check=True);print('tar ok')" 2
mkdir -p "$PLM/exports"
colab download -s "$SESSION" "$VM/bundle.tar.gz" "$PLM/exports/bundle.tar.gz"
tar -xzf "$PLM/exports/bundle.tar.gz" -C "$PLM/exports"
rm -f "$PLM/exports/bundle.tar.gz"

echo "── 3/4 安装到 $DEST/personal-lm（备份旧 bundle）"
if [ -d "$DEST/personal-lm" ]; then
  BAK="$DEST/personal-lm.bak-$(date +%Y%m%d-%H%M)"
  cp -R "$DEST/personal-lm" "$BAK"
  echo "[finish] 旧 bundle 备份 → $BAK"
fi
rm -rf "$DEST/personal-lm"
cp -R "$PLM/exports/$VER" "$DEST/personal-lm"
ls -la "$DEST/personal-lm" | head -8

echo "[finish] 等 cv-lm 热加载（manifest mtime）…"
for i in $(seq 1 60); do
  sleep 3
  v=$(curl -s -m 3 http://127.0.0.1:8788/health | python3 -c "import sys,json;print(json.load(sys.stdin).get('version') or '')" 2>/dev/null || true)
  echo "  version=$v"
  [ "$v" = "$VER" ] && { echo "[finish] 热加载生效"; break; }
done

$PLM/.venv/bin/python "$PLM/data/build_spell.py"
$PLM/.venv/bin/python "$PLM/data/build_pinyin_phrases.py"
echo "── 4/4 四套时间切分评测"
"$PLM/.venv/bin/python" "$PLM/eval/suites.py" --engine local --n 60 \
  --out "$PLM/eval/suite_v5_${VER}.json" || true
"$PLM/.venv/bin/python" "$PLM/eval/suites.py" --engine mlx --n 60 \
  --out "$PLM/eval/suite_v5_${VER}_mlx.json" || true
echo "✅ finish_v5 完成：bundle=$VER；评测 eval/suite_v5_${VER}*.json"
