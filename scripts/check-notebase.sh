#!/bin/bash
# check-notebase.sh — 只读体检 notebase（坏 update / 加载失败），走服务端审计端点。
#
# 为什么走 /api/notes/_audit 而不是直接读 notebase.db：
#   launchd 起来的进程没有 Full Disk Access，读 ~/Documents（venv/脚本）会
#   "Operation not permitted"；而 ClipVaultServer 自己能用引擎逐篇 load。
#
# 用法：bash scripts/check-notebase.sh   （有坏篇时退出码 1）
set -euo pipefail
TOKEN=$(cat "$HOME/Library/Application Support/Keepsake/config/agent-token")
URL="http://127.0.0.1:8080/api/notes/_audit"
OUT=$(curl -s -m 180 -H "authorization: Bearer $TOKEN" "$URL")
echo "$OUT"
/usr/bin/python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if d.get("ok") else 1)' "$OUT"
