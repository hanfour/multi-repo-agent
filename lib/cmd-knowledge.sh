#!/usr/bin/env bash
# Commands over a project's change knowledge (lib/why*.sh).

# shellcheck shell=bash

mra_cmd_why() {
  shift
  local project="" target="" ref="" account="" json=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) json=true; shift ;;
      --ref|--as-account)
        [[ -n "${2-}" && "${2-}" != -* ]] || { log_error "$1 needs a value ($(mra_usage_line why))" "why"; exit 1; }
        if [[ "$1" == --ref ]]; then ref="$2"; else account="$2"; fi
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
  [[ -n "$project" && -n "$target" ]] || { log_error "$(mra_usage_line why)" "why"; exit 1; }
  local workspace project_dir
  workspace=$(resolve_workspace)
  project_dir=$(resolve_project_dir "$workspace" "$project") || exit 1
  why_run "$project" "$project_dir" "$target" "$ref" "$account" "$json" || exit 1
}
