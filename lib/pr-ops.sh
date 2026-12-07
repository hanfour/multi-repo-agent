#!/usr/bin/env bash
# Cross-repo PR operations (writes / gh). Pure ordering + per-repo PR + workspace driver.

# GitHub computes a PR's mergeability lazily and answers UNKNOWN until it has,
# typically for a few seconds after a push or after a dependency merged.
MERGEABLE_POLL_ATTEMPTS="${MERGEABLE_POLL_ATTEMPTS:-4}"
MERGEABLE_POLL_INTERVAL="${MERGEABLE_POLL_INTERVAL:-5}"

# Every per-repo outcome of `branch pr` and `branch merge`, and whether it is an
# acceptable end state for that repo. A false one makes the command exit 1.
_branch_outcome_ok() {
  case "$1" in
    opened|exists|would_open|merged|would_merge \
    |skipped_detached|skipped_on_base|skipped_no_commits|no_pr|pr_not_open) return 0 ;;
    base_not_found|push_failed|not_published|create_failed \
    |not_mergeable|mergeability_unknown|ci_pending|ci_failed|ci_none|ci_error|ci_timeout \
    |merge_failed|not_reached) return 1 ;;
  esac
  log_error "internal: unknown branch outcome '$1'" "branch"
  return 1
}

# Record one repo's outcome as "repo<TAB>action<TAB>ok" to BRANCH_RESULT_FILE
# (when set), and return its ok status, so the record and the return code
# cannot disagree. A file, not a variable, so records survive subshells.
_branch_outcome() {
  local repo="$1" action="$2" ok=true
  _branch_outcome_ok "$action" || ok=false
  [[ -z "${BRANCH_RESULT_FILE:-}" ]] || printf '%s\t%s\t%s\n' "$repo" "$action" "$ok" >> "$BRANCH_RESULT_FILE"
  [[ "$ok" == "true" ]]
}

# Order the given repos dependency-first (Kahn best-effort) within the set.
# Args: graph_file repo...  -> prints ordered repo names, one per line.
order_repos_by_deps() {
  local graph_file="$1"; shift
  local allset=" $* "
  local remaining=("$@") ordered=() ordered_str=" "
  while [[ ${#remaining[@]} -gt 0 ]]; do
    local ready=() notready=() r dep blocked
    for r in "${remaining[@]}"; do
      blocked=false
      while IFS= read -r dep; do
        [[ -z "$dep" ]] && continue
        # blocked if an in-set dependency is not yet ordered
        if [[ "$allset" == *" $dep "* && "$ordered_str" != *" $dep "* ]]; then
          blocked=true; break
        fi
      done < <(get_project_deps "$r" "$graph_file")
      if [[ "$blocked" == "true" ]]; then notready+=("$r"); else ready+=("$r"); fi
    done
    if [[ ${#ready[@]} -eq 0 ]]; then
      log_warn "branch pr: cannot fully order by deps (cycle?), using given order for: ${remaining[*]}" "branch"
      for r in "${remaining[@]}"; do ordered+=("$r"); done
      break
    fi
    for r in $(printf '%s\n' "${ready[@]}" | sort); do
      ordered+=("$r"); ordered_str="$ordered_str$r "
    done
    remaining=(${notready[@]+"${notready[@]}"})
  done
  [[ ${#ordered[@]} -gt 0 ]] && printf '%s\n' "${ordered[@]}"
  return 0
}

# Validate an explicit repo subset against the workspace: each name must pass
# validate_repo_name and resolve to a non-skipped git repo. Reports ALL failures,
# returns non-zero if any. Side-effect-free (no gh, no writes) so the dispatch can
# call it before the gh-auth preflight.
validate_repo_subset() {
  local workspace="$1"; shift
  local failed=0 r dir
  for r in "$@"; do
    if ! validate_repo_name "$r"; then
      log_error "invalid repo name: '$r'" "branch"; failed=$((failed+1)); continue
    fi
    dir="$workspace/$r"
    if should_skip_dir "$dir"; then
      log_error "$r: not a git repo" "branch"; failed=$((failed+1)); continue
    fi
  done
  [[ "$failed" -gt 0 ]] && return 1
  return 0
}

# Advisory warning: for each repo in the subset, if it depends (per the dep graph)
# on a repo that is itself on a feature branch but NOT in the subset, warn (the
# PR/merge order may be incomplete). Pure logging — never changes control flow.
# Signature: warn_excluded_feature_deps workspace graph_file subset...
# Called by pr_workspace / merge_workspace in subset mode (Phase 9 Tasks 3–4).
warn_excluded_feature_deps() {
  local workspace="$1" graph_file="$2"; shift 2
  local subset=("$@")
  local subset_str=" ${subset[*]} "
  local r dep ddir dbr ddef
  for r in ${subset[@]+"${subset[@]}"}; do
    while IFS= read -r dep; do
      [[ -z "$dep" ]] && continue
      [[ "$subset_str" == *" $dep "* ]] && continue   # dep is in the subset — fine
      ddir="$workspace/$dep"
      [[ -d "$ddir" ]] || continue
      should_skip_dir "$ddir" && continue
      dbr=$(git -C "$ddir" symbolic-ref --short -q HEAD 2>/dev/null || echo "(detached)")
      ddef=$(get_default_branch "$ddir")
      if [[ "$dbr" != "(detached)" && "$dbr" != "$ddef" ]]; then
        log_warn "$r: depends on '$dep' (on feature branch '$dbr', not in selected subset) — PR/merge order may be incomplete" "branch"
      fi
    done < <(get_project_deps "$r" "$graph_file")
  done
}

# Open a PR for one repo. base="" -> repo's default branch. dry_run="true" -> preview only.
# Skips detached/on-base/no-commits-vs-base. Pushes via push_repo (never force), then
# verifies the branch is fully published before opening. Existing PR -> report URL (not a failure).
# A base that does not exist, or a branch the push did not fully publish, is a failure.
pr_repo() {
  local repo_dir="$1" base="$2" dry_run="${3:-false}"
  local repo_name; repo_name=$(basename "$repo_dir")
  should_skip_dir "$repo_dir" && return 0

  local branch; branch=$(git -C "$repo_dir" symbolic-ref --short -q HEAD 2>/dev/null || echo "(detached)")
  local base_ref="$base"
  if [[ -z "$base_ref" ]]; then base_ref=$(get_default_branch "$repo_dir"); fi

  if [[ "$branch" == "(detached)" ]]; then
    log_warn "$repo_name: detached HEAD — skipping" "branch"; _branch_outcome "$repo_name" skipped_detached; return
  fi
  if [[ "$branch" == "$base_ref" ]]; then
    log_warn "$repo_name: on base branch '$base_ref' — skipping" "branch"; _branch_outcome "$repo_name" skipped_on_base; return
  fi

  if ! git -C "$repo_dir" rev-parse --verify --quiet "$base_ref" >/dev/null 2>&1 \
     && ! git -C "$repo_dir" rev-parse --verify --quiet "origin/$base_ref" >/dev/null 2>&1; then
    log_error "$repo_name: base '$base_ref' not found" "branch"; _branch_outcome "$repo_name" base_not_found; return
  fi

  local count
  count=$(git -C "$repo_dir" rev-list --count "${base_ref}..${branch}" 2>/dev/null || echo 0)
  if [[ "${count:-0}" -eq 0 ]]; then
    log_info "$repo_name: no commits vs $base_ref — nothing to PR, skipping" "branch"; _branch_outcome "$repo_name" skipped_no_commits; return
  fi

  if [[ "$dry_run" == "true" ]]; then
    log_info "$repo_name: would open PR: $branch → $base_ref" "branch"; _branch_outcome "$repo_name" would_open; return
  fi

  if ! push_repo "$repo_dir" false; then
    log_error "$repo_name: push failed — not opening PR" "branch"; _branch_outcome "$repo_name" push_failed; return
  fi
  # verify branch fully published (guards against behind/diverged push-skip)
  local lref rref
  lref=$(git -C "$repo_dir" rev-parse "$branch" 2>/dev/null || echo "L")
  rref=$(git -C "$repo_dir" rev-parse "origin/$branch" 2>/dev/null || echo "R")
  if [[ "$lref" != "$rref" ]]; then
    log_error "$repo_name: branch not fully published (behind/diverged) — not opening PR" "branch"; _branch_outcome "$repo_name" not_published; return
  fi

  local existing
  existing=$(cd "$repo_dir" && gh pr view "$branch" --json url --jq '.url' 2>/dev/null || echo "")
  if [[ -n "$existing" ]]; then
    log_success "$repo_name: PR already exists: $existing" "branch"; _branch_outcome "$repo_name" exists; return
  fi
  local url title body
  title=$(_pr_fill_title "$repo_dir" "$base_ref" "$branch" "$count")
  body=$(_pr_fill_body "$repo_dir" "$base_ref" "$branch" "$count")
  if url=$(cd "$repo_dir" && gh pr create --base "$base_ref" --head "$branch" --title "$title" --body "$body" 2>/dev/null); then
    log_success "$repo_name: opened PR: $url" "branch"; _branch_outcome "$repo_name" opened; return
  fi
  log_error "$repo_name: gh pr create failed" "branch"; _branch_outcome "$repo_name" create_failed
}

# The title and body that --fill would give, built here so the body can say it was
# assembled by mra: one commit gives its subject and body; several give the
# branch name and a list of their subjects. The hidden marker tells `mra why`
# not to quote the body as a person's reason; the commits keep their own origin.
_pr_fill_title() {
  if [[ "$4" -eq 1 ]]; then git -C "$1" log -1 --format=%s "$3"; else printf '%s' "$3"; fi
}
_pr_fill_body() {
  local text
  if [[ "$4" -eq 1 ]]; then
    text=$(git -C "$1" log -1 --format=%b "$3")
  else
    text=$(git -C "$1" log --reverse --format='- %s' "$2..$3")
  fi
  printf '%s<!-- mra:pr-fill -->\n' "${text:+$text$'\n\n'}"
}

# Log why the CI gate stopped a merge and record it. state: pending | timeout |
# failed | none | error (see pr_ci_state / wait_for_pr_checks).
_merge_ci_stop() {
  local repo_name="$1" number="$2" state="$3" timeout="${4:-}"
  case "$state" in
    pending) log_error "$repo_name: PR #$number CI still running — stopping (re-run with --wait-ci to wait for it)" "branch" ;;
    timeout) log_error "$repo_name: PR #$number CI did not finish within ${timeout}s — stopping" "branch" ;;
    failed)  log_error "$repo_name: PR #$number CI failed — stopping" "branch" ;;
    none)    log_error "$repo_name: PR #$number has no CI checks reported — stopping" "branch" ;;
    *)       log_error "$repo_name: PR #$number CI status could not be read — stopping" "branch"; state=error ;;
  esac
  _branch_outcome "$repo_name" "ci_$state"
}

# Merge one repo's open PR (for its current feature branch), gated on mergeable + CI.
# strategy: merge|squash|rebase. dry_run="true" previews only.
# ci_wait_timeout: empty (default) -> one-shot CI read; non-empty -> poll via wait_for_pr_checks.
# Records one outcome (see _branch_outcome_ok). Returns 0 on success/skip; non-zero
# when a PR exists but cannot merge or the merge fails (stop signal).
merge_repo() {
  local repo_dir="$1" strategy="${2:-merge}" dry_run="${3:-false}" delete_branch="${4:-false}" ci_wait_timeout="${5:-}"
  local repo_name; repo_name=$(basename "$repo_dir")
  should_skip_dir "$repo_dir" && return 0

  local branch; branch=$(git -C "$repo_dir" symbolic-ref --short -q HEAD 2>/dev/null || echo "(detached)")
  if [[ "$branch" == "(detached)" ]]; then
    log_warn "$repo_name: detached HEAD — skipping" "branch"; _branch_outcome "$repo_name" skipped_detached; return
  fi
  local def; def=$(get_default_branch "$repo_dir")
  if [[ "$branch" == "$def" ]]; then
    log_warn "$repo_name: on default branch '$def' — skipping" "branch"; _branch_outcome "$repo_name" skipped_on_base; return
  fi

  local pr_json
  pr_json=$(cd "$repo_dir" && gh pr view "$branch" --json number,state,mergeable 2>/dev/null || echo "")
  if [[ -z "$pr_json" ]]; then
    log_info "$repo_name: no open PR for '$branch' — skipping" "branch"; _branch_outcome "$repo_name" no_pr; return
  fi
  local state number mergeable
  state=$(printf '%s' "$pr_json" | jq -r '.state' 2>/dev/null)
  number=$(printf '%s' "$pr_json" | jq -r '.number' 2>/dev/null)
  mergeable=$(printf '%s' "$pr_json" | jq -r '.mergeable' 2>/dev/null)

  if [[ "$state" != "OPEN" ]]; then
    log_info "$repo_name: PR #$number not open ($state) — skipping" "branch"; _branch_outcome "$repo_name" pr_not_open; return
  fi
  local attempt=1
  while [[ "$mergeable" == "UNKNOWN" && "$attempt" -lt "$MERGEABLE_POLL_ATTEMPTS" ]]; do
    log_info "$repo_name: PR #$number mergeability not computed yet — asking again in ${MERGEABLE_POLL_INTERVAL}s" "branch"
    sleep "$MERGEABLE_POLL_INTERVAL"
    attempt=$((attempt + 1))
    if pr_json=$(cd "$repo_dir" && gh pr view "$branch" --json mergeable 2>/dev/null) && [[ -n "$pr_json" ]]; then
      mergeable=$(printf '%s' "$pr_json" | jq -r '.mergeable' 2>/dev/null)
    fi
  done
  case "$mergeable" in
    MERGEABLE) ;;
    UNKNOWN)
      log_error "$repo_name: PR #$number mergeability still not computed after $attempt checks — stopping; re-run shortly" "branch"
      _branch_outcome "$repo_name" mergeability_unknown; return ;;
    *)
      log_error "$repo_name: PR #$number not mergeable ($mergeable) — stopping" "branch"
      _branch_outcome "$repo_name" not_mergeable; return ;;
  esac

  # CI gate: poll when ci_wait_timeout is set (and not dry-run), else one read.
  # Dry-run with a wait skips polling — it is previewed below.
  if [[ -n "$ci_wait_timeout" ]]; then
    if [[ "$dry_run" != "true" ]]; then
      local crc=0
      wait_for_pr_checks "$repo_dir" "$branch" "$ci_wait_timeout" || crc=$?
      case "$crc" in
        0) ;;
        1) _merge_ci_stop "$repo_name" "$number" failed; return ;;
        2) _merge_ci_stop "$repo_name" "$number" timeout "$ci_wait_timeout"; return ;;
        3) _merge_ci_stop "$repo_name" "$number" none; return ;;
        *) _merge_ci_stop "$repo_name" "$number" error; return ;;
      esac
    fi
  else
    local ci; ci=$(pr_ci_state "$repo_dir" "$branch")
    if [[ "$ci" != "pass" ]]; then
      _merge_ci_stop "$repo_name" "$number" "$ci"; return
    fi
  fi

  local del_note=""
  local merge_args=(--"$strategy")
  if [[ "$delete_branch" == "true" ]]; then del_note=" (+delete-branch)"; merge_args+=(--delete-branch); fi

  if [[ "$dry_run" == "true" ]]; then
    if [[ -n "$ci_wait_timeout" ]]; then
      log_info "$repo_name: would wait for CI (timeout ${ci_wait_timeout}s) then merge PR #$number ($strategy)$del_note" "branch"
    else
      log_info "$repo_name: would merge PR #$number ($strategy)$del_note" "branch"
    fi
    _branch_outcome "$repo_name" would_merge; return
  fi
  if (cd "$repo_dir" && gh pr merge "$branch" "${merge_args[@]}" >/dev/null 2>&1); then
    log_success "$repo_name: merged PR #$number ($strategy)$del_note" "branch"; _branch_outcome "$repo_name" merged; return
  fi
  log_error "$repo_name: gh pr merge failed for PR #$number" "branch"; _branch_outcome "$repo_name" merge_failed
}

# After a stop: record every repo not reached, and say what merged, where the
# run stopped and why, and what was not reached. Reads the outcome records.
# Args: results_file stopped_repo not_reached_repo...
_merge_report_stop() {
  local results="$1" stopped="$2"; shift 2
  local r why merged
  for r in "$@"; do _branch_outcome "$r" not_reached || true; done
  why=$(awk -F'\t' -v r="$stopped" '$1 == r { a = $2 } END { print a }' "$results")
  merged=$(awk -F'\t' '$2 == "merged" { printf "%s%s", sep, $1; sep = " " }' "$results")
  log_error "merge stopped at $stopped (${why:-unknown})" "branch"
  log_info "merged: ${merged:-none}" "branch"
  log_info "not reached: ${*:-none}" "branch"
}

# Merge open PRs across feature-branch repos in dependency order (deps first).
# Optional trailing repo names restrict to that subset (default-branch repos in
# the subset are skipped with info; excluded feature-branch deps trigger a warning).
# No subset args = full-workspace scan (unchanged). Stop-on-first-failure.
# A non-empty ci_wait_timeout (5th arg) is threaded to merge_repo to poll CI.
merge_workspace() {
  local workspace="$1" strategy="${2:-merge}" dry_run="${3:-false}" delete_branch="${4:-false}" ci_wait_timeout="${5:-}"
  local subset=("${@:6}")
  local graph_file; graph_file=$(get_dep_graph_path "$workspace")

  # Names to consider: explicit subset, or every workspace git repo.
  local consider=() dir name
  if [[ ${#subset[@]} -gt 0 ]]; then
    consider=("${subset[@]}")
  else
    for dir in "$workspace"/*/; do
      [[ ! -d "$dir" ]] && continue
      name=$(basename "$dir")
      [[ "$name" == .* ]] && continue
      should_skip_dir "$dir" && continue
      consider+=("$name")
    done
  fi

  # Keep only feature-branch repos; in subset mode, info/warn-skip the rest.
  local candidates=() br def
  for name in ${consider[@]+"${consider[@]}"}; do
    dir="$workspace/$name"
    should_skip_dir "$dir" && continue   # in subset mode, guards a named dir that isn't a git repo
    br=$(git -C "$dir" symbolic-ref --short -q HEAD 2>/dev/null || echo "(detached)")
    def=$(get_default_branch "$dir")
    if [[ "$br" != "(detached)" && "$br" != "$def" ]]; then
      candidates+=("$name")
    elif [[ "$br" == "(detached)" ]]; then
      [[ ${#subset[@]} -gt 0 ]] && log_warn "$name: detached HEAD — nothing to merge, skipping" "branch"
      _branch_outcome "$name" skipped_detached
    else
      [[ ${#subset[@]} -gt 0 ]] && log_info "$name: on default branch '$def' — nothing to merge, skipping" "branch"
      _branch_outcome "$name" skipped_on_base
    fi
  done

  if [[ ${#candidates[@]} -eq 0 ]]; then
    log_info "no feature-branch repos to merge" "branch"; return 0
  fi

  if [[ ${#subset[@]} -gt 0 ]]; then
    warn_excluded_feature_deps "$workspace" "$graph_file" "${candidates[@]}"
  fi

  local ordered=() r
  while IFS= read -r r; do
    [[ -n "$r" ]] && ordered+=("$r")
  done < <(order_repos_by_deps "$graph_file" "${candidates[@]}")
  # The stop report reads the outcome records, so keep them even when the
  # caller did not ask for them.
  local own_results=""
  [[ -n "${BRANCH_RESULT_FILE:-}" ]] || own_results=$(mktemp)
  local BRANCH_RESULT_FILE="${BRANCH_RESULT_FILE:-$own_results}"
  local i rc=0
  for ((i = 0; i < ${#ordered[@]}; i++)); do
    if ! merge_repo "$workspace/${ordered[$i]}" "$strategy" "$dry_run" "$delete_branch" "$ci_wait_timeout"; then
      _merge_report_stop "$BRANCH_RESULT_FILE" "${ordered[$i]}" "${ordered[@]:i+1}"
      rc=1; break
    fi
  done
  [[ -z "$own_results" ]] || rm -f "$own_results"
  return "$rc"
}

# Open PRs across feature-branch repos in dependency order. Optional trailing
# repo names restrict the operation to that subset (default-branch repos in the
# subset are skipped with info; excluded feature-branch deps trigger a warning).
# No subset args = full-workspace scan (unchanged). Returns non-zero if any
# repo's outcome is a failure (see _branch_outcome_ok).
pr_workspace() {
  local workspace="$1" base="$2" dry_run="${3:-false}"
  local subset=("${@:4}")
  local graph_file; graph_file=$(get_dep_graph_path "$workspace")

  # Names to consider: explicit subset, or every workspace git repo.
  local consider=() dir name
  if [[ ${#subset[@]} -gt 0 ]]; then
    consider=("${subset[@]}")
  else
    for dir in "$workspace"/*/; do
      [[ ! -d "$dir" ]] && continue
      name=$(basename "$dir")
      [[ "$name" == .* ]] && continue
      should_skip_dir "$dir" && continue
      consider+=("$name")
    done
  fi

  # Keep only feature-branch repos; in subset mode, info-skip default-branch ones.
  local candidates=() br base_ref
  for name in ${consider[@]+"${consider[@]}"}; do
    dir="$workspace/$name"
    should_skip_dir "$dir" && continue   # in subset mode, guards a named dir that isn't a git repo
    br=$(git -C "$dir" symbolic-ref --short -q HEAD 2>/dev/null || echo "(detached)")
    base_ref="$base"
    [[ -z "$base_ref" ]] && base_ref=$(get_default_branch "$dir")
    if [[ "$br" != "(detached)" && "$br" != "$base_ref" ]]; then
      candidates+=("$name")
    elif [[ "$br" == "(detached)" ]]; then
      [[ ${#subset[@]} -gt 0 ]] && log_warn "$name: detached HEAD — nothing to PR, skipping" "branch"
      _branch_outcome "$name" skipped_detached
    else
      [[ ${#subset[@]} -gt 0 ]] && log_info "$name: on base branch '$base_ref' — nothing to PR, skipping" "branch"
      _branch_outcome "$name" skipped_on_base
    fi
  done

  if [[ ${#candidates[@]} -eq 0 ]]; then
    log_info "no feature-branch repos to PR" "branch"; return 0
  fi

  if [[ ${#subset[@]} -gt 0 ]]; then
    warn_excluded_feature_deps "$workspace" "$graph_file" "${candidates[@]}"
  fi

  local ordered=() failed=0 r
  while IFS= read -r r; do
    [[ -n "$r" ]] && ordered+=("$r")
  done < <(order_repos_by_deps "$graph_file" "${candidates[@]}")
  for r in "${ordered[@]}"; do
    if ! pr_repo "$workspace/$r" "$base" "$dry_run"; then failed=$((failed+1)); fi
  done
  [[ "$failed" -gt 0 ]] && return 1
  return 0
}
