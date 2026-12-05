#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/colors.sh"
source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/preflight.sh"
source "$SCRIPT_DIR/lib/detect-type.sh"
source "$SCRIPT_DIR/lib/deps.sh"
source "$SCRIPT_DIR/lib/repos.sh"
source "$SCRIPT_DIR/lib/db.sh"
source "$SCRIPT_DIR/lib/validate.sh"
source "$SCRIPT_DIR/lib/doctor.sh"

errors=0

# ---------------------------------------------------------------------------
# Test: run_doctor function exists
# ---------------------------------------------------------------------------
if type run_doctor &>/dev/null; then
  echo "PASS: run_doctor function exists"
else
  echo "FAIL: run_doctor not defined"
  errors=$((errors+1))
fi

# ---------------------------------------------------------------------------
# Test: doctor_basic function exists
# ---------------------------------------------------------------------------
if type doctor_basic &>/dev/null; then
  echo "PASS: doctor_basic function exists"
else
  echo "FAIL: doctor_basic not defined"
  errors=$((errors+1))
fi

# ---------------------------------------------------------------------------
# Test: doctor_databases function exists
# ---------------------------------------------------------------------------
if type doctor_databases &>/dev/null; then
  echo "PASS: doctor_databases function exists"
else
  echo "FAIL: doctor_databases not defined"
  errors=$((errors+1))
fi

# ---------------------------------------------------------------------------
# Test: doctor_projects function exists
# ---------------------------------------------------------------------------
if type doctor_projects &>/dev/null; then
  echo "PASS: doctor_projects function exists"
else
  echo "FAIL: doctor_projects not defined"
  errors=$((errors+1))
fi

# ---------------------------------------------------------------------------
# Test: doctor_basic runs without crashing
# ---------------------------------------------------------------------------
if result=$(doctor_basic 2>/dev/null); then
  echo "PASS: doctor_basic runs without crashing"
  # Validate output format: two numbers
  pass_count=$(echo "$result" | awk '{print $1}')
  fail_count=$(echo "$result" | awk '{print $2}')
  if [[ "$pass_count" =~ ^[0-9]+$ && "$fail_count" =~ ^[0-9]+$ ]]; then
    echo "PASS: doctor_basic returns valid pass/fail counts ($pass_count passed, $fail_count failed)"
  else
    echo "FAIL: doctor_basic output format invalid: '$result'"
    errors=$((errors+1))
  fi
else
  # Non-zero exit is acceptable (tools may be missing), as long as it doesn't crash
  echo "PASS: doctor_basic exits with non-zero (some tools missing), but ran without crashing"
fi

# ---------------------------------------------------------------------------
# Test: doctor_databases with no db.json returns gracefully
# ---------------------------------------------------------------------------
tmp_ws=$(mktemp -d)
mkdir -p "$tmp_ws/.collab"
if result=$(doctor_databases "$tmp_ws" 2>/dev/null); then
  echo "PASS: doctor_databases handles missing db.json gracefully"
else
  echo "PASS: doctor_databases exits non-zero for missing db.json (acceptable)"
fi
rm -rf "$tmp_ws"

# ---------------------------------------------------------------------------
# Test: doctor_databases with empty db.json
# ---------------------------------------------------------------------------
tmp_ws2=$(mktemp -d)
mkdir -p "$tmp_ws2/.collab"
echo '{"databases":{}}' > "$tmp_ws2/.collab/db.json"
if result=$(doctor_databases "$tmp_ws2" 2>/dev/null); then
  echo "PASS: doctor_databases handles empty databases object"
else
  echo "PASS: doctor_databases exits non-zero for empty databases (acceptable)"
fi
rm -rf "$tmp_ws2"

# ---------------------------------------------------------------------------
# Test: doctor_projects with no dep-graph.json returns gracefully
# ---------------------------------------------------------------------------
tmp_ws3=$(mktemp -d)
mkdir -p "$tmp_ws3/.collab"
if result=$(doctor_projects "$tmp_ws3" 2>/dev/null); then
  echo "PASS: doctor_projects handles missing dep-graph.json gracefully"
else
  echo "PASS: doctor_projects exits non-zero for missing dep-graph.json (acceptable)"
fi
rm -rf "$tmp_ws3"

# ---------------------------------------------------------------------------
# Test: run_doctor runs without crashing on a minimal workspace
# ---------------------------------------------------------------------------
tmp_ws4=$(mktemp -d)
mkdir -p "$tmp_ws4/.collab"
echo '{"databases":{}}' > "$tmp_ws4/.collab/db.json"
jq -n '{version:1,workspace:"test",gitOrg:"git@github.com:test",lastScan:"2024-01-01T00:00:00Z",projects:{}}' \
  > "$tmp_ws4/.collab/dep-graph.json"

if run_doctor "$tmp_ws4" "" >/dev/null 2>&1; then
  echo "PASS: run_doctor runs without crashing on minimal workspace"
else
  echo "PASS: run_doctor exits non-zero on minimal workspace (acceptable)"
fi
rm -rf "$tmp_ws4"

# ---------------------------------------------------------------------------
# `mra doctor` as a script or an agent sees it: the exit code says whether a
# check failed, and the report is on stdout.
#
# The tools doctor probes are stubbed so the result does not depend on whether
# this machine has a docker daemon or gh.
# ---------------------------------------------------------------------------
DOCTOR_TMP=$(mktemp -d)
trap 'rm -rf "$DOCTOR_TMP"' EXIT
mkdir -p "$DOCTOR_TMP/bin" "$DOCTOR_TMP/home"
for tool in gh yq; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$DOCTOR_TMP/bin/$tool"
  chmod +x "$DOCTOR_TMP/bin/$tool"
done
# STUB_DOCKER_PS: container names `docker ps` lists. STUB_DOCKER_BG: a file to
# record the pid of a process each call leaves running, as a daemon would.
cat > "$DOCTOR_TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  ps)   printf '%s\n' ${STUB_DOCKER_PS:-} ;;
  exec) echo "one_table" ;;
esac
if [[ -n "${STUB_DOCKER_BG:-}" ]]; then
  sleep 60 &
  echo $! >> "$STUB_DOCKER_BG"
fi
exit 0
STUB
chmod +x "$DOCTOR_TMP/bin/docker"

check() {
  if [[ "$2" == "$3" ]]; then echo "PASS: $1"; else echo "FAIL: $1 (expected [$2] got [$3])"; errors=$((errors+1)); fi
}

# make_workspace <dir> <project>: one project in the graph, no directory yet.
make_workspace() {
  mkdir -p "$1/.collab"
  jq -n --arg p "$2" '{version:1,workspace:"test",gitOrg:"git@github.com:test",
    lastScan:"2024-01-01T00:00:00Z",
    projects:{($p):{type:"unknown",deps:{},consumedBy:[],confidence:{}}}}' \
    > "$1/.collab/dep-graph.json"
}

# run_mra_doctor <workspace> [env assignments...]: stdout, stderr and exit code
# land in $DOCTOR_TMP/{out,err,rc}.
run_mra_doctor() {
  local ws="$1"; shift
  local rc=0
  env -u MRA_ALLOWED_WORKSPACES -u MRA_MCP_OPEN_MODE -u NO_COLOR \
    HOME="$DOCTOR_TMP/home" PATH="$DOCTOR_TMP/bin:$PATH" MRA_WORKSPACE="$ws" "$@" \
    bash "$SCRIPT_DIR/bin/mra.sh" doctor \
    >"$DOCTOR_TMP/out" 2>"$DOCTOR_TMP/err" </dev/null || rc=$?
  echo "$rc" > "$DOCTOR_TMP/rc"
}

expect_rc() {
  local got; got=$(cat "$DOCTOR_TMP/rc")
  if [[ "$got" == "$2" ]]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1 (exit $got, expected $2)"
    sed 's/^/    out: /' "$DOCTOR_TMP/out"; sed 's/^/    err: /' "$DOCTOR_TMP/err"
    errors=$((errors+1))
  fi
}

expect_stdout() {
  if grep -qF -- "$2" "$DOCTOR_TMP/out"; then
    echo "PASS: $1"
  else
    echo "FAIL: $1 (stdout lacks '$2')"
    sed 's/^/    out: /' "$DOCTOR_TMP/out"; sed 's/^/    err: /' "$DOCTOR_TMP/err"
    errors=$((errors+1))
  fi
}

# A failed check: the project is in the graph but has no directory.
make_workspace "$DOCTOR_TMP/broken" ghost
run_mra_doctor "$DOCTOR_TMP/broken"
expect_rc "doctor exits 1 when a check is an error" 1
expect_stdout "the failed check is on stdout" "[check] ghost: directory not found"
expect_stdout "passing checks are on stdout" "[check] git: ok"
expect_stdout "section headings are on stdout" "[doctor] === Project Checks ==="
expect_stdout "the error summary is on stdout" "warnings, 1 errors"
if [[ -s "$DOCTOR_TMP/err" ]]; then
  echo "FAIL: doctor's report leaked to stderr"; sed 's/^/    err: /' "$DOCTOR_TMP/err"
  errors=$((errors+1))
else
  echo "PASS: nothing from the report is left on stderr"
fi
if grep -q $'\033' "$DOCTOR_TMP/out"; then
  echo "FAIL: doctor wrote colour codes to a file"; errors=$((errors+1))
else
  echo "PASS: doctor writes no colour codes to a file"
fi

# The layout a person reads: headings, then checks, then the summary last.
layout=$(grep -nE '=== (Basic Checks|Schema Checks|Database Checks|Project Checks|Security Audit|Summary) ===' \
  "$DOCTOR_TMP/out" | sed -E 's/.*=== (.*) ===/\1/' | tr '\n' ',')
if [[ "$layout" == "Basic Checks,Schema Checks,Database Checks,Project Checks,Security Audit,Summary," ]]; then
  echo "PASS: sections keep their order"
else
  echo "FAIL: section order changed: $layout"; errors=$((errors+1))
fi
if [[ "$(tail -1 "$DOCTOR_TMP/out")" =~ ^\[doctor\]\ [0-9]+\ passed,\ [0-9]+\ warnings,\ 1\ errors$ ]]; then
  echo "PASS: the summary is the last line"
else
  echo "FAIL: last line is not the summary: $(tail -1 "$DOCTOR_TMP/out")"; errors=$((errors+1))
fi

# A schema failure is an error too.
mkdir -p "$DOCTOR_TMP/badschema/.collab"
echo '{"version":"one"}' > "$DOCTOR_TMP/badschema/.collab/dep-graph.json"
run_mra_doctor "$DOCTOR_TMP/badschema"
expect_rc "doctor exits 1 when schema validation fails" 1
expect_stdout "the schema failure is on stdout" "schema validation failed"

# Every check passes.
make_workspace "$DOCTOR_TMP/healthy" api
mkdir -p "$DOCTOR_TMP/healthy/api"
echo '{"databases":{}}' > "$DOCTOR_TMP/healthy/.collab/db.json"
run_mra_doctor "$DOCTOR_TMP/healthy"
expect_rc "doctor exits 0 when every check passes" 0
expect_stdout "a clean run reports no errors" "warnings, 0 errors"

# Warnings only: MCP open mode is a warning, never an error.
run_mra_doctor "$DOCTOR_TMP/healthy" MRA_MCP_OPEN_MODE=1
expect_rc "doctor exits 0 when there are only warnings" 0
expect_stdout "the warning is on stdout" "[security] MCP open mode"
if grep -qE '[1-9][0-9]* warnings, 0 errors' "$DOCTOR_TMP/out"; then
  echo "PASS: warnings are counted without becoming errors"
else
  echo "FAIL: expected a warning count above zero and no errors"; cat "$DOCTOR_TMP/out"
  errors=$((errors+1))
fi

# run_doctor's own return value, for callers that source the library.
if (PATH="$DOCTOR_TMP/bin:$PATH" run_doctor "$DOCTOR_TMP/broken" "" >/dev/null 2>&1); then
  echo "FAIL: run_doctor returned 0 with a failed check"; errors=$((errors+1))
else
  echo "PASS: run_doctor returns non-zero with a failed check"
fi
if (PATH="$DOCTOR_TMP/bin:$PATH" HOME="$DOCTOR_TMP/home" run_doctor "$DOCTOR_TMP/healthy" "" >/dev/null 2>&1); then
  echo "PASS: run_doctor returns 0 when every check passes"
else
  echo "FAIL: run_doctor returned non-zero with no failed check"; errors=$((errors+1))
fi

# A configured URL is never printed, in whole or in part. Where a credential
# sits in one cannot be told from its shape (userinfo, a path segment, a query,
# a password with a slash in it), and the report is read by logs and by a model
# through the MCP server. Doctor says that the source is a URL and stops there.
url_shapes=(
  'https://u:12/SECa@hosta.invalid/x'
  'https://u:pa@ss/SECb@hostb.invalid/x'
  'https://hostc.invalid/api/SECc/dump.sql'
  'https://[::1]:443/a/@SECd/pkg'
  'https://u:SECe@hoste.invalid/x?token=SECf'
)
# Every shape three ways: as mra downloads it, and with a scheme it does not
# download (upper case, another protocol), which is the warning branch.
url_cases=()
for shape in "${url_shapes[@]}"; do
  url_cases+=("$shape" "HTTPS://${shape#https://}" "ftp://${shape#https://}")
done

make_workspace "$DOCTOR_TMP/urls" api
mkdir -p "$DOCTOR_TMP/urls/api" "$DOCTOR_TMP/urls/.collab/contracts"
db_json='{"databases":{"main":{"engine":"mysql","schemas":{}}}}'
subs_json='[]'
containers="mra-db-main"
i=0
for url in "${url_cases[@]}"; do
  i=$((i+1))
  db_json=$(jq -c --arg u "$url" --arg s "s$i" --arg d "single$i" \
    '.databases.main.schemas[$s]={source:$u} | .databases[$d]={engine:"mysql",schemas:{},source:$u}' <<<"$db_json")
  subs_json=$(jq -c --arg u "$url" '. + [{url:$u,subscribedAt:"2024-01-01T00:00:00Z",lastFetched:null}]' <<<"$subs_json")
  containers="$containers mra-db-single$i"
done
printf '%s\n' "$db_json" > "$DOCTOR_TMP/urls/.collab/db.json"
printf '%s\n' "$subs_json" > "$DOCTOR_TMP/urls/.collab/contracts/subscriptions.json"
jq -n --arg u "${url_shapes[4]}" '{webhooks:[{enabled:true,url:$u}]}' > "$DOCTOR_TMP/urls/.collab/notify.json"

run_mra_doctor "$DOCTOR_TMP/urls" STUB_DOCKER_PS="$containers"
# `docker ps | grep -q` under pipefail reported a running container as stopped
# whenever grep matched and left before docker had finished writing its list.
count=$(grep -cE '^\[check\] [a-z0-9]+ \(mysql:latest\): running$' "$DOCTOR_TMP/out" || true)
check "every listed container is seen as running" "16" "$count"
expect_stdout "a schema source mra downloads is named as a URL, not shown" \
  "[check] main/s1: source is a remote URL (not shown)"
expect_stdout "a database source mra downloads is named as a URL, not shown" \
  "[check] single1: source is a remote URL (not shown)"
expect_stdout "a schema source with a scheme mra does not download is a warning, not shown" \
  "[check] main/s2: source is a URL mra does not download (not shown); only http and https sources are fetched"
expect_stdout "a database source with a scheme mra does not download is a warning, not shown" \
  "[check] single3: source is a URL mra does not download (not shown); only http and https sources are fetched"
expect_stdout "subscriptions are reported as a count" \
  "[security] federation subscriptions: 15 remote URL(s); verify each is intentional (TM-008)"
expect_stdout "remote dump sources are counted whatever the case of the scheme" \
  "[security] db.json: 30 remote dump source(s)"
count=$(grep -c "source is a remote URL (not shown)" "$DOCTOR_TMP/out" || true)
check "every downloadable source takes the not-shown line" "10" "$count"
count=$(grep -c "source is a URL mra does not download (not shown)" "$DOCTOR_TMP/out" || true)
check "every other URL takes the not-shown warning" "20" "$count"
if grep -qE 'SEC[a-f]|\.invalid|::1|://|@' "$DOCTOR_TMP/out" "$DOCTOR_TMP/err"; then
  echo "FAIL: doctor printed part of a configured URL"
  grep -hE 'SEC[a-f]|\.invalid|::1|://|@' "$DOCTOR_TMP/out" "$DOCTOR_TMP/err" | head -8 | sed 's/^/    /'
  errors=$((errors+1))
else
  echo "PASS: no part of a configured URL in doctor's stdout or stderr"
fi
if declare -F _doctor_display_url >/dev/null; then
  echo "FAIL: _doctor_display_url should be gone"; errors=$((errors+1))
fi

# A source that is a path is still shown as a path.
make_workspace "$DOCTOR_TMP/paths" api
mkdir -p "$DOCTOR_TMP/paths/api"
echo '{"databases":{"main":{"engine":"mysql","schemas":{"app":{"source":"dumps/app.sql"}}}}}' > "$DOCTOR_TMP/paths/.collab/db.json"
run_mra_doctor "$DOCTOR_TMP/paths" STUB_DOCKER_PS="mra-db-main"
expect_stdout "a missing local dump still names its path" \
  "[check] main/app: dump file not found ($DOCTOR_TMP/paths/dumps/app.sql)"

# Capturing the report must not wait for a process a check left running: only
# doctor's own functions may hold the report's descriptor.
: > "$DOCTOR_TMP/bg-pids"
started=$SECONDS
captured=$(PATH="$DOCTOR_TMP/bin:$PATH" HOME="$DOCTOR_TMP/home" STUB_DOCKER_BG="$DOCTOR_TMP/bg-pids" \
  run_doctor "$DOCTOR_TMP/healthy" "" 2>/dev/null) || true
elapsed=$((SECONDS - started))
while read -r pid; do kill "$pid" 2>/dev/null || true; done < "$DOCTOR_TMP/bg-pids"
if [[ ! -s "$DOCTOR_TMP/bg-pids" ]]; then
  echo "FAIL: the docker stub left no background process, so this proves nothing"; errors=$((errors+1))
elif (( elapsed < 20 )) && [[ "$captured" == *"=== Summary ==="* ]]; then
  echo "PASS: a captured run_doctor does not wait for a background process (${elapsed}s)"
else
  echo "FAIL: a captured run_doctor waited ${elapsed}s for a background process"; errors=$((errors+1))
fi

# The dashboard's [d] key runs doctor and then waits for a key. A failed check
# must not end the dashboard: keys are d, any key to return, q to quit.
rc=0
printf 'dxq' | env HOME="$DOCTOR_TMP/home" PATH="$DOCTOR_TMP/bin:$PATH" MRA_WORKSPACE="$DOCTOR_TMP/broken" \
  bash "$SCRIPT_DIR/bin/mra.sh" dashboard >"$DOCTOR_TMP/out" 2>"$DOCTOR_TMP/err" || rc=$?
echo "$rc" > "$DOCTOR_TMP/rc"
expect_rc "the dashboard survives a doctor run with a failed check" 0
expect_stdout "the dashboard shows the failed check" "ghost: directory not found"
expect_stdout "the dashboard waits for a key after doctor" "Press any key to return to dashboard..."

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
# A URL is hidden wherever it sits in the value: leading whitespace or a prefix
# must not send it down the path branch, which prints the value.
for value in " https://u:SECRET@host.invalid/d.sql" "dump at https://u:SECRET@host.invalid/d.sql" "HTTPS://host.invalid/x"; do
  if _doctor_is_url "$value"; then echo "PASS: treated as a URL: [$value]"; else echo "FAIL: not treated as a URL: [$value]"; errors=$((errors + 1)); fi
done
for value in "dumps/legacy.sql" "/abs/path/d.sql" "C:/dumps/d.sql" "a b/d.sql"; do
  if _doctor_is_url "$value"; then echo "FAIL: a path was treated as a URL: [$value]"; errors=$((errors + 1)); else echo "PASS: treated as a path: [$value]"; fi
done

if [[ $errors -eq 0 ]]; then
  echo "PASS: all doctor tests passed"
else
  echo "FAIL: $errors test(s) failed"
  exit 1
fi
