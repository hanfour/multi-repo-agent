#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/colors.sh"
source "$SCRIPT_DIR/lib/config.sh"
errors=0
TEST_CONFIG=$(mktemp)
cat > "$TEST_CONFIG" <<'EOF'
{
  "autoScan": true,
  "depthDefault": 1,
  "aliases": {},
  "subAgentWorkflow": {
    "reviewLoopMax": 3,
    "autoCommit": true,
    "autoPR": true
  }
}
EOF
result=$(config_get "autoScan" "$TEST_CONFIG")
if [[ "$result" != "true" ]]; then echo "FAIL: autoScan should be true, got $result"; errors=$((errors+1)); fi
result=$(config_get "depthDefault" "$TEST_CONFIG")
if [[ "$result" != "1" ]]; then echo "FAIL: depthDefault should be 1, got $result"; errors=$((errors+1)); fi
config_set "autoScan" "false" "$TEST_CONFIG"
result=$(config_get "autoScan" "$TEST_CONFIG")
if [[ "$result" != "false" ]]; then echo "FAIL: autoScan should be false after set, got $result"; errors=$((errors+1)); fi
result=$(config_get_alias "nonexistent" "$TEST_CONFIG")
if [[ "$result" != "null" ]]; then echo "FAIL: nonexistent alias should return null, got $result"; errors=$((errors+1)); fi

# config_set_string stores arbitrary strings safely (quotes included) —
# string values must never be spliced into a JSON literal.
config_set_string "outputLanguage" 'zh-TW "quoted" value' "$TEST_CONFIG"
result=$(config_get "outputLanguage" "$TEST_CONFIG")
if [[ "$result" != 'zh-TW "quoted" value' ]]; then echo "FAIL: config_set_string mangled value, got $result"; errors=$((errors+1)); fi

# config_handle output-language goes through the safe string path
if ! MRA_CONFIG="$TEST_CONFIG" config_handle "output-language" 'ja "テスト"' >/dev/null 2>&1; then
  echo "FAIL: config_handle output-language should accept quoted value"; errors=$((errors+1))
fi
result=$(config_get "outputLanguage" "$TEST_CONFIG")
if [[ "$result" != 'ja "テスト"' ]]; then echo "FAIL: output-language with quotes mangled, got $result"; errors=$((errors+1)); fi

# config_set cleans up its temp file when jq rejects the value.
#
# Checked on the files config_set itself made. It used to count `tmp.*` in the
# shared temp directory before and after, which blamed config_set for any file
# another process made in between: it failed as soon as two test files ran at
# the same time, and could fail on a busy machine before that. (Pointing TMPDIR
# at a private directory is not enough: macOS mktemp without a template does
# not read it.)
made_list=$(command mktemp)
mktemp() {
  local made
  made=$(command mktemp) || return
  printf '%s\n' "$made" >> "$made_list"
  printf '%s\n' "$made"
}
config_set "autoScan" 'not-json' "$TEST_CONFIG" 2>/dev/null || true
unset -f mktemp
if [[ ! -s "$made_list" ]]; then echo "FAIL: config_set made no temp file, so the leak check checked nothing"; errors=$((errors+1)); fi
while IFS= read -r made; do
  if [[ -e "$made" ]]; then echo "FAIL: config_set leaked a temp file on jq failure"; errors=$((errors+1)); rm -f "$made"; fi
done < "$made_list"
rm -f "$made_list"

# config_handle ghAccounts accepts a JSON object (the per-repo gh-login map mra prd-issues reads)
if ! MRA_CONFIG="$TEST_CONFIG" config_handle "ghAccounts" '{"acme":"acme-bot"}' >/dev/null 2>&1; then
  echo "FAIL: config_handle ghAccounts should accept a JSON object"; errors=$((errors+1))
fi
result=$(config_get "ghAccounts" "$TEST_CONFIG" | jq -r '.acme')
if [[ "$result" != "acme-bot" ]]; then echo "FAIL: ghAccounts.acme should be acme-bot, got $result"; errors=$((errors+1)); fi
# a non-object value is rejected (not silently stored)
if MRA_CONFIG="$TEST_CONFIG" config_handle "ghAccounts" 'not-an-object' >/dev/null 2>&1; then
  echo "FAIL: config_handle ghAccounts should reject a non-object value"; errors=$((errors+1))
fi

rm -f "$TEST_CONFIG"
if [[ $errors -eq 0 ]]; then echo "PASS: all config tests passed"
else echo "FAIL: $errors tests failed"; exit 1; fi
