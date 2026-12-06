#!/usr/bin/env bash
# Shared review verdict contract, used by BOTH the debate path
# (lib/review-debate.sh) and the single-pass path (lib/review.sh). Kept in one
# place so a review can never be judged complete by two different rules.

# The sentinel a completed review ends its output with:
#   ===MRA-REVIEW-COMPLETE-<nonce>: APPROVED===
#   ===MRA-REVIEW-COMPLETE-<nonce>: CHANGES_REQUESTED===
# Absence == the review did not finish (cutoff/failure), never an approval.
#
# The token carries a nonce minted once per process. A constant token is fully
# predictable from this (public) source, so a diff could simply contain a line
# spelling a valid sentinel and rely on the reviewing model quoting it back —
# turning content under review into a forged verdict (GHSA-5gjm-rqvq-f877).
# The nonce is generated after the diff was authored and never leaves this
# process except inside the prompt, so diff content cannot spell it.
#
# Anchoring alone (GHSA-vj6f-5fw7-p56f) is not enough: once the sentinel must
# occupy a whole line, injected content can still supply a whole line. Only an
# unpredictable token removes the forgery primitive.
_mra_review_mint_nonce() {
  local n=""
  if command -v openssl >/dev/null 2>&1; then
    n=$(openssl rand -hex 8 2>/dev/null)
  fi
  if [[ ! "$n" =~ ^[0-9a-f]{16}$ && -r /dev/urandom ]]; then
    n=$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -dc '0-9a-f')
  fi
  if [[ ! "$n" =~ ^[0-9a-f]{16}$ ]]; then
    # Last resort: bash's own PRNG. Weaker than urandom, but it still delivers
    # the one property required here — unpredictability from diff content.
    n=$(printf '%04x%04x%04x%04x' "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM")
  fi
  printf '%s' "$n"
}

# Deliberately overridable: tests pin it to spell sentinels literally, and an
# operator debugging a transcript can do the same. It is NOT exported, so a
# nested `mra` process mints its own.
MRA_REVIEW_SENTINEL_TOKEN="${MRA_REVIEW_SENTINEL_TOKEN:-MRA-REVIEW-COMPLETE-$(_mra_review_mint_nonce)}"

# The one rule for a sentinel line: a WHOLE line that IS the sentinel,
# tolerating surrounding and internal whitespace (CRLF included, since \r is
# whitespace). $1 is the verdict part as an ERE (APPROVED, CHANGES_REQUESTED,
# or an alternation of both). review_verdict_of reads a verdict with it and
# _review_singlepass_body strips sentinel lines with it, so no two places can
# disagree on whether a review declared a verdict.
_review_sentinel_line_re() {
  printf '^[[:space:]]*===%s:[[:space:]]*%s[[:space:]]*===[[:space:]]*$' "$MRA_REVIEW_SENTINEL_TOKEN" "$1"
}

# Extract a declared verdict from arbitrary review text: APPROVED |
# CHANGES_REQUESTED | NONE. CHANGES_REQUESTED wins if both appear.
#
# A bare substring match treated any output that merely QUOTED the sentinel as
# a declared verdict, so an agent that echoed the sentinel out of the diff and
# was then cut off by max-turns — never stating a verdict of its own — was read
# as APPROVED. With both debate agents cut off that way, _debate_assess
# returned APPROVE: a false green in the mechanism built to prevent false
# greens (GHSA-vj6f-5fw7-p56f).
review_verdict_of() {
  printf '%s\n' "$1" | awk \
    -v cr_re="$(_review_sentinel_line_re CHANGES_REQUESTED)" \
    -v ap_re="$(_review_sentinel_line_re APPROVED)" '
    $0 ~ cr_re { cr = 1 }
    $0 ~ ap_re { ap = 1 }
    END {
      if (cr)      print "CHANGES_REQUESTED"
      else if (ap) print "APPROVED"
      else         print "NONE"
    }
  '
}

# Whether a review finished is the `outcome` field: "complete" or
# "incomplete". An incomplete review also carries `incompleteReason`, one of:
#   no_sentinel          the model's output was empty or ended without a
#                        completion sentinel (cutoff, failed call)
#   invalid_output       output arrived but was not a valid review, or its
#                        status disagreed with its sentinel
#   agent_cutoff         a debate analysis agent or pass did not finish
#   verifier_incomplete  the debate's adversarial approval verifier did not finish
#   personas_all_failed  every persona failed, so there was nothing to synthesize
#   synth_invalid        persona synthesis produced no valid review
#   provider_failed      the analysis command itself failed
MRA_REVIEW_INCOMPLETE_REASONS="no_sentinel invalid_output agent_cutoff verifier_incomplete personas_all_failed synth_invalid provider_failed"

# The predicate, as a jq definition so jq programs (the dual-provider merge)
# use the same one. JSON written before `outcome` existed has no such field;
# for it, and only for it, the old placeholder shape still reads incomplete:
# the pseudo-status REVIEW_INCOMPLETE, or a COMMENT whose summary STARTS with
# the marker. Matching the marker anywhere in the summary judged a complete
# review that merely mentioned the word to be unfinished.
MRA_REVIEW_OUTCOME_JQ='
def review_is_incomplete:
  if type != "object" then true
  elif has("outcome") then .outcome != "complete"
  else .status == "REVIEW_INCOMPLETE"
    or (.status == "COMMENT"
        and ((.summary // "") | type == "string"
             and (startswith("⚠️ REVIEW_INCOMPLETE") or startswith("REVIEW_INCOMPLETE"))))
  end;'

# review_is_incomplete <review-json>: success when the review did not finish.
# Unparseable or empty input did not finish either.
review_is_incomplete() {
  local verdict
  verdict=$(printf '%s' "$1" | jq -r "${MRA_REVIEW_OUTCOME_JQ} review_is_incomplete" 2>/dev/null) || return 0
  [[ "$verdict" != "false" ]]
}

# The canonical neutral "review did not complete" verdict as ONE JSON object.
# $1 = reason code (see MRA_REVIEW_INCOMPLETE_REASONS); $2 = optional full
# reason clause (already past "⚠️ REVIEW_INCOMPLETE — "). The summary keeps
# that prefix because callers that predate `outcome` match it.
# status COMMENT + empty comments => the approve gate passes it through, never
# APPROVE. jq -n builds it so the reason is safely escaped.
review_incomplete_json() {
  local code="$1"
  local reason="${2:-the single-pass review did not emit a completion sentinel (likely a max-turns cutoff or a failed call). This is NOT an approval; re-run or review manually.}"
  if [[ " $MRA_REVIEW_INCOMPLETE_REASONS " != *" $code "* ]]; then
    printf 'review_incomplete_json: unknown reason %q\n' "$code" >&2
    return 1
  fi
  jq -cn --arg s "⚠️ REVIEW_INCOMPLETE — ${reason}" --arg code "$code" \
    '{status:"COMMENT", summary:$s, comments:[], outcome:"incomplete", incompleteReason:$code}'
}

# review_withdraw_comments <review-json> <stage> <keep-expr> [jq args...]
# The one way a machine stage removes findings. <keep-expr> is evaluated
# against each {key: index, value: comment} entry and is true for findings
# that stay. What it removes is appended to `withdrawn` as
# {path, line, severity, stage}, so review_reconcile can tell a verdict whose
# findings were taken away from one that never itemised any. Input that
# withdraws nothing comes back unchanged. Extra jq args (--argjson ...) bind
# variables <keep-expr> uses.
review_withdraw_comments() {
  local review_json="$1" stage="$2" keep="$3"
  shift 3
  printf '%s' "$review_json" | jq -c --arg stage "$stage" "$@" "
    [(.comments // []) | to_entries[] | {keep: ($keep), comment: .value}] as \$split
    | [\$split[] | select(.keep | not) | .comment | {path, line, severity, stage: \$stage}] as \$gone
    | if (\$gone | length) == 0 then .
      else .comments = [\$split[] | select(.keep) | .comment]
        | .withdrawn = ((if (.withdrawn | type) == \"array\" then .withdrawn else [] end) + \$gone)
      end"
}

# review_reconcile <review-json>: the one step between the machine stages and
# every consumer of the verdict. It stamps `outcome`, and when the stages
# withdrew every finding of a CHANGES_REQUESTED review it lowers the status to
# COMMENT and says so in the summary's first line. Without this, GitHub got
# REQUEST_CHANGES with no finding and a summary describing the withdrawn one.
# COMMENT, not APPROVED: a CHANGES_REQUESTED review may keep its blocker in
# the summary prose (see _review_effective_status). A CHANGES_REQUESTED with
# no findings and nothing withdrawn is left blocking for the same reason.
# Unparseable input is returned untouched.
review_reconcile() {
  local review_json="$1"
  printf '%s' "$review_json" | jq -e 'type == "object"' >/dev/null 2>&1 || { printf '%s' "$review_json"; return 0; }
  printf '%s' "$review_json" | jq -c "${MRA_REVIEW_OUTCOME_JQ}"'
    (if review_is_incomplete then "incomplete" else "complete" end) as $outcome
    | (if (.withdrawn | type) == "array" then .withdrawn else [] end) as $gone
    | .outcome = $outcome
    | if $outcome == "complete" and .status == "CHANGES_REQUESTED"
         and ((.comments // []) | length) == 0 and ($gone | length) > 0
      then .status = "COMMENT"
        | .summary = ("\($gone | length) finding\(if ($gone | length) == 1 then "" else "s" end) withdrawn by machine checks ("
            + ($gone | group_by(.stage) | map("\(.[0].stage): \(length)") | join(", "))
            + "), so the verdict is COMMENT instead of CHANGES_REQUESTED.\n\n" + (.summary // ""))
      else . end'
}
