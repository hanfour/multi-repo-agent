#!/usr/bin/env bash
# Workspace and inspection commands.
#
# Dispatched by convention from bin/mra.sh: `mra <name>` runs
# mra_cmd_<name> with dashes replaced by underscores. Adding a command means
# adding a function here — the dispatch itself is not edited (#39).
#
# Each still receives the full argv with the command name at $1, exactly as
# the case branch it replaced did, so the `shift` each body opens with means
# the same thing.

# A git org is the remote base repos are cloned from (git@host:org, a URL, or
# a path), and reaches git as the start of an argument. Nothing of that kind
# starts with a dash, so one that does is a flag in the wrong place.
_mra_require_git_org() {
  case "$1" in
    -*) log_error "git org cannot start with '-': $1" "$2"; exit 1 ;;
  esac
}

mra_cmd_init() {
  shift
  local path="" git_org=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --git-org)
        if [[ $# -lt 2 ]]; then log_error "--git-org requires a value" "mra"; exit 1; fi
        _mra_require_git_org "$2" "mra"
        git_org="$2"; shift 2 ;;
      -*) log_error "unknown option: $1 ($(mra_usage_line init))" "mra"; exit 1 ;;
      *)
        if [[ -n "$path" ]]; then
          log_error "unexpected argument: $1 ($(mra_usage_line init))" "mra"; exit 1
        fi
        path="$1"; shift ;;
    esac
  done
  if [[ -z "$path" || -z "$git_org" ]]; then
    log_error "$(mra_usage_line init)" "mra"
    exit 1
  fi
  run_preflight || true
  init_workspace "$path" "$git_org"
}

mra_cmd_scan() {
  shift
  case "${1:-}" in
    -*) log_error "unknown option: $1 ($(mra_usage_line scan))" "scan"; exit 1 ;;
  esac
  if [[ $# -gt 1 ]]; then
    log_error "unexpected argument: $2 ($(mra_usage_line scan))" "scan"; exit 1
  fi
  local workspace
  workspace="${1:-$(resolve_workspace)}"
  handle_scan "$workspace"
}

mra_cmd_deps() {
  shift
  local workspace
  workspace=$(resolve_workspace)
  local graph_file
  graph_file=$(get_dep_graph_path "$workspace")
  if [[ -n "${1:-}" ]]; then
    display_deps "$1" "$graph_file"
  else
    display_all_deps "$graph_file"
  fi
}

mra_cmd_config() {
  shift
  # config reads exactly a key and a value. The value is free text (a language
  # name, a JSON object), so it is told apart by position, not by its shape.
  if [[ $# -lt 2 ]]; then log_error "$(mra_usage_line config)" "config"; exit 1; fi
  if [[ $# -gt 2 ]]; then
    log_error "unexpected argument: $3 ($(mra_usage_line config))" "config"; exit 1
  fi
  config_handle "$@"
}

mra_cmd_alias() {
  shift
  # alias reads a name, a workspace path and an optional git org.
  if [[ $# -lt 2 ]]; then log_error "$(mra_usage_line alias)" "alias"; exit 1; fi
  if [[ $# -gt 3 ]]; then
    log_error "unexpected argument: $4 ($(mra_usage_line alias))" "alias"; exit 1
  fi
  if [[ $# -eq 3 ]]; then _mra_require_git_org "$3" "alias"; fi
  handle_alias "$@"
}

mra_cmd_clean() {
  shift
  local workspace logs_age="7"
  workspace=$(resolve_workspace)
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --logs-older-than)
        if [[ $# -lt 2 ]]; then log_error "--logs-older-than requires a value" "mra"; exit 1; fi
        logs_age="${2%d}"  # strip trailing 'd'
        if [[ ! "$logs_age" =~ ^[0-9]+$ ]]; then
          log_error "--logs-older-than takes a number of days (e.g. 7d), got: $2" "mra"; exit 1
        fi
        shift 2
        ;;
      -*) log_error "unknown option: $1 ($(mra_usage_line clean))" "mra"; exit 1 ;;
      *)  log_error "unexpected argument: $1 ($(mra_usage_line clean))" "mra"; exit 1 ;;
    esac
  done
  handle_clean "$workspace" "$logs_age"
}

mra_cmd_all() {
  shift
  local workspace no_sync=false
  workspace=$(resolve_workspace)
  local graph_file
  graph_file=$(get_dep_graph_path "$workspace")

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-sync) no_sync=true; shift ;;
      # Launch options that change nothing when every project is loaded.
      --with-deps) shift ;;
      --depth)
        mra_require_depth "${2-}"
        shift 2 ;;
      -*) log_error "unknown option: $1 ($(mra_usage_line --all))" "mra"; exit 1 ;;
      *)  log_error "unexpected argument: $1 ($(mra_usage_line --all))" "mra"; exit 1 ;;
    esac
  done

  run_preflight || true

  # Auto-scan if enabled
  if [[ "$(config_get autoScan)" == "true" ]]; then
    log_progress "auto-scanning for changes" "scan"
  fi

  # Sync
  if [[ "$no_sync" == "false" ]]; then
    local git_org
    git_org=$(jq -r '.gitOrg' "$graph_file")
    sync_from_repos_json "$workspace" "$git_org"
  fi

  # Get all projects
  local projects=()
  while IFS= read -r p; do
    projects+=("$p")
  done < <(list_all_projects "$graph_file")

  launch_claude "$workspace" "$graph_file" ${projects[@]+"${projects[@]}"}
}

mra_cmd_doctor() {
  shift
  local workspace
  workspace=$(resolve_workspace)
  run_doctor "$workspace" "${1:-}"
}

mra_cmd_status() {
  shift
  mra_reject_args status status "$@"
  local workspace
  workspace=$(resolve_workspace)
  show_status "$workspace"
}

mra_cmd_log() {
  shift
  local workspace
  workspace=$(resolve_workspace)
  show_logs "$workspace" "${1:-}"
}

mra_cmd_diff() {
  shift
  mra_reject_args diff diff "$@"
  local workspace
  workspace=$(resolve_workspace)
  show_diff_summary "$workspace"
}

mra_cmd_open() {
  shift
  local workspace
  workspace=$(resolve_workspace)
  open_project "$workspace" "$@"
}

mra_cmd_watch() {
  shift
  local workspace; workspace=$(resolve_workspace)
  if [[ "${1:-}" == "--all" ]]; then
    watch_all "$workspace"
  elif [[ -n "${1:-}" ]]; then
    watch_project "$workspace" "$1"
  else
    log_error "$(mra_usage_line watch)" "watch"; exit 1
  fi
}

mra_cmd_setup() {
  shift
  local workspace; workspace=$(resolve_workspace)
  if [[ "${1:-}" == "--all" ]]; then
    setup_all_projects "$workspace"
  elif [[ -n "${1:-}" ]]; then
    setup_project "$workspace" "$1"
  else
    log_error "$(mra_usage_line setup)" "setup"; exit 1
  fi
}

mra_cmd_graph() {
  shift
  local workspace format="terminal"
  workspace=$(resolve_workspace)
  case "${1:-}" in
    "") ;;
    --mermaid) format="mermaid" ;;
    --dot) format="dot" ;;
    -*) log_error "unknown option: $1 ($(mra_usage_line graph))" "graph"; exit 1 ;;
    *)  log_error "unexpected argument: $1 ($(mra_usage_line graph))" "graph"; exit 1 ;;
  esac
  if [[ $# -gt 1 ]]; then
    log_error "unexpected argument: $2 ($(mra_usage_line graph))" "graph"; exit 1
  fi
  generate_graph "$workspace" "$format"
}

mra_cmd_cost() {
  shift
  local workspace; workspace=$(resolve_workspace)
  case "${1:-}" in
    "") ;;
    --reset) ;;
    -*) log_error "unknown option: $1 ($(mra_usage_line cost))" "cost"; exit 1 ;;
    *)  log_error "unexpected argument: $1 ($(mra_usage_line cost))" "cost"; exit 1 ;;
  esac
  if [[ $# -gt 1 ]]; then
    log_error "unexpected argument: $2 ($(mra_usage_line cost))" "cost"; exit 1
  fi
  if [[ "${1:-}" == "--reset" ]]; then
    reset_cost "$workspace"
  else
    show_cost "$workspace"
  fi
}

mra_cmd_template() {
  shift
  local workspace; workspace=$(resolve_workspace)
  generate_template "$workspace" "${1:-all}"
}

mra_cmd_export() {
  shift
  local workspace
  workspace=$(resolve_workspace)
  if [[ -n "${1:-}" ]]; then
    export_project "$workspace" "$1"
  else
    export_all_projects "$workspace"
  fi
}

mra_cmd_ask() {
  shift
  local workspace
  workspace=$(resolve_workspace)
  ask_project "$workspace" "$@"
}
