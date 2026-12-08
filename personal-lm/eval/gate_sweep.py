#!/usr/bin/env python3
"""门控校准：首 token 置信度阈值扫描（换模型后必须重标定）。

背景：cv-lm / mlx 引擎用首 token 概率做门禁（CVLM_GHOST_MIN_CONF）。这个阈值
是给**旧模型**标定的；重训后模型分布变了（新模型首 token 更分散），沿用旧阈值
会把大多数补全挡成空（实测 43% vs 67.5% nonempty）。

做法：起一个 min_conf=0 的旁路服务，按 --gates 扫阈值，用同一批时间切分用例
算 exact / match4 / lcp / nonempty，选折中点。

用法:
  .venv/bin/python eval/gate_sweep.py --port 8795 --n 60 --out eval/gate_sweep.json
"""
import argparse
import json
import random
import sys
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))
from suites import completion_cases, lcp_ratio, norm  # noqa: E402


def ask(port: int, prefix: str, max_tokens: int = 32) -> dict:
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/complete",
        data=json.dumps({"prefix": prefix, "max_tokens": max_tokens}).encode(),
        headers={"content-type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read())


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8795)
    ap.add_argument("--n", type=int, default=60)
    ap.add_argument("--gates", default="0,0.05,0.10,0.15,0.20,0.30,0.40,0.55")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()
    gates = [float(x) for x in args.gates.split(",")]

    cases = completion_cases(args.n, random.Random(20261208))
    rows = []
    for c in cases:
        d = ask(args.port, c["prefix"])
        conf = (d.get("meta") or {}).get("conf", 0.0)
        rows.append({"conf": conf, "text": d.get("completion") or "",
                     "gold": c["gold"]})

    sweep = []
    for g in gates:
        kept = [r for r in rows if r["conf"] >= g and r["text"]]
        n = len(kept)
        exact = sum(1 for r in kept if norm(r["text"])[:20] == norm(r["gold"])[:20]) / n if n else 0.0
        match4 = sum(1 for r in kept if lcp_ratio(r["text"], r["gold"], 4) == 1.0) / n if n else 0.0
        lcp = sum(lcp_ratio(r["text"], r["gold"]) for r in kept) / n if n else 0.0
        sweep.append({"gate": g, "kept": n, "coverage": round(n / len(rows), 4),
                      "exact": round(exact, 4), "match4": round(match4, 4),
                      "lcp": round(lcp, 4), "chars": round(sum(len(r["text"]) for r in kept) / n, 1) if n else 0.0})

    out = {"port": args.port, "cases": len(rows),
           "conf_p50": round(sorted(r["conf"] for r in rows)[len(rows) // 2], 4),
           "sweep": sweep}
    Path(args.out).write_text(json.dumps(out, ensure_ascii=False, indent=1), encoding="utf-8")
    print(json.dumps(out, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
