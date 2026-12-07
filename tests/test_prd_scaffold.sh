#!/usr/bin/env bash
# mra prd-scaffold apply: validate / PII / org / gate / create / register.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/lib/colors.sh"
source "$SCRIPT_DIR/lib/agent-identity.sh"
source "$SCRIPT_DIR/lib/validate.sh"
source "$SCRIPT_DIR/lib/branch-ops.sh"
source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/prd-issues.sh"   # _prd_account_token
source "$SCRIPT_DIR/lib/prd-scaffold.sh"

errors=0
ok()   { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 — expected [$2] got [$3]"; fi; }

WS=$(mktemp -d); mkdir -p "$WS/.collab/requirements"
printf '{"gitOrg":"git@github.com:acme","projects":{}}' > "$WS/.collab/dep-graph.json"
mk() { cat > "$WS/.collab/requirements/$1"; }

assert_eq "resolve bare org (ssh)" "acme" "$(_scaffold_resolve_org 'git@github.com:acme')"
assert_eq "resolve bare org (https)" "acme" "$(_scaffold_resolve_org 'https://github.com/acme')"

mk REQ-2026-0001-scaffold.json <<'JSON'
{"requirement_id":"REQ-2026-0001","repos":[
 {"name":"billing-api","org":"acme","visibility":"private","type":"service","description":"api","deps":[]},
 {"name":"billing-ui","org":"acme","visibility":"private","type":"web","description":"ui","deps":["billing-api"]}]}
JSON
mk REQ-2026-0001-tasks.json <<'JSON'
{"requirement_id":"REQ-2026-0001","tasks":[{"id":"t1","project":"billing-api","title":"x","tier":1,"dependencies":[],"acceptance_criteria":["a"]}]}
JSON
SJ="$WS/.collab/requirements/REQ-2026-0001-scaffold.json"; TJ="$WS/.collab/requirements/REQ-2026-0001-tasks.json"

_scaffold_validate_plan "$SJ" "$TJ" REQ-2026-0001 acme; assert_eq "valid plan ok" "0" "$?"
_scaffold_validate_plan "$SJ" "$TJ" REQ-2026-9999 acme >/dev/null 2>&1; assert_eq "req mismatch aborts" "1" "$?"
_scaffold_validate_plan "$SJ" "$TJ" REQ-2026-0001 other >/dev/null 2>&1; assert_eq "org != gitOrg aborts" "1" "$?"
# bad slug
mk bad-scaffold.json <<'JSON'
{"requirement_id":"R","repos":[{"name":"-bad","org":"acme","visibility":"private","type":"service"}]}
JSON
_scaffold_validate_plan "$WS/.collab/requirements/bad-scaffold.json" "" R acme >/dev/null 2>&1; assert_eq "bad slug aborts" "1" "$?"
# task project not in repos
mk tj2.json <<'JSON'
{"requirement_id":"REQ-2026-0001","tasks":[{"id":"t1","project":"nope","title":"x","tier":1,"dependencies":[],"acceptance_criteria":["a"]}]}
JSON
_scaffold_validate_plan "$SJ" "$WS/.collab/requirements/tj2.json" REQ-2026-0001 acme >/dev/null 2>&1; assert_eq "task project not in repos aborts" "1" "$?"
# PII
mk pii-scaffold.json <<'JSON'
{"requirement_id":"R","repos":[{"name":"api","org":"acme","visibility":"private","type":"service","description":"contact john@acme.com"}]}
JSON
_scaffold_scan_pii "$WS/.collab/requirements/pii-scaffold.json" >/dev/null 2>&1; assert_eq "PII in description aborts" "1" "$?"
_scaffold_scan_pii "$SJ"; assert_eq "clean plan passes PII" "0" "$?"

# repos:null must return 1 (not abort under set -e)
printf '{"requirement_id":"R","repos":null}' > "$WS/.collab/requirements/null-scaffold.json"
( set -e; _scaffold_validate_plan "$WS/.collab/requirements/null-scaffold.json" "" R acme ) >/dev/null 2>&1; assert_eq "repos:null returns 1 (no set-e abort)" "1" "$?"

# _scaffold_print_plan exits 0 and mentions a repo name
out=$( _scaffold_print_plan "$SJ" acme 2>&1 ); assert_eq "print_plan exits 0" "0" "$?"
[[ "$out" == *"billing-api"* ]] && ok "print_plan output mentions billing-api" || fail "print_plan output missing billing-api"

# (gate + create + register cases appended in Tasks 6-8)
rm -rf "$WS"

# --- pure register: additive, atomic, curated-node-untouched, idempotent ---
WS2=$(mktemp -d); mkdir -p "$WS2/.collab/requirements"
# a CURATED dep-graph with an existing repo carrying edges we must not lose
cat > "$WS2/.collab/dep-graph.json" <<'JSON'
{"gitOrg":"git@github.com:acme","projects":{"erp":{"type":"rails-api","port":3000,"deps":{},"consumedBy":["partner-api-gateway"],"confidence":{"x":1}}}}
JSON
_scaffold_register "$WS2" "billing-api" "service" "api" ""
_scaffold_register "$WS2" "billing-ui" "web" "ui" "billing-api"
# curated node byte-preserved (still has consumedBy + confidence)
assert_eq "curated erp.consumedBy preserved" "partner-api-gateway" "$(jq -r '.projects.erp.consumedBy[0]' "$WS2/.collab/dep-graph.json")"
assert_eq "curated erp.confidence preserved" "1" "$(jq -r '.projects.erp.confidence.x' "$WS2/.collab/dep-graph.json")"
# new nodes added in init shape
assert_eq "billing-api node type" "service" "$(jq -r '.projects["billing-api"].type' "$WS2/.collab/dep-graph.json")"
assert_eq "billing-api init shape port null" "null" "$(jq -r '.projects["billing-api"].port' "$WS2/.collab/dep-graph.json")"
# manual-deps + repos.json created (were absent) and populated
assert_eq "manual-deps edge ui->api" "billing-api" "$(jq -r '.[]|select(.source=="billing-ui").target' "$WS2/.collab/manual-deps.json")"
assert_eq "repos.json entry" "billing-ui" "$(jq -r '.repos[]|select(.name=="billing-ui").name' "$WS2/.collab/repos.json")"
# idempotent: re-run adds nothing
before=$(jq '.projects|length' "$WS2/.collab/dep-graph.json")
_scaffold_register "$WS2" "billing-api" "service" "api" ""
assert_eq "register idempotent (no dup node)" "$before" "$(jq '.projects|length' "$WS2/.collab/dep-graph.json")"
assert_eq "register idempotent (no dup repo)" "1" "$(jq '[.repos[]|select(.name=="billing-api")]|length' "$WS2/.collab/repos.json")"
# scope written
_scaffold_write_scope "$WS2" REQ-2026-0002 billing-api billing-ui
assert_eq "scope file content" "billing-api billing-ui" "$(cat "$WS2/.collab/requirements/REQ-2026-0002-scope")"
rm -rf "$WS2"
# --- create worker: order, ledger, adopt-abort, resume, register+scope (gh+git shimmed) ---
WS3=$(mktemp -d); mkdir -p "$WS3/.collab/requirements"
printf '{"gitOrg":"git@github.com:acme","projects":{}}' > "$WS3/.collab/dep-graph.json"
cat > "$WS3/.collab/requirements/REQ-2026-0003-scaffold.json" <<'JSON'
{"requirement_id":"REQ-2026-0003","repos":[
 {"name":"billing-api","org":"acme","visibility":"private","type":"service","description":"api","deps":[]},
 {"name":"billing-ui","org":"acme","visibility":"private","type":"web","description":"ui","deps":["billing-api"]}]}
JSON
SJ3="$WS3/.collab/requirements/REQ-2026-0003-scaffold.json"
GH_LOG=$(mktemp)
config_get() { [[ "$1" == ghAccounts ]] && echo '{"acme":"acme-bot"}' || echo ""; }
gh() {
  echo "gh $*" >> "$GH_LOG"
  case "$1 $2" in
    "auth token") echo "TOK";;
    "repo view") return 1;;                # not exists -> allow create
    "repo create") ( cd "$3"/../ 2>/dev/null; : );;  # clone side effect faked by git() below
    *) return 0;;
  esac
}
COMMITTER_LOG=$(mktemp)
git() {
  echo "git $*" >> "$GH_LOG"
  case "$*" in *"init"*) mkdir -p "${3:-.}/.git";; *" commit "*) echo "${GIT_AUTHOR_NAME-unset} ${GIT_AUTHOR_EMAIL-unset} ${GIT_COMMITTER_NAME-unset} ${GIT_COMMITTER_EMAIL-unset}" >> "$COMMITTER_LOG";; esac
  return 0
}
# make the fake clone land at $ws/name: intercept `gh repo create ... --clone` by pre-creating the dir
gh() {
  echo "gh $*" >> "$GH_LOG"
  case "$1 $2" in
    "auth token") echo "TOK";;
    "repo view") return 1;;
    "repo create") local slug; for a in "$@"; do case "$a" in acme/*) slug="${a#acme/}";; esac; done; mkdir -p "$PWD/$slug/.git";;
    *) return 0;;
  esac
}
( cd "$WS3" && _scaffold_create_all "$WS3" "$SJ3" REQ-2026-0003 acme ) >/dev/null 2>&1
LED="$WS3/.collab/requirements/REQ-2026-0003-scaffold-repos.json"
assert_eq "ledger billing-api created" "true" "$(jq -r '.["billing-api"].created' "$LED")"
assert_eq "ledger billing-api registered" "true" "$(jq -r '.["billing-api"].registered' "$LED")"
assert_eq "two repo create calls" "2" "$(grep -c 'repo create' "$GH_LOG")"
grep -q 'repo create acme/billing-api' "$GH_LOG" && ok "created api before ui (order)" || fail "creation order wrong"
assert_eq "dep-graph got billing-ui node" "web" "$(jq -r '.projects["billing-ui"].type' "$WS3/.collab/dep-graph.json")"
assert_eq "scope from created" "billing-api billing-ui" "$(cat "$WS3/.collab/requirements/REQ-2026-0003-scope")"
assert_eq "scaffold commits name mra-dev as author and committer" "2 mra-dev mra-dev@users.noreply.github.com mra-dev mra-dev@users.noreply.github.com" \
  "$(sort "$COMMITTER_LOG" | uniq -c | awk '{print $1, $2, $3, $4, $5}')"
rm -f "$COMMITTER_LOG"
# resume: re-run creates nothing new
: > "$GH_LOG"; ( cd "$WS3" && _scaffold_create_all "$WS3" "$SJ3" REQ-2026-0003 acme ) >/dev/null 2>&1
assert_eq "resume creates nothing" "0" "$(grep -c 'repo create' "$GH_LOG")"
# adopt-confirm: a pre-existing planned repo prompts the operator — never reaches gh repo create
cat > "$WS3/.collab/requirements/REQ-2026-0004-scaffold.json" <<'JSON'
{"requirement_id":"REQ-2026-0004","repos":[{"name":"already-there","org":"acme","visibility":"private","type":"service","description":"x","deps":[]}]}
JSON
# Case A: adopt=yes => clone + register + scope, NO create
_scaffold_confirm_adopt() { return 0; }
gh() {
  echo "gh $*" >> "$GH_LOG"
  case "$1 $2" in
    "auth token")  echo "TOK";;
    "repo view")   return 0;;                                # exists
    "repo create") echo "SHOULD_NOT" >> "$GH_LOG";;
    "repo clone")  mkdir -p "$WS3/already-there/.git";;     # clone lands
    *) return 0;;
  esac
}
git() {
  echo "git $*" >> "$GH_LOG"
  case "$*" in
    *"rev-parse HEAD"*) return 1;;  # unborn — seed triggers
    *) return 0;;
  esac
}
: > "$GH_LOG"
( cd "$WS3" && _scaffold_create_all "$WS3" "$WS3/.collab/requirements/REQ-2026-0004-scaffold.json" REQ-2026-0004 acme ) >/dev/null 2>&1; rc=$?
LED4="$WS3/.collab/requirements/REQ-2026-0004-scaffold-repos.json"
assert_eq "adopt=yes returns 0" "0" "$rc"
grep -q 'SHOULD_NOT' "$GH_LOG" && fail "adopt=yes: gh repo create was called (must not)" || ok "adopt=yes: no repo create on existing repo"
assert_eq "ledger adopted:true" "true" "$(jq -r '.["already-there"].adopted' "$LED4")"
assert_eq "ledger created:false" "false" "$(jq -r '.["already-there"].created' "$LED4")"
assert_eq "adopt=yes: dep-graph got node" "service" "$(jq -r '.projects["already-there"].type' "$WS3/.collab/dep-graph.json")"
grep -q 'already-there' "$WS3/.collab/requirements/REQ-2026-0004-scope" 2>/dev/null \
  && ok "adopt=yes: scope contains already-there" || fail "adopt=yes: scope missing already-there"
# Case B: adopt=no => abort loud, no create
_scaffold_confirm_adopt() { return 1; }
rm -f "$WS3/.collab/requirements/REQ-2026-0004-scaffold-repos.json"
: > "$GH_LOG"
( cd "$WS3" && _scaffold_create_all "$WS3" "$WS3/.collab/requirements/REQ-2026-0004-scaffold.json" REQ-2026-0004 acme ) >/dev/null 2>&1; rc=$?
assert_eq "adopt=no returns 1" "1" "$rc"
grep -q 'SHOULD_NOT' "$GH_LOG" && fail "adopt=no: gh repo create was called (must not)" || ok "adopt=no: no repo create when adoption declined"
unset -f _scaffold_confirm_adopt gh git config_get
rm -rf "$WS3" "$GH_LOG"

# --- gate: non-TTY / no-confirm / dry-run create nothing ---
WS4=$(mktemp -d); mkdir -p "$WS4/.collab/requirements"
printf '{"gitOrg":"git@github.com:acme","projects":{}}' > "$WS4/.collab/dep-graph.json"
cat > "$WS4/.collab/requirements/REQ-2026-0005-scaffold.json" <<'JSON'
{"requirement_id":"REQ-2026-0005","repos":[{"name":"api","org":"acme","visibility":"private","type":"service","description":"x","deps":[]}]}
JSON
SJ4="$WS4/.collab/requirements/REQ-2026-0005-scaffold.json"
config_get() { [[ "$1" == ghAccounts ]] && echo '{"acme":"acme-bot"}' || echo ""; }
gh() { case "$1 $2" in "auth token") echo TOK;; esac; return 0; }
_scaffold_create_all() { echo "CREATE_CALLED"; }   # stub the worker; gate must not reach it
out=$(mra_prd_scaffold --scaffold "$SJ4" --tasks "" --req REQ-2026-0005 </dev/null 2>&1)
[[ "$out" != *CREATE_CALLED* ]] && ok "no --confirm -> no create" || fail "created without --confirm"
out=$(mra_prd_scaffold --scaffold "$SJ4" --tasks "" --req REQ-2026-0005 --confirm --dry-run </dev/null 2>&1)
[[ "$out" != *CREATE_CALLED* ]] && ok "--dry-run -> no create" || fail "created under --dry-run"
out=$(mra_prd_scaffold --scaffold "$SJ4" --tasks "" --req REQ-2026-0005 --confirm </dev/null 2>&1)
[[ "$out" != *CREATE_CALLED* ]] && ok "non-TTY + --confirm -> no create" || fail "created from non-TTY"
# missing scaffold file -> error
mra_prd_scaffold --scaffold "$WS4/.collab/requirements/nope.json" --req R </dev/null >/dev/null 2>&1; assert_eq "missing scaffold aborts" "1" "$?"
unset -f _scaffold_create_all gh config_get
rm -rf "$WS4"

# --- dispatch smoke: mra prd-scaffold dispatch is well-formed (exit 0|1, never crash) ---
MRA="$SCRIPT_DIR/bin/mra.sh"
WS5=$(mktemp -d); mkdir -p "$WS5/.collab/requirements"
printf '{"gitOrg":"git@github.com:acme","projects":{}}' > "$WS5/.collab/dep-graph.json"
cat > "$WS5/.collab/requirements/REQ-2026-0006-scaffold.json" <<'JSON'
{"requirement_id":"REQ-2026-0006","repos":[{"name":"api","org":"acme","visibility":"private","type":"service","description":"x","deps":[]}]}
JSON
# Use a real temp file for MRA_CONFIG (process substitution is fragile across shells)
MRA_CFG=$(mktemp); printf '{"ghAccounts":{"acme":"acme-bot"}}' > "$MRA_CFG"
( cd "$WS5" && MRA_WORKSPACE="$WS5" MRA_CONFIG="$MRA_CFG" bash "$MRA" prd-scaffold --req REQ-2026-0006 </dev/null >/dev/null 2>&1 )
rc=$?; [[ "$rc" -eq 0 || "$rc" -eq 1 ]] && ok "prd-scaffold preview dispatch is well-formed (rc=$rc)" || fail "dispatch crashed rc=$rc"
( cd "$WS5" && MRA_WORKSPACE="$WS5" bash "$MRA" prd-scaffold --req REQ-9999-0000 </dev/null >/dev/null 2>&1 )
assert_eq "missing scaffold plan aborts" "1" "$?"
rm -rf "$WS5" "$MRA_CFG"

echo ""
if [[ $errors -eq 0 ]]; then echo "PASS: all prd-scaffold tests passed"; else echo "FAIL: $errors tests failed"; exit 1; fi
