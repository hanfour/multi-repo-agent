#!/usr/bin/env bash
# test.sh must never report success for a suite it did not run.
#
# It used to print "skipped: run 'npm --prefix mcp-server install' first" when
# mcp-server/node_modules was absent, leave NODE_RC at 0, and exit 0 — so a
# fresh checkout got a green summary while 24 TypeScript tests never executed
# (#34). CI installs deps and was unaffected, which is exactly why the hole
# survived: the only environments that hit it were local ones.
#
# Exercised against a throwaway tree so the real suite is not re-entered.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# A tree with a declared mcp-server but no installed deps, and no shell tests,
# so the mcp-server outcome alone decides the exit status.
mkdir -p "$TMP/tests" "$TMP/mcp-server"
printf '%s\n' '{"name":"stub","scripts":{"test":"true"}}' > "$TMP/mcp-server/package.json"
cp "$SCRIPT_DIR/test.sh" "$TMP/test.sh"

out=$(bash "$TMP/test.sh" 2>&1); rc=$?

if [[ $rc -ne 0 ]]; then
  ok "uninstalled mcp-server deps make the run fail"
else
  fail "run exited 0 despite never executing the mcp-server suite"
fi

case "$out" in
  *"mcp-server : ok"*) fail "summary claims mcp-server ok when it did not run" ;;
  *)                   ok "summary does not claim mcp-server ok" ;;
esac

# The operator still needs to be told what to do about it.
case "$out" in
  *"npm --prefix mcp-server install"*) ok "summary keeps the remediation hint" ;;
  *) fail "remediation hint lost" ;;
esac

# Control: with deps present and passing, the same tree exits 0. Guards against
# fixing the fail-open by making the runner unconditionally fail.
mkdir -p "$TMP/mcp-server/node_modules"
out2=$(bash "$TMP/test.sh" 2>&1); rc2=$?
if [[ $rc2 -eq 0 ]]; then
  ok "installed deps with a passing suite still exit 0"
else
  fail "runner now fails even when the mcp-server suite passes: $out2"
fi

# --- #52: a failing test must leave diagnosable evidence --------------------
# run_one used to print tail -20 inline and then `rm -f` the log, so a failure
# that scrolled past — or any invocation that filtered stdout — lost the detail
# permanently. That is exactly how an observed 97/1 run became unreproducible.
FTMP=$(mktemp -d)
mkdir -p "$FTMP/tests"
cp "$SCRIPT_DIR/test.sh" "$FTMP/test.sh"
cat > "$FTMP/tests/test_deliberate_failure.sh" <<'INNER'
#!/usr/bin/env bash
echo "UNIQUE-MARKER-line-one"
echo "UNIQUE-MARKER-line-two"
exit 1
INNER
cat > "$FTMP/tests/test_deliberate_pass.sh" <<'INNER'
#!/usr/bin/env bash
echo "passing test output"
exit 0
INNER

fout=$(bash "$FTMP/test.sh" 2>&1); frc=$?

[[ $frc -ne 0 ]] && ok "a failing test makes the run fail" \
                 || fail "run exited 0 with a failing test"

# The failing test's name must travel WITH its output, so filtering the stream
# still identifies it.
if printf '%s' "$fout" | grep -q 'test_deliberate_failure.*UNIQUE-MARKER-line-two'; then
  ok "failure output lines carry the test name"
else
  fail "failure output does not identify its test on the same line"
fi

# The log must survive for post-hoc diagnosis, and the summary must say where.
logdir="$FTMP/.mra-test-logs"
if [[ -s "$logdir/test_deliberate_failure.log" ]]; then
  ok "failing test log is preserved"
else
  fail "failing test log was discarded"
fi
grep -q 'UNIQUE-MARKER-line-one' "$logdir/test_deliberate_failure.log" 2>/dev/null \
  && ok "preserved log holds the full output" || fail "preserved log is missing output"
case "$fout" in
  *".mra-test-logs"*) ok "summary points at the log directory" ;;
  *) fail "summary does not mention where the logs are" ;;
esac

# A passing test must not leave litter behind.
[[ ! -e "$logdir/test_deliberate_pass.log" ]] \
  && ok "passing test leaves no log" || fail "passing test left a log behind"

rm -rf "$FTMP"

# --- preserved logs must not carry credentials ------------------------------
# Persisting failure logs (#52) means anything a test prints now lands on disk.
# tests/test_review_provider.sh prints the credential environment it is
# asserting about, so a developer with GH_TOKEN exported wrote a live token
# into .mra-test-logs/. Gitignored is not the same as safe.
STMP=$(mktemp -d)
mkdir -p "$STMP/tests"
cp "$SCRIPT_DIR/test.sh" "$STMP/test.sh"
cat > "$STMP/tests/test_leaky.sh" <<'INNER'
#!/usr/bin/env bash
echo "gh=gho_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
echo "pat=github_pat_BBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
echo "openai=sk-CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC"
echo "keep-this-line"
exit 1
INNER
sout=$(bash "$STMP/test.sh" 2>&1)
slog="$STMP/.mra-test-logs/test_leaky.log"

for pat in gho_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA            github_pat_BBBBBBBBBBBBBBBBBBBBBBBBBBBBBB            sk-CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC; do
  short="${pat:0:12}…"
  if grep -q "$pat" "$slog" 2>/dev/null; then
    fail "preserved log kept a credential ($short)"
  else
    ok "preserved log redacts $short"
  fi
  case "$sout" in *"$pat"*) fail "inline output kept a credential ($short)" ;;
                  *) ok "inline output redacts $short" ;; esac
done

grep -q 'keep-this-line' "$slog" 2>/dev/null \
  && ok "redaction leaves ordinary output intact" \
  || fail "redaction destroyed non-credential output"

rm -rf "$STMP"

# --- test files run side by side, and the report does not depend on it ------
# The suite ran one file at a time on machines with 4 to 8 cores: 12 minutes
# on CI, 25 locally. MRA_TEST_JOBS sets how many files run at once.
#
# Two tests that each wait for the other prove what a timing check cannot: run
# one after the other, the first can never see the second's marker.
PTMP=$(mktemp -d)
mkdir -p "$PTMP/tests"
cp "$SCRIPT_DIR/test.sh" "$PTMP/test.sh"
for pair in "a b" "b a"; do
  read -r me other <<< "$pair"
  cat > "$PTMP/tests/test_meet_$me.sh" <<INNER
#!/usr/bin/env bash
touch "$PTMP/started-$me"
for _ in \$(seq 1 100); do
  [[ -e "$PTMP/started-$other" ]] && { echo "met $other"; exit 0; }
  sleep 0.1
done
echo "never saw $other"; exit 1
INNER
done

pout=$(MRA_TEST_JOBS=2 bash "$PTMP/test.sh" 2>&1); prc=$?
[[ $prc -eq 0 ]] && ok "MRA_TEST_JOBS=2 runs two test files at the same time" \
                 || fail "two files that wait for each other did not both pass with MRA_TEST_JOBS=2: $pout"
case "$pout" in
  *"shell tests: 2 passed, 0 failed"*) ok "tests run side by side are all counted" ;;
  *) fail "the summary lost a test that ran side by side: $pout" ;;
esac

rm -f "$PTMP"/started-*
MRA_TEST_JOBS=1 bash "$PTMP/test.sh" >/dev/null 2>&1; src1=$?
[[ $src1 -ne 0 ]] && ok "MRA_TEST_JOBS=1 runs one file at a time" \
                  || fail "MRA_TEST_JOBS=1 still ran files side by side"
rm -rf "$PTMP"

# No more files at once than asked for, and that many while files are waiting.
# Two files that end at once come first: files collected early are where a
# count of running files kept by hand goes wrong.
CTMP=$(mktemp -d)
mkdir -p "$CTMP/tests" "$CTMP/live"
cp "$SCRIPT_DIR/test.sh" "$CTMP/test.sh"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$CTMP/tests/test_0a_instant.sh"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$CTMP/tests/test_0b_instant.sh"
for n in 1 2 3 4 5 6; do
  cat > "$CTMP/tests/test_${n}_counts.sh" <<INNER
#!/usr/bin/env bash
touch "$CTMP/live/\$\$"
sleep 1
ls "$CTMP/live" | wc -l | tr -d ' ' >> "$CTMP/seen"
sleep 0.5
rm -f "$CTMP/live/\$\$"
INNER
done
cout=$(MRA_TEST_JOBS=3 bash "$CTMP/test.sh" 2>&1); crc=$?
most=$(sort -n "$CTMP/seen" 2>/dev/null | tail -1)
[[ $crc -eq 0 && "$(wc -l < "$CTMP/seen" | tr -d ' ')" == 6 ]] \
  && ok "every file ran with MRA_TEST_JOBS=3" || fail "not every file ran with MRA_TEST_JOBS=3: $cout"
[[ "$most" == 3 ]] && ok "MRA_TEST_JOBS=3 runs 3 files at once, never more" \
                   || fail "MRA_TEST_JOBS=3 ran $most files at once (each file saw: $(tr '\n' ' ' < "$CTMP/seen"))"
rm -rf "$CTMP"

# Results are reported in file order however the files finish, so two runs of
# the same tree can be compared line by line.
OTMP=$(mktemp -d)
mkdir -p "$OTMP/tests"
cp "$SCRIPT_DIR/test.sh" "$OTMP/test.sh"
printf '%s\n' '#!/usr/bin/env bash' 'sleep 1.5; echo "slow-first done"' > "$OTMP/tests/test_1_slow.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo "quick done"'                > "$OTMP/tests/test_2_quick.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo "BROKEN-MARKER"; exit 1'     > "$OTMP/tests/test_3_broken.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo "last done"'                 > "$OTMP/tests/test_4_last.sh"

oout=$(MRA_TEST_JOBS=4 bash "$OTMP/test.sh" 2>&1); orc=$?
order=$(printf '%s\n' "$oout" | grep -E '^>>> test_' | tr '\n' ' ')
if [[ "$order" == ">>> test_1_slow.sh >>> test_2_quick.sh >>> test_3_broken.sh >>> test_4_last.sh " ]]; then
  ok "results are reported in file order when files finish out of order"
else
  fail "report order follows finish order: $order"
fi
if printf '%s\n' "$oout" | awk '/^>>> test_1_slow/{on=1;next} /^>>> /{on=0} on' | grep -q 'slow-first done'; then
  ok "each file's output stays under its own heading"
else
  fail "a file's output is not under its heading: $oout"
fi
[[ $orc -ne 0 ]] && ok "a failure among files run side by side fails the run" \
                 || fail "run exited 0 with a failing file among files run side by side"
case "$oout" in
  *"shell tests: 3 passed, 1 failed"*) ok "passes and failures are counted when run side by side" ;;
  *) fail "wrong counts when run side by side: $oout" ;;
esac
printf '%s' "$oout" | grep -q 'test_3_broken.*BROKEN-MARKER' \
  && ok "a failure run side by side still carries its test name" \
  || fail "failure output lost its test name when run side by side"
[[ -s "$OTMP/.mra-test-logs/test_3_broken.log" ]] \
  && ok "a failure run side by side keeps its log" || fail "failing log discarded when run side by side"
leftover=$(find "$OTMP/.mra-test-logs" -type f ! -name 'test_3_broken.log' 2>/dev/null | wc -l | tr -d ' ')
[[ "$leftover" == 0 ]] && ok "only the failing log is left behind" \
                       || fail "the runner left $leftover other files in the log directory"

# The slowest files are named, so a suite that grows slow shows where.
case "$oout" in
  *"Slowest"*"test_1_slow.sh"*) ok "the summary names the slowest test files" ;;
  *) fail "the summary does not name the slowest files: $oout" ;;
esac

# A value that is not a count is refused before any test runs.
for bad in 0 -1 many 2.5 ''; do
  bout=$(MRA_TEST_JOBS="$bad" bash "$OTMP/test.sh" 2>&1); brc=$?
  if [[ "$bad" == '' ]]; then
    # Empty means not set: the default applies.
    case "$bout" in *"shell tests: 3 passed, 1 failed"*) ok "an empty MRA_TEST_JOBS uses the default" ;;
                    *) fail "an empty MRA_TEST_JOBS did not run the suite: $bout" ;; esac
    continue
  fi
  if [[ $brc -eq 2 ]] && [[ "$bout" == *"MRA_TEST_JOBS"* ]] && [[ "$bout" != *">>> test_"* ]]; then
    ok "MRA_TEST_JOBS='$bad' is refused before any test runs"
  else
    fail "MRA_TEST_JOBS='$bad' was not refused (rc=$brc): $bout"
  fi
done
rm -rf "$OTMP"

# A test file that is killed before it can report is a failure, not a pass and
# not a hang.
KTMP=$(mktemp -d)
mkdir -p "$KTMP/tests"
cp "$SCRIPT_DIR/test.sh" "$KTMP/test.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo "about to die"; kill -9 $$' > "$KTMP/tests/test_killed.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo fine'                        > "$KTMP/tests/test_fine.sh"
kout=$(MRA_TEST_JOBS=2 bash "$KTMP/test.sh" 2>&1); krc=$?
[[ $krc -ne 0 ]] && ok "a test file that is killed fails the run" || fail "a killed test file was reported as passing"
case "$kout" in
  *"shell tests: 1 passed, 1 failed"*) ok "a killed test file is counted as failed" ;;
  *) fail "wrong counts for a killed test file: $kout" ;;
esac
rm -rf "$KTMP"

echo "---"; echo "Passed: $pass"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
