#!/usr/bin/env python3
"""v5 评测四套（时间切分，不再是训练集内自欺）。

套件：
  completion   valid 文档（2026-12-01 之后）前段 → 预测真实下一段
  correction   笔记编辑对（Loro 版本差）错句 → 能不能改成用户真改的样子
  semantic     中文语义完形（术语挖空）→ 模型会不会填回同一个概念
  style         标题 → 生成 200 字，与用户真实续写比 lcp/长度

引擎（都走 HTTP，不做进程内加载）：
  local  :8788/complete            cv-lm（当前 line/word/98M 三层）
  mlx    :8787/complete            98M MLX 直连
  qwen   :8790/v1/completions      Qwen3-1.7B 4bit（mlx_lm server）

用法:
  .venv/bin/python eval/suites.py --engine local --out eval/suite_v5_pre_local.json
"""
import argparse
import json
import random
import re
import statistics
import sys
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
CORPUS = ROOT / "corpus"


# ---------------- 引擎适配 ----------------
def gen(engine: str, prompt: str, max_tokens: int) -> tuple[str, float]:
    t0 = time.time()
    if engine in ("local", "mlx"):
        port = 8788 if engine == "local" else 8787
        url = f"http://127.0.0.1:{port}/complete"
        body = {"prefix": prompt, "max_tokens": max_tokens}
    else:
        url = "http://127.0.0.1:8790/v1/completions"
        body = {"prompt": prompt, "max_tokens": max_tokens, "temperature": 0,
                "stop": ["\n\n<|doc|>"]}
    req = urllib.request.Request(url, data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            d = json.loads(r.read())
    except Exception:
        return "", time.time() - t0
    if engine in ("local", "mlx"):
        text = d.get("completion") or ""
    else:
        text = (d.get("choices") or [{}])[0].get("text") or ""
    return text.strip(), time.time() - t0


def norm(s: str) -> str:
    return re.sub(r"\s+", "", s or "")


def lcp_ratio(a: str, b: str, cap: int = 40) -> float:
    a, b = norm(a), norm(b)
    i, n = 0, min(len(a), len(b), cap)
    while i < n and a[i] == b[i]:
        i += 1
    return i / max(1, min(len(b) or 1, cap))


# ---------------- 用例构造 ----------------
def load_valid_docs(min_chars: int = 300) -> list[str]:
    p = CORPUS / "valid.txt"
    if not p.exists():
        return []
    return [d for d in p.read_text(encoding="utf-8").split("<|doc|>")
            if len(d.strip()) >= min_chars]


def completion_cases(n: int, rng: random.Random) -> list[dict]:
    docs = load_valid_docs()
    rng.shuffle(docs)
    cases = []
    for d in docs[:n]:
        body = d.strip()
        cut = max(60, min(len(body) // 2, 260))
        prefix, gold = body[:cut], body[cut:cut + 60]
        if len(gold) < 20:
            continue
        cases.append({"prefix": prefix, "gold": gold})
    return cases


def correction_cases(n: int, rng: random.Random) -> list[dict]:
    p = CORPUS / "notes_edits.jsonl"
    if not p.exists():
        return []
    rows = []
    with p.open(encoding="utf-8") as f:
        for line in f:
            try:
                r = json.loads(line)
            except Exception:
                continue
            if 4 <= len(r["before"]) <= 200 and 4 <= len(r["after"]) <= 200:
                rows.append(r)
    rng.shuffle(rows)
    return [{"prefix": f"原句：{r['before']}\n改后：", "gold": r["after"],
             "before": r["before"], "sim": r.get("sim")} for r in rows[:n]]


TERM_RE = re.compile(r"[\u4e00-\u9fff]{2,6}|[A-Za-z][A-Za-z0-9_.\-]{3,}")


def semantic_cases(n: int, rng: random.Random) -> list[dict]:
    docs = load_valid_docs(min_chars=200)
    rng.shuffle(docs)
    cases = []
    for d in docs:
        for line in d.splitlines():
            line = line.strip()
            if 25 <= len(line) <= 90:
                terms = TERM_RE.findall(line)
                terms = [t for t in terms if 3 <= len(t) <= 12]
                if not terms:
                    continue
                term = max(terms, key=len)
                i = line.find(term)
                if i <= 6 or i + len(term) >= len(line) - 1:
                    continue
                cases.append({"prefix": line[:i], "gold": term, "line": line})
                break
        if len(cases) >= n:
            break
    return cases


def style_cases(n: int, rng: random.Random) -> list[dict]:
    docs = [d for d in load_valid_docs(min_chars=500) if "<|doc|>" not in d[:20]]
    rng.shuffle(docs)
    cases = []
    for d in docs[:n]:
        lines = [x.strip() for x in d.splitlines() if x.strip()]
        if not lines:
            continue
        title, body = lines[0][:60], "\n".join(lines[1:])
        if len(body) < 200:
            continue
        cases.append({"prefix": f"# {title}\n\n", "gold": body[:200]})
    return cases


# ---------------- 评测 ----------------
def run(engine: str, suites: list[str], n: int, seed: int = 20261208) -> dict:
    rng = random.Random(seed)
    out = {"engine": engine, "built": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}

    if "completion" in suites:
        cases = completion_cases(n, rng)
        res = []
        for c in cases:
            text, dt = gen(engine, c["prefix"], 32)
            res.append({"exact": norm(text)[:20] == norm(c["gold"])[:20],
                        "match4": lcp_ratio(text, c["gold"], 4) == 1.0,
                        "lcp": lcp_ratio(text, c["gold"]), "dt": dt,
                        "nonempty": bool(text)})
        out["completion"] = summarize(res)

    if "semantic" in suites:
        cases = semantic_cases(n, rng)
        res = []
        for c in cases:
            text, dt = gen(engine, c["prefix"], 12)
            res.append({"hit": norm(c["gold"]) in norm(text), "dt": dt,
                        "nonempty": bool(text)})
        out["semantic"] = summarize(res)

    if "correction" in suites:
        cases = correction_cases(n, rng)
        res = []
        for c in cases:
            text, dt = gen(engine, c["prefix"], 32)
            sim = _ratio(text, c["gold"])
            res.append({"exact": norm(text) == norm(c["gold"]), "sim": sim,
                        "base_sim": _ratio(c["before"], c["gold"]), "dt": dt,
                        "nonempty": bool(text)})
        out["correction"] = summarize(res)

    if "style" in suites:
        cases = style_cases(max(6, n // 4), rng)
        res = []
        for c in cases:
            text, dt = gen(engine, c["prefix"], 160)
            res.append({"lcp": lcp_ratio(text, c["gold"], 120), "dt": dt,
                        "chars": len(text), "nonempty": bool(text)})
        out["style"] = summarize(res)

    return out


def _ratio(a: str, b: str) -> float:
    import difflib

    return round(difflib.SequenceMatcher(None, a or "", b or "").ratio(), 3)


def summarize(rows: list[dict]) -> dict:
    if not rows:
        return {"cases": 0}
    s = {"cases": len(rows)}
    for k in ("exact", "match4", "hit"):
        if k in rows[0]:
            s[f"{k}_rate"] = round(sum(1 for r in rows if r[k]) / len(rows), 4)
    for k in ("lcp", "sim"):
        if k in rows[0]:
            s[f"{k}_mean"] = round(sum(r[k] for r in rows) / len(rows), 4)
    if "base_sim" in rows[0]:
        # 抄原句会骗到高 sim：用"相对抄前"的增益衡量真的改对了
        s["sim_gain_mean"] = round(sum(r["sim"] - r["base_sim"] for r in rows) / len(rows), 4)
    if "chars" in rows[0]:
        s["chars_mean"] = round(sum(r["chars"] for r in rows) / len(rows), 1)
    s["nonempty_rate"] = round(sum(1 for r in rows if r["nonempty"]) / len(rows), 4)
    s["p50_ms"] = round(statistics.median([r["dt"] * 1000 for r in rows]), 0)
    s["p90_ms"] = round(sorted(r["dt"] * 1000 for r in rows)[max(0, int(len(rows) * 0.9) - 1)], 0)
    return s


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--engine", choices=["local", "mlx", "qwen"], required=True)
    ap.add_argument("--suites", default="completion,semantic,correction,style")
    ap.add_argument("--n", type=int, default=60)
    ap.add_argument("--out", required=True)
    args = ap.parse_args()
    out = run(args.engine, args.suites.split(","), args.n)
    Path(args.out).write_text(json.dumps(out, ensure_ascii=False, indent=1), encoding="utf-8")
    print(json.dumps(out, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
