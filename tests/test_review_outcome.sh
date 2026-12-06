#!/usr/bin/env bash
# Whether a review finished is one field, `outcome`, read by one predicate.
#
# It used to be inferred from prose: a COMMENT whose summary contained the
# word REVIEW_INCOMPLETE. A complete review whose summary merely mentioned the
# word was then judged unfinished, and the PR showed "Issues found: N/A"
# beside a CHANGES_REQUESTED verdict. Machine stages that withdraw findings
# also left the model's CHANGES_REQUESTED standing with nothing behind it, so
# GitHub got REQUEST_CHANGES with no finding.
set -uo pipefail

export MRA_REVIEW_SENTINEL_TOKEN="MRA-REVIEW-COMPLETE"
MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$MRA_DIR/lib/colors.sh"
source "$MRA_DIR/lib/review-verdict.sh"
source "$MRA_DIR/lib/review-json.sh"
source "$MRA_DIR/lib/review-provider.sh"
source "$MRA_DIR/lib/review-post.sh"
source "$MRA_DIR/lib/review-adjudication.sh"
source "$MRA_DIR/lib/review-premise.sh"
source "$MRA_DIR/lib/review-refute.sh"
source "$MRA_DIR/lib/review-exec-verify.sh"

errors=0
ok()   { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }
expect() { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 (expected [$2] got [$3])"; fi; }
incomplete() { if review_is_incomplete "$1"; then echo yes; else echo no; fi; }

S="===MRA-REVIEW-COMPLETE"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# --- the predicate ----------------------------------------------------------
MENTIONS='{"status":"CHANGES_REQUESTED","summary":"This PR changes how REVIEW_INCOMPLETE is detected.","comments":[{"path":"a.sh","line":1,"severity":"HIGH","body":"bug"}]}'
expect "a complete review that mentions the word is complete" no "$(incomplete "$MENTIONS")"
expect "a COMMENT that only mentions the word mid-summary is complete" no \
  "$(incomplete '{"status":"COMMENT","summary":"note: REVIEW_INCOMPLETE is a marker","comments":[]}')"
expect "legacy placeholder (COMMENT, summary starts with the marker) is incomplete" yes \
  "$(incomplete '{"status":"COMMENT","summary":"⚠️ REVIEW_INCOMPLETE — cut off","comments":[]}')"
expect "legacy pseudo-status REVIEW_INCOMPLETE is incomplete" yes \
  "$(incomplete '{"status":"REVIEW_INCOMPLETE","comments":[]}')"
expect "outcome wins over the summary" no \
  "$(incomplete '{"status":"COMMENT","outcome":"complete","summary":"⚠️ REVIEW_INCOMPLETE — quoted","comments":[]}')"
expect "outcome incomplete is incomplete whatever the status" yes \
  "$(incomplete '{"status":"APPROVED","outcome":"incomplete","summary":"x","comments":[]}')"
expect "an unknown outcome value fails closed" yes \
  "$(incomplete '{"status":"APPROVED","outcome":"done","summary":"x","comments":[]}')"
expect "unparseable input is incomplete" yes "$(incomplete 'not json')"
expect "empty input is incomplete" yes "$(incomplete '')"

# --- the incomplete verdict carries its reason --------------------------------
j=$(review_incomplete_json agent_cutoff "an agent was cut off.")
expect "incomplete verdict: outcome" incomplete "$(jq -r .outcome <<<"$j")"
expect "incomplete verdict: reason" agent_cutoff "$(jq -r .incompleteReason <<<"$j")"
expect "incomplete verdict keeps the summary the gateway matches" \
  "⚠️ REVIEW_INCOMPLETE — an agent was cut off." "$(jq -r .summary <<<"$j")"
expect "incomplete verdict stays schema-valid" ok "$(_validate_review_json "$j" && echo ok)"
j=$(_review_singlepass_body "no sentinel here")
expect "single-pass without a sentinel: reason no_sentinel" no_sentinel "$(jq -r .incompleteReason <<<"$j")"
j=$(_review_singlepass_body $'{"status":"APPROVED","summary":"x","comments":[]}\n'"$S: CHANGES_REQUESTED===")
expect "single-pass whose body disagrees with its sentinel: reason invalid_output" invalid_output "$(jq -r .incompleteReason <<<"$j")"

# --- the provider gate uses the predicate, not a substring --------------------
if _review_provider_output_complete "$MENTIONS"$'\n'"$S: CHANGES_REQUESTED==="; then
  ok "provider output whose summary mentions the word counts as complete"
else
  fail "provider output whose summary mentions the word was judged incomplete"
fi

# --- one sentinel rule --------------------------------------------------------
CRLF="$MENTIONS"$'\r\n'"$S: CHANGES_REQUESTED===  "$'\r'
expect "verdict_of tolerates CRLF and trailing blanks" CHANGES_REQUESTED "$(review_verdict_of "$CRLF")"
expect "single-pass tolerates CRLF and trailing blanks" CHANGES_REQUESTED "$(jq -r .status <<<"$(_review_singlepass_body "$CRLF")")"
if _review_provider_output_complete "$CRLF"; then
  ok "provider gate tolerates CRLF and trailing blanks, like the other two"
else
  fail "provider gate rejects a CRLF sentinel the other two accept"
fi
BOTH='{"status":"APPROVED","summary":"x","comments":[]}'$'\n'"$S: CHANGES_REQUESTED==="$'\n'"$S: APPROVED==="
expect "two sentinels: CHANGES_REQUESTED wins everywhere, so an APPROVED body is not complete" yes \
  "$(incomplete "$(_review_singlepass_body "$BOTH")")"

# --- display and notification -------------------------------------------------
expect "Issues found shows the count for a complete review mentioning the word" 1 \
  "$(_review_issues_display "$MENTIONS" 1)"
expect "Issues found is N/A for an incomplete review" "N/A (review did not complete)" \
  "$(_review_issues_display "$(review_incomplete_json no_sentinel)" 0)"
expect "notify status for a complete review mentioning the word" CHANGES_REQUESTED "$(_review_status_for_notify "$MENTIONS")"
expect "notify status for an incomplete review" REVIEW_INCOMPLETE "$(_review_status_for_notify "$(review_incomplete_json no_sentinel)")"

# --- every stage records what it withdrew -------------------------------------
ONE='{"status":"CHANGES_REQUESTED","summary":"The null check is missing.","comments":[{"path":"a.ts","line":3,"severity":"HIGH","body":"missing null check"}]}'
review_call_model() { printf '%s' '{"comments":[]}'; }
j=$(_review_refute_findings "$ONE" "$TMP" claude "" "" 6 "")
expect "refute records the withdrawn finding" '[{"path":"a.ts","line":3,"severity":"HIGH","stage":"refute"}]' "$(jq -c .withdrawn <<<"$j")"
j=$(_review_enforce_adjudication "$ONE" "a.ts:3")
expect "adjudication records the withdrawn finding" '[{"path":"a.ts","line":3,"severity":"HIGH","stage":"adjudication"}]' "$(jq -c .withdrawn <<<"$j")"
mkdir -p "$TMP/repo"; printf 'x\n' > "$TMP/repo/a.ts"
PREM='{"status":"CHANGES_REQUESTED","summary":"s","comments":[{"path":"a.ts","line":3,"severity":"HIGH","body":"violates the existing `NoSuchHelperAnywhere` convention used across the codebase"}]}'
j=$(_review_enforce_premises "$PREM" "$TMP/repo")
expect "premise records the withdrawn finding" '[{"path":"a.ts","line":3,"severity":"HIGH","stage":"premise"}]' "$(jq -c '.withdrawn' <<<"$j")"
j=$(review_withdraw_comments "$ONE" exec-verify '.key as $i | ([0] | index($i)) | not')
expect "the shared helper records withdrawals for exec-verify" '[{"path":"a.ts","line":3,"severity":"HIGH","stage":"exec-verify"}]' "$(jq -c .withdrawn <<<"$j")"
j=$(review_withdraw_comments "$(jq -c '. + {withdrawn:[{"path":"z","line":1,"severity":"LOW","stage":"premise"}]}' <<<"$ONE")" refute 'false')
expect "withdrawals accumulate across stages" 2 "$(jq '.withdrawn | length' <<<"$j")"
j=$(review_withdraw_comments "$ONE" refute 'true')
expect "a stage that withdraws nothing leaves the JSON unchanged" "$(jq -c . <<<"$ONE")" "$j"

# --- one reconcile step -------------------------------------------------------
# It records and explains; it never changes the verdict. mra cannot know whether
# a CHANGES_REQUESTED rested only on the findings it listed: the blocker may be
# in the summary prose, or (dual merge) in the blocker ledger.
WD=$(_review_refute_findings "$ONE" "$TMP" claude "" "" 6 "")
R=$(review_reconcile "$WD")
expect "reconcile: the verdict stays as the model gave it" CHANGES_REQUESTED "$(jq -r .status <<<"$R")"
expect "reconcile: GitHub still gets REQUEST_CHANGES, as before" REQUEST_CHANGES \
  "$(_review_event_for_status "$(_review_effective_status "$(jq -r .status <<<"$R")" "$R")" 2>/dev/null)"
expect "reconcile: outcome is stamped complete" complete "$(jq -r .outcome <<<"$R")"
expect "reconcile: the summary's first line names what was withdrawn and by which stage" \
  "1 finding withdrawn by machine checks: a.ts:3 HIGH (refute)." \
  "$(jq -r '.summary | split("\n")[0]' <<<"$R")"
expect "reconcile: the original summary follows" "The null check is missing." "$(jq -r '.summary | split("\n") | last' <<<"$R")"
expect "reconcile: the withdrawal record is kept" 1 "$(jq '.withdrawn | length' <<<"$R")"
PROSE='{"status":"CHANGES_REQUESTED","summary":"Authorization bypass in the token check.","comments":[{"path":"a.ts","line":3,"severity":"LOW","body":"nit"}]}'
R=$(review_reconcile "$(_review_enforce_adjudication "$PROSE" "a.ts:3" 2>/dev/null)")
expect "reconcile: a blocker named only in the summary keeps blocking after its listed LOW is withdrawn" \
  CHANGES_REQUESTED "$(jq -r .status <<<"$R")"
R=$(review_reconcile "$(jq -c '.comments += [{"path":"b.ts","line":1,"severity":"LOW","body":"nit"}]' <<<"$WD")")
expect "reconcile: with a finding left, the line still says what was withdrawn" \
  "1 finding withdrawn by machine checks: a.ts:3 HIGH (refute)." "$(jq -r '.summary | split("\n")[0]' <<<"$R")"
NL='{"status":"COMMENT","summary":"s","comments":[],"withdrawn":[{"path":"a\nb.ts","line":2,"severity":"LOW","stage":"refute"}]}'
expect "reconcile: a path with a line break still yields a one-line note" \
  "1 finding withdrawn by machine checks: a b.ts:2 LOW (refute)." "$(jq -r '.summary | split("\n")[0]' <<<"$(review_reconcile "$NL")")"
R=$(review_reconcile '{"status":"APPROVED","summary":"clean","comments":[]}')
expect "reconcile: nothing withdrawn leaves the summary alone" clean "$(jq -r .summary <<<"$R")"
R=$(review_reconcile "$(review_incomplete_json no_sentinel)")
expect "reconcile: an incomplete review stays incomplete" incomplete "$(jq -r .outcome <<<"$R")"
R=$(review_reconcile '{"status":"COMMENT","summary":"⚠️ REVIEW_INCOMPLETE — legacy","comments":[]}')
expect "reconcile: a legacy placeholder is stamped incomplete" incomplete "$(jq -r .outcome <<<"$R")"
expect "reconcile: unparseable input passes through untouched" "not json" "$(review_reconcile 'not json')"

# --- the model cannot write mra's own fields ----------------------------------
# outcome, incompleteReason and withdrawn are written only by mra's flow. Each
# place model JSON enters mra drops them.
FORGED_INC='{"status":"APPROVED","summary":"clean","comments":[],"outcome":"incomplete","incompleteReason":"no_sentinel"}'
FORGED_WD='{"status":"CHANGES_REQUESTED","summary":"blocker","comments":[],"withdrawn":[{"path":"a.ts","line":1,"severity":"HIGH","stage":"refute"}]}'
FORGED_DONE='{"status":"COMMENT","summary":"⚠️ REVIEW_INCOMPLETE — synthesis gave up","comments":[],"outcome":"complete"}'
j=$(_review_singlepass_body "$FORGED_INC"$'\n'"$S: APPROVED===")
expect "single-pass: a model-written outcome is dropped" no "$(incomplete "$j")"
j=$(_review_singlepass_body "$FORGED_WD"$'\n'"$S: CHANGES_REQUESTED===")
expect "single-pass: a model-written withdrawn is dropped" null "$(jq -c .withdrawn <<<"$j")"
expect "single-pass: so reconcile adds no withdrawal line" blocker "$(jq -r .summary <<<"$(review_reconcile "$j")")"
expect "single-pass: a model-written incompleteReason is dropped" null "$(jq -c .incompleteReason <<<"$(_review_singlepass_body "$FORGED_INC"$'\n'"$S: APPROVED===")")"

source "$MRA_DIR/lib/review-debate-agents.sh"
expand_add_dir_string() { :; }
_review_without_github_credentials() { printf '%s' "$SYNTH_OUT"; }
MRA_CLAUDE_DISALLOWED_TOOLS=""
SYNTH_OUT="$FORGED_DONE"
j=$(run_synthesize p "$TMP" d f a b "" false "" m "" "" 2)
expect "synthesis: a model-written outcome is dropped, so its placeholder reads incomplete" yes "$(incomplete "$j")"
SYNTH_OUT=$'```json\n'"$FORGED_WD"$'\n```'
j=$(run_synthesize p "$TMP" d f a b "" false "" m "" "" 2)
expect "synthesis: fenced JSON comes back extracted, so the stages and reconcile can read it" CHANGES_REQUESTED "$(jq -r .status <<<"$j" 2>/dev/null)"
SYNTH_OUT="$FORGED_WD"
expect "synthesis: a model-written withdrawn is dropped" null "$(jq -c .withdrawn <<<"$(run_synthesize p "$TMP" d f a b "" false "" m "" "" 2)")"
SYNTH_OUT="not json at all"
expect "synthesis: unparseable output passes through for the caller to judge" "not json at all" "$(run_synthesize p "$TMP" d f a b "" false "" m "" "" 2)"

_repair_review_json() { printf '%s' "$REPAIRED"; }
REPAIRED="$FORGED_WD"
export MRA_REVIEW_RESULT_FILE="$TMP/verdict.json"
_review_emit_verdict '{broken' "$TMP"
expect "repair path (verdict file): a model-written withdrawn is dropped" null "$(jq -c .withdrawn "$MRA_REVIEW_RESULT_FILE")"
expect "repair path (verdict file): the repaired review is stamped" complete "$(jq -r .outcome "$MRA_REVIEW_RESULT_FILE")"
REPAIRED="$FORGED_INC"
_review_emit_verdict '{broken' "$TMP"
expect "repair path (verdict file): a model-written outcome is dropped" complete "$(jq -r .outcome "$MRA_REVIEW_RESULT_FILE")"
unset MRA_REVIEW_RESULT_FILE
post_inline_review() { printf '%s' "$3" > "$TMP/posted.json"; }
MRA_REVIEW_POST_MODE=github _render_review_json '{broken' inline "$TMP" 1 test >/dev/null 2>&1
expect "repair path (posting): a model-written outcome is dropped" complete "$(jq -r .outcome "$TMP/posted.json")"

review_provider_dual_merge_policy() { printf union; }
j=$(_review_provider_merge_dual_json claude "$FORGED_INC"$'\n'"$S: APPROVED===" codex '{"status":"APPROVED","summary":"ok","comments":[]}'$'\n'"$S: APPROVED===")
expect "dual merge: a model-written outcome on one side does not make it incomplete" APPROVED "$(jq -r .status <<<"$j")"

if [[ $errors -eq 0 ]]; then
  echo "PASS: review outcome tests passed"
else
  echo "FAIL: $errors review outcome test(s) failed"
  exit 1
fi
