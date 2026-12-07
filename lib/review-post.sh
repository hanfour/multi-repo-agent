#!/usr/bin/env bash
# Review result rendering + GitHub posting: emit verdict, notify, post inline / fallback review.

# The fallback comment is the one whose body starts with the summary heading
# post_fallback_comment writes; matching the phrase anywhere would also take
# a follow-up comment whose findings quote it, and overwrite it.
MRA_REVIEW_FALLBACK_SELECT='.[] | select((.body // "") | startswith("## MRA Code Review Summary")) | .id'
# Ends every review and comment body posted here, so `mra why` never quotes
# one as a person's reason. Inline findings carry <!-- mra:finding --> instead.
MRA_REVIEW_MARKER='<!-- mra:review -->'

_review_validate_expected_head() {
  local expected="$1" local_head="$2" remote_head="$3"
  [[ -n "$expected" && "$local_head" == "$expected" && "$remote_head" == "$expected" ]]
}

# Render review JSON to terminal or post to GitHub PR — shared by debate & persona paths.
# Returns 0 on success, 1 on empty/invalid response.
_render_review_json() {
  local review_json="$1" output_mode="$2" project_dir="$3" pr_number="$4" source_label="${5:-review}"

  if [[ -z "$review_json" ]]; then
    log_error "${source_label} review returned empty response" "review"
    return 1
  fi

  review_json=$(extract_json "$review_json")
  review_json=$(_review_redact_secrets_json "$review_json")

  if [[ "$output_mode" == "terminal" ]]; then
    if echo "$review_json" | jq . &>/dev/null; then
      local status summary
      status=$(echo "$review_json" | jq -r '.status')
      summary=$(echo "$review_json" | jq -r '.summary')
      echo ""
      echo "Status: $status"
      echo "Summary: $summary"
      echo ""
      echo "$review_json" | jq -r '.comments[]? | "- [\(.severity)] \(.path):\(.line) — \(.body)"'
    else
      echo "$review_json"
    fi
  else
    if ! echo "$review_json" | jq . &>/dev/null; then
      # One cheap self-repair pass: the synthesis model occasionally emits a
      # body string with an unescaped inner double-quote (or stray markdown),
      # producing JSON jq can't parse — non-deterministic, so a substantive
      # review is lost. Ask a fast model to re-emit corrected JSON before
      # giving up.
      local repaired
      repaired=$(review_from_model "$(_repair_review_json "$review_json" "$project_dir")")
      if [[ -n "$repaired" ]] && echo "$repaired" | jq . &>/dev/null; then
        log_info "review JSON was malformed; self-repair succeeded" "review"
        review_json=$(review_reconcile "$repaired")
      else
        log_error "${source_label} did not produce valid JSON. Raw output:" "review"
        echo "$review_json"
        return 1
      fi
    fi
    if [[ "${MRA_REVIEW_POST_MODE:-github}" != "none" ]]; then
      post_inline_review "$project_dir" "$pr_number" "$review_json"
    fi
  fi
}

# Verdict transport for `mra dev`: write the canonical review JSON to
# $MRA_REVIEW_RESULT_FILE (if set), via extract -> repair -> validate. Anything
# unparseable-after-repair becomes the incomplete verdict — NEVER coerced to
# APPROVED. Human/log output on stdout is left untouched (separate channel).
_review_emit_verdict() {
  local review_json="$1" project_dir="$2"
  [[ -z "${MRA_REVIEW_RESULT_FILE:-}" ]] && return 0
  local j
  j=$(extract_json "$review_json")
  j=$(_review_redact_secrets_json "$j")
  if ! printf '%s' "$j" | jq . >/dev/null 2>&1; then
    # Repaired output is the model's again, and it never went through the
    # stages or review_reconcile.
    j=$(review_reconcile "$(review_from_model "$(_repair_review_json "$j" "$project_dir")")")
  fi
  if _validate_review_json "$j"; then
    printf '%s' "$j" > "$MRA_REVIEW_RESULT_FILE"
  else
    review_incomplete_json invalid_output "the review output was not valid review JSON, even after repair. This is NOT an approval; re-run or review manually." > "$MRA_REVIEW_RESULT_FILE"
  fi
}

_review_status_for_notify() {
  local raw="${1:-}" j status
  j=$(extract_json "$raw")
  if printf '%s' "$j" | jq . >/dev/null 2>&1; then
    status=$(printf '%s' "$j" | jq -r '.status // ""' 2>/dev/null)
    if review_is_incomplete "$j"; then
      printf '%s' "REVIEW_INCOMPLETE"
    elif [[ -n "$status" ]]; then
      printf '%s' "$(_review_effective_status "$status" "$j")"
    else
      printf '%s' "COMPLETED"
    fi
  else
    printf '%s' "REVIEW_INCOMPLETE"
  fi
}

_review_notify_complete() {
  local workspace="$1" project="$2" result="${3:-COMPLETED}"
  declare -F notify_review_complete >/dev/null || return 0
  notify_review_complete "$workspace" "$project" "${result:-COMPLETED}" >/dev/null 2>&1 || true
}

# Count shown in the summary body's "Issues found" line. An incomplete review
# has no meaningful count, so show N/A — otherwise "Issues found: 0" next to a
# REVIEW_INCOMPLETE warning misreads as a clean "0 issues" green.
_review_issues_display() {
  local review_json="$1" comment_count="$2"
  if review_is_incomplete "$review_json"; then
    printf 'N/A (review did not complete)'
  else
    printf '%s' "$comment_count"
  fi
}

# Resolve PR base branch
resolve_pr_base() {
  local project_dir="$1" pr_number="$2"
  local remote_url
  remote_url=$(git -C "$project_dir" remote get-url origin 2>/dev/null)
  local repo_slug
  repo_slug=$(echo "$remote_url" | sed 's|\.git$||' | sed 's|.*[:/]\([^/]*/[^/]*\)$|\1|')

  if [[ -n "$repo_slug" ]]; then
    local base
    base=$(gh api "repos/$repo_slug/pulls/$pr_number" --jq '.base.ref' 2>/dev/null)
    if [[ -n "$base" ]]; then
      echo "$base"
      return
    fi
  fi
  echo "main"
}

# The one line that tells a caller what reached the PR, printed on stdout as the
# last thing post_inline_review does:
#   review post: mode=<batch|individual|comment|none> inline=<N>/<M>
# batch is one review carrying the inline comments; individual is a summary
# review with the comments posted one at a time after it; comment is a plain PR
# comment; none means nothing was posted. M counts the comments meant to go
# inline (every finding, if posting stopped before the diff-hunk filter ran)
# and N those GitHub accepted inline. In individual mode the refused ones are
# listed in one follow-up comment; in comment mode the plain comment carries
# them all. Returns non-zero only for none.
_review_post_result() {
  local mode="$1" posted="$2" total="$3"
  printf 'review post: mode=%s inline=%s/%s\n' "$mode" "$posted" "$total"
  [[ "$mode" != "none" ]]
}

# One markdown bullet per finding, for findings that live in a body instead of
# inline. Args: JSON array of review comments.
_review_findings_markdown() {
  printf '%s' "$1" | jq -r '.[] | "- **[\(.severity)]** `\(.path):\(.line)` — \(.body)"'
}

# The verdict lines a stdout reader (the gateway's legacy path) parses, printed
# once a review (not a plain comment) reached the PR. Batch and individual
# posting both print them through here, so the same review reads the same
# whichever way it was posted. An incomplete review carries the
# REVIEW_INCOMPLETE marker: its status alone (COMMENT) reads as a finished one.
_review_post_status_log() {
  local status="$1" comment_count="$2" review_json="$3" blocker_count
  if [[ "$(_review_status_for_notify "$review_json")" == "REVIEW_INCOMPLETE" ]]; then
    log_warn "posted review is REVIEW_INCOMPLETE — not a verdict" "review"
  fi
  blocker_count=$(printf '%s' "$review_json" | jq '[.comments[]? | select(.severity == "CRITICAL" or .severity == "HIGH")] | length')
  log_info "status: $status | comments: $comment_count | blockers: $blocker_count" "review"
}

# After the summary review is up: one plain PR comment listing the comments
# GitHub would not take inline. Args: repo_slug pr_number JSON-array.
# Deliberately without the "MRA Code Review" text post_fallback_comment looks
# for, so a later fallback never overwrites it.
_review_post_unplaced_comment() {
  local repo_slug="$1" pr_number="$2" unposted="$3" text
  text=$(printf '### MRA: findings that could not be posted inline\n\nThe review above lists these by location instead.\n\n%s\n\n%s\n' \
    "$(_review_findings_markdown "$unposted")" "$MRA_REVIEW_MARKER")
  _review_post_api "repos/$repo_slug/issues/$pr_number/comments" "$(jq -n --arg body "$text" '{body: $body}')" >/dev/null
}

# POST a JSON payload to a GitHub endpoint and print the created object's id;
# succeeds only when GitHub answered with one.
_review_post_api() {
  local endpoint="$1" payload="$2" payload_file response
  payload_file=$(mktemp)
  printf '%s' "$payload" > "$payload_file"
  response=$(gh api "$endpoint" --method POST --input "$payload_file" 2>&1)
  rm -f "$payload_file"
  printf '%s' "$response" | jq -er '.id' 2>/dev/null
}

# Post inline review to GitHub PR. Ends with the _review_post_result line.
post_inline_review() {
  local project_dir="$1" pr_number="$2" review_json="$3"
  local finding_count
  finding_count=$(printf '%s' "$review_json" | jq '(.comments // []) | length' 2>/dev/null) || true
  [[ "$finding_count" =~ ^[0-9]+$ ]] || finding_count=0

  # --- Resolve repo slug ---
  local remote_url
  remote_url=$(git -C "$project_dir" remote get-url origin 2>/dev/null)
  local repo_slug
  repo_slug=$(echo "$remote_url" | sed 's|\.git$||' | sed 's|.*[:/]\([^/]*/[^/]*\)$|\1|')

  if [[ -z "$repo_slug" ]]; then
    log_error "cannot determine repo from git remote" "review"
    _review_post_result none 0 "$finding_count"; return
  fi

  review_json=$(_review_redact_secrets_json "$review_json")

  # --- Parse review JSON ---
  local status summary comment_count
  status=$(echo "$review_json" | jq -r '.status // "CHANGES_REQUESTED"')
  summary=$(echo "$review_json" | jq -r '.summary // "Review completed"')
  comment_count=$(echo "$review_json" | jq '.comments | length')

  # --- Bind the review to the exact commit that was analyzed. ---
  local remote_head local_head expected_head commit_sha
  remote_head=$(gh api "repos/$repo_slug/pulls/$pr_number" --jq '.head.sha' 2>/dev/null)
  local_head=$(git -C "$project_dir" rev-parse HEAD 2>/dev/null)
  expected_head="${MRA_REVIEW_EXPECTED_HEAD_SHA:-$local_head}"
  if [[ -z "$remote_head" || -z "$local_head" || -z "$expected_head" ]]; then
    log_error "cannot get PR head SHA" "review"
    _review_post_result none 0 "$finding_count"; return
  fi
  if ! _review_validate_expected_head "$expected_head" "$local_head" "$remote_head"; then
    log_error "PR head changed during review (expected $expected_head, local $local_head, remote $remote_head); refusing to post" "review"
    _review_post_result none 0 "$finding_count"; return
  fi
  commit_sha="$expected_head"

  # --- Validate the review JSON shape (TM-007). Reject obviously
  # malformed Claude output before turning it into a GitHub review. ---
  if ! _validate_review_json "$review_json"; then
    log_error "review JSON did not pass schema validation; skipping post" "review"
    _review_post_result none 0 "$finding_count"; return
  fi

  # --- Map status to GitHub review event (TM-007). Model-produced
  # status is NEVER allowed to APPROVE a PR unless the operator opts
  # in with MRA_REVIEW_ALLOW_APPROVE=1. The same Claude session that
  # produced this JSON sees PR content (potentially attacker-controlled
  # via prompt injection), so treating its APPROVE verdict as binding
  # is unsafe by default. ---
  status=$(_review_effective_status "$status" "$review_json")
  local event
  event=$(_review_event_for_status "$status")

  # --- Build review body (summary) ---
  local api_note=""
  local has_api
  has_api=$(echo "$review_json" | jq -r '[.comments[]? | select(.severity == "CRITICAL")] | length')
  if [[ "$has_api" -gt 0 ]]; then
    api_note=$'\n\n> **Cross-project impact detected.** Consumer repos were analyzed for API compatibility.'
  fi

  local issues_display
  issues_display=$(_review_issues_display "$review_json" "$comment_count")
  local body="## MRA Code Review Summary

**Status:** \`${status}\`
**Issues found:** ${issues_display}${api_note}

${summary}"

  # --- Get valid diff lines from GitHub ---
  local diff_lines_file
  diff_lines_file=$(mktemp)
  # 分頁與 per_page 都要給。原本兩個都沒有，等於只拿前 30 個檔案的 hunk：
  # 超過那個範圍的 comment 會因為「不在合法行號表裡」被靜默過濾掉，PR 上就
  # 少了那些意見，而 review 本身回報成功。--paginate 搭配 --jq 時 gh 會對每一
  # 頁各套一次 filter 再串接，輸出仍是這裡要的逐行 JSON 物件。
  gh api --paginate "repos/$repo_slug/pulls/$pr_number/files?per_page=100" --jq '
    .[] | .filename as $f | .patch // "" |
    split("\n") | to_entries[] |
    select(.value | test("^@@")) |
    .value | capture("\\+(?<start>[0-9]+)(,(?<count>[0-9]+))?") |
    {file: $f, start: (.start | tonumber), end: ((.start | tonumber) + ((.count // "1") | tonumber) - 1)}
  ' 2>/dev/null > "$diff_lines_file"

  # Filter comments to only include valid diff lines
  local valid_review_json
  valid_review_json=$(echo "$review_json" | jq --slurpfile hunks <(cat "$diff_lines_file" | jq -s '.') '
    .comments = [.comments[] |
      . as $c |
      if ($hunks[0] | any(.file == $c.path and $c.line >= .start and $c.line <= .end))
      then . else empty end
    ]
  ')
  rm -f "$diff_lines_file"

  comment_count=$(echo "$valid_review_json" | jq '.comments | length')
  local original_count
  original_count=$(echo "$review_json" | jq '.comments | length')
  local filtered_out=$((original_count - comment_count))
  if [[ "$filtered_out" -gt 0 ]]; then
    log_info "filtered $filtered_out comments with lines outside diff hunks" "review"

    # Append filtered comments to the review body so they're not lost
    local filtered_comments
    filtered_comments=$(echo "$review_json" | jq --slurpfile hunks <(cat /dev/null | jq -n '[]') -r '
      [.comments[] | . as $c |
        "- **[\(.severity)]** `\(.path):\(.line)` — \(.body)"
      ] | join("\n")
    ' 2>/dev/null)

    # Get only the filtered-out ones
    filtered_comments=$(echo "$review_json" | jq --argjson valid "$(echo "$valid_review_json" | jq '[.comments[] | {path, line}]')" -r '
      [.comments[] |
        . as $c |
        if ($valid | any(.path == $c.path and .line == $c.line)) then empty
        else "- **[\(.severity)]** `\(.path):\(.line)` — \(.body)" end
      ] | join("\n\n")
    ' 2>/dev/null)

    if [[ -n "$filtered_comments" ]]; then
      body="${body}

---

### Additional Findings (outside diff range)

${filtered_comments}"
    fi
  fi

  # --- Build API payload ---
  # Each inline comment as the API takes it, in the same order as
  # valid_review_json.comments: index i names the same finding in both.
  local comments_payload
  comments_payload=$(echo "$valid_review_json" | jq -c '[.comments[] | {
    path: .path,
    line: (.line // 1),
    side: "RIGHT",
    body: (
      (if .severity == "CRITICAL" then "**[CRITICAL]** "
       elif .severity == "HIGH" then "**[HIGH]** "
       else "**[MEDIUM]** " end) + .body + "\n\n<!-- mra:finding -->"
    )
  }]')

  # Bodies go through files, not argv: a long review body must not hit the
  # per-argument size limit.
  local body_file payload
  body_file=$(mktemp)
  printf '%s\n\n%s\n' "$body" "$MRA_REVIEW_MARKER" > "$body_file"
  payload=$(printf '%s' "$comments_payload" | jq -c --arg commit_id "$commit_sha" \
    --rawfile body "$body_file" --arg event "$event" \
    '{commit_id: $commit_id, body: $body, event: $event}
     + (if length > 0 then {comments: .} else {} end)')

  log_progress "posting inline review to $repo_slug#$pr_number ($comment_count comments)..." "review"
  local review_id
  if review_id=$(_review_post_api "repos/$repo_slug/pulls/$pr_number/reviews" "$payload"); then
    rm -f "$body_file"
    log_success "review posted: $repo_slug#$pr_number (review #$review_id)" "review"
    _review_post_status_log "$status" "$comment_count" "$review_json"
    _review_post_result batch "$comment_count" "$comment_count"; return
  fi

  # Batch refused: post the summary review on its own, then the comments one
  # at a time. Summary first: if it is refused, no inline comment is on the PR
  # yet, so a caller that retries the whole review posts nothing twice.
  log_warn "batch inline review failed, posting the summary review on its own..." "review"
  local summary_payload
  summary_payload=$(jq -n --arg commit_id "$commit_sha" --rawfile body "$body_file" --arg event "$event" \
    '{commit_id: $commit_id, body: $body, event: $event}')
  rm -f "$body_file"
  if ! _review_post_api "repos/$repo_slug/pulls/$pr_number/reviews" "$summary_payload" >/dev/null; then
    log_warn "summary review also failed, falling back to PR comment" "review"
    if post_fallback_comment "$repo_slug" "$pr_number" "$body" "$valid_review_json"; then
      _review_post_result comment 0 "$comment_count"; return
    fi
    _review_post_result none 0 "$comment_count"; return
  fi

  local posted=0 unposted='[]' i
  for ((i = 0; i < comment_count; i++)); do
    if _review_post_api "repos/$repo_slug/pulls/$pr_number/comments" >/dev/null \
         "$(printf '%s' "$comments_payload" | jq -c --arg commit_id "$commit_sha" --argjson i "$i" '{commit_id: $commit_id} + .[$i]')"; then
      posted=$((posted + 1))
    else
      unposted=$(jq -c --argjson c "$(printf '%s' "$valid_review_json" | jq -c --argjson i "$i" '.comments[$i]')" \
        '. + [$c]' <<<"$unposted")
    fi
  done

  if [[ "$posted" -eq "$comment_count" ]]; then
    log_success "summary review posted; $posted/$comment_count inline comments posted" "review"
  elif _review_post_unplaced_comment "$repo_slug" "$pr_number" "$unposted"; then
    log_warn "summary review posted; $posted/$comment_count inline comments posted, the rest are listed in a follow-up comment" "review"
  else
    # The review stands, so this stays a success: failing here would make a
    # caller retry and post the summary and the accepted comments again.
    log_error "summary review posted; $posted/$comment_count inline comments posted, and the follow-up comment listing the rest was refused" "review"
  fi
  _review_post_status_log "$status" "$comment_count" "$review_json"
  _review_post_result individual "$posted" "$comment_count"
}

# Fallback: post as a regular PR comment when no review could be posted.
# review_json's comments are appended as text; pass only those not already on
# the PR. Returns non-zero when GitHub did not accept the comment.
post_fallback_comment() {
  local repo_slug="$1" pr_number="$2" body="$3" review_json="$4"

  local comments_text
  comments_text=$(_review_findings_markdown "$(printf '%s' "$review_json" | jq -c '.comments // []')")

  if [[ -n "$comments_text" ]]; then
    body="${body}

---

### Inline Comments

${comments_text}"
  fi

  body="${body}

---
<sub>Generated by <a href=\"https://github.com/hanfour/multi-repo-agent\">multi-repo-agent</a></sub>

${MRA_REVIEW_MARKER}"

  # Check for existing MRA comment
  local existing_id response
  existing_id=$(gh api "repos/$repo_slug/issues/$pr_number/comments" \
    --jq "$MRA_REVIEW_FALLBACK_SELECT" 2>/dev/null | head -1)

  if [[ -n "$existing_id" ]]; then
    if response=$(gh api "repos/$repo_slug/issues/comments/$existing_id" -X PATCH -f body="$body" 2>&1) \
       && printf '%s' "$response" | jq -e '.id' &>/dev/null; then
      log_success "updated existing comment on $repo_slug#$pr_number" "review"
      return 0
    fi
    log_error "could not update comment on $repo_slug#$pr_number: $(printf '%s' "$response" | head -c 300)" "review"
    return 1
  fi
  if response=$(gh api "repos/$repo_slug/issues/$pr_number/comments" -f body="$body" 2>&1) \
     && printf '%s' "$response" | jq -e '.id' &>/dev/null; then
    log_success "posted comment on $repo_slug#$pr_number" "review"
    return 0
  fi
  log_error "could not post comment on $repo_slug#$pr_number: $(printf '%s' "$response" | head -c 300)" "review"
  return 1
}
