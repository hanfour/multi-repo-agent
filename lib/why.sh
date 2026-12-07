#!/usr/bin/env bash
# `mra why <project> <path>[:<start>-<end>]`: which changes produced these
# lines at one commit, and what the pull requests behind them say. Facts only,
# no model: blame, GitHub's commit-to-PR links, and quoted evidence with
# permalinks the program builds.
#
# Everything is read at one SHA (git show / git blame <sha>), never from the
# working tree, so an answer is about a named commit and can be checked later.
#
# Blame policy: -M follows lines moved within a file, and one -C follows lines
# moved or copied from another file changed in the same commit, which is what
# a "split this module" refactor does. Without it the refactor commit would be
# named as the origin of code it only moved. Deeper -C levels search every
# file of the creating commit or of all history: slow on large repositories and
# prone to tie common boilerplate to unrelated commits, so they are not used.
# Whole-file renames are followed by blame itself. A blame.ignoreRevsFile in
# the user's config would hand lines to an older commit without saying so, so
# an empty --ignore-revs-file clears it (an empty `-c blame.ignoreRevsFile=`
# does not). The whitespace-ignoring blame is the separate view.

# shellcheck shell=bash

_WHY_BLAME_FLAGS=(-M -C)

# _why_resolve_ref <project-dir> <ref-or-empty>: "<name>\t<source>\t<sha>".
# The default is the branch origin/HEAD names, as the review picks its base,
# read as the remote-tracking ref: that is what was merged, while a local
# branch can be behind or carry commits nobody else has. Nothing is fetched.
# Without origin/HEAD the default branch is not guessed: an answer about the
# wrong branch reads exactly like one about the right branch.
_why_resolve_ref() {
  local dir="$1" ref="$2" head branch source name sha
  if [[ -n "$ref" ]]; then
    [[ "$ref" != -* ]] || { log_error "invalid ref: $ref" "why"; return 1; }
    sha=$(git -C "$dir" rev-parse --verify --quiet "${ref}^{commit}") \
      || { log_error "ref is not a commit in this repository: $ref" "why"; return 1; }
    printf '%s\t%s\t%s\n' "$ref" "given with --ref" "$sha"
    return 0
  fi
  head=$(git -C "$dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) || head=""
  if [[ -z "$head" ]]; then
    local branches
    branches=$(git -C "$dir" for-each-ref --format='%(refname:short)' refs/remotes/ \
      | grep -v '/HEAD$' | paste -sd ' ' -)
    log_error "origin/HEAD is not set, so the default branch is unknown; pass --ref <ref> (remote branches: ${branches:-none})" "why"
    return 1
  fi
  branch=${head#origin/}; source="default branch: origin/HEAD points to $head"
  for name in "origin/$branch" "$branch"; do
    if sha=$(git -C "$dir" rev-parse --verify --quiet "${name}^{commit}"); then
      printf '%s\t%s\t%s\n' "$name" "$source" "$sha"
      return 0
    fi
  done
  log_error "cannot resolve the default branch ($branch); pass --ref" "why"
  return 1
}

# owner/name of a github.com origin, or nothing.
_why_repo_slug() {
  local url
  url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 0
  [[ "$url" =~ ^(git@github\.com:|ssh://git@github\.com/|https://github\.com/)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)$ ]] || return 0
  printf '%s' "${BASH_REMATCH[2]%.git}"
}

# _why_classify <project-dir> <sha> <path>: {kind, reason} for a file whose
# lines are not anyone's decision (lockfiles, build output, vendored code,
# files that say they are generated), or nothing.
_why_classify() {
  local dir="$1" sha="$2" path="$3" kind="" reason=""
  case "/$path" in
    */package-lock.json|*/npm-shrinkwrap.json|*/yarn.lock|*/pnpm-lock.yaml|*/bun.lock|*/bun.lockb|\
    */Gemfile.lock|*/Cargo.lock|*/poetry.lock|*/Pipfile.lock|*/uv.lock|*/composer.lock|*/go.sum|*.lock)
      kind=lockfile; reason="dependency lockfile" ;;
    */vendor/*|*/node_modules/*|*/third_party/*)
      kind=vendored; reason="vendored directory" ;;
    */dist/*)
      kind=generated; reason="build output directory dist/" ;;
    *.min.*)
      kind=generated; reason="minified file" ;;
  esac
  if [[ -z "$kind" ]]; then
    # awk reads the whole blob, so git never writes into a closed pipe: under
    # pipefail a `| head` here fails on large files and hides the header.
    local header
    header=$(git -C "$dir" cat-file blob "$sha:$path" 2>/dev/null | awk 'NR <= 5') || header=""
    if grep -Eiq '@generated|do not edit|auto-?generated|code generated|this file (is|was) generated' <<<"$header"; then
      kind=generated; reason="header says the file is generated"
    fi
  fi
  [[ -n "$kind" ]] || return 0
  jq -cn --arg k "$kind" --arg r "$reason" '{kind: $k, reason: $r}'
}

# _why_shallow_commits <project-dir>: the commits a shallow clone's history
# stops at, one per line; nothing for a full clone.
_why_shallow_commits() {
  [[ "$(git -C "$1" rev-parse --is-shallow-repository 2>/dev/null)" == true ]] || return 0
  cat "$(git -C "$1" rev-parse --path-format=absolute --git-path shallow)" 2>/dev/null || true
}

# _why_blame <project-dir> <sha> <path> <start> <end> [-w]: line ranges, each
# {start, end, commit, origPath, origStart, historyTruncated}.
# Blame marks a commit whose parents it cannot see as `boundary`. In a full
# clone that is a root commit, which did write its lines. In a shallow clone
# the commit the history stops at is a boundary too, and blame hands it every
# line written before it as well as its own: those lines are
# historyTruncated, not attributed to it.
# Porcelain C-quotes a path git considers unusual. With core.quotePath=false
# non-ASCII names come through as they are; a name with a quote, backslash,
# tab or newline is still quoted, and decode_path undoes that, so origPath
# compares equal to the path GitHub gives a review comment.
_why_blame() {
  local dir="$1" sha="$2" path="$3" start="$4" end="$5"
  shift 5
  local shallow
  shallow=$(_why_shallow_commits "$dir" | jq -Rsc 'split("\n") | map(select(length > 0))')
  git -C "$dir" -c core.quotePath=false blame --ignore-revs-file "" --line-porcelain "${_WHY_BLAME_FLAGS[@]}" "$@" -L "$start,$end" "$sha" -- "$path" \
    | awk '
        /^\t/ { printf "%s\t%s\t%s\t%s\t%s\n", fin, sha, orig, fn, boundary; next }
        /^filename / { fn = substr($0, 10); next }
        /^boundary$/ { boundary = 1; next }
        $1 ~ /^[0-9a-f]+$/ && length($1) >= 40 && NF >= 3 { sha = $1; orig = $2; fin = $3; boundary = 0 }
      ' \
    | jq -Rsc --argjson shallow "$shallow" 'def decode_path:
          if startswith("\"") and endswith("\"") and length > 1
          then .[1:-1] | gsub("\\\\(?<c>[\"\\\\tn])";
                              if .c == "t" then "\t" elif .c == "n" then "\n" else .c end)
          else . end;
      split("\n") | map(select(length > 0) | split("\t")
        | {line: (.[0] | tonumber), commit: .[1], origLine: (.[2] | tonumber), origPath: (.[3] | decode_path),
           truncated: (.[4] == "1" and (.[1] as $c | any($shallow[]; . == $c)))})
      | reduce .[] as $l ([];
          if length > 0 and .[length - 1].commit == $l.commit and .[length - 1].origPath == $l.origPath
             and .[length - 1].end + 1 == $l.line
          then .[length - 1].end = $l.line
          else . + [{start: $l.line, end: $l.line, commit: $l.commit,
                     origPath: $l.origPath, origStart: $l.origLine, historyTruncated: $l.truncated}] end)'
}

# _why_candidates <normal-blame-file> <ws-blame-file>: each distinct commit of
# either blame, in order of first appearance.
_why_candidates() {
  jq -cn --slurpfile Nf "$1" --slurpfile Wf "$2" '
    $Nf[0] as $N | $Wf[0] as $W
    | ($N + $W | map(select(.historyTruncated | not))) as $all
    | (reduce $all[].commit as $c ([]; if any(.[]; . == $c) then . else . + [$c] end))
    | map(. as $c | {commit: $c,
        lines: {normal: [$N[] | select(.commit == $c) | {start, end}],
                ignoreWhitespace: [$W[] | select(.commit == $c) | {start, end}]},
        paths: ([$all[] | select(.commit == $c) | .origPath] | unique)})'
}

# _why_commit_facts <project-dir> <sha> <slug>: a blamed commit as git holds it.
# Git names no GitHub account, so its author is a display name (authorName),
# never a login. Its origin here is mra when a machine committer made it, bot
# when a bot authored or committed it, and otherwise provisional: the
# assembled answer settles it from its message and its PRs.
_why_commit_facts() {
  local dir="$1" sha="$2" slug="$3" f
  f=$(git -C "$dir" log -1 --format='%an%x1f%ae%x1f%cn%x1f%ce%x1f%aI' "$sha")
  jq -cn --arg f "$f" --arg m "$(git -C "$dir" log -1 --format=%B "$sha")" \
    --argjson machine "$(_why_machine_committers)" \
    --arg url "${slug:+https://github.com/$slug/commit/$sha}" "$_WHY_ORIGIN_JQ"'
    ($f | split("\u001f")) as $g
    | {authorName: $g[0], authorEmail: $g[1], committerName: $g[2], committerEmail: $g[3],
       date: $g[4], message: $m, url: (if $url == "" then null else $url end)}
    | .origin = (if any($machine[]; . == ($g[3] | ascii_downcase)) then "mra" elif why_bot then "bot" else "human" end)'
}

# _why_commit_diff <project-dir> <sha> <path>...: what the commit changed in
# those paths, as {status: "complete", paths, text, bytes, truncated,
# limitBytes}. The text keeps whole lines up to the limit; bytes is the size of
# the whole diff. When git fails, whatever it printed is dropped:
# {status: "unavailable", paths, error}.
_WHY_MAX_DIFF_BYTES=8000
_why_commit_diff() {
  local dir="$1" sha="$2" f bytes
  shift 2
  f=$(_why_mktemp)
  if ! git -C "$dir" -c core.quotePath=false show --no-color --no-ext-diff --format= -M "$sha" -- "$@" > "$f" 2> "$f.err"; then
    jq -cn --arg e "$(tr '\n' ' ' < "$f.err" | sed 's/ *$//' | cut -c1-300)" \
      '{status: "unavailable", paths: $ARGS.positional, error: (if $e == "" then "git show failed" else $e end)}' --args "$@"
    rm -f "$f" "$f.err"
    return 0
  fi
  bytes=$(wc -c < "$f" | tr -d ' ')
  LC_ALL=C awk -v max="$_WHY_MAX_DIFF_BYTES" '{ n += length($0) + 1; if (n > max) exit; print }' "$f" > "$f.cut"
  jq -cn --rawfile t "$f.cut" --argjson bytes "$bytes" --argjson max "$_WHY_MAX_DIFF_BYTES" \
    '{status: "complete", paths: $ARGS.positional, text: $t, bytes: $bytes, truncated: ($bytes > $max), limitBytes: $max}' \
    --args "$@"
  rm -f "$f" "$f.cut" "$f.err"
}

# _why_add_diffs <project-dir> <candidates-file> <lookup-file>: each candidate
# GitHub links to no PR gets its diff of the paths its lines lived in, since
# the commit is then the only record of the change.
_why_add_diffs() {
  local dir="$1" cands="$2" lookup="$3" c sha paths
  jq -c --slurpfile L "$lookup" '.[] | . + {noPr: ($L[0][.commit] | .status == "complete" and (.numbers | length) == 0)}' "$cands" \
    | while IFS= read -r c; do
        if [[ "$(jq -r .noPr <<<"$c")" == true ]]; then
          sha=$(jq -r .commit <<<"$c")
          mapfile -t paths < <(jq -r '.paths[]' <<<"$c")
          jq -c --argjson d "$(_why_commit_diff "$dir" "$sha" "${paths[@]}")" 'del(.noPr) + {diff: $d}' <<<"$c"
        else
          jq -c 'del(.noPr)' <<<"$c"
        fi
      done | jq -sc . > "$cands.new"
  mv "$cands.new" "$cands"
}

# The account mra posts as: --as-account, else ghAccounts[<owner>] in mra's
# config, else whoever gh is logged in as (the identity the review itself uses
# to find its own comments). Unknown when none answers.
_why_mra_account() {
  local slug="$1" given="$2" login res
  if [[ -n "$given" ]]; then
    jq -cn --arg l "$given" '{login: $l, source: "--as-account"}'; return
  fi
  login=$(jq -r --arg o "${slug%%/*}" '.ghAccounts[$o] // empty' "${MRA_CONFIG:-}" 2>/dev/null) || login=""
  if [[ -n "$login" ]]; then
    jq -cn --arg l "$login" '{login: $l, source: "config ghAccounts"}'; return
  fi
  res=$(_why_gh_object user)
  login=$(jq -r '.value.login // empty' <<<"$res")
  if [[ -n "$login" ]]; then
    jq -cn --arg l "$login" '{login: $l, source: "gh api user"}'
  else
    jq -c '{login: null, source: "unknown", error}' <<<"$res"
  fi
}

# _why_check_path <path>: fails unless <path> is relative and plain.
_why_check_path() {
  case "/$1/" in
    //|*/../*|*/./*) log_error "invalid path: $1" "why"; return 1 ;;
  esac
  [[ "$1" != /* && "$1" != -* ]] || { log_error "path must be relative to the repository: $1" "why"; return 1; }
}

# Per PR: its relation to each candidate commit, the sources and their status,
# and the texts quoted verbatim by paragraph, each paragraph carrying its
# text's origin (lib/why-evidence.sh). Review comments are kept only on the
# files the lines lived in. A paragraph is quoted only when it says something: lines that are
# only a Markdown heading (ATX or Setext), a rule or a bare list marker do not
# count, and what is left needs _WHY_MIN_QUOTE_CHARS letters or digits. A
# heading such as "## Why" names a reason without giving it, and would take the
# place of the paragraph that does.
#
# A commit's origin is human only when it is known to be:
# - a machine committer (mra-dev, the gateway's) makes it mra;
# - its message goes by the rule every text does: one carrying a machine marker
#   is never human, whoever committed it;
# - GitHub's web-flow committer (a squash or rebase merged in the browser)
#   wrote the PR's title and body, or the squashed PR's commit messages, into
#   it: it is mra or bot when its PRs are, and human only when every PR it
#   belongs to is human, was read with its whole commit list, and lists no
#   other commit that is not human; otherwise unknown;
# - a commit the person committed that belongs to any machine-written PR (an
#   mra dev PR, the launch orchestrator's, any with a marker in its body) is
#   unknown, whatever other PRs it also belongs to: before mra's agents
#   committed as mra-dev their commits carried the person's committer, so such
#   a commit may be the agent's, carried into a person's PR later. It is mra
#   when every PR it belongs to is an mra dev PR none of whose commits names
#   mra-dev (a dev PR that has mra-dev commits shows which ones the agent made).
# The PRs a blamed commit belongs to are those GitHub links it to; when that
# lookup did not answer they are unknown. Any other commit belongs to the PRs
# here that list it.
_WHY_MIN_QUOTE_CHARS=6
_WHY_ASSEMBLE_JQ='
def agent_commit: (.committerEmail // "" | ascii_downcase) == ($agentEmail | ascii_downcase);
def ev_of($n): [$EV[] | select(.number == $n)][0];
def older_dev_prs:
  [$EV[] | select(((.pr.body // "") | test($devPr)) and (any(.commits[]; agent_commit) | not)) | .number];
def prs_of($sha):
  if $LOOKUP | has($sha) then
    (if $LOOKUP[$sha].status == "complete" then $LOOKUP[$sha].numbers else null end)
  else [$EV[] | select(any(.commits[]; .sha == $sha)) | .number] end;
def older_dev_commit($sha):
  older_dev_prs as $old | prs_of($sha) as $prs
  | $prs != null and ($prs | length) > 0 and all($prs[]; . as $n | any($old[]; . == $n));
def relation($c):
  if any(.commits[]; .sha == $c) then "introduced"
  elif (.pr.mergeCommitSha // "") == $c then "integrated"
  else "unknown" end;
def pr_origin($n): ev_of($n) | if . == null or .pr == null then "unknown" else .pr.origin end;
def prs_origin($prs):
  if $prs == null or ($prs | length) == 0 then "unknown"
  else [$prs[] | pr_origin(.)]
    | if any(.[]; . == "mra") then "mra" elif any(.[]; . == "bot") then "bot"
      elif all(.[]; . == "human") then "human" else "unknown" end end;
def machine_prs($prs):
  $prs != null and any($prs[]; pr_origin(.) | . == "mra" or . == "mixed");
def web_flow: (.committerEmail // "" | ascii_downcase) == $webFlow;
# $wf holds the verdict for each web-flow commit (web_flow_origins).
def commit_origin($acct; $wf):
  (.sha // .commit) as $s | prs_of($s) as $prs
  | why_marked($acct; $M) as $m
  | (if .origin == "mra" or .origin == "bot" then .origin
     elif web_flow then ($wf[$s] // "unknown")
     elif machine_prs($prs) then (if older_dev_commit($s) then "mra" else "unknown" end)
     else .origin end)
  | if $m == "mra" then "mra" elif . == "human" and $m != null then $m else . end;
def web_flow_verdict($s; $wf):
  prs_of($s) as $prs | prs_origin($prs)
  | if . != "human" then .
    elif any($prs[]; ev_of(.) | . == null or .sources.commits.status != "complete") then "unknown"
    elif all($prs[] | ev_of(.) | (.mraAccount // "") as $a
             | .commits[] | select(.sha != $s) | commit_origin($a; $wf); . == "human") then "human"
    else "unknown" end;
# Every web-flow commit starts human and is lowered until nothing changes: a
# commit whose PRs list another web-flow commit depends on that one verdict.
def web_flow_origins:
  ([$EV[].commits[], $C[] | select(web_flow) | (.sha // .commit)] | unique) as $ws
  | def settle: . as $wf | (reduce $ws[] as $s ({}; .[$s] = web_flow_verdict($s; $wf)))
                | if . == $wf then . else settle end;
  reduce $ws[] as $s ({}; .[$s] = "human") | settle;
def says_something:
  split("\n") as $ls
  | def underline: test("^ {0,3}(=+|-+)\\s*$");
    [range($ls | length) as $i | $ls[$i]
     | select(test("^\\s*(#{1,6}(\\s.*)?|([-*_]\\s*){3,}|[-*+>]|[0-9]+[.)])?\\s*$") | not)
     | select(underline | not)
     | select((($ls[$i + 1] // "") | underline) | not)]
  | join("\n") | [scan("[\\p{L}\\p{N}]")] | length >= $minChars;
# A human text is quoted by paragraph; any other is one entry, whole, so it is
# counted or listed even when none of its paragraphs would be shown.
def pieces($o): if $o == "human" then why_quotable[] else {paragraph: 0, text: (.body // .message // "")} end;
def quotes($paths; $wf):
  (.mraAccount // "") as $acct
  | (.pr // null) as $pr
  | (if $pr then
      [$pr | pieces($pr.origin)
       | {kind: "pr-body", sourceId: "pr-body", paragraph, text,
          author: $pr.author, origin: $pr.origin, url: $pr.url, sha256: $pr.sha256}]
     else [] end)
  + [.commits[] | select(.message != "") | (.origin = commit_origin($acct; $wf)) as $c
     | $c | pieces($c.origin)
     | {kind: "commit", sourceId: "commit-\($c.sha)", commit: $c.sha, paragraph, text,
        author: $c.author, authorName: $c.authorName, url: $c.url, sha256: $c.sha256, origin: $c.origin}]
  + [.discussion[] | select(.body != "") | . as $d
     | select(.kind != "review-comment" or (.path as $p | any($paths[]; . == $p)))
     | pieces($d.origin)
     | {kind: $d.kind, id: $d.id, sourceId: "\($d.kind)-\($d.id)", paragraph, text,
        author: $d.author, origin: $d.origin, url: $d.url, sha256: $d.sha256,
        createdAt: $d.createdAt, updatedAt: $d.updatedAt}
       + (if $d.kind == "review" then {state: $d.state} else {} end)
       + (if $d.kind == "review-comment"
          then ($d | {path, line, side, commitId, originalCommitId, diffHunk, inReplyToId}) else {} end)]
  + [.mentions[] | select(.fetch.status == "complete" and .fetch.body != "") | . as $m
     | .fetch | pieces($m.fetch.origin)
     | {kind: "issue", sourceId: "issue-\($m.repo)#\($m.number)", repo: $m.repo, number: $m.number,
        title: $m.fetch.title, paragraph, text, author: $m.fetch.author, origin: $m.fetch.origin,
        url: $m.url, sha256: $m.fetch.sha256}]
  | map(select(.text | says_something));

($EV | map({key: (.number | tostring), value: .}) | from_entries) as $byN
| web_flow_origins as $WF
| ($C | map(.prLookup = $LOOKUP[.commit] | .origin = commit_origin($ACCT.login // ""; $WF)
            | .quotable = (if .origin == "human" then why_quotable else [] end))
      | map(. as $c | .prs = [($c.prLookup.numbers // [])[] | tostring | $byN[.] // null
            | select(. != null)
            | {number, relation: relation($c.commit), url: (.pr.url // "https://github.com/\($slug)/pull/\(.number)")}]
            | .prLookup |= del(.numbers))) as $cands
| {
  project: $project, repo: (if $slug == "" then null else $slug end),
  ref: $ref, refSource: $refSource, sha: $sha, path: $path,
  range: {start: $start, end: $end},
  codeUrl: (if $slug == "" then null
            else "https://github.com/\($slug)/blob/\($sha)/\($path | split("/") | map(@uri) | join("/"))#L\($start)-L\($end)" end),
  classification: $CLASS,
  blamePolicy: "-M -C (moves within the file and from files changed in the same commit); renames followed",
  mraAccount: $ACCT,
  notes: ((if ($ACCT | type) == "object" and $ACCT.login == null then
             ["The account mra posts as could not be determined (\($ACCT.error // "no answer")), so text without an mra marker is labelled unknown, not human."]
           else [] end)
          + (if any($EV[] | .. | objects | select(has("author") and (has("body") or has("message"))); (.author // "") == "")
             then ["Some texts have no author (a deleted account, a commit email linked to no GitHub account, or none recorded), so they are labelled unknown, not human."]
             else [] end)),
  blame: {normal: $N, ignoreWhitespace: $W, whitespaceDiffers: ($N != $W)},
  history: {shallow: $SHALLOW,
            truncatedAt: ([$N[], $W[] | select(.historyTruncated) | .commit] | unique)},
  candidates: $cands,
  evidence: [$EV[] | . as $e
    | ([$path] + [$cands[] | select(any(.prs[]; .number == $e.number)) | .paths[]] | unique) as $paths
    | {number, url: (.pr.url // "https://github.com/\($slug)/pull/\(.number)"),
       title: .pr.title, state: .pr.state, author: .pr.author, mergedAt: .pr.mergedAt,
       snapshot: ($snapdir + "/prs/\(.number)/evidence.json"), snapshotSha256, snapshotStatus: (.snapshotStatus // {status: "saved"}), capturedAt, complete,
       freshness: (.freshness // null), sources, mentionSearch,
       mentions: [.mentions[] | {repo, number, url, status, foundIn,
                  fetch: ({status: .fetch.status} + (if .fetch.error then {error: .fetch.error} else {} end))}],
       quotes: quotes($paths; $WF)}]
}'

# why_run <project> <project-dir> <target> <ref> <as-account> <json:true|false>:
# the CLI's entry. <target> is <path>[:<start>[-<end>]]; a path that itself
# ends in :<digits> needs the range given.
why_run() {
  local path="$3" start="" end=""
  if [[ "$3" =~ ^(.+):([0-9]+)(-([0-9]+))?$ ]]; then
    path=${BASH_REMATCH[1]}; start=${BASH_REMATCH[2]}; end=${BASH_REMATCH[4]:-${BASH_REMATCH[2]}}
  fi
  why_lookup "$1" "$2" "$path" "$start" "$end" "$4" "$5" "$6"
}

# why_lookup <project> <project-dir> <path> <start> <end> <ref> <as-account>
# <json:true|false>: the answer for those lines; empty <start> and <end> mean
# the whole file. The path is used exactly as given, whatever it contains.
why_lookup() {
  local project="$1" dir="$2" path="$3" start="$4" end="$5" ref_arg="$6" acct_arg="$7" json="$8"
  local resolved ref ref_source sha nlines slug class
  _why_check_path "$path" || return 1
  [[ "$start$end" =~ ^[0-9]*$ ]] || { log_error "invalid line range: $start-$end" "why"; return 1; }
  resolved=$(_why_resolve_ref "$dir" "$ref_arg") || return 1
  IFS=$'\t' read -r ref ref_source sha <<<"$resolved"
  if [[ "$(git -C "$dir" cat-file -t "$sha:$path" 2>/dev/null)" != blob ]]; then
    log_error "$path is not a file at $ref (${sha:0:12})" "why"; return 1
  fi
  nlines=$(git -C "$dir" cat-file blob "$sha:$path" | awk 'END { print NR }')
  [[ -n "$start" ]] || { start=1; end=$nlines; }
  if (( nlines == 0 || start < 1 || end < start || end > nlines )); then
    log_error "lines $start-$end are outside $path at ${sha:0:12} (it has $nlines lines)" "why"; return 1
  fi
  slug=$(_why_repo_slug "$dir")
  class=$(_why_classify "$dir" "$sha" "$path")

  # Blame and candidate lists can be as large as the file, so they travel
  # between jq calls as files, never as arguments.
  local tmp acct="null" n c login
  tmp=$(_why_mktemp -d)
  : > "$tmp/evidence.jsonl"
  printf '[]' > "$tmp/normal.json"; printf '[]' > "$tmp/ws.json"
  printf '[]' > "$tmp/cands.json"; printf '{}' > "$tmp/lookup.json"
  if [[ -z "$class" ]]; then
    _why_blame "$dir" "$sha" "$path" "$start" "$end" > "$tmp/normal.json" \
      && _why_blame "$dir" "$sha" "$path" "$start" "$end" -w > "$tmp/ws.json" \
      || { rm -rf "$tmp"; return 1; }
    _why_candidates "$tmp/normal.json" "$tmp/ws.json" | jq -c '.[]' | while IFS= read -r c; do
      jq -c --argjson f "$(_why_commit_facts "$dir" "$(jq -r .commit <<<"$c")" "$slug")" '. + $f' <<<"$c"
    done | jq -sc . > "$tmp/cands.json"
  fi
  if [[ "$(jq length "$tmp/cands.json")" -gt 0 && -n "$slug" ]]; then
    acct=$(_why_memo "account $slug $acct_arg" _why_mra_account "$slug" "$acct_arg")
    jq -r '.[].commit' "$tmp/cands.json" | while IFS= read -r c; do
      _why_memo "commit-prs $project $slug $c" _why_commit_prs "$project" "$slug" "$c" | jq -c --arg c "$c" '{key: $c, value: .}'
    done | jq -sc from_entries > "$tmp/lookup.json"
    for n in $(jq -r '[.[].numbers[]] | unique | .[]' "$tmp/lookup.json"); do
      login=$(jq -r '.login // ""' <<<"$acct")
      _why_memo "evidence $project $slug $n $login" why_pr_evidence "$project" "$slug" "$n" "$login" | jq -c . >> "$tmp/evidence.jsonl"
    done
  else
    jq -c 'map({key: .commit, value: {status: "unavailable", numbers: [],
      error: "origin is not a github.com repository"}}) | from_entries' "$tmp/cands.json" > "$tmp/lookup.json"
  fi
  _why_add_diffs "$dir" "$tmp/cands.json" "$tmp/lookup.json"

  local out
  out=$(jq -s --arg project "$project" --arg slug "$slug" --arg ref "$ref" --arg refSource "$ref_source" \
    --arg sha "$sha" --arg path "$path" --argjson start "$start" --argjson end "$end" \
    --argjson minChars "$_WHY_MIN_QUOTE_CHARS" \
    --arg devPr "$_WHY_MRA_DEV_PR_RE" --arg agentEmail "${MRA_AGENT_COMMITTER[1]}" \
    --argjson M "$(_why_markers)" --arg webFlow "$_WHY_WEB_FLOW_COMMITTER" \
    --argjson CLASS "${class:-null}" --argjson ACCT "$acct" --arg snapdir "$(_why_knowledge_dir "$project")" \
    --argjson SHALLOW "$([[ "$(git -C "$dir" rev-parse --is-shallow-repository 2>/dev/null)" == true ]] && echo true || echo false)" \
    --slurpfile Nf "$tmp/normal.json" --slurpfile Wf "$tmp/ws.json" \
    --slurpfile Cf "$tmp/cands.json" --slurpfile Lf "$tmp/lookup.json" \
    '. as $EV | $Nf[0] as $N | $Wf[0] as $W | $Cf[0] as $C | $Lf[0] as $LOOKUP | '"$_WHY_ORIGIN_JQ$_WHY_ASSEMBLE_JQ" "$tmp/evidence.jsonl") \
    || { rm -rf "$tmp"; log_error "could not assemble the answer for $path at ${sha:0:12} (jq failed; see its error above)" "why"; return 1; }
  rm -rf "$tmp"
  if [[ "$json" == true ]]; then
    printf '%s\n' "$out"
  else
    why_render_text <<<"$out"
  fi
}
