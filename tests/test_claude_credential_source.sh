#!/usr/bin/env bash
# The review path redirects HOME so the model cannot read the operator's
# credentials, then copies in the one credential the provider needs. For claude
# it copied ~/.claude/.credentials.json — a file that does not exist on macOS,
# where the credential lives in the login Keychain.
#
# So every claude review on macOS ran unauthenticated. It surfaced as
#   claude failed (ec=1) after 1 attempt(s) with no stderr
# because "Not logged in · Please run /login" goes to stdout, not stderr.
#
# claude is the SECONDARY provider: codex fails, mra falls back to claude, and
# claude fails too. The fallback was dead exactly when it was needed, and the
# failure looked like "claude is also broken" rather than "we never gave it the
# credential".
#
# Redirecting HOME is what breaks it: macOS finds the login keychain at
# $HOME/Library/Keychains. Symlinking the keychain into the isolated HOME would
# work and would hand the model every secret in it — the opposite of the point.
# Extract the single item instead.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/colors.sh"
source "$SCRIPT_DIR/lib/review-verdict.sh" 2>/dev/null || true
source "$SCRIPT_DIR/lib/review-provider.sh" 2>/dev/null || true

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# --- file source wins and is copied verbatim --------------------------------
SRC="$TMP/home-with-file"; mkdir -p "$SRC/.claude"
printf '{"claudeAiOauth":{"accessToken":"from-file"}}\n' > "$SRC/.claude/.credentials.json"
DEST="$TMP/model-a"; mkdir -p "$DEST/.claude"
MRA_SECURITY_KEYCHAIN_READER=/nonexistent \
  _review_provision_claude_credential "$SRC" "$DEST"
if [[ -s "$DEST/.claude/.credentials.json" ]] && grep -q 'from-file' "$DEST/.claude/.credentials.json"; then
  ok "an existing credentials file is used"
else
  fail "the file source was not copied"
fi
# GNU first: BSD stat -f is a FORMAT flag, GNU stat -f is filesystem status
# and succeeds with unrelated output, so a BSD-first probe never falls back.
perms=$(stat -c '%a' "$DEST/.claude/.credentials.json" 2>/dev/null || stat -f '%Lp' "$DEST/.claude/.credentials.json" 2>/dev/null)
[[ "$perms" == "600" ]] && ok "copied credential is 0600" || fail "credential is $perms, not 0600"

# --- keychain fallback, used only when there is no file ---------------------
READER="$TMP/fake-security"
cat > "$READER" <<'STUB'
#!/usr/bin/env bash
# Like `security`: an item that is not there is an error, not another item.
svc=""; while (($#)); do [[ "$1" == "-s" ]] && svc="$2"; shift; done
[[ "$svc" == "Claude Code-credentials" ]] || exit 44
printf '{"claudeAiOauth":{"accessToken":"from-keychain"}}\n'
STUB
chmod +x "$READER"

SRC2="$TMP/home-no-file"; mkdir -p "$SRC2/.claude"
DEST2="$TMP/model-b"; mkdir -p "$DEST2/.claude"
MRA_SECURITY_KEYCHAIN_READER="$READER" \
  _review_provision_claude_credential "$SRC2" "$DEST2"
if grep -q 'from-keychain' "$DEST2/.claude/.credentials.json" 2>/dev/null; then
  ok "the keychain is used when no file exists"
else
  fail "no credential was provisioned from the keychain"
fi

# The file must win — the keychain reader is a fallback, not an override.
DEST3="$TMP/model-c"; mkdir -p "$DEST3/.claude"
MRA_SECURITY_KEYCHAIN_READER="$READER" \
  _review_provision_claude_credential "$SRC" "$DEST3"
grep -q 'from-file' "$DEST3/.claude/.credentials.json" 2>/dev/null \
  && ok "an existing file takes precedence over the keychain" \
  || fail "the keychain overrode an existing credentials file"

# --- neither source: say so, do not hand the model a doomed call ------------
EMPTY_READER="$TMP/empty-security"
printf '#!/usr/bin/env bash\nexit 1\n' > "$EMPTY_READER"; chmod +x "$EMPTY_READER"
DEST4="$TMP/model-d"; mkdir -p "$DEST4/.claude"
out=$(MRA_SECURITY_KEYCHAIN_READER="$EMPTY_READER" \
      _review_provision_claude_credential "$SRC2" "$DEST4" 2>&1); rc=$?

[[ $rc -ne 0 ]] && ok "no credential anywhere is reported as a failure" \
                || fail "returned success with no credential — the call would fail later with no stderr"
case "$out" in
  *credential*|*login*) ok "the message names the problem" ;;
  *) fail "unhelpful message: $out" ;;
esac
[[ ! -s "$DEST4/.claude/.credentials.json" ]] && ok "no empty credential file is left behind" \
                                              || fail "wrote an empty credential file"

# --- an ANTHROPIC_API_KEY is its own credential -----------------------------
DEST5="$TMP/model-e"; mkdir -p "$DEST5/.claude"
ANTHROPIC_API_KEY=sk-test-key MRA_SECURITY_KEYCHAIN_READER="$EMPTY_READER" \
  _review_provision_claude_credential "$SRC2" "$DEST5" >/dev/null 2>&1
[[ $? -eq 0 ]] && ok "ANTHROPIC_API_KEY counts as authenticated" \
               || fail "refused despite an API key in the environment"


# --- a pinned config dir selects ONE login and never falls back -------------
# The login keychain can hold several Claude logins (one per config dir, service
# name suffixed with the first 8 hex of sha256(dir)), some on other accounts.
# Taking "the first one that works" can send company diffs to a personal plan,
# so MRA_CLAUDE_CONFIG_DIR names the login to use and nothing else is tried.
PIN="$TMP/pinned-home/.claude-pro"; mkdir -p "$PIN" "$TMP/pinned-home/.claude"
PIN_SUM=$(printf '%s' "$PIN" | shasum -a 256 2>/dev/null | cut -c1-8)
[[ -n "$PIN_SUM" ]] || PIN_SUM=$(printf '%s' "$PIN" | sha256sum | cut -c1-8)
ARGS_LOG="$TMP/reader-args"
PIN_READER="$TMP/pin-security"
cat > "$PIN_READER" <<STUB
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> "$ARGS_LOG"
case "\$*" in
  *"-s Claude Code-credentials-$PIN_SUM "*) printf '{"claudeAiOauth":{"accessToken":"pinned-login"}}\\n' ;;
  *"-s Claude Code-credentials "*) printf '{"mcpOAuth":{}}\\n' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$PIN_READER"

DEST6="$TMP/model-f"; mkdir -p "$DEST6/.claude"; : > "$ARGS_LOG"
MRA_CLAUDE_CONFIG_DIR="$PIN" MRA_SECURITY_KEYCHAIN_READER="$PIN_READER" \
  _review_provision_claude_credential "$TMP/pinned-home" "$DEST6"
rc=$?
if [[ $rc -eq 0 ]] && grep -q 'pinned-login' "$DEST6/.claude/.credentials.json" 2>/dev/null; then
  ok "a pinned dir reads the keychain item suffixed with its path hash"
else
  fail "pinned dir did not provision its own login (rc=$rc)"
fi
grep -q "Claude Code-credentials-$PIN_SUM" "$ARGS_LOG" && ! grep -q "Claude Code-credentials -w" "$ARGS_LOG" \
  && ok "the unsuffixed item is never consulted when pinned" \
  || fail "reader args: $(cat "$ARGS_LOG")"

# ~ and a trailing slash name the same dir.
DEST7="$TMP/model-g"; mkdir -p "$DEST7/.claude"
# A literal ~ on purpose: the variable comes from the environment unexpanded.
# shellcheck disable=SC2088
MRA_CLAUDE_CONFIG_DIR="~/.claude-pro/" MRA_SECURITY_KEYCHAIN_READER="$PIN_READER" \
  _review_provision_claude_credential "$TMP/pinned-home" "$DEST7"
grep -q 'pinned-login' "$DEST7/.claude/.credentials.json" 2>/dev/null \
  && ok "~ and a trailing slash resolve to the same login" \
  || fail "a literal ~/.claude-pro/ did not resolve"

# A pinned login that exists nowhere fails loudly: no fallback to the default
# file, the unsuffixed keychain item, or an API key.
OTHER="$TMP/pinned-home/.claude-missing"; mkdir -p "$OTHER"
printf '{"claudeAiOauth":{"accessToken":"default-file"}}\n' > "$TMP/pinned-home/.claude/.credentials.json"
DEST8="$TMP/model-h"; mkdir -p "$DEST8/.claude"
out=$(ANTHROPIC_API_KEY=sk-test-key MRA_CLAUDE_CONFIG_DIR="$OTHER" MRA_SECURITY_KEYCHAIN_READER="$PIN_READER" \
      _review_provision_claude_credential "$TMP/pinned-home" "$DEST8" 2>&1); rc=$?
[[ $rc -ne 0 ]] && ok "a pinned dir with no login is a failure" \
                || fail "fell back to another credential for a pinned dir"
case "$out" in
  *"$OTHER"*) ok "the error names the pinned dir" ;;
  *) fail "error does not name the dir: $out" ;;
esac
[[ ! -s "$DEST8/.claude/.credentials.json" ]] && ok "no other login is copied in" \
                                              || fail "copied a credential for the wrong dir"

# Valid JSON that holds no login (only MCP tokens) is not a credential.
MCP_ONLY="$TMP/mcp-only-security"
printf '#!/usr/bin/env bash\nprintf %s "{\\"mcpOAuth\\":{}}"\n' "'%s'" > "$MCP_ONLY"; chmod +x "$MCP_ONLY"
DEST9="$TMP/model-i"; mkdir -p "$DEST9/.claude"
MRA_CLAUDE_CONFIG_DIR="$PIN" MRA_SECURITY_KEYCHAIN_READER="$MCP_ONLY" \
  _review_provision_claude_credential "$TMP/pinned-home" "$DEST9" >/dev/null 2>&1
[[ $? -ne 0 && ! -s "$DEST9/.claude/.credentials.json" ]] \
  && ok "a keychain item with only mcpOAuth is rejected when pinned" \
  || fail "accepted a credential with no claudeAiOauth"


# --- two items share the service name; the login is the one under $USER ----
# Observed: "Claude Code-credentials" exists twice, acct "unknown" (MCP tokens
# only) and acct <user> (the login). Without -a the lookup returns whichever
# comes first, which was the MCP-only one, so even the default login failed.
DUP_READER="$TMP/dup-security"
cat > "$DUP_READER" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"-s Claude Code-credentials -a testuser "*) printf '{"claudeAiOauth":{"accessToken":"default-login"},"mcpOAuth":{}}\n' ;;
  *"-s Claude Code-credentials "*) printf '{"mcpOAuth":{}}\n' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$DUP_READER"
DHOME="$TMP/dup-home"; mkdir -p "$DHOME/.claude"

DEST10="$TMP/model-j"; mkdir -p "$DEST10/.claude"
USER=testuser MRA_SECURITY_KEYCHAIN_READER="$DUP_READER" \
  _review_provision_claude_credential "$DHOME" "$DEST10" >/dev/null 2>&1
grep -q 'default-login' "$DEST10/.claude/.credentials.json" 2>/dev/null \
  && ok "unpinned: the item under the user's account is read, not the MCP-only twin" \
  || fail "unpinned lookup did not select the account's own item"

DEST11="$TMP/model-k"; mkdir -p "$DEST11/.claude"
USER=testuser MRA_CLAUDE_CONFIG_DIR="$DHOME/.claude" MRA_SECURITY_KEYCHAIN_READER="$DUP_READER" \
  _review_provision_claude_credential "$DHOME" "$DEST11" >/dev/null 2>&1
grep -q 'default-login' "$DEST11/.claude/.credentials.json" 2>/dev/null \
  && ok "pinned to the default dir: its login is the unsuffixed item under the user" \
  || fail "pinning the default config dir did not find its login"

# Unset: behaviour is unchanged (covered by every test above).

echo "---"; echo "Passed: $pass"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
