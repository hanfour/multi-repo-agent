#!/usr/bin/env bash
# GitHub side of `mra why`: REST reads through `gh`, the commit-to-PR cache and
# the per-PR evidence store under ~/.mra/knowledge/<project>/.
#
# Every read reports a status. A failed read is `unavailable` with gh's error,
# a list that stopped part-way is `partial` with what is missing, and neither is
# ever turned into an empty answer: "the discussion is empty" and "the
# discussion could not be read" lead to opposite conclusions.
#
# `gh` runs with whatever credentials the caller's environment gives it
# (GH_TOKEN, or gh's own login), exactly as the review's own reads do. With
# MRA_WHY_OFFLINE set, gh is never run: every read is `unavailable`, so only
# what the store already holds can answer.

# shellcheck shell=bash

_WHY_MAX_PAGES=100
_WHY_MAX_MENTIONS=20

_why_knowledge_dir() { printf '%s/.mra/knowledge/%s' "$HOME" "$1"; }

_why_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

_why_sha256() {
  { shasum -a 256 2>/dev/null || sha256sum; } | awk '{print $1}'
}

# gh's message for a failed call, one line, bounded.
# gh can print a `hint:` paragraph (indented continuation lines) before its
# error; that advice is dropped so the error itself is what gets recorded.
# The message is stored and quoted to the model, so a GitHub token or a
# bearer credential gh echoes is replaced before it is cut to length. A bearer
# value goes first and whole; an installation token (ghs_<app id>_<JWT>)
# holds dots and dashes.
_why_gh_error() {
  local msg
  msg=$(awk '/^hint:/ { skip = 1; next } skip && /^[ \t]/ { next } { skip = 0; print }' "$1" \
    | tr '\n' ' ' \
    | sed -E 's/([Bb][Ee][Aa][Rr][Ee][Rr]) +[A-Za-z0-9._~+\/=-]{16,}/\1 [redacted]/g; s/(gh[pousr]_|github_pat_)[A-Za-z0-9._-]{20,}/[redacted]/g' \
    | sed 's/  */ /g; s/ *$//')
  [[ -n "$msg" ]] || msg="gh exited $2"
  printf '%s' "${msg:0:300}"
}

_WHY_OFFLINE_ERROR="GitHub is not read here; only evidence captured earlier is used"

# _why_mktemp [-d]: a temporary file or directory under TMPDIR. macOS mktemp
# ignores TMPDIR without a template, and a caller that cleans up after an
# interruption (the review) relies on everything landing in its TMPDIR.
_why_mktemp() { mktemp "$@" "${TMPDIR:-/tmp}/mra-why.XXXXXX"; }

# A caller that bounds or shares work across several lookups (the review)
# sets these; `mra why` on its own leaves them unset.
#   MRA_WHY_REQUEST_LOG   a file that gets one line per request sent to GitHub
#   MRA_WHY_MAX_REQUESTS  no request is sent once the log holds this many
#   MRA_WHY_DEADLINE      epoch seconds: no request is sent after it, and one
#                         still running then is stopped
#   MRA_WHY_BUDGET_STOP   a file that gets "requests" or "seconds" when a
#                         request is refused or stopped by one of those limits
#   MRA_WHY_RUN_CACHE     a directory in which _why_memo keeps answers
_why_budget_stop() {
  [[ -z "${MRA_WHY_BUDGET_STOP:-}" ]] || printf '%s\n' "$1" > "$MRA_WHY_BUDGET_STOP"
  printf 'budget: no more GitHub %s for this lookup\n' "$1" >&2
}

# _why_gh <gh api args...>: `gh api` against github.com, within the budget
# above. The last argument is the request path, logged as the request.
_why_gh() {
  local left="" rc
  if [[ -n "${MRA_WHY_MAX_REQUESTS:-}" && -n "${MRA_WHY_REQUEST_LOG:-}" ]] \
     && (( $(wc -l < "$MRA_WHY_REQUEST_LOG") >= MRA_WHY_MAX_REQUESTS )); then
    _why_budget_stop requests; return 1
  fi
  if [[ -n "${MRA_WHY_DEADLINE:-}" ]]; then
    left=$(( MRA_WHY_DEADLINE - $(date +%s) ))
    (( left > 0 )) || { _why_budget_stop seconds; return 1; }
  fi
  [[ -z "${MRA_WHY_REQUEST_LOG:-}" ]] || printf '%s\n' "${!#}" >> "$MRA_WHY_REQUEST_LOG"
  # --hostname: only github.com origins are read, so GH_HOST must not send
  # these requests to another host whose answers would be stored as this one.
  [[ -n "$left" ]] || { gh api --hostname github.com "$@"; return; }
  _why_with_timeout "$left" gh api --hostname github.com "$@"; rc=$?
  (( rc == 124 )) && _why_budget_stop seconds
  return "$rc"
}

# _why_with_timeout <seconds> <command...>: the command's status, or 124 once
# <seconds> pass, after the command and every process it started are killed.
# macOS has no timeout(1); perl is on macOS and Linux alike. The command runs
# in its own process group so its children go with it, and a TERM or INT to
# this process is passed on to that group. Its output is relayed through perl
# until the last writer closes it: a child left in the background still holds
# it open, and the caller reading it would otherwise wait for that child, not
# for the deadline. Once the output ends, what is left of the group is killed.
# A reader that stops early ends it with status 141, as SIGPIPE would, and any
# other relay failure with 125, both after the group is killed. A process the
# command was starting when the group was killed can join it afterwards, so
# the group is killed until it is empty. Perl runs without the caller's
# PERL5OPT, PERL_UNICODE and PERLIO, which would decode the arguments or refuse
# raw reads; the command gets back the ones the caller exported, empty or not.
_why_with_timeout() {
  local drop=() keep=() v decl
  for v in PERL5OPT PERL_UNICODE PERLIO; do
    drop+=(-u "$v" -u "_WHY_KEEP_$v")
    decl=$(declare -p "$v" 2>/dev/null) || continue
    decl=${decl#declare }
    [[ "${decl%% *}" == *x* && -n "${!v+set}" ]] && keep+=("_WHY_KEEP_$v=${!v}")
  done
  env "${drop[@]}" ${keep[@]+"${keep[@]}"} perl -e '
    my $secs = shift;
    pipe(my $r, my $w) or exit 125;
    my $pid = fork;
    defined $pid or exit 125;
    if ($pid == 0) {
      close $r; setpgrp(0, 0); open(STDOUT, ">&", $w) or exit 127; close $w;
      for my $k (qw(PERL5OPT PERL_UNICODE PERLIO)) {
        $ENV{$k} = delete $ENV{"_WHY_KEEP_$k"} if exists $ENV{"_WHY_KEEP_$k"};
      }
      $SIG{PIPE} = "DEFAULT";
      exec @ARGV; exit 127;
    }
    close $w;
    setpgrp($pid, $pid);
    my $empty_group = sub {
      for (1 .. 200) {
        kill("KILL", -$pid) or last;
        select(undef, undef, undef, 0.005);
      }
    };
    my $stop = sub {
      kill "KILL", -$pid; kill "KILL", $pid; waitpid $pid, 0;
      $empty_group->(); exit $_[0];
    };
    $SIG{ALRM} = sub { $stop->(124) };
    $SIG{TERM} = sub { $stop->(143) };
    $SIG{INT} = sub { $stop->(130) };
    $SIG{PIPE} = "IGNORE";
    alarm $secs;
    eval {
      binmode $r or die; binmode STDOUT or die;
      while (1) {
        my $n = sysread($r, my $buf, 65536);
        next if !defined $n && $!{EINTR};
        defined $n or die;
        last if !$n;
        for (my $off = 0; $off < $n;) {
          my $m = syswrite(STDOUT, $buf, $n - $off, $off);
          next if !defined $m && $!{EINTR};
          defined $m or $stop->($!{EPIPE} ? 141 : 125);
          $off += $m;
        }
      }
      1;
    } or $stop->(125);
    waitpid $pid, 0;
    my $status = $?;
    alarm 0;
    $empty_group->();
    exit($status & 127 ? 128 + ($status & 127) : $status >> 8);
  ' "$@"
}

# _why_memo <key> <command...>: the command's output; with MRA_WHY_RUN_CACHE
# set, the first answer for <key> is kept there and reused.
_why_memo() {
  local key="$1" f
  shift
  [[ -n "${MRA_WHY_RUN_CACHE:-}" ]] || { "$@"; return; }
  f="$MRA_WHY_RUN_CACHE/$(printf '%s' "$key" | _why_sha256)"
  if [[ ! -f "$f" ]]; then
    "$@" > "$f.$$" || { rm -f "$f.$$"; return 1; }
    mv "$f.$$" "$f"
  fi
  cat "$f"
}

# _why_gh_object <api-path>: {status: complete, value} or {status: unavailable, error}.
_why_gh_object() {
  local path="$1" out err rc
  if [[ -n "${MRA_WHY_OFFLINE:-}" ]]; then
    jq -cn --arg e "$_WHY_OFFLINE_ERROR" '{status: "unavailable", error: $e}'; return 0
  fi
  err=$(_why_mktemp)
  out=$(_why_gh "$path" 2>"$err"); rc=$?
  if [[ $rc -eq 0 ]] && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$out"; then
    jq -c '{status: "complete", value: .}' <<<"$out"
  else
    jq -cn --arg e "$(_why_gh_error "$err" "$rc")" '{status: "unavailable", error: $e}'
  fi
  rm -f "$err"
}

# _why_gh_list <api-path>: every page of a list endpoint, merged.
#   {status: complete|partial|unavailable, items, pagesRead, missing?, error?}
# Pages are followed while GitHub's Link header names a next page. A failure on
# page 1 is `unavailable`; on a later page the pages already read are kept and
# the result is `partial`.
_why_gh_list() {
  local path="$1" sep='?' page=1 dir raw rc headers status="complete" missing="" error=""
  if [[ -n "${MRA_WHY_OFFLINE:-}" ]]; then
    jq -cn --arg e "$_WHY_OFFLINE_ERROR" '{status: "unavailable", items: [], pagesRead: 0, error: $e}'; return 0
  fi
  [[ "$path" == *\?* ]] && sep='&'
  dir=$(_why_mktemp -d)
  while :; do
    raw=$(_why_gh -i "${path}${sep}per_page=100&page=${page}" 2>"$dir/err"); rc=$?
    raw=${raw//$'\r'/}
    headers=${raw%%$'\n\n'*}
    if [[ $rc -ne 0 ]] || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"${raw#*$'\n\n'}"; then
      error=$(_why_gh_error "$dir/err" "$rc")
      [[ $rc -ne 0 ]] || error="page $page was not a JSON array"
      if (( page == 1 )); then
        status="unavailable"
      else
        status="partial"; missing="page $page and later were not read: $error"
      fi
      break
    fi
    printf '%s' "${raw#*$'\n\n'}" > "$dir/page-$(printf '%05d' "$page").json"
    grep -qi '^link:.*rel="next"' <<<"$headers" || break
    if (( page >= _WHY_MAX_PAGES )); then
      status="partial"; missing="stopped after $_WHY_MAX_PAGES pages"
      break
    fi
    page=$((page + 1))
  done
  local args=(--arg status "$status" --arg missing "$missing" --arg error "$error")
  if compgen -G "$dir/page-*.json" >/dev/null; then
    jq -cs "${args[@]}" '{status: $status, items: add, pagesRead: length}
      + (if $missing == "" then {} else {missing: $missing} end)' "$dir"/page-*.json
  else
    jq -cn "${args[@]}" '{status: $status, items: [], pagesRead: 0, error: $error}'
  fi
  rm -rf "$dir"
}

# _why_commit_prs <project> <slug> <sha>: the PR numbers GitHub links to a
# commit, as {status, numbers, error?, freshness?}. Only a complete answer is
# cached: a failure must be asked again, not remembered as "no PR". "No PR" is
# kept for a day (GitHub links a commit to a PR only once the PR exists and is
# indexed) and a found PR is re-checked after a week. When that re-check fails
# the cached PRs answer, marked `freshness: unverified`. A record names the
# repository it was asked of; one of another repository is a miss.
# Lookups are schema 2 since every request names github.com; earlier ones may
# have come from the host GH_HOST named and are asked again.
_WHY_NO_PR_MAX_AGE=86400
_WHY_PR_MAX_AGE=604800

_why_commit_prs() {
  local project="$1" slug="$2" sha="$3" cache res cached=""
  cache="$(_why_knowledge_dir "$project")/commit-prs/$sha.json"
  if [[ -f "$cache" ]]; then
    cached=$(jq -c --arg slug "$slug" --argjson none "$_WHY_NO_PR_MAX_AGE" --argjson some "$_WHY_PR_MAX_AGE" '
      select(.schema == 2 and (.numbers | type == "array") and ((.repo // "" | ascii_downcase) == ($slug | ascii_downcase)))
      | ((.fetchedAt | fromdateiso8601?) // 0) as $at
      | . + {expired: ((now - $at) > (if (.numbers | length) == 0 then $none else $some end))}' \
      "$cache" 2>/dev/null) || cached=""
  fi
  if [[ -n "$cached" ]] && [[ "$(jq -r .expired <<<"$cached")" == false ]]; then
    jq -c '{status: "complete", numbers}' <<<"$cached"
    return 0
  fi
  res=$(_why_gh_list "repos/$slug/commits/$sha/pulls")
  if [[ "$(jq -r .status <<<"$res")" == complete ]]; then
    jq -c --arg sha "$sha" --arg slug "$slug" --arg at "$(_why_now)" \
      '{schema: 2, sha: $sha, repo: $slug, fetchedAt: $at, numbers: [.items[].number]}' <<<"$res" \
      | _why_write_if_changed "$cache" || true
    jq -c '{status: "complete", numbers: [.items[].number]}' <<<"$res"
  elif [[ -n "$cached" ]] && [[ "$(jq '.numbers | length' <<<"$cached")" -gt 0 ]]; then
    jq -c --argjson r "$res" '{status: "complete", numbers,
      freshness: {status: "unverified", fetchedAt, error: ($r.error // $r.missing)}}' <<<"$cached"
  else
    jq -c '{status, error: (.error // .missing), numbers: []}' <<<"$res"
  fi
}

# _why_write_if_changed <file>: stdin to <file> through a rename, only when the
# bytes differ. Returns 0 when it wrote.
_why_write_if_changed() {
  local file="$1" tmp
  mkdir -p "$(dirname "$file")" && tmp=$(mktemp "$file.XXXXXX") || return 1
  cat > "$tmp" || { rm -f "$tmp"; return 1; }
  if [[ -f "$file" ]] && cmp -s "$tmp" "$file"; then
    rm -f "$tmp"; return 1
  fi
  mv "$tmp" "$file" || { rm -f "$tmp"; return 1; }
}
