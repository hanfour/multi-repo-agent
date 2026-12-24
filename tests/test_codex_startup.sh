#!/usr/bin/env bash
# A codex that cannot start: the binary is missing, or it refuses a setting mra
# forwarded from config.toml.
#
# codex 0.179.0 only warns about a setting it no longer knows when it reads it
# from config.toml, and exits before its first event when the same setting
# arrives as `-c`. mra forwards a few optional settings that way, so a setting
# codex retired stopped every review for an operator who still had it in their
# config.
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

errors=0
pass(){ echo "PASS: $1"; }
fail(){ echo "FAIL: $1"; errors=$((errors+1)); }

BIN="$TMP/bin"; REC="$TMP/rec"; export REC
mkdir -p "$BIN" "$TMP/project" "$TMP/home/.codex"
git -C "$TMP/project" init -q
git -C "$TMP/project" config user.email test@example.com
git -C "$TMP/project" config user.name Test
printf 'source\n' > "$TMP/project/app.txt"
git -C "$TMP/project" add app.txt
git -C "$TMP/project" commit -qm init
printf '{"auth_mode":"api_key","OPENAI_API_KEY":"test-only-key"}\n' > "$TMP/home/.codex/auth.json"
cat > "$TMP/home/.codex/config.toml" <<'TOML'
model_provider = "OpenAI"
model_context_window = 1000000
model_auto_compact_token_limit = 900000
service_tier = "fast"
disable_response_storage = true

[model_providers.OpenAI]
name = "OpenAI"
base_url = "https://relay.example.test:2880"
wire_api = "responses"
TOML

# A codex that refuses every `-c <key>=` whose key is in $REFUSED, the way
# codex 0.179.0 does: one line on stderr, nothing on stdout, exit 1.
stub() {
  cat > "$BIN/$1" <<STUB
#!/usr/bin/env bash
{ printf 'codex:'; for a in "\$@"; do printf ' [%s]' "\$a"; done; echo; } >> "\$REC"
prev=""
for a in "\$@"; do
  if [[ "\$prev" == "-c" ]]; then
    for k in $2; do
      if [[ "\$a" == "\$k="* ]]; then
        $3
        echo "Error: unknown configuration field \\\`\$k\\\` for -c/--config. Use a dedicated flag or set the key in config.toml." >&2
        exit 1
      fi
    done
  fi
  prev="\$a"
done
echo "<codex-output>"
STUB
  chmod +x "$BIN/$1"
}

run_codex() {
  : > "$REC"
  local rc=0
  HOME="$TMP/home" MRA_REVIEW_MODEL_HOME="$TMP/model-home" \
    MRA_REVIEW_ALLOW_UNSANDBOXED_CODEX=1 MRA_CODEX_BIN="$1" MRA_CLAUDE_RETRY_DELAY=0 \
    review_call_model review codex "PROMPT" "" "$TMP/project" "" 6 "" >"$TMP/out" 2>"$TMP/err" || rc=$?
  echo "$rc"
}
calls() { grep -c '^codex:' "$REC" || true; }
last_call() { grep '^codex:' "$REC" | tail -1; }

# --- one retired setting ----------------------------------------------------
stub codex-retired-one "disable_response_storage" ":"
rc=$(run_codex "$BIN/codex-retired-one")
[[ "$rc" == 0 && "$(cat "$TMP/out")" == *"<codex-output>"* ]] \
  && pass "a review runs when codex refuses a forwarded setting" || fail "refused setting ended the review: rc=$rc $(cat "$TMP/err")"
[[ "$(calls)" == 2 ]] && pass "codex is run once more, without the refused setting" || fail "expected 2 calls, got $(calls)"
case "$(last_call)" in *"disable_response_storage"*) fail "the refused setting was sent again: $(last_call)" ;; *) pass "the refused setting is not sent again" ;; esac
case "$(last_call)" in
  *"[-c] [model_context_window=1000000]"*"[-c] [model_auto_compact_token_limit=900000]"*'[-c] [service_tier="fast"]'*) pass "the other forwarded settings are kept" ;;
  *) fail "other settings were lost: $(last_call)" ;;
esac
case "$(last_call)" in *" [-]") pass "the prompt still arrives on stdin" ;; *) fail "the stdin marker was lost: $(last_call)" ;; esac
grep -q 'disable_response_storage' "$TMP/err" && grep -qi 'without it' "$TMP/err" \
  && pass "the log names the setting that was left out" || fail "no warning names the setting: $(cat "$TMP/err")"

# --- every optional setting retired ------------------------------------------
stub codex-retired-all "model_context_window model_auto_compact_token_limit service_tier disable_response_storage" ":"
rc=$(run_codex "$BIN/codex-retired-all")
[[ "$rc" == 0 && "$(calls)" == 5 ]] && pass "each refused setting is left out in turn" || fail "retired-all: rc=$rc calls=$(calls)"

# --- a setting mra needs is not dropped ---------------------------------------
stub codex-refuses-required "shell_environment_policy.inherit" ":"
rc=$(run_codex "$BIN/codex-refuses-required")
[[ "$rc" != 0 && "$(calls)" == 1 ]] && pass "a refused setting the review depends on fails the call, once" \
  || fail "refuses-required: rc=$rc calls=$(calls)"

# --- the same words after codex produced output are not a start failure ------
stub codex-late-words "disable_response_storage" 'echo "partial output"'
rc=$(run_codex "$BIN/codex-late-words")
[[ "$rc" != 0 && "$(calls)" == 1 ]] && pass "the refusal is only read from a codex that produced no output" \
  || fail "late-words: rc=$rc calls=$(calls)"

# --- the binary is missing ----------------------------------------------------
rc=$(run_codex "$TMP/bin/no-such-codex")
[[ "$rc" != 0 ]] && pass "a missing codex fails the call" || fail "a missing codex returned 0"
grep -q 'provider_unavailable' "$TMP/err" && grep -q 'not found' "$TMP/err" \
  && pass "a missing codex is reported as not found" || fail "missing codex message: $(cat "$TMP/err")"
grep -q 'no --json option' "$TMP/err" && fail "a missing codex is reported as lacking --json" || pass "a missing codex is not reported as an old codex"
[[ "$(_codex_failure_json not_found | jq -c '[.code,.retryable]')" == '["provider_unavailable",false]' ]] \
  && pass "not found is a provider failure a retry would not fix" || fail "not_found json: $(_codex_failure_json not_found)"

rm -rf "$TMP"
if [[ $errors -eq 0 ]]; then
  echo "PASS: codex startup tests passed"
else
  echo "FAIL: $errors codex startup test(s) failed"
  exit 1
fi
