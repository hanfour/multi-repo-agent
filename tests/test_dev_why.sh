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
unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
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
printf '%s %s' "\${GIT_COMMITTER_NAME-unset}" "\${GIT_COMMITTER_EMAIL-unset}" > "$TMP/committer"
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

# The agent commits as the person, with mra-dev as committer, so `mra why`
# can tell its commit messages from the person's. The caller's shell is left
# as it was.
AGENT_COMMITTER="mra-dev mra-dev@users.noreply.github.com"
_dev_run_agent "$TMP/widget" implement "x" widget >/dev/null
[[ "$(cat "$TMP/committer")" == "$AGENT_COMMITTER" ]] \
  && ok "the agent runs with committer mra-dev" || fail "agent committer: [$(cat "$TMP/committer")]"
[[ -z "${GIT_COMMITTER_NAME-}${GIT_COMMITTER_EMAIL-}" ]] \
  && ok "the caller's environment keeps no committer" || fail "committer leaked into the caller"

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
[[ "$who" == "Pat Person <pat@example.invalid> / mra-dev <mra-dev@users.noreply.github.com>" ]] \
  && ok "an agent's commit keeps the person as author and names mra-dev as committer" \
  || fail "agent commit identity: [$who]"

echo "---"; echo "Passed: $passes"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
