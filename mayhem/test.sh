#!/usr/bin/env bash
#
# mayhem/test.sh — functional tests for SingleApplication (upstream ships none), run against the
# sa_selftest driver mayhem/build.sh built with normal flags. Each case asserts the exact output of a
# real primary/secondary interaction over SingleApplication's shared memory + local socket.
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

T="$SRC/mayhem/build/test/sa_selftest"
if [ ! -x "$T" ]; then
  echo "test.sh: $T missing — mayhem/build.sh must build it" >&2
  emit_ctrf "sa_selftest" 0 1 0
  exit 1
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/sa_test.XXXXXX")
APP="satest-$$-$RANDOM"
passed=0; failed=0
check() {  # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then passed=$((passed+1)); echo "PASS $1";
  else failed=$((failed+1)); echo "FAIL $1"; echo "  expected: $(printf %q "$2")"; echo "  actual:   $(printf %q "$3")"; fi
}

# Primary instance, waits for 2 messages.
timeout 60 "$T" "$APP" primary 2 > "$work/primary.out" 2>"$work/primary.err" &
ppid=$!
for _ in $(seq 1 100); do grep -q '^PRIMARY' "$work/primary.out" 2>/dev/null && break; sleep 0.1; done
check "primary-identity" "PRIMARY isPrimary=1 isSecondary=0" "$(head -n1 "$work/primary.out")"

# A second plain instance must notify the primary and exit(EXIT_SUCCESS) from its constructor.
out=$(timeout 30 "$T" "$APP" plain 2>/dev/null); rc=$?
check "plain-instance-exits" "rc=0 out=" "rc=$rc out=$out"

# Secondary instances: identity + message delivery (text and binary payloads).
out=$(timeout 30 "$T" "$APP" secondary 68656c6c6f20776f726c64 2>/dev/null)
check "secondary-1" "$(printf 'SECONDARY isPrimary=0 isSecondary=1 id=1\nSENT 1')" "$out"
out=$(timeout 30 "$T" "$APP" secondary 00ff0a0d00417a 2>/dev/null)
check "secondary-2" "$(printf 'SECONDARY isPrimary=0 isSecondary=1 id=2\nSENT 1')" "$out"

wait "$ppid"; prc=$?
check "primary-exit" "0" "$prc"
check "primary-events" "$(printf 'PRIMARY isPrimary=1 isSecondary=0\nSTARTED\nSTARTED\nMSG 1 68656c6c6f20776f726c64\nSTARTED\nMSG 2 00ff0a0d00417a')" "$(cat "$work/primary.out")"

# After the primary is gone, a new plain instance becomes the primary itself.
timeout 30 "$T" "$APP" primary 1 > "$work/p2.out" 2>/dev/null &
p2=$!
for _ in $(seq 1 100); do grep -q '^PRIMARY' "$work/p2.out" 2>/dev/null && break; sleep 0.1; done
out=$(timeout 30 "$T" "$APP" secondary 6279 2>/dev/null)
check "secondary-after-restart" "$(printf 'SECONDARY isPrimary=0 isSecondary=1 id=1\nSENT 1')" "$out"
wait "$p2"
check "restarted-primary-events" "$(printf 'PRIMARY isPrimary=1 isSecondary=0\nSTARTED\nMSG 1 6279')" "$(cat "$work/p2.out")"

rm -rf "$work"
emit_ctrf "sa_selftest" "$passed" "$failed" 0
