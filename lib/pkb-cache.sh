#!/usr/bin/env bash
# PKB cache: dir/meta/freshness, doc validity, and file-mtime tracking.

# `stat -f` is a format flag on BSD/macOS and filesystem status on GNU/Linux, so
# the two platforms need different arguments. The `-exec stat ... {} +` calls
# below cannot fall back per file — a wrong flag there does not fail, it feeds
# `sort -rn | head -1` a block of filesystem text and every directory then reads
# as changed. Decide the form once, here, by asking stat what it accepts.
# stat-probe
if stat -c %Y . >/dev/null 2>&1; then
  _PKB_STAT_MTIME=(-c %Y)
else
  _PKB_STAT_MTIME=(-f %m)
fi

# ---------------------------------------------------------------------------
# Path helpers
# ---------------------------------------------------------------------------
pkb_dir() {
  local project_dir="$1"
  echo "$project_dir/$PKB_DIR_NAME"
}

# Self-ignore the .mra cache directory so mra's per-project artifacts never
# pollute the target project's git origin. Mirrors the .collab/.gitignore that
# `mra init` writes for the workspace. Idempotent; leaves an existing file alone.
pkb_ensure_gitignore() {
  local project_dir="$1"
  local mra_root="$project_dir/${PKB_DIR_NAME%%/*}"   # <project_dir>/.mra
  local ignore_file="$mra_root/.gitignore"
  [[ -f "$ignore_file" ]] && return 0
  mkdir -p "$mra_root"
  printf '*\n' > "$ignore_file"
}

pkb_exists() {
  local project_dir="$1"
  [[ -f "$(pkb_dir "$project_dir")/meta.json" ]]
}

# A generated PKB doc is valid only if it is substantive — not an agent error
# string (a cut-off generator emits "Error: Reached max turns ...") and not
# trivially short. Without this guard a failed/cut-off generator silently
# pollutes the PKB, and the review agents then consume the garbage as context.
# These phrases catch common model preambles before a doc's first heading.
_PKB_META_CHATTER_PATTERNS=(
  "permission" "I don't have" "I do not have" "I can't" "I cannot"
  "I'll present" "I will present" "Here is" "Here's" "instead of saving"
  "as requested" "Let me" "I've " "I have created" "Below is"
  "無法寫入" "沒有權限" "以下是" "我將" "我會" "直接呈現"
)

_pkb_valid_doc() {
  local content="$1" reason_var="${2:-}" pattern preface
  if [[ -n "$reason_var" ]]; then printf -v "$reason_var" '%s' ""; fi
  if [[ -z "${content//[[:space:]]/}" ]]; then
    [[ -n "$reason_var" ]] && printf -v "$reason_var" '%s' "empty document"
    return 1
  fi
  case "$content" in
    "Error:"*|"API Error"*|"Execution error"*)
      [[ -n "$reason_var" ]] && printf -v "$reason_var" '%s' "agent error output"
      return 1 ;;   # agent error output
  esac
  if [[ "${#content}" -lt 80 ]]; then
    [[ -n "$reason_var" ]] && printf -v "$reason_var" '%s' "document too short"
    return 1
  fi

  preface=$(printf '%s\n' "$content" | awk '
    function is_front_matter_delimiter(line) {
      return line ~ /^---[[:space:]]*$/
    }
    function strip_html_comments(line, output, start_pos, end_pos) {
      output = ""
      while (length(line) > 0) {
        if (in_comment) {
          end_pos = index(line, "-->")
          if (!end_pos) return output
          line = substr(line, end_pos + 3)
          in_comment = 0
        } else {
          start_pos = index(line, "<!--")
          if (!start_pos) {
            output = output line
            return output
          }
          output = output substr(line, 1, start_pos - 1)
          line = substr(line, start_pos + 4)
          in_comment = 1
        }
      }
      return output
    }
    { raw[NR] = $0 }
    END {
      if (NR > 0 && is_front_matter_delimiter(raw[1])) {
        for (i = 2; i <= NR; i++) {
          if (is_front_matter_delimiter(raw[i])) {
            front_matter_end = i
            break
          }
        }
      }
      for (i = 1; i <= NR; i++) {
        if (front_matter_end && i <= front_matter_end) continue
        line = strip_html_comments(raw[i])
        if (line ~ /^#{1,6} /) {
          has_heading = 1
          break
        }
        preface[++preface_count] = line
      }
      if (has_heading) {
        for (i = 1; i <= preface_count; i++) print preface[i]
      } else {
        print "__MRA_PKB_NO_HEADING__"
        nonempty_count = 0
        for (i = 1; i <= preface_count; i++) {
          if (preface[i] ~ /[^[:space:]]/) {
            nonempty_count++
            if (nonempty_count > 5) continue
          }
          print preface[i]
        }
      }
    }
  ')
  # Every PKB document is a markdown document under a heading; the prompts ask
  # for one. Text with no heading at all is the model talking about something
  # else (2026-10: a repo Stop hook's failure) and must not replace a build.
  if [[ "$preface" == *"__MRA_PKB_NO_HEADING__"* ]]; then
    [[ -n "$reason_var" ]] && printf -v "$reason_var" '%s' "no markdown heading"
    return 1
  fi
  for pattern in "${_PKB_META_CHATTER_PATTERNS[@]}"; do
    if printf '%s\n' "$preface" | grep -Eiq -- "$pattern"; then
      [[ -n "$reason_var" ]] && printf -v "$reason_var" '%s' "model meta-commentary before first heading"
      return 1
    fi
  done
  return 0
}

# Move a freshly generated doc into place only if it passes _pkb_valid_doc;
# otherwise discard it (with a warning) so a cut-off/failed generator never
# pollutes the PKB. A skipped core doc just means that knowledge layer is
# absent — far better than feeding the review agents an error string.
_pkb_keep_doc() {
  local src="$1" dst="$2"
  if [[ -s "$src" ]] && _pkb_valid_doc "$(cat "$src")"; then
    mv "$src" "$dst"
  else
    log_warn "PKB: $(basename "$dst") generation failed/cut off — skipping (re-run 'mra analyze' or raise MRA_PKB_AGENT_MAX_TURNS)" "pkb" >&2
    rm -f "$src"
    # On a rebuild, also drop a STALE INVALID dst (e.g. a prior error string) so
    # the PKB never serves garbage. A valid prior doc is preserved (better than
    # nothing when a regen flakes).
    # An if, not `a && b && rm`: that list returns 1 when there is no prior doc,
    # and under bin/mra.sh's `set -e` it ended `mra analyze` at the first failed
    # document, before the others were moved into place.
    if [[ -f "$dst" ]] && ! _pkb_valid_doc "$(cat "$dst")"; then rm -f "$dst"; fi
  fi
}

# ---------------------------------------------------------------------------
# Health: the single verdict on whether a PKB can be served (`mra pkb-status`).
# States are checked in order and the first that holds wins:
# missing → incomplete → invalid → stale | fresh | unknown.
# ---------------------------------------------------------------------------
PKB_CORE_DOCS=(conventions architecture sitemap api-surface)

# Sha of refs/heads/<branch> at a GitHub https url. MRA_GIT_FETCH_TOKEN goes to
# git as an http.extraheader through GIT_CONFIG_* so neither the token nor its
# encoding ever appears in an argv.
_pkb_remote_head() {
  local dir="$1" url="$2" branch="$3" listing auth
  local -a ls_remote=(perl -e 'alarm shift; exec @ARGV' 15
    git -C "$dir" ls-remote --exit-code --heads "$url" "refs/heads/$branch")
  if [[ -n "${MRA_GIT_FETCH_TOKEN:-}" ]]; then
    auth=$(printf 'x-access-token:%s' "$MRA_GIT_FETCH_TOKEN" | base64 | tr -d '\n')
    listing=$(GIT_TERMINAL_PROMPT=0 GIT_CONFIG_COUNT=1 \
      GIT_CONFIG_KEY_0=http.https://github.com/.extraheader \
      GIT_CONFIG_VALUE_0="Authorization: Basic $auth" \
      "${ls_remote[@]}" 2>/dev/null) || return 1
  else
    listing=$(GIT_TERMINAL_PROMPT=0 "${ls_remote[@]}" 2>/dev/null) || return 1
  fi
  [[ -n "$listing" ]] || return 1
  printf '%s\n' "${listing%%[[:space:]]*}"
}

_pkb_verdict() {
  local state="$1" basis="$2" remote_sha="$3" reason="$4"
  jq -cn --arg state "$state" --arg basis "$basis" --arg remote "$remote_sha" --arg reason "$reason" \
    '{state: $state, reason: $reason, freshnessBasis: $basis}
     + (if $remote == "" then {} else {remoteSha: $remote} end)'
}

# A ref-built PKB is compared with the remote ref itself; the local clone may be
# on another branch or unfetched. Without a usable remote answer, fall back to
# "a local commit is newer than meta.json".
_pkb_freshness() {
  local project_dir="$1" meta_file="$2" source_ref="$3" source_sha="$4"
  local url remote_sha note="" meta_mtime commit_time
  if [[ "$source_ref" == checkout:* ]]; then
    _pkb_verdict stale none "" "built from $source_ref, not from the default branch"
    return
  fi
  if [[ "$source_ref" == origin/?* && -n "$source_sha" ]]; then
    url=$(_pkb_source_https_url "$(git -C "$project_dir" remote get-url origin 2>/dev/null || true)")
    if [[ -z "$url" ]]; then
      note="origin is not on GitHub"
    elif remote_sha=$(_pkb_remote_head "$project_dir" "$url" "${source_ref#origin/}"); then
      if [[ "$remote_sha" == "$source_sha" ]]; then
        _pkb_verdict fresh remote-ref "$remote_sha" "$source_ref is still at ${source_sha:0:7}"
      else
        _pkb_verdict stale remote-ref "$remote_sha" "$source_ref moved from ${source_sha:0:7} to ${remote_sha:0:7}"
      fi
      return
    else
      note="$source_ref ls-remote failed"
    fi
  fi
  meta_mtime=$(stat "${_PKB_STAT_MTIME[@]}" "$meta_file" 2>/dev/null || true)
  commit_time=$(git -C "$project_dir" log -1 --format=%ct 2>/dev/null || true)
  if [[ ! "$meta_mtime" =~ ^[0-9]+$ || ! "$commit_time" =~ ^[0-9]+$ ]]; then
    _pkb_verdict unknown none "" "no local commit time to compare with meta.json${note:+ ($note)}"
  elif (( commit_time > meta_mtime )); then
    _pkb_verdict stale local-commit "" "the latest local commit is newer than meta.json${note:+ ($note)}"
  else
    _pkb_verdict fresh local-commit "" "no local commit is newer than meta.json${note:+ ($note)}"
  fi
}

# One entry per core document: {"<doc>": {status: ok|missing|invalid, reason?}}.
# pkb_health and the review read this same table, so they cannot disagree about
# whether a PKB has usable documents.
pkb_core_docs() {
  local pkb doc why docs='{}'
  pkb="$(pkb_dir "$1")"
  for doc in "${PKB_CORE_DOCS[@]}"; do
    if [[ ! -f "$pkb/$doc.md" ]]; then
      docs=$(jq -c --arg d "$doc" '.[$d] = {status: "missing"}' <<<"$docs")
    elif _pkb_valid_doc "$(cat "$pkb/$doc.md")" why; then
      docs=$(jq -c --arg d "$doc" '.[$d] = {status: "ok"}' <<<"$docs")
    else
      docs=$(jq -c --arg d "$doc" --arg r "$why" '.[$d] = {status: "invalid", reason: $r}' <<<"$docs")
    fi
  done
  printf '%s\n' "$docs"
}

# {running, pid} for <project>/.mra/pkb.lock. A lock whose owner is gone or too
# old is not a running build; it is left for the next build to take over.
_pkb_build_status() {
  local lock="$1/.mra/pkb.lock" owner pid=""
  if [[ ! -e "$lock" ]] || _pkb_lock_is_stale "$lock"; then
    printf '{"running":false,"pid":null}'
    return
  fi
  owner=$(_pkb_lock_owner "$lock")
  pid="${owner%% *}"
  jq -cn --arg pid "$pid" '{running: true, pid: (if $pid == "" then null else ($pid | tonumber) end)}'
}

# Prints one io.mra.pkb-status/v1 JSON object.
pkb_health() {
  local project="$1" project_dir="$2" pkb meta_file verdict docs missing invalid build
  local source_ref="" source_sha="" source_date=""
  pkb="$(pkb_dir "$project_dir")"
  meta_file="$pkb/meta.json"

  docs=$(pkb_core_docs "$project_dir")
  missing=$(jq -r '[to_entries[] | select(.value.status == "missing") | .key] | join(", ")' <<<"$docs")
  invalid=$(jq -r '[to_entries[] | select(.value.status == "invalid") | "\(.key) (\(.value.reason))"] | join(", ")' <<<"$docs")
  build=$(_pkb_build_status "$project_dir")

  if [[ -f "$meta_file" ]]; then
    source_ref=$(jq -r '.sourceRef // empty | strings' "$meta_file" 2>/dev/null || true)
    source_sha=$(jq -r '.sourceSha // empty | strings' "$meta_file" 2>/dev/null || true)
    source_date=$(jq -r '.sourceCommitDate // empty | strings' "$meta_file" 2>/dev/null || true)
  fi

  if [[ ! -f "$meta_file" ]]; then
    verdict=$(_pkb_verdict missing none "" "no PKB: .mra/pkb/meta.json does not exist")
  elif [[ -n "$missing" ]]; then
    verdict=$(_pkb_verdict incomplete none "" "core documents missing: $missing")
  elif [[ -n "$invalid" ]]; then
    verdict=$(_pkb_verdict invalid none "" "core documents invalid: $invalid")
  else
    verdict=$(_pkb_freshness "$project_dir" "$meta_file" "$source_ref" "$source_sha")
  fi

  jq -n --arg project "$project" --argjson docs "$docs" --argjson v "$verdict" \
    --arg ref "$source_ref" --arg sha "$source_sha" --arg date "$source_date" --argjson build "$build" '
    def nullable: if . == "" then null else . end;
    {schema: "io.mra.pkb-status/v1", project: $project, state: $v.state, reason: $v.reason,
     docs: $docs, sourceRef: ($ref | nullable), sourceSha: ($sha | nullable),
     sourceCommitDate: ($date | nullable)}
    + ($v | if has("remoteSha") then {remoteSha} else {} end)
    + {freshnessBasis: $v.freshnessBasis, build: $build}'
}

pkb_age_hours() {
  local project_dir="$1"
  local meta_file
  meta_file="$(pkb_dir "$project_dir")/meta.json"
  if [[ ! -f "$meta_file" ]]; then echo "999999"; return; fi

  local last_updated
  last_updated=$(jq -r '.lastUpdated // "1970-01-01T00:00:00Z"' "$meta_file" 2>/dev/null)
  local now_epoch last_epoch
  now_epoch=$(date +%s)
  # The timestamp is UTC (trailing Z): BSD date needs -u or it parses it
  # as local time. GNU date lacks -j entirely; -d handles the Z suffix.
  last_epoch=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$last_updated" +%s 2>/dev/null \
    || date -d "$last_updated" +%s 2>/dev/null \
    || echo "0")
  echo $(( (now_epoch - last_epoch) / 3600 ))
}

# ---------------------------------------------------------------------------
# Meta management
# ---------------------------------------------------------------------------
pkb_init_meta() {
  local project_dir="$1" project="$2"
  local pkb
  pkb="$(pkb_dir "$project_dir")"
  mkdir -p "$pkb/modules"
  pkb_ensure_gitignore "$project_dir"

  cat > "$pkb/meta.json" <<EOF
{
  "version": $PKB_VERSION,
  "project": "$project",
  "createdAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "lastUpdated": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "lastReviewedCommit": "$(git -C "$project_dir" rev-parse HEAD 2>/dev/null || echo "")",
  "generatedFiles": [],
  "moduleCount": 0
}
EOF
}

pkb_update_meta() {
  local project_dir="$1"
  local pkb
  pkb="$(pkb_dir "$project_dir")"
  local meta_file="$pkb/meta.json"
  [[ ! -f "$meta_file" ]] && return

  local module_count
  module_count=$(find "$pkb/modules" -name '*.md' 2>/dev/null | wc -l | tr -d '[:space:]')

  local generated_files
  generated_files=$(find "$pkb" -name '*.md' -not -path '*/modules/*' 2>/dev/null | \
    while read -r f; do basename "$f"; done | jq -R -s 'split("\n") | map(select(length > 0))')

  local tmp
  tmp=$(mktemp)
  jq --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
     --arg commit "$(git -C "$project_dir" rev-parse HEAD 2>/dev/null || echo "")" \
     --argjson mc "$module_count" \
     --argjson gf "$generated_files" \
     '.lastUpdated = $ts | .lastReviewedCommit = $commit | .moduleCount = $mc | .generatedFiles = $gf' \
     "$meta_file" > "$tmp" && mv "$tmp" "$meta_file"
}

# ---------------------------------------------------------------------------
# Staleness snapshot (issue #20) — git blob-hash based
#
# At PKB generation/update time we record the HEAD commit plus a
# path→blob-hash map of files that are dirty at that moment (their content is
# exactly what the PKB just distilled). Later, pkb_stale_files() reports every
# file that changed since — committed drift AND working-tree edits, including
# deletions — so consumers can warn instead of silently serving stale
# knowledge. Non-git projects keep the mtime fallback.
# ---------------------------------------------------------------------------
pkb_record_snapshot() {
  local project_dir="$1" meta_file
  meta_file="$(pkb_dir "$project_dir")/meta.json"
  [[ -f "$meta_file" ]] || return 0
  git -C "$project_dir" rev-parse HEAD >/dev/null 2>&1 || return 0

  local head dirty_json
  head=$(git -C "$project_dir" rev-parse HEAD)
  dirty_json=$(_pkb_dirty_hashes "$project_dir")

  local tmp
  tmp=$(mktemp)
  jq --arg c "$head" --argjson d "$dirty_json" \
     '.snapshotCommit = $c | .snapshotDirty = $d' "$meta_file" > "$tmp" && mv "$tmp" "$meta_file"
}

# path→blob-hash JSON object for every file git reports as changed right now.
# A deleted/missing path hashes to "" so a later change is distinguishable.
_pkb_dirty_hashes() {
  local project_dir="$1" path hash json="{}"
  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    if [[ -f "$project_dir/$path" ]]; then
      hash=$(git -C "$project_dir" hash-object -- "$path" 2>/dev/null || echo "")
    else
      hash=""
    fi
    json=$(jq --arg k "$path" --arg v "$hash" '. + {($k): $v}' <<<"$json")
  done < <(_pkb_git_dirty_paths "$project_dir")
  printf '%s' "$json"
}

# Paths git currently reports as changed (staged, unstaged, untracked,
# deleted). Rename entries yield the NEW path; porcelain quoting is stripped.
_pkb_git_dirty_paths() {
  local project_dir="$1" line path
  git -C "$project_dir" -c core.quotepath=false status --porcelain 2>/dev/null | while IFS= read -r line; do
    path="${line:3}"
    path="${path##* -> }"
    path="${path%\"}"; path="${path#\"}"
    printf '%s\n' "$path"
  done
}

# List files stale relative to the recorded snapshot: committed drift
# (snapshotCommit..HEAD) plus current dirty files whose content differs from
# what was dirty at snapshot time. Empty output = PKB fresh, or no
# snapshot/no git (callers keep their mtime fallback in that case).
pkb_stale_files() {
  local project_dir="$1" meta_file
  meta_file="$(pkb_dir "$project_dir")/meta.json"
  [[ -f "$meta_file" ]] || return 0

  # The clone may be checked out on another branch, so report ref provenance
  # instead of comparing that checkout with a ref-built snapshot.
  local source_ref source_sha source_date source_stale_docs
  source_ref=$(jq -r '.sourceRef // ""' "$meta_file" 2>/dev/null)
  if [[ -n "$source_ref" && "$source_ref" != checkout:* ]]; then
    source_sha=$(jq -r '.sourceSha // "unknown"' "$meta_file" 2>/dev/null)
    source_date=$(jq -r '.sourceCommitDate // "unknown"' "$meta_file" 2>/dev/null)
    source_stale_docs=$(jq -r '(.sourceStaleDocs // []) | if type == "array" then map(select(type == "string")) | join(", ") else "" end' "$meta_file" 2>/dev/null)
    [[ -z "$source_sha" || "$source_sha" == "null" ]] && source_sha="unknown"
    [[ -z "$source_date" || "$source_date" == "null" ]] && source_date="unknown"
    if [[ -n "$source_stale_docs" ]]; then
      printf 'built from %s@%s on %s (kept from an earlier build: %s)\n' \
        "$source_ref" "${source_sha:0:7}" "$source_date" "$source_stale_docs"
    else
      printf 'built from %s@%s on %s\n' "$source_ref" "${source_sha:0:7}" "$source_date"
    fi
    return 0
  fi

  git -C "$project_dir" rev-parse HEAD >/dev/null 2>&1 || return 0

  local snap_commit snap_dirty
  snap_commit=$(jq -r '.snapshotCommit // ""' "$meta_file" 2>/dev/null)
  [[ -n "$snap_commit" ]] || return 0
  snap_dirty=$(jq -c '.snapshotDirty // {}' "$meta_file" 2>/dev/null)

  {
    git -C "$project_dir" -c core.quotepath=false diff --name-only "$snap_commit" HEAD 2>/dev/null || true
    local path hash recorded
    while IFS= read -r path; do
      [[ -z "$path" ]] && continue
      if [[ -f "$project_dir/$path" ]]; then
        hash=$(git -C "$project_dir" hash-object -- "$path" 2>/dev/null || echo "")
      else
        hash=""
      fi
      recorded=$(jq -r --arg k "$path" '.[$k] // "__absent__"' <<<"$snap_dirty")
      [[ "$hash" == "$recorded" ]] || printf '%s\n' "$path"
    done < <(_pkb_git_dirty_paths "$project_dir")
  } | sort -u
}

# ---------------------------------------------------------------------------
# Record source file mtimes for incremental change detection
# Stores mtime of key source dirs in meta.json
# ---------------------------------------------------------------------------
_pkb_record_mtimes() {
  local project_dir="$1" pkb="$2"
  local meta_file="$pkb/meta.json"
  [[ ! -f "$meta_file" ]] && return

  local mtimes="{}"
  # Record mtime of key config/source files
  for f in package.json tsconfig.json Gemfile go.mod requirements.txt \
           .eslintrc.js .eslintrc.json CLAUDE.md AGENTS.md; do
    local full_path="$project_dir/$f"
    if [[ -f "$full_path" ]]; then
      local mtime
      mtime=$(stat -c %Y "$full_path" 2>/dev/null || stat -f %m "$full_path" 2>/dev/null || echo "0")
      mtimes=$(echo "$mtimes" | jq --arg k "$f" --arg v "$mtime" '. + {($k): ($v | tonumber)}')
    fi
  done

  # Record mtime of source directories
  for d in src frontend/src backend/src app lib; do
    local full_dir="$project_dir/$d"
    if [[ -d "$full_dir" ]]; then
      local newest_mtime
      # -exec must be inside \( \) or it binds to the last -o branch only.
      newest_mtime=$(find "$full_dir" \( -name '*.ts' -o -name '*.tsx' -o -name '*.js' \
        -o -name '*.rb' -o -name '*.go' -o -name '*.py' \) \
        -exec stat "${_PKB_STAT_MTIME[@]}" {} + 2>/dev/null | sort -rn | head -1 || echo "0")
      [[ -z "$newest_mtime" ]] && newest_mtime=0
      mtimes=$(echo "$mtimes" | jq --arg k "$d" --arg v "$newest_mtime" '. + {($k): ($v | tonumber)}')
    fi
  done

  local tmp
  tmp=$(mktemp)
  jq --argjson mtimes "$mtimes" '.sourceMtimes = $mtimes' "$meta_file" > "$tmp" && mv "$tmp" "$meta_file"
}

# Check which source areas have changed since last PKB generation
# Returns: space-separated list of changed areas (e.g., "package.json src")
_pkb_check_mtimes() {
  local project_dir="$1"
  local pkb
  pkb="$(pkb_dir "$project_dir")"
  local meta_file="$pkb/meta.json"

  if [[ ! -f "$meta_file" ]] || ! jq -e '.sourceMtimes' "$meta_file" &>/dev/null; then
    echo "all"
    return
  fi

  local changed=""
  local stored_mtimes
  stored_mtimes=$(jq -c '.sourceMtimes // {}' "$meta_file")

  # Check config files
  for f in package.json tsconfig.json Gemfile go.mod requirements.txt \
           .eslintrc.js .eslintrc.json CLAUDE.md AGENTS.md; do
    local full_path="$project_dir/$f"
    if [[ -f "$full_path" ]]; then
      local current_mtime stored_mtime
      current_mtime=$(stat -c %Y "$full_path" 2>/dev/null || stat -f %m "$full_path" 2>/dev/null || echo "0")
      stored_mtime=$(echo "$stored_mtimes" | jq -r --arg k "$f" '.[$k] // 0')
      if [[ "$current_mtime" != "$stored_mtime" ]]; then
        changed="$changed $f"
      fi
    fi
  done

  # Check source directories
  for d in src frontend/src backend/src app lib; do
    local full_dir="$project_dir/$d"
    if [[ -d "$full_dir" ]]; then
      local current_mtime stored_mtime
      # -exec must be inside \( \) or it binds to the last -o branch only.
      current_mtime=$(find "$full_dir" \( -name '*.ts' -o -name '*.tsx' -o -name '*.js' \
        -o -name '*.rb' -o -name '*.go' -o -name '*.py' \) \
        -exec stat "${_PKB_STAT_MTIME[@]}" {} + 2>/dev/null | sort -rn | head -1 || echo "0")
      [[ -z "$current_mtime" ]] && current_mtime=0
      stored_mtime=$(echo "$stored_mtimes" | jq -r --arg k "$d" '.[$k] // 0')
      if [[ "$current_mtime" != "$stored_mtime" ]]; then
        changed="$changed $d"
      fi
    fi
  done

  echo "${changed# }"
}
