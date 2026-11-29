#!/bin/bash
# sync_runtime_guards.sh — 在「另一台 Mac」上一键拉齐 ghost 后端的运行期修复。
#
# 背景（详见 personal-lm/README.md「运行期守护」）：
#   1. mlx_lm.server 的 exact-cache-hit 会把生成线程杀死且不自愈 → 笔记补全全空；
#   2. 该故障 HTTP 仍存活，launchd KeepAlive 救不了，需要看门狗主动 kickstart；
#   3. 部署的 cv-lm 二进制可能落后源码，version 字段看不出来。
#
# 用法（在任意 clipvault 工作副本里）：
#   bash personal-lm/scripts/sync_runtime_guards.sh              # 只同步守护（补丁+看门狗）
#   bash personal-lm/scripts/sync_runtime_guards.sh --with-model  # 再拉最新模型并切换
#   bash personal-lm/scripts/sync_runtime_guards.sh --check       # 只看状态，不改动
#
# 幂等：重复跑安全。
set -uo pipefail

DO_CHECK=0
WITH_MODEL=0
MODEL_NAME="${CVLM_SYNC_MODEL:-personal-mlx-v4}"
for a in "$@"; do
  case "$a" in
    --check) DO_CHECK=1 ;;
    --with-model) WITH_MODEL=1 ;;
    *) echo "unknown arg: $a"; exit 2 ;;
  esac
done

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLM="$(cd "$HERE/.." && pwd)"
REPO="$(cd "$PLM/.." && pwd)"
PY="$PLM/.venv/bin/python"
[ -x "$PY" ] || PY="$(command -v python3)"
QMEN_LABEL="com.davidmusk.clipvault-lm-qwen"
LM_LABEL="com.davidmusk.clipvault-lm"
PLIST_DIR="$HOME/Library/LaunchAgents"
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$*"; }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$*"; }

echo "repo: $REPO"
echo "python: $PY"

# ---------------------------------------------------------------- 1. git 同步
hdr "1. 拉取仓库"
if git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1; then
  before=$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null)
  if [ "$DO_CHECK" = 1 ]; then
    warn "check 模式：当前 ${before}（不拉取）"
  else
    git -C "$REPO" fetch --quiet origin 2>&1 | tail -2
    if git -C "$REPO" merge --ff-only --quiet origin/master 2>/dev/null; then
      ok "$before → $(git -C "$REPO" rev-parse --short HEAD)"
    else
      warn "无法 ff-only（本地有提交？），保持 $before 继续"
    fi
  fi
else
  bad "$REPO 不是 git 仓库"
fi

# ------------------------------------------------------- 2. mlx_lm 补丁
hdr "2. mlx_lm 生成线程缺陷补丁"
if "$PY" -c "import importlib.util,sys; sys.exit(0 if importlib.util.find_spec('mlx_lm.server') else 1)" 2>/dev/null; then
  if [ "$DO_CHECK" = 1 ]; then
    "$PY" "$PLM/scripts/patch_mlx_server.py" --check
  else
    state_before=$("$PY" "$PLM/scripts/patch_mlx_server.py" --check 2>/dev/null | awk '{print $NF}')
    "$PY" "$PLM/scripts/patch_mlx_server.py"
    if [ "$state_before" != "PATCHED" ]; then
      if launchctl kickstart -k "gui/$(id -u)/$QMEN_LABEL" 2>/dev/null; then
        ok "补丁新打上 → 已重启 $QMEN_LABEL"
      else
        warn "补丁打上了，但 $QMEN_LABEL 未运行/未装"
      fi
    else
      ok "补丁已在，无需重启"
    fi
  fi
else
  warn "该 python 里没有 mlx_lm（本机可能不跑 :8790 后端），跳过"
fi

# ----------------------------------------------------------- 3. 看门狗
hdr "3. 看门狗（生成线程静默死亡自愈）"
WD="$HOME/bin/cv-lm-watchdog.sh"
if [ "$DO_CHECK" = 1 ]; then
  [ -x "$WD" ] && ok "看门狗已装 $WD" || warn "看门狗未装"
else
  mkdir -p "$HOME/bin"
  cp "$PLM/scripts/cv-lm-watchdog.sh" "$WD" && chmod +x "$WD" && ok "安装 $WD"
  PLIST="$PLIST_DIR/com.davidmusk.cv-lm-watchdog.plist"
  cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.davidmusk.cv-lm-watchdog</string>
  <key>ProgramArguments</key>
  <array><string>$WD</string></array>
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/cv-lm-watchdog.out.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/cv-lm-watchdog.out.log</string>
</dict>
</plist>
PLISTEOF
  launchctl bootout "gui/$(id -u)/com.davidmusk.cv-lm-watchdog" 2>/dev/null
  if launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; then
    ok "LaunchAgent 已装载（每 300s，健康时静默）"
  else
    bad "LaunchAgent 装载失败：$PLIST"
  fi
fi

# ------------------------------------------------------- 4. cv-lm 二进制新鲜度
hdr "4. cv-lm 二进制新鲜度"
BIN="${KEEPSAKE_HOME:-$HOME/Library/Application Support/Keepsake}/bin/cv-lm"
if [ -x "$BIN" ]; then
  # 注意：不能写 `strings | grep -q`——pipefail 下 grep 提前退出会让 strings
  # 吃 SIGPIPE 而整条管道判失败，64 位二进制会假报「落后」。
  needle="$(strings "$BIN" 2>/dev/null | grep -m1 'line-hit' || true)"
  if [ -n "$needle" ]; then
    ok "二进制含当前检索逻辑（line-aligned）"
  else
    warn "二进制落后于源码（缺 line-hit 诊断）→ 需在 $REPO/personal-lm/rust 重新 cargo build --release 并覆盖 $BIN"
  fi
else
  warn "未找到 $BIN"
fi

# ------------------------------------------------------------- 5. 模型（可选）
if [ "$WITH_MODEL" = 1 ] && [ "$DO_CHECK" = 0 ]; then
  hdr "5. 拉取最新模型 $MODEL_NAME"
  if ( cd "$PLM" && "$PY" data/model_sync.py pull "$MODEL_NAME" ); then
    DEST="$HOME/Library/Application Support/Keepsake/models/$MODEL_NAME"
    PLIST="$PLIST_DIR/$QMEN_LABEL.plist"
    if [ -f "$PLIST" ]; then
      /usr/bin/python3 - "$PLIST" "$DEST" <<'PYEOF'
import plistlib, sys
path, model = sys.argv[1], sys.argv[2]
with open(path, 'rb') as f:
    d = plistlib.load(f)
args = d.get('ProgramArguments', [])
if '--model' in args:
    args[args.index('--model') + 1] = model
    # merged 模型不需要 adapter
    for flag in ('--adapter', '--adapter-path'):
        while flag in args:
            i = args.index(flag)
            del args[i:i + 2]
    d['ProgramArguments'] = args
    with open(path, 'wb') as f:
        plistlib.dump(d, f)
    print('  plist --model →', model)
PYEOF
      launchctl bootout "gui/$(id -u)/$QMEN_LABEL" 2>/dev/null
      launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null && ok "已切到 $MODEL_NAME 并重启"
    else
      warn "未找到 ${PLIST}，跳过切换"
    fi
  else
    bad "模型拉取失败"
  fi
fi

# ------------------------------------------------------------- 6. 冒烟
hdr "6. 冒烟"
probe() {  # probe <port> <label>
  local port="$1" label="$2" nonce="smoke-$(date +%s)-$RANDOM"
  local out code
  out=$(curl -s --noproxy '*' --max-time 40 -w '\n%{http_code}' \
    -H 'Content-Type: application/json' \
    -d "{\"prompt\":\"$nonce\",\"max_tokens\":4,\"temperature\":0}" \
    "http://127.0.0.1:$port/v1/completions" 2>/dev/null)
  code=$(printf '%s' "$out" | tail -1)
  if [ "$code" = "200" ] && ! printf '%s' "$out" | grep -q 'generation thread died'; then
    ok "$label :$port 生成正常"
  else
    bad "$label :$port 异常 (http=$code) $(printf '%s' "$out" | sed '$d' | head -c 120)"
  fi
}
probe 8790 "mlx 后端"
if out=$(curl -s --noproxy '*' --max-time 60 -H 'Content-Type: application/json' \
    -d '{"prefix":"## 复盘\n结论是\n- ","max_tokens":16}' \
    http://127.0.0.1:8788/complete 2>/dev/null); then
  case "$out" in
    *'"completion":""'*|"") bad "cv-lm /complete 返回空：$out" ;;
    *) ok "cv-lm /complete → $(printf '%s' "$out" | head -c 90)" ;;
  esac
else
  warn "cv-lm :8788 未响应（未装或不在此机）"
fi

echo
echo "完成。日志：~/Library/Logs/cv-lm-watchdog.log"
