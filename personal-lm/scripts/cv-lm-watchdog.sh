#!/bin/bash
# cv-lm-watchdog.sh — 守护 mlx_lm 后端（:8790）的「生成线程静默死亡」故障。
#
# 背景：mlx_lm.server 的生成线程一旦抛异常就永久退出，HTTP 线程却仍活着，
# 于是 launchd 的 KeepAlive 不会重启，而所有补全请求固定返回
#   {"error": "generation thread died"}  /  HTTP 404
# 2026-11-28 21:05 就是这样静默死了一天多，笔记补全全空。
# （根因已在 scripts/patch_mlx_server.py 修掉，这里是第二道保险。）
#
# 每 5 分钟：发一个带随机 nonce 的极小请求
#   200 且无 error    -> 正常
#   404/died/超时/空  -> kickstart -k 重启 LaunchAgent
set -uo pipefail

LABEL="com.davidmusk.clipvault-lm-qwen"
PORT="${CVLM_WATCHDOG_PORT:-8790}"
LOG="$HOME/Library/Logs/cv-lm-watchdog.log"
mkdir -p "$(dirname "$LOG")"

nonce="wd-$(date +%s)-$RANDOM"
resp=$(curl -s --noproxy '*' --max-time 25 -w '\n%{http_code}' \
  -H 'Content-Type: application/json' \
  -d "{\"prompt\":\"$nonce\",\"max_tokens\":1,\"temperature\":0}" \
  "http://127.0.0.1:$PORT/v1/completions" 2>/dev/null)
code=$(printf '%s' "$resp" | tail -1)
body=$(printf '%s' "$resp" | sed '$d')

# 用 case 而不是 `printf | grep -q`：pipefail 下 grep 提前退出会让 printf 吃 SIGPIPE。
case "$code:$body" in
  200:*'generation thread died'*) ;;   # 落到下面的重启逻辑
  200:*) exit 0 ;;                     # healthy, stay quiet
esac

echo "$(date '+%F %T') unhealthy: http=$code body=${body:0:120}" >> "$LOG"
launchctl kickstart -k "gui/$(id -u)/$LABEL" >/dev/null 2>&1
sleep 20

# 重启后复检一次
resp=$(curl -s --noproxy '*' --max-time 30 -w '\n%{http_code}' \
  -H 'Content-Type: application/json' \
  -d "{\"prompt\":\"$nonce-after\",\"max_tokens\":1,\"temperature\":0}" \
  "http://127.0.0.1:$PORT/v1/completions" 2>/dev/null)
code=$(printf '%s' "$resp" | tail -1)
echo "$(date '+%F %T') restarted: http=$code" >> "$LOG"

# 重启后仍不通 -> 记 ERROR 便于告警
if [ "$code" != "200" ]; then
  echo "$(date '+%F %T') ERROR restart did not heal :$PORT" >> "$LOG"
  exit 2
fi
exit 0
