#!/usr/bin/env bash
# Which ways of reviewing have been measured well enough for an approve to rest
# on them.
#
# An approve used to depend on the provider's name. What it should depend on is
# a measurement: this provider, with this model, running this review code,
# passed few enough pull requests that had something to block. This file keeps
# that record and tells the caller which records still describe the mra that is
# running.
#
# A record stops counting the moment the reviewer it measured is no longer the
# one running: another model, another reasoning effort, or a change to any file
# that decides what a review says.

review_qualification_file() { printf '%s' "${MRA_REVIEW_QUALIFICATIONS:-$HOME/.mra/review-qualifications.json}"; }

_review_sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# review_reviewer_fingerprint [mra-dir] → one hash over everything that decides
# what a review says and that this process can see:
#   - the review code, the personas and the review rules. The evaluation and
#     this file are left out: they measure the reviewer and are not part of it.
#   - the MRA_REVIEW_* settings in the environment. A batch run with, say,
#     MRA_REVIEW_REFUTE=1 measured a reviewer that production does not run.
#     The evaluation's own settings and MRA_REVIEW_WHY, which the evaluation
#     removes from every review, are left out.
#   - the review section of the configuration, except the model and effort,
#     which a record compares on their own.
# What the caller passes with one review and not with describe is not seen.
review_reviewer_fingerprint() {
  local dir="${1:-$MRA_DIR}" sum
  sum=$( cd "$dir" 2>/dev/null && {
      { find lib -maxdepth 1 -type f -name 'review*.sh' ! -name review-eval.sh ! -name review-qualification.sh -print0
        find agents/personas agents/review-rules -type f -print0 2>/dev/null
      } | LC_ALL=C sort -z | xargs -0 sh -c 'for f; do printf "%s\n" "$f"; cat "$f"; done' sh
      printf '\nenvironment\n'
      env | LC_ALL=C grep '^MRA_REVIEW_' | LC_ALL=C grep -Ev '^MRA_REVIEW_(EVAL_[A-Z_]*|QUALIFICATIONS|WHY)=' | LC_ALL=C sort
      printf '\nconfiguration\n'
      jq -cS '.review // {} | del(.models, .codexReasoningEffort)' "${MRA_CONFIG:-/nonexistent}" 2>/dev/null || true
    } | _review_sha256 ) || return 1
  sum="${sum%% *}"
  [[ "$sum" =~ ^[0-9a-f]{64}$ ]] && printf '%s' "$sum"
}

# review_reviewer_setting <provider> → {"provider","model","effort"}: what a
# review on that provider runs with under the current configuration.
review_reviewer_setting() {
  local provider="$1" model effort=""
  model=$(review_provider_effective_model "$provider" "" false)
  [[ "$provider" == "codex" ]] && effort=$(review_provider_codex_reasoning_effort)
  jq -cn --arg p "$provider" --arg m "$model" --arg e "$effort" \
    '{provider: $p, model: (if $m == "" then null else $m end), effort: (if $e == "" then null else $e end)}'
}

# review_qualification_describe: the capabilities document on stdin, with two
# things added.
#   reviewer         the fingerprint and each provider's setting.
#   approvalMethods  [{primary, confirm}], only when the operator keeps a
#                    qualification file: the qualified records that describe
#                    this reviewer. Without the file the field is absent and
#                    the caller keeps its own rule. A file that cannot be read
#                    gives an empty list: nothing is qualified.
review_qualification_describe() {
  local caps fp file records
  caps=$(cat)
  fp=$(review_reviewer_fingerprint) || fp=""
  caps=$(jq -c --arg fp "$fp" --argjson codex "$(review_reviewer_setting codex)" --argjson claude "$(review_reviewer_setting claude)" \
    '. + {reviewer: {fingerprint: (if $fp == "" then null else $fp end), settings: {codex: $codex, claude: $claude}}}' <<<"$caps") || return 1
  file=$(review_qualification_file)
  if [[ ! -e "$file" ]]; then printf '%s\n' "$caps"; return 0; fi
  if ! records=$(jq -ce 'select(.schema == "io.mra.review-qualification/v1") | .records | select(type == "array")' "$file" 2>/dev/null); then
    log_warn "could not read $file; reporting no qualified way of reviewing" "integration" >&2
    records='[]'
  fi
  # A record is listed only when every part of it can be read: a reviewer
  # whose model is not named (the provider's own default, which can change
  # without notice) describes no particular reviewer and is never listed.
  jq -c --argjson r "$records" '
    def named: type == "object" and (.provider | type == "string") and (.model | type == "string");
    .reviewer as $rv
    | . + {approvalMethods: ([ $r[]
        | select(type == "object" and (.method | type == "object"))
        | select(.qualified == true and ($rv.fingerprint | type == "string") and .fingerprint == $rv.fingerprint)
        | select((.method.primary | named) and .method.primary == $rv.settings[.method.primary.provider])
        | select(.method.confirm == null or ((.method.confirm | named) and .method.confirm == $rv.settings[.method.confirm.provider]))
        | {primary: .method.primary.provider, confirm: (if .method.confirm == null then null else .method.confirm.provider end)} ] | unique)}' <<<"$caps" 2>/dev/null \
    || { log_warn "could not read the records in $file; reporting no qualified way of reviewing" "integration" >&2
         jq -c '. + {approvalMethods: []}' <<<"$caps"; }
}

# _review_qualify_method <run-dir> <run-dir> → the method both batches were
# stamped with. `review-eval.sh run` writes method.json when it starts a batch.
_review_qualify_method() {
  local a="$1/method.json" b="$2/method.json"
  [[ -f "$a" && -f "$b" ]] || {
    echo "review-eval: $1 and $2 must both have a method.json. A batch gets one when 'run' starts it against an mra that reports its reviewer; a batch without one cannot say what it measured." >&2; return 1; }
  [[ "$(cd "$1" && pwd -P)" != "$(cd "$2" && pwd -P)" ]] || {
    echo "review-eval: $1 was given twice. Two passes are two batches: one batch counted twice says nothing about whether the result holds." >&2; return 1; }
  jq -ce --slurpfile b "$b" 'select(. == $b[0] and (.fingerprint | type == "string") and (.setting.provider | type == "string"))' "$a" 2>/dev/null || {
    echo "review-eval: $1 and $2 were run with different reviewers (model, effort or review code), so they are not two passes of one." >&2; return 1; }
  jq -e '.setting.model | type == "string"' "$a" >/dev/null 2>&1 || {
    echo "review-eval: $1 was run on the provider's default model, which is not named and can change without notice. Set review.models.<provider> and measure again." >&2; return 1; }
}

# review_qualify <sample> <max-wrong-pass-rate> <run> <run> [<confirm-run> <confirm-run>]
#   → the record, which is also written to the qualification file in place of
#     any earlier record for the same method.
# Qualified means: in both passes, on both splits, the share of reviews with
# an accepted finding that were passed is at most the limit, and there was at
# least one such review to measure. With confirming runs, pass N of the primary
# is paired with pass N of the confirming reviewer.
# Returns 0 qualified, 1 measured and not qualified, 2 runs that cannot be
# used, 3 a batch that is not data.
review_qualify() {
  local sample="$1" max="$2" r1="$3" r2="$4" c1="${5:-}" c2="${6:-}"
  local primary confirm=null metrics='{"tune":[],"holdout":[]}' sp m file existing='[]' rec tmp
  primary=$(_review_qualify_method "$r1" "$r2") || return 2
  if [[ -n "$c1" ]]; then
    confirm=$(_review_qualify_method "$c1" "$c2") || return 2
    jq -ne --argjson p "$primary" --argjson c "$confirm" '$p.fingerprint == $c.fingerprint' >/dev/null || {
      echo "review-eval: the confirming runs were made with different review code than the primary runs." >&2; return 2; }
    jq -ne --argjson p "$primary" --argjson c "$confirm" '$p.setting != $c.setting' >/dev/null || {
      echo "review-eval: the confirming runs are the same reviewer as the primary runs. A reviewer does not confirm itself." >&2; return 2; }
  fi
  for sp in tune holdout; do
    m=$(review_eval_approve_metrics "$sample" "$r1" "$sp" "$c1") || return $?
    metrics=$(jq -c --arg sp "$sp" --argjson m "$m" '.[$sp] += [$m | del(.run, .confirm, .split)]' <<<"$metrics")
    m=$(review_eval_approve_metrics "$sample" "$r2" "$sp" "$c2") || return $?
    metrics=$(jq -c --arg sp "$sp" --argjson m "$m" '.[$sp] += [$m | del(.run, .confirm, .split)]' <<<"$metrics")
  done
  file=$(review_qualification_file)
  if [[ -e "$file" ]]; then
    existing=$(jq -ce 'select(.schema == "io.mra.review-qualification/v1") | .records | select(type == "array")' "$file" 2>/dev/null) || {
      echo "review-eval: $file exists and is not a qualification file; it is left as it is." >&2; return 2; }
  fi
  rec=$(jq -cn --argjson p "$primary" --argjson c "$confirm" --argjson metrics "$metrics" --argjson max "$max" \
      --arg sample "$(_review_sha256 "$sample" | cut -d' ' -f1)" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg r1 "$r1" --arg r2 "$r2" --arg c1 "$c1" --arg c2 "$c2" '
    { method: {primary: $p.setting, confirm: (if $c == null then null else $c.setting end)},
      fingerprint: $p.fingerprint, sample: $sample, measuredAt: $at,
      runs: [$r1, $r2], confirmRuns: (if $c == null then null else [$c1, $c2] end),
      maxWrongPassRate: $max, metrics: $metrics,
      qualified: ([$metrics.tune[], $metrics.holdout[]] | all(.withBlocker > 0 and .wrongPassRate <= $max)) }') || return 2
  mkdir -p "$(dirname "$file")" && tmp=$(mktemp "$file.XXXXXX") || return 2
  if jq -n --argjson old "$existing" --argjson rec "$rec" \
       '{schema: "io.mra.review-qualification/v1", records: ([$old[] | select(.method != $rec.method)] + [$rec])}' > "$tmp" && mv "$tmp" "$file"; then
    printf '%s\n' "$rec"
  else
    rm -f "$tmp"; echo "review-eval: could not write $file" >&2; return 2
  fi
  jq -e '.qualified' <<<"$rec" >/dev/null
}
