# Methodology & Known Edges

This document explains how the SAL fault-injection oracle works across the
GCC Compile Farm fleet, the architecture- and OS-specific root causes we had
to fix to reach fleet-wide coverage, the `loadbin` policy, how the scorer
treats aliased libc functions / precision / mode accuracy, and the known edges
that cap recall below 100% on a few machines.

The headline result (raw primary-name scoring, no sibling crediting):

> **24 machines — every architecture, libc and OS producing valid SAL — recall
> 88–100%, precision 96–100%, mode-accuracy 96–100%.** SAL annotation discovery
> is demonstrably architecture-, libc-, and OS-independent, spanning Linux
> (glibc, musl), Oracle Solaris (SysV libc) and the BSDs (FreeBSD, OpenBSD,
> NetBSD) across x86-64, i686, ARM64, PPC (LE/BE/32), RISC-V, MIPS, s390x,
> SPARC64 and LoongArch.

---

## 1. How the oracle works

`testfunc(f, N)` forks `N` trials per libc function. In each trial it poisons
the pointer arguments with per-argument markers — `0x41414141` for argument 1,
`0x42424242` for argument 2, … `0x46464646` for argument 6 — calls the
reflected function through `libcall()`, and catches the resulting `SIGSEGV` /
`SIGBUS`. From the trap it recovers the faulting address, decides whether the
function *read* the poisoned pointer (`_input_ptr`) or *wrote* through it
(`_output_ptr`), and writes a `TAG` record (prototype) plus a `SIG` record to
`./learnwitch.log`.

The one platform-dependent step is recovering the exact faulting address and
matching it back to an argument. `si_addr` from `siginfo` is byte-exact on most
architectures, but not all — see §3 (SPARC) and §4 (s390x), which are the two
places the hardware does not hand us a clean byte address and we have to work
for it.

---

## 2. The fixes

### 2.1 IFUNC attribution without `loadbin` (x86_64, i686 / glibc)

glibc resolves hot `mem*`/`str*` functions to hidden, CPU-specific variants via
`STT_GNU_IFUNC`. Once resolved, `dladdr`/`dladdr1` on the resolved variant
often returns a null symbol name, so the reflected address could not be
attributed to a public function and no annotation was emitted.

Fix, in two parts: on glibc x86 we stopped mapping a second libc copy with
`loadbin` (see §5), and we taught `scan_symbol` to register the public name at
the resolved address even when `dladdr1` cannot describe it. x86_64 and i686
then annotate from the ordinary startup reflection.

### 2.2 IFUNC attribution *under* `loadbin` (s390x, ppc64le, ppc64-BE / glibc)

ppc64/ppc64le/s390x glibc *require* `loadbin` for the reflected functions to be
callable at all (§5), so the no-loadbin remedy from §2.1 was not available. The
`scan_symbol` glibc path gained an `else if (ret)` branch: when `dladdr1`
cannot describe an IFUNC-resolved address but we do have a resolved target
address `ret`, register the public name at `ret` anyway.

One change lifted all three machines (roughly 13/32 → 29/32 each). On ppc64
big-endian it also corrected precision from 74 % to 94 %, because the
previously-misattributed tags had been landing on the wrong symbol.

### 2.3 `xalloc` alignment — the sparc64 startup hang

On sparc64, wsh hung at startup in an infinite `SIGBUS`/`BUS_ADRALN` loop
(confirmed by `strace` showing repeated `BUS_ADRALN` at a 4-aligned but not
8-aligned address). The cause was `xalloc`'s auto-reference fill writing the
returned pointer with a word store `*ptr2 = ret` at an address that SPARC
requires to be 8-aligned but was only 4-aligned.

Fix: write the pointer byte-wise with `memcpy(ptr2, &ret, sizeof(ret))` instead
of a direct word store. This is alignment-agnostic and byte-for-byte identical
in effect on every other architecture. (Raising `WSH_TIMEOUT` did not help —
it was a hard fault loop, not slowness.)

### 2.4 The sparc64 comparator blind spot — `#ASI_PNF` non-faulting loads

With the hang fixed, sparc64 still tagged zero comparator/parser second-pointer
arguments. The root cause is specific to the SPARC ABI and is the most
interesting finding in this work.

glibc's sparc64 `strcmp` (and `strcoll`, and the `strtol`/`strtoul` family)
first checks whether its pointer operands are 8-byte aligned, and if *either*
is not, branches to an unaligned path that uses **`ldxa [addr] #ASI_PRIMARY_NO_FAULT`**
— a non-faulting load. `ASI_PNF` returns `0` on unmapped memory instead of
trapping. Our poison markers (`0x41414141`, `0x42424242`, …) are not 8-aligned
(`0x41414141 & 7 == 1`), so OR-ing the two operands together leaves the low
bits set, the alignment test fails, control takes the unaligned path, and the
poisoned read **silently returns 0 with no SIGSEGV** — nothing to catch, nothing
to tag.

The disassembly of the `strcmp` preamble makes it self-evident:

```asm
<+0>:   or    %o1, %o0, %g1              ; OR both pointers together
<+8>:   btst  7, %g1                     ; are they 8-byte aligned?
<+12>:  bne   → +220                     ; if EITHER is unaligned → unaligned path
...
<+244>: ldxa  [ %o0 ] #ASI_PNF, %o5          ; ← non-faulting load
<+264>: ldxa  [ %o0 + %o1 ] #ASI_PNF, %g6    ; ← non-faulting load
```

The fault we rely on happens only on the *aligned* path, which uses ordinary
trapping loads. So the remedy is to hand these functions **8-byte-aligned
markers**: with aligned operands the alignment test passes, `strcmp` takes the
fast trapping path, and the poisoned read faults and tags exactly as on every
other architecture. The manual check confirmed it: `strcmp(0x41410000, 0x42420000)`
(both 8-aligned) → `SIGSEGV`, tagged `READ`; `strcmp(0x41414141, …)` (unaligned)
→ no fault.

The fix is scoped to SPARC only, via an environment flag so no other
architecture changes by a single byte:

- The `annotate` script reads `WSH_PTR_ALIGN` and, when set `> 1`, rounds each
  marker down to that alignment: `mk(v) = v - (v % align)`. With the flag unset
  (every non-SPARC machine), `mk()` is the identity and the markers are exactly as
  before — `0x41414141` stays `0x41414141`.
- `mk_sal_bench.sh` exports `WSH_PTR_ALIGN=8` *only* when `uname -m` is a sparc
  variant, so the flag fires on cfarm202 and nowhere else. On sparc the markers
  become `0x41414140`, `0x42424240`, … (all `& 7 == 0`).

Result on cfarm202: recall 79 % → **96 %**, precision **100 %**, zero false
positives. The previously-blind `strcmp`/`strcoll` now tag both operands.

### 2.5 Oracle Solaris 11.4 (SunOS — i86pc and sun4v)

Solaris needed five OS-guarded code changes, all `#if defined(__sun)` so every
other platform compiles byte-for-byte identically:

- **`sigjmp_buf` recovery buffers.** The two-level fault recovery saves state
  with `sigsetjmp`, but the buffers were typed `jmp_buf`. On Solaris
  `sigjmp_buf` is larger than `jmp_buf`, so `sigsetjmp` overran the field into
  the adjacent allocation — it corrupted the embedded Lua interpreter state and
  crashed at startup. Fixed by typing the recovery buffers `sigjmp_buf`.
- **`siglongjmp` out of the handler.** Plain `longjmp` does not restore the
  signal mask on Solaris, so after the first recovered fault `SIGSEGV` stayed
  blocked and the next fault killed the process. Recovery now uses `siglongjmp`.
- **Non-fatal `dlopen`.** Solaris tags `ld.so.1` `DF_1_NOOPEN`; `dlopen`-ing it
  during reflection fails. That failure is now skipped rather than fatal.
- **Checked `dladdr` return (general fix).** `resolve_addr` used
  `dli.dli_fname` without checking that `dladdr` succeeded; on Solaris/SPARC
  `dladdr` leaves `dli` unpopulated, so a non-NULL-but-garbage pointer reached
  `strncmp`. Now gated on the return value — byte-stable everywhere `dladdr`
  succeeds.
- **SPARC/Solaris trap PC.** On sparc64 Linux the handler receives a kernel
  `sigcontext` (PC at a fixed byte offset); on Solaris it receives a real
  `ucontext_t`, so the PC is read from `uc_mcontext.gregs[REG_PC]`. With the PC
  recovered, the existing instruction-decode path (§3) classifies read vs write.

Build side (a SunOS-only Makefile branch, so Linux/BSD flags are unchanged):
Solaris `ld` rejects GNU `-rdynamic`/`-Wl,-E` (the dynamic symbol table is
exported by default, so reflection still works); `-fstack-protector-all` →
`-fno-stack-protector` (no `__stack_chk_guard` in Solaris libc); `<sys/link.h>`
is included for the ELF `Dyn`/`DT_*`/`DF_1_*` types; `<sys/ptrace.h>` is absent;
and a trailing `.att_syntax prefix;` resets the assembler after each
Intel-syntax `popf` block (an assembler directive that emits no code, so it is
byte-stable on every x86 target).

---

## 3. Fault-address recovery per architecture

Classifying `_input_ptr` vs `_output_ptr` needs two things: which access type
produced the fault (read / write / execute) and the exact faulting address. The
oracle takes the access type from a hardware fault register where the kernel
exposes one, and otherwise disassembles the faulting instruction at the PC. The
channel tracks the **OS**, not just the architecture:

- **x86 / x86_64 — page-fault error code.** Linux delivers it in
  `gregs[REG_ERR]`, FreeBSD/DragonFly in `mc_err` (bit 1 = write, bit 4 =
  instruction fetch), and **Solaris** (i86pc) in `gregs[REG_ERR]` as well — no
  instruction decode on any of the three. But **OpenBSD** does not copy the
  error code into the signal context, so OpenBSD x86 falls back to instruction
  decode.
- **PowerPC — DSISR + trap type.** Trap `0x300` (DSI) is a data access with the
  DSISR store bit (IBM bit 6, `1<<25`) distinguishing write from read; `0x400`
  (ISI) is an instruction fetch. Hardware-provided on Linux (glibc and musl) and
  FreeBSD (`mc_dsisr`); no decode.
- **AArch64 — exception syndrome (ESR).** The WnR bit (bit 6) of a Data Abort
  gives write vs read. Linux exposes the ESR in `sigcontext.__reserved[]`;
  OpenBSD passes it in `si_trapno`. But **FreeBSD and NetBSD** carry no ESR in
  the signal frame, so arm64 there falls back to instruction decode.
- **RISC-V, MIPS (Linux), SPARC, s390x — instruction decode.** No usable
  hardware access-type field, so the faulting instruction at the PC is
  disassembled to tell load from store. This covers **Solaris SPARC (sun4v)**
  too — it has no error code, so it uses the same decode as sparc64 Linux, with
  the PC taken from `gregs[REG_PC]` (§2.5). (MIPS on OpenBSD is the exception:
  the kernel passes the access type in `si_trapno`, so no decode there.)

The faulting address is byte-exact from `si_addr` on every architecture except
s390x — see §4. SPARC's `si_addr` is byte-exact too, but see §2.4 for the
`#ASI_PNF` path that suppresses the fault entirely unless operands are aligned.

**cfarm240 (Morello / CheriBSD).** One AArch64/BSD host, cfarm240, is physically
a Research Morello SoC running CheriBSD (`GENERIC-MORELLO-PURECAP` kernel). The
SAL campaign there was run in the **hybrid ABI** — classic 64-bit pointers,
ordinary `SIGSEGV` against the base `libc.so.7` — so it recovers and classifies
faults on exactly the same page-fault channel as the other AArch64/BSD boxes,
and is scored as `arm64`/`bsd` accordingly. Pure-capability SAL, where a
poisoned pointer would raise a CHERI capability fault rather than a page fault,
would require the oracle to catch that fault class; it is not exercised here and
is left as future work.

### Memory-alignment models

Architectures differ in whether an unaligned load or store faults, and this is
exactly what made the two SPARC fixes (§2.3, §2.4) necessary:

- **Strict — unaligned access traps: SPARC, MIPS.** A load or store whose
  address is not naturally aligned raises `SIGBUS` / `BUS_ADRALN`. On sparc64
  this is what the `xalloc` word store hit at startup (§2.3), and it is also why
  glibc's sparc64 string routines branch to an unaligned path built on the
  non-faulting `#ASI_PNF` loads (§2.4).
- **Hardware-handled — unaligned access completes: x86/x86-64, s390x, POWER.**
  The CPU services misaligned ordinary loads and stores transparently (sometimes
  with a small penalty), so no alignment-driven trap occurs.
- **Trap-and-emulate: RISC-V.** The ISA permits unaligned access, but hardware
  may trap it to a handler that emulates the access; it completes — slowly —
  without a user-visible fault.

The oracle never requires aligned markers itself; it is the *target libc code*
whose behaviour under the poison markers depends on this model. That is why the
SPARC remedy (§2.4) is scoped to SPARC alone via `WSH_PTR_ALIGN` and leaves
every other architecture's markers byte-for-byte unchanged.

---

## 4. z/Architecture page handling

s390x needed two page-related adjustments, both because the hardware does not
report a faulting *byte* the way other architectures do.

**(a) Faults are reported at page granularity, not byte granularity.** On s390
the trap tells us only the page that faulted, not the exact operand address. To
recover a byte-precise address we decode the faulting instruction itself —
read the opcode, then compute the effective address from its base register,
index register and displacement (`s390_classify_insn` / `s390_fault_addr`). On
every other architecture `get_fault_addr()` simply returns `si_addr`; on s390 it
returns this decoded address instead. Without this, a fault anywhere in a
marker's page could not be tied to the right argument.

**(b) Large copies can report the fault one page past the operand.** glibc's
vectorized large-copy paths on s390x can report the faulting page as one page
*beyond* the operand's first page. The argument-matching loop normally matches
`faultaddr`'s page to each argument's page (`faultaddr & ~0xfff == arg[i] & ~0xfff`).
On s390x only, if nothing matches on the same page, we retry against
`(arg[i] & ~0xfff) + 0x1000` — one page later — and accept the match only if
exactly one argument fits (ambiguous → give up, rather than guess). This
recovers the large-copy functions without risking a false attribution.

---

## 5. `loadbin` policy

`loadbin` maps a fresh copy of libc and reflects its symbols, as distinct from
the startup auto-reflection. Whether it helps or hurts depends on the
platform's IFUNC behaviour, so the benchmark generator applies it conditionally:

| Platform                                           | `loadbin`? | Why |
|----------------------------------------------------|------------|-----|
| glibc x86_64 / i386 / i486 / i586 / i686           | **no**     | §2.1 — a second libc copy reintroduces the IFUNC-attribution gap; startup reflection annotates cleanly without it |
| glibc sparc64 / sparc                              | **no**     | same IFUNC-attribution reasoning on SPARC |
| glibc ppc64 / ppc64le / s390x                      | **yes**    | reflected functions are not callable without it; §2.2 fixes attribution so it works |
| Solaris i86pc / sun4v                              | **no**     | startup reflection annotates directly; `ld.so.1` is `DF_1_NOOPEN` and skipped (§2.5) |
| musl (all), BSD (all), aarch64, riscv, mips        | **yes**    | validated; keep as-is |

Each decision is the one that produces the most complete, correctly-attributed
annotation set on that platform, verified against the golden set.

---

## 6. Scoring: aliases, precision denominator, mode accuracy

**Aliased libc functions.** Several functions in the golden set share one
implementation on many targets: `bcmp`/`memcmp`, `index`/`strchr`,
`rindex`/`strrchr`, and `memcpy`/`memmove`. Discovering SAL for one member
logically implies its sibling — identical signature, identical access pattern.
The scorer (`aggregate.py`) deliberately does **not** credit a sibling. Each
public name is scored only on what the machine actually tagged *under that
name*. A sibling the corpus never exercised falls out of the recall denominator
(recall is scoped to exercised functions), so it neither helps nor hurts the
number. The aliases are documented here as context, not folded into the score —
a machine's 96 % means 96 % of the parameters it actually ran, with nothing
credited by inference. The same strict rule means IFUNC implementation symbols
(`strnlen_avx2`, `memchr_sse2_bsf`, `__memmove_avx_unaligned`) are **not**
folded back to their public name either; where the resolver surfaced only the
variant, the public name reads as unexercised rather than being credited —
a conservative choice that understates, never inflates.

**Precision denominator.** Precision is scored over the 32-function corpus
only: tags on symbols outside it — out-of-corpus functions (`msync`,
`memcmpeq`) and the IFUNC implementation aliases above — are not false positives
*about the corpus* and are excluded from the denominator. Precision therefore
equals `TP / (TP + FP)`, reconcilable directly from the per-machine columns in
`MATRIX.md`.

**Mode accuracy.** Recall and precision score whether a pointer parameter was
*detected*. A separate **mode-accuracy** figure — exact In/Out/IO matches ÷
detected parameters — scores whether the *direction* was right. It is reported
as a first-class number so directional correctness is never hidden behind
detection recall. Across the fleet it sits at 96–100%.

---

## 7. Known edges

The handful of machines below 100 % recall are limited by trial coverage, not by
structural blind spots:

- **s390x (cfarm191) 88 %, mips64 (cfarm230) 94 %**: the missing parameters are
  second-pointer arguments of comparator/parser functions that a given random
  trial batch did not happen to pair with a faulting marker. More iterations
  (`ITER`) close the gap; the functions are not fundamentally invisible.
- **sparc64 residual (2 FN)**: the aligned-marker fix (§2.4) recovers the
  comparators on the *aligned* path. The unaligned `#ASI_PNF` path remains
  inherently non-faulting, so if a random trial pairs an unaligned companion
  buffer with a marker it will not fault there. In practice the aligned trials
  are enough to tag the parameters; the two residual FN are the same
  trial-coverage effect as above.
- **loongarch64 (cfarm400) 90 %, aarch64 (cfarm30) 95 %**: same randomized
  trial-coverage tail — a few second-pointer parameters not paired with a
  faulting marker within the budget. Functions that resolve only to an IFUNC
  implementation name (e.g. aarch64 `__memset_sve_zva64`, `__strlen_generic`)
  are scored under the public name only (§6), so they can read as unexercised
  even though a direct call classifies them correctly; this understates recall,
  it does not inflate it.
- **False positives (precision < 100 %)** are tags on non-pointer parameters
  (e.g. a length argument that happened to be dereferenced on a given path).
  They are listed per machine in `MATRIX.md`.

None of these are architecture-specific defects in SAL discovery itself; they
are the expected tail of a randomized fault-injection campaign.

**Excluded hosts.** Three Compile Farm hosts are not in the aggregate:
cfarm231 (octeon/OpenBSD) and cfarm432 (i686/GNU-Hurd) never completed a full
32-function campaign (host performance / dropped sessions), and cfarm431
(x86-64/GNU-Hurd) produced a campaign whose write-classification was not
reliable (a single interactive call classified writes correctly, but the full
campaign did not reproduce it), so its annotations could not be stood behind.
GNU/Hurd is therefore out of scope for this benchmark rather than reported with
suspect data; the exclusions are for incompleteness/reliability, not for
unfavourable results.

---

## 8. Reproducing

```sh
# fleet run (collects results/<machine>/ from every host in hosts.txt)
./run_campaign.sh

# score into MATRIX.md + matrix.csv (raw primary-name scoring)
python3 aggregate.py
```

`mk_sal_bench.sh` is self-configuring per host: it detects architecture, libc
and OS, applies the `loadbin` policy of §5, and exports `WSH_PTR_ALIGN=8` on
SPARC. No per-host manual steps are required. The wsh fixes
of §2 are in the `wcc` tree; the campaign's version gate (`EXPECT_REF`) ensures
every machine is built from the commit that contains them.
