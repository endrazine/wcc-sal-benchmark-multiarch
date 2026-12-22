#!/bin/sh
#
# mk_sal_bench.sh -- portable WCC/wsh SAL annotation benchmark driver.
#
# Runs the wsh testfunc() fault-injection oracle over a fixed corpus of libc
# functions and records the discovered SAL (_In_ / _Out_ / _Inout_) pointer
# annotations, so the SAME experiment can be reproduced on every Compile Farm
# machine where wsh builds -- Linux (glibc or musl) and the BSDs, any CPU.
#
# It is the cross-platform generalisation of the per-board scripts behind
#   wcc-sal-benchmark-{aarch64,riscv64,mips}
# which were Linux/glibc-only. The function corpus is HARDCODED (below) so
# every box runs an identical list and the numbers compare directly.
#
# Output (in $OUTDIR, default ./sal_bench):
#   arch_metadata.json        box/OS/arch/libc/seed/iterations
#   learnwitch.log            raw TAG/SIG records (the oracle's native learnfile)
#   prototypes.log            prototypes() dump (re-reads the learnfile)
#   sal_bench_summary.log     per-function annotation breakdown + totals
#   stdout_<fn>.log/stderr_<fn>.log   per-function wsh output
#   ../sal_bench.tgz          tarball of the above
#
# Usage:
#   ./mk_sal_bench.sh
#   SEED=1234 ITER=147 WSH_TIMEOUT=10 TOTAL_HOURS=24 ./mk_sal_bench.sh
#   WSH=$HOME/wcc-env/wsh LIBC_PATH=/lib/libc.so.7 BOARD=cfarm439 ./mk_sal_bench.sh
#
# Env knobs (full-parity defaults match the mips/riscv64 runs):
#   WSH          wsh wrapper to use           (default: $HOME/wcc-env/wsh)
#   SEED         PRNG seed for testfunc()     (default: 1234)
#   ITER         trials per function          (default: 147  = 5 deterministic + 142 random)
#   WSH_TIMEOUT  per-call timeout, seconds    (default: 10)   [enforced inside wsh via SIGALRM]
#   TOTAL_HOURS  whole-run budget, hours      (default: 24)   -> per-function hard cap
#   OUTDIR       output directory             (default: ./sal_bench)
#   BOARD        board/host label             (default: uname -n)
#   LIBC_PATH    override libc path for loadbin/metadata (default: auto-detected)
#
set -eu

WSH=${WSH:-$HOME/wcc-env/wsh}
SEED=${SEED:-1234}
ITER=${ITER:-80}
WSH_TIMEOUT=${WSH_TIMEOUT:-10}
TOTAL_HOURS=${TOTAL_HOURS:-1}
OUTDIR=${OUTDIR:-./sal_bench}
BOARD=${BOARD:-$(uname -n 2>/dev/null || echo unknown)}
# The _Out_ functions (strcpy/strcat/memcpy/memset/...) dump their written
# buffer to stdout on every successful trial, which can reach multiple GB within
# the time cap. Bound it two ways: a hard per-file ceiling during the run
# (ulimit -f, blocks) and a trim of the kept per-function logs afterwards.
# learnwitch.log (the actual SAL data) is only tens of KB, far under either.
FSIZE_BLOCKS=${FSIZE_BLOCKS:-16384}     # ulimit -f: ~8-16 MB/file (shell block size); far over the ~tens-of-KB learnwitch.log
LOGCAP_BYTES=${LOGCAP_BYTES:-262144}    # keep first 256 KB of each stdout/stderr log
export WSH_TIMEOUT

OS=$(uname -s)
ARCH=$(uname -m)
KERNEL=$(uname -r 2>/dev/null || echo unknown)

# SPARC blind-spot mitigation (sparc only). glibc's SPARC str* comparators read
# operands with non-faulting speculative loads (ldxa ... #ASI_PRIMARY_NO_FAULT)
# on unaligned pointers, so the odd poison markers (0x41414141) never trap and
# strcmp/strcoll/strtol/strtoul + the read operand of memcmp/strncmp go
# untagged. WSH_PTR_ALIGN=8 tells scripts/annotate to use 8-byte-aligned
# markers, which take the ordinary faulting-load path. Exported ONLY for sparc;
# unset everywhere else, so annotate's markers stay 0x4N4N4N4N byte-for-byte on
# every other architecture (annotate's mk() is the identity when it is unset).
case "$ARCH" in
	sparc64|sparc|sparcv9) WSH_PTR_ALIGN=8; export WSH_PTR_ALIGN ;;
esac

# ----------------------------------------------------------------------
# HARDCODED function corpus (identical on every box, for direct comparison
# with the aarch64/riscv64/mips benchmarks). Edit here to change the set.
# ----------------------------------------------------------------------
CORPUS="atof atoi atol bcmp index rindex \
memchr memcmp memcpy memmove memset \
strcat strchr strcmp strcoll strcpy strcspn strdup strlen \
strncat strncmp strncpy strnlen strpbrk strrchr strspn strstr \
strtod strtok strtol strtoul strxfrm"

NFUNCS=$(echo $CORPUS | wc -w | tr -d ' ')
# Per-function hard cap = whole budget / number of functions (safety net;
# the real per-call limit is WSH_TIMEOUT, enforced inside wsh).
PERFUNC_CAP=$(( TOTAL_HOURS * 3600 / NFUNCS ))

log(){ echo "== $*"; }

# ----------------------------------------------------------------------
# Locate the wsh wrapper (it must be the -S wrapper so testfunc() is loaded).
# ----------------------------------------------------------------------
if [ ! -x "$WSH" ]; then
	# fall back to PATH
	if command -v wsh >/dev/null 2>&1; then WSH=$(command -v wsh); else
		echo "!! wsh not found (looked at \$WSH and PATH). Set WSH=/path/to/wcc-env/wsh" >&2
		exit 1
	fi
fi
log "wsh: $WSH"

# ----------------------------------------------------------------------
# Discover the libc image (for loadbin + metadata). OS-dispatched; the first
# existing match wins. Override with LIBC_PATH. On musl the runtime linker IS
# libc (/lib/ld-musl-<arch>.so.1).
# ----------------------------------------------------------------------
pick_first(){ for p in "$@"; do [ -e "$p" ] && { echo "$p"; return 0; }; done; return 1; }

detect_libc(){
	[ -n "${LIBC_PATH:-}" ] && { echo "$LIBC_PATH"; return 0; }
	case "$OS" in
	Linux)
		# musl first (ld-musl-*.so.1), then glibc multiarch / classic paths
		pick_first /lib/ld-musl-*.so.1 2>/dev/null && return 0
		pick_first \
			/lib/*/libc.so.6 /usr/lib/*/libc.so.6 \
			/lib64/libc.so.6 /lib/libc.so.6 /usr/lib/libc.so.6 2>/dev/null && return 0
		;;
	FreeBSD|DragonFly) pick_first /lib/libc.so.7 /lib/libc.so.* /usr/lib/libc.so 2>/dev/null && return 0 ;;
	OpenBSD)
		# highest-versioned libc.so.N.M
		ls -1 /usr/lib/libc.so.* 2>/dev/null | sort -t. -k3,3n -k4,4n | tail -1 | grep . && return 0
		;;
	NetBSD)  pick_first /usr/lib/libc.so /lib/libc.so.12 /usr/lib/libc.so.* 2>/dev/null && return 0 ;;
	SunOS)   pick_first /lib/64/libc.so.1 /lib/libc.so.1 2>/dev/null && return 0 ;;
	GNU)     # GNU/Hurd: glibc with SONAME libc.so.0.3 (not .6), under *-gnu/
		pick_first /lib/*/libc.so.0.3 /usr/lib/*/libc.so.0.3 \
			/lib/libc.so.0.3 /usr/lib/libc.so.0.3 2>/dev/null && return 0 ;;
	esac
	return 1
}
LIBC=$(detect_libc || true)
[ -n "$LIBC" ] && log "libc: $LIBC" || log "libc: (not auto-detected; testfunc uses wsh's reflected libc)"

# libc flavour, for the multi-OS matrix
LIBC_TYPE=glibc
case "$OS" in
Linux) case "$LIBC" in *ld-musl-*) LIBC_TYPE=musl ;; *) LIBC_TYPE=glibc ;; esac ;;
GNU)   LIBC_TYPE=glibc ;;   # GNU/Hurd uses glibc
*)     LIBC_TYPE=bsd ;;
esac

libc_version(){
	case "$LIBC_TYPE" in
	glibc) ldd --version 2>/dev/null | head -1 || echo "glibc (unknown version)" ;;
	musl)  # musl's ldd/linker prints its version banner to stderr
		( "$LIBC" 2>&1 || true ) | grep -i version | head -1 || echo "musl libc" ;;
	*)     echo "$OS libc ($(basename "${LIBC:-libc}"))" ;;
	esac
}

cpu_isa(){
	if [ -r /proc/cpuinfo ]; then
		# model name (x86/ppc) or isa line (riscv) or Features (arm); first useful line
		awk -F: '/model name|isa|cpu model|Features|machine/{gsub(/^[ \t]+/,"",$2); print $2; exit}' /proc/cpuinfo
	else
		sysctl -n hw.model 2>/dev/null || echo unknown
	fi
}

# ----------------------------------------------------------------------
# Prepare output dir. learnwitch.log MUST live in the CWD we run wsh from,
# because wsh appends TAG/SIG to ./learnwitch.log; we run wsh inside $OUTDIR.
# ----------------------------------------------------------------------
mkdir -p "$OUTDIR"
OUTDIR=$(cd "$OUTDIR" && pwd)
: > "$OUTDIR/learnwitch.log"

# testfunc() also emits the "fortified-tests" crash-PoC tier to fixed /tmp paths
# (controlled WRITE/EXEC PoCs, READ faults, SIGABRT, misc signals, global
# writes, IFUNC aliases). Clear them so this run's logs are self-contained; we
# collect them into $OUTDIR at the end.
WITCH_LOGS="witchcraft-pocs witchcraft-abrt witchcraft-reads witchcraft-misc witchcraft-globals witchcraft-pocs-aliases"
for w in $WITCH_LOGS; do : > "/tmp/$w.log" 2>/dev/null || true; done

TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
PAGESIZE=$(getconf PAGESIZE 2>/dev/null || getconf PAGE_SIZE 2>/dev/null || echo unknown)
cat > "$OUTDIR/arch_metadata.json" <<EOF
{
  "os": "$OS",
  "architecture": "$ARCH",
  "page_size": "$PAGESIZE",
  "board": "$BOARD",
  "kernel": "$KERNEL",
  "cpu_isa": "$(cpu_isa | sed 's/"/\\"/g')",
  "libc_type": "$LIBC_TYPE",
  "libc_path": "${LIBC:-}",
  "libc_version": "$(libc_version | sed 's/"/\\"/g')",
  "seed": $SEED,
  "iterations": $ITER,
  "perfunc_cap_s": $PERFUNC_CAP,
  "wsh_timeout_s": $WSH_TIMEOUT,
  "timestamp": "$TS"
}
EOF

# loadbin policy is ARCH-dependent -- this matters, do not "simplify" to always
# or never:
#
#   glibc on x86_64 / i?86  -> NO loadbin.
#     The process libc is flat and directly reflected, so testfunc() calls the
#     runtime, IFUNC-resolved mem/str variants (arg[0] == dlsym() result) and
#     IFUNC name attribution works. Prefixing loadbin("$LIBC") re-maps the
#     on-disk image and rebinds the function globals to their *unresolved*
#     STT_GNU_IFUNC entries (addr 0 / resolver), whose addresses match neither
#     the runtime dlsym() result nor any public symbol -> "SIG ?", no TAG for
#     memcpy/memset/strcpy/... (observed: cfarm13/14 x86_64, cfarm26 i686).
#
#   everything else -> KEEP loadbin (only if a libc image was found).
#     On ppc64/ppc64le/s390x glibc the process-libc functions are NOT directly
#     callable without loadbin (function descriptors / different resolution):
#     stripping it yields 0 TAGs (observed: cfarm29 ppc64le 12->0, cfarm191
#     s390x, cfarm436 ppc64). musl and the BSDs were validated WITH loadbin, so
#     they keep it unchanged. $LIBC is also used for logging/arch_metadata.json.
#   glibc on sparc64 -> NO loadbin (verified cfarm202).
#     The process libc is directly reflected and callable (interactive memcpy
#     classifies + tags with no loadbin), and memcpy is NOT an IFUNC here
#     (alibimpl=="memcpy"). loadbin() re-maps a second full libc, which on
#     sparc64 stalls wsh startup (SIGALRM timeout) and yields an EMPTY
#     learnwitch -- total loss, not just the IFUNC subset.
LOADBIN=""
case "$OS" in
GNU)
	# GNU/Hurd: startup auto-reflection surfaces only the IFUNC/string set (no
	# malloc), so annotate's allocations fail without a full-libc reflection.
	# loadbin is REQUIRED here -- unlike Linux x86 glibc, which runs WITHOUT it.
	[ -n "$LIBC" ] && LOADBIN="loadbin(\"$LIBC\"); " ;;
*)
	case "$LIBC_TYPE:$ARCH" in
		glibc:x86_64|glibc:i386|glibc:i486|glibc:i586|glibc:i686) : ;;  # no loadbin
		glibc:sparc64|glibc:sparc) : ;;                                # no loadbin
		*) [ -n "$LIBC" ] && LOADBIN="loadbin(\"$LIBC\"); " ;;
	esac ;;
esac

log "SAL benchmark: $NFUNCS functions, seed=$SEED, iter=$ITER, per-call=${WSH_TIMEOUT}s, cap=${PERFUNC_CAP}s/fn, budget=${TOTAL_HOURS}h"
START=$(date +%s)
cd "$OUTDIR"   # wsh appends ./learnwitch.log in the CWD

# Per-function watchdog: kill wsh after PERFUNC_CAP seconds. Portable -- no
# timeout(1) dependency, so it bounds the run identically on Linux and on the
# BSDs (OpenBSD/NetBSD ship no timeout(1)). TAGs are fflush'd to learnwitch.log
# as they are discovered, so a function cut short still contributes what it
# learned before the cap.
run_one(){
	fn=$1
	log " [+] $fn"
	printf '%stestfunc(%s, %s); exit(0);\n' "$LOADBIN" "$fn" "$ITER" > ".sal_in_$fn"
	# Hard per-file size cap: a function that spews to stdout (strcpy/strcat/...
	# dumping buffers) gets SIGXFSZ at the cap and stops, instead of filling the
	# disk. SAL tags are flushed to learnwitch.log as found (early), so the
	# annotation is already captured; ulimit -c 0 avoids a big core dump.
	( ulimit -f "$FSIZE_BLOCKS" 2>/dev/null || true
	  ulimit -c 0 2>/dev/null || true
	  exec "$WSH" -s "$SEED" < ".sal_in_$fn" > "stdout_$fn.log" 2> "stderr_$fn.log" ) &
	pid=$!
	# Watchdog fds go to /dev/null: otherwise it (and any orphaned `sleep` it
	# leaves behind) would inherit our stdout and keep the pipe open past the
	# logical end of the run, making a reading ssh/nohup appear to hang.
	( sleep "$PERFUNC_CAP"; kill -TERM "$pid" 2>/dev/null; sleep 3
	  kill -KILL "$pid" 2>/dev/null ) >/dev/null 2>&1 &
	wd=$!
	wait "$pid" 2>/dev/null || true
	kill -TERM "$wd" 2>/dev/null || true
	wait "$wd" 2>/dev/null || true
	rm -f ".sal_in_$fn"
}

# Total-budget guard: stop launching new functions once the whole-run budget is
# spent (belt-and-suspenders alongside the per-function cap).
BUDGET=$(( TOTAL_HOURS * 3600 ))
for fn in $CORPUS; do
	now=$(date +%s)
	if [ $(( now - START )) -ge "$BUDGET" ]; then
		log "budget ${TOTAL_HOURS}h reached -- stopping before $fn"
		break
	fi
	run_one "$fn"
done

END=$(date +%s)
ELAPSED=$(( END - START ))

# prototypes() re-reads ./learnwitch.log from disk, so a final pass dumps the
# accumulated prototype set for the whole corpus.
( cd "$OUTDIR" && printf '%sprototypes(); exit(0);\n' "$LOADBIN" \
    | "$WSH" -s "$SEED" > "$OUTDIR/prototypes.log" 2>/dev/null ) || true

# ----------------------------------------------------------------------
# Summarise learnwitch.log -> sal_bench_summary.log
# ----------------------------------------------------------------------
LW="$OUTDIR/learnwitch.log"
# NB: `grep -c` prints "0" AND exits non-zero on no match, so `|| echo 0` would
# double-print. Use `|| true` and default the (possibly empty) capture to 0.
count(){ c=$(grep -c "$1" "$LW" 2>/dev/null || true); echo "${c:-0}"; }
tags=$(count '^TAG ')
sigs=$(count '^SIG ')
in_c=$(count '_input_ptr')
out_c=$(count '_output_ptr')
exec_c=$(count '_exec_ptr')
# Unique (func, argN, tag) triples, func-sorted. TAG line:
#   TAG <libpath> <func> argumentN <_tag_> <offset>
uniq_tags=$(awk '$1=="TAG"{print "  "$3"  "$4"  "$5}' "$LW" | sort -u)
nfuncs_detected=$(echo "$uniq_tags" | awk '{print $1}' | sort -u | grep -c . || echo 0)

{
	echo "=== wsh SAL annotation benchmark ($ARCH / $OS / $LIBC_TYPE) ==="
	echo "Date: $(date -u)"
	echo "OS: $OS"
	echo "Architecture: $ARCH"
	echo "Board: $BOARD"
	echo "Kernel: $KERNEL"
	echo "CPU: $(cpu_isa)"
	echo "libc: $LIBC_TYPE ${LIBC:-} -- $(libc_version)"
	echo "Budget: ${TOTAL_HOURS}h total, ${PERFUNC_CAP}s per function (hard cap)"
	echo "Trials per function: $ITER (seed $SEED)"
	echo "Per-call timeout (WSH_TIMEOUT): ${WSH_TIMEOUT}s"
	echo
	echo "=== Results ==="
	echo "Total benchmark time: ${ELAPSED}s"
	echo "Total TAG entries:    $tags"
	echo "Total SIG records:    $sigs"
	echo "Unique functions:     $nfuncs_detected"
	echo "_input_ptr (read):    $in_c"
	echo "_output_ptr (write):  $out_c"
	echo "_exec_ptr (exec):     $exec_c"
	echo
	echo "Per-function breakdown:"
	echo "---"
	echo "$uniq_tags"
	echo
	if [ "$in_c" -gt 0 ] && [ "$out_c" -gt 0 ]; then
		echo "PASS: Both read and write faults detected -- signal handler is working!"
	else
		echo "WARN: did not observe both read and write faults (in=$in_c out=$out_c)"
	fi
	if grep -lq . "$OUTDIR"/stderr_*.log 2>/dev/null; then
		echo "NOTE: per-function stderr captured in stderr_*.log"
	fi
} > "$OUTDIR/sal_bench_summary.log"

# ----------------------------------------------------------------------
# Collect the fortified-tests crash-PoC logs testfunc() wrote to /tmp.
# ----------------------------------------------------------------------
for w in $WITCH_LOGS; do
	[ -f "/tmp/$w.log" ] && cp "/tmp/$w.log" "$OUTDIR/$w.log" 2>/dev/null || true
done
if [ -f "$OUTDIR/witchcraft-pocs.log" ]; then
	npocs=$(grep -c . "$OUTDIR/witchcraft-pocs.log" 2>/dev/null || true)
	log "fortified PoCs collected: ${npocs:-0} lines in witchcraft-pocs.log"
fi

# ----------------------------------------------------------------------
# Trim kept per-function logs so the bundle stays small (the _Out_ functions
# dump their written buffer to stdout). learnwitch.log and witchcraft-*.log --
# the actual SAL data and PoC evidence -- are left intact.
# ----------------------------------------------------------------------
for f in "$OUTDIR"/stdout_*.log "$OUTDIR"/stderr_*.log; do
	[ -f "$f" ] || continue
	sz=$(wc -c < "$f" 2>/dev/null || echo 0)
	if [ "${sz:-0}" -gt "$LOGCAP_BYTES" ]; then
		{ head -c "$LOGCAP_BYTES" "$f"
		  printf '\n... [truncated: %s bytes total of %s] ...\n' "$sz" "$(basename "$f")"; } \
			> "$f.trim" && mv "$f.trim" "$f"
	fi
done

# ----------------------------------------------------------------------
# Tarball next to $OUTDIR.
# ----------------------------------------------------------------------
( cd "$(dirname "$OUTDIR")" && tar czf sal_bench.tgz "$(basename "$OUTDIR")" ) || true

echo
log "done in ${ELAPSED}s -- $tags TAGs, $sigs SIGs, $nfuncs_detected/$NFUNCS functions annotated"
log "summary:  $OUTDIR/sal_bench_summary.log"
log "tarball:  $(dirname "$OUTDIR")/sal_bench.tgz"
