#!/usr/bin/env bash
# The default path: arguments that are not a command are project names, and
# must name projects of the workspace.
#
# Dispatched by convention from bin/mra.sh: `mra <name>` runs
# mra_cmd_<name> with dashes replaced by underscores. Adding a command means
# adding a function here — the dispatch itself is not edited (#39).
#
# Each still receives the full argv with the command name at $1, exactly as
# the case branch it replaced did, so the `shift` each body opens with means
# the same thing.

# Names `mra` answers to as a command, one per line, as the user types them.
_launch_command_names() {
  declare -F | sed -n 's/^declare -f mra_cmd_//p' \
    | grep -v '^launch_projects$' | sed 's/^all$/--all/; s/_/-/g'
  printf '%s\n' --help
}

# Prints the candidate (one per line on stdin) nearest to $1, when it is near
# enough to be a likely typo: at most two edits, and fewer edits than the name
# has characters.
_launch_closest_name() {
  awk -v want="$1" '
    function min3(a, b, c) { return a < b ? (a < c ? a : c) : (b < c ? b : c) }
    function distance(s, t,    i, j, m, n, d, cost) {
      m = length(s); n = length(t)
      for (i = 0; i <= m; i++) d[i, 0] = i
      for (j = 0; j <= n; j++) d[0, j] = j
      for (i = 1; i <= m; i++)
        for (j = 1; j <= n; j++) {
          cost = (substr(s, i, 1) == substr(t, j, 1)) ? 0 : 1
          d[i, j] = min3(d[i-1, j] + 1, d[i, j-1] + 1, d[i-1, j-1] + cost)
        }
      return d[m, n]
    }
    NF {
      dist = distance(want, $0)
      if (best == "" || dist < best_dist) { best = $0; best_dist = dist }
    }
    END { if (best != "" && best_dist <= 2 && best_dist < length(want)) print best }
  '
}

# A name is a project when the workspace says so, in any of the three places
# a launch has always drawn projects from: the dependency graph, the repo
# manifest (a repo marked to clone is cloned by the sync that precedes the
# launch, so it need not be on disk or in the graph yet), or a git checkout
# sitting in the workspace that no scan has recorded yet. A linked worktree's
# or a submodule's .git is a file, so the test is that .git exists. All three
# are reads.
_launch_is_project() {
  local workspace="$1" graph_file="$2" name="$3"
  jq -e --arg p "$name" '(.projects // {}) | has($p)' "$graph_file" >/dev/null 2>&1 && return 0
  jq -e --arg p "$name" 'any(.repos[]?; .name == $p and .clone == true)' \
    "$(get_repos_json_path "$workspace")" >/dev/null 2>&1 && return 0
  [[ -e "$workspace/$name/.git" ]]
}

# Exits 2: the name is neither a command nor a project. $2 says why no project
# could match when that is not obvious.
_launch_reject_unknown() {
  local name="$1" why="${2:-}" graph_file="${3:-}" hint=""
  local closest
  closest=$(
    {
      _launch_command_names
      [[ -n "$graph_file" ]] && list_all_projects "$graph_file" 2>/dev/null
    } | _launch_closest_name "$name"
  ) || true
  [[ -n "$closest" ]] && hint=" Did you mean '$closest'?"
  log_error "unknown command or project: $name$why.$hint See: mra --help" "mra"
  exit 2
}

mra_cmd_launch_projects() {
  # Treat as project names
  local projects=() with_deps=false depth="" no_sync=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --with-deps) with_deps=true; shift ;;
      --depth)
        mra_require_depth "${2-}"
        depth="$2"; shift 2 ;;
      --no-sync) no_sync=true; shift ;;
      -*) log_error "unknown option: $1" "mra"; exit 1 ;;
      *) projects+=("$1"); shift ;;
    esac
  done

  # User-typed project names are joined onto the workspace path
  # downstream (launch, sync, deps); reject traversal here (TM-001).
  if (( ${#projects[@]} > 0 )); then
    local p
    for p in "${projects[@]}"; do
      validate_project_name "$p" || exit 1
    done
  fi

  # Outside a workspace no name can be a project, so a name given there is
  # reported as unknown. With no name, the plain "not in a workspace" stands.
  local workspace
  if (( ${#projects[@]} > 0 )); then
    workspace=$(resolve_workspace 2>/dev/null) \
      || _launch_reject_unknown "${projects[0]}" " (not in a workspace, so no project is known)"
  else
    workspace=$(resolve_workspace)
  fi
  local graph_file
  graph_file=$(get_dep_graph_path "$workspace")

  # Before the preflight and the sync: a mistyped command must not reach
  # either. The launch below clones, pulls and starts an interactive session.
  if (( ${#projects[@]} > 0 )); then
    for p in "${projects[@]}"; do
      _launch_is_project "$workspace" "$graph_file" "$p" \
        || _launch_reject_unknown "$p" "" "$graph_file"
    done
  fi

  run_preflight || true

  # Auto-scan
  if [[ "$(config_get autoScan)" == "true" ]]; then
    log_progress "auto-scanning for changes" "scan"
  fi

  # Sync
  if [[ "$no_sync" == "false" ]]; then
    local git_org
    git_org=$(jq -r '.gitOrg' "$graph_file")
    sync_from_repos_json "$workspace" "$git_org"
  fi

  # Resolve deps
  if [[ "$with_deps" == "true" ]]; then
    local resolved_depth="${depth:-$(config_get depthDefault)}"
    local resolved_projects
    resolved_projects=$(
      for p in ${projects[@]+"${projects[@]}"}; do
        resolve_with_deps "$p" "$resolved_depth" "$graph_file"
      done | sort -u
    )
    projects=()
    while IFS= read -r p; do
      [[ -n "$p" ]] && projects+=("$p")
    done <<< "$resolved_projects"
  fi

  launch_claude "$workspace" "$graph_file" ${projects[@]+"${projects[@]}"}
}
