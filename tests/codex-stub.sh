#!/usr/bin/env bash
# Test doubles for the codex CLI. Sourced by tests, never run by test.sh.
#
# mra asks `codex exec --help` whether --json exists before it calls codex
# (lib/codex-events.sh). A stub must answer that question without running its
# body, or the question counts as an attempt and runs whatever the body does.

# codex_stub <path> <json|plain> <body>: a codex whose help lists --json (json)
# or does not (plain, an older codex), and which runs <body> for anything else.
codex_stub() {
  local path="$1" mode="$2" body="$3" help='  -o, --output-last-message <FILE>'
  [[ "$mode" == "json" ]] && help+=$'\n      --json'
  {
    printf '#!/usr/bin/env bash\n'
    printf 'if [[ "${1:-} ${2:-}" == "exec --help" ]]; then\ncat <<'"'"'HELP'"'"'\n%s\nHELP\nexit 0\nfi\n' "$help"
    printf '%s\n' "$body"
  } > "$path"
  chmod +x "$path"
}

# codex_events_agent_message <text>: one agent_message event, as codex writes it.
codex_events_agent_message() {
  jq -cn --arg t "$1" '{type:"item.completed",item:{id:"item_9",type:"agent_message",text:$t}}'
}

# codex_events_command <command> <output> [exit]: a command the model ran, as
# its started and completed events.
codex_events_command() {
  jq -cn --arg c "$1" '{type:"item.started",item:{id:"item_8",type:"command_execution",command:$c,aggregated_output:"",exit_code:null,status:"in_progress"}}'
  jq -cn --arg c "$1" --arg o "$2" --argjson x "${3:-0}" \
    '{type:"item.completed",item:{id:"item_8",type:"command_execution",command:$c,aggregated_output:$o,exit_code:$x,status:"completed"}}'
}
