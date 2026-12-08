#!/usr/bin/env bash
# Usage text: one source for the top-level table, each command's --help, and
# the usage line a command prints when its arguments are wrong.
#
# In the Commands section a `~` ends a command's synopsis. What follows on the
# line, or on the next lines that start with `~`, is its description. The `~`
# is never printed, so the table reads as written with it removed. A command
# with several forms (branch, rollback) has one entry per form.
#
# A synopsis ended by `~~` marks a command whose arguments are free text or
# arbitrary values (a question, a config value, a file path handed to the
# protocol). There `--help` is help only as the first argument; later it is
# the user's text. Every other command answers `--help` anywhere before `--`.
#
# tests/test_dispatch_args.sh fails if a command has no entry here.

# shellcheck shell=bash

_mra_usage_source() {
  cat <<'USAGE'
Usage: mra <command|project...> [options]

Commands:
  init <path> --git-org <url>~   Initialize a workspace
  scan [path]~                   Re-scan dependency graph
  deps [project]~                Show dependency graph
  config <key> <value>~~          Set configuration
  config project-memory on|off~~  Load each project's CLAUDE.md/AGENTS.md/.claude/rules (default on)
  alias <name> <path>~~           Create workspace alias
  clean [--logs-older-than Nd]~  Clean orphan containers and old logs
  db [setup|status|import]~      Manage databases
  doctor [project]~              Verify environment health
  ask <project> "<question>"~~   Query codebase via Claude
  export [project]~              Export project context files
  test <project> [--integration|--mock]~  Run tests in Docker
  status~                        Show workspace status overview
  log [project]~                 View operation history
  diff~                          Show cross-repo diff summary
  open <project> [--with-deps]~  Open project in IDE
  watch <project|--all>~         Watch files and auto-test on change
  setup <project|--all>~         Auto-install dependencies
  graph [--mermaid|--dot]~       Visualize dependency graph
  cost [--reset]~                Show Claude API usage
  template [repos|db|deps|all]~  Generate config templates
  ci <project> [--with-review]~ Generate GitHub Actions workflow
  snapshot [name]~               Create a state snapshot
  snapshots~                     List all snapshots
  rollback <project> [name] [--force] [--ignore-integrity]~
~                                Rollback project to snapshot (asks before destroying)
  rollback --all [name] [--force] [--ignore-integrity]~
~                                Rollback all projects (single confirmation for the batch)
  trust <project>~               Grant Docker trust for project (records in .collab/trusted-projects.json)
  dashboard~                    Interactive terminal dashboard
  federation <subcommand>~       Multi-workspace contract management
  notify [setup|status|test]~    Manage notifications
  lint <project|--all>~          Check JS/TS BLOCKER rules
  sync [--safe] [--push] [--dry-run] [--review] [--json]~  Clone/pull; --safe ff-only; --push pushes; --review auto-reviews; --json per-repo {repo,action,ok} array (not with --review)
  branch status [--all] [--fetch] [--json]~  Cross-repo branch overview (default: repos needing attention; --json: machine-readable array of all repos)
  branch new <name> [repos...]~  Create+checkout a branch across repos
  branch switch <name>~          Switch repos that have <name> to it
  branch pr [--base <ref>] [--dry-run] [--json] [repos...]~  Push feature branches and open PRs across repos (deps first; repos... = subset)
  branch merge [--strategy S] [--dry-run] [--delete-branch] [--wait-ci] [--ci-timeout <sec>] [--json] [repos...]~  Merge open PRs across repos (deps first; mergeable+CI gated; --wait-ci polls CI; repos... = subset)
  review <project> [--pr N] [--base <ref>] [--range A..B] [--head <ref>] [--working] [--provider claude|codex|fallback|dual] [--model M] [--strategy light|standard|debate] [--no-debate] [--personas]~  Code review
  integration describe|doctor|review~~  Versioned machine integration protocol
  plan <project> "<task>" [--model M] [--dual]~  Multi-expert plan; --dual = claude+codex council
  prd [projects…] [--no-sync]~      Interactive cross-repo PRD/spec planner (writes .collab/, opens no issues)
  prd --new <name>~              Plan a new (greenfield) project the same way
  prd-issues --req <ID> [--confirm] [--dry-run]~   Apply: open the planned issues (operator-run, TTY-gated)
  prd-scaffold --req <ID> [--confirm] [--dry-run]~   Apply: create the greenfield-planned repos (operator-run, TTY-gated)
  prd-render <path>~                 Render a .collab markdown file to .html
  dev <project> "<task>" [--base R] [--model M] [--max-rounds N] [--no-pr] [--auto-approve] [--resume] [--dry-run]~
~                                Autonomous implement->review->fix->PR loop (headless)
  test-audit <project> [--model M]~     Audit tests vs Kent Beck 11 principles
  analyze <project> [--ref R] [--model M]~  Generate/update project knowledge base (PKB)
  pkb-status <project> [--json]~  PKB health: missing|incomplete|invalid|stale|fresh|unknown
  why <project> <path>[:<start>-<end>] [--ref <ref>] [--as-account <login>] [--json]~
~                                Which changes and PRs produced these lines at one SHA, with their sources quoted (no model)
  why <project> --capture-diff <base>...<head> [--json]~
~                                Capture the history a review of that diff reads into the knowledge store (online)
  eval-review <project> --pr <N> [--baseline <file>] [--strategy S]~  Score AI review against a human baseline
  eval-probe [--out <file>]~            Deterministic PKB probe (no LLM): fixed cases, SHA-stamped report
  eval-ablation <project> [--base R] [--pr N] [--model M]~  Run 2x2 PKB/structural ablation arms
  --all~                         Load all projects
  <project...>~                  Load specific projects

Options:
  --with-deps                   Include upstream/downstream dependencies
  --depth N                     Dependency traversal depth (default: 1)
  --no-sync                     Skip git sync
  --help                        Show this help
USAGE
}

usage() {
  _mra_usage_source | tr -d '~'
}

# mra_usage_for <command>: every form of one command, as
#   Usage: mra <synopsis>
#     <description>
# Returns 1 and prints nothing when the command has no entry.
mra_usage_for() {
  _mra_usage_source | awk -v cmd="$1" '
    /^Commands:/ { sec = 1; next }
    sec && /^$/  { sec = 0 }
    !sec         { next }
    /^~/ {
      if (hit) { d = $0; sub(/^~ */, "", d); print "  " d }
      next
    }
    {
      cut = index($0, "~")
      syn = substr($0, 3, cut - 3)
      desc = substr($0, cut + 1); sub(/^~? */, "", desc)
      split(syn, word, " ")
      hit = (word[1] == cmd)
      if (hit) {
        print "Usage: mra " syn
        if (desc != "") print "  " desc
        found = 1
      }
    }
    END { exit found ? 0 : 1 }
  '
}

# mra_usage_line <command>: the first form on one line, for error messages.
mra_usage_line() {
  local first
  first=$(mra_usage_for "$1" | head -1)
  printf 'usage: %s' "${first#Usage: }"
}

# mra_reject_args <command> <tag> [args...]: for a command that takes no
# arguments. Exits 1 on the first one instead of ignoring it.
mra_reject_args() {
  local command="$1" tag="$2"
  shift 2
  [[ $# -eq 0 ]] && return 0
  case "$1" in
    -*) log_error "unknown option: $1 ($(mra_usage_line "$command"))" "$tag" ;;
    *)  log_error "unexpected argument: $1 ($(mra_usage_line "$command"))" "$tag" ;;
  esac
  exit 1
}

# mra_require_depth <value-or-empty>: the value after --depth. Exits 1 unless
# it is a non-negative integer, so a flag that follows a forgotten value is
# not consumed as the depth.
mra_require_depth() {
  [[ "${1-}" =~ ^[0-9]+$ ]] && return 0
  log_error "--depth requires a non-negative integer${1:+, got: $1}" "mra"
  exit 1
}

# True when the command's table entry ends its synopsis with `~~`.
mra_usage_takes_free_text() {
  _mra_usage_source | awk -v cmd="$1" '
    /^Commands:/ { sec = 1; next }
    sec && /^$/  { sec = 0 }
    !sec || /^~/ { next }
    {
      cut = index($0, "~")
      split(substr($0, 3, cut - 3), word, " ")
      if (word[1] == cmd && substr($0, cut, 2) == "~~") found = 1
    }
    END { exit found ? 0 : 1 }
  '
}

# mra_help_requested <command> [args...]: true when the arguments ask for
# help. A leading --help always does. A later one does up to `--`, unless the
# command takes free text. The table is read only when a later one is found,
# so an ordinary call pays nothing for it.
mra_help_requested() {
  local command="$1" arg
  shift
  case "${1-}" in
    --help|-h) return 0 ;;
  esac
  for arg in "$@"; do
    case "$arg" in
      --) return 1 ;;
      --help|-h)
        if mra_usage_takes_free_text "$command"; then return 1; fi
        return 0 ;;
    esac
  done
  return 1
}
