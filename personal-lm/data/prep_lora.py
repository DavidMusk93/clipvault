#!/usr/bin/env python3
"""LoRA 数据准备：加权语料 → mlx_lm.lora JSONL（{"text": doc}），valid 用时间切分。"""
import json
import random
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# 时间切分：train 用 all_weighted（≤ cutoff），valid 用 valid.txt（> cutoff）。
# 不再随机切分 —— 同一篇笔记的前后段分居两侧会让 LoRA 的 eval loss 变成"背过"。
docs = [d.strip() for d in (ROOT / "corpus" / "all_weighted.txt").read_text(encoding="utf-8").split("<|doc|>") if d.strip()]
valid_p = ROOT / "corpus" / "valid.txt"
valid = [d.strip() for d in valid_p.read_text(encoding="utf-8").split("<|doc|>") if d.strip()] if valid_p.exists() else []
random.seed(7)
random.shuffle(docs)
random.shuffle(valid)
with (ROOT / "lora" / "train.jsonl").open("w") as f:
    for d in docs:
        f.write(json.dumps({"text": d}, ensure_ascii=False) + "\n")
with (ROOT / "lora" / "valid.jsonl").open("w") as f:
    for d in valid:
        f.write(json.dumps({"text": d}, ensure_ascii=False) + "\n")
print(f"train={len(docs)} valid={len(valid)}")
