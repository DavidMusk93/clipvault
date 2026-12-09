#!/usr/bin/env python3
"""纠错评测（第一个真正能判"纠错有没有用"的准绳）。

旧口径（suites.py 的 correction）测的是"让语言模型续写出用户改后的句子"，
对纠错器是错的目标——所以一直是负分。这里改成**候选级别**评测：

  positives = Loro 历史里"就地改动"的 (bad → good)，共 N 条
  negatives = 相邻版本中**完全没变**的行，随机取一个词当探针（应当不提案）

指标：
  recall      正例里 /correct 返回的候选 == 用户真实改法
  false_edit  反例里 /correct 返回任何候选（误改率）
  gate        用 /score 的 NLL 给候选打分：只有 nll(good) < nll(bad) - margin 才接受
              → 报告接受后的 precision / 漏掉多少真改

用法:
  .venv/bin/python eval/correction.py [--neg 100] [--margin 0.05] [--out eval/correction_v52.json]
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
CVLM = "http://127.0.0.1:8788"
MLX = "http://127.0.0.1:8787"
CJK_OR_WORD = re.compile(r"[\u4e00-\u9fff]{1,6}|[A-Za-z][A-Za-z0-9_.\-]{1,20}")


def post(url, payload, timeout=60):
    req = urllib.request.Request(url, data=json.dumps(payload).encode(),
                                 headers={"content-type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read())


def correct(word):
    try:
        return post(f"{CVLM}/correct", {"word": word}, timeout=20)
    except Exception:
        return {}


def score(texts, chunk: int = 32):
    """服务端单次最多 64 条，这里分块并保持顺序。"""
    out = []
    for i in range(0, len(texts), chunk):
        try:
            out.extend(post(f"{MLX}/score", {"texts": texts[i:i + chunk]}, timeout=120).get("scores", []))
        except Exception:
            out.extend([{"nll": None, "tokens": 0}] * len(texts[i:i + chunk]))
    return out


def mine_positives(limit: int = 0):
    """从 notes_edits.jsonl 里挖"就地改动"：bad/good 都是 ≤12 字的局部片段。"""
    rows = [json.loads(l) for l in (CORPUS / "notes_edits.jsonl").read_text(encoding="utf-8").splitlines()
            if l.strip()]
    out = []
    for r in rows:
        a, b = r["before"], r["after"]
        sm = difflib.SequenceMatcher(None, a, b, autojunk=False)
        for tag, i1, i2, j1, j2 in sm.get_opcodes():
            if tag != "replace":
                continue
            bad, good = a[i1:i2], b[j1:j2]
            if not bad or not good or max(len(bad), len(good)) > 12:
                continue
            # 只留"真·就地纠错"：长度接近（±2）且 good 不长于 8 字；
            # 否则会把"打字进度"（bad→后面一大段）当成纠错，稀释召回
            if abs(len(bad) - len(good)) > 2 or len(good) > 8:
                continue
            if not CJK_OR_WORD.fullmatch(bad.strip()):
                continue
            # 上下文 = 改动所在的那一行（用于 /score 打分）
            line_start = a.rfind("\n", 0, i1) + 1
            line_end = a.find("\n", i2)
            line = a[line_start: line_end if line_end > 0 else len(a)]
            line_after = line[: i1 - line_start] + good + line[i2 - line_start:]
            out.append({"bad": bad.strip(), "good": good.strip(),
                        "line_bad": line, "line_good": line_after})
    # 同一个 bad 只留一条（避免重复计分）
    seen, uniq = set(), []
    for c in out:
        k = (c["bad"], c["good"])
        if k in seen:
            continue
        seen.add(k)
        uniq.append(c)
    return uniq[:limit] if limit else uniq


def mine_negatives(n: int):
    """相邻版本里完全没变的行 → 取一个词做探针（应当不提案）。"""
    import sqlite3
    import sys as _s
    _s.path.insert(0, str(ROOT / "data"))
    from export_notes import decode_blob, _doc_to_text
    import loro

    db = Path.home() / "Library/Application Support/Keepsake/notebase.db"
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    nids = [r[0] for r in con.execute(
        "SELECT note_id FROM note_snapshots GROUP BY note_id HAVING count(*)>=2 LIMIT 60")]
    probes = []
    for nid in nids:
        snaps = con.execute("SELECT seq, bytes FROM note_snapshots WHERE note_id=? ORDER BY seq",
                            (nid,)).fetchall()
        texts = []
        for _seq, blob in snaps[:3]:
            try:
                d = loro.LoroDoc()
                d.import_batch([decode_blob(blob)])
                texts.append(_doc_to_text(d))
            except Exception:
                texts.append("")
        for i in range(len(texts) - 1):
            for line in set(texts[i].splitlines()) & set(texts[i + 1].splitlines()):
                line = line.strip()
                if 8 <= len(line) <= 200:
                    words = CJK_OR_WORD.findall(line)
                    if words:
                        probes.append({"line": line, "word": random.choice(words)})
    random.shuffle(probes)
    return probes[:n]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--neg", type=int, default=100)
    ap.add_argument("--margin", type=float, default=0.05)
    ap.add_argument("--out", default="eval/correction_v52.json")
    args = ap.parse_args()

    pos = mine_positives()
    neg = mine_negatives(args.neg)

    # 1) 现行 /correct 的召回与误改
    pos_hit, pos_miss = [], []
    for c in pos:
        res = correct(c["bad"])
        sugg = res.get("suggestion") or ""
        ok = sugg == c["good"] or (c["good"].startswith(sugg) and len(sugg) >= len(c["good"]) - 1)
        (pos_hit if ok else pos_miss).append({**c, "sugg": sugg, "source": res.get("source")})

    neg_fp = []
    for c in neg:
        res = correct(c["word"])
        if res.get("suggestion"):
            neg_fp.append({**c, "sugg": res.get("suggestion"), "source": res.get("source")})

    # 2) NLL 门禁：候选只有让整行更"顺"才接受
    pairs = score([c["line_bad"] for c in pos] + [c["line_good"] for c in pos])
    n = len(pos)
    accepted = 0
    true_accept = 0
    margin_detail = []
    for i, c in enumerate(pos):
        nb = pairs[i]["nll"] if i < len(pairs) else None
        ng = pairs[n + i]["nll"] if n + i < len(pairs) else None
        if nb is None or ng is None:
            continue
        gain = nb - ng
        margin_detail.append({"bad": c["bad"], "good": c["good"], "gain": round(gain, 3)})

    # 门禁：候选必须让整行更顺（nll 下降 > margin）才允许显示
    gate_inputs = []
    for c in pos_hit + [x for x in neg_fp]:
        gate_inputs.append(c["line_bad"] if "line_bad" in c else c["line"])
    gated_accept, gated_reject = [], []
    if gate_inputs:
        sc = score(gate_inputs)
        after = []
        for c in pos_hit + neg_fp:
            line = c.get("line_bad") or c.get("line") or ""
            bad = c.get("bad") or c.get("word") or ""
            sugg = c.get("sugg") or ""
            after.append(line.replace(bad, sugg, 1) if bad in line else line)
        sc2 = score(after)
        for i, c in enumerate(pos_hit + neg_fp):
            nb = sc[i]["nll"] if i < len(sc) else None
            ng = sc2[i]["nll"] if i < len(sc2) else None
            if nb is None or ng is None:
                continue
            acc = (nb - ng) > args.margin
            (gated_accept if acc else gated_reject).append(c)

    out = {
        "positives": len(pos),
        "negatives": len(neg),
        "recall_exact": round(len(pos_hit) / max(1, len(pos)), 4),
        "false_edit_rate": round(len(neg_fp) / max(1, len(neg)), 4),
        "hits_by_source": {},
        "misses": [{"bad": c["bad"], "good": c["good"], "sugg": c["sugg"]} for c in pos_miss[:15]],
        "false_positives": [{"word": c["word"], "sugg": c["sugg"]} for c in neg_fp[:15]],
        "gate": {
            "margin": args.margin,
            "accepted": len(gated_accept),
            "rejected": len(gated_reject),
            "accepted_hits": sum(1 for c in gated_accept if c in pos_hit),
            "accepted_fp": sum(1 for c in gated_accept if c in neg_fp),
            "rejected_hits": sum(1 for c in gated_reject if c in pos_hit),
        },
        "nll_gain": {
            "mean": round(sum(d["gain"] for d in margin_detail) / max(1, len(margin_detail)), 3),
            "positive_share": round(sum(1 for d in margin_detail if d["gain"] > args.margin)
                                    / max(1, len(margin_detail)), 4),
            "examples": sorted(margin_detail, key=lambda d: -d["gain"])[:8],
        },
    }
    for c in pos_hit:
        src = c.get("source") or "?"
        out["hits_by_source"][src] = out["hits_by_source"].get(src, 0) + 1
    Path(args.out).write_text(json.dumps(out, ensure_ascii=False, indent=1), encoding="utf-8")
    print(json.dumps({k: v for k, v in out.items() if k not in ("misses", "false_positives")},
                     ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
