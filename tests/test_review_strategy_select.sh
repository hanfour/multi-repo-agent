#!/usr/bin/env bash
# With no --strategy, review_project sizes the diff to pick one: a few changed
# lines get the light turn budget, a larger diff the standard one.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MRA_REVIEW_POST_MODE=none
export MRA_REVIEW_PR_CONTEXT=0

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export MRA_CONFIG="$TMP/config.json"
echo '{"configVersion":2,"review":{"providerMode":"claude","primaryProvider":"claude"}}' > "$MRA_CONFIG"

WS="$TMP/ws"
mkdir -p "$WS/.collab" "$WS/proj"
echo '{"projects":{"proj":{"type":"node","deps":{},"consumedBy":[],"confidence":{}}},"gitOrg":"acme","workspace":"'"$WS"'","version":1,"lastScan":"now"}' \
  > "$WS/.collab/dep-graph.json"

R="$WS/proj"
git -C "$R" init -q -b main
git -C "$R" config user.email t@t.t; git -C "$R" config user.name t
printf 'one\n' > "$R/notes.txt"; git -C "$R" add notes.txt; git -C "$R" commit -q -m init

for lib in colors config project-path review-verdict args review-diff review-prompt \
           review-json review-strategy review-provider review-post review-select \
           review-context pkb pkb-cache review; do
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/lib/$lib.sh" 2>/dev/null || true
done

TURNS="$TMP/turns"
review_call_model() { [[ "$1" == --stream ]] && shift; printf '%s' "$7" > "$TURNS"; printf '%s\n' '{"status":"APPROVED","summary":"x","comments":[]}'; }
_review_post_review() { :; }

turns_for_range() {
  rm -f "$TURNS"
  review_project "$WS" proj --range "$1" >/dev/null 2>&1
  cat "$TURNS" 2>/dev/null || echo "model-not-called"
}

git -C "$R" checkout -q -b small
printf 'two\n' >> "$R/notes.txt"; git -C "$R" commit -q -am small
got=$(turns_for_range "main...small")
[[ "$got" == "$(_review_strategy_turns light)" ]] && ok "a 1-line change gets the light budget" \
  || fail "1-line change: max turns $got, want $(_review_strategy_turns light)"

git -C "$R" checkout -q -b medium main
for i in $(seq 1 120); do printf 'line %s\n' "$i"; done >> "$R/notes.txt"
git -C "$R" commit -q -am medium
got=$(turns_for_range "main...medium")
[[ "$got" == "$(_review_strategy_turns standard)" ]] && ok "a 120-line change gets the standard budget" \
  || fail "120-line change: max turns $got, want $(_review_strategy_turns standard)"

echo "---"; echo "Passed: $pass"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
