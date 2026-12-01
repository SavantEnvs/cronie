#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# Runs upstream's own regression tests (the automake TESTS, run directly from the normal-flags build in
# mayhem/build-test so nothing is compiled here) plus known-answer checks of the three fuzzed CLIs.
export TZ=UTC
B="$SRC/mayhem/build-test"
for b in anacron/anacron src/crontab src/cronnext; do
  [ -x "$B/$b" ] || { echo "missing $B/$b — mayhem/build.sh did not build the test suite" >&2; emit_ctrf cronie-tests 0 1; exit 1; }
done
tmp=$(mktemp -d "${TMPDIR:-/tmp}/cronie-test.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
passed=0; failed=0
ok()  { echo "PASS: $1"; passed=$((passed+1)); }
bad() { echo "FAIL: $1"; failed=$((failed+1)); }

# 1) upstream regression tests (src/test-cronnext-tz.sh, anacron/test-hour-window.sh); they expect cwd = build dir
for t in src/test-cronnext-tz.sh anacron/test-hour-window.sh; do
  if (cd "$B" && sh "$SRC/$t"); then ok "$t"; else bad "$t"; fi
done

# 2) cronnext: known next-run times from 2026-01-01 00:00:00 UTC (1767225600)
printf 'SHELL=/bin/sh\n*/5 1-3 * jan mon echo x\n30 4 1,15 * * echo y\n@weekly echo z\n' > "$tmp/u.cron"
got=$("$B/src/cronnext" -t 1767225600 "$tmp/u.cron" 2>&1)
# @weekly = "0 0 * * 0" -> Sun 2026-01-04 00:00 = 1767484800; "30 4 1 ..." -> 1767241800 (earliest)
[ "$got" = "next: 1767241800" ] && ok "cronnext next" || bad "cronnext next (got: $got)"
# -c dumps every entry of the crontab with its own next run
got=$("$B/src/cronnext" -c -t 1767225600 "$tmp/u.cron" 2>&1 | grep 'nextstring:' | sed 's/^ *//' | sort)
want=$(printf '%s\n' 'nextstring: Mon Jan  5 01:00:00 2026' 'nextstring: Sun Jan  4 00:00:00 2026' 'nextstring: Thu Jan  1 04:30:00 2026' | sort)
[ "$got" = "$want" ] && ok "cronnext -c per-entry next" || bad "cronnext -c per-entry next (got: $got)"

# 3) crontab -T: accepts a valid table, rejects a bad field with the right diagnostic
if out=$("$B/src/crontab" -T "$tmp/u.cron" 2>&1) && [ "$out" = "No syntax issues were found in the crontab file." ]; then
  ok "crontab -T valid"; else bad "crontab -T valid (got: $out)"; fi
printf '0 0 * * 9 echo bad\n' > "$tmp/bad.cron"
out=$("$B/src/crontab" -T "$tmp/bad.cron" 2>&1); rc=$?
case "$out" in *"bad day-of-week"*"Syntax issues were found"*) [ $rc -ne 0 ] && ok "crontab -T bad dow" || bad "crontab -T bad dow rc=$rc";;
  *) bad "crontab -T bad dow (got: $out)";; esac

# 4) anacron -T: a valid tab passes silently; a bad line and an out-of-range RANDOM_DELAY are reported
mkdir -p "$tmp/spool"
printf 'SHELL=/bin/sh\nRANDOM_DELAY=45\nSTART_HOURS_RANGE=3-22\n1 5 cron.daily echo d\n@monthly 45 cron.monthly echo m\n' > "$tmp/ok.tab"
out=$("$B/anacron/anacron" -T -S "$tmp/spool" -t "$tmp/ok.tab" 2>&1); rc=$?
[ $rc -eq 0 ] && [ -z "$out" ] && ok "anacron -T valid" || bad "anacron -T valid rc=$rc out=$out"
printf '1 5 nojobcmd\n' > "$tmp/bad.tab"
out=$("$B/anacron/anacron" -T -S "$tmp/spool" -t "$tmp/bad.tab" 2>&1); rc=$?
case "$out" in *"Invalid syntax in $tmp/bad.tab on line 1"*) [ $rc -ne 0 ] && ok "anacron -T bad line" || bad "anacron -T bad line rc=$rc";;
  *) bad "anacron -T bad line (got: $out)";; esac
printf 'RANDOM_DELAY=99999999999999999999\n1 5 j echo j\n' > "$tmp/rd.tab"
out=$("$B/anacron/anacron" -T -S "$tmp/spool" -t "$tmp/rd.tab" 2>&1); rc=$?
case "$out" in *"number out of range on line 1"*) [ $rc -ne 0 ] && ok "anacron RANDOM_DELAY range" || bad "anacron RANDOM_DELAY rc=$rc";;
  *) bad "anacron RANDOM_DELAY range (got: $out)";; esac

emit_ctrf cronie-tests "$passed" "$failed"
