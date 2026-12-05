#!/usr/bin/env bash
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$SCRIPT_DIR/scripts/review-feedback.sh"
FIXTURE_DIR="$SCRIPT_DIR/tests/fixtures/review-feedback"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/home"
cat > "$TMP/bin/gh" <<'SHIM'
#!/usr/bin/env bash
if [[ "${1:-}" == "auth" && "${2:-}" == "status" ]]; then
  [[ "${MRA_TEST_GH_UNAUTHENTICATED:-0}" != "1" ]] || exit 1
  exit 0
fi
serve_pull_fixture() {
  [[ -f "$1" ]] || { echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
  cat "$1"
}
if [[ "${1:-}" == "api" ]]; then
  printf '%s\n' "$*" >> "$MRA_TEST_GH_CALLS"
  endpoint="${*: -1}"
  case "$endpoint" in
    repos/*/pulls/comments\?*)
      [[ "$*" == *"--paginate"* ]] || exit 2
      case "${MRA_TEST_GH_MODE:-sample}" in
        sample)
          first_page="$(cat "$MRA_TEST_FIXTURES/page-1.json")"
          second_page="$(cat "$MRA_TEST_FIXTURES/page-2.json")"
          printf '%s%s' "$first_page" "$second_page"
          ;;
        unanswered)
          cat "$MRA_TEST_FIXTURES/unanswered.json"
          ;;
        *) exit 2 ;;
      esac
      ;;
    repos/*/pulls/*/commits\?*)
      [[ "$*" == *"--paginate"* ]] || exit 2
      number="${endpoint#*/pulls/}"
      serve_pull_fixture "$MRA_TEST_FIXTURES/pulls/${number%%/*}-commits.json"
      ;;
    repos/*/pulls/*)
      serve_pull_fixture "$MRA_TEST_FIXTURES/pulls/${endpoint##*/}.json"
      ;;
    *) exit 2 ;;
  esac
  exit 0
fi
exit 2
SHIM
cat > "$TMP/bin/claude" <<'SHIM'
#!/usr/bin/env bash
[[ "${1:-}" == "-p" ]] || exit 2
(IFS='|'; printf '%s\n' "$*") >> "$MRA_TEST_CLASSIFIER_ARGS"
printf 'GH_TOKEN=%s GITHUB_TOKEN=%s PWD=%s\n' "${GH_TOKEN:-}" "${GITHUB_TOKEN:-}" "$PWD" >> "$MRA_TEST_CLASSIFIER_ENV"
cat > "$MRA_TEST_CLASSIFIER_STDIN"
printf 'called\n' >> "$MRA_TEST_CLASSIFIER_INVOCATIONS"
printf 'classifier diagnostic from stub\n' >&2
cat "${MRA_TEST_CLASSIFIER_RESPONSE:-$MRA_TEST_FIXTURES/classifications.json}"
SHIM
chmod +x "$TMP/bin/gh" "$TMP/bin/claude"

export PATH="$TMP/bin:$PATH"
export HOME="$TMP/home"
export MRA_TEST_FIXTURES="$FIXTURE_DIR"
export MRA_TEST_GH_CALLS="$TMP/gh-calls.log"
export MRA_TEST_CLASSIFIER_ARGS="$TMP/classifier-args.log"
export MRA_TEST_CLASSIFIER_ENV="$TMP/classifier-env.log"
export MRA_TEST_CLASSIFIER_STDIN="$TMP/classifier-stdin.txt"
export MRA_TEST_CLASSIFIER_INVOCATIONS="$TMP/classifier-invocations.log"
unset MRA_REVIEW_FEEDBACK_DIR MRA_TEST_GH_MODE MRA_TEST_GH_UNAUTHENTICATED MRA_TEST_CLASSIFIER_RESPONSE

errors=0
pass=0
ok() { echo "PASS: $1"; pass=$((pass + 1)); }
fail() { echo "FAIL: $1"; errors=$((errors + 1)); }
eq() {
  if [[ "$2" == "$3" ]]; then
    ok "$1"
  else
    fail "$1 — expected [$2] got [$3]"
  fi
}

DEFAULT_OUT="$HOME/.mra/review-feedback/acme__legacy-api"
CALLER_DIR="$TMP/caller"
mkdir -p "$CALLER_DIR"
if output="$(cd "$CALLER_DIR" && GH_TOKEN=gh-secret GITHUB_TOKEN=github-secret \
  "$SCRIPT" --repo acme/legacy-api --bot-login review-bot --since 2026-09-01 2>&1)"; then
  ok "collector handles concatenated paginated arrays"
else
  fail "collector handles concatenated paginated arrays — $output"
fi
[[ -f "$DEFAULT_OUT/comments.jsonl" ]] && ok "default output is under the temporary HOME" \
  || fail "default output missing under the temporary HOME"
case "$DEFAULT_OUT" in
  "$SCRIPT_DIR"/*) fail "default output points inside the repository" ;;
  *) ok "default output does not point inside the repository" ;;
esac
eq "nine bot top-level comments are retained" "9" "$(jq -s 'length' "$DEFAULT_OUT/comments.jsonl")"
eq "paginated API query includes since and per_page" \
  "1" "$(grep -F -c 'api --paginate repos/acme/legacy-api/pulls/comments?since=2026-09-01&per_page=100' "$MRA_TEST_GH_CALLS")"
eq "classifier receives one batch for six answered comments" \
  "1" "$(wc -l < "$MRA_TEST_CLASSIFIER_INVOCATIONS" | tr -d ' ')"
eq "classifier runs with no user settings, tools, MCP servers, hooks, or positional prompt" \
  '-p|--setting-sources||--strict-mcp-config|--settings|{"disableAllHooks":true}|--tools|' \
  "$(tail -n 1 "$MRA_TEST_CLASSIFIER_ARGS")"
classifier_env="$(tail -n 1 "$MRA_TEST_CLASSIFIER_ENV")"
case "$classifier_env" in
  "GH_TOKEN= GITHUB_TOKEN= PWD="*) ok "classifier does not inherit a GitHub token" ;;
  *) fail "classifier does not inherit a GitHub token — $classifier_env" ;;
esac
if [[ "$classifier_env" != *"PWD=$CALLER_DIR" ]]; then
  ok "classifier does not run in the caller's directory, so it loads none of that project's memory"
else
  fail "classifier ran in the caller's directory — $classifier_env"
fi
if jq -e '.read_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$")' "$DEFAULT_OUT/summary.json" >/dev/null; then
  ok "the summary records when replies and PR states were read"
else
  fail "the summary records when replies and PR states were read — $(jq -c '.read_at' "$DEFAULT_OUT/summary.json")"
fi
if grep -Fq 'BEGIN_UNTRUSTED_REVIEW_DATA' "$MRA_TEST_CLASSIFIER_STDIN" \
  && grep -Fq 'END_UNTRUSTED_REVIEW_DATA' "$MRA_TEST_CLASSIFIER_STDIN"; then
  ok "classifier prompt delimits untrusted review data"
else
  fail "classifier prompt delimits untrusted review data"
fi
if grep -Fq 'BEGIN_UNTRUSTED_REVIEW_DATA' "$MRA_TEST_CLASSIFIER_STDIN" \
  && ! grep -Fq 'BEGIN_UNTRUSTED_REVIEW_DATA' "$MRA_TEST_CLASSIFIER_ARGS"; then
  ok "classifier receives the delimited prompt on stdin"
else
  fail "classifier receives the delimited prompt on stdin"
fi
eq "reply on another page is grouped under its bot comment" \
  "1" "$(jq -s '[.[] | select(.comment_id == 101)][0].human_replies | length' "$DEFAULT_OUT/comments.jsonl")"
eq "bot's own reply is ignored" \
  "0" "$(jq -s '[.[] | select(.comment_id == 104)][0].human_replies | length' "$DEFAULT_OUT/comments.jsonl")"
eq "user.type Bot reply is ignored" \
  "0" "$(jq -s '[.[] | select(.comment_id == 108)][0].human_replies | length' "$DEFAULT_OUT/comments.jsonl")"
eq "top-level human comment is excluded" \
  "0" "$(jq -s '[.[] | select(.comment_id == 299)] | length' "$DEFAULT_OUT/comments.jsonl")"
eq "severity tag is parsed" \
  "CRITICAL" "$(jq -s -r '[.[] | select(.comment_id == 101)][0].severity' "$DEFAULT_OUT/comments.jsonl")"
eq "severity without a leading tag is unknown" \
  "unknown" "$(jq -s -r '[.[] | select(.comment_id == 107)][0].severity' "$DEFAULT_OUT/comments.jsonl")"
eq "classifier labels are mapped by comment id" \
  "rejected" "$(jq -s -r '[.[] | select(.comment_id == 102)][0].label' "$DEFAULT_OUT/comments.jsonl")"
eq "classifier maps accepted label by id" \
  "accepted" "$(jq -s -r '[.[] | select(.comment_id == 107)][0].label' "$DEFAULT_OUT/comments.jsonl")"
eq "classifier maps disputed-scope label by id" \
  "disputed-scope" "$(jq -s -r '[.[] | select(.comment_id == 105)][0].label' "$DEFAULT_OUT/comments.jsonl")"
eq "accepted count" "3" "$(jq -r '.labels.accepted' "$DEFAULT_OUT/summary.json")"
eq "rejected count" "1" "$(jq -r '.labels.rejected' "$DEFAULT_OUT/summary.json")"
eq "unanswered count" "3" "$(jq -r '.labels.unanswered' "$DEFAULT_OUT/summary.json")"
eq "precision is 0.75" "0.75" "$(jq -r '.precision.value' "$DEFAULT_OUT/summary.json")"
eq "precision denominator is accepted plus rejected" "4" "$(jq -r '.precision.denominator' "$DEFAULT_OUT/summary.json")"
eq "severity precision is included" "0" "$(jq -r '.by_severity.HIGH.precision.value' "$DEFAULT_OUT/summary.json")"
eq "rejected and disputed comments are listed" "2" "$(jq '.rejected_comments | length' "$DEFAULT_OUT/summary.json")"
if grep -Fq 'Overall precision: 0.75 (3/4)' "$DEFAULT_OUT/summary.md"; then
  ok "summary markdown shows precision with denominator"
else
  fail "summary markdown shows precision with denominator"
fi
if grep -Fq 'PR #42' "$DEFAULT_OUT/summary.md" && grep -Fq 'PR #45' "$DEFAULT_OUT/summary.md"; then
  ok "summary markdown lists rejected and disputed comments"
else
  fail "summary markdown lists rejected and disputed comments"
fi
if grep -Fq 'classified: 6, classifier-failed: 0' <<<"$output"; then
  ok "successful classifier totals are reported"
else
  fail "successful classifier totals are reported"
fi

code_change_of() {
  jq -s -r --argjson id "$1" \
    '[.[] | select(.comment_id == $id)][0] | "\(.code_changed) \(.code_changed_reason)"' \
    "$DEFAULT_OUT/comments.jsonl"
}
eq "a line still in place on a closed PR is unchanged" \
  "false line-unchanged" "$(code_change_of 101)"
eq "an outdated line whose next commit follows the comment is changed" \
  "true line-outdated" "$(code_change_of 102)"
eq "a line changed by a commit made before the comment is unknown" \
  "null changed-before-comment" "$(code_change_of 103)"
eq "an unchanged line on an open PR is unknown" \
  "null pr-open" "$(code_change_of 104)"
eq "an outdated comment whose commit left the PR history is unknown" \
  "null outdating-push-unknown" "$(code_change_of 105)"
eq "a file-level comment is unknown" \
  "null file-level-comment" "$(code_change_of 106)"
eq "an outdated line on a closed unmerged PR is changed" \
  "true line-outdated" "$(code_change_of 107)"
eq "a PR that cannot be read leaves its comments unknown" \
  "null pr-unavailable" "$(code_change_of 108)"
eq "an outdated line on an open PR is unknown" \
  "null pr-open" "$(code_change_of 109)"
eq "an outdated comment keeps its original line in the line field" \
  "29" "$(jq -s -r '[.[] | select(.comment_id == 102)][0].line' "$DEFAULT_OUT/comments.jsonl")"
if grep -Fq 'Warning: could not read pull request #48' <<<"$output"; then
  ok "an unreadable PR is reported"
else
  fail "an unreadable PR is reported — $output"
fi
eq "code_changed totals" "9 2 1 6" \
  "$(jq -r '.code_changed | "\(.comments) \(.changed) \(.unchanged) \(.unknown)"' "$DEFAULT_OUT/summary.json")"
eq "code_changed rate is changed over changed plus unchanged" \
  "true" "$(jq '.code_changed.rate == (2 / 3)' "$DEFAULT_OUT/summary.json")"
eq "code_changed counts each unknown reason" \
  '{"changed-before-comment":1,"file-level-comment":1,"outdating-push-unknown":1,"pr-open":2,"pr-unavailable":1}' \
  "$(jq -c -S '.code_changed.unknown_reasons' "$DEFAULT_OUT/summary.json")"
eq "code_changed by severity" "1 1 0 0 1" \
  "$(jq -r '.code_changed.by_severity.HIGH | "\(.comments) \(.changed) \(.unchanged) \(.unknown) \(.rate)"' "$DEFAULT_OUT/summary.json")"
eq "code_changed crosses rejected replies with code changes" "1 1 0 0 1" \
  "$(jq -r '.code_changed.by_label.rejected | "\(.comments) \(.changed) \(.unchanged) \(.unknown) \(.rate)"' "$DEFAULT_OUT/summary.json")"
eq "code_changed crosses accepted replies with code changes" "3 1 1 1 0.5" \
  "$(jq -r '.code_changed.by_label.accepted | "\(.comments) \(.changed) \(.unchanged) \(.unknown) \(.rate)"' "$DEFAULT_OUT/summary.json")"
eq "code_changed rate is null with nothing decided" "3 null" \
  "$(jq -r '.code_changed.by_label.unanswered | "\(.unknown) \(.rate)"' "$DEFAULT_OUT/summary.json")"
if grep -Fq 'Change rate: 0.6666666666666666 (2/3)' "$DEFAULT_OUT/summary.md" \
  && grep -Fq '| rejected | 1 | 1 | 0 | 0 | 1 |' "$DEFAULT_OUT/summary.md" \
  && grep -Fq '| HIGH | 1 | 1 | 0 | 0 | 1 |' "$DEFAULT_OUT/summary.md" \
  && grep -Fq '| pr-unavailable | 1 |' "$DEFAULT_OUT/summary.md"; then
  ok "summary markdown shows code_changed tables"
else
  fail "summary markdown shows code_changed tables"
fi

FENCED_OUT="$TMP/fenced"
MRA_TEST_CLASSIFIER_RESPONSE="$FIXTURE_DIR/fenced-response.txt" \
  "$SCRIPT" --repo acme/legacy-api --bot-login review-bot --out "$FENCED_OUT" >/dev/null 2>&1
eq "fenced classifier reply is parsed" \
  "accepted" "$(jq -s -r '[.[] | select(.comment_id == 101)][0].label' "$FENCED_OUT/comments.jsonl")"
eq "fenced classifier reply has no failures" \
  "0" "$(jq -r '.classifier_failed' "$FENCED_OUT/summary.json")"

PROSE_OUT="$TMP/prose"
MRA_TEST_CLASSIFIER_RESPONSE="$FIXTURE_DIR/prose-response.txt" \
  "$SCRIPT" --repo acme/legacy-api --bot-login review-bot --out "$PROSE_OUT" >/dev/null 2>&1
eq "prose around classifier array is stripped" \
  "rejected" "$(jq -s -r '[.[] | select(.comment_id == 102)][0].label' "$PROSE_OUT/comments.jsonl")"
eq "prose-wrapped classifier reply has no failures" \
  "0" "$(jq -r '.classifier_failed' "$PROSE_OUT/summary.json")"

cp "$DEFAULT_OUT/comments.jsonl" "$TMP/comments.before"
cp "$DEFAULT_OUT/summary.json" "$TMP/summary.before"
"$SCRIPT" --repo acme/legacy-api --bot-login review-bot --since 2026-09-01 >/dev/null 2>&1
# read_at is when this run read GitHub, so it is the one field allowed to differ.
if cmp -s "$TMP/comments.before" "$DEFAULT_OUT/comments.jsonl" \
  && cmp -s <(jq -S 'del(.read_at)' "$TMP/summary.before") <(jq -S 'del(.read_at)' "$DEFAULT_OUT/summary.json"); then
  ok "rerunning overwrites outputs deterministically"
else
  fail "rerunning overwrites outputs deterministically"
fi

# The classifier runs from a temporary directory, so a classifier named by a
# relative path must be resolved against the caller's directory first.
RELATIVE_OUT="$TMP/relative-classifier"
mkdir -p "$TMP/relative-caller/tools"
cp "$TMP/bin/claude" "$TMP/relative-caller/tools/claude"
(cd "$TMP/relative-caller" && MRA_CLAUDE_BIN=tools/claude \
  "$SCRIPT" --repo acme/legacy-api --bot-login review-bot --out "$RELATIVE_OUT" >/dev/null 2>&1)
eq "a classifier given by a relative path still classifies every reply" \
  "0" "$(jq -r '.classifier_failed' "$RELATIVE_OUT/summary.json")"

NO_CLASSIFY_OUT="$TMP/no-classify"
: > "$MRA_TEST_CLASSIFIER_INVOCATIONS"
if output="$("$SCRIPT" --repo acme/legacy-api --bot-login review-bot --out "$NO_CLASSIFY_OUT" --no-classify 2>&1)"; then
  ok "--no-classify completes"
else
  fail "--no-classify completes — $output"
fi
[[ ! -s "$MRA_TEST_CLASSIFIER_INVOCATIONS" ]] && ok "--no-classify skips classifier" \
  || fail "--no-classify skips classifier"
eq "--no-classify labels answered comments other" \
  "other" "$(jq -s -r '[.[] | select(.comment_id == 101)][0].label' "$NO_CLASSIFY_OUT/comments.jsonl")"

MALFORMED_OUT="$TMP/malformed"
if output="$(MRA_TEST_CLASSIFIER_RESPONSE="$FIXTURE_DIR/malformed-response.txt" \
  "$SCRIPT" --repo acme/legacy-api --bot-login review-bot --out "$MALFORMED_OUT" 2>&1)"; then
  ok "malformed classifier output does not abort the run"
else
  fail "malformed classifier output does not abort the run — $output"
fi
eq "malformed classifier output falls back without aborting" \
  "9" "$(jq -s 'length' "$MALFORMED_OUT/comments.jsonl")"
eq "malformed classifier output marks answered items failed" \
  "classifier-failed" "$(jq -s -r '[.[] | select(.comment_id == 101)][0].label_reason' "$MALFORMED_OUT/comments.jsonl")"
eq "malformed classifier output keeps unanswered labels" \
  "unanswered" "$(jq -s -r '[.[] | select(.comment_id == 108)][0].label' "$MALFORMED_OUT/comments.jsonl")"
if cmp -s "$FIXTURE_DIR/malformed-response.txt" \
  "$MALFORMED_OUT/classifier-failures/batch-1.out.txt"; then
  ok "failed classifier stdout is saved"
else
  fail "failed classifier stdout is saved"
fi
if grep -Fq 'classifier diagnostic from stub' \
  "$MALFORMED_OUT/classifier-failures/batch-1.err.txt"; then
  ok "failed classifier stderr is saved"
else
  fail "failed classifier stderr is saved"
fi
eq "classifier failure count is recorded" \
  "6" "$(jq -r '.classifier_failed' "$MALFORMED_OUT/summary.json")"
if grep -Fq 'Classifier failed: 6' "$MALFORMED_OUT/summary.md" \
  && grep -Fq 'classified: 0, classifier-failed: 6' <<<"$output" \
  && grep -Fq 'Warning: classifier batch 1' <<<"$output"; then
  ok "classifier failures are prominent and reported"
else
  fail "classifier failures are prominent and reported"
fi

UNANSWERED_OUT="$TMP/unanswered"
: > "$MRA_TEST_CLASSIFIER_INVOCATIONS"
if output="$(MRA_TEST_GH_MODE=unanswered "$SCRIPT" --repo acme/legacy-api --bot-login review-bot --out "$UNANSWERED_OUT" 2>&1)"; then
  ok "all-unanswered run completes"
else
  fail "all-unanswered run completes — $output"
fi
[[ ! -s "$MRA_TEST_CLASSIFIER_INVOCATIONS" ]] && ok "all-unanswered run makes no model call" \
  || fail "all-unanswered run makes no model call"
eq "all-unanswered comments get unanswered label" \
  "unanswered" "$(jq -s -r '.[0].label' "$UNANSWERED_OUT/comments.jsonl")"

UNTIL_OUT="$TMP/until"
: > "$MRA_TEST_GH_CALLS"
if output="$("$SCRIPT" --repo acme/legacy-api --bot-login review-bot --until 2026-09-08 --out "$UNTIL_OUT" --no-classify 2>&1)"; then
  ok "--until completes"
else
  fail "--until completes — $output"
fi
eq "--until keeps only bot comments created before the date" \
  "101 102 103 104 105" "$(jq -s -r 'map(.comment_id) | sort | map(tostring) | join(" ")' "$UNTIL_OUT/comments.jsonl")"
eq "--until keeps replies posted after the date" \
  "1" "$(jq -s '[.[] | select(.comment_id == 105)][0].human_replies | length' "$UNTIL_OUT/comments.jsonl")"
eq "--until totals cover only the kept comments" \
  "5" "$(jq -r '.total_comments' "$UNTIL_OUT/summary.json")"
eq "--until is not sent to the comments API" \
  "0" "$(grep -c 'until' "$MRA_TEST_GH_CALLS")"
eq "a summary without --since records an open start" \
  '{"since":null,"until":"2026-09-08"}' "$(jq -c '.window' "$UNTIL_OUT/summary.json")"

# GitHub filters this endpoint's since by updated_at, so an older comment edited later still comes back.
WINDOW_OUT="$TMP/window"
"$SCRIPT" --repo acme/legacy-api --bot-login review-bot --since 2026-09-05 --until 2026-09-08 \
  --out "$WINDOW_OUT" --no-classify >/dev/null 2>&1
eq "--since keeps only bot comments created on or after the date" \
  "103 104 105" "$(jq -s -r 'map(.comment_id) | sort | map(tostring) | join(" ")' "$WINDOW_OUT/comments.jsonl")"
eq "the summary records the window it covers" \
  '{"since":"2026-09-05","until":"2026-09-08"}' "$(jq -c '.window' "$WINDOW_OUT/summary.json")"

MODEL_OUT="$TMP/model"
: > "$MRA_TEST_CLASSIFIER_ARGS"
"$SCRIPT" --repo acme/legacy-api --bot-login review-bot --model test-model --out "$MODEL_OUT" >/dev/null 2>&1
eq "--model reaches the classifier" \
  '-p|--setting-sources||--strict-mcp-config|--settings|{"disableAllHooks":true}|--model|test-model|--tools|' \
  "$(tail -n 1 "$MRA_TEST_CLASSIFIER_ARGS")"
eq "the summary records the classifier model" "test-model" "$(jq -r '.classifier_model' "$MODEL_OUT/summary.json")"
eq "without --model the summary says the CLI default was used" "null" "$(jq -r '.classifier_model' "$DEFAULT_OUT/summary.json")"
if output="$("$SCRIPT" --repo acme/legacy-api --bot-login review-bot --until 2026/09/08 2>&1)"; then
  fail "malformed --until is rejected"
else
  case "$output" in *"--until must use YYYY-MM-DD"*) ok "malformed --until is rejected clearly" ;; *) fail "malformed --until is rejected clearly — $output" ;; esac
fi

if output="$("$SCRIPT" --repo acme/legacy-api 2>&1)"; then
  fail "missing bot login is rejected"
else
  case "$output" in *"--bot-login is required"*) ok "missing bot login is rejected clearly" ;; *) fail "missing bot login is rejected clearly — $output" ;; esac
fi
if output="$(MRA_TEST_GH_UNAUTHENTICATED=1 "$SCRIPT" --repo acme/legacy-api --bot-login review-bot 2>&1)"; then
  fail "unauthenticated gh is rejected"
else
  case "$output" in *"gh is not authenticated"*) ok "unauthenticated gh is rejected clearly" ;; *) fail "unauthenticated gh is rejected clearly — $output" ;; esac
fi

echo "---"
echo "Passed: $pass"
echo "Failed: $errors"
exit "$((errors > 0 ? 1 : 0))"
