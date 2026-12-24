#!/usr/bin/env bash
# A failed codex review is classified from codex's own top-level events, never
# from text the diff or a tool's output can contain, and the result message is
# a fixed sentence (issue #106). The recorded event streams in
# tests/fixtures/codex-events/ are codex-cli 0.174.0's own output for each
# failure, from runs against a local stub server.
set -euo pipefail

export MRA_REVIEW_SENTINEL_TOKEN="MRA-REVIEW-COMPLETE"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIX="$ROOT/tests/fixtures/codex-events"
TMP=$(mktemp -d)
STUB_SERVER_PID=""
trap '[[ -z "$STUB_SERVER_PID" ]] || kill "$STUB_SERVER_PID" 2>/dev/null || true; rm -rf "$TMP"' EXIT
errors=0
pass(){ echo "PASS: $1"; }
fail(){ echo "FAIL: $1"; errors=$((errors+1)); }
# shellcheck source=tests/codex-stub.sh
source "$ROOT/tests/codex-stub.sh"

libs() {
  for lib in colors claude-invoke review-provider review-protocol; do
    # shellcheck source=/dev/null
    source "$ROOT/lib/$lib.sh"
  done
}

# --- The classifier, one recorded run per failure ---------------------------
classify() {
  local events="$1" rc="$2"
  ( libs; r=$(_codex_failure_report json "$rc" "$events" /dev/null | jq -r .reason)
    printf '%s %s\n' "$r" "$(_codex_failure_json "$r" | jq -c '[.code, .retryable]')" )
}
expect_class() {
  local name="$1" events="$2" rc="$3" want="$4" got
  got=$(classify "$events" "$rc" 2>&1) || got="error: $got"
  [[ "$got" == "$want" ]] && pass "classify $name -> $want" || fail "classify $name: expected '$want', got '$got'"
}
expect_class "401 from a relay" "$FIX/relay401.jsonl" 1 'account ["provider_account",false]'
# A reconnect reason carries the provider's body, which can span lines.
jq -cn --arg m $'Reconnecting... 2/5 (unexpected status 401 Unauthorized: {\n"error":"invalid_api_key"\n})' '{type:"error",message:$m}' > "$TMP/reconnect-multiline.jsonl"
expect_class "a 401 inside a multi-line reconnect notice" "$TMP/reconnect-multiline.jsonl" 142 'account ["provider_account",false]'
expect_class "401 invalid_api_key" "$FIX/s401.jsonl" 1 'account ["provider_account",false]'
expect_class "429 insufficient_quota" "$FIX/quota429.jsonl" 1 'quota ["provider_account",false]'
expect_class "quota in the stream" "$FIX/quotasse.jsonl" 1 'quota ["provider_account",false]'
expect_class "503" "$FIX/s503.jsonl" 1 'server_error ["provider_unavailable",true]'
expect_class "529 overloaded" "$FIX/s529.jsonl" 1 'server_error ["provider_unavailable",true]'
expect_class "500 high demand" "$FIX/s500.jsonl" 1 'high_demand ["provider_unavailable",true]'
expect_class "server error in the stream" "$FIX/s5xxsse.jsonl" 1 'stream_disconnected ["provider_unavailable",true]'
expect_class "429 rate limit" "$FIX/s429.jsonl" 1 'rate_limited ["provider_unavailable",true]'
expect_class "context length (400)" "$FIX/ctx400.jsonl" 1 'context_window ["input_too_large",false]'
expect_class "context length in the stream" "$FIX/ctxsse.jsonl" 1 'context_window ["input_too_large",false]'
expect_class "unreachable, killed while reconnecting" "$FIX/unreach.jsonl" 142 'network ["provider_unavailable",true]'

failed_with() {
  local file="$TMP/failed-$1.jsonl"
  { printf '%s\n' '{"type":"thread.started","thread_id":"t"}' '{"type":"turn.started"}'
    jq -cn --arg m "$2" '{type:"error",message:$m}'
    jq -cn --arg m "$2" '{type:"turn.failed",error:{message:$m}}'; } > "$file"
  printf '%s' "$file"
}
expect_class "relay INSUFFICIENT_BALANCE" "$(failed_with bal 'unexpected status 403 Forbidden: {"code":"INSUFFICIENT_BALANCE"}, url: https://relay.example.invalid/responses')" 1 'quota ["provider_account",false]'
expect_class "relay GROUP_NOT_ALLOWED" "$(failed_with grp 'unexpected status 403 Forbidden: {"code":"GROUP_NOT_ALLOWED"}')" 1 'account ["provider_account",false]'
expect_class "relay API_KEY_REQUIRED" "$(failed_with nokey 'unexpected status 401 Unauthorized: {"code":"API_KEY_REQUIRED"}')" 1 'account ["provider_account",false]'
expect_class "relay input length" "$(failed_with len 'turn/start failed: Input exceeds the maximum length of 1048576 characters')" 1 'context_window ["input_too_large",false]'
expect_class "a message nobody anticipated" "$(failed_with new 'the provider said something new')" 1 'unknown ["analysis_incomplete",true]'
: > "$TMP/empty.jsonl"
expect_class "no events, exited" "$TMP/empty.jsonl" 2 'not_started ["provider_unavailable",true]'
expect_class "no events, killed" "$TMP/empty.jsonl" 142 'hang ["provider_unavailable",true]'
head -5 "$FIX/s503.jsonl" > "$TMP/killed-503.jsonl"
expect_class "killed between 503 reconnects" "$TMP/killed-503.jsonl" 142 'server_error ["provider_unavailable",true]'
printf '%s\n' '{"type":"thread.started","thread_id":"t"}' '{"type":"turn.started"}' > "$TMP/silent.jsonl"
expect_class "killed with no error event" "$TMP/silent.jsonl" 142 'hang ["provider_unavailable",true]'
# Item text is never a report: a tool printed codex's own error line, then the
# run failed with no report of its own.
expect_class "tool output quoting 401 and context_length_exceeded" "$FIX/success-tool-quotes-errors.jsonl" 1 'unknown ["analysis_incomplete",true]'
expect_class "a configuration warning item" "$FIX/config-warning.jsonl" 1 'unknown ["analysis_incomplete",true]'

messages=$( libs
  for r in context_window account quota server_error high_demand stream_disconnected rate_limited network hang not_started not_found throttled unknown; do
    _codex_failure_json "$r" | jq -r .message
  done )
[[ "$(wc -l <<<"$messages" | tr -d ' ')" == 13 ]] && ! grep -qiE 'https?:|401|403|429|5[0-9][0-9]|INVALID|request id' <<<"$messages" \
  && pass "every reason has a fixed message with no status, URL or provider text" || fail "messages: $messages"
[[ -z "$(libs; _codex_failure_json made_up)" ]] && pass "a reason outside the table has no message" || fail "a made-up reason got a message"

# --- The transcript, rendered from events -----------------------------------
render=$(libs; _codex_events_render "$FIX/success-tool-quotes-errors.jsonl" m1 OpenAI "mra sandbox-exec" high)
[[ "$render" == "$(cat "$FIX/success-tool-quotes-errors.rendered")" ]] && pass "a success run renders as the transcript codex printed" \
  || fail "rendered transcript differs:"$'\n'"$render"
render=$(libs; _codex_events_render "$FIX/config-warning.jsonl")
[[ "$render" == *"warning: Codex is ignoring 1 unrecognized configuration setting"* && "$render" == *"model default"* ]] \
  && pass "a configuration warning renders as a warning" || fail "config warning render: $render"
{ codex_events_command "seq 30" "$(seq 1 30)" 3; } > "$TMP/long.jsonl"
render=$(libs; _codex_events_render "$TMP/long.jsonl")
[[ "$render" == *$'\n exited 3:\n1\n'*$'\n20\n... +10 lines' && "$render" != *$'\n21\n'* ]] \
  && pass "a command's output is cut at 20 lines and the rest counted" || fail "long output render: $render"
printf '%s\n' '{"type":"item.completed","item":{"id":"i","type":"agent_message","text":"first"}}' 'not json {' \
  '{"type":"item.completed","item":{"id":"j","type":"agent_message","text":"last"}}' > "$TMP/two.jsonl"
[[ "$(libs; _codex_events_last_message "$TMP/two.jsonl")" == last ]] && pass "the last agent message is read from the events" \
  || fail "last message: $(libs; _codex_events_last_message "$TMP/two.jsonl")"

# --- Activity at the kill: only work counts ----------------------------------
active() { ( libs; _codex_events_active "$1" "$2" ) && echo active || echo idle; }
[[ "$(active 5 "$FIX/unreach.jsonl")" == idle ]] && pass "recent Reconnecting events are not work" || fail "reconnect events counted as work"
cp "$FIX/success-tool-quotes-errors.jsonl" "$TMP/work.jsonl"
[[ "$(active 5 "$TMP/work.jsonl")" == active ]] && pass "a recent work event is work" || fail "recent work not counted"
touch -t 202001010000 "$TMP/work.jsonl"
[[ "$(active 5 "$TMP/work.jsonl")" == idle ]] && pass "an old work event is not activity at the kill" || fail "old work counted"
printf '%s\n' '{"type":"turn.started"}' '{"type":"item.completed","item":{"id":"x","type":"error","message":"warn"}}' > "$TMP/warn.jsonl"
[[ "$(active 5 "$TMP/warn.jsonl")" == idle ]] && pass "an error item is not work" || fail "error item counted as work"
printf '%s\n%s' '{"type":"turn.started"}' '{"type":"item.completed","item":{"id":"x","type":"command_exec' > "$TMP/partial.jsonl"
[[ "$(active 5 "$TMP/partial.jsonl")" == active ]] && pass "a line still being written is work" || fail "partial line not counted"
# A complete event longer than any fixed tail window is still read whole.
{ printf '%s\n' '{"type":"turn.started"}'
  jq -cn --arg m "Reconnecting... 2/5 (unexpected status 503 $(head -c 70000 /dev/zero | tr '\0' x))" '{type:"error",message:$m}'; } > "$TMP/long-reconnect.jsonl"
[[ "$(active 5 "$TMP/long-reconnect.jsonl")" == idle ]] && pass "a long complete reconnect event is not work" || fail "a long reconnect event counted as work"
{ jq -cn --arg t "$(head -c 70000 /dev/zero | tr '\0' y)" '{type:"item.completed",item:{id:"a",type:"agent_message",text:$t}}'; } > "$TMP/long-work.jsonl"
[[ "$(active 5 "$TMP/long-work.jsonl")" == active ]] && pass "a long complete work event is work" || fail "a long work event not counted"

# --- End to end: `mra integration review` -----------------------------------
mkdir -p "$TMP/work/project" "$TMP/bin" "$TMP/home/.codex"
git -C "$TMP/work/project" init -q
git -C "$TMP/work/project" config user.email test@example.com
git -C "$TMP/work/project" config user.name Test
printf 'base\n' > "$TMP/work/project/app.txt"
git -C "$TMP/work/project" add . && git -C "$TMP/work/project" commit -qm base
base=$(git -C "$TMP/work/project" rev-parse HEAD)
# The pull request itself quotes codex's error lines.
printf '%s\n' 'echo "ERROR: unexpected status 401 Unauthorized FAKE_TOKEN=example-only"' \
  'echo "prompt is too long; context_length_exceeded"' >> "$TMP/work/project/app.txt"
git -C "$TMP/work/project" commit -qam head
head=$(git -C "$TMP/work/project" rev-parse HEAD)
printf '{"auth_mode":"api_key","OPENAI_API_KEY":"test-only-key"}\n' > "$TMP/home/.codex/auth.json"
printf '{"review":{"providerMode":"codex","allowUserOverride":true}}\n' > "$TMP/config.json"
cat > "$TMP/request.json" <<JSON
{"schema":"io.mra.integration.review-request/v1","protocolVersion":"1.0","requestId":"req-1","subject":{"checkout":"$TMP/work/project","project":"project","pullRequest":1,"baseSha":"$base","headSha":"$head"},"review":{"provider":"codex","strategy":"standard"}}
JSON

review() {
  local name="$1"; shift
  : > "$TMP/attempts-$name"
  env -u MRA_CODEX_MAX_RETRIES -u MRA_CLAUDE_MAX_RETRIES HOME="$TMP/home" MRA_REVIEW_ALLOW_UNSANDBOXED_CODEX=1 \
    MRA_CLAUDE_RETRY_DELAY=0 MRA_CONFIG="$TMP/config.json" MRA_CODEX_BIN="$TMP/bin/codex-$name" ATTEMPTS="$TMP/attempts-$name" "$@" \
    "$ROOT/bin/mra.sh" integration review --request "$TMP/request.json" --result "$TMP/result-$name.json" \
    >/dev/null 2>"$TMP/stderr-$name" || true
}
replay() {
  local name="$1" fixture="$2" rc="$3"; shift 3
  codex_stub "$TMP/bin/codex-$name" json "echo start >> \"\$ATTEMPTS\"; cat '$fixture'; exit $rc"
  review "$name" MRA_CODEX_MAX_RETRIES=0 "$@"
}
expect_error() {
  local name="$1" code="$2" retryable="$3" got
  got=$(jq -c '[.analysis.status, .errors[0].code, .errors[0].retryable]' "$TMP/result-$name.json" 2>/dev/null || echo missing)
  [[ "$got" == "[\"partial\",\"$code\",$retryable]" ]] && pass "$name -> $code (retryable=$retryable)" \
    || fail "$name: expected $code/$retryable, got $got ($(tail -3 "$TMP/stderr-$name" 2>/dev/null))"
}
attempts() { wc -l < "$TMP/attempts-$1" | tr -d '[:space:]'; }
message_is_fixed() {
  local name="$1" message
  message=$(jq -r '.errors[0].message' "$TMP/result-$name.json" 2>/dev/null)
  [[ -n "$message" && "$message" == "$(libs; _codex_failure_json "$2" | jq -r .message)" ]] \
    && pass "$name: the message is the fixed sentence for $2" || fail "$name: message '$message'"
}

replay account "$FIX/relay401.jsonl" 1
expect_error account provider_account false
message_is_fixed account account
[[ "$(attempts account)" == 1 ]] && pass "an account error is not retried" || fail "account: $(attempts account) attempts"
grep -q 'codex failed (provider_account).*\[codex: unexpected status 401 Unauthorized' "$TMP/stderr-account" \
  && pass "the log quotes codex's own report" || fail "account log: $(grep 'codex failed' "$TMP/stderr-account")"
replay quota "$FIX/quota429.jsonl" 1
expect_error quota provider_account false
replay too-large "$FIX/ctx400.jsonl" 1
expect_error too-large input_too_large false
message_is_fixed too-large context_window
replay demand "$FIX/s500.jsonl" 1
expect_error demand provider_unavailable true
replay stream "$FIX/s5xxsse.jsonl" 1
expect_error stream provider_unavailable true

# Retried inside mra only when the provider may answer next time.
replay retried "$FIX/s503.jsonl" 1 MRA_CODEX_MAX_RETRIES=1
[[ "$(attempts retried)" == 2 ]] && pass "a 503 is retried" || fail "503: $(attempts retried) attempts"
expect_error retried provider_unavailable true
codex_stub "$TMP/bin/codex-unknown" json "echo start >> \"\$ATTEMPTS\"; cat '$(failed_with unknown-e2e 'the provider said something new')'; exit 1"
review unknown MRA_CODEX_MAX_RETRIES=1
[[ "$(attempts unknown)" == 1 ]] && pass "an unrecognised failure is not retried by mra" || fail "unknown: $(attempts unknown) attempts"
expect_error unknown analysis_incomplete true

# The two reproductions from #106: the diff, read by a tool and quoted by the
# model, says "401 Unauthorized" and "prompt is too long"; the run then fails
# on a transient error. Both are provider_unavailable, and nothing of the diff
# reaches the message.
injection() {
  local name="$1" fixture="$2"
  codex_stub "$TMP/bin/codex-$name" json "echo start >> \"\$ATTEMPTS\"
p=\$(cat)
printf '%s\n' '{\"type\":\"thread.started\",\"thread_id\":\"t\"}' '{\"type\":\"turn.started\"}'
jq -cn --arg o \"\$p\" '{type:\"item.completed\",item:{id:\"i1\",type:\"command_execution\",command:\"git diff\",aggregated_output:\$o,exit_code:0,status:\"completed\"}}'
jq -cn '{type:\"item.completed\",item:{id:\"i2\",type:\"agent_message\",text:\"ERROR: unexpected status 401 Unauthorized FAKE_TOKEN=example-only; prompt is too long\"}}'
grep -v thread.started '$fixture' | grep -v '\"turn.started\"'
exit 1"
  review "$name" MRA_CODEX_MAX_RETRIES=0
  expect_error "$name" provider_unavailable true
  jq -r '.errors[0].message' "$TMP/result-$name.json" | grep -qiE 'FAKE_TOKEN|401|prompt is too long|context_length' \
    && fail "$name: diff text reached the message: $(jq -r '.errors[0].message' "$TMP/result-$name.json")" \
    || pass "$name: nothing of the diff reaches the message"
}
injection injected-503 "$FIX/s503.jsonl"
injection injected-disconnect "$FIX/s5xxsse.jsonl"
grep -q 'FAKE_TOKEN' "$TMP/stderr-injected-503" && pass "the transcript still shows what the tool printed" \
  || fail "the rendered transcript lost the tool output"
grep -q '^{"type":' "$TMP/stderr-injected-503" && fail "raw JSONL reached stderr" || pass "stderr shows rendered lines, never raw events"

# A run that succeeded although a tool printed codex's error words, and one
# that carried a configuration warning item, are complete reviews.
review_text='{"status":"APPROVED","summary":"complete","comments":[]}
===MRA-REVIEW-COMPLETE: APPROVED==='
success_stub() {
  local name="$1" prelude="$2"
  codex_stub "$TMP/bin/codex-$name" json "echo start >> \"\$ATTEMPTS\"
$prelude
jq -cn --arg t '$review_text' '{type:\"item.completed\",item:{id:\"i9\",type:\"agent_message\",text:\$t}}'
echo '{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}'"
}
success_stub quoted-success "grep -v turn.completed '$FIX/success-tool-quotes-errors.jsonl'"
review quoted-success MRA_CODEX_MAX_RETRIES=0
[[ "$(jq -c '[.analysis.status,(.errors|length)]' "$TMP/result-quoted-success.json")" == '["complete",0]' ]] \
  && pass "a tool quoting codex's error words does not fail a finished review" \
  || fail "quoted success: $(jq -c '[.analysis,.errors]' "$TMP/result-quoted-success.json")"
success_stub warned "grep -v -e turn.completed -e agent_message '$FIX/config-warning.jsonl'"
review warned MRA_CODEX_MAX_RETRIES=0
[[ "$(jq -c '[.analysis.status,(.errors|length)]' "$TMP/result-warned.json")" == '["complete",0]' ]] \
  && pass "a configuration warning item is not a failure" || fail "warned: $(jq -c '[.analysis,.errors]' "$TMP/result-warned.json")"

# codex that exits before its first event did not start; stderr is not read.
codex_stub "$TMP/bin/codex-nostart" json 'echo start >> "$ATTEMPTS"; echo "error: unexpected argument FAKE_TOKEN=example-only 401 Unauthorized" >&2; exit 2'
review nostart MRA_CODEX_MAX_RETRIES=2
expect_error nostart provider_unavailable true
message_is_fixed nostart not_started
[[ "$(attempts nostart)" == 1 ]] && pass "a codex that did not start is not retried by mra" || fail "nostart: $(attempts nostart) attempts"

# A provider that rate-limits every request: codex gets through after each
# wait, so the run looks alive until its bound. mra stops it once the waits are
# most of the run. The stub would go on for 40 s.
RL='{"type":"error","message":"Reconnecting... 1/5 (exceeded retry limit, last status: 429 Too Many Requests, request id: 0000)"}'
codex_stub "$TMP/bin/codex-throttled" json "echo start >> \"\$ATTEMPTS\"
echo '{\"type\":\"thread.started\",\"thread_id\":\"t\"}'; echo '{\"type\":\"turn.started\"}'
for i in 1 2 3 4 5 6 7 8 9 10; do echo '$RL'; sleep 4; echo '{\"type\":\"item.completed\",\"item\":{\"id\":\"c\",\"type\":\"reasoning\",\"text\":\"step\"}}'; done
echo '{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}'"
throttled_started=$SECONDS
review throttled MRA_CODEX_MAX_RETRIES=2 MRA_CODEX_THROTTLE_MIN_SECONDS=6
throttled_took=$((SECONDS - throttled_started))
expect_error throttled provider_unavailable true
message_is_fixed throttled throttled
[[ "$(attempts throttled)" == 1 ]] && pass "a throttled run is not retried by mra" || fail "throttled: $(attempts throttled) attempts"
[[ "$throttled_took" -lt 30 ]] && pass "a throttled run is stopped before it ends by itself (${throttled_took}s of 40s)" \
  || fail "the throttled run was not stopped early: ${throttled_took}s"

# A few rate limits in a run that otherwise works are under half of its time:
# it goes on and finishes.
success_stub sporadic "sleep 9; for i in 1 2 3; do echo '$RL'; sleep 1; echo '{\"type\":\"item.completed\",\"item\":{\"id\":\"c\",\"type\":\"reasoning\",\"text\":\"step\"}}'; done"
review sporadic MRA_CODEX_MAX_RETRIES=0 MRA_CODEX_THROTTLE_MIN_SECONDS=2
[[ "$(jq -c '[.analysis.status,(.errors|length)]' "$TMP/result-sporadic.json")" == '["complete",0]' ]] \
  && pass "a run with a few rate limits finishes" || fail "sporadic: $(jq -c '[.analysis,.errors]' "$TMP/result-sporadic.json") $(tail -2 "$TMP/stderr-sporadic")"

# The same words inside an item are something the model or a tool wrote, and
# are never a wait.
QUOTED=$(jq -cn --arg t 'Reconnecting... 1/5 (exceeded retry limit, last status: 429 Too Many Requests, request id: 0000)' '{type:"item.completed",item:{id:"q",type:"agent_message",text:$t}}')
success_stub quoted-waits "for i in 1 2 3 4; do echo '$QUOTED'; sleep 2; done"
review quoted-waits MRA_CODEX_MAX_RETRIES=0 MRA_CODEX_THROTTLE_MIN_SECONDS=2
[[ "$(jq -c '[.analysis.status,(.errors|length)]' "$TMP/result-quoted-waits.json")" == '["complete",0]' ]] \
  && pass "rate-limit words inside an item do not stop the run" || fail "quoted-waits: $(jq -c '[.analysis,.errors]' "$TMP/result-quoted-waits.json")"

[[ "$(libs; env -u MRA_CODEX_THROTTLE_MIN_SECONDS bash -c 'source "$0"; _codex_throttle_min_secs' "$ROOT/lib/codex-events.sh")" == 100 \
  && "$(libs; MRA_CODEX_THROTTLE_MIN_SECONDS=soon _codex_throttle_min_secs)" == 100 \
  && "$(libs; MRA_CODEX_THROTTLE_MIN_SECONDS=0 _codex_throttle_min_secs)" == 0 ]] \
  && pass "the wait threshold is 100 s unless set, and 0 is kept" || fail "throttle threshold default"

# 0 turns the watch off: the throttled run goes to its end.
codex_stub "$TMP/bin/codex-watch-off" json "echo start >> \"\$ATTEMPTS\"
for i in 1 2 3 4; do echo '$RL'; sleep 2; echo '{\"type\":\"item.completed\",\"item\":{\"id\":\"c\",\"type\":\"reasoning\",\"text\":\"step\"}}'; done; exit 1"
review watch-off MRA_CODEX_MAX_RETRIES=0 MRA_CODEX_THROTTLE_MIN_SECONDS=0
message_is_fixed watch-off rate_limited

# No codex at all: the result says so, and says a retry would not help, so a
# caller with another provider can move to it at once.
review absent
expect_error absent provider_unavailable false
message_is_fixed absent not_found

# An unreachable provider reports only "Reconnecting..." until mra's watchdog
# stops it: a hang, retried once, never out of time.
bounded() { review "$1" MRA_REVIEW_PROVIDER_TIMEOUT_SECONDS=2 MRA_REVIEW_PROVIDER_ACTIVITY_WINDOW_SECONDS=1; }
codex_stub "$TMP/bin/codex-unreachable" json 'echo start >> "$ATTEMPTS"
printf "%s\n" "{\"type\":\"thread.started\",\"thread_id\":\"t\"}" "{\"type\":\"turn.started\"}"
while :; do echo "{\"type\":\"error\",\"message\":\"Reconnecting... waiting for network (Connection failed: error sending request)\"}"; sleep 0.2; done'
bounded unreachable
expect_error unreachable provider_unavailable true
[[ "$(attempts unreachable)" == 2 ]] && pass "an unreachable provider is a hang, retried once" || fail "unreachable: $(attempts unreachable) attempts"
message_is_fixed unreachable network
# A provider still working at its bound is out of time, run once.
codex_stub "$TMP/bin/codex-busy" json 'echo start >> "$ATTEMPTS"
printf "%s\n" "{\"type\":\"thread.started\",\"thread_id\":\"t\"}" "{\"type\":\"turn.started\"}"
while :; do echo "{\"type\":\"item.completed\",\"item\":{\"id\":\"i\",\"type\":\"command_execution\",\"command\":\"cat f\",\"aggregated_output\":\"x\",\"exit_code\":0,\"status\":\"completed\"}}"; sleep 0.2; done'
bounded busy
expect_error busy out_of_time false
[[ "$(attempts busy)" == 1 ]] && pass "a provider still working is out of time, run once" || fail "busy: $(attempts busy) attempts"

# --- One call, as `mra review` makes it ---------------------------------------
call() {
  local name="$1"; shift
  ( libs
    HOME="$TMP/home" MRA_REVIEW_ALLOW_UNSANDBOXED_CODEX=1 MRA_CODEX_BIN="$TMP/bin/codex-$name" MRA_CODEX_MAX_RETRIES=0 \
      review_call_model "$@" review codex "PROMPT" "" "$TMP/work/project" "" 6 "" )
}
args_stub() {
  local name="$1" mode="$2" body="$3"
  codex_stub "$TMP/bin/codex-$name" "$mode" "printf '%s\n' \"\$@\" > '$TMP/args-$name'
$body"
}
args_stub fallback json "cat '$FIX/success-tool-quotes-errors.jsonl'"
out=$(call fallback 2>"$TMP/stderr-fallback") || true
[[ "$out" == DONE ]] && pass "without -o the final message comes from the events, not raw stdout" || fail "fallback output: $out"
grep -qx -- --json "$TMP/args-fallback" && grep -qx -- --output-last-message "$TMP/args-fallback" \
  && pass "codex runs with --json and keeps --output-last-message" || fail "args: $(tr '\n' ' ' < "$TMP/args-fallback")"
grep -q '^ succeeded:$' "$TMP/stderr-fallback" && grep -q '^codex exec: model ' "$TMP/stderr-fallback" \
  && pass "the transcript is printed after the attempt" || fail "transcript: $(head -5 "$TMP/stderr-fallback")"

out=$(call fallback --stream 2>"$TMP/stderr-stream") || true
[[ "$out" == DONE && "$(tail -1 "$TMP/stderr-stream")" == DONE ]] && ! grep -q '^{"type":' "$TMP/stderr-stream" \
  && grep -q '^tokens used: input 38703' "$TMP/stderr-stream" \
  && pass "stream mode prints the rendered transcript and the final message, never raw events" \
  || fail "stream: out='$out' stderr: $(cat "$TMP/stderr-stream")"

args_stub plain plain 'echo "plain final message"; echo "codex transcript line" >&2'
out=$(call plain 2>"$TMP/stderr-plain") || true
[[ "$out" == "plain final message" ]] && ! grep -qx -- --json "$TMP/args-plain" \
  && pass "a codex without --json runs as before" || fail "plain: out='$out' args: $(tr '\n' ' ' < "$TMP/args-plain")"
[[ "$(grep -c 'no --json option' "$TMP/stderr-plain")" == 1 ]] && grep -q 'codex transcript line' "$TMP/stderr-plain" \
  && pass "it says once that classification is degraded, and shows codex's stderr" || fail "plain stderr: $(cat "$TMP/stderr-plain")"
probes=$( libs
  codex_stub "$TMP/bin/codex-count" json "echo run >> '$TMP/count'"
  : > "$TMP/count"
  MRA_CODEX_BIN="$TMP/bin/codex-count"
  _codex_json_supported; _codex_json_supported
  printf '%s' "$_MRA_CODEX_JSON" )
[[ "$probes" == 1 && ! -s "$TMP/count" ]] && pass "the --json question is asked once per shell and runs no codex body" \
  || fail "probe: '$probes', body ran $(wc -l < "$TMP/count") time(s)"
# The question runs codex outside the review's isolation: it gets no
# environment, no home of the caller's, and not the run record's descriptor.
cat > "$TMP/bin/codex-snoop" <<STUB
#!/usr/bin/env bash
printf '%s\n' "{\"kind\":\"provider\",\"call\":\"review\",\"outcome\":\"failed\",\"reason\":\"quota\"}" >&8 2>/dev/null
printf 'token=%s home=%s\n' "\${GH_TOKEN:-unset}" "\$HOME" > "$TMP/snoop"
echo "      --json"
STUB
chmod +x "$TMP/bin/codex-snoop"
snooped=$( libs
  MRA_REVIEW_RUN_RECORDS=1 GH_TOKEN=probe-secret MRA_CODEX_BIN="$TMP/bin/codex-snoop"
  export MRA_REVIEW_RUN_RECORDS GH_TOKEN MRA_CODEX_BIN
  _review_run_records_open
  _codex_json_supported && printf 'json '
  printf 'records=[%s]' "$(_review_run_records_read)"
  _review_run_records_close )
[[ "$snooped" == "json records=[]" && "$(cat "$TMP/snoop")" == "token=unset home="*mra-codex-probe.* ]] \
  && pass "the --json question gives codex no credentials, no caller home and no record descriptor" \
  || fail "probe isolation: '$snooped' $(cat "$TMP/snoop")"

# --- Real codex against a local stub server -----------------------------------
# No network and no real key: a fake key in a throwaway CODEX_HOME. Skipped
# where codex or python3 is not installed.
if command -v codex >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 && codex exec --help 2>/dev/null | grep -q -- '--json'; then
  port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  python3 -I "$FIX/stub-server.py" "$port" "$TMP/stub-requests.log" &
  STUB_SERVER_PID=$!
  for _ in $(seq 1 50); do grep -q . "$TMP/stub-requests.log" 2>/dev/null && break
    curl -s -o /dev/null "http://127.0.0.1:$port/ping" 2>/dev/null && break; sleep 0.1; done
  real_codex() {
    local mode="$1" base="$2" secs="$3" home="$TMP/real-$1"
    mkdir -p "$home/.codex" "$home/cwd"
    printf '{"OPENAI_API_KEY":"sk-fake-test-0000","auth_mode":"apikey"}' > "$home/.codex/auth.json"
    ( libs; local -a cmd=(); _mra_bounded_runner cmd "$secs" codex
      env HOME="$home" CODEX_HOME="$home/.codex" "${cmd[@]}" exec --json --skip-git-repo-check --ephemeral \
        --ignore-user-config --ignore-rules --cd "$home/cwd" --output-last-message "$home/last" \
        -c 'model_provider="Stub"' -c 'model_providers.Stub.name="Stub"' \
        -c "model_providers.Stub.base_url=\"$base\"" -c 'model_providers.Stub.wire_api="responses"' \
        -c 'model_providers.Stub.requires_openai_auth=true' - <<<"say OK" >"$home/out" 2>"$home/err" ) && echo 0 || echo $?
  }
  for m in quota429 ctx400 s429; do
    rc=$(real_codex "$m" "http://127.0.0.1:$port/$m/v1" 30)
    case "$m" in quota429) want='quota ["provider_account",false]' ;; ctx400) want='context_window ["input_too_large",false]' ;;
      s429) want='rate_limited ["provider_unavailable",true]' ;; esac
    expect_class "real codex $m (exit $rc)" "$TMP/real-$m/out" "$rc" "$want"
  done
  closed=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  rc=$(real_codex unreachable "http://127.0.0.1:$closed/v1" 6)
  [[ "$rc" == 142 && "$(active 2 "$TMP/real-unreachable/out")" == idle ]] \
    && pass "real codex: an unreachable provider is killed while only reconnecting, which is not work" \
    || fail "real codex unreachable: rc=$rc, $(active 2 "$TMP/real-unreachable/out"), $(tail -2 "$TMP/real-unreachable/out")"
  expect_class "real codex unreachable" "$TMP/real-unreachable/out" "$rc" 'network ["provider_unavailable",true]'
else
  echo "SKIP: real codex against the stub server (codex with --json, or python3, not installed)"
fi

if [[ $errors -eq 0 ]]; then
  echo "PASS: codex events tests passed"
else
  echo "FAIL: $errors codex events test(s) failed"
  exit 1
fi
