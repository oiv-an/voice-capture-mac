"""Paired WER/CER of GigaAM-v4 and GigaAM-Multilingual-v2 on the clips both models finished.

Usage: score.py [--diff N]   --diff prints up to N clips per set where the error counts differ
"""
import json
import random
import re
import sys
from pathlib import Path

import jiwer

WORK = Path("/tmp/gigaam-cmp")
OUT = Path(__file__).resolve().parent / "results"
MODELS = {"v4": "v4", "multi": "multi-ru"}


def norm(text):
    text = text.lower().replace("ё", "е")
    text = re.sub(r"[^0-9a-zа-я]+", " ", text)
    return " ".join(text.split())


def load(name):
    lines = (OUT / f"{name}.jsonl").read_text(encoding="utf-8").splitlines()
    return {r["id"]: r for r in map(json.loads, lines)}


def errors(ref, hyp):
    w = jiwer.process_words(ref, hyp)
    c = jiwer.process_characters(ref, hyp)
    return (w.substitutions + w.deletions + w.insertions, len(ref.split()),
            c.substitutions + c.deletions + c.insertions, len(ref))


def rate(rows, model, k):
    return 100 * sum(r[model][k] for r in rows) / sum(r[model][k + 1] for r in rows)


def bootstrap(rows, n=2000):
    """95% interval of WER(multi) - WER(v4), resampling clips within each set."""
    rng = random.Random(7)
    groups = {}
    for r in rows:
        groups.setdefault(r["set"], []).append(r)
    diffs = []
    for _ in range(n):
        sample = [r for g in groups.values() for r in rng.choices(g, k=len(g))]
        diffs.append(rate(sample, "multi", 0) - rate(sample, "v4", 0))
    diffs.sort()
    return diffs[int(n * 0.025)], diffs[int(n * 0.975)]


def main():
    manifest = json.loads((WORK / "manifest.json").read_text())
    res = {m: load(f) for m, f in MODELS.items()}
    paired = [m for m in manifest if all(m["id"] in r for r in res.values())]
    summary = {}
    for head in ("raw", "e2e"):
        rows, skipped = [], 0
        for m in paired:
            # Raw output spells numbers out, so the synthetic set is compared with its spoken form.
            ref = norm(m.get("spoken", m["ref"]) if head == "raw" else m["ref"])
            # Raw transcripts cannot match digits in a reference; that is formatting, not an error.
            if not ref or (head == "raw" and re.search(r"\d", ref)):
                skipped += 1
                continue
            row = {"id": m["id"], "set": m["set"], "ref": ref}
            for model, r in res.items():
                row[model] = errors(ref, norm(r[m["id"]][head]))
            rows.append(row)
        print(f"\n== {head}: {len(rows)} clips, {skipped} skipped")
        print(f"{'set':10} {'clips':>5} {'words':>6} {'WER v4':>7} {'WER mul':>7} {'CER v4':>7} {'CER mul':>7}  diff WER, 95% interval")
        natural = [r for r in rows if r["set"] != "itsynth"]
        parts = [(s, [r for r in rows if r["set"] == s]) for s in sorted({r["set"] for r in rows})]
        for name, part in parts + [("ALL-REAL", natural)]:
            lo, hi = bootstrap(part)
            v = [rate(part, m, k) for k in (0, 2) for m in ("v4", "multi")]
            words = sum(r["v4"][1] for r in part)
            print(f"{name:10} {len(part):5} {words:6} " + " ".join(f"{x:7.2f}" for x in v)
                  + f"  {v[1] - v[0]:+.2f} [{lo:+.2f}, {hi:+.2f}]")
            summary[f"{head}/{name}"] = {
                "clips": len(part), "words": words, "wer_v4": round(v[0], 2), "wer_multi": round(v[1], 2),
                "cer_v4": round(v[2], 2), "cer_multi": round(v[3], 2), "diff_ci95": [round(lo, 2), round(hi, 2)]}
        better = sum(r["multi"][0] < r["v4"][0] for r in natural)
        worse = sum(r["multi"][0] > r["v4"][0] for r in natural)
        print(f"real clips: multi better {better}, v4 better {worse}, equal {len(natural) - better - worse}")
        if head == "raw" and "--diff" in sys.argv:
            limit = int(sys.argv[sys.argv.index("--diff") + 1])
            for name, part in parts:
                changed = [r for r in part if r["v4"][0] != r["multi"][0]]
                changed.sort(key=lambda r: -abs(r["v4"][0] - r["multi"][0]))
                for r in changed[:limit]:
                    print(f"\n[{r['id']}] errors v4={r['v4'][0]} multi={r['multi'][0]}\n  ref   {r['ref']}")
                    for model in MODELS:
                        print(f"  {model:5} {norm(res[model][r['id']]['raw'])}")
    (OUT / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=1), encoding="utf-8")


if __name__ == "__main__":
    main()
