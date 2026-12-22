#!/usr/bin/env bash
# One refutation pass over the findings — and only when there are findings.
#
# The debate strategy already carries this stage. Running the whole multi-agent
# path in production to reach it would be paying for a fleet to get one
# question asked, on reviews that mostly have nothing to ask it about: measured
# over 80 reviewed pull requests, 95 reviews produced 31 findings and 80 of the
# reviews produced none at all. The refutation's value comes entirely from
# there being something to refute, so it runs only then and costs nothing
# otherwise.
#
# What it is for: every one of the five reviews a human dismissed rested on a
# premise nobody had checked, and three of the five were the same invented
# decorator. lib/review-premise.sh catches the mechanically checkable half —
# a named symbol that is nowhere in the tree. This catches the rest: a claim
# that is coherent, cites nothing absent, and still is not supported by the
# diff in front of it.
#
# Two properties matter more than the filtering:
#   - it may REMOVE a finding, never ADD one. A refuter that introduces
#     findings is running a second review that nothing then checks.
#   - a broken pass keeps every original finding. Emptying a review because a
#     stage failed would be a worse failure than the noise it removes.

# Paths the sanitized snapshot leaves out (see _review_create_sanitized_snapshot
# in review-provider.sh): the files an attacker controls and a model might obey.
# The refuter cannot open them, so it cannot judge a finding about them.
_MRA_REFUTE_UNREADABLE_RE='(^|/)(CLAUDE\.md|AGENTS\.md|\.mcp\.json)$|(^|/)\.(claude|codex)(/|$)'

# The diff is context, not a finding source; a bound keeps one large change from
# turning a single yes/no pass into the most expensive call of the run.
_MRA_REFUTE_DIFF_MAX="${MRA_REVIEW_REFUTE_DIFF_MAX:-120000}"

# _review_refute_prompt <findings> [diff]
_review_refute_prompt() {
  local findings="$1" diff="${2:-}"
  cat <<HDR
## Adversarial verification

A prior reviewer reported the findings below on this diff. For EACH one, try
hard to REFUTE it: is it wrong, out of scope for this change, or not
substantiated by the actual diff and the code you can read?

Check the claims rather than judging them plausible. A finding that asserts an
existing convention, an API's behaviour, or what other code does is only
substantiated if you can find that in the repository.

The repository you can read is a snapshot of the commit under review. It
deliberately leaves out .claude/, .codex/, AGENTS.md, CLAUDE.md and .mcp.json,
so a file you cannot open there may still be part of the change. The diff below
is the change itself: a finding about something the diff adds or modifies is
substantiated by the diff. Never drop a finding only because you could not open
a file.

Keep ONLY the findings you can substantiate. Drop the rest. Do NOT introduce
issues of your own — anything you add here has been reviewed by nobody.

Reply with JSON only:
{"comments":[<the surviving findings, copied verbatim>]}

### Findings under refutation

$findings
HDR
  if [[ -n "$diff" ]]; then
    if [[ ${#diff} -gt $_MRA_REFUTE_DIFF_MAX ]]; then
      diff="${diff:0:$_MRA_REFUTE_DIFF_MAX}"$'\n'"[diff truncated at $_MRA_REFUTE_DIFF_MAX characters]"
    fi
    printf '\n### The diff under review\n\n%s\n' "$diff"
  fi
}

# _review_refute_findings <review-json> <project-dir> <provider> <model> <add-dirs> <turns> <system-prompt-file> [diff]
_review_refute_findings() {
  local review_json="$1" project_dir="$2" provider="${3:-claude}" model="${4:-}"
  local add_dirs="${5:-}" turns="${6:-6}" sys="${7:-}" diff="${8:-}"

  [[ "${MRA_REVIEW_REFUTE:-1}" != "0" ]] || { printf '%s' "$review_json"; return 0; }
  printf '%s' "$review_json" | jq -e . >/dev/null 2>&1 || { printf '%s' "$review_json"; return 0; }

  local n
  n=$(printf '%s' "$review_json" | jq '[.comments[]?] | length' 2>/dev/null) || n=0
  [[ "$n" -gt 0 ]] || { printf '%s' "$review_json"; return 0; }

  local findings prompt raw kept
  findings=$(printf '%s' "$review_json" | jq -r '
    [.comments[]? | "- [\(.severity // "?")] \(.path // "?"):\(.line // 0) — \(.body // "")"] | join("\n\n")
  ' 2>/dev/null) || { printf '%s' "$review_json"; return 0; }
  prompt=$(_review_refute_prompt "$findings" "$diff")

  raw=$(review_call_model refute "$provider" "$prompt" "$model" "$project_dir" "$add_dirs" "$turns" "$sys" 2>/dev/null) || raw=""

  # Anything we cannot read leaves the review exactly as it was. The `comments`
  # key must be PRESENT: `{"comments":[]}` is an answer meaning none survived,
  # while a reply that simply lacks the key answered nothing — and treating the
  # second as the first would empty a review on a malformed response.
  kept=$(printf '%s' "$raw" | sed -n '/{/,$p' \
    | jq -c '
        # A model asked to copy findings "verbatim" often copies the bullet text
        # it was shown ("[SEV] path:line — body") instead of the object. Both
        # name the same location; a string that names none is unreadable, and
        # one unreadable entry makes the whole reply unusable (every finding is
        # kept) rather than guessing.
        def loc: if type == "object" then {path, line}
          elif type == "string" then
            ((capture("^\\s*\\[[A-Za-z?]+\\]\\s+(?<path>.+?):(?<line>[0-9]+)\\s+—")
              | {path, line: (.line | tonumber)})
             // error("unreadable finding"))
          else error("unreadable finding") end;
        if has("comments") then [.comments[]? | loc] else empty end' 2>/dev/null) || kept=""
  [[ -n "$kept" && "$kept" != "null" ]] || {
    if declare -F log_warn >/dev/null 2>&1; then
      if declare -F _review_run_out_of_time >/dev/null 2>&1 && _review_run_out_of_time; then
        log_warn "this review's time limit ended before the refutation pass could finish — keeping all $n finding(s) unrefuted" "review" >&2
      else
        log_warn "refutation pass returned nothing usable — keeping all $n finding(s)" "review" >&2
      fi
    fi
    printf '%s' "$review_json"; return 0
  }

  # Intersect: the refuter chooses which of the ORIGINAL findings survive. A
  # location it invented is not one of them.
  local filtered after
  filtered=$(review_withdraw_comments "$review_json" refute \
    '.value as $c
     | (($c.path // "") | test($unreadable))
       or ($keep | any((.path == $c.path) and ((.line // 0) == ($c.line // 0))))' \
    --argjson keep "$kept" --arg unreadable "$_MRA_REFUTE_UNREADABLE_RE" 2>/dev/null) || { printf '%s' "$review_json"; return 0; }
  after=$(printf '%s' "$filtered" | jq '[.comments[]?] | length' 2>/dev/null) || after="$n"

  if [[ "$after" -lt "$n" ]] && declare -F log_warn >/dev/null 2>&1; then
    log_warn "refutation dropped $((n - after)) of $n finding(s) it could not substantiate against the diff" "review" >&2
  fi
  printf '%s' "$filtered"
}
