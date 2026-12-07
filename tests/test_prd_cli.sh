#!/usr/bin/env bash
# prd_launch context assembly + REQ-id allocation.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/colors.sh"
source "$SCRIPT_DIR/lib/agent-identity.sh"
source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/lock.sh"
source "$SCRIPT_DIR/lib/launch.sh"
source "$SCRIPT_DIR/lib/prd.sh"

errors=0
ok()   { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 — expected [$2] got [$3]"; fi; }

WS=$(mktemp -d); mkdir -p "$WS/fe/.git" "$WS/be/.git" "$WS/.collab/requirements"; printf '{}' > "$WS/g.json"

# REQ-id allocation: distinct under "concurrency"
a=$(_prd_alloc_req_id "$WS" 2026); b=$(_prd_alloc_req_id "$WS" 2026)
[[ "$a" != "$b" ]] && ok "alloc yields distinct ids ($a,$b)" || fail "alloc collided: $a==$b"
[[ "$a" =~ ^REQ-2026-[0-9]{4}$ ]] && ok "alloc id format" || fail "bad id: $a"

# Eight sessions allocating at once each get their own id.
race_ws=$(mktemp -d); race_bad=0
for ((trial = 0; trial < 50; trial++)); do
  rm -rf "$race_ws/.collab" "$race_ws/ids"; mkdir -p "$race_ws/.collab/requirements" "$race_ws/ids"
  for i in 1 2 3 4 5 6 7 8; do
    { _prd_alloc_req_id "$race_ws" 2026 > "$race_ws/ids/$i"; } 2>/dev/null &
  done
  wait
  distinct=$(for f in "$race_ws/ids"/*; do printf '%s\n' "$(<"$f")"; done | grep '^REQ-2026-' | sort -u | wc -l | tr -d ' ')
  [[ "$distinct" == 8 ]] || race_bad=$((race_bad + 1))
done
assert_eq "8 concurrent allocations get 8 distinct ids in each of 50 rounds" "0" "$race_bad"

# Ids reserved by an older mra are directories under .locks/. They still count.
rm -rf "$race_ws/.collab"; mkdir -p "$race_ws/.collab/requirements/.locks/REQ-2026-0007"
assert_eq "an old-mra reservation directory is never handed out again" "REQ-2026-0008" "$(_prd_alloc_req_id "$race_ws" 2026)"
[[ -d "$race_ws/.collab/requirements/.locks/REQ-2026-0007" ]] && ok "the old-mra reservation directory is left in place" \
  || fail "the old-mra reservation directory was removed"
rm -rf "$race_ws"

# prd_launch argv via stub
SHIM=$(mktemp -d); SHIM_OUT=$(mktemp); export SHIM_OUT
cat > "$SHIM/claude" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$SHIM_OUT"
SH
chmod +x "$SHIM/claude"; export MRA_CLAUDE_BIN="$SHIM/claude"
config_get() { echo ""; }; display_deps() { :; }
prd_launch "$WS" "$WS/g.json" fe be >/dev/null 2>&1
argv=$(cat "$SHIM_OUT")
grep -q 'PM/brainstorm\|mra prd session\|prd-issues --req' <<<"$argv" && ok "prd-agent prompt/fragments injected" || fail "prd prompt missing"
# -cx: whole-line match counts only the actual --add-dir FLAG lines, not prompt
# text that mentions "--add-dir" (agents/prd-agent.md does, inside the injected prompt).
[[ "$(grep -cx -- '--add-dir' <<<"$argv")" == "2" ]] && ok "two --add-dir (fe,be)" || fail "wrong add-dir count (got $(grep -cx -- '--add-dir' <<<"$argv"))"
grep -q 'user,project' <<<"$argv" && ok "setting-sources" || fail "no setting-sources"
[[ -n "${MRA_PRD_REQ_ID:-}" ]] && ok "exports MRA_PRD_REQ_ID" || fail "no MRA_PRD_REQ_ID"
assert_eq "exports MRA_PRD_PROJECTS" "fe be" "${MRA_PRD_PROJECTS:-}"
[[ -f "$WS/.collab/requirements/$MRA_PRD_REQ_ID-scope" ]] && ok "prd_launch writes scope sidecar" || fail "scope sidecar missing after prd_launch"

rm -rf "$WS" "$SHIM"; unset MRA_CLAUDE_BIN

# --- dispatch smoke (named-missing aborts; prd-issues routes) ---
MRA="$SCRIPT_DIR/bin/mra.sh"
WS2=$(mktemp -d); mkdir -p "$WS2/.collab/requirements"
# named project that doesn't exist -> non-zero (validate_repo_subset)
( cd "$WS2" && MRA_WORKSPACE="$WS2" bash "$MRA" prd no-such-repo </dev/null >/dev/null 2>&1 ); rc=$?
[[ "$rc" -ne 0 ]] && ok "prd named-missing aborts" || fail "prd accepted missing project"
# prd-issues with a fixture tasks.json, no --confirm -> zero creates, exit 0
cat > "$WS2/.collab/requirements/REQ-2026-0001-tasks.json" <<'JSON'
{"requirement_id":"REQ-2026-0001","title":"t","tasks":[{"id":"t1","project":"fe","title":"x","tier":1,"dependencies":[],"acceptance_criteria":["a"]}]}
JSON
printf 'fe\n' > "$WS2/.collab/requirements/REQ-2026-0001-scope"
( cd "$WS2" && MRA_WORKSPACE="$WS2" bash "$MRA" prd-issues --req REQ-2026-0001 </dev/null >/dev/null 2>&1 ); rc=$?
[[ "$rc" -eq 0 ]] && ok "prd-issues preview exits 0" || fail "prd-issues preview nonzero ($rc)"

# --- scope guard: out-of-scope project aborts at apply time ---
cat > "$WS2/.collab/requirements/REQ-2026-0002-tasks.json" <<'JSON'
{"requirement_id":"REQ-2026-0002","title":"t","tasks":[{"id":"t1","project":"ops","title":"x","tier":1,"dependencies":[],"acceptance_criteria":["a"]}]}
JSON
printf 'fe\n' > "$WS2/.collab/requirements/REQ-2026-0002-scope"
( cd "$WS2" && MRA_WORKSPACE="$WS2" bash "$MRA" prd-issues --req REQ-2026-0002 </dev/null >/dev/null 2>&1 ); rc=$?
[[ "$rc" -ne 0 ]] && ok "out-of-scope task aborts at apply time (scope guard)" || fail "out-of-scope task was not rejected ($rc)"

# --- missing scope file aborts ---
cat > "$WS2/.collab/requirements/REQ-2026-0003-tasks.json" <<'JSON'
{"requirement_id":"REQ-2026-0003","title":"t","tasks":[{"id":"t1","project":"fe","title":"x","tier":1,"dependencies":[],"acceptance_criteria":["a"]}]}
JSON
( cd "$WS2" && MRA_WORKSPACE="$WS2" bash "$MRA" prd-issues --req REQ-2026-0003 </dev/null >/dev/null 2>&1 ); rc=$?
[[ "$rc" -ne 0 ]] && ok "missing scope file aborts" || fail "prd-issues did not abort when scope file absent ($rc)"

rm -rf "$WS2"

echo ""
if [[ $errors -eq 0 ]]; then echo "PASS: all prd-cli tests passed"; else echo "FAIL: $errors tests failed"; exit 1; fi
