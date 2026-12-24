#!/usr/bin/env bash
# Review evaluation against human-labelled findings: sample, score, stability, gate.
#
# The backtest (scripts/run-backtest.sh) asks "did the review find what a later
# fix commit repaired". This asks a different question, from a different ground
# truth: the review comments a person answered. A comment they accepted is a
# blocker the reviewer should find again; one they rejected is a false positive
# it should not repeat. That second half is what the backtest cannot measure:
# its unmatched_rate counts real findings and false ones alike.
#
# Three rules here come from measurements that went wrong without them:
#
#   1. A change is judged on pull requests it was not tuned against. The split
#      is a pure function of (repo, number), so a pull request never moves
#      between the tuning set and the holdout set as the sample grows.
#   2. Every arm runs twice. The same review of the same commit changes its
#      verdict on roughly 4 of 30 pull requests, so one pass cannot tell an
#      improvement from that variation. The gate compares the candidate's worse
#      pass with the baseline's better one.
#   3. A batch that did not really run is refused, not scored. When a provider's
#      quota ends, every review returns "inconclusive" with no findings and
#      nothing is logged as an error; scored, that reads as a model that found
#      nothing.

# review_eval_split <owner/repo> <pr> → tune | holdout. About a third is holdout.
review_eval_split() {
  local sum
  sum=$(printf '%s#%s' "$1" "$2" | cksum | cut -d' ' -f1)
  if (( sum % 3 == 0 )); then echo holdout; else echo tune; fi
}

# review_eval_sample <feedback-dir>... → JSON array on stdout:
#   [{repo, pr, split, items: [{path, line, sev, label, comment_id}]}]
# Reads every comments.jsonl under the directories (scripts/review-feedback.sh
# writes them). Only answered CRITICAL/HIGH comments are labels.
#
# The stores overlap: each monthly run classifies the same comments again. A
# comment is counted once, and one whose label differs between stores is
# dropped, since the classifier that disagrees with itself has not established
# what the person meant. How many were dropped goes to stderr.
review_eval_sample() {
  local files=() f all grouped splits="{}" repo pr dropped
  while IFS= read -r f; do files+=("$f"); done < <(find "$@" -name comments.jsonl -type f 2>/dev/null | sort)
  [[ ${#files[@]} -gt 0 ]] || { echo "[]"; return 0; }
  all=$(cat "${files[@]}" | jq -s '
    [ .[]
      | select(.label == "accepted" or .label == "rejected" or .label == "disputed-scope")
      | . + {sev: ((.bot_body // "") | (capture("^\\s*\\**\\[(?<s>CRITICAL|HIGH)\\]") // {s: null}) | .s)}
      | select(.sev != null and .path != null and .comment_id != null) ]
    | group_by(.comment_id)') || return 1
  dropped=$(jq '[.[] | select(([.[].label] | unique | length) > 1)] | length' <<<"$all")
  [[ "$dropped" == "0" ]] || echo "review-eval: dropped $dropped comment(s) with conflicting labels across stores" >&2
  grouped=$(jq '
    [ .[] | select(([.[].label] | unique | length) == 1) | .[0] ]
    | group_by([.repo, .pr])
    | map({repo: .[0].repo, pr: .[0].pr,
           items: (map({path, line, sev, label, comment_id}) | sort_by([.path, .line, .comment_id]))})' <<<"$all") || return 1
  while IFS=$'\t' read -r repo pr; do
    [[ -n "$repo" ]] || continue
    splits=$(jq -c --arg k "$repo#$pr" --arg v "$(review_eval_split "$repo" "$pr")" '. + {($k): $v}' <<<"$splits")
  done < <(jq -r '.[] | [.repo, (.pr | tostring)] | @tsv' <<<"$grouped")
  jq --argjson s "$splits" 'map(. + {split: $s[.repo + "#" + (.pr | tostring)]} | {repo, pr, split, items})' <<<"$grouped"
}

# review_eval_pin <sample-file> → the sample with one entry per reviewed commit.
#
# A pull request is reviewed on every push, so its comments were written
# against different commits. Replaying one commit and scoring every label
# against it marks the reviewer down for code it was not shown (measured: 9 of
# 41 accepted labels). Each label goes with its comment's original_commit_id,
# and each (pull request, commit) becomes its own review. All commits of a pull
# request keep the pull request's split, so none of it leaks across.
#
# Reads the comments from GitHub (one GET each). A comment whose commit cannot
# be found stops the pin: leaving it under the wrong commit is the error this
# exists to remove.
review_eval_pin() {
  local sample="$1" map="{}" repo pr cid sha
  while IFS=$'\t' read -r repo pr cid; do
    [[ -n "$repo" ]] || continue
    sha=$(gh api "repos/$repo/pulls/comments/$cid" 2>/dev/null | jq -r '.original_commit_id // empty' 2>/dev/null) || sha=""
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || {
      echo "review-eval: could not find the commit comment $cid on $repo#$pr was written against" >&2; return 1; }
    map=$(jq -c --arg k "$cid" --arg v "$sha" '. + {($k): $v}' <<<"$map")
  done < <(jq -r '.[] | . as $e | .items[] | [$e.repo, ($e.pr | tostring), (.comment_id | tostring)] | @tsv' "$sample")
  jq --argjson m "$map" '
    [ .[] | . as $e
      | ($e.items | group_by($m[.comment_id | tostring]))[]
      | {repo: $e.repo, pr: $e.pr, commit: $m[.[0].comment_id | tostring], split: $e.split, items: .} ]
    | sort_by([.repo, .pr, .commit])' "$sample"
}

# _review_eval_load <sample-file> <run-dir> <split> → {"owner/repo#N@<commit>": <result.json or null>}
# A run directory holds one directory per review, named <owner>__<repo>-<N>-<commit, 12 chars>,
# with the integration review's result.json inside. (An entry with no commit, from a
# sample that was never pinned, is <owner>__<repo>-<N> and "owner/repo#N".)
_review_eval_load() {
  local sample="$1" run="$2" split="$3" out="{}" repo pr commit f r
  while IFS=$'\t' read -r repo pr commit; do
    [[ -n "$repo" ]] || continue
    f="$run/${repo//\//__}-$pr${commit:+-$commit}/result.json"; r=null
    if [[ -f "$f" ]] && jq -e 'type == "object"' "$f" >/dev/null 2>&1; then r=$(jq -c . "$f"); fi
    out=$(jq -c --arg k "$repo#$pr${commit:+@$commit}" --argjson v "$r" '. + {($k): $v}' <<<"$out")
  done < <(jq -r --arg sp "$split" '.[] | select($sp == "all" or .split == $sp) | [.repo, (.pr | tostring), ((.commit // "")[0:12])] | @tsv' "$sample")
  printf '%s' "$out"
}

# _review_eval_check <loaded> <run-dir> → 0 if the batch is data, 3 (and RUN_INVALID on stderr) if not.
_review_eval_check() {
  local loaded="$1" run="$2" missing share max="${MRA_REVIEW_EVAL_MAX_INCONCLUSIVE:-0.2}"
  missing=$(jq -r '[to_entries[] | select(.value == null) | .key] | join(", ")' <<<"$loaded")
  if [[ -n "$missing" ]]; then
    echo "RUN_INVALID: $run has no result for: $missing" >&2; return 3
  fi
  share=$(jq -r 'if length == 0 then 0 else ([.[] | select((.analysis.verdict // "") != "pass" and (.analysis.verdict // "") != "block")] | length) / length end' <<<"$loaded")
  if jq -ne --argjson s "$share" --argjson m "$max" '$s > $m' >/dev/null; then
    echo "RUN_INVALID: $run has a $share share of reviews with no verdict (limit $max). A batch like this usually means the provider did not run (quota, login), not that it found nothing." >&2
    return 3
  fi
}

# review_eval_approve_metrics <sample-file> <run-dir> <tune|holdout|all> [confirm-run-dir] → JSON.
#
# How often the verdict itself was wrong, which is what an approve rests on.
# A review "has a blocker" when its commit carries a finding a person accepted.
#   wrongPass   a pass on a review that has one: it would have been approved.
#   wrongBlock  a block on a review that has none: only costs an approve.
#   inconclusive  no verdict; never approved, so neither of the above.
# wrongPassRate is wrongPass over the reviews that have a blocker, null when
# there are none.
#
# With a confirming run, the verdict is the pair's: a pass only when both
# passed, a block when either blocked, otherwise none. That is the rule
# "approve only when a second reviewer also found nothing", measured from two
# runs that already exist.
review_eval_approve_metrics() {
  local sample="$1" run="$2" split="${3:-all}" confirm="${4:-}" loaded second=null
  loaded=$(_review_eval_load "$sample" "$run" "$split") || return 1
  _review_eval_check "$loaded" "$run" || return $?
  if [[ -n "$confirm" ]]; then
    second=$(_review_eval_load "$sample" "$confirm" "$split") || return 1
    _review_eval_check "$second" "$confirm" || return $?
  fi
  jq --argjson res "$loaded" --argjson second "$second" --arg sp "$split" --arg run "$run" --arg confirm "$confirm" '
    def verdict($r): ($r.analysis.verdict // "") | if . == "pass" or . == "block" then . else "none" end;
    def pair($a; $b): if $a == "block" or $b == "block" then "block" elif $a == "pass" and $b == "pass" then "pass" else "none" end;
    [ .[] | select($sp == "all" or .split == $sp)
      | (.repo + "#" + (.pr | tostring) + (if .commit then "@" + .commit[0:12] else "" end)) as $k
      | verdict($res[$k]) as $v
      | { blocker: any(.items[]; .label == "accepted"),
          verdict: (if $second == null then $v else pair($v; verdict($second[$k])) end) } ] as $rows
    | ([$rows[] | select(.blocker)]) as $with | ([$rows[] | select(.blocker | not)]) as $without
    | { run: $run, confirm: (if $confirm == "" then null else $confirm end), split: $sp,
        reviews: ($rows | length),
        withBlocker: ($with | length), wrongPass: ([$with[] | select(.verdict == "pass")] | length),
        withoutBlocker: ($without | length), wrongBlock: ([$without[] | select(.verdict == "block")] | length),
        inconclusive: ([$rows[] | select(.verdict == "none")] | length) }
    | . + {wrongPassRate: (if .withBlocker == 0 then null else .wrongPass / .withBlocker end)}' "$sample"
}

# review_eval_score <sample-file> <run-dir> <tune|holdout|all> [tolerance=15] → summary JSON.
# For each labelled comment: line (a blocker on that path within tolerance),
# path (a blocker in that file), lowsev (found there, below HIGH), or miss.
review_eval_score() {
  local sample="$1" run="$2" split="${3:-all}" tol="${4:-15}" loaded
  loaded=$(_review_eval_load "$sample" "$run" "$split") || return 1
  _review_eval_check "$loaded" "$run" || return $?
  jq --argjson res "$loaded" --arg sp "$split" --argjson tol "$tol" '
    def near($a; $b): $a != null and $b != null and (($a - $b) | fabs) <= $tol;
    def blk: .severity == "CRITICAL" or .severity == "HIGH";
    [ .[] | select($sp == "all" or .split == $sp)
      | . as $pr | ($res[.repo + "#" + (.pr | tostring) + (if .commit then "@" + .commit[0:12] else "" end)]) as $r
      | ($r.findings // []) as $fs | ([$fs[] | select(blk)]) as $bs
      | { verdict: ($r.analysis.verdict // "unknown"), findings: ($fs | length), blockers: ($bs | length),
          unlabelled: ([$bs[] | select(.path as $p | [$pr.items[].path] | index($p) | not)] | length),
          kinds: [ $pr.items[] | . as $it
                   | { label: $it.label,
                       kind: (if any($bs[]; .path == $it.path and near(.line; $it.line)) then "line"
                              elif any($bs[]; .path == $it.path) then "path"
                              elif any($fs[]; .path == $it.path and near(.line; $it.line)) then "lowsev"
                              else "miss" end) } ] } ] as $rows
    | def tally($label): [$rows[].kinds[] | select(.label == $label)] as $k
        | {n: ($k | length)} + (["line", "path", "lowsev", "miss"] | map({(.): (. as $kind | [$k[] | select(.kind == $kind)] | length)}) | add);
      { split: $sp, tolerance: $tol, prs: ($rows | length),
        findings: ([$rows[].findings] | add // 0), blockers: ([$rows[].blockers] | add // 0),
        unlabelled_blockers: ([$rows[].unlabelled] | add // 0),
        verdicts: ($rows | group_by(.verdict) | map({(.[0].verdict): length}) | add // {}),
        accepted: tally("accepted"), rejected: tally("rejected"), "disputed-scope": tally("disputed-scope") }' "$sample"
}

# review_eval_stability <sample-file> <run-a> <run-b> <split> [tolerance=15]
# Two passes of the same arm: how many verdicts changed, and how many of the
# first pass's blockers the second pass reported again.
review_eval_stability() {
  local sample="$1" run_a="$2" run_b="$3" split="${4:-all}" tol="${5:-15}" a b
  a=$(_review_eval_load "$sample" "$run_a" "$split") || return 1
  _review_eval_check "$a" "$run_a" || return $?
  b=$(_review_eval_load "$sample" "$run_b" "$split") || return 1
  _review_eval_check "$b" "$run_b" || return $?
  jq -n --argjson a "$a" --argjson b "$b" --argjson tol "$tol" '
    def blk: .severity == "CRITICAL" or .severity == "HIGH";
    def same($x; $y): $x.path == $y.path and (($x.line == null and $y.line == null)
      or ($x.line != null and $y.line != null and (($x.line - $y.line) | fabs) <= $tol));
    ($a | keys) as $keys
    | [ $keys[] | select($a[.].analysis.verdict != $b[.].analysis.verdict) ] as $flipped
    | [ $keys[] | . as $k | ([$b[$k].findings[]? | select(blk)]) as $bb
        | $a[$k].findings[]? | select(blk) | . as $x | any($bb[]; same($x; .)) ] as $rep
    | { prs: ($keys | length), flips: ($flipped | length), flipped: $flipped,
        blockers_first: ($rep | length), blockers_repeated: ([$rep[] | select(.)] | length) }'
}

# review_eval_gate <baseline> <candidate> → {pass, checks}; exit 0 when the candidate may replace the baseline.
# Each argument: {"tune": [summary, summary], "holdout": [summary, summary], "flips": N}.
# An improvement has to show in the candidate's worse pass against the
# baseline's better pass, on both sets. A holdout set with no accepted labels
# cannot show one, so the gate stays closed until there is one.
review_eval_gate() {
  local out
  out=$(jq -n --argjson b "$1" --argjson c "$2" '
    def lines($s): [$s[].accepted.line];
    def rej($s): [$s[].rejected.line];
    [ { name: "recall_tune", baseline: lines($b.tune), candidate: lines($c.tune),
        pass: ((lines($c.tune) | min) > (lines($b.tune) | max)) },
      { name: "recall_holdout", baseline: lines($b.holdout), candidate: lines($c.holdout),
        pass: ((lines($c.holdout) | min) > (lines($b.holdout) | max)) },
      { name: "rejected_repeats", baseline: rej($b.tune), candidate: rej($c.tune),
        pass: ((rej($c.tune) | max) <= (rej($b.tune) | max)) },
      { name: "verdict_flips", baseline: $b.flips, candidate: $c.flips, pass: ($c.flips <= $b.flips) } ] as $checks
    | { pass: ($checks | all(.pass)), checks: $checks }') || return 2
  printf '%s\n' "$out"
  jq -e '.pass' <<<"$out" >/dev/null
}
