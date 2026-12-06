#!/usr/bin/env bash
# Inject taxonomy rules selected from the files changed in this review.

# The revision to pass when the commit a diff ends at is unknown: the files'
# names still select rules, and no package.json is read.
REVIEW_RULES_REVISION_UNKNOWN='?'

# The package.json files that exist at an ancestor directory of a changed .ts
# file, relative to the repository root. With an empty <revision> the diff ends
# at the working tree and they are looked for on disk; otherwise in
# <revision>'s tree. A directory inside an installed package (node_modules,
# bower_components, vendor) is never a candidate.
_review_rules_manifests() {
  local project_dir="$1" revision="$2" ts_files="$3" candidates tree types top path
  candidates=$(printf '%s\n' "$ts_files" | awk '
    {
      print "package.json"
      n = split($0, part, "/"); dir = ""
      for (i = 1; i < n; i++) {
        if (part[i] ~ /^(node_modules|bower_components|vendor)$/) break
        dir = dir part[i] "/"
        print dir "package.json"
      }
    }' | sort -u)
  if [[ -n "$revision" ]]; then
    # A tree, not a commit: git diff also accepts a tree as a range's end.
    tree=$(git -C "$project_dir" rev-parse --verify --quiet "$revision^{tree}" 2>/dev/null) \
      || return 1
    types=$(printf '%s\n' "$candidates" | sed "s|^|$tree:|" \
      | git -C "$project_dir" cat-file --batch-check='%(objecttype)' 2>/dev/null) || return 1
    paste <(printf '%s\n' "$candidates") <(printf '%s\n' "$types") \
      | awk -F'\t' '$2 == "blob" { print $1 }'
    return 0
  fi
  top=$(git -C "$project_dir" rev-parse --show-toplevel 2>/dev/null) || return 1
  while IFS= read -r path; do
    [[ -f "$top/$path" ]] && printf '%s\n' "$path"
  done <<< "$candidates"
  return 0
}

_review_rules_manifest_text() {
  local project_dir="$1" revision="$2" path="$3" top
  if [[ -n "$revision" ]]; then
    git -C "$project_dir" show "$revision:$path" 2>/dev/null
  else
    top=$(git -C "$project_dir" rev-parse --show-toplevel 2>/dev/null) && cat "$top/$path" 2>/dev/null
  fi
}

# Each changed .ts file whose package declares NestJS, one per line. A file
# follows only the deepest package.json that contains it (see
# _review_rules_manifests for which ones count): a frontend file under an api/
# directory is not NestJS code because a sibling package declares NestJS, and a
# workspace package does not inherit the root's dependencies. Every
# package.json counts, whether or not a workspace list covers it.
_review_rules_nestjs_files() {
  local project_dir="$1" revision="$2" changed_files="$3"
  local ts_files listing owned owner path verdict nest_owners=$'\n'
  local where="at $revision"
  [[ -n "$revision" ]] || where="in the working tree"
  ts_files=$(printf '%s\n' "$changed_files" | grep '\.ts$') || return 0
  if [[ "$revision" == "$REVIEW_RULES_REVISION_UNKNOWN" ]]; then
    printf 'review rules: cannot tell which revision the diff ends at; .ts files get no nestjs rules\n' >&2
    return 0
  fi
  listing=$(_review_rules_manifests "$project_dir" "$revision" "$ts_files") || {
    printf 'review rules: could not list package.json files %s of %s; no nestjs rules\n' \
      "$where" "$project_dir" >&2
    return 0
  }
  owned=$(awk '
    FNR == NR {
      if ($0 !~ /(^|\/)package\.json$/ || $0 ~ /(^|\/)(node_modules|bower_components|vendor)\//) next
      dirs[++count] = ($0 == "package.json") ? "." : substr($0, 1, length($0) - 13)
      next
    }
    {
      best = ""; best_length = -1
      for (i = 1; i <= count; i++) {
        if (dirs[i] == ".") length_ = 0
        else if (index($0, dirs[i] "/") == 1) length_ = length(dirs[i])
        else continue
        if (length_ > best_length) { best = dirs[i]; best_length = length_ }
      }
      if (best_length >= 0) printf "%s\t%s\n", best, $0
    }
  ' <(printf '%s\n' "$listing") <(printf '%s\n' "$ts_files"))

  while IFS= read -r owner; do
    [[ -n "$owner" ]] || continue
    path=package.json
    [[ "$owner" == . ]] || path="$owner/package.json"
    verdict=$(_review_rules_manifest_text "$project_dir" "$revision" "$path" | jq -r '
      if type == "object" then
        [(.dependencies, .devDependencies) | objects
          | has("@nestjs/core") or has("@nestjs/common")] | any
      else "invalid" end' 2>/dev/null)
    case "$verdict" in
      true) nest_owners="$nest_owners$owner"$'\n' ;;
      false) ;;
      *) printf 'review rules: %s %s is not a readable package.json; its files get no nestjs rules\n' \
           "$path" "$where" >&2 ;;
    esac
  done < <(printf '%s\n' "$owned" | cut -f1 | sort -u)

  while IFS=$'\t' read -r owner path; do
    [[ -n "$path" && "$nest_owners" == *$'\n'"$owner"$'\n'* ]] && printf '%s\n' "$path"
  done <<< "$owned"
  return 0
}

# The layers, among <candidates>, of the rules a rendered block holds, comma
# separated in candidate order. The renderer can leave a picked layer out (its
# rules directory has none), so the log names what reached the prompt.
_review_rules_block_layers() {
  local rules_dir="$1" block="$2" candidates="$3" file id layer present=" " out=""
  local ids
  ids=$(printf '%s\n' "$block" | sed -n 's/^- \[\([^]]*\)\].*/\1/p')
  for file in "$rules_dir"/*.md; do
    [[ -e "$file" ]] || continue
    id=$(rule_field "$file" id) || continue
    grep -qxF -- "$id" <<< "$ids" || continue
    layer=$(rule_field "$file" layer) || continue
    present="$present$layer "
  done
  for layer in $candidates; do
    [[ "$present" == *" $layer "* ]] && out="$out,$layer"
  done
  printf '%s' "${out#,}"
}

# Appends the rules the changed files select to <context>. <revision> is the
# commit the diff ends at (HEAD when omitted); an empty one is the working tree,
# and REVIEW_RULES_REVISION_UNKNOWN keeps every layer but nestjs, which needs it.
review_rules_context_append() {
  local context="$1" project_dir="$2" changed_files="$3" revision="${4-HEAD}"
  local rules_dir="${MRA_REVIEW_RULES_DIR:-}"
  [[ -n "$rules_dir" ]] || { printf '%s' "$context"; return 0; }
  # The variable is the only switch, so a wrong value must say so instead of
  # looking exactly like rules turned off.
  if [[ ! -d "$rules_dir" ]]; then
    local relative_to=""
    [[ "$rules_dir" == /* ]] || relative_to=" (relative to $PWD)"
    printf 'review rules: MRA_REVIEW_RULES_DIR=%s%s is not a directory; no rules added\n' \
      "$rules_dir" "$relative_to" >&2
    printf '%s' "$context"
    return 0
  fi

  # Changed-file suffixes select their matching taxonomy layer. A .ts file
  # selects nestjs when the package it belongs to declares NestJS.
  local -a layer_order=(rails vue react nestjs)
  local -a layer_map=(
    'rails|.rb .rake Gemfile'
    'vue|.vue'
    'react|.tsx .jsx'
  )
  local -a selected_layers=()
  local file row layer patterns pattern matched file_match
  local nestjs_files="" nestjs_read=false
  local common_only=false

  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    matched=false
    for row in "${layer_map[@]}"; do
      layer="${row%%|*}"
      patterns="${row#*|}"
      for pattern in $patterns; do
        file_match=false
        if [[ "$pattern" == Gemfile ]]; then
          [[ "${file##*/}" == "$pattern" ]] && file_match=true
        elif [[ "$file" == *"$pattern" ]]; then
          file_match=true
        fi
        [[ "$file_match" == true ]] || continue
        matched=true
        case " ${selected_layers[*]-} " in
          *" $layer "*) ;;
          *) selected_layers+=("$layer") ;;
        esac
        break
      done
    done

    if [[ "$file" == *.ts ]]; then
      if [[ "$nestjs_read" == false ]]; then
        nestjs_files=$(_review_rules_nestjs_files "$project_dir" "$revision" "$changed_files")
        nestjs_read=true
      fi
      if grep -qxF -- "$file" <<< "$nestjs_files"; then
        case " ${selected_layers[*]-} " in
          *" nestjs "*) ;;
          *) selected_layers+=(nestjs) ;;
        esac
        matched=true
      fi
    fi

    if [[ "$matched" == false && ( "$file" == *.ts || "$file" == *.js ) ]]; then
      common_only=true
    fi
  done <<< "$changed_files"

  local -a ordered_layers=()
  for layer in "${layer_order[@]}"; do
    case " ${selected_layers[*]-} " in
      *" $layer "*) ordered_layers+=("$layer") ;;
    esac
  done
  # Bash before 4.4 treats an empty array as unset under set -u, hence the -/+ forms.
  selected_layers=(${ordered_layers[@]+"${ordered_layers[@]}"})

  if [[ ${#selected_layers[@]} -eq 0 ]]; then
    [[ "$common_only" == true ]] || { printf '%s' "$context"; return 0; }
    selected_layers=(common)
  fi

  local layers_for_log="${selected_layers[*]}"
  if [[ " $layers_for_log " != *" common "* ]]; then
    layers_for_log="$layers_for_log common"
  fi
  layers_for_log="${layers_for_log// /,}"

  local layer_arg="${selected_layers[*]}" budget="${MRA_RULE_INJECT_TOKEN_BUDGET:-}" block
  if [[ -n "$budget" ]]; then
    block=$(rule_render_block_layers "$rules_dir" "$layer_arg" "$budget")
  else
    block=$(rule_render_block_layers "$rules_dir" "$layer_arg")
  fi
  if [[ -z "$block" ]]; then
    printf 'review rules: no rules for layers=%s in %s; no rules added\n' "$layers_for_log" "$rules_dir" >&2
    printf '%s' "$context"
    return 0
  fi

  local rule_count
  rule_count=$(_rule_block_rule_count "$block")
  printf 'review rules injected: layers=%s rules=%s\n' \
    "$(_review_rules_block_layers "$rules_dir" "$block" "${layers_for_log//,/ }")" "$rule_count" >&2

  # The block is shaped for a persona's FOCUS section; this prompt has no such
  # section, so only the rules themselves go in.
  local rules="${block#"$RULE_BLOCK_BEGIN"$'\n'"$RULE_BLOCK_PREFACE"}"
  rules="${rules%$'\n'"$RULE_BLOCK_END"}"

  local section="## Supplementary Review Rules

Each rule below targets a kind of defect this team's past reviews missed. The rule text was written from open-source projects' pull requests, not from this team's code, so treat it as a checklist, not team policy. Apply a rule only when its trigger signals are present in this diff, respect its 反例 (counter-examples), and never let a rule justify a finding that fails the scope/severity gate.
$rules"
  if [[ -n "$context" ]]; then
    printf '%s\n\n%s' "$context" "$section"
  else
    printf '%s' "$section"
  fi
}
