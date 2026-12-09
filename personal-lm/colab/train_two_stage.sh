#!/bin/bash
# train_two_stage.sh — 在 Colab VM 上跑「广 → 窄」两阶段训练，并**边训边备份**。
#
#   阶段一：all_weighted（105.6M token）12000 步，lr 5e-5，T³
#   阶段二：personal_weighted（4.8M token）600 步，lr 1e-5，T³
#   结束：export_bundle.py → 立刻把 ckpt 与 bundle 推 ostore（VM 被回收也不丢）
#
# 依赖（VM /content）：train/{model,tokenizer,train,export_bundle}.py、
#   corpus/{tokens_v2.bin,tokens_valid.bin,tokens_personal.bin,tokenizer.json}、
#   checkpoints/ckpt_latest.pt（起点）、.ostoken、colab/ckpt_sync.py
set -euo pipefail
TAG="${1:-v52}"
STEPS1="${2:-12000}"
STEPS2="${3:-600}"
cd /content

python colab/ckpt_sync.py loop --ckpt /content/checkpoints/ckpt_latest.pt --tag "$TAG" \
  > /content/ckpt_sync.log 2>&1 &

echo "[two-stage] 阶段一 $STEPS1 步" > /content/stages.log
python train/train.py --steps "$STEPS1" --device cuda --block 1024 --batch 16 \
  --layers 12 --d-model 768 --heads 12 --lr 5e-5 --warmup 200 --resume-latest \
  --tokens corpus/tokens_v2.bin --val-tokens corpus/tokens_valid.bin \
  --t3 --t3-eta 0.3 --eval-every 250 --ckpt-every 500 >> /content/stages.log 2>&1

echo "[two-stage] 阶段二 $STEPS2 步（personal anneal）" >> /content/stages.log
python train/train.py --steps "$STEPS2" --device cuda --block 1024 --batch 16 \
  --layers 12 --d-model 768 --heads 12 --lr 1e-5 --warmup 50 --resume-latest \
  --tokens corpus/tokens_personal.bin --val-tokens corpus/tokens_valid.bin \
  --t3 --t3-eta 0.3 --eval-every 100 --ckpt-every 600 >> /content/stages.log 2>&1

echo "[two-stage] 导出 bundle" >> /content/stages.log
python train/export_bundle.py >> /content/stages.log 2>&1
VER=$(ls -1 /content/exports | sort | tail -1)
python colab/ckpt_sync.py bundle --dir "/content/exports/$VER" --tag "$TAG" >> /content/stages.log 2>&1
python colab/ckpt_sync.py push --ckpt /content/checkpoints/ckpt_latest.pt --tag "$TAG" >> /content/stages.log 2>&1
echo "$VER" > /content/BUNDLE_VER
echo DONE > /content/stages.done
