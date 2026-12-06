#!/usr/bin/env bash
# A review uses the PKB only when its core documents are all present and valid.
#
# Using a PKB also narrows the model's --add-dir from the whole project to the
# directories of the changed files. Before this gate the review only asked
# whether meta.json existed, so a PKB with no documents (a build in progress, or
# one whose generators all failed) printed "PKB available" and the model lost
# the whole project in exchange for an empty knowledge base.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MRA_REVIEW_POST_MODE=none
export MRA_REVIEW_PR_CONTEXT=0
export MRA_REVIEW_EMIT_JSON=1

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export MRA_CONFIG="$TMP/config.json"
echo '{"configVersion":2,"review":{"providerMode":"claude","primaryProvider":"claude"}}' > "$MRA_CONFIG"

WS="$TMP/ws"
mkdir -p "$WS/.collab" "$WS/proj"
echo '{"projects":{"proj":{"type":"node","deps":{},"consumedBy":[],"confidence":{}}},"gitOrg":"acme","workspace":"'"$WS"'","version":1,"lastScan":"now"}' \
  > "$WS/.collab/dep-graph.json"

R="$WS/proj"
git -C "$R" init -q -b main
git -C "$R" config user.email t@t.t; git -C "$R" config user.name t
mkdir -p "$R/src" "$R/docs"
printf 'one\n' > "$R/src/f.txt"; printf 'readme\n' > "$R/docs/r.txt"
git -C "$R" add . && git -C "$R" commit -q -m init
git -C "$R" checkout -q -b feature
printf 'two\n' >> "$R/src/f.txt"; git -C "$R" commit -q -am change
R_REAL=$(cd "$R" && pwd -P)

for lib in colors config project-path review-verdict args review-diff review-prompt \
           stack-versions review-context review-provider review-json review-strategy \
           review-pr-discussion review-pr-threads review-adjudication review-premise \
           review-refute review-exec-verify review-post review-select review-rules-context \
           pkb pkb-cache pkb-query pkb-prompts review; do
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/lib/$lib.sh" 2>/dev/null || true
done

ADD_DIRS_FILE="$TMP/add-dirs"
PROMPT_FILE="$TMP/prompt"
review_call_model() {
  [[ "$1" == "--stream" ]] && shift
  if [[ ! -e "$ADD_DIRS_FILE" ]]; then
    printf '%s' "$6" > "$ADD_DIRS_FILE"
    printf '%s' "$3" > "$PROMPT_FILE"
  fi
  printf '%s\n' '{"status":"APPROVED","summary":"x","comments":[]}'
}

GOOD_DOC='# Knowledge

PKB_GATE_MARKER: this synthetic document is long enough to pass the same
validation the generator applies to every core document.'
PKB="$R/.mra/pkb"
write_pkb() {
  rm -rf "$R/.mra"
  mkdir -p "$PKB"
  printf '{"version":2,"project":"proj"}\n' > "$PKB/meta.json"
  local doc
  for doc in "$@"; do printf '%s\n' "$GOOD_DOC" > "$PKB/$doc.md"; done
}

OUT=""
run_review() {
  rm -f "$ADD_DIRS_FILE" "$PROMPT_FILE"
  OUT=$(review_project "$WS" proj --base main 2>&1)
}
add_dirs() { cat "$ADD_DIRS_FILE" 2>/dev/null; }
full_project=$(build_add_dir_string "$R_REAL")
warnings() { printf '%s\n' "$OUT" | grep -c 'PKB not used' || true; }

# --- no PKB at all: the whole project, and nothing to warn about -------------
rm -rf "$R/.mra"
run_review
[[ "$(add_dirs)" == "$full_project" ]] && ok "no PKB: the whole project is in context" \
  || fail "no PKB: add-dir was [$(add_dirs)]"
[[ "$(warnings)" == 0 ]] && ok "no PKB: no warning" || fail "no PKB: warned: $OUT"

# --- meta.json only (a build in progress, or one that broke) -----------------
write_pkb
run_review
[[ "$(add_dirs)" == "$full_project" ]] && ok "meta only: the whole project stays in context" \
  || fail "meta only: add-dir narrowed to [$(add_dirs)]"
[[ "$OUT" != *"PKB available"* ]] && ok "meta only: does not claim the PKB is available" \
  || fail "meta only: claimed PKB available: $OUT"
[[ "$(warnings)" == 1 ]] && ok "meta only: one warning" || fail "meta only: expected one warning: $OUT"
[[ "$OUT" == *sitemap* ]] && ok "meta only: the warning names a missing document" \
  || fail "meta only: warning does not name the documents: $OUT"

# --- one core document missing -----------------------------------------------
write_pkb conventions architecture api-surface
run_review
[[ "$(add_dirs)" == "$full_project" ]] && ok "incomplete: the whole project stays in context" \
  || fail "incomplete: add-dir narrowed to [$(add_dirs)]"
grep -q PKB_GATE_MARKER "$PROMPT_FILE" && fail "incomplete: PKB documents reached the prompt" \
  || ok "incomplete: no PKB documents in the prompt"

# --- one core document invalid -------------------------------------------------
write_pkb conventions architecture api-surface
printf 'Error: Reached max turns (40)\n' > "$PKB/sitemap.md"
run_review
[[ "$(add_dirs)" == "$full_project" ]] && ok "invalid: the whole project stays in context" \
  || fail "invalid: add-dir narrowed to [$(add_dirs)]"
[[ "$(warnings)" == 1 && "$OUT" == *invalid* ]] && ok "invalid: one warning that says invalid" \
  || fail "invalid: warning: $OUT"

# --- every core document valid: the PKB is used --------------------------------
write_pkb conventions architecture api-surface sitemap
run_review
[[ "$(add_dirs)" == "$(build_add_dir_string "$R_REAL/src" "$R_REAL")" ]] && ok "usable: context is the changed directories plus the root" \
  || fail "usable: add-dir was [$(add_dirs)]"
[[ "$OUT" == *"PKB available"* ]] && ok "usable: says the PKB is used" || fail "usable: no PKB line: $OUT"
[[ "$(warnings)" == 0 ]] && ok "usable: no warning" || fail "usable: warned: $OUT"
grep -q PKB_GATE_MARKER "$PROMPT_FILE" && ok "usable: PKB documents reach the prompt" \
  || fail "usable: PKB documents missing from the prompt"

# --- a build writes meta.json while the review decides ----------------------
# The first existence check sees nothing; by the next one a build has created
# meta.json and no documents. The review must decide from one look.
write_pkb
pkb_exists_real=$(declare -f pkb_exists)
PKB_EXISTS_CALLS="$TMP/pkb-exists-calls"
: > "$PKB_EXISTS_CALLS"
pkb_exists() {
  printf 'x' >> "$PKB_EXISTS_CALLS"
  [[ "$(wc -c < "$PKB_EXISTS_CALLS" | tr -d ' ')" -gt 1 ]]
}
run_review
eval "$pkb_exists_real"
[[ "$OUT" != *"PKB available"* ]] && ok "racing build: a partial PKB is not used" \
  || fail "racing build: a PKB that appeared mid-decision was used: $OUT"
[[ "$(add_dirs)" == "$full_project" ]] && ok "racing build: the whole project stays in context" \
  || fail "racing build: add-dir narrowed to [$(add_dirs)]"

echo "---"; echo "Passed: $pass"; echo "Failed: $errors"
exit $((errors > 0 ? 1 : 0))
