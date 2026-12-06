#!/usr/bin/env bash
# Inject taxonomy rules selected from the files changed in this review.

# Packages stack_versions_detect names, one per line as "<dir>\t<1|0>": the
# directory relative to the project ("." for the root) and whether it declares
# NestJS.
_review_rules_packages() {
  stack_versions_detect "$1" 2>/dev/null | awk '
    /^- / {
      split(substr($0, 3), field, " ")
      dir = "."; name = field[1]
      if (field[1] ~ /:$/) { dir = substr(field[1], 1, length(field[1]) - 1); name = field[2] }
      if (!(dir in nest)) { order[++count] = dir; nest[dir] = 0 }
      if (name == "@nestjs/core" || name == "@nestjs/common") nest[dir] = 1
    }
    END { for (i = 1; i <= count; i++) printf "%s\t%s\n", order[i], nest[order[i]] }
  '
}

# A file belongs to the deepest package that contains it, and follows only
# that package's declaration: in a monorepo, a frontend file under an api/
# directory is not NestJS code because a sibling package declares NestJS.
_review_rules_file_declares_nestjs() {
  local packages="$1" file="$2" dir declares length best_length=-1 best_declares=0
  while IFS=$'\t' read -r dir declares; do
    if [[ "$dir" == . ]]; then
      length=0
    elif [[ "$file" == "$dir"/* ]]; then
      length=${#dir}
    else
      continue
    fi
    if (( length > best_length )); then
      best_length=$length
      best_declares=$declares
    fi
  done <<< "$packages"
  [[ "$best_declares" == 1 ]]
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

review_rules_context_append() {
  local context="$1" project_dir="$2" changed_files="$3"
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
  local packages="" packages_read=false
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
      if [[ "$packages_read" == false ]]; then
        packages=$(_review_rules_packages "$project_dir") || packages=""
        packages_read=true
      fi
      if _review_rules_file_declares_nestjs "$packages" "$file"; then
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
