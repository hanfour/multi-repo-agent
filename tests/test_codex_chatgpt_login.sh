#!/usr/bin/env bash
# codex logged in with a ChatGPT account (`codex login`), not an API key.
#
# auth.json then holds tokens and a null OPENAI_API_KEY. mra refused it
# ("requires ... OPENAI_API_KEY"), and had it not, it would have sent the
# review to api.openai.com with overrides that login cannot use (401).
# The values in this file are made up.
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

BIN="$TMP/bin"; REC="$TMP/rec"; SEEN="$TMP/seen-auth.json"; export REC SEEN
mkdir -p "$BIN" "$TMP/project" "$TMP/home/.codex" "$TMP/other/codex-home"
git -C "$TMP/project" init -q
git -C "$TMP/project" config user.email test@example.com
git -C "$TMP/project" config user.name Test
printf 'source\n' > "$TMP/project/app.txt"
git -C "$TMP/project" add app.txt
git -C "$TMP/project" commit -qm init

# A stub that records its arguments and the login it was given.
cat > "$BIN/codex" <<'STUB'
#!/usr/bin/env bash
{ printf 'codex:'; for a in "$@"; do printf ' [%s]' "$a"; done; echo; } >> "$REC"
cp "$CODEX_HOME/auth.json" "$SEEN" 2>/dev/null || : > "$SEEN"
echo "<codex-output>"
STUB
chmod +x "$BIN/codex"

b64url() { printf '%s' "$1" | base64 | tr -d '=\n' | tr '+/' '-_'; }
# A token shaped like the real one: three dot-separated parts, `exp` in the second.
access_token() { printf 'h.%s.s' "$(b64url "{\"exp\":$1,\"sub\":\"example\"}")"; }
chatgpt_login() {
  jq -cn --arg a "$(access_token "$2")" \
    '{OPENAI_API_KEY:null,auth_mode:"chatgpt",last_refresh:"2026-01-01T00:00:00Z",
      tokens:{access_token:$a,account_id:"acct-example",id_token:"id-example",refresh_token:"refresh-example-only"}}' > "$1"
  chmod 600 "$1"
}
NOW=$(date +%s)

run_codex() {
  : > "$REC"; : > "$SEEN"
  local rc=0
  env HOME="$TMP/home" MRA_REVIEW_MODEL_HOME="$TMP/model-home" MRA_REVIEW_ALLOW_UNSANDBOXED_CODEX=1 \
    MRA_CODEX_BIN="$BIN/codex" "$@" \
    bash -c 'source "$0/lib/colors.sh"; source "$0/lib/review-verdict.sh"; source "$0/lib/config.sh"; source "$0/lib/args.sh"
             source "$0/lib/claude-invoke.sh"; source "$0/lib/review-provider.sh"
             review_call_model review codex "PROMPT" "" "$1" "" 6 ""' "$SCRIPT_DIR" "$TMP/project" >"$TMP/out" 2>"$TMP/err" || rc=$?
  echo "$rc"
}

# --- a ChatGPT login, no config.toml -----------------------------------------
chatgpt_login "$TMP/home/.codex/auth.json" $((NOW + 3600))
rc=$(run_codex)
[[ "$rc" == 0 && "$(cat "$TMP/out")" == *"<codex-output>"* ]] && pass "a ChatGPT login runs a review" || fail "ChatGPT login refused: rc=$rc $(cat "$TMP/err")"
[[ "$(jq -r '.tokens.access_token' "$SEEN")" == "$(jq -r '.tokens.access_token' "$TMP/home/.codex/auth.json")" ]] \
  && pass "the isolated run gets the access token" || fail "access token not passed on"
[[ "$(jq -r '.tokens.refresh_token' "$SEEN")" == "" ]] \
  && pass "the isolated run gets no refresh token, so it cannot renew the login behind the operator's back" \
  || fail "the refresh token reached the isolated run"
[[ "$(jq -r '.tokens.refresh_token' "$TMP/home/.codex/auth.json")" == "refresh-example-only" ]] \
  && pass "the operator's own login file is untouched" || fail "the operator's login file was changed"
case "$(cat "$REC")" in
  *model_provider*|*base_url*) fail "transport overrides sent with a ChatGPT login: $(cat "$REC")" ;;
  *) pass "no transport override is sent: codex uses its built-in provider" ;;
esac

# --- a ChatGPT login, and a config.toml that names a provider -----------------
cat > "$TMP/home/.codex/config.toml" <<'TOML'
model_provider = "relay"

[model_providers.relay]
name = "relay"
base_url = "https://relay.example.test:2880"
wire_api = "responses"
TOML
rc=$(run_codex)
case "$(cat "$REC")" in
  *'[-c] [model_provider="relay"]'*'base_url="https://relay.example.test:2880"'*) pass "a provider the operator configured is still forwarded" ;;
  *) fail "configured provider lost: $(cat "$REC")" ;;
esac
rm -f "$TMP/home/.codex/config.toml"

# --- an expired ChatGPT login is refused before codex runs --------------------
chatgpt_login "$TMP/home/.codex/auth.json" $((NOW - 60))
rc=$(run_codex)
[[ "$rc" != 0 && ! -s "$REC" ]] && pass "an expired ChatGPT login is refused before codex runs" || fail "expired login: rc=$rc rec=$(cat "$REC")"
grep -q 'expired' "$TMP/err" && pass "the refusal says the login expired" || fail "expired message: $(cat "$TMP/err")"

# --- an API key still works, with the overrides it always had -----------------
printf '{"auth_mode":"api_key","OPENAI_API_KEY":"test-only-key"}\n' > "$TMP/home/.codex/auth.json"
rc=$(run_codex)
[[ "$rc" == 0 ]] && pass "an API key login still runs" || fail "api key: rc=$rc $(cat "$TMP/err")"
case "$(cat "$REC")" in
  *'[-c] [model_provider="OpenAI"]'*'base_url="https://api.openai.com/v1"'*) pass "an API key keeps the default transport overrides" ;;
  *) fail "api key overrides changed: $(cat "$REC")" ;;
esac
[[ "$(jq -r '.OPENAI_API_KEY' "$SEEN")" == "test-only-key" ]] && pass "the API key copy is unchanged" || fail "api key copy: $(cat "$SEEN")"

# --- neither: refused ---------------------------------------------------------
printf '{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{}}\n' > "$TMP/home/.codex/auth.json"
rc=$(run_codex)
[[ "$rc" != 0 && ! -s "$REC" ]] && pass "a login file with neither is refused" || fail "empty login accepted: rc=$rc"

# --- CODEX_HOME names where the login is ---------------------------------------
rm -f "$TMP/home/.codex/auth.json"
chatgpt_login "$TMP/other/codex-home/auth.json" $((NOW + 3600))
rc=$(run_codex CODEX_HOME="$TMP/other/codex-home")
[[ "$rc" == 0 && "$(jq -r '.tokens.account_id' "$SEEN")" == "acct-example" ]] \
  && pass "the login is read from CODEX_HOME when it is set" || fail "CODEX_HOME login: rc=$rc $(cat "$TMP/err")"
profile=$(mktemp)
( CODEX_HOME="$TMP/other/codex-home"; _review_write_codex_sandbox_profile "$profile" "$TMP/home" "$TMP/model-home" )
grep -q "deny file-read\* (subpath \"$(cd "$TMP/other/codex-home" && pwd -P)\")" "$profile" \
  && pass "the sandbox denies the model that CODEX_HOME" || fail "CODEX_HOME not denied in the sandbox profile"
rm -f "$profile"

# --- the kinds ----------------------------------------------------------------
chatgpt_login "$TMP/k.json" $((NOW + 3600)); [[ "$(_review_codex_login_kind "$TMP/k.json")" == chatgpt ]] && pass "kind: chatgpt" || fail "kind chatgpt"
chatgpt_login "$TMP/k.json" $((NOW - 1)); [[ "$(_review_codex_login_kind "$TMP/k.json")" == chatgpt_expired ]] && pass "kind: chatgpt_expired" || fail "kind expired"
jq -cn '{OPENAI_API_KEY:null,tokens:{access_token:"not-a-jwt"}}' > "$TMP/k.json"
[[ "$(_review_codex_login_kind "$TMP/k.json")" == chatgpt ]] && pass "a token whose expiry cannot be read is not called expired" || fail "kind unreadable"
jq -cn '{OPENAI_API_KEY:"k",tokens:{access_token:"x"}}' > "$TMP/k.json"
[[ "$(_review_codex_login_kind "$TMP/k.json")" == api_key ]] && pass "an API key wins over tokens" || fail "kind api_key"
echo 'not json' > "$TMP/k.json"
[[ -z "$(_review_codex_login_kind "$TMP/k.json")" ]] && pass "an unreadable file has no kind" || fail "kind garbage"

rm -rf "$TMP"
if [[ $errors -eq 0 ]]; then
  echo "PASS: codex ChatGPT login tests passed"
else
  echo "FAIL: $errors codex ChatGPT login test(s) failed"
  exit 1
fi
