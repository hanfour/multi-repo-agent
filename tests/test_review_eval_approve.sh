#!/usr/bin/env bash
# review-eval approve-metrics: how often a review would have let through a pull
# request that had something to block.
#
# An approve rests on a `pass`. The error that matters for it is a `pass` on a
# review whose commit carries a finding a person accepted. score counts findings
# at locations; it does not say how often the verdict itself was wrong. Measured
# on 35 such reviews, one reviewer passed 21 and 23 of them in two passes, a
# number nothing printed.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$MRA_DIR/lib/review-eval.sh"
EVAL="$MRA_DIR/scripts/review-eval.sh"

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }
eq()   { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 (got '$2', want '$3')"; fi; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
C1=1111111111111111111111111111111111111111

# Six reviews. b1..b4 carry an accepted finding; c1 carries only a rejected
# one; c2 is in the other split.
entry() { jq -cn --arg pr "$1" --arg split "$2" --arg label "$3" --arg c "$C1" \
  '{repo:"acme/app", pr:($pr|tonumber), commit:$c, split:$split, items:[{path:"a.rb", line:1, sev:"HIGH", label:$label, comment_id:1}]}'; }
{ entry 1 tune accepted; entry 2 tune accepted; entry 3 tune accepted; entry 4 tune accepted
  entry 5 tune rejected; entry 6 holdout rejected; } | jq -s . > "$TMP/sample.json"

# verdicts <dir> <v1> .. <v6>: one result per review; "-" leaves it out.
verdicts() {
  local dir="$1" n=1 v; shift
  for v in "$@"; do
    if [[ "$v" != "-" ]]; then
      mkdir -p "$dir/acme__app-$n-${C1:0:12}"
      jq -cn --arg v "$v" '{analysis:{status:"complete",verdict:$v},findings:[]}' > "$dir/acme__app-$n-${C1:0:12}/result.json"
    fi
    n=$((n+1))
  done
}

verdicts "$TMP/a" pass block pass block  pass block
m=$(review_eval_approve_metrics "$TMP/sample.json" "$TMP/a" tune)
eq "reviews with something to block" "$(jq -r .withBlocker <<<"$m")" 4
eq "a pass on one of them is a wrong pass" "$(jq -r .wrongPass <<<"$m")" 2
eq "the wrong-pass rate" "$(jq -r .wrongPassRate <<<"$m")" 0.5
eq "reviews with nothing accepted" "$(jq -r .withoutBlocker <<<"$m")" 1
eq "a pass on one of those is right" "$(jq -r .wrongBlock <<<"$m")" 0
eq "the split limits what is counted" "$(jq -r .reviews <<<"$m")" 5
m=$(review_eval_approve_metrics "$TMP/sample.json" "$TMP/a" holdout)
eq "a block with nothing accepted is a wrong block" "$(jq -c '[.withoutBlocker,.wrongBlock,.withBlocker,.wrongPassRate]' <<<"$m")" '[1,1,0,null]'

# A review with no verdict is neither: it would not be approved, and it is
# counted on its own.
verdicts "$TMP/b" pass inconclusive block block  pass pass
m=$(review_eval_approve_metrics "$TMP/sample.json" "$TMP/b" all)
eq "no verdict is not a wrong pass" "$(jq -c '[.wrongPass,.inconclusive]' <<<"$m")" '[1,1]'

# Confirmed by a second reviewer: a pass only when both passed.
verdicts "$TMP/c" block pass pass block  pass pass
m=$(review_eval_approve_metrics "$TMP/sample.json" "$TMP/a" tune "$TMP/c")
eq "a second reviewer's block removes a wrong pass" "$(jq -r .wrongPass <<<"$m")" 1
eq "a wrong pass both made stays" "$(jq -r .wrongPassRate <<<"$m")" 0.25
eq "the result names both runs" "$(jq -c '[.run,.confirm] | map(split("/")[-1])' <<<"$m")" '["a","c"]'
verdicts "$TMP/e" inconclusive block pass block  pass block
m=$(review_eval_approve_metrics "$TMP/sample.json" "$TMP/a" all "$TMP/e")
eq "a pass beside no verdict leaves the pair without one" "$(jq -c '[.inconclusive,.wrongPass]' <<<"$m")" '[1,1]'
m=$(review_eval_approve_metrics "$TMP/sample.json" "$TMP/a" all "$TMP/b")
eq "a block beside no verdict is still a block" "$(jq -c '[.inconclusive,.wrongPass]' <<<"$m")" '[0,1]'
verdicts "$TMP/d" pass pass pass pass  block pass
m=$(review_eval_approve_metrics "$TMP/sample.json" "$TMP/a" tune "$TMP/d")
eq "either reviewer's block on a clean review is a wrong block" "$(jq -r .wrongBlock <<<"$m")" 1

# A batch that is not data is refused, for either run.
verdicts "$TMP/missing" pass block pass - pass block
out=$(review_eval_approve_metrics "$TMP/sample.json" "$TMP/missing" all 2>&1); rc=$?
eq "a run with a missing result is not data" "$rc" 3
[[ "$out" == *RUN_INVALID* ]] && ok "it says RUN_INVALID" || fail "no RUN_INVALID ($out)"
out=$(review_eval_approve_metrics "$TMP/sample.json" "$TMP/a" all "$TMP/missing" 2>&1); rc=$?
eq "a confirming run with a missing result is not data" "$rc" 3
verdicts "$TMP/quota" inconclusive inconclusive pass block pass block
review_eval_approve_metrics "$TMP/sample.json" "$TMP/quota" all >/dev/null 2>&1; eq "a run with too many reviews without a verdict is not data" "$?" 3

# Command line.
out=$("$EVAL" approve-metrics --sample "$TMP/sample.json" --run "$TMP/a" --confirm "$TMP/c"); rc=$?
eq "approve-metrics exits 0" "$rc" 0
eq "it reports both splits" "$(jq -c '[.tune.wrongPass, .holdout.withoutBlocker]' <<<"$out")" '[1,1]'
"$EVAL" approve-metrics --sample "$TMP/sample.json" >/dev/null 2>&1; eq "approve-metrics without --run is a usage error" "$?" 2
"$EVAL" approve-metrics --sample "$TMP/sample.json" --run "$TMP/missing" >/dev/null 2>&1; eq "approve-metrics on a batch that is not data exits 3" "$?" 3

echo; echo "passed: $pass, failed: $errors"
[[ $errors -eq 0 ]]
