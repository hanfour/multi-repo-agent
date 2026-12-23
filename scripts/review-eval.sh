#!/usr/bin/env bash
# Evaluate review output against human-labelled findings. See lib/review-eval.sh.
#
#   review-eval.sh sample    --feedback-dir DIR [--feedback-dir DIR ...] --out FILE
#   review-eval.sh score     --sample FILE --run DIR [--split tune|holdout|all] [--tolerance N]
#   review-eval.sh stability --sample FILE --run-a DIR --run-b DIR [--split ...] [--tolerance N]
#   review-eval.sh gate      --sample FILE --baseline DIR DIR --candidate DIR DIR [--tolerance N]
#
# A run directory holds <owner>__<repo>-<N>/result.json for every pull request
# in the sample: the artifact `mra integration review` writes. Nothing here
# calls a model or GitHub.
#
# Exit codes: 0 ok (gate: accepted), 1 gate refused, 2 usage, 3 a batch that is not data.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$MRA_DIR/lib/review-eval.sh"

usage() { sed -n '2,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

cmd="${1:-}"; [[ $# -gt 0 ]] && shift
feedback=(); out=""; sample=""; run=""; run_a=""; run_b=""
split="all"; tol=15; base=(); cand=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --feedback-dir) [[ $# -ge 2 ]] || usage; feedback+=("$2"); shift 2 ;;
    --out)          [[ $# -ge 2 ]] || usage; out="$2"; shift 2 ;;
    --sample)       [[ $# -ge 2 ]] || usage; sample="$2"; shift 2 ;;
    --run)          [[ $# -ge 2 ]] || usage; run="$2"; shift 2 ;;
    --run-a)        [[ $# -ge 2 ]] || usage; run_a="$2"; shift 2 ;;
    --run-b)        [[ $# -ge 2 ]] || usage; run_b="$2"; shift 2 ;;
    --split)        [[ $# -ge 2 ]] || usage; split="$2"; shift 2 ;;
    --tolerance)    [[ $# -ge 2 ]] || usage; tol="$2"; shift 2 ;;
    --baseline)     [[ $# -ge 3 ]] || usage; base=("$2" "$3"); shift 3 ;;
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
  score)
    need_sample; [[ -n "$run" ]] || usage
    review_eval_score "$sample" "$run" "$split" "$tol" ;;
  stability)
    need_sample; [[ -n "$run_a" && -n "$run_b" ]] || usage
    review_eval_stability "$sample" "$run_a" "$run_b" "$split" "$tol" ;;
  gate)
    need_sample; [[ ${#base[@]} -eq 2 && ${#cand[@]} -eq 2 ]] || usage
    b=$(arm "${base[0]}" "${base[1]}") || exit $?
    c=$(arm "${cand[0]}" "${cand[1]}") || exit $?
    review_eval_gate "$b" "$c" ;;
  *) usage ;;
esac
