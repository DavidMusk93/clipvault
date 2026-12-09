#!/usr/bin/env python3
"""纠错候选生成 v3：Qwen3-1.7B 整行改写 → 单点 diff → 111M NLL 门禁。

分工（各用各的长处）：
  Qwen3-1.7B（:8790）：懂上下文，负责**提出**改写（instr prompt，温度 0）
  personal-lm 111M（:8787 /score）：负责**裁决**——改后整行 NLL 必须明显更低

指标与 correction_gen.py 一致：recall（提案==gold 且位置一致）/ fp_rate（无改动行上提案）。

用法:
  .venv/bin/python eval/correction_qwen.py [--pos 40] [--neg 40] [--margins 0.3,0.8,1.5]
"""
import argparse
import difflib
import json
import re
import sys
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from correction_gen import load_sets, score, SPAN  # noqa: E402

QWEN = "http://127.0.0.1:8790/v1/completions"
PROMPT = "改掉下面句子里的错别字或语病，只输出改后的句子：\n{}\n改后："
PUNCT = re.compile(r"^[\s，。、；：！？,.;:!?、\"'“”‘’（）()\[\]{}…—-]+$")


def rewrite(line: str, max_tokens: int = 96) -> str:
    body = json.dumps({"prompt": PROMPT.format(line), "max_tokens": max_tokens,
                       "temperature": 0.0, "stop": ["\n"]}).encode()
    req = urllib.request.Request(QWEN, data=body, headers={"content-type": "application/json"},
                                 method="POST")
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            text = json.loads(r.read())["choices"][0]["text"].strip()
    except Exception:
        return ""
    # 防跑飞：改写结果过长/过短直接丢弃
    if not text or len(text) > len(line) * 2 + 20 or len(text) < max(2, len(line) // 4):
        return ""
    return text


def single_span(before: str, after: str):
    """两个字符串恰好差一个局部片段 → (bad, good)；否则 None。"""
    sm = difflib.SequenceMatcher(None, before, after, autojunk=False)
    ops = [o for o in sm.get_opcodes() if o[0] != "equal"]
    if len(ops) != 1:
        return None
    tag, i1, i2, j1, j2 = ops[0]
    if tag != "replace":
        return None
    bad, good = before[i1:i2], after[j1:j2]
    if not bad or not good or max(len(bad), len(good)) > 12:
        return None
    if PUNCT.match(bad) or PUNCT.match(good):
        return None   # 只改标点/空白不算纠错
    return bad, good


def propose(line: str, margin: float):
    alt = rewrite(line)
    if not alt or alt == line:
        return None
    sp = single_span(line, alt)
    if not sp:
        return None
    bad, good = sp
    sc = score([line, alt])
    if len(sc) < 2 or sc[0]["nll"] is None or sc[1]["nll"] is None:
        return None
    gain = sc[0]["nll"] - sc[1]["nll"]
    if gain <= margin:
        return None
    return {"bad": bad, "good": good, "gain": round(gain, 3)}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--pos", type=int, default=40)
    ap.add_argument("--neg", type=int, default=40)
    ap.add_argument("--margins", default="0.3,0.8,1.5,2.5")
    ap.add_argument("--out", default="eval/correction_qwen.json")
    args = ap.parse_args()

    pos, neg = load_sets(args.pos, args.neg)
    out = {"positives": len(pos), "negatives": len(neg), "by_margin": {}, "examples": []}
    for m in [float(x) for x in args.margins.split(",")]:
        hit = 0
        for c in pos:
            p = propose(c["line"], m)
            if p and p["bad"] == c["bad"] and p["good"] == c["good"]:
                hit += 1
            elif p and len(out["examples"]) < 12:
                out["examples"].append({"line": c["line"][:60], "gold": [c["bad"], c["good"]],
                                        "got": [p["bad"], p["good"]], "gain": p["gain"]})
        fp = sum(1 for c in neg if propose(c["line"], m))
        out["by_margin"][str(m)] = {"recall": round(hit / max(1, len(pos)), 4),
                                    "fp_rate": round(fp / max(1, len(neg)), 4),
                                    "hit": hit, "fp": fp}
    Path(args.out).write_text(json.dumps(out, ensure_ascii=False, indent=1), encoding="utf-8")
    print(json.dumps(out, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
