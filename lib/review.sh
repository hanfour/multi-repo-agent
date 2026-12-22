#!/usr/bin/env bash
# mra review: context-aware code review
#
# Usage:
#   mra review <project>              Terminal output (current branch vs main)
#   mra review <project> --pr <N>     Inline review on GitHub PR
#   mra review <project> --base <ref> Compare against specific branch
#   mra review <project> --no-debate  Skip debate, single-pass review

# review.sh is also sourced directly by focused unit tests. Production loads
# review-provider.sh first, but keep the credential boundary available when it
# is not present in the caller's source order.
if ! declare -F _review_without_github_credentials >/dev/null 2>&1; then
  _review_without_github_credentials() {
    (
      unset GH_TOKEN GITHUB_TOKEN
      "$@"
    )
  }
fi
if ! declare -F _review_file_owner_uid >/dev/null 2>&1; then
  _review_file_owner_uid() {
    local uid
    uid=$(stat -c '%u' "$1" 2>/dev/null || true)
    if [[ "$uid" =~ ^[0-9]+$ ]]; then
      printf '%s\n' "$uid"
      return 0
    fi
    uid=$(stat -f '%u' "$1" 2>/dev/null || true)
    if [[ "$uid" =~ ^[0-9]+$ ]]; then
      printf '%s\n' "$uid"
      return 0
    fi
    return 1
  }
fi

# review_project() 一路上有不少 log_progress／log_info／log_warn，這三個預設
# 就是印到 stdout(lib/colors.sh 只有 log_error 走 stderr，理由是 caller 常把
# 函式的 stdout 當回傳值接住，錯誤訊息混進去會被悄悄吞掉)。這在終端機模式下
# 沒問題，人本來就會同時看到進度跟結果；但 MRA_REVIEW_EMIT_JSON=1 時，
# review_project 的 stdout 要被呼叫端(scripts/backtest-review-adapter.sh)直接
# 當合法 JSON 餵給 jq，這些進度訊息一旦混進 review_json 前面，jq 解析必炸。
#
# 用法：_review_maybe_stderr_log log_info "訊息" "review"。旗標開啟時轉呼叫
# stderr 版本，旗標關閉(預設)時原封不動呼叫原本的 log_* 函式，行為不變。
_review_maybe_stderr_log() {
  local fn="$1"; shift
  if [[ "${MRA_REVIEW_EMIT_JSON:-}" == "1" ]]; then
    "$fn" "$@" >&2
  else
    "$fn" "$@"
  fi
}

review_project() {
  local workspace="$1"
  shift
  local project="" pr_number="" base_ref="" model="" model_arg_provided=false
  local debate=true force_strategy="" working=false range_arg="" head_arg="" provider_arg=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --pr)
        if [[ $# -lt 2 ]]; then log_error "--pr requires a PR number" "review"; return 1; fi
        pr_number="$2"; shift 2 ;;
      --base)
        if [[ $# -lt 2 ]]; then log_error "--base requires a ref" "review"; return 1; fi
        base_ref="$2"; shift 2 ;;
      --model)
        if [[ $# -lt 2 ]]; then log_error "--model requires a value" "review"; return 1; fi
        model="$2"; model_arg_provided=true; shift 2 ;;
      --provider)
        if [[ $# -lt 2 ]]; then log_error "--provider requires claude|codex|fallback|dual" "review"; return 1; fi
        provider_arg="$2"; shift 2 ;;
      --no-debate)
        debate=false; shift ;;
      --strategy)
        if [[ $# -lt 2 ]]; then log_error "--strategy requires light|standard|debate" "review"; return 1; fi
        case "$2" in
          light|standard|debate) ;;
          *) log_error "--strategy must be light|standard|debate, got: $2" "review"; return 1 ;;
        esac
        force_strategy="$2"; shift 2 ;;
      --working)
        working=true; shift ;;
      --range)
        if [[ $# -lt 2 ]]; then log_error "--range requires a range (e.g. A..B)" "review"; return 1; fi
        range_arg="$2"; shift 2 ;;
      --head)
        if [[ $# -lt 2 ]]; then log_error "--head requires a ref" "review"; return 1; fi
        head_arg="$2"; shift 2 ;;
      -*)
        log_error "unknown option: $1" "review"; return 1 ;;
      *)
        project="$1"; shift ;;
    esac
  done

  if [[ -z "$project" ]]; then
    log_error "review: no project given" "review"
    return 1
  fi

  if [[ "$working" == "true" ]]; then
    if [[ "${MRA_REVIEW_PERSONAS:-false}" == "true" ]]; then
      log_error "--working cannot be combined with --personas (Phase 0: single-pass only)" "review"
      return 1
    fi
    if [[ "$force_strategy" == "debate" ]]; then
      log_error "--working cannot be combined with --strategy debate (Phase 0: single-pass only)" "review"
      return 1
    fi
    if [[ -n "$pr_number" ]]; then
      log_error "review: --working cannot be combined with --pr (working-tree changes have no PR line mapping)" "review"
      return 1
    fi
    debate=false   # force light/standard single-pass
  fi

  if [[ -n "$range_arg" && -n "$head_arg" ]]; then
    log_error "review: --range and --head are mutually exclusive" "review"; return 1
  fi
  if [[ ( -n "$range_arg" || -n "$head_arg" ) && -n "$pr_number" ]]; then
    log_error "review: --range/--head cannot be combined with --pr" "review"; return 1
  fi
  if [[ ( -n "$range_arg" || -n "$head_arg" ) && "$working" == "true" ]]; then
    log_error "review: --range/--head cannot be combined with --working" "review"; return 1
  fi

  local review_personas_flag="${MRA_REVIEW_PERSONAS:-false}"

  local review_provider
  review_provider=$(review_provider_effective "$provider_arg") || return 1

  local project_dir
  project_dir=$(resolve_project_dir "$workspace" "$project") || return 1

  model=$(review_provider_effective_model "$review_provider" "$model" "$model_arg_provided")

  local graph_file="$workspace/.collab/dep-graph.json"

  # --- Resolve base ref ---
  if [[ -z "$base_ref" ]]; then
    if [[ -n "$pr_number" ]]; then
      base_ref=$(resolve_pr_base "$project_dir" "$pr_number")
    else
      base_ref=$(git -C "$project_dir" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's|refs/remotes/origin/||' || echo "main")
    fi
  fi

  # --- Get project metadata from dep-graph ---
  local project_type="unknown" consumers="" deps=""
  if [[ -f "$graph_file" ]]; then
    project_type=$(jq -r --arg p "$project" '.projects[$p].type // "unknown"' "$graph_file" 2>/dev/null)
    consumers=$(jq -r --arg p "$project" '.projects[$p].consumedBy // [] | join(" ")' "$graph_file" 2>/dev/null)
    deps=$(jq -r --arg p "$project" '[.projects[$p].deps // {} | to_entries[].value[]] | unique | join(" ")' "$graph_file" 2>/dev/null)
  fi
  [[ "$project_type" == "null" ]] && project_type="unknown"

  # --- Resolve base ref for git operations ---
  local resolved_base="$base_ref"
  if [[ -d "$project_dir/.git" ]]; then
    if ! git -C "$project_dir" rev-parse --verify "$base_ref" &>/dev/null; then
      if git -C "$project_dir" rev-parse --verify "origin/$base_ref" &>/dev/null; then
        resolved_base="origin/$base_ref"
      fi
    fi
  fi

  # --- For --pr, the checkout MUST be the PR head -----------------------------
  # The range below is "<base>...HEAD", so reviewing a PR from a checkout that
  # is not its head reviews whatever that checkout happens to contain. Observed
  # live: `--pr 4915` from an unrelated feature branch diffed 3 files of
  # someone's unfinished work against a PR touching a different set entirely.
  # The diff was not empty, so the empty-diff guard did not fire, and the
  # resulting review reads as a perfectly ordinary one.
  #
  # lib/review-post.sh refuses to POST on a head mismatch, but only after the
  # model has run — the tokens are spent, and on any path that does not post
  # (terminal output, MRA_REVIEW_POST_MODE=none) nothing catches it at all.
  #
  # Fails open when the PR head cannot be determined (no gh, no network, no
  # remote): the post-time check still backstops, and refusing to review
  # offline would be worse than the risk.
  if [[ -n "$pr_number" && -d "$project_dir/.git" ]]; then
    local _pr_remote_url _pr_slug _pr_head _local_head
    _pr_remote_url=$(git -C "$project_dir" remote get-url origin 2>/dev/null || true)
    _pr_slug=$(printf '%s' "$_pr_remote_url" | sed 's|\.git$||' | sed 's|.*[:/]\([^/]*/[^/]*\)$|\1|')
    _pr_head=""
    [[ -n "$_pr_slug" ]] && _pr_head=$(gh api "repos/$_pr_slug/pulls/$pr_number" --jq '.head.sha' 2>/dev/null || true)
    _local_head=$(git -C "$project_dir" rev-parse HEAD 2>/dev/null || true)
    if [[ -z "$_pr_head" ]]; then
      _review_maybe_stderr_log log_warn "could not read the head of PR #$pr_number — reviewing whatever '$project_dir' is checked out at" "review"
    elif [[ "$_pr_head" != "$_local_head" ]]; then
      log_error "review: $project is checked out at ${_local_head:0:7}, but PR #$pr_number's head is ${_pr_head:0:7} — reviewing it now would review different code and report it as this PR. Run 'gh pr checkout $pr_number' in $project_dir first." "review"
      return 1
    fi
  fi

  # --- Resolve diff mode + range expression (single decision point) ---
  local mode="range" range_expr="${resolved_base}...HEAD" explicit_range=false
  if [[ "$working" == "true" ]]; then
    mode="working"; range_expr=""
  elif [[ -n "$range_arg" ]]; then
    mode="range"; range_expr="$range_arg"; explicit_range=true
  elif [[ -n "$head_arg" ]]; then
    mode="range"; range_expr="${resolved_base}...${head_arg}"; explicit_range=true
  fi
  # An explicit --range/--head must resolve; a typo fails loud (never a silent empty review).
  if [[ "$explicit_range" == "true" ]]; then
    if ! review_range_resolves "$project_dir" "$range_expr"; then
      log_error "review: invalid range/ref '$range_expr'" "review"; return 1
    fi
  fi

  # --- Detect API change (mode-aware) ---
  local has_api_change="false"
  if [[ -d "$project_dir/.git" ]]; then
    local change_result
    change_result=$(is_api_change "$project_dir" "$project_type" "$mode" "$range_expr" 2>/dev/null || echo "low")
    [[ "${change_result%%|*}" == "high" ]] && has_api_change="true"
  fi

  # --- Output language ---
  local output_language=""
  output_language=$(config_get "outputLanguage" 2>/dev/null)
  [[ -z "$output_language" || "$output_language" == "null" ]] && output_language=""

  # --- Determine output mode ---
  local output_mode="terminal"
  # MRA_REVIEW_EMIT_JSON=1 一定要走 inline 分支才有 review_json 這個結構化
  # 產物可以吐：single-pass 的 terminal 分支只把模型輸出即時串流出去，從來
  # 不組出一份完整的 JSON，也不會在 prompt 裡要求模型輸出 STRICT JSON(見
  # lib/review-prompt.sh 的 output_instructions，只在 output_mode=inline 時
  # 加入)。回測用 --range(不用 --pr)，若不把這個旗標也算進判斷式，
  # single-pass／standard 策略下 output_mode 永遠是 terminal，旗標形同虛設。
  [[ -n "$pr_number" || "${MRA_REVIEW_OUTPUT_MODE:-}" == "inline" || "${MRA_REVIEW_EMIT_JSON:-}" == "1" ]] && output_mode="inline"

  # --- Auto-select strategy based on diff size ---
  local changed_files_for_strategy
  changed_files_for_strategy=$(review_diff_files "$project_dir" "$mode" "$range_expr") || {
    log_error "review: could not list changed files in '${range_expr:-the working tree}'" "review"; return 1
  }
  local changed_count
  changed_count=$(printf '%s\n' "$changed_files_for_strategy" | { grep -c '[^[:space:]]' 2>/dev/null || true; } | tr -d '[:space:]')
  [[ -z "$changed_count" ]] && changed_count=0

  if [[ "$working" == "true" && "$changed_count" -eq 0 ]]; then
    _review_maybe_stderr_log log_info "no uncommitted changes to review" "review"
    return 0
  fi

  # An empty diff is not a reviewable state — it must never reach a model.
  #
  # The default range is "<base>...HEAD", which assumes the checkout IS the
  # revision under review. A PR number does not establish that: reviewing
  # `--pr N` from a checkout that does not contain the PR head yields an empty
  # diff. Observed against a real 25-file pull request — the prompt carried
  # "(diff unavailable)" and no changed files, and the model returned a
  # well-formed `APPROVED` sentinel, which the completeness firewall correctly
  # accepted because the review HAD completed. It just had nothing to review.
  # The same empty input returned CHANGES_REQUESTED on another run; the verdict
  # is arbitrary because there is no input to derive one from.
  #
  # For --pr this is an operator error worth failing loudly on, since the PR
  # demonstrably has changes the checkout cannot see. For a plain branch review
  # "no changes" is a legitimate answer.
  if [[ "$changed_count" -eq 0 ]]; then
    if [[ -n "$pr_number" && "$explicit_range" != "true" ]]; then
      log_error "review: PR #$pr_number has no changes visible in '$range_expr' — this checkout does not contain the PR head, so there is nothing to review. Check out the PR first (gh pr checkout $pr_number) and re-run." "review"
      return 1
    fi
    # 這一行在 --range 路徑上，正是回測 adapter 走的那條。沒轉成 stderr 版本的
    # 話，MRA_REVIEW_EMIT_JSON=1 時它會印到 stdout 並 return 0，呼叫端收到的是
    # 一句人看的話而不是 JSON，診斷會指向「輸出不是合法 JSON」而不是真正的原因
    # （這個 range 算出來是空的）。
    _review_maybe_stderr_log log_info "review: no changes in '$range_expr' — nothing to review" "review"
    return 0
  fi

  # The size every provider call of this review is given its time from
  # (_review_time_budget), counted once here. Unknown leaves the base budget.
  # Scoped to this call: whatever the process does next (another review, a plan)
  # must not be timed by this diff.
  local -x MRA_REVIEW_CHANGED_LINES=""
  MRA_REVIEW_CHANGED_LINES=$(review_diff_changed_lines "$project_dir" "$mode" "$range_expr") || MRA_REVIEW_CHANGED_LINES=""
  # One deadline for every provider call, for `mra integration review` only
  # (_review_run_deadline_begin). Any other review has none, whatever the
  # environment says.
  local run_deadline="" run_limit=""
  if [[ "${MRA_REVIEW_RUN_BOUNDED:-}" == "1" ]]; then
    run_deadline="${MRA_REVIEW_RUN_DEADLINE:-}" run_limit="${MRA_REVIEW_RUN_LIMIT_SECONDS:-}"
  fi
  local -x MRA_REVIEW_RUN_DEADLINE="$run_deadline" MRA_REVIEW_RUN_LIMIT_SECONDS="$run_limit"
  [[ "${MRA_REVIEW_RUN_BOUNDED:-}" != "1" ]] || _review_run_deadline_begin

  local strategy=""
  if [[ -n "$force_strategy" ]]; then
    strategy="$force_strategy"
  elif [[ "$debate" == "false" ]]; then
    strategy="standard"
  else
    strategy=$(select_review_strategy "$(review_diff_text "$project_dir" "$mode" "$range_expr")" \
      "$changed_count" "$has_api_change")
  fi

  # The single-pass codex call reads a sanitized snapshot of HEAD; it builds
  # while the context and prompt below are assembled.
  local snapshot_job="" snapshot_holder=""
  if [[ "$review_provider" == "codex" && "$review_personas_flag" != "true" && "$strategy" != "debate" ]]; then
    _review_snapshot_prefetch_start snapshot_job snapshot_holder "$project_dir"
  fi
  # Asked here, before any provider call forks, so every codex call of this
  # review shares one answer and a codex without --json is reported once.
  [[ "$review_provider" == "claude" ]] || _codex_json_supported || true

  # --- Log context ---
  _review_maybe_stderr_log log_progress "reviewing $project (type: $project_type, base: $base_ref, strategy: $strategy, provider: $(review_provider_label "$review_provider" "$model"))" "review"
  [[ "$has_api_change" == "true" ]] && _review_maybe_stderr_log log_warn "API change detected — loading consumer context" "review"
  [[ -n "$consumers" ]] && _review_maybe_stderr_log log_info "consumers: $consumers" "review"

  # --- PKB: Use knowledge base if every core document is present and valid ---
  # meta.json alone is what a build in progress or a failed build leaves behind;
  # reviewing against that would feed the model partial or broken documents.
  # Decided once: a build may write meta.json between two checks.
  local pkb_context="" use_pkb=false pkb_problems=""
  if pkb_exists "$project_dir"; then
    pkb_problems=$(jq -r '[to_entries[] | select(.value.status != "ok") | "\(.key) \(.value.status)"] | join(", ")' \
      <<<"$(pkb_core_docs "$project_dir")")
    if [[ -n "$pkb_problems" ]]; then
      _review_maybe_stderr_log log_warn "PKB not used: core documents $pkb_problems; reviewing with the whole project in context (rebuild with 'mra analyze $project')" "review"
    else
      local relevant_modules
      relevant_modules=$(pkb_modules_from_files "$changed_files_for_strategy" "$project_dir")
      # Review uses "standard" tier: sitemap + conventions + architecture + api-surface
      # Module summaries loaded only by debate Agent B (full tier) when needed
      pkb_context=$(pkb_build_context "$project_dir" "$relevant_modules" "standard")
      use_pkb=true
      _review_maybe_stderr_log log_info "PKB available — using knowledge base (modules: ${relevant_modules:-all})" "review"
    fi
  fi
  # --- Structural context (issue #25): symbol-level blast radius + affected
  # tests from an existing codegraph index. Best-effort and capped — with no
  # codegraph this adds nothing and the prompt stays byte-identical. ---
  local structural_context=""
  structural_context=$(structural_review_context "$project_dir" "$changed_files_for_strategy" 2>/dev/null) || structural_context=""
  if [[ -n "$structural_context" ]]; then
    if [[ -n "$pkb_context" ]]; then
      pkb_context="${pkb_context}

${structural_context}"
    else
      pkb_context="$structural_context"
    fi
    _review_maybe_stderr_log log_info "structural context loaded (codegraph)" "review"
  fi

  local review_instruction_context="" repository_guidance=""
  repository_guidance=$(review_context_build "$project_dir")
  review_instruction_context="$repository_guidance"
  if declare -F review_rules_context_append >/dev/null 2>&1; then
    local diff_end
    diff_end=$(review_diff_head "$project_dir" "$mode" "$range_expr") \
      || diff_end="$REVIEW_RULES_REVISION_UNKNOWN"
    review_instruction_context=$(review_rules_context_append \
      "$repository_guidance" "$project_dir" "$changed_files_for_strategy" "$diff_end")
  fi
  if [[ -n "$review_instruction_context" ]]; then
    if [[ -n "$pkb_context" ]]; then
      pkb_context="${review_instruction_context}

${pkb_context}"
    else
      pkb_context="$review_instruction_context"
    fi
    if [[ -n "$repository_guidance" ]]; then
      _review_maybe_stderr_log log_info "untrusted repository review guidance loaded" "review"
    fi
  fi

  # --- Why the lines this diff modifies or deletes are the way they are
  # (MRA_REVIEW_WHY=1, lib/review-why.sh). Carried in pkb_context because every
  # path (single-pass, debate, personas) reads it. Off, nothing here runs. ---
  if [[ "${MRA_REVIEW_WHY:-0}" == "1" ]]; then
    local why_section=""
    why_section=$(review_why_section "$project" "$project_dir" "$mode" "$range_expr" 2>/dev/null) || why_section=""
    if [[ -n "$why_section" ]]; then
      pkb_context="${pkb_context:+$pkb_context

}$why_section"
      _review_maybe_stderr_log log_info "history of the changed lines loaded (MRA_REVIEW_WHY)" "review"
    fi
  fi

  # --- PR discussion context: let the review see the PR's existing comments /
  # reviews so it doesn't re-report already-raised issues or fight the author's
  # clarifications. Only on the --pr path; best-effort + gated (MRA_REVIEW_PR_CONTEXT=0
  # disables). Exported so the dispatched agents (run_agent_*/synthesis) read it. ---
  export MRA_REVIEW_PR_DISCUSSION=""
  # Locations whose earlier finding somebody answered. A finding re-reported at
  # one of these without engaging the reply is dropped after the model returns
  # (see _review_enforce_adjudication) — asking the model to adjudicate is not
  # the same as knowing that it did.
  export MRA_REVIEW_REBUTTED_LOCS=""
  local discussion_json=""
  if [[ -n "${MRA_REVIEW_SUPPLIED_CONTEXT:-}" ]]; then
    MRA_REVIEW_PR_DISCUSSION="$MRA_REVIEW_SUPPLIED_CONTEXT"
    _review_maybe_stderr_log log_info "loaded supplied untrusted PR scope into review context" "review"
    # The integration path runs with no GitHub credential by design, so the
    # discussion cannot be fetched here — the caller supplies it or there is none.
    discussion_json="${MRA_REVIEW_SUPPLIED_DISCUSSION:-}"
    if [[ -n "$discussion_json" ]]; then
      local supplied_block
      supplied_block=$(_review_format_pr_discussion "$discussion_json")
      [[ -n "$supplied_block" ]] && MRA_REVIEW_PR_DISCUSSION="$MRA_REVIEW_PR_DISCUSSION

$supplied_block"
    fi
  elif [[ -n "$pr_number" && "${MRA_REVIEW_PR_CONTEXT:-1}" != "0" ]]; then
    discussion_json=$(_review_fetch_pr_discussion_json "$project_dir" "$pr_number")
    local scope_block discussion_block
    scope_block=$(_review_fetch_pr_scope "$project_dir" "$pr_number")
    discussion_block=$(_review_format_pr_discussion "${discussion_json:-[]}")
    MRA_REVIEW_PR_DISCUSSION=$(printf '%s' "${scope_block:+$scope_block

}${discussion_block}")
    [[ -n "$MRA_REVIEW_PR_DISCUSSION" ]] && _review_maybe_stderr_log log_info "loaded existing PR discussion into review context" "review"
  fi

  # Our own earlier findings, and the replies to them, are framed separately:
  # the generic block says "do NOT re-report issues already raised here", which
  # applied to our own wrong finding freezes it instead of reconsidering it.
  if [[ -n "$discussion_json" ]]; then
    local prior_block
    prior_block=$(_review_format_prior_findings "$discussion_json")
    if [[ -n "$prior_block" ]]; then
      MRA_REVIEW_PR_DISCUSSION="$prior_block

$MRA_REVIEW_PR_DISCUSSION"
      MRA_REVIEW_REBUTTED_LOCS=$(_review_rebutted_locations "$discussion_json")
      _review_maybe_stderr_log log_info "prior findings answered on this PR must be adjudicated: $(printf '%s' "$MRA_REVIEW_REBUTTED_LOCS" | tr '\n' ' ')" "review"
    fi
  fi

  # --- Build focused context (changed files only) for lightweight agents ---
  local claude_focused_dirs_str=""
  claude_focused_dirs_str=$(build_focused_context "$project_dir" "$changed_files_for_strategy")

  # --- Build --add-dir args as a string shared by Claude and Codex providers ---
  local claude_add_dirs_str=""

  if [[ "$use_pkb" == "true" ]]; then
    # With PKB: only load changed-file directories (not full project)
    claude_add_dirs_str="$claude_focused_dirs_str"
  else
    # Without PKB: load full project (original behavior)
    claude_add_dirs_str=$(build_add_dir_string "$project_dir")
  fi

  # Always add consumer/dep repos if API change
  for repo in $consumers $deps; do
    local repo_dir="$workspace/$repo"
    if [[ -d "$repo_dir" && "$repo" != "$project" ]]; then
      append_add_dir_string claude_add_dirs_str "$repo_dir"
    fi
  done

  local mra_dir
  mra_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

  # ---- Persona-based review path (opt-in via --personas) ----
  # Reuses the debate path's post-synthesis rendering via the _render_review_json helper.
  if [[ "$review_personas_flag" == "true" && -n "$force_strategy" ]]; then
    _review_maybe_stderr_log log_warn "--strategy '$force_strategy' is ignored when --personas is set (persona path overrides strategy selection)" "review"
  fi
  if [[ "$review_personas_flag" == "true" ]]; then
    # diff via review-diff.sh (mode/range_expr resolved above)
    local persona_diff persona_changed
    persona_diff=$(review_diff_text "$project_dir" "$mode" "$range_expr")
    [[ -z "$persona_diff" ]] && persona_diff="(diff unavailable)"
    persona_changed=$(review_diff_files "$project_dir" "$mode" "$range_expr") || {
      log_error "review: could not list changed files in '${range_expr:-the working tree}'" "review"; return 1
    }
    local persona_lang=""
    [[ -n "$output_language" ]] && persona_lang="Use ${output_language} for all output."
    local persona_focused="$claude_focused_dirs_str"
    [[ -z "$persona_focused" ]] && persona_focused="$claude_add_dirs_str"

    local persona_findings
    local persona_rc=0
    persona_findings="$(run_persona_review \
      "$project" "$project_dir" "$persona_diff" "$persona_changed" \
      "$(default_review_personas "$persona_changed")" "$consumers" "$persona_lang" "$model" \
      "$claude_add_dirs_str" "$pkb_context" "$review_provider")" || persona_rc=$?

    local review_json synth_exit
    if [[ "$persona_rc" -ne 0 ]]; then
      review_json=$(review_incomplete_json personas_all_failed "所有 persona 都失敗；請查看 stderr 的 PERSONAS_ALL_FAILED 診斷。沒有東西可以 synthesize，這不是核准，請重跑或改為人工檢視。")
    else
      review_json=$(run_synthesize \
        "$project" "$project_dir" "$persona_diff" "$persona_changed" \
        "$persona_findings" "" "$consumers" "$has_api_change" \
        "$persona_lang" "$model" "$persona_focused" "$mra_dir" \
        "${MRA_REVIEW_PERSONA_SYNTH_MAX_TURNS:-${MRA_REVIEW_SYNTH_MAX_TURNS:-8}}")
      synth_exit=$?
      # synthesize 的 claude_invoke 偶爾會安靜地失敗：5 個 persona 全部成功、
      # mra 整體退出碼 0，但 synthesize 這一步吐出空字串或截斷輸出，兩個
      # enforce 函式對無法解析的輸入原樣放行，最後印出一個空的 review_json。
      # 絕對不能在這裡補一個 {"status":"APPROVED"} 頂上去，那是偽造核准，
      # 是這個 repo 檔頭一再警告的 false green。觀測先於猜測：先把「實際
      # 拿到什麼」印到 stderr，再退回中立的 REVIEW_INCOMPLETE，讓下游
      # （run-backtest.sh）正確排除這個 PR，而不是誤判成核准。
      #
      # 實測抓到的第二個問題：synthesize 常常「沒有真的失敗」，只是把合法
      # JSON 包在 ```json ... ``` 這種 markdown code fence 裡。debate 與
      # single-pass 兩條路徑（見 _review_singlepass_body）都先用 extract_json
      # 剝掉 fence 再驗證，personas 這裡漏了這一步，導致好幾份完整、高品質的
      # review 被誤判成不合法、整份丟掉。取得輸出後先剝 fence，剝完才驗證，
      # 仍然不合格才退回 REVIEW_INCOMPLETE：extract_json 對已經合法的 JSON、
      # 空字串、抽不出東西的散文都是安全的原樣放行，不會把真正失敗的情況
      # 「救」成合法。
      review_json=$(extract_json "$review_json")
      if [[ "$synth_exit" -ne 0 ]] || ! _validate_review_json "$review_json"; then
        local synth_len synth_prefix
        synth_len=$(printf '%s' "$review_json" | wc -c | tr -d '[:space:]')
        synth_prefix=$(printf '%s' "$review_json" | head -c 200)
        _review_maybe_stderr_log log_warn "persona synthesize 沒有產生合法的 review JSON：exit=${synth_exit}，長度=${synth_len} bytes，前 200 字元：${synth_prefix}" "review"
        review_json=$(review_incomplete_json synth_invalid "persona synthesize 階段沒有完成或輸出不是合法 JSON（exit=${synth_exit}）。實際輸出的前 200 字元已印在 stderr 的診斷訊息裡。這不是核准，請重跑或改為人工檢視。")
      fi
    fi
    review_json=$(_review_enforce_adjudication "$review_json" "${MRA_REVIEW_REBUTTED_LOCS:-}")
    review_json=$(_review_enforce_premises "$review_json" "$project_dir")
    review_json=$(review_reconcile "$review_json")
    # The verdict file, like the debate and single-pass paths: without it a
    # caller that set MRA_REVIEW_RESULT_FILE read an empty file as incomplete.
    _review_emit_verdict "$review_json" "$project_dir"

    # 回測旗標：只吐出 review_json 原樣本身，跳過人看格式渲染、通知與 PKB
    # 自動更新。回測要跑幾十個 PR，渲染是多餘的；notify 會對每個 PR 送一次
    # 通知；pkb auto update 會改動 persona 知識庫，讓「基準線」在跑的過程中
    # 悄悄改變被測對象本身。預設（未設此 env）完全不受影響。
    if [[ "${MRA_REVIEW_EMIT_JSON:-}" == "1" ]]; then
      printf '%s\n' "$review_json"
      return 0
    fi

    _render_review_json "$review_json" "$output_mode" "$project_dir" "$pr_number" "personas" || return 1
    _review_notify_complete "$workspace" "$project" "$(_review_status_for_notify "$review_json")"
    _review_pkb_auto_update "$project" "$project_dir" "$persona_changed" "$output_language" "$review_json" "$review_provider" &
    return
  fi

  # ===================================================================
  # DEBATE MODE: multi-agent adversarial review
  # ===================================================================
  if [[ "$strategy" == "debate" ]]; then
    local review_json
    review_json=$(run_debate_review \
      "$project" "$project_dir" "$graph_file" "$base_ref" \
      "$project_type" "$consumers" "$deps" "$has_api_change" \
      "$output_language" "$model" "$claude_add_dirs_str" "$claude_focused_dirs_str" \
      "$pkb_context" "$mode" "$range_expr" "$review_provider") || {
      log_error "review: debate review failed before producing a result" "review"; return 1
    }
    review_json=$(_review_enforce_adjudication "$review_json" "${MRA_REVIEW_REBUTTED_LOCS:-}")
    review_json=$(_review_enforce_premises "$review_json" "$project_dir")
    review_json=$(review_reconcile "$review_json")

    _review_emit_verdict "$review_json" "$project_dir"

    # 回測旗標：與 personas 路徑同一個道理，只吐 JSON、跳過渲染／通知／PKB
    # 自動更新。
    if [[ "${MRA_REVIEW_EMIT_JSON:-}" == "1" ]]; then
      printf '%s\n' "$review_json"
      return 0
    fi

    _render_review_json "$review_json" "$output_mode" "$project_dir" "$pr_number" "debate" || return 1
    _review_notify_complete "$workspace" "$project" "$(_review_status_for_notify "$review_json")"

    # Auto-update PKB after debate review (background, non-blocking)
    _review_pkb_auto_update "$project" "$project_dir" "$changed_files_for_strategy" "$output_language" "$review_json" "$review_provider" &
    return
  fi

  # ===================================================================
  # SINGLE-PASS MODE: light or standard review
  # ===================================================================

  # --- Build prompt ---
  local prompt
  prompt=$(build_review_prompt \
    "$project" "$project_dir" "$graph_file" "$base_ref" \
    "$project_type" "$consumers" "$deps" "$has_api_change" \
    "$output_language" "$output_mode" "$mode" "$range_expr") || {
    log_error "review: could not build the review prompt" "review"; return 1
  }
  prompt=$(_review_prompt_with_pr_discussion "$prompt")

  # Inject PKB context into prompt if available
  if [[ -n "$pkb_context" ]]; then
    prompt="${pkb_context}

${prompt}"
  fi

  # Turn budget per strategy (see _review_strategy_turns — tunable via env).
  local strategy_turns
  strategy_turns=$(_review_strategy_turns "$strategy")
  if [[ "$strategy" == "light" ]]; then
    _review_maybe_stderr_log log_info "light strategy: max-turns=$strategy_turns, focused context" "review"
  else
    _review_maybe_stderr_log log_info "standard strategy: max-turns=$strategy_turns" "review"
  fi

  # --- Run provider ---
  local system_prompt_file="$mra_dir/agents/code-reviewer.md"
  _review_maybe_stderr_log log_progress "running $(review_provider_label "$review_provider" "$model")..." "review"

  local prepared_snapshot=""
  _review_snapshot_prefetch_take prepared_snapshot "$snapshot_job" "$snapshot_holder"

  if [[ "$output_mode" == "terminal" ]]; then
    # Terminal mode: Claude streams live; Codex prints its final response.
    local terminal_rc=0
    review_call_model --stream review "$review_provider" "$prompt" "$model" "$project_dir" "$claude_add_dirs_str" "$strategy_turns" "$system_prompt_file" "$prepared_snapshot" || terminal_rc=$?
    if [[ "$terminal_rc" -eq 0 ]]; then
      _review_notify_complete "$workspace" "$project" "COMPLETED"
    else
      log_warn "terminal review provider failed with rc=$terminal_rc; notifying REVIEW_INCOMPLETE" "review"
      _review_notify_complete "$workspace" "$project" "REVIEW_INCOMPLETE"
      return "$terminal_rc"
    fi
  else
    # Inline mode: get JSON, gate on the completion sentinel, post to GitHub.
    # `|| true` keeps a total provider failure from aborting under `set -e`.
    local review_json raw_review
    raw_review=$(review_call_model review "$review_provider" "$prompt" "$model" "$project_dir" "$claude_add_dirs_str" "$strategy_turns" "$system_prompt_file" "$prepared_snapshot") || true
    # Missing sentinel / empty / unparseable => neutral REVIEW_INCOMPLETE (#8),
    # never a false APPROVE. _review_singlepass_body always yields valid JSON.
    review_json=$(_review_singlepass_body "$raw_review")
    review_json=$(_review_enforce_adjudication "$review_json" "${MRA_REVIEW_REBUTTED_LOCS:-}")
    review_json=$(_review_enforce_premises "$review_json" "$project_dir")
    # One adversarial pass over whatever survived the two free checks above, and
    # only if anything did. Measured over 80 reviewed pull requests, 84% of
    # reviews found nothing at all — for those this costs no call. The debate
    # strategy has its own refutation and must not pay twice.
    review_json=$(_review_refute_findings "$review_json" "$project_dir" "$review_provider" \
      "$model" "$claude_add_dirs_str" "$strategy_turns" "$system_prompt_file" \
      "$(review_diff_text "$project_dir" "$mode" "$range_expr")")
    review_json=$(_review_exec_verify_findings "$review_json" "$project_dir" "$review_provider" \
      "$model" "$claude_add_dirs_str" "$strategy_turns" "$system_prompt_file")
    review_json=$(review_reconcile "$review_json")
    _review_emit_verdict "$review_json" "$project_dir"
    # Not every COMMENT: a finished review whose findings were all withdrawn
    # is one too, and printing the marker for it would read as incomplete.
    if review_is_incomplete "$review_json"; then
      _review_maybe_stderr_log log_warn "single-pass review incomplete (no completion sentinel / empty / unparseable) — posting REVIEW_INCOMPLETE" "review"
    fi

    # 回測旗標：跟 personas／debate 兩條路徑同一個道理，只吐 JSON、跳過
    # 發文／通知／PKB 更新。PKB 更新的呼叫在這個 if/else 區塊外面(見函式
    # 最底下)，這裡直接 return 0 離開函式，一併跳過。
    if [[ "${MRA_REVIEW_EMIT_JSON:-}" == "1" ]]; then
      printf '%s\n' "$review_json"
      return 0
    fi

    if [[ "${MRA_REVIEW_POST_MODE:-github}" != "none" ]]; then
      post_inline_review "$project_dir" "$pr_number" "$review_json" || return 1
    fi
    _review_notify_complete "$workspace" "$project" "$(_review_status_for_notify "$review_json")"
  fi

  # Auto-update PKB after single-pass review (background, non-blocking)
  _review_pkb_auto_update "$project" "$project_dir" "$changed_files_for_strategy" "$output_language" "${review_json:-}" "$review_provider" &
}

# Background PKB update after review — only runs if PKB exists
_review_pkb_auto_update() {
  local project="$1" project_dir="$2" changed_files="$3" output_language="$4" provider="${6:-claude}"
  [[ "$provider" == "claude" ]] || return 0
  unset GH_TOKEN GITHUB_TOKEN
  if pkb_exists "$project_dir"; then
    pkb_incremental_update "$project" "$project_dir" "$changed_files" "haiku" "$output_language" 2>/dev/null
    # Bot findings include false positives; feeding them back as conventions makes them self-reinforcing.
  fi
}
