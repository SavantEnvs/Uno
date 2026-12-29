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

# Upstream's GoogleTest suite (unotest/: options parsing, presets, C API, solvers, globalization, plus the AMPL
# gtests) and its AMPL end-to-end ctest cases (feasibility problem, solve result codes of uno_ampl).
# Built by build.sh with normal flags. Asserts known-answer results; no tests ran => failure.
runner="$SRC/mayhem/build-test/run_unotest"
[ -x "$runner" ] || { echo "missing $runner (build.sh should have produced it)" >&2; emit_ctrf "gtest" 0 1 0; exit 1; }
[ -x "$SRC/mayhem/build-test/uno_ampl" ] || { echo "missing uno_ampl in build-test" >&2; emit_ctrf "gtest" 0 1 0; exit 1; }
out=$(cd "$SRC/mayhem/build-test" && "$runner" 2>&1) ; echo "$out" | tail -25
passed=$(echo "$out" | sed -n 's/^\[  PASSED  \] \([0-9]*\) test.*/\1/p' | tail -1)
failed=$(echo "$out" | sed -n 's/^\[  FAILED  \] \([0-9]*\) test.*/\1/p' | tail -1)
skipped=$(echo "$out" | sed -n 's/^\[  SKIPPED \] \([0-9]*\) test.*/\1/p' | tail -1)
ran=$(echo "$out" | sed -n 's/^\[==========\] \([0-9]*\) tests\? from .* ran.*/\1/p' | tail -1)
if [ -z "$ran" ] || [ "${ran:-0}" -eq 0 ]; then emit_ctrf "gtest" 0 1 0; exit 1; fi
# the AMPL ctest cases (each asserts uno_ampl's output / the .sol solve code). Upstream's solved/iteration_limit
# cases use the default preset (filtersqp), whose QP solver for indefinite Hessians (BQPD) is not available in this
# build: HiGHS rejects the indefinite Hessian and the solve ends with code 501. The same checks are run here with
# preset=ipopt (same script, same expected codes 0 and 400) so they still assert the .sol solve codes.
cout=$(cd "$SRC/mayhem/build-test" && ctest -R '^AMPL_' -E 'AMPL_solve_code_(solved|iteration_limit)' 2>&1) ; echo "$cout" | tail -12
cran=$(echo "$cout" | sed -n 's/.*tests passed, \([0-9]*\) tests failed out of \([0-9]*\).*/\2/p' | tail -1)
cfailed=$(echo "$cout" | sed -n 's/.*tests passed, \([0-9]*\) tests failed out of \([0-9]*\).*/\1/p' | tail -1)
if [ "${cran:-0}" -ne 3 ]; then echo "expected 3 AMPL ctest cases, ran ${cran:-0}" >&2; emit_ctrf "gtest+ctest" 0 1 0; exit 1; fi
amplbin="$SRC/mayhem/build-test/uno_ampl"; hs015="$SRC/interfaces/AMPL/examples/hs015.nl"
chk="$SRC/unotest/scripts/check_ampl_solve_code.sh"
cran=$(( cran + 2 ))
bash "$chk" "$amplbin" "$hs015" 0 preset=ipopt || cfailed=$(( cfailed + 1 ))
bash "$chk" "$amplbin" "$hs015" 400 preset=ipopt max_iterations=2 || cfailed=$(( cfailed + 1 ))
emit_ctrf "gtest+ctest" "$(( ${passed:-0} + cran - cfailed ))" "$(( ${failed:-0} + cfailed ))" "${skipped:-0}"
