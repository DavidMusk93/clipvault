#!/usr/bin/env bash
# personal-lm v5: 增量迭代闭环（一键）。
#
#   ./iterate.sh              # 增量导出 → 时间切分语料 → tokens → T³ 续训 → eval → bundle → 热加载
#   ./iterate.sh --full       # 全量重建语料与时间戳索引，从头训
#   （本地 MPS 只做小步迭代；大训练走 colab/colab_cli_train.sh，L4 上 ~38k tok/s）
#
# v5 变化（相对 v4）：
#   - 数据源补 notebase 笔记/编辑历史 + PG agent 会话
#   - valid 用时间切分（corpus/valid.txt，> cutoff），不再是随机切分
#   - 训练默认 T³（meta-gradient step）+ ctx1024 + bf16
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PY="$HERE/.venv/bin/python"
FULL="${1:-}"
CUTOFF="${CVLM_CUTOFF:-2026-12-01}"
INCR="--incremental"
[ "$FULL" = "--full" ] && INCR=""

echo "── 1/6 导出语料（clipflow / nmem / notes / sessions / repos）"
"$PY" "$HERE/data/export_clipflow.py" $INCR
"$PY" "$HERE/data/export_nmem_v2.py" $([ -n "$INCR" ] && echo "" || echo "--force")
"$PY" "$HERE/data/export_notes.py" $([ -n "$INCR" ] && echo "" || echo "--force")
"$PY" "$HERE/data/export_sessions.py" $([ -n "$INCR" ] && echo "" || echo "--force")
"$PY" "$HERE/data/export_repos.py" $INCR

echo "── 1.5/6 标准实现/权威文档（默认复用缓存；CVLM_CODE=1 才重新抓）"
if [ "${CVLM_CODE:-0}" = "1" ] || ! ls "$HERE"/corpus/code_*.txt >/dev/null 2>&1; then
  "$PY" "$HERE/data/export_code.py" --cap-mb "${CVLM_CODE_CAP_MB:-25}"
fi

echo "── 2/6 时间戳索引 + 时间切分合并"
"$PY" "$HERE/data/build_ts_index.py"
"$PY" "$HERE/data/build_corpus.py" --weighted --cutoff "$CUTOFF"

echo "── 3/6 检索索引（意图召回层）"
"$PY" "$HERE/data/build_retrieval.py"

echo "── 4/6 语料 → tokens（train 加权流 + 时间切分 valid）"
"$PY" "$HERE/train/tokenizer.py" encode --corpus "$HERE/corpus/all_weighted.txt" --out "$HERE/corpus/tokens_v2.bin"
"$PY" "$HERE/train/tokenizer.py" encode --corpus "$HERE/corpus/valid.txt" --out "$HERE/corpus/tokens_valid.bin"

echo "── 5/6 续训（T³ + ctx1024 + bf16）"
STEPS=$([ -n "$FULL" ] && echo 6000 || echo 2000)
"$PY" "$HERE/train/train.py" --resume-latest --steps "$STEPS" \
  --block 1024 --batch 8 --layers 12 --d-model 768 --heads 12 \
  --tokens "$HERE/corpus/tokens_v2.bin" --val-tokens "$HERE/corpus/tokens_valid.bin" --resize-pos --t3 --bf16

# bundle 只带模型权重；纠错/拼音资产必须重建，否则 /correct 与词级补全变空
"$PY" "$HERE/data/build_spell.py"
"$PY" "$HERE/data/build_pinyin_phrases.py"
echo "── 6/6 eval + 导出 bundle（→ CLIPVAULT_HOME/models/personal-lm，cv-lm 自动热加载）"
"$PY" "$HERE/eval/perplexity.py"
"$PY" "$HERE/eval/suites.py" --engine local --n 40 --out "$HERE/eval/suite_after_$(date +%Y%m%d-%H%M).json" || true
"$PY" "$HERE/train/export_bundle.py"

# live web 资产同步（ClipVaultServer 从 Keepsake/web 服务）
DEST="$HOME/Library/Application Support/Keepsake/web"
if [ -d "$DEST" ]; then
  cp "$HERE/../web/index.html" "$DEST/index.html" 2>/dev/null || true
  mkdir -p "$DEST/assets"
  cp "$HERE/../web/assets/model-status.mjs" "$DEST/assets/" 2>/dev/null || true
  cp "$HERE/../web/assets/notes-editor/entry.js" "$HERE/../web/assets/notes-editor/notes-editor.js" \
     "$HERE/../web/assets/notes-editor/notes-editor.css" "$DEST/assets/notes-editor/" 2>/dev/null || true
fi

echo "✅ 迭代完成：新 bundle 已热加载，无需重启 cv-lm / ClipVaultServer"
