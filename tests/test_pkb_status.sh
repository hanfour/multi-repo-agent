#!/usr/bin/env bash
# `mra pkb-status` is the one answer to "is this project's PKB usable and
# current". Callers (nightly refresh, gateway) branch on .state, so every state
# and every freshness basis is exercised end to end through bin/mra.sh.
set -uo pipefail

MRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MRA="$MRA_DIR/bin/mra.sh"
REAL_GIT=$(command -v git)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/mra-pkb-status-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

WORKSPACE="$TMP/workspace"
PROJECT="example-ui"
PROJECT_DIR="$WORKSPACE/$PROJECT"
PKB="$PROJECT_DIR/.mra/pkb"
ORIGIN="$TMP/origin.git"
SEED="$TMP/seed"
BIN="$TMP/bin"
FAKE_TOKEN="test-fetch-token-$$"
FAKE_AUTH=$(printf 'x-access-token:%s' "$FAKE_TOKEN" | base64 | tr -d '\n')

errors=0; passes=0
pass() { echo "PASS: $1"; passes=$((passes + 1)); }
fail() { echo "FAIL: $1"; errors=$((errors + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected [$2] got [$3])"; fi; }

mkdir -p "$BIN" "$WORKSPACE" "$TMP/home"
export HOME="$TMP/home"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
export GIT_CEILING_DIRECTORIES="$WORKSPACE"
export MRA_WORKSPACE="$WORKSPACE"
export MRA_TEST_REAL_GIT="$REAL_GIT"
export MRA_TEST_LS_REMOTE_FAIL=0
export MRA_TEST_LS_REMOTE_ENV="$TMP/ls-remote-env"
export MRA_TEST_LS_REMOTE_ARGV="$TMP/ls-remote-argv"
export PATH="$BIN:$PATH"
unset MRA_GIT_FETCH_TOKEN GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0

cat > "$BIN/git" <<'GIT_STUB'
#!/usr/bin/env bash
set -euo pipefail
for arg in "$@"; do
  if [[ "$arg" == "ls-remote" ]]; then
    [[ "${MRA_TEST_LS_REMOTE_FAIL:-0}" != 1 ]] || exit 72
    printf '%s|%s|%s\n' "${GIT_CONFIG_COUNT-}" "${GIT_CONFIG_KEY_0-}" \
      "${GIT_CONFIG_VALUE_0-}" >> "$MRA_TEST_LS_REMOTE_ENV"
    printf '%s\n' "$*" >> "$MRA_TEST_LS_REMOTE_ARGV"
    break
  fi
done
exec "$MRA_TEST_REAL_GIT" "$@"
GIT_STUB
chmod +x "$BIN/git"

"$REAL_GIT" init -q --bare --initial-branch=main "$ORIGIN"
"$REAL_GIT" init -q "$SEED"
"$REAL_GIT" -C "$SEED" config user.name "Test User"
"$REAL_GIT" -C "$SEED" config user.email "test@example.invalid"
printf 'base\n' > "$SEED/source.txt"
"$REAL_GIT" -C "$SEED" add source.txt
"$REAL_GIT" -C "$SEED" commit -qm base
"$REAL_GIT" -C "$SEED" branch -M main
"$REAL_GIT" -C "$SEED" remote add origin "$ORIGIN"
"$REAL_GIT" -C "$SEED" push -q -u origin main
"$REAL_GIT" clone -q "$ORIGIN" "$PROJECT_DIR"
"$REAL_GIT" -C "$PROJECT_DIR" remote set-url origin git@github.com:acme/example-ui.git
"$REAL_GIT" config --global url."file://$ORIGIN".insteadOf https://github.com/acme/example-ui.git
BASE_SHA=$("$REAL_GIT" -C "$SEED" rev-parse HEAD)

GOOD_DOC='# Conventions

This document describes the synthetic repository structure, components, data
flow and conventions. It is long enough to pass document validation.'

write_docs() {
  local doc
  mkdir -p "$PKB"
  for doc in "$@"; do printf '%s\n' "$GOOD_DOC" > "$PKB/$doc.md"; done
}

write_meta() {
  local ref="$1" sha="$2"
  mkdir -p "$PKB"
  jq -n --arg ref "$ref" --arg sha "$sha" \
    '{project:"example-ui", sourceRef:$ref, sourceSha:$sha, sourceCommitDate:"2026-01-02T03:04:05Z"}' \
    > "$PKB/meta.json"
}

reset_pkb() { rm -rf "$PROJECT_DIR/.mra"; rm -f "$MRA_TEST_LS_REMOTE_ENV" "$MRA_TEST_LS_REMOTE_ARGV"; }

OUT=""; ERR=""; RC=0
run_status() {
  RC=0
  bash "$MRA" pkb-status "$@" > "$TMP/stdout" 2> "$TMP/stderr" || RC=$?
  OUT=$(<"$TMP/stdout"); ERR=$(<"$TMP/stderr")
}
field() { jq -r "$1" <<<"$OUT" 2>/dev/null; }

# --- missing --------------------------------------------------------------
reset_pkb
run_status "$PROJECT" --json
check "missing: exit 0" 0 "$RC"
check "missing: schema" "io.mra.pkb-status/v1" "$(field .schema)"
check "missing: state" missing "$(field .state)"
check "missing: project" "$PROJECT" "$(field .project)"
check "missing: no sourceRef" null "$(field .sourceRef)"
check "missing: docs all missing" "missing missing missing missing" \
  "$(field '[.docs.conventions.status, .docs.architecture.status, .docs.sitemap.status, .docs["api-surface"].status] | join(" ")')"
check "missing: basis none" none "$(field .freshnessBasis)"

# --- incomplete: meta only, the awesome-dsp-ui shape -----------------------
reset_pkb
write_meta origin/main "$BASE_SHA"
write_docs conventions architecture api-surface
run_status "$PROJECT" --json
check "incomplete: state" incomplete "$(field .state)"
check "incomplete: sitemap missing" missing "$(field .docs.sitemap.status)"
check "incomplete: present doc ok" ok "$(field .docs.conventions.status)"
[[ "$(field .reason)" == *sitemap* ]] && pass "incomplete: reason names the missing doc" \
  || fail "incomplete: reason does not name sitemap: $(field .reason)"

# --- invalid: each _pkb_valid_doc rejection is reported per doc ------------
reset_pkb
write_meta "checkout:feat/x" "$BASE_SHA"
write_docs sitemap
printf 'Error: Reached max turns (40)\n' > "$PKB/conventions.md"
printf 'This text has no heading. %s\n' "$(printf 'filler %.0s' {1..20})" > "$PKB/architecture.md"
printf "Here is the API surface you asked for, as requested by the user prompt.\n\n# API\n\nbody\n" > "$PKB/api-surface.md"
run_status "$PROJECT" --json
check "invalid: state wins over checkout-stale" invalid "$(field .state)"
check "invalid: error output reason" "agent error output" "$(field .docs.conventions.reason)"
check "invalid: no heading reason" "no markdown heading" "$(field .docs.architecture.reason)"
check "invalid: chatter reason" "model meta-commentary before first heading" "$(field '.docs["api-surface"].reason')"
check "invalid: valid doc ok" ok "$(field .docs.sitemap.status)"
check "invalid: sourceRef still reported" "checkout:feat/x" "$(field .sourceRef)"

# --- fresh by remote ref, even with an old meta.json -----------------------
reset_pkb
write_meta origin/main "$BASE_SHA"
write_docs conventions architecture sitemap api-surface
touch -t 200001010000 "$PKB/meta.json"
run_status "$PROJECT" --json
check "fresh: state" fresh "$(field .state)"
check "fresh: basis remote-ref" remote-ref "$(field .freshnessBasis)"
check "fresh: remoteSha" "$BASE_SHA" "$(field .remoteSha)"
check "fresh: sourceCommitDate" "2026-01-02T03:04:05Z" "$(field .sourceCommitDate)"

# --- stale by remote ref while the local clone has not fetched -------------
printf 'remote update\n' >> "$SEED/source.txt"
"$REAL_GIT" -C "$SEED" commit -qam update
"$REAL_GIT" -C "$SEED" push -q origin main
REMOTE_SHA=$("$REAL_GIT" -C "$SEED" rev-parse HEAD)
touch -t 209901010000 "$PKB/meta.json"
run_status "$PROJECT" --json
check "stale: state" stale "$(field .state)"
check "stale: basis remote-ref" remote-ref "$(field .freshnessBasis)"
check "stale: remoteSha is the moved head" "$REMOTE_SHA" "$(field .remoteSha)"
[[ "$(field .reason)" == *"origin/main moved"* ]] && pass "stale: reason says the ref moved" \
  || fail "stale: reason: $(field .reason)"

# --- the token authenticates ls-remote by header and never leaks -----------
reset_pkb
write_meta origin/main "$REMOTE_SHA"
write_docs conventions architecture sitemap api-surface
MRA_GIT_FETCH_TOKEN="$FAKE_TOKEN" run_status "$PROJECT" --json
check "token: fresh against the remote" fresh "$(field .state)"
env_trace=$(cat "$MRA_TEST_LS_REMOTE_ENV" 2>/dev/null)
argv_trace=$(cat "$MRA_TEST_LS_REMOTE_ARGV" 2>/dev/null)
[[ "$env_trace" == *"http.https://github.com/.extraheader"* && "$env_trace" == *"$FAKE_AUTH"* ]] \
  && pass "token: sent as an http.extraheader through GIT_CONFIG_*" \
  || fail "token: extraheader not set: $env_trace"
[[ "$argv_trace" != *"$FAKE_TOKEN"* && "$argv_trace" != *"$FAKE_AUTH"* ]] \
  && pass "token: absent from git argv" || fail "token: leaked into git argv"
[[ "$OUT$ERR" != *"$FAKE_TOKEN"* && "$OUT$ERR" != *"$FAKE_AUTH"* ]] \
  && pass "token: absent from output" || fail "token: leaked into output"
MRA_GIT_FETCH_TOKEN="$FAKE_TOKEN" run_status "$PROJECT"
[[ "$OUT$ERR" != *"$FAKE_TOKEN"* && "$OUT$ERR" != *"$FAKE_AUTH"* ]] \
  && pass "token: absent from human output" || fail "token: leaked into human output"

# --- ls-remote failure falls back to the local commit time -----------------
export MRA_TEST_LS_REMOTE_FAIL=1
touch -t 200001010000 "$PKB/meta.json"
run_status "$PROJECT" --json
check "ls-remote failed, old meta: stale" stale "$(field .state)"
check "ls-remote failed: basis local-commit" local-commit "$(field .freshnessBasis)"
check "ls-remote failed: no remoteSha" null "$(field .remoteSha)"
[[ "$(field .reason)" == *"ls-remote failed"* ]] && pass "ls-remote failed: reason says so" \
  || fail "ls-remote failed: reason: $(field .reason)"
touch -t 209901010000 "$PKB/meta.json"
run_status "$PROJECT" --json
check "ls-remote failed, new meta: fresh" fresh "$(field .state)"
check "ls-remote failed, new meta: basis local-commit" local-commit "$(field .freshnessBasis)"
export MRA_TEST_LS_REMOTE_FAIL=0

# --- a non-GitHub origin is never queried ----------------------------------
"$REAL_GIT" -C "$PROJECT_DIR" remote set-url origin https://git.example.invalid/acme/example-ui.git
rm -f "$MRA_TEST_LS_REMOTE_ARGV"
run_status "$PROJECT" --json
check "non-GitHub origin: basis local-commit" local-commit "$(field .freshnessBasis)"
[[ ! -e "$MRA_TEST_LS_REMOTE_ARGV" ]] && pass "non-GitHub origin: no ls-remote" \
  || fail "non-GitHub origin: ls-remote ran"
"$REAL_GIT" -C "$PROJECT_DIR" remote set-url origin git@github.com:acme/example-ui.git

# --- legacy meta without sourceRef uses the local commit time --------------
jq -n '{project:"example-ui"}' > "$PKB/meta.json"
touch -t 200001010000 "$PKB/meta.json"
run_status "$PROJECT" --json
check "legacy meta: stale" stale "$(field .state)"
check "legacy meta: basis local-commit" local-commit "$(field .freshnessBasis)"

# --- built from a feature branch checkout: always stale --------------------
write_meta "checkout:feat/line-item" "$REMOTE_SHA"
touch -t 209901010000 "$PKB/meta.json"
run_status "$PROJECT" --json
check "checkout source: stale" stale "$(field .state)"
check "checkout source: basis none" none "$(field .freshnessBasis)"
[[ "$(field .reason)" == *"default branch"* ]] && pass "checkout source: reason names the default branch" \
  || fail "checkout source: reason: $(field .reason)"

# --- unknown: no git history to compare against ----------------------------
NOGIT="$WORKSPACE/plain-dir"
mkdir -p "$NOGIT/.mra/pkb"
for doc in conventions architecture sitemap api-surface; do
  printf '%s\n' "$GOOD_DOC" > "$NOGIT/.mra/pkb/$doc.md"
done
jq -n '{project:"plain-dir"}' > "$NOGIT/.mra/pkb/meta.json"
run_status plain-dir --json
check "unknown: exit 0" 0 "$RC"
check "unknown: state" unknown "$(field .state)"
check "unknown: basis none" none "$(field .freshnessBasis)"

# --- build: a running analysis is reported next to the state ---------------
# A checkout build writes meta.json before any document, so mid-build the state
# reads incomplete exactly like a build that broke. .build tells them apart.
LOCK="$PROJECT_DIR/.mra/pkb.lock"
reset_pkb
write_meta "checkout:feat/x" "$BASE_SHA"
run_status "$PROJECT" --json
check "build: no lock, not running" false "$(field .build.running)"
check "build: no lock, no pid" null "$(field .build.pid)"

sleep 300 &
LIVE_PID=$!
printf '%s %s\n' "$LIVE_PID" "$(date +%s)" > "$LOCK"
run_status "$PROJECT" --json
check "build: live lock, running" true "$(field .build.running)"
check "build: live lock, pid" "$LIVE_PID" "$(field .build.pid)"
check "build: state is still mra's verdict" incomplete "$(field .state)"

rm -f "$LOCK"
mkdir "$LOCK" && printf '%s %s\n' "$LIVE_PID" "$(date +%s)" > "$LOCK/owner"
run_status "$PROJECT" --json
check "build: legacy directory lock, running" true "$(field .build.running)"
rm -f "$LOCK/owner"; rmdir "$LOCK"

kill "$LIVE_PID" 2>/dev/null; wait "$LIVE_PID" 2>/dev/null
printf '%s %s\n' "$LIVE_PID" "$(date +%s)" > "$LOCK"
run_status "$PROJECT" --json
check "build: dead owner, not running" false "$(field .build.running)"
check "build: dead owner, no pid" null "$(field .build.pid)"
[[ -f "$LOCK" ]] && pass "build: pkb-status leaves a stale lock alone" || fail "build: pkb-status removed a lock"
rm -f "$LOCK"

# --- human output is one line ----------------------------------------------
reset_pkb
run_status "$PROJECT"
check "human: exit 0" 0 "$RC"
check "human: one line" 1 "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')"
[[ "$OUT" == *"$PROJECT"*missing* ]] && pass "human: names project and state" \
  || fail "human: $OUT"

# --- usage errors are the only non-zero exits ------------------------------
run_status
[[ "$RC" -ne 0 ]] && pass "usage: no project fails" || fail "usage: no project exited 0"
run_status no-such-project --json
[[ "$RC" -ne 0 ]] && pass "usage: unknown project fails" || fail "usage: unknown project exited 0"
run_status "$PROJECT" --bogus
[[ "$RC" -ne 0 ]] && pass "usage: unknown option fails" || fail "usage: unknown option exited 0"

echo
echo "pkb-status: $passes passed, $errors failed"
[[ "$errors" -eq 0 ]]
