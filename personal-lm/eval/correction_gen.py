#!/usr/bin/env python3
"""纠错候选生成 v2（盲检测 + /fill + NLL 门禁），在真·纠错对上评 precision/recall。

与 correction.py 的区别：不再只问"词典/拼音层有没有猜到"，而是**盲扫整行**：
  span 切分 → 每个 span 用 /fill 取 top-k 候选 → 整行 NLL 打分 →
  只有 ΔNLL > margin 才提案。

评测口径：
  positives = 真·就地纠错（|Δlen|≤2 且 good≤8 字）
  negatives = 相邻版本里没变的行
  recall   = 提案与 gold 一致（且落在同一位置）
  fp_rate  = 在没变的行上提案的比例

用法:
  .venv/bin/python eval/correction_gen.py [--pos 40] [--neg 40] [--k 6]
"""
import argparse
import difflib
import json
import random
import re
import sys
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
CORPUS = ROOT / "corpus"
MLX = "http://127.0.0.1:8787"

SPAN = re.compile(r"[\u4e00-\u9fff]{1,6}|[A-Za-z][A-Za-z0-9_.\-]{1,20}")


def post(path, payload, timeout=120):
    req = urllib.request.Request(MLX + path, data=json.dumps(payload).encode(),
                                 headers={"content-type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read())


def score(texts, chunk=32):
    out = []
    for i in range(0, len(texts), chunk):
        out.extend(post("/score", {"texts": texts[i:i + chunk]}).get("scores", []))
    return out


def fill(prefix, k=6):
    try:
        return [c["tok"] for c in post("/fill", {"prefix": prefix, "k": k}).get("cands", [])]
    except Exception:
        return []


def propose(line, margin=0.8, k=6, max_spans=24):
    """盲扫一行，返回最优提案 (bad, good, gain) 或 None。"""
    spans = [m for m in SPAN.finditer(line)][:max_spans]
    if not spans:
        return None
    cands = []  # (start, end, cand, cand_line)
    for m in spans:
        prefix = line[: m.start()]
        if not prefix.strip():
            continue
        for c in fill(prefix, k):
            if c.strip() == m.group(0):
                continue
            cands.append((m.start(), m.end(), m.group(0), c, line[: m.start()] + c + line[m.end():]))
    if not cands:
        return None
    texts = [line] + [c[4] for c in cands]
    sc = score(texts)
    base = sc[0]["nll"] if sc else None
    if base is None:
        return None
    best = None
    for i, c in enumerate(cands):
        nll = sc[1 + i]["nll"] if 1 + i < len(sc) else None
        if nll is None:
            continue
        gain = base - nll
        if gain <= margin:
            continue
        if best is None or gain > best[3]:
            best = (c[0], c[1], c[2], gain, c[3])
    if not best:
        return None
    return {"start": best[0], "bad": best[2], "good": best[4], "gain": round(best[3], 3)}


def load_sets(n_pos: int, n_neg: int):
    rows = [json.loads(l) for l in (CORPUS / "notes_edits.jsonl").read_text(encoding="utf-8").splitlines() if l.strip()]
    pos = []
    for r in rows:
        a, b = r["before"], r["after"]
        for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
            if tag != "replace":
                continue
            bad, good = a[i1:i2], b[j1:j2]
            if not bad or not good or max(len(bad), len(good)) > 12 or len(good) > 8:
                continue
            if abs(len(bad) - len(good)) > 2 or not SPAN.fullmatch(bad.strip()):
                continue
            ls = a.rfind("\n", 0, i1) + 1
            le = a.find("\n", i2)
            line = a[ls: le if le > 0 else len(a)]
            line_after = line[: i1 - ls] + good + line[i2 - ls:]
            pos.append({"line": line, "bad": bad.strip(), "good": good.strip(), "line_after": line_after})
    random.shuffle(pos)
    return pos[:n_pos], load_negatives(n_neg)


def load_negatives(n: int):
    import sqlite3
    sys.path.insert(0, str(ROOT / "data"))
    from export_notes import decode_blob, _doc_to_text
    import loro

    db = Path.home() / "Library/Application Support/Keepsake/notebase.db"
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    nids = [r[0] for r in con.execute(
        "SELECT note_id FROM note_snapshots GROUP BY note_id HAVING count(*)>=2 LIMIT 80")]
    lines = []
    for nid in nids:
        snaps = con.execute("SELECT bytes FROM note_snapshots WHERE note_id=? ORDER BY seq", (nid,)).fetchall()[:2]
        texts = []
        for (blob,) in snaps:
            try:
                d = loro.LoroDoc()
                d.import_batch([decode_blob(blob)])
                texts.append(_doc_to_text(d))
            except Exception:
                texts.append("")
        if len(texts) < 2:
            continue
        for line in set(texts[0].splitlines()) & set(texts[1].splitlines()):
            line = line.strip()
            if 10 <= len(line) <= 120:
                lines.append(line)
    random.shuffle(lines)
    return [{"line": l} for l in lines[:n]]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--pos", type=int, default=40)
    ap.add_argument("--neg", type=int, default=40)
    ap.add_argument("--k", type=int, default=6)
    ap.add_argument("--margins", default="0.5,0.8,1.2,1.8")
    ap.add_argument("--out", default="eval/correction_gen.json")
    args = ap.parse_args()

    pos, neg = load_sets(args.pos, args.neg)
    results = {}
    for m in [float(x) for x in args.margins.split(",")]:
        hit, miss = 0, 0
        for c in pos:
            p = propose(c["line"], margin=m, k=args.k)
            if p and p["bad"] == c["bad"] and p["good"] == c["good"]:
                hit += 1
            else:
                miss += 1
        fp = sum(1 for c in neg if propose(c["line"], margin=m, k=args.k))
        results[str(m)] = {"recall": round(hit / max(1, len(pos)), 4),
                           "fp_rate": round(fp / max(1, len(neg)), 4),
                           "hit": hit, "pos": len(pos), "fp": fp, "neg": len(neg)}
    out = {"positives": len(pos), "negatives": len(neg), "k": args.k, "by_margin": results}
    Path(args.out).write_text(json.dumps(out, ensure_ascii=False, indent=1), encoding="utf-8")
    print(json.dumps(out, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
