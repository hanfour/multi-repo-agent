#!/usr/bin/env bash
# What a person, a maintainer or an agent can rely on when they type a command
# wrong: an unknown name is refused before the workspace is touched, --help
# never acts, an argument a command does not understand is an error, and a
# missing config file says so.
#
# Everything runs through bin/mra.sh in a temp workspace with claude, codex,
# docker and gh stubbed. git is wrapped to record its calls, so "nothing was
# synced" is asserted from what git was asked to do.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MRA="$MRA_DIR/bin/mra.sh"

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }

ROOT=$(mktemp -d)
WS="$ROOT/ws"; STUB="$ROOT/stub"; CALLS="$ROOT/calls"
mkdir -p "$WS/.collab" "$STUB" "$CALLS"
REAL_GIT=$(command -v git)

printf '%s\n' '{"projects":{"api":{"type":"node"}},"gitOrg":"/nonexistent/org"}' \
  > "$WS/.collab/dep-graph.json"
printf '%s\n' '{"repos":[{"name":"pending","clone":true},{"name":"skipped","clone":false}]}' \
  > "$WS/.collab/repos.json"
for repo in api loose; do
  "$REAL_GIT" -C "$WS" init -q -b main "$repo"
  "$REAL_GIT" -C "$WS/$repo" -c user.email=t@t.t -c user.name=t commit -q --allow-empty -m c1
done

# ssh is stubbed too: the launch preflight probes a git host with it.
for tool in claude codex docker gh ssh; do
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/%s"\nexit 0\n' "$CALLS" "$tool" > "$STUB/$tool"
  chmod +x "$STUB/$tool"
done
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/git"\nexec "%s" "$@"\n' "$CALLS" "$REAL_GIT" > "$STUB/git"
chmod +x "$STUB/git"

# run <args...>: sets $out (stdout+stderr, ANSI stripped) and $rc.
run() {
  out=$(cd "${RUN_CWD:-$WS}" && PATH="$STUB:$PATH" MRA_WORKSPACE="${RUN_WORKSPACE-$WS}" \
        MRA_CLAUDE_BIN="$STUB/claude" MRA_CODEX_BIN="$STUB/codex" \
        perl -e 'alarm 30; exec @ARGV' bash "$MRA" "$@" </dev/null 2>&1)
  rc=$?
  out=$(printf '%s' "$out" | sed -E $'s/\x1b\\[[0-9;]*m//g')
}

# run_cfg <config> <args...>: the same, against a config and a HOME of the
# test's own, for commands that write to either.
run_cfg() {
  out=$(cd "$WS" && PATH="$STUB:$PATH" MRA_WORKSPACE="$WS" MRA_CONFIG="$1" HOME="$HOME_DIR" \
        MRA_CLAUDE_BIN="$STUB/claude" MRA_CODEX_BIN="$STUB/codex" \
        perl -e 'alarm 30; exec @ARGV' bash "$MRA" "${@:2}" </dev/null 2>&1); rc=$?
  out=$(printf '%s' "$out" | sed -E $'s/\x1b\\[[0-9;]*m//g')
}
CFG="$ROOT/config.json"; HOME_DIR=$(mktemp -d "$ROOT/home.XXXXXX")
fresh_cfg()  { cp "$MRA_DIR/config.json" "$CFG"; HOME_DIR=$(mktemp -d "$ROOT/home.XXXXXX"); }
home_files() { find "$HOME_DIR" -type f | wc -l | tr -d ' '; }

reset_calls() { rm -f "$CALLS"/*; }
called()      { [[ -s "$CALLS/$1" ]]; }
synced()      { grep -Eq '(^| )(clone|pull|fetch)( |$)' "$CALLS/git" 2>/dev/null; }
# Everything in the workspace except git's own bookkeeping.
ws_state()    { (cd "$WS" && find . -path '*/.git/*' -prune -o -type f -print0 | sort -z | xargs -0 cksum); }

expect_rc()   { if [[ "$rc" == "$2" ]]; then ok "$1"; else fail "$1 — expected exit $2, got $rc: $out"; fi; }
expect_fail() { if [[ "$rc" != 0 ]]; then ok "$1"; else fail "$1 — expected a non-zero exit: $out"; fi; }
expect_has()  { if [[ "$out" == *"$2"* ]]; then ok "$1"; else fail "$1 — expected [$2] in: $out"; fi; }
expect_not()  { if [[ "$out" != *"$2"* ]]; then ok "$1"; else fail "$1 — did not expect [$2] in: $out"; fi; }
expect_one_line() {
  local n; n=$(printf '%s\n' "$out" | grep -c .)
  if [[ "$n" == 1 ]]; then ok "$1"; else fail "$1 — expected one line, got $n: $out"; fi
}

# --- 1. an unknown name is not a project ------------------------------------
for typo in stauts help version; do
  reset_calls; before=$(ws_state)
  run "$typo"
  expect_rc  "'$typo' exits 2" 2
  expect_has "'$typo' is named in the error" "unknown command or project: $typo"
  called claude && fail "'$typo' launched claude" || ok "'$typo' does not launch claude"
  synced && fail "'$typo' synced the workspace: $(cat "$CALLS/git")" || ok "'$typo' does not sync"
  [[ "$(ws_state)" == "$before" ]] && ok "'$typo' leaves the workspace as it was" \
    || fail "'$typo' changed the workspace"
done

run stauts;  expect_has "the closest command is suggested" "status"
run help;    expect_has "'help' points at --help" "--help"

reset_calls; run api nope --no-sync
expect_rc "one unknown name among real ones exits 2" 2
called claude && fail "a launch with an unknown name reached claude" || ok "no launch when any name is unknown"

reset_calls; run skipped --no-sync
expect_rc "a repo the manifest says not to clone is not a project" 2

RUN_CWD="$ROOT" RUN_WORKSPACE="" run stauts
expect_rc  "an unknown name outside a workspace exits 2" 2
expect_has "and still says what was unknown" "unknown command or project: stauts"

# Real projects launch as before: in the graph, a git repo the graph has not
# scanned yet, and a repo the manifest will clone on the next sync.
for project in api loose pending; do
  reset_calls; run "$project" --no-sync
  expect_rc "'$project' launches" 0
  called claude && ok "'$project' reaches claude" || fail "'$project' did not reach claude: $out"
done
# A linked worktree's or a submodule's .git is a file, not a directory.
"$REAL_GIT" -C "$WS/api" worktree add -q "$WS/wt" -b wt-branch
[[ -f "$WS/wt/.git" ]] || fail "fixture: the worktree's .git should be a file"
reset_calls; run wt --no-sync
expect_rc "a git worktree in the workspace launches" 0
called claude && ok "the worktree reaches claude" || fail "the worktree did not reach claude: $out"

reset_calls; run api --no-sync
grep -q -- "--add-dir $WS/api" "$CALLS/claude" 2>/dev/null && ok "the project directory is passed to claude" \
  || fail "claude was not given the project directory"
run api --bogus;  expect_rc "an unknown launch option still exits 1" 1

# --- 2. --help prints usage, exits 0, does nothing ---------------------------
commands=$(sed -n 's/^mra_cmd_\([a-z_]*\)().*/\1/p' "$MRA_DIR"/lib/cmd-*.sh \
  | grep -v '^launch_projects$' | sed 's/^all$/--all/; s/_/-/g')
[[ $(printf '%s\n' $commands | wc -l) -gt 40 ]] && ok "command list read from the handlers" \
  || fail "could not read the command list"

run --help; top="$out"
before=$(ws_state); reset_calls
bad_help=""; bad_table=""
for c in $commands; do
  run "$c" --help
  [[ "$rc" == 0 && "$out" == "Usage: mra $c"* ]] || bad_help="$bad_help $c(rc=$rc)"
  while IFS= read -r line; do
    [[ "$line" == "Usage: mra "* ]] || continue
    [[ "$top" == *"  ${line#Usage: mra }"* ]] || bad_table="$bad_table $c"
  done <<< "$out"
done
[[ -z "$bad_help" ]]  && ok "every command answers --help with its usage and exit 0" \
  || fail "--help did not print usage with exit 0 for:$bad_help"
[[ -z "$bad_table" ]] && ok "the top-level table shows each command's own usage" \
  || fail "the top-level table disagrees with:$bad_table"
[[ "$(ws_state)" == "$before" ]] && ok "--help on every command changes nothing in the workspace" \
  || fail "--help changed the workspace: $(ls "$WS/.collab")"
for tool in claude codex docker gh; do
  called "$tool" && fail "--help ran $tool: $(head -3 "$CALLS/$tool")"
done
synced && fail "--help synced the workspace" || ok "--help runs no tool and no sync"

run snapshot -h;        expect_rc "-h is the same as --help" 0
expect_has "-h prints the command's usage" "Usage: mra snapshot"
run review api --help;  expect_rc "--help after other arguments still exits 0" 0
run stauts --help;      expect_rc "--help on an unknown name shows the general usage" 0
expect_has "general usage lists commands" "Commands:"

# Where a command takes free text or arbitrary values, only a leading --help
# is a request for help. Anything later is the user's text.
reset_calls; run ask api explain -h
expect_not "a question containing -h is not a request for help" "Usage: mra ask"
grep -q -- 'explain -h' "$CALLS/claude" 2>/dev/null && ok "the question reaches the model whole" \
  || fail "the question did not reach the model: $out"
run ask -h;            expect_has "ask -h is still help" "Usage: mra ask"
fresh_cfg; run_cfg "$CFG" config output-language --help
expect_rc "a config value that looks like --help is a value" 0
[[ "$(jq -r .outputLanguage "$CFG")" == "--help" ]] && ok "and is stored" || fail "the value was not stored: $out"
run config --help;     expect_has "config --help is still help" "Usage: mra config"
run alias -h;          expect_has "alias -h is still help" "Usage: mra alias"
run integration --help; expect_rc "integration --help is help" 0
run integration review --help
expect_rc  "integration passes later arguments to the protocol parser" 2
expect_has "which answers as it always did" "unknown integration review option: --help"

run dev --help;  expect_has "dev usage lists --model" "--model"
run prd --help;  expect_has "prd usage lists --new" "--new"
run review --help; review_usage=$(printf '%s\n' "$out" | head -1)
missing=""
for flag in $(sed -n '/^review_project()/,/^}/p' "$MRA_DIR/lib/review.sh" | sed -n 's/^ *\(--[a-z-]*\))$/\1/p') --personas; do
  [[ "$review_usage" == *"$flag"* ]] || missing="$missing $flag"
done
[[ -z "$missing" ]] && ok "review usage lists every flag review accepts" \
  || fail "review usage omits:$missing"
run review
expect_has "a review usage error prints the same usage" "${review_usage#Usage: }"

# A usage line typed into a handler is a second copy that drifts from the
# table. rollback keeps one line that covers both of its forms.
stray=$(grep -n '"usage: mra ' "$MRA_DIR"/lib/cmd-*.sh | grep -v 'mra rollback <project|--all>' \
  | grep -v -e 'mra analyze ' -e 'mra pkb-status ' || true)
[[ -z "$stray" ]] && ok "handlers take their usage line from lib/usage.sh" \
  || fail "usage text duplicated in a handler: $stray"

# --- 3. arguments a command does not understand ------------------------------
reset_calls; run init --bogus "$ROOT/newws" --git-org /nonexistent/org
expect_fail "init rejects an unknown flag"
expect_has  "init names the flag" "unknown option: --bogus"
[[ ! -e "$ROOT/newws" && ! -e "$WS/--bogus" ]] && ok "init created nothing" || fail "init created a workspace"
run init "$ROOT/a" "$ROOT/b" --git-org /nonexistent/org
expect_fail "init rejects a second path"
[[ ! -e "$ROOT/a" && ! -e "$ROOT/b" ]] && ok "init with two paths created nothing" || fail "init created a workspace"

reset_calls; run clean --bogus
expect_fail "clean rejects an unknown argument"
called docker && fail "clean ran docker before rejecting" || ok "clean rejected before touching docker"
run clean --logs-older-than soon
expect_fail "clean rejects a non-numeric age"

reset_calls; run --all --bogus
expect_fail "--all rejects an unknown argument"
called claude && fail "--all launched despite the unknown argument" || ok "--all did not launch"
synced && fail "--all synced despite the unknown argument" || ok "--all did not sync"

for bad in "--depth --no-sync" "--depth deep --no-sync" "--depth -1 --no-sync"; do
  for target in --all api; do
    reset_calls
    # shellcheck disable=SC2086  # $bad is a list of arguments
    run "$target" $bad
    expect_rc "'$target $bad' exits 1" 1
    called claude && fail "'$target $bad' launched" || ok "'$target $bad' did not launch"
    synced && fail "'$target $bad' synced" || ok "'$target $bad' did not sync"
  done
done
reset_calls; run api --with-deps --depth 2 --no-sync
expect_rc "a numeric --depth still launches" 0

run init "$ROOT/orgws" --git-org --bogus
expect_fail "init rejects a flag where the git org should be"
[[ ! -e "$ROOT/orgws" ]] && ok "and created nothing" || fail "init created a workspace"

fresh_cfg; before_cfg=$(cksum < "$CFG")
run_cfg "$CFG" config auto-scan off --dry-run
expect_fail "config rejects an argument after the value"
[[ "$(cksum < "$CFG")" == "$before_cfg" ]] && ok "and wrote nothing" || fail "config wrote despite the extra argument"
run_cfg "$CFG" config output-language zh-TW
expect_rc "a value with a dash inside is still a value" 0
[[ "$(jq -r .outputLanguage "$CFG")" == "zh-TW" ]] && ok "and is stored" || fail "zh-TW was not stored"

fresh_cfg; before_cfg=$(cksum < "$CFG")
run_cfg "$CFG" alias work "$WS" --dry-run
expect_fail "alias rejects a flag where the git org should be"
[[ "$(cksum < "$CFG")" == "$before_cfg" && "$(home_files)" == 0 ]] && ok "and wrote neither the config nor a shell rc" \
  || fail "alias wrote despite the flag"
run_cfg "$CFG" alias work "$WS" git@example.com:org extra
expect_fail "alias rejects a fourth argument"
[[ "$(cksum < "$CFG")" == "$before_cfg" && "$(home_files)" == 0 ]] && ok "and wrote nothing" || fail "alias wrote despite the extra argument"
run_cfg "$CFG" alias work "$WS"
expect_rc "a plain alias still works" 0
[[ "$(jq -r .aliases.work.workspace "$CFG")" == *"/ws" ]] && ok "and is recorded" || fail "the alias was not recorded: $out"

run graph --foo;      expect_fail "graph rejects an unknown flag"
expect_one_line       "graph says so in one line"
run graph --mermaid;  expect_rc "graph --mermaid still works" 0
run cost --rest;      expect_fail "cost rejects an unknown flag"
run cost;             expect_rc "cost still works" 0
run scan --bogus;     expect_fail "scan rejects a flag as a workspace path"
run status extra;     expect_fail "status rejects an argument it would ignore"
run status;           expect_rc "status still works" 0

for c in config alias; do
  run "$c" lonely
  expect_fail "$c with one argument fails"
  expect_has  "$c prints its usage" "usage: mra $c"
  expect_not  "$c does not die on an unbound variable" "unbound variable"
done

run rollback api --forse
expect_fail "rollback rejects an unknown flag"
expect_has  "rollback names the flag" "unknown option: --forse"
expect_not  "the flag was not looked up as a snapshot" "not found"

before=$(ws_state)
run snapshot -x
expect_fail "snapshot rejects a name starting with -"
run snapshot one two
expect_fail "snapshot rejects a second name"
[[ "$(ws_state)" == "$before" ]] && ok "rejected snapshots wrote nothing" || fail "a rejected snapshot was written"
run snapshot keep
expect_rc "a normal snapshot name still works" 0
jq -e '.[] | select(.name == "keep")' "$WS/.collab/snapshots/snapshots.json" >/dev/null 2>&1 \
  && ok "the snapshot was recorded" || fail "the snapshot was not recorded"

for c in prd-issues prd-scaffold; do
  run "$c" --req
  expect_fail "$c --req with no value fails"
  expect_has  "$c says --req needs a value" "--req requires a value"
  expect_not  "$c does not die on an unbound variable" "unbound variable"
  run "$c" --req ../../etc
  expect_fail "$c rejects an id that is not an id"
  expect_has  "$c names the bad id" "invalid requirement id"
done

run review api --strategy deabte --range HEAD..HEAD
expect_fail "review rejects an unknown strategy"
expect_has  "review names the strategy and the choices" "light|standard|debate"
expect_one_line "review says so in one line"
run review api --strategy standard --range HEAD..HEAD
expect_rc "a valid strategy still runs" 0

# --- 4. a missing config file says so ----------------------------------------
run_cfg "$ROOT/no-config.json" status
expect_rc  "a missing config still exits 2" 2
expect_has "and names the file" "config file not found: $ROOT/no-config.json"
printf 'not json\n' > "$ROOT/bad-config.json"
run_cfg "$ROOT/bad-config.json" status
expect_rc  "an unreadable config exits 2" 2
expect_has "and names the file" "$ROOT/bad-config.json"
run_cfg "$ROOT/no-config.json" --help
expect_rc  "--help works without a config" 0
expect_has "and prints the usage" "Commands:"
run_cfg "$ROOT/no-config.json" status --help
expect_rc  "a command's --help works without a config" 0

# --- 5. what scripts depend on is unchanged ----------------------------------
run --help
expect_rc  "mra --help exits 0" 0
expect_has "mra --help lists pkb-status" "  pkb-status <project> [--json]  PKB health: missing|incomplete|invalid|stale|fresh|unknown"
run pkb-status
expect_rc  "pkb-status with no project exits 1" 1
expect_has "with its usage" "usage: mra pkb-status <project> [--json]"
run integration
expect_rc  "integration with no subcommand exits 2" 2
expect_has "with its usage" "usage: mra integration describe|doctor|review"

chmod -R u+w "$ROOT" 2>/dev/null || true; rm -rf "$ROOT"
echo "---"; echo "Passed: $pass"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
