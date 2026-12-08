#!/usr/bin/env bash
# Provider watchdog (issue #18): a codex child that hangs (or waits on stdin
# that never closes) must never block mra forever — the invocation is bounded
# by MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS (default 900, 0 disables) and codex
# gets /dev/null stdin so it cannot wait for input mra never sends.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d)
export MRA_CONFIG="$TMP/config.json"
echo '{"configVersion":2}' > "$MRA_CONFIG"

source "$SCRIPT_DIR/lib/colors.sh"
source "$SCRIPT_DIR/lib/review-verdict.sh"
source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/args.sh"
source "$SCRIPT_DIR/lib/claude-invoke.sh"
source "$SCRIPT_DIR/lib/review-provider.sh"
source "$SCRIPT_DIR/lib/review.sh"
source "$SCRIPT_DIR/lib/review-post.sh"
source "$SCRIPT_DIR/lib/review-pr-discussion.sh"
source "$SCRIPT_DIR/lib/review-strategy.sh"
source "$SCRIPT_DIR/lib/review-json.sh"

errors=0
pass(){ echo "PASS: $1"; }
fail(){ echo "FAIL: $1"; errors=$((errors+1)); }

BIN="$TMP/bin"; mkdir -p "$BIN" "$TMP/project" "$TMP/dep"
git -C "$TMP/project" init -q
git -C "$TMP/project" config user.email test@example.com
git -C "$TMP/project" config user.name Test
printf 'source\n' > "$TMP/project/app.txt"
git -C "$TMP/project" add .
git -C "$TMP/project" commit -qm init

mkdir -p "$TMP/home/.codex"
printf '{"auth_mode":"api_key","OPENAI_API_KEY":"test-only-key"}\n' > "$TMP/home/.codex/auth.json"
export HOME="$TMP/home"
export MRA_REVIEW_ALLOW_UNSANDBOXED_CODEX=1
add_dirs=$(build_add_dir_string "$TMP/dep")

# --- 1. Hung codex child is killed by the watchdog and reported ---
cat > "$BIN/codex" <<'STUB'
#!/usr/bin/env bash
sleep 60
echo "<codex-output>"
STUB
chmod +x "$BIN/codex"
errlog="$TMP/errlog"
start=$SECONDS
rc=0
out=$(MRA_REVIEW_MODEL_HOME="$TMP/model-home" MRA_CODEX_BIN="$BIN/codex" \
  MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=2 \
  review_call_model review codex "PROMPT" "" "$TMP/project" "$add_dirs" 6 "" 2>"$errlog") || rc=$?
elapsed=$((SECONDS - start))
if [[ "$elapsed" -lt 30 ]]; then
  pass "watchdog: hung codex bounded in ${elapsed}s"
else
  fail "watchdog: hung codex blocked ${elapsed}s (unbounded wait)"
fi
[[ "$rc" -ne 0 ]] && pass "watchdog: timeout surfaces as non-zero rc ($rc)" || fail "watchdog: timeout returned rc=0"
if grep -qi "timed out" "$errlog"; then
  pass "watchdog: timeout is reported explicitly"
else
  fail "watchdog: no timeout message in stderr: $(tail -3 "$errlog" 2>/dev/null)"
fi

# --- 2. Codex must not inherit a caller stdin that never closes ---
cat > "$BIN/codex" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
echo "<codex-output>"
STUB
chmod +x "$BIN/codex"
start=$SECONDS
rc=0
out=$(MRA_REVIEW_MODEL_HOME="$TMP/model-home" MRA_CODEX_BIN="$BIN/codex" \
  MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=60 \
  review_call_model review codex "PROMPT" "" "$TMP/project" "$add_dirs" 6 "" < <(sleep 8)) || rc=$?
elapsed=$((SECONDS - start))
if [[ "$elapsed" -lt 5 ]]; then
  pass "stdin: codex gets immediate EOF instead of the caller's open pipe (${elapsed}s)"
else
  fail "stdin: codex blocked ${elapsed}s waiting for caller stdin EOF"
fi
[[ "$out" == "<codex-output>" ]] && pass "stdin: codex output returned" || fail "stdin: output wrong: $out"

# --- 3. Watchdog explicitly disabled (=0) still returns output normally ---
start=$SECONDS
out=$(MRA_REVIEW_MODEL_HOME="$TMP/model-home" MRA_CODEX_BIN="$BIN/codex" \
  MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=0 \
  review_call_model review codex "PROMPT" "" "$TMP/project" "$add_dirs" 6 "")
[[ "$out" == "<codex-output>" ]] && pass "disabled: MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=0 runs unwrapped" || fail "disabled: output wrong: $out"

# --- 4. Time budget (issue #104): scales with the diff when no explicit bound ---
budget() { ( unset MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS MRA_REVIEW_CHANGED_LINES
  for kv in "$@"; do export "${kv?}"; done; _review_codex_watchdog_secs 2>/dev/null ); }
expect_budget() {
  local want="$1" label="$2" got; shift 2
  got=$(budget "$@")
  [[ "$got" == "$want" ]] && pass "budget: $label = ${want}s" || fail "budget: $label expected $want, got '$got'"
}
expect_budget 900 "no changed-line count"
expect_budget 900 "a small diff (120 lines)" MRA_REVIEW_CHANGED_LINES=120
expect_budget 900 "a diff at the 500-line threshold" MRA_REVIEW_CHANGED_LINES=500
expect_budget 1800 "a 2000-line diff" MRA_REVIEW_CHANGED_LINES=2000
expect_budget 2700 "a 10000-line diff is capped" MRA_REVIEW_CHANGED_LINES=10000
expect_budget 1000 "the cap is MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS" MRA_REVIEW_CHANGED_LINES=10000 MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS=1000
expect_budget 1234 "an explicit bound wins over scaling" MRA_REVIEW_CHANGED_LINES=10000 MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=1234
expect_budget 0 "an explicit 0 still disables" MRA_REVIEW_CHANGED_LINES=10000 MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=0
expect_budget 900 "a changed-line count that is not a number" MRA_REVIEW_CHANGED_LINES=many

# The stub from section 2 answers at once; a scaled budget is logged once.
(
  unset MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS
  MRA_REVIEW_MODEL_HOME="$TMP/model-home" MRA_CODEX_BIN="$BIN/codex" MRA_REVIEW_CHANGED_LINES=2000 \
    review_call_model review codex "PROMPT" "" "$TMP/project" "$add_dirs" 6 "" >/dev/null 2>"$errlog"
) || true
if [[ "$(grep -c '1800s.*2000 changed lines.*scaled' "$errlog")" == 1 ]]; then
  pass "budget: a scaled budget is logged once with its changed-line count"
else
  fail "budget: no single scaled-budget line: $(tail -3 "$errlog")"
fi

# --- 5. Out of time is not a hang (issue #104) ---
# Each stub appends one line per start, so the file counts attempts.
attempts() { wc -l < "$TMP/attempts" 2>/dev/null | tr -d '[:space:]'; }
run_bounded() {
  local secs="$1" window="$2"
  : > "$TMP/attempts"
  rc=0
  ATTEMPTS_FILE="$TMP/attempts" MRA_REVIEW_MODEL_HOME="$TMP/model-home" MRA_CODEX_BIN="$BIN/codex" \
    MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS="$secs" MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS="$window" \
    MRA_CLAUDE_RETRY_DELAY=0 MRA_REVIEW_CHANGED_LINES=2000 \
    review_call_model review codex "PROMPT" "" "$TMP/project" "$add_dirs" 6 "" >/dev/null 2>"$errlog" || rc=$?
}

cat > "$BIN/codex" <<'STUB'
#!/usr/bin/env bash
echo start >> "$ATTEMPTS_FILE"
while :; do echo "exec: reading another file" >&2; sleep 0.2; done
STUB
chmod +x "$BIN/codex"
run_bounded 2 1
[[ "$(attempts)" == 1 ]] && pass "out of time: a provider still working at the bound is not retried" \
  || fail "out of time: expected 1 attempt, got $(attempts)"
[[ "$rc" -ne 0 ]] && pass "out of time: surfaces as non-zero rc ($rc)" || fail "out of time: returned rc=0"
out_of_time_line=$(grep 'ran out of time' "$errlog" | tail -1 || true)
if [[ "$out_of_time_line" == *"2s"* && "$out_of_time_line" == *"2000 changed lines"* \
   && "$out_of_time_line" == *MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS* \
   && "$out_of_time_line" == *MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS* ]]; then
  pass "out of time: names the budget, the changed lines and both settings"
else
  fail "out of time: message incomplete: ${out_of_time_line:-$(tail -3 "$errlog")}"
fi

cat > "$BIN/codex" <<'STUB'
#!/usr/bin/env bash
echo start >> "$ATTEMPTS_FILE"
sleep 60
STUB
chmod +x "$BIN/codex"
run_bounded 2 1
[[ "$(attempts)" == 2 ]] && pass "hang: a silent provider is retried once, not twice" \
  || fail "hang: expected 2 attempts, got $(attempts)"
grep -qi "timed out" "$errlog" && ! grep -q 'ran out of time' "$errlog" \
  && pass "hang: reported as a timeout, not as out of time" || fail "hang: wrong report: $(tail -3 "$errlog")"

cat > "$BIN/codex" <<'STUB'
#!/usr/bin/env bash
echo start >> "$ATTEMPTS_FILE"
echo "banner printed before the hang" >&2
sleep 60
STUB
chmod +x "$BIN/codex"
run_bounded 4 1
[[ "$(attempts)" == 2 ]] && pass "hang: output that stopped before the activity window is still a hang" \
  || fail "hang after early output: expected 2 attempts, got $(attempts)"

rm -rf "$TMP"
if [[ $errors -eq 0 ]]; then
  echo "PASS: review watchdog tests passed"
else
  echo "FAIL: $errors review watchdog test(s) failed"
  exit 1
fi
