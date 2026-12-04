#!/usr/bin/env bash
# A PKB document must be a document. On 2026-10-03 super-dsp-2.0's four core
# documents were replaced by the model's reply to a failing repo Stop hook
# ("Stop hook 失敗是環境問題…"): no heading, no chatter phrase the validator
# knew, so it passed, overwrote the good 08-20 build, and was fed to every
# review as context for two months.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/colors.sh"
source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/pkb.sh"
source "$SCRIPT_DIR/lib/pkb-cache.sh"
source "$SCRIPT_DIR/lib/pkb-prompts.sh"

errors=0
pass(){ echo "PASS: $1"; }
fail(){ echo "FAIL: $1"; errors=$((errors+1)); }

hook_reply='Stop hook 失敗是環境問題，跟這次的產出無關。`scripts/hooks/stop-gate.sh` 在第 21 行呼叫 pnpm，但 PATH 裡沒有 pnpm，所以 hook 直接結束。文件本身已經寫好，不需要重跑。'
reason=""
if _pkb_valid_doc "$hook_reply" reason; then
  fail "a reply with no heading must not pass as a PKB document"
else
  [[ "$reason" == *heading* ]] && pass "headingless reply rejected ($reason)" || fail "unexpected reason: $reason"
fi

doc=$'# Sitemap\n\n## Routes\n| Path | Purpose |\n|---|---|\n| /a | the a page, long enough to count as content |\n'
_pkb_valid_doc "$doc" && pass "a normal document still passes" || fail "a normal document was rejected"

fm=$'---\ntitle: x\n---\n\n# Architecture\n\nLayered app with a service tier, long enough to count as real content.\n'
_pkb_valid_doc "$fm" && pass "front matter before the heading is fine" || fail "front matter document rejected"

# PKB agents must not run the target repo's hooks: a repo Stop hook that fails
# is what turned the final message into a hook post-mortem.
count=$(grep -c -- '--setting-sources "project"' "$SCRIPT_DIR/lib/pkb-prompts.sh")
off=$(grep -c -- '--settings "$_PKB_CLAUDE_SETTINGS"' "$SCRIPT_DIR/lib/pkb-prompts.sh")
[[ "$count" -gt 0 && "$count" == "$off" ]] && pass "every PKB agent call ($count) turns project hooks off" || fail "hooks off on $off of $count PKB agent calls"
[[ "$(jq -r .disableAllHooks <<<"$_PKB_CLAUDE_SETTINGS" 2>/dev/null)" == true ]] && pass "settings disable all hooks" || fail "settings do not disable hooks: ${_PKB_CLAUDE_SETTINGS:-unset}"

if [[ $errors -eq 0 ]]; then
  echo "PASS: pkb doc integrity tests passed"
else
  echo "FAIL: $errors pkb doc integrity test(s) failed"
  exit 1
fi
