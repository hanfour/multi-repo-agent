#!/usr/bin/env bash
# Replay which review rules a set of changes picks, under two versions of mra.
#
# Usage: scripts/rules-selection-replay.sh [--before-ref <ref>] [--rules <dir>] <rows.tsv>
#
# Each row of <rows.tsv> is one of:
#   <repo>    <base> <head>       changed files are what review lists for base...head
#   <project> -      <file-list>  changed files are read from <file-list>
# Columns are tab-separated. <repo> is only read: git ls-tree, show and diff.
#
# "before" is this repository's lib/ at --before-ref (default origin/main);
# "after" is the working tree. Both sides run the real selection code on the
# same rules directory (default agents/review-rules/taxonomy) with no model.
#
# Output, one tab-separated line per row:
#   <repo> <base> <head> <before logged layers> <before layers> <before ids>
#   <after layers> <after ids> <same|changed>
# "logged" is what the before side's log line claimed; the other layer columns
# are the layers of the rules that reached the prompt. A summary follows on
# stderr.
set -euo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
before_ref=origin/main
rules_dir="$MRA_DIR/agents/review-rules/taxonomy"
while [[ $# -gt 1 ]]; do
  case "$1" in
    --before-ref) before_ref="$2"; shift 2 ;;
    --rules) rules_dir="$2"; shift 2 ;;
    *) break ;;
  esac
done
[[ $# -eq 1 && -f "$1" ]] || { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
rows_file="$1"
rules_dir="$(cd "$rules_dir" && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/before"
git -C "$MRA_DIR" archive "$before_ref" lib | tar -x -C "$work/before"

source "$MRA_DIR/lib/rule-schema.sh"
declare -A layer_of=()
for rule in "$rules_dir"/*.md; do
  [[ -e "$rule" ]] || continue
  layer_of["$(rule_field "$rule" id)"]="$(rule_field "$rule" layer)"
done

# One side's selection as "<logged layers>\t<rule ids>".
select_rules() {
  local mra_root="$1" repo="$2" range="$3" project="$4" file_list="$5"
  bash -c '
    set -uo pipefail
    lib="$1/lib"
    for name in corpus-targets rule-schema rule-inject stack-versions review-diff review-rules-context; do
      source "$lib/$name.sh"
    done
    if [[ -n "$5" ]]; then
      files=$(<"$5")
    else
      files=$(review_diff_files "$2" range "$3") || { printf "ERROR\tgit diff failed\n"; exit 0; }
    fi
    block=$(MRA_REVIEW_RULES_DIR="$6" review_rules_context_append "" "$4" "$files" 2>"$7")
    logged=$(sed -n "s/^review rules injected: layers=\([^ ]*\) .*/\1/p" "$7")
    ids=$(printf "%s\n" "$block" | sed -n "s/^- \[\([^]]*\)\].*/\1/p" | tr "\n" " ")
    printf "%s\t%s\n" "${logged:--}" "${ids% }"
  ' _ "$mra_root" "$repo" "$range" "$project" "$file_list" "$rules_dir" "$work/log"
}

layers_of_ids() {
  local id out=" "
  for id in $1; do
    [[ "$out" == *" ${layer_of[$id]:-?} "* ]] || out="$out${layer_of[$id]:-?} "
  done
  out="${out# }"; out="${out% }"
  printf '%s' "${out// /,}"
}

# A project directory holding only the head's package manifests, which is all
# stack_versions_detect reads to decide which package declares a framework.
materialize_manifests() {
  local repo="$1" head="$2" dest="$3" path
  mkdir -p "$dest"
  git -C "$repo" ls-tree -r --name-only "$head" \
    | awk '/(^|\/)(package\.json|pnpm-workspace\.yaml)$/ && !/(^|\/)node_modules\//' \
    | while IFS= read -r path; do
        mkdir -p "$dest/$(dirname "$path")"
        git -C "$repo" show "$head:$path" > "$dest/$path"
      done
}

total=0; changed=0
declare -A gained=() lost=()
row=0
while IFS=$'\t' read -r repo base head; do
  [[ -n "$repo" && "$repo" != \#* ]] || continue
  row=$((row + 1))
  project="$work/project-$row"; range=""; file_list=""
  if [[ "$base" == - ]]; then
    project="$repo"; file_list="$head"
  else
    range="$base...$head"
    materialize_manifests "$repo" "$head" "$project"
  fi
  IFS=$'\t' read -r before_logged before_ids < <(select_rules "$work/before" "$repo" "$range" "$project" "$file_list")
  IFS=$'\t' read -r _ after_ids < <(select_rules "$MRA_DIR" "$repo" "$range" "$project" "$file_list")
  before_layers=$(layers_of_ids "$before_ids"); after_layers=$(layers_of_ids "$after_ids")
  verdict=same
  if [[ "$before_ids" != "$after_ids" ]]; then
    verdict=changed; changed=$((changed + 1))
  fi
  for layer in ${after_layers//,/ }; do
    [[ ",$before_layers," == *",$layer,"* ]] || gained[$layer]=$(( ${gained[$layer]:-0} + 1 ))
  done
  for layer in ${before_layers//,/ }; do
    [[ ",$after_layers," == *",$layer,"* ]] || lost[$layer]=$(( ${lost[$layer]:-0} + 1 ))
  done
  total=$((total + 1))
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$repo" "$base" "$head" "$before_logged" \
    "${before_layers:--}" "${before_ids:--}" "${after_layers:--}" "${after_ids:--}" "$verdict"
done < "$rows_file"

{
  printf 'rows=%s changed=%s\n' "$total" "$changed"
  for layer in "${!gained[@]}"; do printf 'layer gained: %s in %s rows\n' "$layer" "${gained[$layer]}"; done
  for layer in "${!lost[@]}"; do printf 'layer lost: %s in %s rows\n' "$layer" "${lost[$layer]}"; done
} >&2
