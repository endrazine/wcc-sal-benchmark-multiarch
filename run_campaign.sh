#!/bin/sh
#
# run_campaign.sh -- run the SAL benchmark on a list of hosts, ONE AT A TIME.
#
# Deliberately sequential: the GCC Compile Farm is shared infrastructure, so we
# touch one machine at a time and `nice` the job to yield to other users. This
# is ordinary research usage; running the same tool on every box in parallel is
# not, and is what gets accounts flagged.
#
# For each host it: ships mk_sal_bench.sh, runs it with a 1-hour budget, and
# pulls sal_bench.tgz back into results/<label>/. A host that is down or errors
# is logged and skipped -- the campaign continues.
#
# Prerequisite: wsh is already built on each host (via wcc-installer), reachable
# at $HOME/wcc-env/wsh. This script only RUNS the benchmark; it does not build.
#
# Usage:
#   ./run_campaign.sh                 # reads hosts.txt
#   HOSTS=myhosts.txt ./run_campaign.sh
#   ITER=1000 TOTAL_HOURS=1 WSH_TIMEOUT=10 ./run_campaign.sh
#
# hosts.txt format (one per line; '#' comments and blank lines ignored):
#   <label>   <ssh-target>            [remote-dir]
#   cfarm27   endrazine@cfarm27.cfarm.net
#   cfarm94   endrazine@cfarm94.cfarm.net   wcc-sal-benchmark-multiarch
#
set -u

HOSTS=${HOSTS:-hosts.txt}
SEED=${SEED:-1234}
ITER=${ITER:-80}
WSH_TIMEOUT=${WSH_TIMEOUT:-10}
TOTAL_HOURS=${TOTAL_HOURS:-1}
RDIR_DEFAULT=${RDIR:-wcc-sal-benchmark-multiarch}
NICE=${NICE:-nice -n 15}          # be a good neighbour on shared boxes
# NB: -n is essential. ssh reads stdin by default, and inside `while read ... <
# hosts.txt` it would swallow the rest of the host list, stopping the loop after
# one host. -n points ssh's stdin at /dev/null; the remote job needs no stdin.
SSH=${SSH:-ssh -n -o ConnectTimeout=20 -o BatchMode=yes}
SCP=${SCP:-scp -q -o ConnectTimeout=20}
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
GEN="$SELF_DIR/mk_sal_bench.sh"

# wsh-version gate: every box must have ~/wcc-env/wcc checked out at ONE ref, so
# the matrix compares a single wsh build rather than whatever each box happened
# to compile (a Dec-10 box and a current box are not the same experiment). Set
# EXPECT_REF explicitly, or let it auto-read from a local reference checkout
# (REF_REPO, default ~/wcc-git). Empty disables the gate (not recommended).
REF_REPO=${REF_REPO:-$HOME/wcc-git}
if [ -z "${EXPECT_REF:-}" ] && [ -d "$REF_REPO/.git" ]; then
	EXPECT_REF=$(git -C "$REF_REPO" rev-parse HEAD 2>/dev/null || echo "")
fi
EXPECT_REF=${EXPECT_REF:-}
if [ -n "$EXPECT_REF" ]; then
	echo "== wsh-version gate: boxes must be at $(printf %.10s "$EXPECT_REF") (set EXPECT_REF= or REF_REPO= to change)"
else
	echo "== WARNING: no EXPECT_REF and no $REF_REPO checkout -- wsh-version gate DISABLED"
fi
short7(){ printf %.7s "$1"; }

[ -f "$HOSTS" ] || { echo "!! no host list: $HOSTS (see hosts.txt.example)"; exit 1; }
[ -f "$GEN" ]   || { echo "!! mk_sal_bench.sh not found next to this script"; exit 1; }

mkdir -p "$SELF_DIR/results" "$SELF_DIR/logs"
ok=0; fail=0; stale=0

while read label target rdir _rest; do
	case "$label" in ''|\#*) continue ;; esac
	[ -n "${target:-}" ] || { echo "!! [$label] no ssh target, skipping"; continue; }
	rdir=${rdir:-$RDIR_DEFAULT}
	plog="$SELF_DIR/logs/$label.log"
	echo "=== [$label] $target  (dir: $rdir) ==="

	if ! $SSH "$target" "mkdir -p '$rdir'" >"$plog" 2>&1; then
		echo "  !! unreachable (see logs/$label.log)"; fail=$((fail+1)); continue
	fi

	# wsh-version gate: refuse a box whose wsh isn't the expected build.
	if [ -n "$EXPECT_REF" ]; then
		got=$($SSH "$target" 'git -C ~/wcc-env/wcc rev-parse HEAD 2>/dev/null' 2>>"$plog" | tr -d "\r\n ")
		if [ -z "$got" ]; then
			echo "  !! no wsh checkout at ~/wcc-env/wcc -- install/build first (SKIP)"
			stale=$((stale+1)); continue
		fi
		if [ "$got" != "$EXPECT_REF" ]; then
			echo "  !! stale wsh: box=$(short7 "$got") want=$(short7 "$EXPECT_REF") -- rebuild first (SKIP)"
			stale=$((stale+1)); continue
		fi
		echo "  wsh ok ($(short7 "$got"))"
	fi

	if ! $SCP "$GEN" "$target:$rdir/mk_sal_bench.sh" >>"$plog" 2>&1; then
		echo "  !! scp generator failed"; fail=$((fail+1)); continue
	fi

	echo "  running (budget ${TOTAL_HOURS}h, iter $ITER, niced)..."
	if ! $SSH "$target" \
		"cd '$rdir' && $NICE env SEED=$SEED ITER=$ITER WSH_TIMEOUT=$WSH_TIMEOUT TOTAL_HOURS=$TOTAL_HOURS BOARD='$label' sh mk_sal_bench.sh" \
		>>"$plog" 2>&1; then
		echo "  !! benchmark run failed (see logs/$label.log)"; fail=$((fail+1)); continue
	fi

	if ! $SCP "$target:$rdir/sal_bench.tgz" "$SELF_DIR/results/.tmp-$label.tgz" >>"$plog" 2>&1; then
		echo "  !! could not fetch sal_bench.tgz"; fail=$((fail+1)); continue
	fi
	rm -rf "$SELF_DIR/results/$label"
	mkdir -p "$SELF_DIR/results/$label"
	tar xzf "$SELF_DIR/results/.tmp-$label.tgz" --strip-components=1 \
		-C "$SELF_DIR/results/$label" >>"$plog" 2>&1 || true
	rm -f "$SELF_DIR/results/.tmp-$label.tgz"

	# Post-collection sanity: learnwitch.log must have TAGs, else the transfer
	# dropped data or the run was empty (the hardened generator trims before
	# tarring, so this should not happen -- but verify, don't assume).
	lw="$SELF_DIR/results/$label/learnwitch.log"
	nt=$(grep -c '^TAG ' "$lw" 2>/dev/null || true); nt=${nt:-0}
	if [ "$nt" -eq 0 ]; then
		echo "  !! collected but learnwitch has 0 TAGs (bad transfer or empty run)"
		fail=$((fail+1)); continue
	fi
	nf=$(awk '$1=="TAG"{print $3}' "$lw" 2>/dev/null | sort -u | wc -l | tr -d ' ')
	echo "  collected -> results/$label/  ($nf funcs, $nt TAGs)"
	ok=$((ok+1))
done < "$HOSTS"

echo
echo "=== campaign done: $ok ok, $fail failed, $stale stale/skipped ==="
[ "$stale" -gt 0 ] && echo "   ($stale box(es) skipped for wrong/absent wsh -- rebuild to $(short7 "$EXPECT_REF") and re-run)"
echo "next: python3 aggregate.py   # regenerate MATRIX.md + matrix.csv"
