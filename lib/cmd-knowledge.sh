#!/usr/bin/env bash
# Commands over a project's change knowledge (lib/why*.sh).

# shellcheck shell=bash

mra_cmd_why() {
  shift
  local project="" target="" ref="" account="" json=false capture=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) json=true; shift ;;
      --ref|--as-account|--capture-diff)
        [[ -n "${2-}" && "${2-}" != -* ]] || { log_error "$1 needs a value ($(mra_usage_line why))" "why"; exit 1; }
        case "$1" in
          --ref) ref="$2" ;;
          --as-account) account="$2" ;;
          *) capture="$2" ;;
        esac
        shift 2 ;;
      -*) log_error "unknown option: $1 ($(mra_usage_line why))" "why"; exit 1 ;;
      *)
        if [[ -z "$project" ]]; then project="$1"
        elif [[ -z "$target" ]]; then target="$1"
        else log_error "unexpected argument: $1 ($(mra_usage_line why))" "why"; exit 1
        fi
        shift ;;
    esac
  done
  # --capture-diff runs a review's lookups, which name no ref or account.
  if [[ -n "$capture" ]]; then
    [[ -n "$project" && -z "$target$ref$account" ]] || { log_error "$(mra_usage_line why)" "why"; exit 1; }
  else
    [[ -n "$project" && -n "$target" ]] || { log_error "$(mra_usage_line why)" "why"; exit 1; }
  fi
  local workspace project_dir
  workspace=$(resolve_workspace)
  project_dir=$(resolve_project_dir "$workspace" "$project") || exit 1
  if [[ -n "$capture" ]]; then
    review_why_capture "$project" "$project_dir" "$capture" "$json" || exit 1
    return 0
  fi
  why_run "$project" "$project_dir" "$target" "$ref" "$account" "$json" || exit 1
}
