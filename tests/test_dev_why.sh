#!/usr/bin/env bash
# The `mra dev` agent may run `mra why` for its own project, through this mra's
# own entry point and nothing broader, and is told to read the history of lines
# before it changes or deletes them. A stub claude records what it was handed.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$MRA_DIR/lib/colors.sh"
source "$MRA_DIR/lib/agent-identity.sh"
source "$MRA_DIR/lib/dev-agent.sh"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/mra-dev-why.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
errors=0; passes=0
ok()   { echo "PASS: $1"; passes=$((passes + 1)); }
fail() { echo "FAIL: $1"; errors=$((errors + 1)); }

config_get() { printf 'null'; }
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$TMP/widget"
cat > "$TMP/claude" <<STUB
#!/usr/bin/env bash
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -p) printf '%s' "\$2" > "$TMP/prompt"; shift ;;
    --allowedTools) printf '%s' "\$2" > "$TMP/tools"; shift ;;
  esac
  shift
done
printf '%s %s %s %s' "\${GIT_AUTHOR_NAME-unset}" "\${GIT_AUTHOR_EMAIL-unset}" "\${GIT_COMMITTER_NAME-unset}" "\${GIT_COMMITTER_EMAIL-unset}" > "$TMP/committer"
STUB
chmod +x "$TMP/claude"
export MRA_DEV_CLAUDE_BIN="$TMP/claude"
unset MRA_DEV_ALLOWED_TOOLS

arg_after() { if [[ "$1" == -p ]]; then cat "$TMP/prompt"; else cat "$TMP/tools"; fi; }
WHY_TOOL="Bash($MRA_DIR/bin/mra.sh why widget:*)"

_dev_run_agent "$TMP/widget" implement "add a feature" widget >/dev/null
tools=$(arg_after --allowedTools)
[[ ",$tools," == *",$WHY_TOOL,"* ]] \
  && ok "the default tools allow this mra's own why command for the project" \
  || fail "default tools lack [$WHY_TOOL]: [$tools]"
[[ ",$tools," == *",Bash(git:*),"* && ",$tools," == *",Edit,"* ]] \
  && ok "the existing default tools are kept" || fail "existing defaults changed: [$tools]"
[[ "$tools" != *"Bash(mra"* && "$tools" != *"Bash(*"* && "$tools" != *"Bash($MRA_DIR/bin/mra.sh:"* ]] \
  && ok "no broader Bash pattern is added" || fail "a broad Bash pattern was added: [$tools]"

prompt=$(arg_after -p)
[[ "$prompt" == *"$MRA_DIR/bin/mra.sh why widget"* ]] \
  && ok "the prompt names the exact command to run" || fail "the prompt does not name the why command"
[[ "$prompt" == *"Before you change or delete existing lines"* ]] \
  && ok "the prompt says to run it before changing or deleting lines" || fail "no before-changing instruction"
[[ "$prompt" == *"say so in your summary"* ]] \
  && ok "the prompt says a failed lookup is reported, not skipped" || fail "no failure-reporting instruction"

_dev_run_agent "$TMP/widget" fix "- [HIGH] a.js:1 — x" widget >/dev/null
[[ "$(arg_after -p)" == *"Before you change or delete existing lines"* ]] \
  && ok "fix rounds carry the instruction too" || fail "fix prompt lacks the instruction"

MRA_DEV_ALLOWED_TOOLS="Read,Edit" _dev_run_agent "$TMP/widget" implement "x" widget >/dev/null
[[ "$(arg_after --allowedTools)" == "Read,Edit" ]] \
  && ok "MRA_DEV_ALLOWED_TOOLS still overrides the default" || fail "override lost: [$(arg_after --allowedTools)]"

# The agent commits as mra-dev, author and committer, so `mra why` can tell
# its commit messages from the person's, even after the person rebases the
# commit and git puts them in as committer. The caller's shell is left as it was.
AGENT_IDENTITY="mra-dev mra-dev@users.noreply.github.com mra-dev mra-dev@users.noreply.github.com"
_dev_run_agent "$TMP/widget" implement "x" widget >/dev/null
[[ "$(cat "$TMP/committer")" == "$AGENT_IDENTITY" ]] \
  && ok "the agent runs with author and committer mra-dev" || fail "agent identity: [$(cat "$TMP/committer")]"
[[ -z "${GIT_AUTHOR_NAME-}${GIT_AUTHOR_EMAIL-}${GIT_COMMITTER_NAME-}${GIT_COMMITTER_EMAIL-}" ]] \
  && ok "the caller's environment keeps no author or committer" || fail "identity leaked into the caller"

git init -q "$TMP/repo"
git -C "$TMP/repo" config user.name "Pat Person"
git -C "$TMP/repo" config user.email pat@example.invalid
cat > "$TMP/committing-claude" <<'STUB'
#!/usr/bin/env bash
printf 'x\n' > agent.txt && git add agent.txt && git commit -qm "feat: add agent.txt"
STUB
chmod +x "$TMP/committing-claude"
MRA_DEV_CLAUDE_BIN="$TMP/committing-claude" _dev_run_agent "$TMP/repo" implement "x" repo >/dev/null
who=$(git -C "$TMP/repo" log -1 --format='%an <%ae> / %cn <%ce>')
[[ "$who" == "mra-dev <mra-dev@users.noreply.github.com> / mra-dev <mra-dev@users.noreply.github.com>" ]] \
  && ok "an agent's commit names mra-dev as author and committer" \
  || fail "agent commit identity: [$who]"

# Every PR body mra_pr_create posts (the dev loop's, the orchestrator's, any an
# agent passes) carries a hidden marker, once.
pr_body_posted() { # body
  ( source "$MRA_DIR/lib/workflow.sh"
    git() { :; }
    gh() { while [[ $# -gt 0 ]]; do [[ "$1" == --body ]] && printf '%s' "$2"; shift; done; }
    mra_pr_create "$TMP" "title" "$1" )
}
posted=$(pr_body_posted 'An agent wrote this summary.')
[[ "$posted" == *'<!-- mra:pr -->'* ]] && ok "a PR body mra_pr_create posts carries mra's hidden marker" \
  || fail "mra_pr_create body: [$posted]"
posted=$(pr_body_posted $'Already marked.\n\n<!-- mra:pr -->')
[[ "$(grep -c 'mra:pr' <<<"$posted")" == 1 ]] && ok "a body that has the marker is not marked twice" \
  || fail "marked twice: [$posted]"
posted=$(pr_body_posted $'Dev body.\n\n<!-- mra:dev-pr -->')
[[ "$posted" != *'<!-- mra:pr -->'* ]] && ok "a body with another mra marker keeps only its own" \
  || fail "dev body re-marked: [$posted]"

# `mra ask` can start a full agent session that commits: it commits as mra-dev.
ask_committer() { # [--interactive]
  rm -f "$TMP/ask-committer"
  ( source "$MRA_DIR/lib/ask.sh"
    claude() { printf '%s %s %s %s' "${GIT_AUTHOR_NAME-unset}" "${GIT_AUTHOR_EMAIL-unset}" "${GIT_COMMITTER_NAME-unset}" "${GIT_COMMITTER_EMAIL-unset}" > "$TMP/ask-committer"; printf 'answer'; }
    resolve_project_dir() { printf '%s' "$TMP/widget"; }
    get_dep_graph_path() { printf '%s' "$TMP/none.json"; }
    pkb_exists() { return 1; }
    pkb_build_context() { :; }
    log_progress() { :; }; log_info() { :; }; log_error() { :; }
    ask_project "$TMP" widget "$@" "change and commit it" >/dev/null 2>&1 )
  cat "$TMP/ask-committer" 2>/dev/null
}
for mode in --interactive ""; do
  got=$(ask_committer ${mode:+"$mode"})
  [[ "$got" == "$AGENT_IDENTITY" ]] && ok "mra ask ${mode:-(non-interactive)} runs its agent as mra-dev" \
    || fail "mra ask ${mode:-(non-interactive)} agent identity: [$got]"
done

# claude_invoke is how most of mra's claude runs start; whatever its caller's
# tool limits, Bash can be allowed by settings, so it runs as mra's agent too.
cat > "$TMP/committer-claude" <<'STUB'
#!/usr/bin/env bash
printf '%s %s %s %s' "${GIT_AUTHOR_NAME-unset}" "${GIT_AUTHOR_EMAIL-unset}" "${GIT_COMMITTER_NAME-unset}" "${GIT_COMMITTER_EMAIL-unset}"
STUB
chmod +x "$TMP/committer-claude"
got=$( source "$MRA_DIR/lib/claude-invoke.sh"; MRA_CLAUDE_BIN="$TMP/committer-claude" claude_invoke test -p x 2>/dev/null )
[[ "$got" == "$AGENT_IDENTITY" ]] && ok "claude_invoke runs claude as mra-dev" || fail "claude_invoke identity: [$got]"
leak=$( source "$MRA_DIR/lib/claude-invoke.sh"; MRA_CLAUDE_BIN="$TMP/committer-claude" claude_invoke test -p x >/dev/null 2>&1; printf '%s' "${GIT_AUTHOR_NAME-unset}${GIT_COMMITTER_NAME-unset}" )
[[ "$leak" == unsetunset ]] && ok "claude_invoke leaves the caller's author and committer as they were" || fail "claude_invoke leaked: [$leak]"

# The review Action starts claude itself, outside lib/: it sets the same identity.
action_env=$(grep -B1 -E '^[[:space:]]*claude -p' "$MRA_DIR/actions/mra-code-review/action.yml")
for v in GIT_AUTHOR_NAME=mra-dev GIT_AUTHOR_EMAIL=mra-dev@users.noreply.github.com \
         GIT_COMMITTER_NAME=mra-dev GIT_COMMITTER_EMAIL=mra-dev@users.noreply.github.com; do
  [[ "$action_env" == *"$v"* ]] && ok "the review Action runs claude with $v" || fail "the review Action lacks $v: [$action_env]"
done

echo "---"; echo "Passed: $passes"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
