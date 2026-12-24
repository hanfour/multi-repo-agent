#!/usr/bin/env bash
# bash 4.4 or newer: namerefs, associative arrays, and empty arrays under
# `set -u`. Checked here, in syntax every bash reads, because an older one
# (macOS ships 3.2 as /bin/bash) otherwise dies while loading a library with a
# parse error that names neither the cause nor the cure, and exits 0.
_mra_bash_supported() {
  [[ "$1" -gt 4 || ( "$1" -eq 4 && "$2" -ge 4 ) ]]
}
if ! _mra_bash_supported "${BASH_VERSINFO[0]:-0}" "${BASH_VERSINFO[1]:-0}"; then
  echo "mra needs bash 4.4 or newer; this is bash ${BASH_VERSION:-unknown} (${BASH:-bash})." >&2
  echo "Install one (macOS: brew install bash) and put it before /bin/bash on PATH." >&2
  exit 2
fi
set -euo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Libraries, in load order. Order is significant — lib/review-verdict.sh mints
# the run's sentinel token at source time, and later files read it — so this
# stays an explicit ordered list rather than a glob over lib/*.sh.
#
# Kept as data rather than 78 hand-written `source` lines, which were most of
# what pushed this file over the project's 800-line ceiling (#39).
# tests/test_lib_loader.sh fails if a lib/*.sh exists that this list omits.
MRA_LIBS=(
  colors agent-identity usage lock claude-invoke review-verdict args security-log backtest-hunks
  backtest-groundtruth backtest-blame backtest-metrics review-eval review-qualification
  project-path url-policy validate config project-memory
  preflight detect-type sync branch branch-ops
  review-select pr-ops deps repos init
  launch workflow alias cleanup db
  doctor structural scan ask export
  docker-exec test-runner change-detector integration-test status
  log-viewer diff-summary open-ide watch setup-project
  graph cost template ci snapshot
  dashboard federation notify lint review-diff
  review-prompt stack-versions review-context codex-events review-provider review-json review-strategy
  review-pr-discussion review-pr-threads review-adjudication review-premise review-refute review-exec-verify review-post review review-protocol review-debate
  review-debate-agents personas review-personas plan-council model-provider
  corpus-targets corpus-fetch corpus-filter corpus-internal corpus-materialize
  rule-schema taxonomy-classes rule-inject
  review-rules-context
  test-audit pkb pkb-cache pkb-query pkb-prompts pkb-source
  eval eval-probe eval-ablation dev-agent dev
  prd prd-issues prd-scaffold
  why-github why-evidence why why-render review-why
  cmd-workspace cmd-repo cmd-review cmd-prd cmd-launch cmd-knowledge
)

for _mra_lib in "${MRA_LIBS[@]}"; do
  # Path is built from the list above, not from input.
  # shellcheck source=/dev/null
  source "$MRA_DIR/lib/${_mra_lib}.sh"
done
unset _mra_lib


resolve_workspace() {
  local workspace=""

  # Check if running from alias (set by wrapper function)
  if [[ -n "${MRA_WORKSPACE:-}" ]]; then
    workspace="$MRA_WORKSPACE"
  else
    # Try to detect workspace from current directory
    local current_dir
    current_dir=$(pwd)
    # Check if we're in a workspace or its subdirectory
    if [[ -f "$current_dir/.collab/dep-graph.json" ]]; then
      workspace="$current_dir"
    elif [[ -f "$(dirname "$current_dir")/.collab/dep-graph.json" ]]; then
      workspace="$(dirname "$current_dir")"
    fi
  fi

  if [[ -z "$workspace" ]]; then
    log_error "not in a workspace (run: mra init <path> --git-org <url>)" "mra"
    exit 1
  fi

  echo "$workspace"
}

# Commands dispatch by convention: `mra <name>` runs mra_cmd_<name>, with dashes
# in the name turned into underscores. Anything with no handler goes to the
# launch path, which refuses a name that is not a project in the workspace.
# Adding a command means adding mra_cmd_<name> to a lib/cmd-*.sh and its usage
# to lib/usage.sh; nothing here changes (#39).
#
# The `declare -F` gate means only a defined function is ever invoked, so a
# crafted argument cannot reach anything else. (A function exported into the
# environment could add or shadow a command, but whoever controls that
# environment can already run anything as this user.)
_mra_handler_for() {
  case "$1" in
    --all) printf 'mra_cmd_all' ;;
    *)     printf 'mra_cmd_%s' "${1//-/_}" ;;
  esac
}

main() {
  local command="${1:-}"

  if [[ -z "$command" || "$command" == "--help" || "$command" == "-h" ]]; then
    usage
    exit 0
  fi

  # Help is answered here, before any handler parses the arguments, so no
  # command can act on `--help` or need a config or a workspace to explain
  # itself.
  if mra_help_requested "$@"; then
    mra_usage_for "$command" || usage
    exit 0
  fi

  apply_project_memory_env || { config_explain_unreadable; exit 2; }

  local handler
  handler=$(_mra_handler_for "$command")
  if declare -F "$handler" >/dev/null 2>&1; then
    "$handler" "$@"
  else
    mra_cmd_launch_projects "$@"
  fi
}

main "$@"
