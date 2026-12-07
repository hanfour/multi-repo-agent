#!/usr/bin/env bash
# shellcheck disable=SC2218
# (file-wide) push_repo is sourced from lib/sync.sh and replaced below by a
# test double; older linters misread that as "function defined later".
#
# `branch pr` / `branch merge` outcomes per repo, as records a caller can read
# instead of log text. Two "skips" were failures that exited 0 (a misspelled
# --base skipped every repo; a branch that did not fully push), UNKNOWN
# mergeability (normal right after a push) stopped the run like a conflict, and
# every CI state that was not green read "CI not green".
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for lib in colors sync branch branch-ops deps pr-ops ci; do
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/lib/$lib.sh"
done

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
STATE="$TMP/state"; mkdir -p "$STATE"
export MERGEABLE_POLL_INTERVAL=0 MERGEABLE_POLL_ATTEMPTS=3
BRANCH_RESULT_FILE="$TMP/results"

# Per-repo gh answers come from files under $STATE named after the repo:
#   <repo>.mergeable  one mergeable value per `pr view`, the last one repeats
#   <repo>.ci         pass | pending | fail | none | error
#   <repo>.url        an existing PR's URL
#   <repo>.state      the PR state (default OPEN); no .mergeable file = no PR
#   <repo>.mergefail / <repo>.createfail  that command fails
gh() {
  local repo; repo=$(basename "$PWD")
  echo "$repo $*" >> "$STATE/calls"
  case "$1 $2" in
    "pr view")
      if [[ "$*" == *"--json url"* ]]; then cat "$STATE/$repo.url" 2>/dev/null; return 0; fi
      local f="$STATE/$repo.mergeable" m
      [[ -f "$f" ]] || return 1
      m=$(head -1 "$f")
      if [[ $(wc -l < "$f") -gt 1 ]]; then tail -n +2 "$f" > "$f.next"; mv "$f.next" "$f"; fi
      printf '{"number":7,"state":"%s","mergeable":"%s"}\n' "$(cat "$STATE/$repo.state" 2>/dev/null || echo OPEN)" "$m" ;;
    "pr checks")
      local ci; ci=$(cat "$STATE/$repo.ci" 2>/dev/null || echo pass)
      if [[ "$*" == *--json* ]]; then
        case "$ci" in
          fail) echo '[{"bucket":"pass"},{"bucket":"fail"}]' ;;
          none) echo "no checks reported on the 'feat/x' branch" >&2 ;;
          error) echo "HTTP 502: Bad Gateway" >&2 ;;
        esac
        return 1
      fi
      case "$ci" in pass) return 0 ;; pending) return 8 ;; *) return 1 ;; esac ;;
    "pr merge") [[ -f "$STATE/$repo.mergefail" ]] && return 1; return 0 ;;
    "pr create") [[ -f "$STATE/$repo.createfail" ]] && return 1; echo "https://github.com/acme/$repo/pull/7" ;;
    *) return 0 ;;
  esac
}
push_repo() { [[ -f "$STATE/$(basename "$1").pushfail" ]] && return 1; return 0; }

# A repo on main with one commit; with a second arg, also on feat/x one commit ahead.
make_repo() {
  local dir="$1"
  git init -q -b main "$dir"
  git -C "$dir" config user.email t@t.t; git -C "$dir" config user.name t
  git -C "$dir" commit -q --allow-empty -m init
  if [[ -n "${2:-}" ]]; then
    git -C "$dir" checkout -q -b feat/x
    git -C "$dir" commit -q --allow-empty -m work
  fi
}
published() { git -C "$1" update-ref refs/remotes/origin/feat/x HEAD; }
reset_state() { rm -rf "$STATE"; mkdir -p "$STATE"; : > "$BRANCH_RESULT_FILE"; }
record_of() { awk -F'\t' -v r="$1" '$1 == r { print $2 " " $3 }' "$BRANCH_RESULT_FILE" | tail -1; }

expect() {  # label repo "action ok" rc_expected rc_actual
  local label="$1" repo="$2" want="$3" want_rc="$4" rc="$5" got
  got=$(record_of "$repo")
  [[ "$got" == "$want" ]] && ok "$label: records '$want'" || fail "$label: record '$got', want '$want'"
  if [[ "$want_rc" == 0 ]]; then
    [[ "$rc" -eq 0 ]] && ok "$label: returns 0" || fail "$label: rc=$rc, want 0"
  else
    [[ "$rc" -ne 0 ]] && ok "$label: returns non-zero" || fail "$label: returned 0"
  fi
}

# ============================== pr_repo ======================================
P="$TMP/pr"; mkdir -p "$P"
make_repo "$P/feat" x
make_repo "$P/onbase"
make_repo "$P/empty"; git -C "$P/empty" checkout -q -b feat/x
make_repo "$P/det" x; git -C "$P/det" checkout -q --detach HEAD

run() { rc=0; "$@" >/dev/null 2>&1 || rc=$?; }

reset_state; run pr_repo "$P/feat" mian false;  expect "base not found" feat "base_not_found false" 1 "$rc"
reset_state; run pr_repo "$P/onbase" "" false;  expect "on base" onbase "skipped_on_base true" 0 "$rc"
reset_state; run pr_repo "$P/empty" "" false;   expect "no commits" empty "skipped_no_commits true" 0 "$rc"
reset_state; run pr_repo "$P/det" "" false;     expect "detached" det "skipped_detached true" 0 "$rc"
reset_state; run pr_repo "$P/feat" "" true;     expect "dry run" feat "would_open true" 0 "$rc"
reset_state; touch "$STATE/feat.pushfail"
run pr_repo "$P/feat" "" false;                 expect "push failed" feat "push_failed false" 1 "$rc"
reset_state; run pr_repo "$P/feat" "" false;    expect "not published" feat "not_published false" 1 "$rc"
published "$P/feat"
reset_state; run pr_repo "$P/feat" "" false;    expect "opened" feat "opened true" 0 "$rc"
# The body mra assembles from the commits is machine-written, and says so with a
# hidden marker `mra why` reads; gh's --fill would post it unmarked.
create=$(sed -n '/^feat pr create/,$p' "$STATE/calls")
[[ "$create" == *"<!-- mra:pr-fill -->"* ]] && ok "an opened PR's body carries mra's hidden marker" \
  || fail "an opened PR's body has no mra marker: $create"
[[ "$create" != *"--fill"* ]] && ok "the PR body is not left to gh --fill" || fail "gh --fill is used: $create"
[[ "$create" == *"--title work"* ]] && ok "a one-commit PR is titled by its commit" || fail "title: $create"
reset_state; echo "https://github.com/acme/feat/pull/3" > "$STATE/feat.url"
run pr_repo "$P/feat" "" false;                 expect "exists" feat "exists true" 0 "$rc"
reset_state; touch "$STATE/feat.createfail"
run pr_repo "$P/feat" "" false;                 expect "create failed" feat "create_failed false" 1 "$rc"

# A misspelled --base used to "skip" every repo and exit 0.
W="$TMP/ws-pr"; mkdir -p "$W/.collab"
echo '{"gitOrg":"x","projects":{"a":{"deps":{},"consumedBy":[]},"b":{"deps":{},"consumedBy":[]}}}' > "$W/.collab/dep-graph.json"
make_repo "$W/a" x; make_repo "$W/b" x
reset_state; run pr_workspace "$W" mian false
[[ $rc -ne 0 ]] && ok "pr_workspace --base mian: non-zero" || fail "pr_workspace --base mian: exited 0"
[[ "$(record_of a)|$(record_of b)" == "base_not_found false|base_not_found false" ]] \
  && ok "pr_workspace --base mian: every repo records base_not_found" || fail "pr_workspace: $(cat "$BRANCH_RESULT_FILE")"

# A repo the scan passes over is still accounted for.
git -C "$W/b" checkout -q main
reset_state; run pr_workspace "$W" "" true
[[ "$(record_of b)" == "skipped_on_base true" ]] && ok "pr_workspace: a repo on its base is recorded" \
  || fail "pr_workspace: b record '$(record_of b)'"

# ============================= merge_repo ====================================
M="$TMP/merge"; mkdir -p "$M"
make_repo "$M/r" x
mrun() { reset_state; for kv in "$@"; do printf '%s\n' "${kv#*=}" | tr ',' '\n' > "$STATE/r.${kv%%=*}"; done; }
views() { grep -c 'pr view' "$STATE/calls"; }

mrun mergeable=MERGEABLE ci=pass;        run merge_repo "$M/r" merge false; expect "merged" r "merged true" 0 "$rc"
mrun mergeable=MERGEABLE ci=pass;        run merge_repo "$M/r" merge true;  expect "dry run" r "would_merge true" 0 "$rc"
reset_state;                             run merge_repo "$M/r" merge false; expect "no PR" r "no_pr true" 0 "$rc"
mrun mergeable=MERGEABLE state=MERGED;   run merge_repo "$M/r" merge false; expect "PR not open" r "pr_not_open true" 0 "$rc"
mrun mergeable=CONFLICTING;              run merge_repo "$M/r" merge false; expect "conflict" r "not_mergeable false" 1 "$rc"
[[ "$(views)" == 1 ]] && ok "conflict: not re-queried" || fail "conflict: pr view called $(views) times"

mrun mergeable=UNKNOWN,MERGEABLE ci=pass; run merge_repo "$M/r" merge false
expect "unknown then mergeable" r "merged true" 0 "$rc"
[[ "$(views)" == 2 ]] && ok "unknown then mergeable: re-queried once" || fail "unknown then mergeable: pr view called $(views) times"
mrun mergeable=UNKNOWN;                  run merge_repo "$M/r" merge false
expect "unknown throughout" r "mergeability_unknown false" 1 "$rc"
[[ "$(views)" == 3 ]] && ok "unknown throughout: asked MERGEABLE_POLL_ATTEMPTS times" || fail "unknown throughout: pr view called $(views) times"

mrun mergeable=MERGEABLE ci=pending;     out=$(merge_repo "$M/r" merge false 2>&1); rc=$?
expect "ci pending" r "ci_pending false" 1 "$rc"
[[ "$out" == *"--wait-ci"* ]] && ok "ci pending: points at --wait-ci" || fail "ci pending: message: $out"
mrun mergeable=MERGEABLE ci=fail;        run merge_repo "$M/r" merge false; expect "ci failed" r "ci_failed false" 1 "$rc"
mrun mergeable=MERGEABLE ci=none;        run merge_repo "$M/r" merge false; expect "no ci" r "ci_none false" 1 "$rc"
mrun mergeable=MERGEABLE ci=error;       run merge_repo "$M/r" merge false; expect "ci unreadable" r "ci_error false" 1 "$rc"
mrun mergeable=MERGEABLE ci=pass mergefail=1; run merge_repo "$M/r" merge false; expect "merge failed" r "merge_failed false" 1 "$rc"

# --wait-ci: each way the wait ends is its own outcome.
for pair in 1:ci_failed 2:ci_timeout 3:ci_none 4:ci_error; do
  wait_for_pr_checks() { return "${pair%%:*}"; }
  mrun mergeable=MERGEABLE; run merge_repo "$M/r" merge false false 60
  expect "wait returns ${pair%%:*}" r "${pair#*:} false" 1 "$rc"
done
source "$SCRIPT_DIR/lib/ci.sh"

# =========================== merge_workspace =================================
MW="$TMP/ws-merge"; mkdir -p "$MW/.collab"
echo '{"gitOrg":"x","projects":{"a":{"deps":{},"consumedBy":[]},"b":{"deps":{},"consumedBy":[]},"c":{"deps":{},"consumedBy":[]}}}' > "$MW/.collab/dep-graph.json"
for r in a b c; do make_repo "$MW/$r" x; done
reset_state
echo MERGEABLE > "$STATE/a.mergeable"; echo CONFLICTING > "$STATE/b.mergeable"; echo MERGEABLE > "$STATE/c.mergeable"
rc=0; out=$(merge_workspace "$MW" merge false 2>&1) || rc=$?
[[ $rc -ne 0 ]] && ok "stop: non-zero" || fail "stop: exited 0"
[[ "$(record_of a)|$(record_of b)|$(record_of c)" == "merged true|not_mergeable false|not_reached false" ]] \
  && ok "stop: records merged, the stop, and what was not reached" || fail "stop: records $(tr '\t\n' ' ;' < "$BRANCH_RESULT_FILE")"
grep -q 'merged: a$' <<<"$out" && ok "stop: summary names what merged" || fail "stop: summary: $out"
grep -q 'stopped at b (not_mergeable)' <<<"$out" && ok "stop: summary names where it stopped" || fail "stop: summary: $out"
grep -q 'not reached: c$' <<<"$out" && ok "stop: summary names what was not reached" || fail "stop: summary: $out"
grep -q '^c pr merge' "$STATE/calls" && fail "stop: c was merged after the stop" || ok "stop: c untouched"

# Without a caller's sink the summary still prints, and no records leak.
unset BRANCH_RESULT_FILE
rm -rf "$STATE"; mkdir -p "$STATE"; echo CONFLICTING > "$STATE/a.mergeable"
out=$(merge_workspace "$MW" merge false 2>&1) || true
grep -q 'stopped at a (not_mergeable)' <<<"$out" && ok "stop without a sink: summary prints" || fail "stop without a sink: $out"
BRANCH_RESULT_FILE="$TMP/results"

# ============================= --json dispatch ===============================
# gh is a separate process here; the stub answers auth and has no PRs.
BIN="$TMP/bin"; mkdir -p "$BIN"
printf '#!/usr/bin/env bash\ncase "$1 $2" in "auth status") exit 0 ;; "pr view") exit 1 ;; esac\nexit 0\n' > "$BIN/gh"
chmod +x "$BIN/gh"
git -C "$W/b" checkout -q feat/x
rc=0; json=$(PATH="$BIN:$PATH" MRA_WORKSPACE="$W" bash "$SCRIPT_DIR/bin/mra.sh" branch pr --json --base mian 2>/dev/null) || rc=$?
[[ $rc -eq 1 ]] && ok "branch pr --json: exits 1 on base_not_found" || fail "branch pr --json: rc=$rc"
[[ "$(jq -c 'sort_by(.repo)' <<<"$json" 2>/dev/null)" == '[{"repo":"a","action":"base_not_found","ok":false},{"repo":"b","action":"base_not_found","ok":false}]' ]] \
  && ok "branch pr --json: stdout is exactly the records" || fail "branch pr --json: stdout: $json"
rc=0; json=$(PATH="$BIN:$PATH" MRA_WORKSPACE="$W" bash "$SCRIPT_DIR/bin/mra.sh" branch merge --json a 2>/dev/null) || rc=$?
[[ $rc -eq 0 ]] && ok "branch merge --json: exits 0 when nothing to merge" || fail "branch merge --json: rc=$rc"
[[ "$(jq -c . <<<"$json" 2>/dev/null)" == '[{"repo":"a","action":"no_pr","ok":true}]' ]] \
  && ok "branch merge --json: stdout is exactly the records" || fail "branch merge --json: stdout: $json"

echo "=== branch-outcomes: $pass passed, $errors failed ==="
[[ $errors -eq 0 ]]
