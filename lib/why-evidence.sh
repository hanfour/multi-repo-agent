#!/usr/bin/env bash
# Per-PR evidence for `mra why`, kept at
#   ~/.mra/knowledge/<project>/prs/<n>/evidence.json   the snapshot
#   ~/.mra/knowledge/<project>/prs/<n>/raw/            each source as GitHub returned it
#
# A snapshot is read again from GitHub when it is missing, open, not complete,
# or older than the PR's updated_at. Writing is by content: a capture that
# reads the same texts rewrites no file, whatever its capturedAt says.

# shellcheck shell=bash

# What mra writes into what it posts: the review summary heading, the artifact
# line, the heading of the follow-up comment listing findings GitHub refused
# inline, and a finding's severity prefix, bold as lib/review-post.sh posts it
# inline and bare as older reviews wrote it. The review's own prior-finding
# check (lib/review-pr-threads.sh) is deliberately narrower; see #98.
_WHY_MRA_SUMMARY_RE='MRA artifact:|## MRA Code Review Summary|### MRA: findings that could not be posted inline'
_WHY_MRA_FINDING_RE='^\s*(\*\*\[(CRITICAL|HIGH|MEDIUM|LOW)\]\*\*|\[(CRITICAL|HIGH|MEDIUM|LOW)\])'

# Origin of one text, from its author and its body. A severity prefix is easy
# to type by hand, so it counts as mra only from the account mra posts as and
# is `unknown` from any other. Unmarked text is `human` only when it is known
# not to come from mra's account: from that account (shared with a person),
# with that account undetermined, or with no author, it is `unknown`. Machine
# origins never support a reason on their own. GitHub logins are
# case-insensitive, so both sides are compared in lower case.
_WHY_ORIGIN_JQ='
def why_origin($acct; $summary; $finding):
  (.body // .message // "") as $b | (.author // "" | ascii_downcase) as $l
  | ($acct | ascii_downcase) as $a
  | if ($b | test($summary)) then "mra"
    elif ($b | test($finding)) then (if $a != "" and $l == $a then "mra" else "unknown" end)
    elif (.authorType // "") == "Bot" or ($l | endswith("[bot]")) then "bot"
    elif $a == "" or $l == "" or $l == $a then "unknown"
    else "human" end;
'

# Issues and PRs a text refers to: full URLs, owner/repo#n, and #n in this repo.
_WHY_MENTIONS_JQ='
def refs($slug; $where):
  ([scan("https://github\\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/(?:issues|pull)/([0-9]+)")]
     | map({repo: .[0], number: (.[1] | tonumber)}))
  + ([scan("(?<![A-Za-z0-9_./-])([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)")]
     | map({repo: .[0], number: (.[1] | tonumber)}))
  + ([scan("(?<![A-Za-z0-9_/#&.-])#([0-9]+)")]
     | map({repo: $slug, number: (.[0] | tonumber)}))
  | map(. + {foundIn: $where});
'

_WHY_EVIDENCE_JQ='
def srcstat($r): {status: $r.status, capturedAt: $now, pagesRead: $r.pagesRead}
  + (if $r.missing then {missing: $r.missing} else {} end)
  + (if $r.error then {error: $r.error} else {} end);
"https://github.com/\($slug)" as $base
| "\($base)/pull/\($n)" as $purl
| $P[0] as $Pr | ($Pr.value // null) as $pr
| {
  schema: 2, repo: $slug, number: $n, capturedAt: $now,
  pr: (if $pr then {
        title: $pr.title, body: ($pr.body // ""), author: $pr.user.login, authorType: $pr.user.type,
        state: (if $pr.merged_at then "merged" else $pr.state end), draft: $pr.draft,
        createdAt: $pr.created_at, updatedAt: $pr.updated_at, mergedAt: $pr.merged_at,
        baseRef: $pr.base.ref, baseSha: $pr.base.sha, headSha: $pr.head.sha,
        mergeCommitSha: $pr.merge_commit_sha, commitCount: $pr.commits,
        labels: [$pr.labels[]?.name], url: $purl} else null end),
  commits: [$C[0].items[] | {
        sha, message: (.commit.message // ""), author: (.author.login // null),
        authorName: (.commit.author.name // null),
        authorType: (.author.type // null), authoredAt: .commit.author.date,
        url: "\($base)/commit/\(.sha)"}],
  discussion: (
      [$IC[0].items[] | {kind: "issue-comment", id, author: .user.login, authorType: .user.type,
        body: (.body // ""), createdAt: .created_at, updatedAt: .updated_at,
        url: "\($purl)#issuecomment-\(.id)"}]
    + [$RV[0].items[] | {kind: "review", id, author: .user.login, authorType: .user.type,
        state, body: (.body // ""), createdAt: .submitted_at, updatedAt: .submitted_at,
        commitId: .commit_id, url: "\($purl)#pullrequestreview-\(.id)"}]
    + [$RC[0].items[] | {kind: "review-comment", id, author: .user.login, authorType: .user.type,
        body: (.body // ""), createdAt: .created_at, updatedAt: .updated_at,
        path, line, originalLine: .original_line, side, commitId: .commit_id,
        originalCommitId: .original_commit_id, diffHunk: .diff_hunk,
        inReplyToId: .in_reply_to_id, url: "\($purl)#discussion_r\(.id)"}]),
  mentions: [$M[0][] | {repo, number, status: "mentioned-in-text", foundIn,
        url: "https://github.com/\(.repo)/issues/\(.number)",
        fetch: (if .res.status == "complete" then {
            status: "complete", capturedAt: $now, title: .res.value.title,
            body: (.res.value.body // ""), author: .res.value.user.login,
            authorType: .res.value.user.type, state: .res.value.state,
            isPullRequest: (.res.value.pull_request != null),
            createdAt: .res.value.created_at, updatedAt: .res.value.updated_at}
          else {status: .res.status, error: .res.error, capturedAt: $now} end)}],
  mentionSearch: "PR body and commit messages",
  sources: {
    pr: ({status: $Pr.status, capturedAt: $now, url: $purl}
         + (if $Pr.error then {error: $Pr.error} else {} end)),
    commits: srcstat($C[0]), issueComments: srcstat($IC[0]),
    reviews: srcstat($RV[0]), reviewComments: srcstat($RC[0])}
}
| if .pr and .sources.commits.status == "complete" and ((.commits | length) < (.pr.commitCount // 0))
  then .sources.commits += {status: "partial",
         missing: "GitHub listed \(.commits | length) of \(.pr.commitCount) commits"}
  else . end
| .complete = (([.sources[].status] | all(. == "complete"))
               and ([.mentions[].fetch.status] | all(. == "complete")))
'

# _why_mentions <slug> <n> <pr-result-file> <commits-result-file>: the issues
# the PR body and its commit messages mention, one JSON per line, deduplicated.
_why_mentions() {
  local slug="$1" n="$2"
  jq -cn --arg slug "$slug" --argjson n "$n" \
    --slurpfile P "$3" --slurpfile C "$4" "$_WHY_MENTIONS_JQ"'
    (($P[0].value.body // "") | refs($slug; "pr-body"))
    + [$C[0].items[] | (.commit.message // "") as $m | .sha as $s
       | ($m | refs($slug; "commit \($s[0:12])"))[]]
    | map(select(((.repo | ascii_downcase) == ($slug | ascii_downcase) and .number == $n) | not))
    | group_by("\(.repo | ascii_downcase)#\(.number)")
    | map(.[0] + {foundIn: (map(.foundIn) | unique)})
    | .[]'
}

# Adds sha256 of the exact text to every object holding a body or a message.
_why_add_hashes() {
  local file="$1" p b
  jq -r 'paths(type == "object" and (has("body") or has("message"))) as $p
    | "\($p | tojson)\t\(getpath($p) | (.body // .message // "") | @base64)"' "$file" \
    | while IFS=$'\t' read -r p b; do
        printf '[%s,"%s"]\n' "$p" "$(printf '%s' "$b" | base64 -d | _why_sha256)"
      done > "$file.hashes"
  jq --slurpfile h "$file.hashes" 'reduce $h[] as $e (.; setpath($e[0] + ["sha256"]; $e[1]))' "$file"
  rm -f "$file.hashes"
}

_why_relabel() {
  jq --arg acct "$1" --arg summary "$_WHY_MRA_SUMMARY_RE" --arg finding "$_WHY_MRA_FINDING_RE" \
    "$_WHY_ORIGIN_JQ"'
    .mraAccount = (if $acct == "" then null else $acct end)
    | walk(if type == "object" and has("author") and (has("body") or has("message"))
           then .origin = why_origin($acct; $summary; $finding) else . end)'
}

# Same evidence apart from when it was read.
_why_canonical() { jq -S 'walk(if type == "object" then del(.capturedAt) else . end)' "$1"; }

# _why_keep_snapshot <snapshot> <stored-copy> <candidate-file>: the candidate
# replaces the snapshot only when it says something different from the copy of
# the snapshot read earlier (empty when there was none). Prints the path of what
# is kept; fails when the candidate could not be saved.
_why_keep_snapshot() {
  local snap="$1" stored="$2" cand="$3"
  if [[ -n "$stored" ]] && [[ "$(_why_canonical "$stored")" == "$(_why_canonical "$cand")" ]]; then
    printf '%s' "$stored"
  elif _why_write_if_changed "$snap" < "$cand" || cmp -s "$snap" "$cand"; then
    printf '%s' "$cand"
  else
    return 1
  fi
}

# _why_bind <evidence-file>: the evidence with snapshotSha256, the hash of
# exactly those bytes, so quotes and hash come from one copy.
_why_bind() { jq --arg h "$(_why_sha256 < "$1")" '.snapshotSha256 = $h' "$1"; }

_why_write_raw() {
  local raw="$1" tmp="$2" name
  if [[ "$(jq -r .status "$tmp/pr.json")" == complete ]]; then
    jq -S .value "$tmp/pr.json" | _why_write_if_changed "$raw/pr.json" || true
  fi
  for name in commits issue-comments reviews review-comments; do
    [[ "$(jq -r .status "$tmp/$name.json")" == unavailable ]] && continue
    jq -S .items "$tmp/$name.json" | _why_write_if_changed "$raw/$name.json" || true
  done
  jq -c '.[] | select(.res.status == "complete")' "$tmp/mentions.json" | while IFS= read -r m; do
    name=$(jq -r '"issue-\(.repo | gsub("/"; "__"))__\(.number).json"' <<<"$m")
    jq -S .res.value <<<"$m" | _why_write_if_changed "$raw/$name" || true
  done
}

# _why_capture <slug> <n> <pr-result-file> <tmpdir>: reads every source and
# leaves the assembled evidence (hashed, not yet labelled) in <tmpdir>/evidence.json.
_why_capture() {
  local slug="$1" n="$2" tmp="$4" count=0 m res
  cp "$3" "$tmp/pr.json"
  _why_gh_list "repos/$slug/pulls/$n/commits" > "$tmp/commits.json"
  _why_gh_list "repos/$slug/issues/$n/comments" > "$tmp/issue-comments.json"
  _why_gh_list "repos/$slug/pulls/$n/reviews" > "$tmp/reviews.json"
  _why_gh_list "repos/$slug/pulls/$n/comments" > "$tmp/review-comments.json"
  _why_mentions "$slug" "$n" "$tmp/pr.json" "$tmp/commits.json" | while IFS= read -r m; do
    count=$((count + 1))
    if (( count > _WHY_MAX_MENTIONS )); then
      res=$(jq -cn --argjson max "$_WHY_MAX_MENTIONS" '{status: "unavailable", error: "not read: more than \($max) issues mentioned"}')
    else
      res=$(_why_gh_object "repos/$(jq -r .repo <<<"$m")/issues/$(jq -r .number <<<"$m")")
    fi
    jq -c --argjson m "$m" '$m + {res: .}' <<<"$res"
  done | jq -s . > "$tmp/mentions.json"
  jq -n --arg slug "$slug" --argjson n "$n" --arg now "$(_why_now)" \
    --slurpfile P "$tmp/pr.json" --slurpfile C "$tmp/commits.json" \
    --slurpfile IC "$tmp/issue-comments.json" --slurpfile RV "$tmp/reviews.json" \
    --slurpfile RC "$tmp/review-comments.json" --slurpfile M "$tmp/mentions.json" \
    "$_WHY_EVIDENCE_JQ" > "$tmp/assembled.json"
  _why_add_hashes "$tmp/assembled.json" > "$tmp/evidence.json"
}

# why_pr_evidence <project> <slug> <n> <mra-account>: the PR's evidence JSON,
# from the store when it is still current, otherwise captured again, with
# snapshotSha256: the sha256 of the evidence.json the quotes are read from, so
# a quote can be checked against the exact file later. The stored snapshot is
# read once, into a copy, and everything returned comes from that copy or from
# what was written. A capture that cannot be saved has no hash and says so.
why_pr_evidence() {
  local project="$1" slug="$2" n="$3" acct="$4" dir snap tmp pr_res stored="" kept
  dir="$(_why_knowledge_dir "$project")/prs/$n"
  snap="$dir/evidence.json"
  tmp=$(_why_mktemp -d)
  # A snapshot of another repository (a same-named project on a fork) is a
  # miss, and so is one from an earlier schema: schema 1 could hold a display
  # name where the login belongs.
  if [[ -f "$snap" ]] && cp "$snap" "$tmp/stored.json" \
     && jq -e --arg s "$slug" '.schema == 2 and (.repo // "" | ascii_downcase) == ($s | ascii_downcase)' "$tmp/stored.json" >/dev/null 2>&1; then
    stored="$tmp/stored.json"
  fi
  pr_res=$(_why_gh_object "repos/$slug/pulls/$n")
  printf '%s' "$pr_res" > "$tmp/pr-result.json"
  if [[ -n "$stored" ]] && jq -e --slurpfile r "$tmp/pr-result.json" '
      .complete == true and .pr.state != "open" and $r[0].status == "complete"
      and .pr.updatedAt == $r[0].value.updated_at' "$stored" >/dev/null 2>&1; then
    cp "$stored" "$tmp/evidence.json"
  elif [[ -n "$stored" ]] && [[ "$(jq -r .status <<<"$pr_res")" != complete ]]; then
    # GitHub cannot be asked whether the snapshot is current; answer from it
    # and say so, rather than replacing it with a capture of nothing. The
    # snapshot itself is left as it is. Offline, an account nobody could name
    # is the one the snapshot was labelled against when it was captured.
    if [[ -z "$acct" && -n "${MRA_WHY_OFFLINE:-}" ]]; then
      acct=$(jq -r '.mraAccount // ""' "$stored")
    fi
    _why_relabel "$acct" < "$stored" > "$tmp/labelled.json"
    jq --arg e "$(jq -r .error <<<"$pr_res")" --arg h "$(_why_sha256 < "$stored")" \
      '.freshness = {status: "unverified", error: $e} | .snapshotSha256 = $h' "$tmp/labelled.json"
    rm -rf "$tmp"
    return 0
  elif [[ -n "${MRA_WHY_OFFLINE:-}" ]]; then
    # Nothing captured and GitHub not read: say so, and store nothing, since
    # a capture of nothing would stand in for the PR until it was read again.
    _why_capture "$slug" "$n" "$tmp/pr-result.json" "$tmp"
    _why_relabel "$acct" < "$tmp/evidence.json" \
      | jq '.snapshotSha256 = null | .snapshotStatus = {status: "unavailable", error: "no evidence was captured for this PR"}'
    rm -rf "$tmp"
    return 0
  else
    _why_capture "$slug" "$n" "$tmp/pr-result.json" "$tmp"
    mkdir -p "$dir/raw"
    _why_write_raw "$dir/raw" "$tmp"
  fi
  _why_relabel "$acct" < "$tmp/evidence.json" > "$tmp/labelled.json"
  if kept=$(_why_keep_snapshot "$snap" "$stored" "$tmp/labelled.json"); then
    _why_bind "$kept"
  else
    jq --arg e "could not save $snap" \
      '.snapshotSha256 = null | .snapshotStatus = {status: "unavailable", error: $e}' "$tmp/labelled.json"
  fi
  rm -rf "$tmp"
}
