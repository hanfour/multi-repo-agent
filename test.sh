#!/usr/bin/env bash
# Run every shell test under tests/ and the mcp-server node test suite.
# Emits a green/red summary and exits non-zero on any failure.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$MRA_DIR" || exit 1

SHELL_PASS=0
SHELL_FAIL=0
FAILED_FILES=()

# Logs of FAILING tests are kept here so a failure can be diagnosed after the
# fact. run_one used to print `tail -20` inline and immediately delete the log,
# so a failure that scrolled past — or any invocation that filtered stdout —
# lost the detail permanently. That is how an observed 97-of-98 run became
# unreproducible (#52). Passing tests clean up after themselves.
TEST_LOG_DIR="${MRA_TEST_LOG_DIR:-$MRA_DIR/.mra-test-logs}"
rm -rf "$TEST_LOG_DIR"
mkdir -p "$TEST_LOG_DIR"

# Persisting a failing test's log (#52) means whatever it printed lands on
# disk. tests/test_review_provider.sh prints the credential environment it is
# asserting about, so a run with GH_TOKEN exported wrote a live token into
# .mra-test-logs/. Gitignored is not the same as safe: redact before the log is
# kept, and before the tail is echoed to the terminal or a CI transcript.
#
# Same token shapes lib/review-json.sh masks in review output.
_redact_secrets() {
  sed -E -i.bak \
    -e 's/gh[pousr]_[A-Za-z0-9_]{20,}/[REDACTED_GITHUB_TOKEN]/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/[REDACTED_GITHUB_TOKEN]/g' \
    -e 's/sk-[A-Za-z0-9_-]{20,}/[REDACTED_OPENAI_API_KEY]/g' \
    "$1" 2>/dev/null || true
  rm -f "$1.bak"
}

# How many test files run at once. Each file is its own bash process with its
# own temp directory, so files can share a machine; what they print is kept
# per file and reported in file order, so the report reads the same at any
# setting. MRA_TEST_JOBS=1 runs one file at a time.
_default_jobs() {
  local cpus
  cpus=$(getconf _NPROCESSORS_ONLN 2>/dev/null) || cpus=1
  [[ "$cpus" =~ ^[1-9][0-9]*$ ]] || cpus=1
  # `wait -n` (bash 4.3) is what lets a finished file hand its place to the next.
  if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3) )); then cpus=1; fi
  (( cpus > MAX_DEFAULT_JOBS )) && cpus=$MAX_DEFAULT_JOBS
  printf '%s\n' "$cpus"
}
MAX_DEFAULT_JOBS=4
JOBS="${MRA_TEST_JOBS:-$(_default_jobs)}"
if [[ ! "$JOBS" =~ ^[1-9][0-9]*$ ]]; then
  printf "test.sh: MRA_TEST_JOBS is how many test files run at once: a whole number from 1 up, not '%s'\n" "$JOBS" >&2
  exit 2
fi

# A file's exit status and seconds, written when it ends. Its absence after the
# process is gone means the file was killed before it could finish.
_result_file() { printf '%s/%s.result' "$TEST_LOG_DIR" "$(basename "${1%.sh}")"; }

_run_file() {
  local script="$1" name started rc
  name=$(basename "$script")
  started=$SECONDS
  bash "$script" >"$TEST_LOG_DIR/${name%.sh}.log" 2>&1
  rc=$?
  printf '%s %s\n' "$rc" "$((SECONDS - started))" > "$(_result_file "$script").part"
  mv "$(_result_file "$script").part" "$(_result_file "$script")"
}

SLOWEST=()

_report_file() {
  local script="$1" name logfile result rc=1 secs=0
  name=$(basename "$script")
  logfile="$TEST_LOG_DIR/${name%.sh}.log"
  result=$(_result_file "$script")
  if [[ -f "$result" ]]; then
    read -r rc secs < "$result"
    rm -f "$result"
  else
    printf 'test.sh: %s ended without a result: it was killed before it finished\n' "$name" >> "$logfile"
  fi
  SLOWEST+=("$(printf '%05d %s' "$secs" "$name")")
  if [[ "$rc" == 0 ]]; then
    SHELL_PASS=$((SHELL_PASS + 1))
    tail -3 "$logfile" | sed 's/^/   /'
    rm -f "$logfile"
  else
    SHELL_FAIL=$((SHELL_FAIL + 1))
    FAILED_FILES+=("$name")
    _redact_secrets "$logfile"
    # Prefix every line with the test name: filtering this stream (a grep for
    # a summary line, a CI log search) must still say WHICH test produced it.
    tail -20 "$logfile" | sed "s|^|   [$name] |"
    # A long test file's failures can sit far above its last 20 lines, and CI
    # keeps no log file: name every failing check as well.
    { grep -E '^ *(FAIL|not ok)' "$logfile" || true; } | sed "s|^|   [$name] failing: |"
  fi
}

shopt -s nullglob
SCRIPTS=()
for script in "$MRA_DIR"/tests/test_*.sh; do
  [[ -f "$script" ]] && SCRIPTS+=("$script")
done
shopt -u nullglob

# Start files in order, up to JOBS at a time, and report them in the same
# order. A file's heading is printed when its turn to be reported comes, which
# can be while it is still running: the last heading on screen is then the file
# the run is waiting for, as it was when files ran one at a time.
SUITE_STARTED=$SECONDS
PIDS=()
LIVE_FILE="$TEST_LOG_DIR/.running"

# The files still running, as bash itself counts them. Asked every time rather
# than counted here: a count kept by hand drifts whenever a file is collected
# by one `wait` and expected by another, and the run then uses fewer slots than
# it was given.
_running_pids() {
  local pids=()
  jobs -pr > "$LIVE_FILE"
  read -r -d '' -a pids < "$LIVE_FILE" || true
  RUNNING_COUNT=${#pids[@]}
  RUNNING=" ${pids[*]-} "
}

next=0 reported=0 headed=-1
while (( reported < ${#SCRIPTS[@]} )); do
  _running_pids
  while (( RUNNING_COUNT < JOBS && next < ${#SCRIPTS[@]} )); do
    _run_file "${SCRIPTS[next]}" &
    PIDS[next]=$!
    RUNNING+="$! "; RUNNING_COUNT=$((RUNNING_COUNT + 1))
    next=$((next + 1))
  done
  collected=0
  while (( reported < next )); do
    if (( headed < reported )); then
      printf '\n>>> %s\n' "$(basename "${SCRIPTS[reported]}")"
      headed=$reported
    fi
    if [[ ! -f "$(_result_file "${SCRIPTS[reported]}")" && "$RUNNING" == *" ${PIDS[reported]} "* ]]; then
      break
    fi
    wait "${PIDS[reported]}" 2>/dev/null
    _report_file "${SCRIPTS[reported]}"
    reported=$((reported + 1)); collected=1
  done
  (( reported < ${#SCRIPTS[@]} )) || break
  # A file collected above has ended and will not wake the wait below: give
  # its place to the next file first, or the place stays empty until some
  # other file ends.
  if (( collected && next < ${#SCRIPTS[@]} )); then continue; fi
  # Every started file is reported or still running here, so this returns when
  # one of them ends.
  if (( JOBS == 1 )); then
    wait "${PIDS[reported]}" 2>/dev/null
  else
    wait -n 2>/dev/null
  fi
done
rm -f "$LIVE_FILE"
SUITE_SECONDS=$((SECONDS - SUITE_STARTED))

NODE_RC=0
NODE_NOTE=""
if [[ -f "$MRA_DIR/mcp-server/package.json" ]]; then
  printf '\n>>> mcp-server (npm test)\n'
  if [[ ! -d "$MRA_DIR/mcp-server/node_modules" ]]; then
    # A suite that could not run is not a suite that passed. Leaving NODE_RC at
    # 0 here made a fresh checkout print a green summary while the whole
    # TypeScript suite sat unexecuted (#34).
    echo "   NOT RUN: deps missing — run 'npm --prefix mcp-server install' first"
    NODE_RC=1
    NODE_NOTE="NOT RUN (deps not installed) — counted as a failure, not a pass"
  else
    npm_log=$(mktemp)
    if (cd "$MRA_DIR/mcp-server" && npm test --silent) >"$npm_log" 2>&1; then
      tail -8 "$npm_log" | sed 's/^/   /'
    else
      NODE_RC=1
      tail -20 "$npm_log" | sed 's/^/   /'
    fi
    rm -f "$npm_log"
  fi
fi

printf '\n=== Summary ===\n'
printf 'shell tests: %d passed, %d failed\n' "$SHELL_PASS" "$SHELL_FAIL"
if (( ${#SLOWEST[@]} > 0 )); then
  printf 'shell tests took %ds, %d at a time. Slowest:\n' "$SUITE_SECONDS" "$JOBS"
  printf '%s\n' "${SLOWEST[@]}" | sort -r | head -5 | while read -r secs name; do
    printf '  %4ds  %s\n' "$((10#$secs))" "$name"
  done
fi
if [[ -n "$NODE_NOTE" ]]; then
  printf 'mcp-server : %s\n' "$NODE_NOTE"
elif [[ $NODE_RC -eq 0 ]]; then
  printf 'mcp-server : ok\n'
else
  printf 'mcp-server : failed\n'
fi

if (( SHELL_FAIL > 0 )); then
  printf '\nFailed shell tests:\n'
  printf '  - %s\n' "${FAILED_FILES[@]}"
  printf '\nFull logs kept for diagnosis: %s\n' "$TEST_LOG_DIR"
else
  rmdir "$TEST_LOG_DIR" 2>/dev/null || true
fi

if (( SHELL_FAIL > 0 || NODE_RC != 0 )); then
  exit 1
fi
exit 0
