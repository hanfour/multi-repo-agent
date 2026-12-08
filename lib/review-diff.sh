#!/usr/bin/env bash
# Single source of truth for review diff acquisition.
# mode "working": working tree vs HEAD (staged + unstaged tracked changes; untracked excluded).
# mode "range"  : an explicit git range expression (e.g. "base...HEAD", "base...ref", "A..B").
#                 Any mode other than "working" is treated as a range expression.

# Paths whose CONTENT is not worth quoting into a review prompt: each is
# generated from something else that IS in the diff, so a reviewer reads the
# source and regenerates the artifact rather than reviewing the artifact.
#
# They also dominate the byte budget, and that budget is real. On 2026-08-14
# acme/nest-monorepo-2.0#892 sent codex 1,087,072 characters against its 1,048,576
# limit and the review died; pnpm-lock.yaml alone accounted for 465,442 of them
# — 46% of the diff for a file nobody reads. Omitting it puts the same PR at
# roughly 620,000, well inside the limit, without losing a line anyone would
# have reviewed.
#
# Override with MRA_REVIEW_GENERATED_GLOBS (newline-separated git glob
# pathspecs) for a repo whose generated set differs.
_review_generated_globs() {
  if [[ -n "${MRA_REVIEW_GENERATED_GLOBS:-}" ]]; then
    printf '%s\n' "$MRA_REVIEW_GENERATED_GLOBS"
    return 0
  fi
  cat <<'GLOBS'
**/package-lock.json
**/npm-shrinkwrap.json
**/pnpm-lock.yaml
**/yarn.lock
**/bun.lockb
**/composer.lock
**/Gemfile.lock
**/Cargo.lock
**/poetry.lock
**/uv.lock
**/Pipfile.lock
**/go.sum
**/*.min.js
**/*.min.css
**/*.map
GLOBS
}

# Emit the "these changed but are not quoted" account. Silence here would be
# worse than the bytes: a review that never mentions the lockfile reads as a
# review that saw no lockfile change.
_review_generated_summary() {
  local project_dir="$1"; shift
  local -a range=("$@")
  local -a include=() glob
  while IFS= read -r glob; do
    [[ -n "$glob" ]] && include+=(":(glob)$glob")
  done < <(_review_generated_globs)
  [[ ${#include[@]} -gt 0 ]] || return 0

  local numstat
  numstat=$(git -C "$project_dir" diff --numstat "${range[@]}" -- "${include[@]}" 2>/dev/null) || return 0
  [[ -n "$numstat" ]] || return 0

  printf '\n## Generated files — changed, content not quoted\n'
  printf 'These are derived from sources included above. Review the source; regenerate these.\n'
  local add del path
  while IFS=$'\t' read -r add del path; do
    [[ -n "$path" ]] || continue
    printf -- '- %s (+%s -%s)\n' "$path" "$add" "$del"
  done <<< "$numstat"
}

review_diff_text() {
  local project_dir="$1" mode="$2" arg="${3:-}"
  local -a range=()
  if [[ "$mode" == "working" ]]; then range=(HEAD); else range=("$arg"); fi

  # Escape hatch: a caller that genuinely wants every byte can ask for it.
  if [[ "${MRA_REVIEW_QUOTE_GENERATED:-}" == "1" ]]; then
    git -C "$project_dir" diff "${range[@]}" 2>/dev/null || echo ""
    return 0
  fi

  local -a exclude=() glob
  while IFS= read -r glob; do
    [[ -n "$glob" ]] && exclude+=(":(exclude,glob)$glob")
  done < <(_review_generated_globs)

  # git applies an exclude-only pathspec to the full result set, so no explicit
  # include is needed and none is added: a "." here would silently narrow the
  # diff to the cwd for a project_dir below the repo root.
  git -C "$project_dir" diff "${range[@]}" -- "${exclude[@]}" 2>/dev/null || echo ""
  _review_generated_summary "$project_dir" "${range[@]}"
}

# Added plus deleted lines of the diff review_diff_text quotes: the size a
# review's time budget is scaled from (lib/review-provider.sh). A generated
# file's content is not quoted, so its lines are not counted; a binary file has
# none. Fails when git cannot produce the diff, so that an unknown size is never
# read as a small one.
review_diff_changed_lines() {
  local project_dir="$1" mode="$2" arg="${3:-}" numstat
  local -a range=("$arg") exclude=() glob
  [[ "$mode" == "working" ]] && range=(HEAD)
  if [[ "${MRA_REVIEW_QUOTE_GENERATED:-}" != "1" ]]; then
    while IFS= read -r glob; do
      [[ -n "$glob" ]] && exclude+=(":(exclude,glob)$glob")
    done < <(_review_generated_globs)
  fi
  numstat=$(git -C "$project_dir" diff --no-ext-diff --no-textconv --numstat "${range[@]}" -- "${exclude[@]}" 2>/dev/null) || return 1
  printf '%s\n' "$numstat" | awk -F'\t' '$1 ~ /^[0-9]+$/ { total += $1 + $2 } END { printf "%d", total }'
}

# Whether <range> names commits in the project. review_project refuses one that
# does not, and the integration protocol asks the same question before any model
# runs.
review_range_resolves() {
  git -C "$1" rev-list "$2" -- >/dev/null 2>&1
}

# The changed-files list is a manifest, not a quote: it stays complete, so the
# model can always see that a generated file moved even when its content is
# summarised rather than shown.
#
# Fails when git fails. An empty list means "no changes" and nothing else: a
# listing that could not be read (a partial clone whose lazy fetch of a tree
# timed out) used to come back empty, and callers took it for an empty diff.
#
# Names are printed as themselves: by default git prints a non-ASCII name as
# "app/\344\275\277.rb", which no suffix or module-path match recognises.
review_diff_files() {
  local project_dir="$1" mode="$2" arg="${3:-}"
  local -a range=("$arg")
  [[ "$mode" == "working" ]] && range=(HEAD)
  git -C "$project_dir" -c core.quotepath=false \
    diff --no-ext-diff --no-textconv --name-only "${range[@]}" 2>/dev/null
}

# The commit a review's diff ends at, whose tree a review reads. Prints nothing
# when the diff ends at the working tree, and fails when git cannot say.
#
# git rev-parse lists the commits a range names, excluded ones prefixed with ^,
# and git diff compares according to that list, so the end is read from it:
#   any excluded commit        the first listed one (A..B, A...B, A.., C^!, C^-)
#   one commit, none excluded  the working tree (C, HEAD^{/fix..}, a root's C^!)
#   two commits, none excluded the second (M^@ for a two-parent merge M)
# Anything else, or a list git cannot produce, fails.
review_diff_head() {
  local project_dir="$1" mode="$2" arg="${3:-}" listed
  [[ "$mode" == working ]] && return 0
  listed=$(git -C "$project_dir" rev-parse "$arg" -- 2>/dev/null) || return 1
  printf '%s\n' "$listed" | awk '
    $0 == "--" { next }
    /^\^[0-9a-f]+$/ { excluded++; next }
    /^[0-9a-f]+$/ { commit[++count] = $0; next }
    { unknown = 1 }
    END {
      if (unknown || count == 0) exit 1
      if (excluded) printf "%s", commit[1]
      else if (count == 2) printf "%s", commit[2]
      else if (count != 1) exit 1
    }'
}

# The commit a review's diff starts from: its old side, where the lines it
# modifies or deletes were read. Read from the same rev-parse list as
# review_diff_head: the first excluded commit when there is one (A for A..B,
# the merge base for A...B, C^ for C^!), otherwise the first listed commit
# (C diffed against the working tree, the first parent for M^@). For a
# working-tree review it is HEAD. Fails when git cannot say.
review_diff_base() {
  local project_dir="$1" mode="$2" arg="${3:-}" listed
  if [[ "$mode" == working ]]; then
    git -C "$project_dir" rev-parse --verify --quiet 'HEAD^{commit}'
    return
  fi
  listed=$(git -C "$project_dir" rev-parse "$arg" -- 2>/dev/null) || return 1
  printf '%s\n' "$listed" | awk '
    $0 == "--" { next }
    /^\^[0-9a-f]+$/ { if (!excluded) excluded = substr($0, 2); next }
    /^[0-9a-f]+$/ { commit[++count] = $0; next }
    { unknown = 1 }
    END {
      if (unknown || count == 0) exit 1
      if (excluded != "") printf "%s", excluded
      else if (count <= 2) printf "%s", commit[1]
      else exit 1
    }'
}
