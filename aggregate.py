#!/usr/bin/env python3
"""
aggregate.py -- merge every box's SAL benchmark into one cross-platform matrix.

Reads each results/<box>/ directory (learnwitch.log + arch_metadata.json, with
fallbacks to sal_bench_summary.log), scores the discovered SAL annotations
against expected_sal.tsv at pointer-parameter granularity, and writes:

  MATRIX.md   human-readable: per-machine recall/precision + a function x machine grid
  matrix.csv  machine-readable: one row per golden pointer-param, one col per box

Run from the repo root:  python3 aggregate.py
No third-party deps.
"""
import csv
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.abspath(__file__))
RESULTS = os.path.join(ROOT, "results")
GOLDEN = os.path.join(ROOT, "expected_sal.tsv")

MODE_OF_TAG = {"_input_ptr": "in", "_output_ptr": "out", "_exec_ptr": "exec"}
CODE = {frozenset(["in"]): "In", frozenset(["out"]): "Out",
        frozenset(["in", "out"]): "IO", frozenset(["exec"]): "Ex"}

# NOTE on glibc aliases. Several golden functions share one implementation on
# many targets -- bcmp/memcmp, index/strchr, rindex/strrchr, memcpy/memmove.
# Discovering SAL for one member logically implies its sibling, but this scorer
# does NOT credit a sibling: each public name is scored only on what the box
# actually tagged under THAT name. A sibling the corpus never exercised falls
# out of the recall denominator (recall is scoped to exercised functions in
# score() below), so it neither helps nor hurts the number. The alias
# relationships are documented in README.md as prose, not folded into the score.


def norm(fn):
    """Normalize a function name to its golden key (drop leading underscores)."""
    return fn.lstrip("_")


def load_golden(path):
    """-> {(func,arg): set(modes)} , ordered list of (func,arg)."""
    g, order = {}, []
    with open(path) as f:
        for line in f:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 3:
                continue
            fn, arg, modes = norm(parts[0]), int(parts[1]), parts[2]
            key = (fn, arg)
            g[key] = set(m.strip() for m in modes.split(","))
            order.append(key)
    return g, order


TAG_RE = re.compile(r"^TAG\s+\S+\s+(\S+)\s+argument(\d+)\s+(_\w+?_ptr)\b")
SIG_RE = re.compile(r"^SIG\s+(\S+)\s")
# summary breakdown fallback line:  "  func  argumentN  _tag_ptr"
SUM_RE = re.compile(r"^\s+(\S+)\s+argument(\d+)\s+(_\w+?_ptr)\s*$")


def parse_detected(boxdir):
    """-> (detected {(func,arg):set(modes)}, exercised set(func)).

    A function is 'exercised' if the box produced any TAG or SIG line for it
    (even a SIG with no resulting TAG, like strtol on mips). This lets us tell
    'function not in this box's corpus' apart from 'tested but not annotated'.
    """
    det, exercised = {}, set()
    lw = os.path.join(boxdir, "learnwitch.log")
    summ = os.path.join(boxdir, "sal_bench_summary.log")
    if os.path.exists(lw):
        with open(lw, errors="replace") as f:
            for line in f:
                m = TAG_RE.match(line)
                if m:
                    fn, arg, tag = norm(m.group(1)), int(m.group(2)), m.group(3)
                    exercised.add(fn)
                    mode = MODE_OF_TAG.get(tag)
                    if mode:
                        det.setdefault((fn, arg), set()).add(mode)
                    continue
                m = SIG_RE.match(line)
                if m:
                    exercised.add(norm(m.group(1)))
    elif os.path.exists(summ):
        with open(summ, errors="replace") as f:
            for line in f:
                m = SUM_RE.match(line)
                if m:
                    fn, arg, tag = norm(m.group(1)), int(m.group(2)), m.group(3)
                    exercised.add(fn)
                    mode = MODE_OF_TAG.get(tag)
                    if mode:
                        det.setdefault((fn, arg), set()).add(mode)
    # every detected function is, by definition, exercised
    exercised |= set(f for f, _ in det)
    return det, exercised


def load_meta(boxdir, boxname):
    meta = {"os": "?", "architecture": boxname, "board": boxname,
            "libc_type": "?", "kernel": "?", "page_size": "?"}
    j = os.path.join(boxdir, "arch_metadata.json")
    if os.path.exists(j):
        try:
            with open(j) as f:
                meta.update({k: v for k, v in json.load(f).items() if v != ""})
        except Exception:
            pass
    # fall back to summary header for anything still unknown
    summ = os.path.join(boxdir, "sal_bench_summary.log")
    if os.path.exists(summ):
        with open(summ, errors="replace") as f:
            for line in f:
                for field, key in (("Architecture:", "architecture"),
                                   ("Board:", "board"), ("OS:", "os"),
                                   ("Kernel:", "kernel")):
                    if line.startswith(field) and meta.get(key) in ("?", boxname, None):
                        meta[key] = line.split(":", 1)[1].strip()
    return meta


def score(golden, det, exercised):
    # recall is scoped to functions this box actually ran
    gkeys = set(k for k in golden if k[0] in exercised)
    dkeys = set(det)
    tp = sorted(gkeys & dkeys)
    fn = sorted(gkeys - dkeys)
    # false positive = tagged param that is not a golden pointer param, but only
    # for functions in the golden set (ignore extra funcs the box may have run)
    fp = sorted(k for k in (dkeys - set(golden))
                if k[0] in set(f for f, _ in golden))
    exact = partial = overdet = 0
    for k in tp:
        gm, dm = golden[k], det[k] - {"exec"}
        if dm == gm:
            exact += 1
        elif dm and dm < gm:
            partial += 1               # missed a mode (e.g. strtok inout -> in)
        else:
            overdet += 1               # detected a mode not in golden
    recall = len(tp) / len(gkeys) if gkeys else 0.0
    # Precision is scored over the 32-function corpus only: tags on symbols
    # outside it (out-of-corpus funcs like msync, and IFUNC implementation
    # aliases like strnlen_avx2) are not false positives *about the corpus*,
    # so they do not sit in the denominator. => precision == TP / (TP + FP).
    gold_fns = set(f for f, _ in golden)
    corpus_det = set(k for k in dkeys if k[0] in gold_fns)
    prec = len(tp) / len(corpus_det) if corpus_det else 0.0
    return dict(tp=tp, fn=fn, fp=fp, recall=recall, precision=prec,
               exact=exact, partial=partial, overdet=overdet)


def main():
    golden, order = load_golden(GOLDEN)
    boxes = []
    skipped = []
    for d in sorted(glob.glob(os.path.join(RESULTS, "*"))):
        if not os.path.isdir(d):
            continue
        name = os.path.basename(d)
        det, exercised = parse_detected(d)
        if not det:
            # dir present but no annotations recorded -- a failed or truncated
            # run (e.g. disk filled before learnwitch recorded anything).
            lw = os.path.join(d, "learnwitch.log")
            why = "no learnwitch.log" if not os.path.exists(lw) else \
                  "learnwitch.log present but no TAG lines"
            skipped.append((name, why))
            continue
        s = score(golden, det, exercised)
        boxes.append((name, load_meta(d, name), det, exercised, s))

    if skipped:
        print("!! skipped (no annotations -- re-run these):")
        for name, why in skipped:
            print("   {:<14} {}".format(name, why))

    if not boxes:
        print("no machine results found under results/*/ (need learnwitch.log or "
              "sal_bench_summary.log)", file=sys.stderr)
        return 1

    # ---- matrix.csv ----
    with open(os.path.join(ROOT, "matrix.csv"), "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["function", "arg", "expected"] + [b[0] for b in boxes])
        for key in order:
            fn, arg = key
            exp = "+".join(sorted(golden[key]))
            row = [fn, arg, exp]
            for _, _, det, _, _ in boxes:
                row.append("+".join(sorted(det[key])) if key in det else "-")
            w.writerow(row)

    # ---- MATRIX.md ----
    # Per-machine editorial notes (marked with a dagger in the summary table and
    # listed under "## Notes"). Keyed by machine name; add entries here rather
    # than hand-editing MATRIX.md, which is regenerated on every run.
    NOTES = {
        "cfarm240": "Host is a Research Morello SoC running CheriBSD "
                    "(`GENERIC-MORELLO-PURECAP` kernel). The SAL campaign was "
                    "run in the hybrid ABI — classic pointers, ordinary "
                    "`SIGSEGV` against `libc.so.7` — so it faults and classifies "
                    "on the same page-fault channel as the other AArch64/BSD "
                    "hosts, and is scored as `arm64`/`bsd` accordingly. "
                    "Pure-capability SAL (catching CHERI capability faults) is "
                    "not exercised here; it is noted as future work.",
    }
    out = []
    out.append("# WCC multi-arch SAL benchmark — aggregated results\n")
    out.append("_Generated by `aggregate.py` from `results/*/`. "
               "Scoring is per **pointer parameter** against `expected_sal.tsv`; "
               "a tag on a non-pointer parameter (e.g. `memmove` arg 3) is a "
               "false positive._\n")
    out.append("## Per-machine summary\n")
    out.append("| Machine | OS | Arch | libc | Page | Fns | Params TP / FP / FN | Recall | Precision | Mode exact/partial |")
    out.append("|-----|----|------|------|------|-----|---------------------|--------|-----------|--------------------|")
    ngold_fns = len(set(f for f, _ in golden))
    ngold_par = len(golden)
    pgmap = {"4096": "4K", "8192": "8K", "16384": "16K", "65536": "64K"}
    for name, meta, det, exercised, s in boxes:
        dfns = len(set(f for f, _ in det))
        pg = str(meta.get("page_size", "?"))
        out.append("| {} | {} | {} | {} | {} | {} | {} / {} / {} | {:.0%} | {:.0%} | {}/{} |".format(
            name + (" †" if name in NOTES else ""),
            meta.get("os", "?"), meta.get("architecture", "?"),
            meta.get("libc_type", "?"),
            pgmap.get(pg, pg),
            "{}".format(dfns),
            len(s["tp"]), len(s["fp"]), len(s["fn"]),
            s["recall"], s["precision"],
            s["exact"], s["partial"]))
    out.append("\n_Golden set: {} functions, {} pointer parameters._\n".format(
        ngold_fns, ngold_par))

    # function x box grid
    out.append("## Discovered annotation grid\n")
    out.append("Cell = discovered mode (`In`/`Out`/`IO`); `·` = tested but not "
               "annotated; `NT` = function not in that machine's run. "
               "Column header is the machine name.\n")
    hdr = "| function | arg | exp | " + " | ".join(b[0] for b in boxes) + " |"
    sep = "|---|---|---|" + "|".join(["---"] * len(boxes)) + "|"
    out.append(hdr)
    out.append(sep)
    for key in order:
        fn, arg = key
        expcode = CODE.get(frozenset(golden[key]), "+".join(sorted(golden[key])))
        cells = []
        for _, _, det, exercised, s in boxes:
            if key in det:
                code = CODE.get(frozenset(det[key] - {"exec"}),
                                "+".join(sorted(det[key])))
                cells.append(code)
            elif fn in exercised:
                cells.append("·")
            else:
                cells.append("NT")
        out.append("| {} | {} | {} | {} |".format(fn, arg, expcode, " | ".join(cells)))

    # false positives per box (non-pointer params that got tagged)
    anyfp = [(n, s["fp"]) for n, _, _, _, s in boxes if s["fp"]]
    if anyfp:
        out.append("\n## False positives (tags on non-pointer parameters)\n")
        for n, fps in anyfp:
            out.append("- **{}**: {}".format(
                n, ", ".join("{} arg{}".format(f, a) for f, a in fps)))

    # per-machine editorial notes (daggered in the summary table above)
    noted = [b[0] for b in boxes if b[0] in NOTES]
    if noted:
        out.append("\n## Notes\n")
        for n in noted:
            out.append("- **{}** †: {}".format(n, NOTES[n]))

    out.append("")
    with open(os.path.join(ROOT, "MATRIX.md"), "w") as f:
        f.write("\n".join(out))

    # console recap
    gold_fns = set(f for f, _ in golden)
    nfns = len(gold_fns)
    print("machines aggregated:", ", ".join(b[0] for b in boxes))
    for name, meta, det, exercised, s in boxes:
        ran = len(exercised & gold_fns)
        flag = "  !! INCOMPLETE run" if ran < 0.75 * nfns else ""
        tp_n = len(s["tp"])
        mode_acc = s["exact"] / tp_n if tp_n else 0.0  # fraction of detected params with the correct In/Out/IO
        print("  {:<14} {:<8} {:<10} ran {:>2}/{} fns  recall={:.0%} precision={:.0%} "
              "mode={:.0%} ({}/{} exact)  (TP {}, FP {}, FN {}){}".format(
                  name, meta.get("architecture", "?"), meta.get("libc_type", "?"),
                  ran, nfns, s["recall"], s["precision"],
                  mode_acc, s["exact"], tp_n,
                  tp_n, len(s["fp"]), len(s["fn"]), flag))
    print("wrote MATRIX.md and matrix.csv")
    return 0


if __name__ == "__main__":
    sys.exit(main())
