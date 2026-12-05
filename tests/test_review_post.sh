#!/usr/bin/env bash
# Posting a review has four outcomes: the batch inline review, a summary review
# plus individually posted comments, a plain PR comment, or nothing at all. All
# four used to return 0 and log success, so a token without write access
# printed "posted comment" while the PR stayed empty. Every outcome now ends
# with one `review post: mode=... inline=N/M` line, a finding that could not be
# posted inline is carried in the summary or fallback body, and only "nothing
# posted" fails.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

errors=0; pass=0
ok()   { echo "PASS: $1"; pass=$((pass+1)); }
fail() { echo "FAIL: $1"; errors=$((errors+1)); }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"; mkdir -p "$HOME"
unset GH_TOKEN GITHUB_TOKEN MRA_REVIEW_EXPECTED_HEAD_SHA MRA_REVIEW_ALLOW_APPROVE MRA_REVIEW_APPROVE_IF_NO_HIGH

R="$TMP/proj"
git -C "$TMP" init -q -b main proj
git -C "$R" config user.email t@t.t; git -C "$R" config user.name t
git -C "$R" remote add origin git@github.com:acme/proj.git
git -C "$R" commit -q --allow-empty -m init
HEAD_SHA=$(git -C "$R" rev-parse HEAD)

for lib in colors review-json review-post; do
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/lib/$lib.sh"
done

# Each POST is recorded in $CALLS as "<kind> <detail>" and its body kept under
# $TMP/bodies, so a test can see what reached GitHub. GH_* pick each layer's
# answer; a failure looks like gh's own: an error body on stdout, exit 1.
CALLS="$TMP/calls"; BODIES="$TMP/bodies"
GH_BIN="$TMP/bin"; mkdir -p "$GH_BIN"
cat > "$GH_BIN/gh" <<'STUB'
#!/usr/bin/env bash
deny() { echo '{"message":"Resource not accessible by integration"}'; exit 1; }
keep() { n=$(wc -l < "$CALLS" | tr -d ' '); cp "$1" "$BODIES/$2.$n"; }
input=""; method=""; body=""; jqf=""; paginate=false; url=""
args=("$@"); i=0
while [[ $i -lt ${#args[@]} ]]; do
  case "${args[$i]}" in
    --input) i=$((i+1)); input="${args[$i]}" ;;
    --method|-X) i=$((i+1)); method="${args[$i]}" ;;
    -f) i=$((i+1)); body="${args[$i]#body=}" ;;
    --jq) i=$((i+1)); jqf="${args[$i]}" ;;
    --paginate) paginate=true ;;
    repos/*) url="${args[$i]}" ;;
  esac
  i=$((i+1))
done
case "$url" in
  */pulls/1/files*)
    $paginate && echo '{"file":"a.txt","start":1,"end":5}'; exit 0 ;;
  */pulls/1/reviews)
    if jq -e 'has("comments")' "$input" >/dev/null; then
      echo "batch" >> "$CALLS"; keep "$input" batch
      [[ "${GH_BATCH:-ok}" == ok ]] || deny
    else
      echo "summary" >> "$CALLS"; keep "$input" summary
      [[ "${GH_SUMMARY:-ok}" == ok ]] || deny
    fi
    echo '{"id":101}'; exit 0 ;;
  */pulls/1/comments)
    line=$(jq -r '.line' "$input")
    echo "indiv $line" >> "$CALLS"
    case "${GH_INDIV:-ok}" in ok) ;; "fail_line_$line"|fail) deny ;; esac
    echo '{"id":202}'; exit 0 ;;
  */pulls/1)
    echo "$HEAD_SHA"; exit 0 ;;
  */issues/1/comments)
    if [[ -n "$jqf" ]]; then
      [[ -n "${GH_EXISTING:-}" ]] && echo "$GH_EXISTING"; exit 0
    fi
    echo "fallback" >> "$CALLS"; printf '%s' "$body" > "$BODIES/fallback"
    [[ "${GH_FALLBACK:-ok}" == ok ]] || deny
    echo '{"id":303}'; exit 0 ;;
  */issues/comments/*)
    echo "patch $method" >> "$CALLS"; printf '%s' "$body" > "$BODIES/fallback"
    [[ "${GH_FALLBACK:-ok}" == ok ]] || deny
    echo '{"id":303}'; exit 0 ;;
esac
echo "unexpected gh call: $*" >&2; exit 1
STUB
chmod +x "$GH_BIN/gh"
export PATH="$GH_BIN:$PATH" CALLS BODIES HEAD_SHA

# One finding outside the only hunk (a.txt 1-5), listed FIRST, then two inside.
# The individual-comment loop used to be bounded by the filtered count but
# index the unfiltered list, so it posted line 99 and never posted line 3.
REVIEW='{"status":"CHANGES_REQUESTED","summary":"two problems","comments":[
  {"path":"a.txt","line":99,"severity":"MEDIUM","body":"OUTSIDE-HUNK finding"},
  {"path":"a.txt","line":2,"severity":"HIGH","body":"LINE-TWO finding"},
  {"path":"a.txt","line":3,"severity":"MEDIUM","body":"LINE-THREE finding"}]}'

run_post() {
  : > "$CALLS"; rm -rf "$BODIES"; mkdir -p "$BODIES"
  rc=0
  post_inline_review "$R" 1 "$REVIEW" > "$TMP/out" 2>/dev/null || rc=$?
  out=$(cat "$TMP/out")
}
body_of() { cat "$BODIES/$1".* 2>/dev/null; }

# --- 1. batch review accepted -------------------------------------------------
GH_BATCH=ok run_post
[[ $rc -eq 0 ]] && ok "batch: returns 0" || fail "batch: rc=$rc"
grep -qx 'review post: mode=batch inline=2/2' <<<"$out" \
  && ok "batch: result line on stdout" || fail "batch: result line missing: $out"
[[ "$(grep -c . "$CALLS")" == 1 ]] && ok "batch: one POST, nothing else" || fail "batch: calls: $(cat "$CALLS")"
[[ "$(body_of batch | jq -c '[.comments[].line]')" == "[2,3]" ]] \
  && ok "batch: inline comments are the in-hunk ones" || fail "batch: inline lines $(body_of batch | jq -c '[.comments[].line]')"

# --- 2. batch refused, every comment posted individually ----------------------
GH_BATCH=fail GH_INDIV=ok GH_SUMMARY=ok run_post
[[ $rc -eq 0 ]] && ok "individual: returns 0" || fail "individual: rc=$rc"
grep -qx 'review post: mode=individual inline=2/2' <<<"$out" \
  && ok "individual: result line counts 2/2" || fail "individual: result line: $out"
[[ "$(grep '^indiv' "$CALLS" | awk '{print $2}' | sort | tr '\n' ' ')" == "2 3 " ]] \
  && ok "individual: posts exactly the in-hunk comments (lines 2 and 3)" \
  || fail "individual: posted lines $(grep '^indiv' "$CALLS" | tr '\n' ' ')"
grep -q '^status: CHANGES_REQUESTED' <<<"$(sed 's/^\[review\] //' <<<"$out")" \
  && ok "individual: the status line a stdout parser reads is printed" || fail "individual: no status line: $out"

# --- 3. one inline comment refused: it moves into the summary -----------------
GH_BATCH=fail GH_INDIV=fail_line_3 GH_SUMMARY=ok run_post
[[ $rc -eq 0 ]] && ok "partial: returns 0" || fail "partial: rc=$rc"
grep -qx 'review post: mode=individual inline=1/2' <<<"$out" \
  && ok "partial: result line counts 1/2" || fail "partial: result line: $out"
summary_body=$(body_of summary | jq -r .body)
[[ "$summary_body" == *"LINE-THREE finding"* ]] \
  && ok "partial: the refused comment is in the summary body" || fail "partial: refused comment lost: $summary_body"
[[ "$summary_body" != *"LINE-TWO finding"* ]] \
  && ok "partial: the posted comment is not repeated in the summary" || fail "partial: posted comment duplicated"
[[ "$summary_body" == *"OUTSIDE-HUNK finding"* ]] \
  && ok "partial: the out-of-hunk finding is still in the summary" || fail "partial: out-of-hunk finding lost"

# --- 4. summary only: no inline comment accepted ------------------------------
GH_BATCH=fail GH_INDIV=fail GH_SUMMARY=ok run_post
[[ $rc -eq 0 ]] && ok "summary-only: returns 0 (every finding is on the PR)" || fail "summary-only: rc=$rc"
grep -qx 'review post: mode=individual inline=0/2' <<<"$out" \
  && ok "summary-only: result line counts 0/2" || fail "summary-only: result line: $out"
summary_body=$(body_of summary | jq -r .body)
[[ "$summary_body" == *"LINE-TWO finding"* && "$summary_body" == *"LINE-THREE finding"* ]] \
  && ok "summary-only: both refused comments are in the summary" || fail "summary-only: findings lost: $summary_body"

# --- 5. no review accepted: the plain comment carries everything --------------
GH_BATCH=fail GH_INDIV=fail GH_SUMMARY=fail GH_FALLBACK=ok run_post
[[ $rc -eq 0 ]] && ok "comment: returns 0" || fail "comment: rc=$rc"
grep -qx 'review post: mode=comment inline=0/2' <<<"$out" \
  && ok "comment: result line" || fail "comment: result line: $out"
fb=$(cat "$BODIES/fallback" 2>/dev/null)
[[ "$fb" == *"LINE-TWO finding"* && "$fb" == *"LINE-THREE finding"* && "$fb" == *"OUTSIDE-HUNK finding"* ]] \
  && ok "comment: every finding is in the plain comment" || fail "comment: findings lost: $fb"

# --- 6. inline comment posted, then summary refused: no duplicate in fallback -
GH_BATCH=fail GH_INDIV=fail_line_3 GH_SUMMARY=fail GH_FALLBACK=ok run_post
grep -qx 'review post: mode=comment inline=1/2' <<<"$out" \
  && ok "comment+inline: result line counts the inline comment" || fail "comment+inline: result line: $out"
fb=$(cat "$BODIES/fallback" 2>/dev/null)
[[ "$fb" == *"LINE-THREE finding"* && "$fb" != *"LINE-TWO finding"* ]] \
  && ok "comment+inline: fallback carries only what is not on the PR" || fail "comment+inline: fallback body: $fb"

# --- 7. nothing accepted anywhere ---------------------------------------------
GH_BATCH=fail GH_INDIV=fail GH_SUMMARY=fail GH_FALLBACK=fail run_post
[[ $rc -ne 0 ]] && ok "none: returns non-zero" || fail "none: returned 0 with nothing posted"
grep -qx 'review post: mode=none inline=0/2' <<<"$out" \
  && ok "none: result line" || fail "none: result line: $out"
grep -qiE 'posted comment|updated existing comment' <<<"$out" \
  && fail "none: still claims a comment was posted: $out" || ok "none: no success claim"

# --- 8. post_fallback_comment alone -------------------------------------------
: > "$CALLS"
GH_FALLBACK=fail post_fallback_comment acme/proj 1 "## MRA Code Review Summary" '{"comments":[]}' > "$TMP/out" 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok "fallback: a refused POST returns non-zero" || fail "fallback: refused POST returned 0"
grep -q 'posted comment' "$TMP/out" && fail "fallback: logs success after refusal" || ok "fallback: no success log after refusal"
GH_EXISTING=55 GH_FALLBACK=fail post_fallback_comment acme/proj 1 "x" '{"comments":[]}' > "$TMP/out" 2>&1
rc=$?
[[ $rc -ne 0 ]] && ok "fallback: a refused PATCH returns non-zero" || fail "fallback: refused PATCH returned 0"
grep -q '^patch PATCH' "$CALLS" && ok "fallback: an existing MRA comment is updated" || fail "fallback: calls $(cat "$CALLS")"
GH_FALLBACK=ok post_fallback_comment acme/proj 1 "x" '{"comments":[]}' > "$TMP/out" 2>&1
rc=$?
[[ $rc -eq 0 ]] && ok "fallback: an accepted POST returns 0" || fail "fallback: accepted POST rc=$rc"

# --- 9. refusing before any POST is also "nothing posted" ---------------------
: > "$CALLS"; rc=0
MRA_REVIEW_EXPECTED_HEAD_SHA=0000000000000000000000000000000000000000 \
  post_inline_review "$R" 1 "$REVIEW" > "$TMP/out" 2>/dev/null || rc=$?
[[ $rc -ne 0 ]] && ok "head mismatch: returns non-zero" || fail "head mismatch: returned 0"
grep -qx 'review post: mode=none inline=0/3' "$TMP/out" \
  && ok "head mismatch: result line reports nothing posted" || fail "head mismatch: result line: $(cat "$TMP/out")"
[[ ! -s "$CALLS" ]] && ok "head mismatch: no POST" || fail "head mismatch: posted: $(cat "$CALLS")"

# --- 10. end to end: review_project fails when nothing reached the PR ---------
# lib/review.sh posts with `post_inline_review ... || return 1`, so `mra review
# --pr` now exits non-zero when every layer was refused.
export MRA_CONFIG="$TMP/config.json" MRA_REVIEW_PR_CONTEXT=0
echo '{"configVersion":2,"review":{"providerMode":"claude","primaryProvider":"claude"}}' > "$MRA_CONFIG"
WS="$TMP/ws"; mkdir -p "$WS/.collab"
echo '{"projects":{"proj":{"type":"node","deps":{},"consumedBy":[],"confidence":{}}},"gitOrg":"acme","workspace":"'"$WS"'","version":1,"lastScan":"now"}' > "$WS/.collab/dep-graph.json"
git clone -q "$R" "$WS/proj"
git -C "$WS/proj" remote set-url origin git@github.com:acme/proj.git
git -C "$WS/proj" config user.email t@t.t; git -C "$WS/proj" config user.name t
git -C "$WS/proj" checkout -q -b feat
printf 'one\ntwo\n' > "$WS/proj/a.txt"; git -C "$WS/proj" add a.txt; git -C "$WS/proj" commit -q -m feat
HEAD_SHA=$(git -C "$WS/proj" rev-parse HEAD); export HEAD_SHA
git -C "$WS/proj" update-ref refs/remotes/origin/main "$(git -C "$WS/proj" rev-parse main)"
# The libraries in bin/mra.sh's load order, so review_project runs as shipped.
eval "$(sed -n '/^MRA_LIBS=(/,/^)/p' "$SCRIPT_DIR/bin/mra.sh")"
for lib in "${MRA_LIBS[@]}"; do
  [[ "$lib" == colors ]] && continue   # sourced above; its colours are readonly
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/lib/$lib.sh"
done
review_call_model() { printf '%s\n' "$REVIEW"; }

: > "$CALLS"; rc=0
GH_BATCH=fail GH_INDIV=fail GH_SUMMARY=fail GH_FALLBACK=fail \
  review_project "$WS" proj --pr 1 --base main > "$TMP/out" 2>/dev/null || rc=$?
[[ $rc -ne 0 ]] && ok "review_project: non-zero when nothing was posted" || fail "review_project: exited 0 with nothing posted"
grep -q '^review post: mode=none' "$TMP/out" && ok "review_project: result line reaches stdout" \
  || fail "review_project: no result line: $(tail -5 "$TMP/out")"

: > "$CALLS"; rc=0
GH_BATCH=ok review_project "$WS" proj --pr 1 --base main > "$TMP/out" 2>/dev/null || rc=$?
[[ $rc -eq 0 ]] && ok "review_project: 0 when the review was posted" || fail "review_project: rc=$rc on a posted review: $(tail -5 "$TMP/out")"
grep -q '^review post: mode=batch' "$TMP/out" && ok "review_project: batch result line" \
  || fail "review_project: no batch result line: $(tail -5 "$TMP/out")"

echo "=== review-post: $pass passed, $errors failed ==="
[[ $errors -eq 0 ]]
