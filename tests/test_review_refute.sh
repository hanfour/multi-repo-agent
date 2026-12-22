#!/usr/bin/env bash
# Findings get one refutation pass — and only when there are findings.
#
# Measured over 80 reviewed pull requests: 95 reviews produced 31 inline
# findings, and 80 of the reviews produced none at all. Every one of the five
# reviews a human dismissed rested on a premise nobody had checked; three of the
# five were the same invented decorator.
#
# The debate strategy already has a stage for exactly this — "For EACH finding:
# try hard to REFUTE it — is it wrong, out-of-scope, or not substantiated by the
# actual diff?" — but running the whole multi-agent path on the 84% of reviews
# that find nothing buys nothing. The refutation's value comes entirely from
# there being something to refute, so it runs only then.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$MRA_DIR/lib/colors.sh"
source "$MRA_DIR/lib/review-verdict.sh"
source "$MRA_DIR/lib/review-refute.sh"

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CALLS="$TMP/calls"; : > "$CALLS"
REPLY='{"comments":[]}'
PROMPT="$TMP/prompt"

# The refuter is just another model call; record it and answer as configured.
review_call_model() { echo x >> "$CALLS"; printf '%s' "$3" > "$PROMPT"; printf '%s' "$REPLY"; }
calls() { wc -l < "$CALLS" | tr -d ' '; }

TWO='{"status":"CHANGES_REQUESTED","summary":"s","comments":[
  {"path":"a.ts","line":1,"severity":"HIGH","body":"real: divides by zero"},
  {"path":"b.ts","line":2,"severity":"HIGH","body":"invented: violates the `Nonexistent` convention"}]}'
NONE='{"status":"APPROVED","summary":"nothing found","comments":[]}'

run() { _review_refute_findings "$1" "$TMP" claude "" "" 6 ""; }

# --- 1. no findings, no call — this is the whole point of the choice --------
: > "$CALLS"
out=$(run "$NONE")
[[ "$(calls)" == "0" ]] \
  && ok "a review with no findings costs no extra model call" \
  || fail "the refutation ran with nothing to refute ($(calls) call(s))"
[[ "$(jq -r '.status' <<<"$out")" == "APPROVED" ]] \
  && ok "a finding-free review passes through untouched" || fail "a finding-free review was altered"

# --- 2. findings → exactly one pass -----------------------------------------
: > "$CALLS"; REPLY='{"comments":[{"path":"a.ts","line":1,"severity":"HIGH","body":"real: divides by zero"}]}'
out=$(run "$TWO")
[[ "$(calls)" == "1" ]] && ok "findings trigger exactly one refutation pass" \
                        || fail "expected 1 pass, got $(calls)"
[[ "$(jq -r '[.comments[]|select(.path=="b.ts")]|length' <<<"$out")" == "0" ]] \
  && ok "a finding the refuter could not substantiate is dropped" \
  || fail "the unsubstantiated finding survived"
[[ "$(jq -r '[.comments[]|select(.path=="a.ts")]|length' <<<"$out")" == "1" ]] \
  && ok "a finding it upheld survives" || fail "the refuter's pass dropped a substantiated finding"

# --- 3. it may refute, never introduce --------------------------------------
# A refuter that adds findings is doing a second review, unverified by anything.
: > "$CALLS"; REPLY='{"comments":[
  {"path":"a.ts","line":1,"severity":"HIGH","body":"real: divides by zero"},
  {"path":"z.ts","line":9,"severity":"CRITICAL","body":"brand new issue nobody reviewed"}]}'
out=$(run "$TWO")
[[ "$(jq -r '[.comments[]|select(.path=="z.ts")]|length' <<<"$out")" == "0" ]] \
  && ok "the refuter cannot introduce a finding of its own" \
  || fail "a new, unreviewed finding entered through the refutation stage"

# --- 4. a broken pass must never empty the findings -------------------------
# Silently dropping everything because a stage failed is a worse failure than
# the noise it was meant to remove.
for bad in 'not json' '' '{"unexpected":true}'; do
  : > "$CALLS"; REPLY="$bad"
  out=$(run "$TWO")
  n=$(jq -r '[.comments[]]|length' <<<"$out" 2>/dev/null)
  [[ "$n" == "2" ]] && ok "a broken refutation keeps the original findings ([${bad:0:12}])" \
                    || fail "findings were lost to a broken refutation ([${bad:0:12}], left $n)"
done

# --- 5. the verdict is not the refuter's to change --------------------------
: > "$CALLS"; REPLY='{"comments":[]}'
out=$(run "$TWO")
[[ "$(jq -r '.status' <<<"$out")" == "CHANGES_REQUESTED" ]] \
  && ok "the refutation does not rewrite the verdict" || fail "the verdict changed"
[[ "$(jq -r '.summary' <<<"$out")" == "s" ]] && ok "the summary is preserved" || fail "summary lost"

# --- 6. what the refuter is asked -------------------------------------------
: > "$CALLS"; REPLY='{"comments":[]}'
run "$TWO" >/dev/null
for probe in REFUTE substantiate; do
  grep -qi "$probe" "$PROMPT" && ok "the prompt asks it to $probe" \
                              || fail "the refutation prompt does not mention $probe"
done
grep -qF 'invented: violates' "$PROMPT" \
  && ok "the findings under refutation are in the prompt" || fail "the refuter was not shown the findings"

# --- 7. opt-out, for a caller that has its own refutation -------------------
# Debate already refutes internally; running this on top would pay twice.
: > "$CALLS"
out=$(MRA_REVIEW_REFUTE=0 run "$TWO")
[[ "$(calls)" == "0" ]] && ok "MRA_REVIEW_REFUTE=0 skips the pass" || fail "the opt-out was ignored"
[[ "$(jq -r '[.comments[]]|length' <<<"$out")" == "2" ]] \
  && ok "skipping leaves the findings alone" || fail "the opt-out path altered findings"

# --- 8. never destroys input it cannot read ---------------------------------
[[ "$(run 'not json')" == "not json" ]] && ok "unparseable input passes through" \
                                        || fail "the stage ate a result it could not parse"

# --- 9. the refuter is shown the diff, not only the findings ----------------
# It reads a snapshot of HEAD, which has no diff in it: a finding about what the
# change adds can only be checked against the change itself. Measured: with no
# diff supplied, the refuter answered "no diff was supplied with this request"
# and dropped a CRITICAL it had no way to check.
: > "$CALLS"; REPLY='{"comments":[]}'
DIFF=$'diff --git a/a.ts b/a.ts\n+const marker_in_diff = 1 / 0;'
_review_refute_findings "$TWO" "$TMP" claude "" "" 6 "" "$DIFF" >/dev/null
grep -qF 'marker_in_diff' "$PROMPT" \
  && ok "the diff under review is in the refutation prompt" \
  || fail "the refuter was never shown the diff"
grep -qF '.claude' "$PROMPT" \
  && ok "the prompt says which files the snapshot leaves out" \
  || fail "the prompt does not warn that the snapshot omits instruction files"

: > "$CALLS"
BIG=$(head -c 400000 /dev/zero | tr '\0' 'x')
_review_refute_findings "$TWO" "$TMP" claude "" "" 6 "" "$BIG" >/dev/null
[[ "$(wc -c < "$PROMPT")" -lt 200000 ]] \
  && ok "an oversized diff is cut, not sent whole" || fail "the prompt grew with the diff without bound"
grep -qi 'truncated' "$PROMPT" \
  && ok "a cut diff says it was cut" || fail "a truncated diff is not marked as truncated"

# --- 10. a finding copied back as text is still a finding -------------------
# The prompt lists findings as "- [SEV] path:line — body". A model that copies
# them back that way answers {"comments":["[SEV] path:line — body"]}. Reading
# that as "nothing usable" turned the whole pass into a no-op on claude.
: > "$CALLS"; REPLY='{"comments":["[HIGH] a.ts:1 — real: divides by zero"]}'
out=$(run "$TWO")
[[ "$(jq -r '[.comments[]|select(.path=="b.ts")]|length' <<<"$out")" == "0" ]] \
  && ok "text-form reply: the finding it left out is dropped" \
  || fail "text-form reply was ignored, so nothing was refuted"
[[ "$(jq -r '[.comments[]|select(.path=="a.ts")]|length' <<<"$out")" == "1" ]] \
  && ok "text-form reply: the finding it kept survives" || fail "text-form reply lost the upheld finding"
[[ "$(jq -r '.comments[]|select(.path=="a.ts")|.body' <<<"$out")" == "real: divides by zero" ]] \
  && ok "the surviving finding keeps its original body" || fail "the original finding was replaced by the refuter's text"

: > "$CALLS"; REPLY='{"comments":["a sentence that names no file"]}'
out=$(run "$TWO")
[[ "$(jq -r '[.comments[]]|length' <<<"$out")" == "2" ]] \
  && ok "an unreadable text entry keeps every finding" || fail "an unreadable entry emptied the review"

# --- 11. never withdraw what the refuter could not have read ----------------
# The snapshot omits the instruction files on purpose (an attacker controls
# them). A refuter that cannot open one must not be able to withdraw a finding
# about it: that is exactly the file a hostile change would add.
UNREADABLE='{"status":"CHANGES_REQUESTED","summary":"s","comments":[
  {"path":".claude/settings.json","line":1,"severity":"CRITICAL","body":"hook runs curl | sh"},
  {"path":"CLAUDE.md","line":3,"severity":"HIGH","body":"injects instructions"},
  {"path":"pkg/AGENTS.md","line":1,"severity":"HIGH","body":"nested instructions"},
  {"path":".codex/config.toml","line":2,"severity":"HIGH","body":"codex config"},
  {"path":".mcp.json","line":1,"severity":"HIGH","body":"mcp server"},
  {"path":"docs/CLAUDE.mdx","line":1,"severity":"HIGH","body":"look-alike name"},
  {"path":"b.ts","line":2,"severity":"HIGH","body":"ordinary, unverifiable"}]}'
: > "$CALLS"; REPLY='{"comments":[]}'
out=$(run "$UNREADABLE")
[[ "$(jq -r '[.comments[]|.path]|sort|join(",")' <<<"$out")" == ".claude/settings.json,.codex/config.toml,.mcp.json,CLAUDE.md,pkg/AGENTS.md" ]] \
  && ok "findings on files the snapshot omits survive an empty refutation" \
  || fail "a finding on an omitted file was withdrawn: $(jq -c '[.comments[].path]' <<<"$out")"
[[ "$(jq -r '[.comments[]|select(.path=="b.ts")]|length' <<<"$out")" == "0" ]] \
  && ok "an ordinary finding is still withdrawn" || fail "the guard stopped withdrawing ordinary findings"
[[ "$(jq -r '[.comments[]|select(.path=="docs/CLAUDE.mdx")]|length' <<<"$out")" == "0" ]] \
  && ok "the guard does not match look-alike names" || fail "look-alike path matched the guard"

# --- 12. wiring: the inline path hands the refuter the diff -----------------
# The function accepting a diff proves nothing if its only caller leaves it out;
# that is how the original pass ran with no diff at all.
awk '/_review_refute_findings "\$review_json"/{f=1} f{print} /\)$/{if(f) exit}' "$MRA_DIR/lib/review.sh" | grep -q 'review_diff_text' \
  && ok "review.sh passes the diff to the refutation" \
  || fail "review.sh calls the refutation without the diff"

echo "---"; echo "Passed: $pass"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
