#!/usr/bin/env bash
# Evaluate review output against human-labelled findings. See lib/review-eval.sh.
#
#   review-eval.sh sample    --feedback-dir DIR [--feedback-dir DIR ...] --out FILE
#   review-eval.sh pin       --sample FILE --out FILE
#   review-eval.sh score     --sample FILE --run DIR [--split tune|holdout|all] [--tolerance N]
#   review-eval.sh stability --sample FILE --run-a DIR --run-b DIR [--split ...] [--tolerance N]
#   review-eval.sh gate      --sample FILE --baseline DIR DIR --candidate DIR DIR [--tolerance N]
#   review-eval.sh approve-metrics --sample FILE --run DIR [--confirm DIR]
#   review-eval.sh qualify   --sample FILE --runs DIR DIR [--confirm-runs DIR DIR] --max-wrong-pass-rate N
#   review-eval.sh run       --sample FILE --out DIR --clones-root DIR [--provider NAME]
#                            [--split ...] [--concurrency N] [--ws-root DIR]
#
# A run directory holds <owner>__<repo>-<N>/result.json for every pull request
# in the sample: the artifact `mra integration review` writes. Only `run` calls
# a model, and it only reads from GitHub: nothing is posted.
#
# pin splits each pull request into one entry per commit its labelled comments
# were written against (it reads them from GitHub). run needs a pinned sample.
#
# run replays each entry at its commit, from a throwaway clone of
# <clones-root>/<repo name>, with the title and description as the only
# context. Entries that already have an artifact in --out are skipped, so an
# interrupted batch can be continued.
# Review settings under test (prompt variants and the like) come from the
# environment, which is passed through, except MRA_REVIEW_WHY.
#
# Exit codes: 0 ok (gate: accepted), 1 gate refused, 2 usage, 3 a batch that is not data.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$MRA_DIR/lib/review-eval.sh"
source "$MRA_DIR/lib/review-qualification.sh"

usage() { sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

cmd="${1:-}"; [[ $# -gt 0 ]] && shift

# run-one <owner/repo> <pr> <commit>: one replay. Called by `run` through xargs;
# its settings arrive in the environment. Prints one line: ok | skipped | failed.
run_one() {
  local repo="$1" pr="$2" head="$3" out="$_EVAL_OUT" name key d clone meta base_tip ws="" proj base rc=0 sha id
  id="$repo#$pr@${head:0:12}"
  [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$pr" =~ ^[0-9]+$ && "$head" =~ ^[0-9a-f]{40}$ ]] \
    || { echo "failed $id: not a repository, pull request number and commit"; return 1; }
  name="${repo##*/}"; key="${repo//\//__}-$pr-${head:0:12}"; d="$out/$key"; clone="$_EVAL_CLONES/$name"
  if [[ -f "$d/result.json" ]] && jq -e '.analysis.verdict' "$d/result.json" >/dev/null 2>&1; then
    echo "skipped $id: already has an artifact"; return 0
  fi
  git -C "$clone" rev-parse --git-dir >/dev/null 2>&1 || { echo "failed $id: no clone at $clone"; return 1; }
  meta=$(gh api "repos/$repo/pulls/$pr") || { echo "failed $id: could not read the pull request"; return 1; }
  base_tip=$(jq -r '.base.sha // empty' <<<"$meta")
  for sha in "$head" "$base_tip"; do
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "failed $id: not a commit id: '$sha'"; return 1; }
    git -C "$clone" cat-file -e "$sha^{commit}" 2>/dev/null || git -C "$clone" fetch -q origin "$sha" 2>/dev/null \
      || { echo "failed $id: commit ${sha:0:8} is not in $clone and could not be fetched"; return 1; }
  done
  mkdir -p "$d" "$_EVAL_WS" || { echo "failed $id: could not create $d"; return 1; }
  ws=$(mktemp -d "$_EVAL_WS/$key.XXXXXX") || { echo "failed $id: could not create a checkout directory"; return 1; }
  # shellcheck disable=SC2064
  trap "chmod -R u+w '$ws' 2>/dev/null; rm -rf '$ws'" EXIT
  proj="$ws/$name"
  # --shared borrows the clone's objects, so nothing is copied and no ref in the clone moves.
  git clone -q --no-checkout --shared "$clone" "$proj" 2>/dev/null && git -C "$proj" checkout -q --detach "$head" 2>/dev/null \
    || { echo "failed $id: could not check out ${head:0:8}"; return 1; }
  base=$(git -C "$proj" merge-base "$head" "$base_tip" 2>/dev/null) || base="$base_tip"
  jq -n --arg id "$(uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid 2>/dev/null || echo "eval-$$-$RANDOM")" \
        --arg co "$proj" --arg name "$name" --argjson pr "$pr" --arg base "$base" --arg head "$head" \
        --arg provider "$_EVAL_PROVIDER" --argjson meta "$meta" '
    { schema: "io.mra.integration.review-request/v1", protocolVersion: "1.0", requestId: ($id | ascii_downcase),
      subject: {checkout: $co, project: $name, pullRequest: $pr, baseSha: $base, headSha: $head},
      review: {provider: $provider, strategy: "standard"},
      context: {pr: {title: ($meta.title // ""), body: ($meta.body // "")}} }' > "$d/request.json" \
    || { echo "failed $id: could not write the request"; return 1; }
  rm -f "$d/result.json" "$d/events.jsonl"
  ( cd "$d" && env -u MRA_REVIEW_WHY perl -e 'alarm shift; exec @ARGV' "$_EVAL_TIMEOUT" "$_EVAL_MRA" integration review \
      --request "$d/request.json" --result "$d/result.json" --events "$d/events.jsonl" ) > "$d/out.log" 2>&1 || rc=$?
  # The artifact decides, not the exit code: mra exits non-zero with a signed
  # "inconclusive" artifact when the provider did not finish, and that is this
  # pull request's result. score refuses the batch if too many are like it.
  if ! jq -e '.analysis.verdict' "$d/result.json" >/dev/null 2>&1; then
    rm -f "$d/result.json"
    echo "failed $id: the review exited $rc without a usable artifact (see $d/out.log)"; return 1
  fi
  echo "ok $id: $(jq -r '.analysis.verdict' "$d/result.json")"
}
if [[ "$cmd" == "run-one" ]]; then run_one "$@"; exit $?; fi
feedback=(); out=""; sample=""; run=""; run_a=""; run_b=""; confirm=""; runs=(); confirm_runs=(); max_rate=""
split="all"; tol=15; base=(); cand=()
clones=""; provider="claude"; conc=3; wsroot=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --feedback-dir) [[ $# -ge 2 ]] || usage; feedback+=("$2"); shift 2 ;;
    --out)          [[ $# -ge 2 ]] || usage; out="$2"; shift 2 ;;
    --sample)       [[ $# -ge 2 ]] || usage; sample="$2"; shift 2 ;;
    --run)          [[ $# -ge 2 ]] || usage; run="$2"; shift 2 ;;
    --confirm)      [[ $# -ge 2 ]] || usage; confirm="$2"; shift 2 ;;
    --run-a)        [[ $# -ge 2 ]] || usage; run_a="$2"; shift 2 ;;
    --run-b)        [[ $# -ge 2 ]] || usage; run_b="$2"; shift 2 ;;
    --split)        [[ $# -ge 2 ]] || usage; split="$2"; shift 2 ;;
    --tolerance)    [[ $# -ge 2 ]] || usage; tol="$2"; shift 2 ;;
    --clones-root)  [[ $# -ge 2 ]] || usage; clones="$2"; shift 2 ;;
    --provider)     [[ $# -ge 2 ]] || usage; provider="$2"; shift 2 ;;
    --concurrency)  [[ $# -ge 2 ]] || usage; conc="$2"; shift 2 ;;
    --ws-root)      [[ $# -ge 2 ]] || usage; wsroot="$2"; shift 2 ;;
    --baseline)     [[ $# -ge 3 ]] || usage; base=("$2" "$3"); shift 3 ;;
    --runs)         [[ $# -ge 3 ]] || usage; runs=("$2" "$3"); shift 3 ;;
    --confirm-runs) [[ $# -ge 3 ]] || usage; confirm_runs=("$2" "$3"); shift 3 ;;
    --max-wrong-pass-rate) [[ $# -ge 2 ]] || usage; max_rate="$2"; shift 2 ;;
    --candidate)    [[ $# -ge 3 ]] || usage; cand=("$2" "$3"); shift 3 ;;
    *) usage ;;
  esac
done
[[ "$split" == "tune" || "$split" == "holdout" || "$split" == "all" ]] || usage
[[ "$tol" =~ ^[0-9]+$ ]] || usage
need_sample() { [[ -n "$sample" && -f "$sample" ]] || { echo "review-eval: --sample FILE is required and must exist" >&2; exit 2; }; }

# arm <dir1> <dir2> → {"tune":[..],"holdout":[..],"flips":N}; returns 3 on a batch that is not data.
arm() {
  local t1 t2 h1 h2 st
  t1=$(review_eval_score "$sample" "$1" tune "$tol") || return $?
  t2=$(review_eval_score "$sample" "$2" tune "$tol") || return $?
  h1=$(review_eval_score "$sample" "$1" holdout "$tol") || return $?
  h2=$(review_eval_score "$sample" "$2" holdout "$tol") || return $?
  st=$(review_eval_stability "$sample" "$1" "$2" all "$tol") || return $?
  jq -n --argjson t1 "$t1" --argjson t2 "$t2" --argjson h1 "$h1" --argjson h2 "$h2" --argjson st "$st" \
    '{tune: [$t1, $t2], holdout: [$h1, $h2], flips: $st.flips}'
}

case "$cmd" in
  sample)
    [[ -n "$out" ]] || usage
    [[ ${#feedback[@]} -gt 0 ]] || feedback=("${MRA_FEEDBACK_DIR:-$HOME/.mra/review-feedback}")
    for d in "${feedback[@]}"; do
      [[ -d "$d" ]] || { echo "review-eval: no feedback directory at $d" >&2; exit 2; }
    done
    tmp="$out.tmp"
    if review_eval_sample "${feedback[@]}" > "$tmp" && jq -e 'type == "array"' "$tmp" >/dev/null 2>&1 && mv "$tmp" "$out"; then
      jq -r '"\(length) pull requests: \([.[] | select(.split == "tune")] | length) tune, \([.[] | select(.split == "holdout")] | length) holdout"' "$out"
    else
      rm -f "$tmp"; echo "review-eval: could not build the sample; $out is unchanged" >&2; exit 1
    fi ;;
  pin)
    need_sample; [[ -n "$out" ]] || usage
    tmp="$out.tmp"
    if review_eval_pin "$sample" > "$tmp" && jq -e 'type == "array"' "$tmp" >/dev/null 2>&1 && mv "$tmp" "$out"; then
      jq -r '"\(length) reviews of \([.[] | [.repo, .pr]] | unique | length) pull requests: \([.[] | select(.split == "tune")] | length) tune, \([.[] | select(.split == "holdout")] | length) holdout"' "$out"
    else
      rm -f "$tmp"; echo "review-eval: could not pin the sample; $out is unchanged" >&2; exit 1
    fi ;;
  score)
    need_sample; [[ -n "$run" ]] || usage
    review_eval_score "$sample" "$run" "$split" "$tol" ;;
  stability)
    need_sample; [[ -n "$run_a" && -n "$run_b" ]] || usage
    review_eval_stability "$sample" "$run_a" "$run_b" "$split" "$tol" ;;
  approve-metrics)
    need_sample; [[ -n "$run" ]] || usage
    t=$(review_eval_approve_metrics "$sample" "$run" tune "$confirm") || exit $?
    h=$(review_eval_approve_metrics "$sample" "$run" holdout "$confirm") || exit $?
    jq -n --argjson t "$t" --argjson h "$h" '{run: $t.run, confirm: $t.confirm, tune: ($t | del(.run, .confirm, .split)), holdout: ($h | del(.run, .confirm, .split))}' ;;
  qualify)
    need_sample; [[ ${#runs[@]} -eq 2 && "$max_rate" =~ ^(0(\.[0-9]+)?|1(\.0+)?)$ ]] || usage
    [[ ${#confirm_runs[@]} -eq 0 || ${#confirm_runs[@]} -eq 2 ]] || usage
    review_qualify "$sample" "$max_rate" "${runs[0]}" "${runs[1]}" ${confirm_runs[@]+"${confirm_runs[@]}"} ;;
  gate)
    need_sample; [[ ${#base[@]} -eq 2 && ${#cand[@]} -eq 2 ]] || usage
    b=$(arm "${base[0]}" "${base[1]}") || exit $?
    c=$(arm "${cand[0]}" "${cand[1]}") || exit $?
    review_eval_gate "$b" "$c" ;;
  run)
    need_sample; [[ -n "$out" && -n "$clones" ]] || usage
    [[ "$provider" =~ ^[a-z][a-z0-9-]*$ && "$conc" =~ ^[1-9][0-9]*$ ]] || usage
    [[ -d "$clones" ]] || { echo "review-eval: no directory at $clones" >&2; exit 2; }
    mkdir -p "$out" || exit 2
    export _EVAL_OUT; _EVAL_OUT="$(cd "$out" && pwd -P)"
    export _EVAL_CLONES; _EVAL_CLONES="$(cd "$clones" && pwd -P)"
    export _EVAL_WS="${wsroot:-$_EVAL_OUT/.ws}" _EVAL_PROVIDER="$provider"
    export _EVAL_MRA="${MRA_REVIEW_EVAL_MRA:-$MRA_DIR/bin/mra.sh}" _EVAL_TIMEOUT="${MRA_REVIEW_EVAL_TIMEOUT:-1500}"
    mkdir -p "$_EVAL_WS" && _EVAL_WS="$(cd "$_EVAL_WS" && pwd -P)" || exit 2
    jq -e 'all(.[]; (.commit // "") | test("^[0-9a-f]{40}$"))' "$sample" >/dev/null 2>&1 || {
      echo "review-eval: this sample has entries with no commit. Run 'review-eval.sh pin --sample $sample --out FILE' first: labels of one pull request belong to different commits, and replaying one commit for all of them marks the reviewer down for code it was not shown." >&2; exit 2; }
    todo=$(jq -r --arg sp "$split" '.[] | select($sp == "all" or .split == $sp) | "\(.repo) \(.pr) \(.commit)"' "$sample") || exit 2
    # GNU xargs runs the command once even with no input.
    [[ -n "$todo" ]] || { echo "review-eval: the sample has no pull requests in split '$split'" >&2; exit 2; }
    # A batch says what it measured: the reviewer's fingerprint and the
    # provider's model and effort, as the mra under test reports them. A batch
    # that already has results and no stamp is left without one: nothing shows
    # those results came from this reviewer.
    method=$(env -u MRA_REVIEW_WHY "$_EVAL_MRA" integration describe --json 2>/dev/null | jq -ce --arg p "$provider" '
      select((.reviewer.fingerprint | type == "string") and (.reviewer.settings[$p] | type == "object"))
      | {schema: "io.mra.review-eval.method/v1", fingerprint: .reviewer.fingerprint, setting: .reviewer.settings[$p]}' 2>/dev/null) || method=""
    other="review-eval: $out was started with another reviewer (model, effort, settings or review code). Two reviewers in one batch measure neither: use a new --out."
    if [[ -z "$method" ]]; then
      [[ ! -e "$_EVAL_OUT/method.json" ]] || { echo "$other" >&2; exit 2; }
      echo "review-eval: $_EVAL_MRA does not report its reviewer, so 'qualify' cannot use this batch" >&2
    elif [[ ! -e "$_EVAL_OUT/method.json" ]] && compgen -G "$_EVAL_OUT/*/result.json" >/dev/null; then
      echo "review-eval: $out has results from before batches were stamped, so 'qualify' cannot use it" >&2
    else
      # Written only if absent, so of two runs started together one stamp
      # stands and the other run is held to it.
      ( set -o noclobber; printf '%s\n' "$method" > "$_EVAL_OUT/method.json" ) 2>/dev/null || true
      jq -e --argjson m "$method" '. == $m' "$_EVAL_OUT/method.json" >/dev/null 2>&1 || { echo "$other" >&2; exit 2; }
    fi
    xargs -n 3 -P "$conc" "${BASH_SOURCE[0]}" run-one <<<"$todo"
    rc=$?
    rmdir "$_EVAL_WS" 2>/dev/null || true
    [[ $rc -eq 0 ]] || exit 1 ;;
  *) usage ;;
esac
