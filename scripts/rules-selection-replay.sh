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
# are the layers of the rules that reached the prompt. A row either side could
# not select for is printed as <repo> <base> <head> ERROR <side>: <reason> and
# counted apart from same and changed. A summary follows on stderr, and the
# script exits 1 when any row is an ERROR.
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
for rule in "$rules_dir"/*.md; do
  [[ -e "$rule" ]] || continue
  printf '%s\t%s\n' "$(rule_field "$rule" id)" "$(rule_field "$rule" layer)"
done > "$work/layers.tsv"

# One side's selection as "<logged layers>\t<rule ids>"; fails with the reason
# on stdout when the changed files cannot be listed or selection fails.
select_rules() {
  local mra_root="$1" repo="$2" range="$3" project="$4" revision="$5" file_list="$6"
  bash -c '
    set -uo pipefail
    lib="$1/lib"
    for name in corpus-targets rule-schema rule-inject stack-versions review-diff review-rules-context; do
      source "$lib/$name.sh" || { printf "could not load %s\n" "$name"; exit 1; }
    done
    if [[ -n "$6" ]]; then
      files=$(<"$6") || { printf "could not read %s\n" "$6"; exit 1; }
    else
      files=$(review_diff_files "$2" range "$3") || { printf "git diff failed\n"; exit 1; }
    fi
    block=$(MRA_REVIEW_RULES_DIR="$7" review_rules_context_append "" "$4" "$files" "$5" 2>"$8") \
      || { printf "selection failed\n"; exit 1; }
    logged=$(sed -n "s/^review rules injected: layers=\([^ ]*\) .*/\1/p" "$8")
    ids=$(printf "%s\n" "$block" | sed -n "s/^- \[\([^]]*\)\].*/\1/p" | tr "\n" " ")
    printf "%s\t%s\n" "${logged:--}" "${ids% }"
  ' _ "$mra_root" "$repo" "$range" "$project" "$revision" "$file_list" "$rules_dir" "$work/log"
}

layers_of_ids() {
  awk -v ids="$1" '
    FNR == NR { layer[$1] = $2; next }
    END {
      n = split(ids, id, " ")
      for (i = 1; i <= n; i++) {
        name = (id[i] in layer) ? layer[id[i]] : "?"
        if (!(name in seen)) { seen[name] = 1; out = out (out == "" ? "" : ",") name }
      }
      print out
    }
  ' FS='\t' "$work/layers.tsv" /dev/null
}

# A project directory holding only the head's package manifests, for a side
# whose selection code reads them from disk through stack_versions_detect.
# Callers test it with `if !`, where set -e does not apply, so each step
# returns on its own failure.
materialize_manifests() {
  local repo="$1" head="$2" dest="$3" listing path
  listing=$(git -C "$repo" -c core.quotepath=false ls-tree -r --name-only "$head") || return 1
  mkdir -p "$dest" || return 1
  while IFS= read -r path; do
    mkdir -p "$dest/$(dirname "$path")" || return 1
    git -C "$repo" show "$head:$path" > "$dest/$path" || return 1
  done < <(printf '%s\n' "$listing" \
    | awk '/(^|\/)(package\.json|pnpm-workspace\.yaml)$/ && !/(^|\/)node_modules\//')
}

reads_manifests_from_disk() {
  grep -q stack_versions_detect "$1/lib/review-rules-context.sh"
}

total=0; changed=0; failed=0
: > "$work/layer-moves"
row=0
while IFS=$'\t' read -r repo base head; do
  [[ -n "$repo" && "$repo" != \#* ]] || continue
  row=$((row + 1))
  range=""; file_list=""; revision=HEAD; disk_project="$repo"
  if [[ "$base" == - ]]; then
    file_list="$head"
  else
    range="$base...$head"; revision="$head"
    disk_project="$work/project-$row"
  fi
  sides=""; error=""
  if [[ -n "$range" ]] && ! materialize_manifests "$repo" "$head" "$disk_project" 2>/dev/null; then
    error="manifests: could not read the package manifests at $head"
  fi
  for side in before after; do
    [[ -z "$error" ]] || break
    root="$MRA_DIR"; [[ "$side" == before ]] && root="$work/before"
    project="$repo"
    reads_manifests_from_disk "$root" && project="$disk_project"
    if result=$(select_rules "$root" "$repo" "$range" "$project" "$revision" "$file_list"); then
      sides="$sides$result"$'\n'
    else
      error="$side: ${result:-no output}"
      break
    fi
  done
  total=$((total + 1))
  if [[ -n "$error" ]]; then
    failed=$((failed + 1))
    printf '%s\t%s\t%s\tERROR\t%s\n' "$repo" "$base" "$head" "$error"
    continue
  fi
  { IFS=$'\t' read -r before_logged before_ids; IFS=$'\t' read -r _ after_ids; } <<< "$sides"
  before_layers=$(layers_of_ids "$before_ids"); after_layers=$(layers_of_ids "$after_ids")
  verdict=same
  if [[ "$before_ids" != "$after_ids" ]]; then
    verdict=changed; changed=$((changed + 1))
  fi
  for layer in ${after_layers//,/ }; do
    [[ ",$before_layers," == *",$layer,"* ]] || printf 'gained\t%s\n' "$layer" >> "$work/layer-moves"
  done
  for layer in ${before_layers//,/ }; do
    [[ ",$after_layers," == *",$layer,"* ]] || printf 'lost\t%s\n' "$layer" >> "$work/layer-moves"
  done
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$repo" "$base" "$head" "$before_logged" \
    "${before_layers:--}" "${before_ids:--}" "${after_layers:--}" "${after_ids:--}" "$verdict"
done < "$rows_file"

{
  printf 'rows=%s same=%s changed=%s errors=%s\n' "$total" "$((total - changed - failed))" "$changed" "$failed"
  sort "$work/layer-moves" | uniq -c | awk '{ printf "layer %s: %s in %s rows\n", $2, $3, $1 }'
} >&2
[[ $failed -eq 0 ]] || exit 1
