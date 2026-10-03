#!/usr/bin/env bash
# Inject taxonomy rules selected from the files changed in this review.

_review_rules_has_path_segment() {
  case "/$1/" in
    */backend/*|*/server/*|*/api/*) return 0 ;;
    *) return 1 ;;
  esac
}

review_rules_context_append() {
  local context="$1" project_dir="$2" changed_files="$3"
  local rules_dir="${MRA_REVIEW_RULES_DIR:-}"
  [[ -n "$rules_dir" && -d "$rules_dir" ]] || { printf '%s' "$context"; return 0; }

  # Changed-file suffixes select their matching taxonomy layer. NestJS path
  # segments additionally require @nestjs/core in stack_versions_detect output.
  local -a layer_map=(
    'rails|.rb .rake Gemfile'
    'vue|.vue'
    'react|.tsx .jsx'
    'nestjs|.controller.ts .service.ts .module.ts .guard.ts .dto.ts'
  )
  local -a selected_layers=()
  local file row layer patterns pattern matched file_match nest_checked=false has_nestjs=false
  local stack_versions=""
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
        case " ${selected_layers[*]} " in
          *" $layer "*) ;;
          *) selected_layers+=("$layer") ;;
        esac
        break
      done
    done

    if [[ "$file" == *.ts && "$matched" == false ]] \
      && _review_rules_has_path_segment "$file"; then
      if [[ "$nest_checked" == false ]]; then
        stack_versions=$(stack_versions_detect "$project_dir") || stack_versions=""
        nest_checked=true
        [[ "$stack_versions" == *@nestjs/core* ]] && has_nestjs=true
      fi
      if [[ "$has_nestjs" == true ]]; then
        case " ${selected_layers[*]} " in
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
  for row in "${layer_map[@]}"; do
    layer="${row%%|*}"
    case " ${selected_layers[*]} " in
      *" $layer "*) ordered_layers+=("$layer") ;;
    esac
  done
  selected_layers=("${ordered_layers[@]}")

  if [[ ${#selected_layers[@]} -eq 0 ]]; then
    [[ "$common_only" == true ]] || { printf '%s' "$context"; return 0; }
    selected_layers=(common)
  fi

  local layer_arg="${selected_layers[*]}" budget="${MRA_RULE_INJECT_TOKEN_BUDGET:-}" block
  if [[ -n "$budget" ]]; then
    block=$(rule_render_block_layers "$rules_dir" "$layer_arg" "$budget")
  else
    block=$(rule_render_block_layers "$rules_dir" "$layer_arg")
  fi
  [[ -n "$block" ]] || { printf '%s' "$context"; return 0; }

  local rule_count layers_for_log
  rule_count=$(_rule_block_rule_count "$block")
  layers_for_log="${selected_layers[*]}"
  if [[ " $layers_for_log " != *" common "* ]]; then
    layers_for_log="$layers_for_log common"
  fi
  layers_for_log="${layers_for_log// /,}"
  printf 'review rules injected: layers=%s rules=%s\n' "$layers_for_log" "$rule_count" >&2

  local section="## Team Review Rules

These rules come from this team's past review history. Apply a rule only when its trigger signals are present in this diff, respect its 反例 (counter-examples), and never let a rule justify a finding that fails the scope/severity gate.

$block"
  if [[ -n "$context" ]]; then
    printf '%s\n\n%s' "$context" "$section"
  else
    printf '%s' "$section"
  fi
}
