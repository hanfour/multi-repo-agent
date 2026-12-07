#!/usr/bin/env bash
# Text rendering of `mra why --json`: the same facts, one per line. Only what
# people wrote is quoted, whole and verbatim; texts by mra, bots or unknown
# authors are counted, not printed, as the review's history section does, and a
# person's text that carries machine-written text is named with its link. A
# source that was not read, or read only in part, says so next to the PR it
# belongs to.

# shellcheck shell=bash

_WHY_RENDER_JQ='
def ranges: map(if .start == .end then "\(.start)" else "\(.start)-\(.end)" end) | join(", ");
def linesof($c):
  if ($c.lines.normal | length) > 0 then "lines \($c.lines.normal | ranges)"
  else "lines \($c.lines.ignoreWhitespace | ranges) (ignoring whitespace)" end;
def short: .[0:7];
def subject: (split("\n") | .[0]);
def who:
  if .author then "@\(.author) (\(.origin))"
  elif .authorName then "\(.authorName), no GitHub account (\(.origin))"
  else "no recorded author (\(.origin))" end;
def q: "\u0027\(.)\u0027";
# A commit message is printed only by its quotable paragraphs (why_quotable in
# lib/why-evidence.sh), and its subject only when its first paragraph is one.
def first_line: if (.quotable[0].paragraph // -1) == 0 then (.quotable[0].text | subject) else null end;
def said:
  if .origin == "human" then
    (if (.quotable // [] | length) > 0
     then "The commit message by \(.authorName), \(.date), says: \(.quotable | map(.text) | join("\n\n") | q)"
     else "Its message by \(.authorName) quotes someone else, so it is not quoted." end)
  elif .origin == "mra" then "It was written by mra (committer \(.committerEmail // "unknown")), so its message is not quoted."
  elif .origin == "bot" then "It was written by a bot (committer \(.committerEmail // "unknown")), so its message is not quoted."
  elif .origin == "mixed" then "Its message contains machine-written text, so it is not quoted (committer \(.committerEmail // "unknown"))."
  else "Who wrote its message is not known (committer \(.committerEmail // "unknown")), so it is not quoted." end;
def subject_of:
  if .origin != "human" then "(message not quoted: \(.origin))"
  else (first_line // "(subject not quoted: it quotes someone else)") end;
def status_text:
  .status + (if .missing then " (\(.missing))" elif .error then " (\(.error))" else "" end);
def quote_line:
  if .kind == "pr-body" then "the author \(who) wrote in the PR body: \(.text | q) \(.url)"
  elif .kind == "commit" then "the commit message of \(.commit | short) by \(who) says: \(.text | q) \(.url)"
  elif .kind == "issue-comment" then "\(who) wrote in a comment: \(.text | q) \(.url)"
  elif .kind == "review" then "\(who) wrote in a review (\(.state)): \(.text | q) \(.url)"
  elif .kind == "review-comment" then "\(who) wrote in a review comment on \(.path):\(.line // "?"): \(.text | q) \(.url)"
  else "issue \(.repo)#\(.number), mentioned in the PR text, opened by \(who), says: \(.text | q) \(.url)" end;
# One line per person whose texts carry machine-written text, with their links.
def mixed_lines:
  [.[] | select(.origin == "mixed")] | unique_by(.sourceId) | group_by(.author // .authorName // "")[]
  | length as $n
  | "\($n) text\(if $n == 1 then "" else "s" end) by \(.[0] | if .author then "@\(.author)" else (.authorName // "someone") end) "
    + (if $n == 1 then "contains machine-written text and is not quoted: " else "contain machine-written text and are not quoted: " end)
    + (map(.url) | join(" "));
def diff_lines:
  if .diff.status == "unavailable" then
    "  the diff of \(.diff.paths | join(", ")) in \(.commit | short) could not be read: \(.diff.error)"
  elif .diff then
    "  diff of \(.diff.paths | join(", ")) in \(.commit | short):",
    (.diff.text | rtrimstr("\n") | split("\n")[] | "    \(.)"),
    (if .diff.truncated then "  (diff truncated: the first \(.diff.text | utf8bytelength) of \(.diff.bytes) bytes shown)" else empty end)
  else empty end;
def blame_lines($b):
  $b[] | "  lines \(if .start == .end then "\(.start)" else "\(.start)-\(.end)" end)  "
         + (if .historyTruncated then "history truncated at \(.commit | short)" else "\(.commit | short)  \(.origPath)" end);

. as $r
| "mra why \(.project) \(.path):\(.range.start)-\(.range.end) at \(.sha[0:12]) (\(.ref), \(.refSource))",
  (if .codeUrl then "Code: \(.codeUrl)" else "Code: no github.com remote, no permalinks" end),
  "",
  (if .classification then
     "\(.path) is \(.classification.kind) (\(.classification.reason)). Its lines are not attributed to a change."
   else
     "Blame (\(.blamePolicy)):",
     blame_lines(.blame.normal),
     (if .blame.whitespaceDiffers then "", "Blame ignoring whitespace (differs from the above):", blame_lines(.blame.ignoreWhitespace) else empty end),
     (if (.history.truncatedAt | length) > 0 then
        "", "This is a shallow clone and its history stops at \(.history.truncatedAt | map(short) | join(", ")). Lines marked \"history truncated\" were written there or earlier, so they are not attributed to a change. Fetch the full history (git fetch --unshallow) to attribute them."
      else empty end),
     (if (.notes | length) > 0 then "", .notes[] else empty end),
     (.candidates[] | . as $c
      | "",
        (if $c.prLookup.status != "complete" then
           "Commit \($c.commit | short) (\(linesof($c))): could not look up the PRs for commit \($c.commit | short) (\($c.prLookup.error)). \($c | said)"
         elif ($c.prs | length) == 0 then
           "Commit \($c.commit | short) (\(linesof($c))): commit found, no PR. \($c | said)\(if $c.url then " \($c.url)" else "" end)",
           ($c | diff_lines)
         else
           "Commit \($c.commit | short) (\(linesof($c))): \($c | subject_of) -> " + ([$c.prs[] | "PR #\(.number) (\(.relation))"] | join(", "))
           + (if $c.prLookup.freshness then
                " (the PR lookup from \($c.prLookup.freshness.fetchedAt) could not be re-checked: \($c.prLookup.freshness.error))"
              else "" end)
         end)),
     (.evidence[] | . as $e
      | ([$r.candidates[] | . as $c | $c.prs[] | select(.number == $e.number)
          | "\(if .relation == "unknown" then "relation unknown for" else .relation end) \(linesof($c))"]
         | join("; ")) as $rel
      | "",
        "PR #\(.number) \"\(.title // "(title not read)")\" \(.url), \(.state // "state not read")\(if .mergedAt then " \(.mergedAt)" else "" end)",
        "  sources: PR: \(.sources.pr | status_text); commits: \(.sources.commits | status_text); comments: \(.sources.issueComments | status_text); reviews: \(.sources.reviews | status_text); review comments: \(.sources.reviewComments | status_text)",
        (.mentions[] | "  issue \(.repo)#\(.number) \(.status) (\(.foundIn | join(", "))): \(.fetch | status_text)"),
        (if .snapshotSha256 then "  snapshot: \(.snapshot) (sha256 \(.snapshotSha256))"
         else "  snapshot: not saved (\(.snapshotStatus.error)); these quotes cannot be checked against a stored file" end),
        (if .freshness then "  this snapshot from \(.capturedAt) could not be re-checked: \(.freshness.error)" else empty end),
        (.quotes[] | select(.origin == "human") | "PR #\($e.number) (\($rel)): \(quote_line)"),
        (.quotes | mixed_lines | "PR #\($e.number): \(.)"),
        ([.quotes[] | select(.origin != "human" and .origin != "mixed")] as $u
         | if ($u | length) > 0 then
             "PR #\($e.number): unverified text: \($u | length) text(s) written by \([$u[].origin] | unique | join(", ")), not shown as reasons"
           else empty end))
   end)
'

why_render_text() { jq -r "$_WHY_RENDER_JQ"; }
