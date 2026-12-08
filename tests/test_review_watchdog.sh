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
# A setting with leading zeros is a decimal number, never bash octal.
expect_budget 8 "an explicit 08 is 8" MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=08
expect_budget 9 "an explicit 009 is 9" MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=009
expect_budget 0 "an explicit 00 disables like 0" MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=00
expect_budget 8 "a cap of 08 is 8" MRA_REVIEW_CHANGED_LINES=10000 MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS=08
expect_budget 9 "a cap of 009 is 9" MRA_REVIEW_CHANGED_LINES=10000 MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS=009
expect_budget 2700 "a cap of 0 is refused" MRA_REVIEW_CHANGED_LINES=10000 MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS=0
expect_budget 900 "an explicit bound that is not a number" MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=8s
max_run_for() { ( unset MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS MRA_REVIEW_EXEC_VERIFY
  for kv in "$@"; do export "${kv?}"; done; _review_max_run_seconds 2>/dev/null ); }
[[ "$(max_run_for MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=08)" == 316 && "$(max_run_for MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS=009)" == 318 ]] \
  && pass "budget: the advertised limit reads 08 and 009 as the review does (2 x 8 + 300, 2 x 9 + 300)" \
  || fail "budget: advertised limit for 08 / 009: '$(max_run_for MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=08)' / '$(max_run_for MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS=009)'"
[[ -z "$(max_run_for MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=00)" ]] \
  && pass "budget: no limit is advertised for an explicit 00" || fail "budget: advertised limit for 00: '$(max_run_for MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=00)'"
( MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS=2m _review_activity_window_secs 900 2>&1 >/dev/null ) \
  | grep -q "invalid MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS='2m'" \
  && pass "budget: a setting that is not a number is named in a warning" || fail "budget: no warning for a setting that is not a number"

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

# The window is at most a quarter of the attempt's budget, so with the default
# window a banner printed at the start of a 2 s budget is not activity at its end.
run_bounded 2 ""
[[ "$(attempts)" == 2 ]] && pass "hang: a banner at the start of a short budget is a hang under the default window" \
  || fail "hang after a banner, default window: expected 2 attempts, got $(attempts)"
grep -qi "timed out" "$errlog" && ! grep -q 'ran out of time' "$errlog" \
  && pass "hang: the banner-then-silence run is reported as a timeout" || fail "banner hang: wrong report: $(tail -3 "$errlog")"

window_for() { ( unset MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS
  for kv in "${@:2}"; do export "${kv?}"; done; _review_activity_window_secs "$1" 2>/dev/null ); }
expect_window() {
  local want="$1" label="$2" got; shift 2
  got=$(window_for "$@") || got=""
  [[ "$got" == "$want" ]] && pass "activity window: $label = ${want}s" || fail "activity window: $label expected $want, got '$got'"
}
expect_window 120 "a 900s budget keeps the 120s default" 900
expect_window 25 "a 100s budget gets a quarter of it" 100
expect_window 1 "a 2s budget gets the 1s minimum" 2
expect_window 60 "a configured 60s window under a 900s budget" 900 MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS=60
expect_window 225 "a configured 500s window is still capped at a quarter of 900s" 900 MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS=500
expect_window 8 "a configured 08 is 8" 900 MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS=08
expect_window 9 "a configured 009 is 9" 900 MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS=009
expect_window 120 "a window that is not a number falls back to the default" 900 MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS=2m

# --- 6. One deadline for the whole review run (issue #104) ---
# Every provider call of a run shares MRA_REVIEW_RUN_DEADLINE (epoch seconds):
# a call gets what is left of it, and is not started with less than the floor.
run_until() {
  local deadline_in="$1" budget="$2" floor="$3" delay="${4:-0}"
  : > "$TMP/attempts"
  rc=0
  ATTEMPTS_FILE="$TMP/attempts" MRA_REVIEW_MODEL_HOME="$TMP/model-home" MRA_CODEX_BIN="$BIN/codex" \
    MRA_REVIEW_RUN_DEADLINE=$(( $(date +%s) + deadline_in )) MRA_REVIEW_RUN_LIMIT_SECONDS=2100 \
    MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS="$budget" MRA_REVIEW_RUN_MIN_CALL_SECONDS="$floor" \
    MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS=1 MRA_CLAUDE_RETRY_DELAY="$delay" MRA_REVIEW_CHANGED_LINES=2000 \
    review_call_model review codex "PROMPT" "" "$TMP/project" "$add_dirs" 6 "" >/dev/null 2>"$errlog" || rc=$?
}

cat > "$BIN/codex" <<'STUB'
#!/usr/bin/env bash
echo start >> "$ATTEMPTS_FILE"
sleep 60
STUB
chmod +x "$BIN/codex"
start=$SECONDS
run_until 3 10 1
elapsed=$((SECONDS - start))
[[ "$elapsed" -le 7 ]] && pass "deadline: a call with 3s left of the run is stopped then, not at its 10s budget (${elapsed}s)" \
  || fail "deadline: the call ran ${elapsed}s past a 3s deadline"
[[ "$(attempts)" == 1 ]] && pass "deadline: a hang that used up the run is not retried" \
  || fail "deadline: expected 1 attempt, got $(attempts)"
deadline_line=$(grep 'codex ran out of time: ' "$errlog" | tail -1 || true)
if [[ "$rc" -ne 0 && "$deadline_line" == *"2100s time limit"* && "$deadline_line" == *"2000 changed lines"* \
   && "$deadline_line" == *MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS* ]]; then
  pass "deadline: the stop names the run's time limit, the changed lines and the setting"
else
  fail "deadline: rc=$rc, message: ${deadline_line:-$(tail -3 "$errlog")}"
fi

# A hang with time left is retried, and the retry gets only what is left.
start=$SECONDS
run_until 5 2 1
elapsed=$((SECONDS - start))
[[ "$(attempts)" == 2 && "$elapsed" -le 8 ]] && pass "deadline: a hang with time left is still retried once (${elapsed}s)" \
  || fail "deadline: retry with time left: $(attempts) attempts in ${elapsed}s"

# A retry's wait is part of the run: a hang whose 30 s backoff would end past
# the deadline is not waited for, and stays the hang it was.
start=$SECONDS
run_until 6 2 1 30
elapsed=$((SECONDS - start))
[[ "$(attempts)" == 1 && "$elapsed" -le 8 ]] && pass "deadline: a retry is not waited for when its backoff would outlast the run (${elapsed}s)" \
  || fail "deadline: backoff past the deadline: $(attempts) attempt(s) in ${elapsed}s"
[[ "$rc" -ne 0 ]] && grep -qi "timed out" "$errlog" && ! grep -q 'ran out of time' "$errlog" \
  && pass "deadline: the hang that could not be retried is still reported as a hang" \
  || fail "deadline: backoff past the deadline reported: rc=$rc $(tail -3 "$errlog")"

# Default floor (30 s): with 10 s left the call is not started at all.
start=$SECONDS
run_until 10 60 ""
elapsed=$((SECONDS - start))
[[ "$(attempts)" == 0 && "$rc" -ne 0 && "$elapsed" -le 5 ]] && pass "deadline: a call with less than the floor left is not started" \
  || fail "deadline: floor: $(attempts) attempts, rc=$rc, ${elapsed}s"
grep -q 'codex ran out of time: .*not started' "$errlog" \
  && pass "deadline: a call that was not started reports out of time" || fail "deadline: no not-started report: $(tail -3 "$errlog")"

# A disabled watchdog has no bound, deadline or not.
cat > "$BIN/codex" <<'STUB'
#!/usr/bin/env bash
echo start >> "$ATTEMPTS_FILE"
echo "<codex-output>"
STUB
chmod +x "$BIN/codex"
run_until 0 0 ""
[[ "$(attempts)" == 1 && "$rc" -eq 0 ]] && pass "deadline: MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=0 disables it too" \
  || fail "deadline: disabled watchdog: $(attempts) attempts, rc=$rc"

# The floor and a retry's wait are decimal too: 08 and 009 are 8 and 9.
floor_for() { ( MRA_REVIEW_RUN_MIN_CALL_SECONDS="$1" _review_run_min_call_secs 2>/dev/null ); }
[[ "$(floor_for 08)" == 8 && "$(floor_for 009)" == 9 && "$(floor_for 0)" == 30 && "$(floor_for soon)" == 30 ]] \
  && pass "deadline: a floor of 08 or 009 is 8 or 9, and 0 or a non-number is the default" \
  || fail "deadline: floor for 08/009/0/soon: '$(floor_for 08)' '$(floor_for 009)' '$(floor_for 0)' '$(floor_for soon)'"
# 20 s left and a 15 s floor: an 8 s or 9 s wait leaves too little, a 2 s wait does not.
out_of_time_after() { ( MRA_REVIEW_RUN_DEADLINE=$(( $(date +%s) + 20 )) MRA_REVIEW_RUN_MIN_CALL_SECONDS=15
  _review_run_out_of_time "$1" 2>/dev/null ); }
out_of_time_after 08 && out_of_time_after 009 && ! out_of_time_after 02 \
  && pass "deadline: a retry wait of 08 or 009 is counted as 8 or 9 seconds" \
  || fail "deadline: a retry wait with leading zeros is not counted in decimal"
# A wait too long to count is longer than any run: no retry, and no sleep past the deadline.
out_of_time_after 1000000000 && ! out_of_time_after 0.5 \
  && pass "deadline: a retry wait of ten digits leaves no time; a fraction is no wait" \
  || fail "deadline: a ten-digit retry wait was read as no wait"

# Where a run's deadline comes from: now + this review's budget for each of the
# two model calls a standard review makes (three with exec-verify) + 300 s.
deadline_from() { ( unset MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS MRA_REVIEW_PROVIDER_TIMEOUT_MAX_SECONDS \
    MRA_REVIEW_CHANGED_LINES MRA_REVIEW_RUN_DEADLINE MRA_REVIEW_RUN_LIMIT_SECONDS MRA_REVIEW_EXEC_VERIFY
  for kv in "$@"; do export "${kv?}"; done
  _review_run_deadline_begin 2>/dev/null
  printf '%s %s' "${MRA_REVIEW_RUN_DEADLINE:-none}" "${MRA_REVIEW_RUN_LIMIT_SECONDS:-none}" ); }
expect_deadline() {
  local want="$1" label="$2" now got got_deadline got_limit; shift 2
  now=$(date +%s)
  got=$(deadline_from "$@")
  read -r got_deadline got_limit <<<"$got"
  if [[ "$got_limit" == "$want" && "$got_deadline" =~ ^[0-9]+$ ]] \
     && (( got_deadline - now >= want && got_deadline - now <= want + 3 )); then
    pass "deadline: $label = now + ${want}s"
  else
    fail "deadline: $label expected now+$want, got '$got' at $now"
  fi
}
expect_deadline 2100 "a small review (2 x 900 + 300)"
expect_deadline 3900 "a 2000-line review (2 x 1800 + 300)" MRA_REVIEW_CHANGED_LINES=2000
expect_deadline 5700 "a capped review (2 x 2700 + 300)" MRA_REVIEW_CHANGED_LINES=10000
expect_deadline 1500 "an explicit 600s budget (2 x 600 + 300)" MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=600
expect_deadline 3000 "a small review with exec-verify (3 x 900 + 300)" MRA_REVIEW_EXEC_VERIFY=1
[[ "$(deadline_from MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=0)" == "none none" ]] \
  && pass "deadline: a disabled watchdog sets none" || fail "deadline: disabled watchdog gave '$(deadline_from MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=0)'"
[[ "$(deadline_from MRA_REVIEW_RUN_DEADLINE=1234567890 MRA_REVIEW_RUN_LIMIT_SECONDS=77)" == "1234567890 77" ]] \
  && pass "deadline: a run inside another keeps the outer deadline" || fail "deadline: nested run reset it: $(deadline_from MRA_REVIEW_RUN_DEADLINE=1234567890 MRA_REVIEW_RUN_LIMIT_SECONDS=77)"

# --- 7. The run deadline belongs to `mra integration review` only (issue #104) ---
# Any other review keeps what it has on main: each provider call gets its own
# budget, so three calls that each fit theirs complete however long they take
# together. The allowance is zeroed so that a deadline, if one were set, would
# be twice the 6 s budget and end the third call of either sequence below.
mkdir -p "$TMP/ws/project"
git -C "$TMP/ws/project" init -q
git -C "$TMP/ws/project" config user.email test@example.com
git -C "$TMP/ws/project" config user.name Test
printf 'base\n' > "$TMP/ws/project/app.txt"
git -C "$TMP/ws/project" add . && git -C "$TMP/ws/project" commit -qm base
ws_base=$(git -C "$TMP/ws/project" rev-parse HEAD)
printf 'head\n' >> "$TMP/ws/project/app.txt"
git -C "$TMP/ws/project" commit -qam head
ws_head=$(git -C "$TMP/ws/project" rev-parse HEAD)
printf '{"review":{"providerMode":"codex","allowUserOverride":true}}\n' > "$TMP/ws-config.json"

# plain_review <name> <strategy> [VAR=value...]: review_project as `mra review`
# runs it, in this process. Leaves the review JSON in $TMP/out-<name> and the
# caller's view of MRA_REVIEW_CHANGED_LINES afterwards in $TMP/lines-<name>.
plain_review() {
  local name="$1" strategy="$2"; shift 2
  : > "$TMP/calls-$name"; : > "$TMP/done-$name"
  (
    set +e
    export MRA_REVIEW_SENTINEL_TOKEN="MRA-REVIEW-COMPLETE"
    export MRA_DIR="$SCRIPT_DIR"
    eval "$(sed -n '/^MRA_LIBS=(/,/^)/p' "$SCRIPT_DIR/bin/mra.sh")"
    for lib in "${MRA_LIBS[@]}"; do
      # shellcheck source=/dev/null
      source "$SCRIPT_DIR/lib/$lib.sh"
    done
    _MRA_REVIEW_RUN_PREP_ALLOWANCE_SECONDS=0
    unset MRA_REVIEW_RUN_DEADLINE MRA_REVIEW_RUN_LIMIT_SECONDS MRA_REVIEW_CHANGED_LINES \
      MRA_CODEX_MAX_RETRIES MRA_CLAUDE_MAX_RETRIES MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS
    export MRA_CONFIG="$TMP/ws-config.json" MRA_WORKSPACE="$TMP/ws" MRA_CODEX_BIN="$BIN/codex-seq" \
      MRA_REVIEW_MODEL_HOME="$TMP/model-home" MRA_REVIEW_OUTPUT_MODE=inline MRA_REVIEW_POST_MODE=none \
      MRA_REVIEW_EMIT_JSON=1 MRA_CLAUDE_RETRY_DELAY=0 MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=6 \
      MRA_REVIEW_RUN_MIN_CALL_SECONDS=1 SEQ_CALLS="$TMP/calls-$name" SEQ_DONE="$TMP/done-$name"
    for kv in "$@"; do export "${kv?}"; done
    review_project "$TMP/ws" project --provider codex --strategy "$strategy" --range "$ws_base...$ws_head" \
      > "$TMP/out-$name" 2>"$TMP/err-$name"
    printf '%s' "${MRA_REVIEW_CHANGED_LINES-unset}" > "$TMP/lines-$name"
  )
}
count() { wc -l < "$1" 2>/dev/null | tr -d '[:space:]'; }

# Main pass, refutation and exec-verify, 4.5 s each: 13.5 s of model calls.
cat > "$BIN/codex-seq" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${MRA_REVIEW_RUN_DEADLINE:-none}" >> "$SEQ_CALLS"
n=$(wc -l < "$SEQ_CALLS" | tr -d '[:space:]')
sleep 4.5
case "$n" in
  1) cat <<'OUT'
{"status":"CHANGES_REQUESTED","summary":"one blocker","comments":[{"path":"app.txt","line":2,"severity":"HIGH","body":"head is wrong"}]}
===MRA-REVIEW-COMPLETE: CHANGES_REQUESTED===
OUT
     ;;
  2) echo '{"comments":[{"path":"app.txt","line":2}]}' ;;
  *) echo '[]' ;;
esac
echo done >> "$SEQ_DONE"
STUB
chmod +x "$BIN/codex-seq"
plain_review standard standard MRA_REVIEW_EXEC_VERIFY=1
[[ "$(count "$TMP/done-standard")" == 3 ]] \
  && pass "plain review: main pass, refutation and exec-verify each run to the end of their own budget" \
  || fail "plain review: $(count "$TMP/done-standard") of 3 calls finished: $(tail -3 "$TMP/err-standard")"
[[ "$(sort -u "$TMP/calls-standard")" == none ]] && pass "plain review: no provider call is given a run deadline" \
  || fail "plain review: calls saw deadline(s) $(sort -u "$TMP/calls-standard" | tr '\n' ' ')"
[[ "$(jq -c '[.outcome,(.comments|length)]' "$TMP/out-standard" 2>/dev/null)" == '["complete",1]' ]] \
  && pass "plain review: the three-call review is complete" || fail "plain review: result $(head -c 300 "$TMP/out-standard")"
[[ "$(cat "$TMP/lines-standard")" == unset ]] \
  && pass "plain review: its changed-line count does not outlive the review" \
  || fail "plain review: MRA_REVIEW_CHANGED_LINES is '$(cat "$TMP/lines-standard")' after the review"

# Debate: the first call hangs for its whole budget, its retry and the
# verification pass take 4.5 s each: 15 s in all.
cat > "$BIN/codex-seq" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${MRA_REVIEW_RUN_DEADLINE:-none}" >> "$SEQ_CALLS"
n=$(wc -l < "$SEQ_CALLS" | tr -d '[:space:]')
[[ "$n" != 1 ]] || sleep 60
sleep 4.5
cat <<'OUT'
{"status":"APPROVED","summary":"clean","comments":[]}
===MRA-REVIEW-COMPLETE: APPROVED===
OUT
echo done >> "$SEQ_DONE"
STUB
plain_review debate debate
[[ "$(count "$TMP/calls-debate")" == 3 && "$(count "$TMP/done-debate")" == 2 ]] \
  && pass "plain review: a debate whose first call hung still gets its retry and its verification pass" \
  || fail "plain review: debate started $(count "$TMP/calls-debate"), finished $(count "$TMP/done-debate"): $(tail -3 "$TMP/err-debate")"
[[ "$(jq -r '.outcome' "$TMP/out-debate" 2>/dev/null)" == complete ]] \
  && pass "plain review: the debate is complete" || fail "plain review: debate result $(head -c 300 "$TMP/out-debate")"

rm -rf "$TMP"
if [[ $errors -eq 0 ]]; then
  echo "PASS: review watchdog tests passed"
else
  echo "FAIL: $errors review watchdog test(s) failed"
  exit 1
fi
