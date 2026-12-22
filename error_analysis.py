#!/usr/bin/env python3
"""
error_analysis.py -- audit the aggregate for publication honesty.

Run from the benchmark repo root:  python3 error_analysis.py

For each scored box it reports:
  * which golden functions were NOT exercised (excluded from the recall
    denominator) -- you must confirm these are genuinely absent from that
    box's libc, not crash-truncated.
  * "phantom" detections: tags on functions OUTSIDE the golden set that sit
    in the precision denominator but are NOT counted in the FP column
    (e.g. the Hurd msync probe artifact) -- these make the reported
    precision disagree with TP/(TP+FP).
  * a per-box reconciliation of precision-as-computed vs TP/(TP+FP).

It reuses the real aggregate.py so the parsing/scoring is identical.
"""
import os, sys, glob
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import aggregate as A

golden, _ = A.load_golden(A.GOLDEN)
gfns = set(f for f, _ in golden)
print("golden: %d functions, %d pointer-params\n" % (len(gfns), len(golden)))

# which golden funcs are missing on each box -> build a cross-box view
missing_by_fn = {}
rows = []
for d in sorted(glob.glob(os.path.join(A.RESULTS, "*"))):
    if not os.path.isdir(d):
        continue
    name = os.path.basename(d)
    det, exercised = A.parse_detected(d)
    if not det:
        continue
    s = A.score(golden, det, exercised)
    tp, fp = set(s["tp"]), set(s["fp"])
    dkeys = set(det)
    phantom = sorted(k for k in dkeys if k not in tp and k not in fp)  # non-golden-func tags
    unex = sorted(gfns - exercised)
    for fn in unex:
        missing_by_fn.setdefault(fn, []).append(name)
    clean = len(tp) / (len(tp) + len(fp)) if (tp or fp) else 0.0
    rows.append((name, len(exercised & gfns), s, unex, phantom, clean))

for name, ran, s, unex, phantom, clean in rows:
    print("== %-14s ran %2d/%d  recall=%.0f%% prec=%.0f%%  (TP %d FP %d FN %d)" % (
        name, ran, len(gfns), s["recall"]*100, s["precision"]*100,
        len(s["tp"]), len(s["fp"]), len(s["fn"])))
    print("   not exercised (%d): %s" % (len(unex), " ".join(unex) or "-"))
    if phantom:
        print("   PHANTOM precision-denom entries (non-golden funcs, NOT in FP): %s" % phantom)
        print("   precision as-computed=%.1f%%  vs  TP/(TP+FP)=%.1f%%" % (
            s["precision"]*100, clean*100))
    if s["fp"]:
        print("   FP (golden func, wrong/extra param): %s" % sorted(s["fp"]))
    print()

print("=== golden functions never exercised on >=1 box (candidate libc-absence) ===")
for fn in sorted(missing_by_fn, key=lambda k: -len(missing_by_fn[k])):
    boxes = missing_by_fn[fn]
    print("  %-10s missing on %2d boxes: %s" % (fn, len(boxes), " ".join(boxes)))
