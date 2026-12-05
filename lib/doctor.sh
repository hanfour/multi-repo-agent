#!/usr/bin/env bash
# Environment verification: tools, databases, projects
#
# Data-returning functions (doctor_basic, doctor_databases, doctor_projects,
# doctor_security) send all human-readable log output to stderr and write only
# "pass fail [warn]" counts to stdout so callers can capture them cleanly.
#
# run_doctor is the report itself: it puts everything those functions say, and
# its own lines, on stdout, and returns 1 when any check is an error.

# A configured URL is never printed, not even in part. A credential can sit in
# the userinfo, in a path segment or in the query, and no rule on the shape of
# a URL finds all of them, so the report says that a source is a URL and stops.
# The report is read by logs and by a model through the MCP server.
#
# _doctor_is_url <value>: holds scheme:// anywhere, in any case, so leading
# whitespace or a prefix cannot send a URL down the path branch. A value
# without one is a path, and paths are still shown.
_doctor_is_url() {
  [[ "$1" =~ [A-Za-z][A-Za-z0-9+.-]*:// ]]
}

# _doctor_report_url_source <label> <source>: prints "pass" or "warn".
# mra downloads a source only when it starts with lower-case http:// or
# https:// (lib/db.sh); any other URL is one it will look for on disk and miss.
_doctor_report_url_source() {
  local label="$1" source="$2"
  if [[ "$source" == http://* || "$source" == https://* ]]; then
    log_info "$label: source is a remote URL (not shown)" "check" >&2
    echo pass
  else
    log_warn "$label: source is a URL mra does not download (not shown); only http and https sources are fetched" "check" >&2
    echo warn
  fi
}

# ---------------------------------------------------------------------------
# Level 1: Basic checks (preflight + docker daemon)
# ---------------------------------------------------------------------------

doctor_basic() {
  local pass=0 fail=0

  log_info "=== Basic Checks ===" "doctor" >&2

  local tools=("git" "docker" "jq" "gh")
  for tool in "${tools[@]}"; do
    if command -v "$tool" &>/dev/null; then
      log_success "$tool: ok" "check" >&2
      ((pass++))
    else
      log_error "$tool: not found" "check" >&2
      ((fail++))
    fi
  done

  # yq (optional — warn but don't count as failure)
  if command -v yq &>/dev/null; then
    log_success "yq: ok" "check" >&2
    ((pass++))
  else
    log_warn "yq: not found (brew install yq)" "check" >&2
  fi

  # Docker daemon
  if docker info &>/dev/null 2>&1; then
    log_success "docker daemon: running" "check" >&2
    ((pass++))
  else
    log_error "docker daemon: not running" "check" >&2
    ((fail++))
  fi

  echo "$pass $fail"
}

# ---------------------------------------------------------------------------
# Level 2: Database checks
# ---------------------------------------------------------------------------

# _doctor_db_rows <db.json>
# One US-separated row per database, in `keys[]` order:
#   name, engine, version // "latest", port, password // "mra_password"
#
# Replaces four `jq -r` forks per database with one pass (#37). `tostring` is
# load-bearing: `jq -r '.absent'` prints the literal text "null", but a bare
# null inside @tsv prints an empty string, which would silently flip every
# downstream emptiness check. tests/test_db_rows.sh pins the rendering against
# the calls this replaced.
# Fields are separated by US (\x1f), not TAB: bash treats tab as IFS
# whitespace, so `IFS=$'\t' read` COLLAPSES runs of tabs and an empty field in
# the middle -- an absent `platform`, say -- silently shifts every field after
# it. US is not IFS whitespace, so empty fields survive.
_doctor_db_rows() {
  jq -r '
    .databases | keys[] as $k | [
      $k,
      (.[$k].engine | tostring),
      ((.[$k].version // "latest") | tostring),
      (.[$k].port | tostring),
      ((.[$k].password // "mra_password") | tostring)
    ] | join("\u001f")
  ' "$1"
}

# _doctor_project_types <dep-graph.json>
# One US-separated row per project: name, type // "unknown".
#
# Built once and looked up from an associative array, replacing one jq fork per
# project inside the check loop (#37). Renders exactly what the per-project
# `jq -r '.projects[$p].type // "unknown"'` rendered, including "unknown" for a
# null or absent type, so the caller's fallback to detect_project_type triggers
# on the same inputs. A missing or unreadable graph emits nothing and succeeds.
_doctor_project_types() {
  jq -r '
    .projects // {} | keys[] as $k | [
      $k,
      ((.[$k].type // "unknown") | tostring)
    ] | join("\u001f")
  ' "$1" 2>/dev/null || true
}

doctor_databases() {
  local workspace="$1"
  local pass=0 fail=0 warn=0

  log_info "=== Database Checks ===" "doctor" >&2

  local db_json_path
  db_json_path=$(get_db_json_path "$workspace")

  if [[ ! -f "$db_json_path" ]]; then
    log_warn "db.json not found — run: mra db setup" "doctor" >&2
    echo "$pass $fail $warn"
    return 0
  fi

  local db_rows=()
  while IFS= read -r row; do
    [[ -z "$row" ]] && continue
    db_rows+=("$row")
  done < <(_doctor_db_rows "$db_json_path")

  if [[ ${#db_rows[@]} -eq 0 ]]; then
    log_warn "no databases defined in db.json" "doctor" >&2
    echo "$pass $fail $warn"
    return 0
  fi

  local db_row
  for db_row in "${db_rows[@]}"; do
    local db_name engine version password container_name
    # port is present in the row but unused here; `_` keeps the field aligned.
    IFS=$'\037' read -r db_name engine version _ password <<<"$db_row"
    container_name="mra-db-$db_name"

    # --- Container running? ---
    # Not `docker ps | grep -q`: grep leaves at the first match, and under
    # pipefail a docker still writing its list fails the pipeline, so a
    # running container was reported as stopped now and then.
    local running_containers
    running_containers=$(docker ps --format '{{.Names}}' 2>/dev/null || true)
    if grep -qx -- "$container_name" <<<"$running_containers"; then
      log_success "$db_name ($engine:$version): running" "check" >&2
      ((pass++))
    else
      log_error "$db_name ($engine:$version): not running" "check" >&2
      ((fail++))
      printf "  Offer: run 'mra db setup' to start container\n" >&2
      continue
    fi

    # --- Connectable? (test connection only, no specific DB) ---
    local connectable=false
    case "$engine" in
      mysql)
        if docker exec "$container_name" \
            mysql -uroot -p"$password" -e "SELECT 1" &>/dev/null; then
          connectable=true
        fi
        ;;
      postgres|postgresql)
        if docker exec "$container_name" \
            psql -U postgres -c "SELECT 1" &>/dev/null; then
          connectable=true
        fi
        ;;
    esac

    if $connectable; then
      log_success "$db_name: connectable" "check" >&2
      ((pass++))
    else
      log_error "$db_name: cannot connect" "check" >&2
      ((fail++))
      continue
    fi

    # --- Determine if instance uses multi-schema format ---
    # A non-empty row set IS the multi-schema signal; the separate length probe
    # it replaces was one more fork saying the same thing.
    local schema_rows=()
    while IFS= read -r schema_row; do
      [[ -z "$schema_row" ]] && continue
      schema_rows+=("$schema_row")
    done < <(_db_schema_rows "$db_json_path" "$db_name")

    if [[ ${#schema_rows[@]} -gt 0 ]]; then
      # Multi-schema format: iterate each schema
      local schema_row_item
      for schema_row_item in "${schema_rows[@]}"; do
        local schema_name schema_source
        IFS=$'\037' read -r schema_name schema_source <<<"$schema_row_item"

        # --- Tables exist in this schema? ---
        local table_count=0
        case "$engine" in
          mysql)
            table_count=$(docker exec "$container_name" \
              mysql -uroot -p"$password" -N -B -e "SHOW TABLES;" "$schema_name" 2>/dev/null \
              | wc -l | tr -d ' ' || echo "0")
            ;;
          postgres|postgresql)
            table_count=$(docker exec "$container_name" \
              psql -U postgres -t -c "\dt" "$schema_name" 2>/dev/null \
              | grep -c '|' || echo "0")
            ;;
        esac

        if [[ "$table_count" -gt 0 ]]; then
          log_success "$db_name/$schema_name: $table_count tables" "check" >&2
          ((pass++))
        else
          log_warn "$db_name/$schema_name: 0 tables (dump not imported?)" "check" >&2
          ((warn++))
        fi

        # --- Dump file exists for this schema? ---
        if [[ -n "$schema_source" && "$schema_source" != "null" ]]; then
          if _doctor_is_url "$schema_source"; then
            if [[ "$(_doctor_report_url_source "$db_name/$schema_name" "$schema_source")" == pass ]]; then
              ((pass++))
            else
              ((warn++))
            fi
          else
            local resolved_source
            if [[ "$schema_source" != /* ]]; then
              resolved_source="$workspace/$schema_source"
            else
              resolved_source="$schema_source"
            fi

            if [[ -f "$resolved_source" ]]; then
              log_success "$db_name/$schema_name: dump file exists" "check" >&2
              ((pass++))
            else
              log_warn "$db_name/$schema_name: dump file not found ($resolved_source)" "check" >&2
              ((warn++))
            fi
          fi
        fi
      done
    else
      # Backward-compatible single-DB format: check instance as single DB
      local source
      source=$(jq -r --arg n "$db_name" '.databases[$n].source // ""' "$db_json_path")

      # --- Tables exist? ---
      local table_count=0
      case "$engine" in
        mysql)
          table_count=$(docker exec "$container_name" \
            mysql -uroot -p"$password" -N -B -e "SHOW TABLES;" "$db_name" 2>/dev/null \
            | wc -l | tr -d ' ' || echo "0")
          ;;
        postgres|postgresql)
          table_count=$(docker exec "$container_name" \
            psql -U postgres -t -c "\dt" "$db_name" 2>/dev/null \
            | grep -c '|' || echo "0")
          ;;
      esac

      if [[ "$table_count" -gt 0 ]]; then
        log_success "$db_name: $table_count tables" "check" >&2
        ((pass++))
      else
        log_warn "$db_name: 0 tables (dump not imported?)" "check" >&2
        ((warn++))
      fi

      # --- Dump file exists? ---
      if [[ -n "$source" && "$source" != "null" ]]; then
        if _doctor_is_url "$source"; then
          if [[ "$(_doctor_report_url_source "$db_name" "$source")" == pass ]]; then
            ((pass++))
          else
            ((warn++))
          fi
        else
          local resolved_source
          if [[ "$source" != /* ]]; then
            resolved_source="$workspace/$source"
          else
            resolved_source="$source"
          fi

          if [[ -f "$resolved_source" ]]; then
            log_success "$db_name: dump file exists" "check" >&2
            ((pass++))
          else
            log_warn "$db_name: dump file not found ($resolved_source)" "check" >&2
            ((warn++))
          fi
        fi
      fi
    fi
  done

  echo "$pass $fail $warn"
}

# ---------------------------------------------------------------------------
# Level 3: Project checks
# ---------------------------------------------------------------------------

doctor_projects() {
  local workspace="$1"
  local filter_project="${2:-}"
  local pass=0 fail=0 warn=0

  log_info "=== Project Checks ===" "doctor" >&2

  local graph_file
  graph_file=$(get_dep_graph_path "$workspace")

  if [[ ! -f "$graph_file" ]]; then
    log_warn "dep-graph.json not found — run: mra init" "doctor" >&2
    echo "$pass $fail $warn"
    return 0
  fi

  # Build project list from repos.json (clone=true) or dep-graph fallback
  local repos_json_path
  repos_json_path=$(get_repos_json_path "$workspace")

  local projects=()
  if [[ -f "$repos_json_path" ]]; then
    while IFS= read -r name; do
      [[ -z "$name" ]] && continue
      [[ -n "$filter_project" && "$name" != "$filter_project" ]] && continue
      projects+=("$name")
    done < <(jq -r '.repos[] | select(.clone == true) | .name' "$repos_json_path")
  else
    while IFS= read -r name; do
      [[ -z "$name" ]] && continue
      [[ -n "$filter_project" && "$name" != "$filter_project" ]] && continue
      projects+=("$name")
    done < <(jq -r '.projects | keys[]' "$graph_file")
  fi

  if [[ ${#projects[@]} -eq 0 ]]; then
    log_warn "no projects to check" "doctor" >&2
    echo "$pass $fail $warn"
    return 0
  fi

  # Project types in one pass, then looked up per project.
  local -A _doctor_proj_types=()
  local _pt_name _pt_type
  while IFS=$'\037' read -r _pt_name _pt_type; do
    [[ -z "$_pt_name" ]] && continue
    _doctor_proj_types["$_pt_name"]="$_pt_type"
  done < <(_doctor_project_types "$graph_file")

  for proj in "${projects[@]}"; do
    local proj_dir="$workspace/$proj"

    # --- Directory exists? ---
    if [[ -d "$proj_dir" ]]; then
      log_success "$proj: directory exists" "check" >&2
      ((pass++))
    else
      log_error "$proj: directory not found ($proj_dir)" "check" >&2
      ((fail++))
      continue
    fi

    # Determine project type — looked up from the map built once above.
    local proj_type="${_doctor_proj_types[$proj]:-unknown}"
    if [[ -z "$proj_type" || "$proj_type" == "null" ]]; then
      proj_type=$(detect_project_type "$proj_dir")
    fi

    # Type-specific checks (report only, do not fix)
    case "$proj_type" in
      rails-api)
        # Check if docker-compose.yml exists
        if [[ ! -f "$proj_dir/docker-compose.yml" ]]; then
          log_warn "$proj: docker-compose.yml missing (cannot run Docker checks)" "check" >&2
          ((warn++))
        else
          local service_name
          service_name=$(docker compose -f "$proj_dir/docker-compose.yml" config --services 2>/dev/null | head -1)
          if [[ -z "$service_name" ]]; then
            log_warn "$proj: no service found in docker-compose.yml" "check" >&2
            ((warn++))
          else
            # Bundle check
            if docker compose -f "$proj_dir/docker-compose.yml" run --rm \
                "$service_name" bundle check &>/dev/null 2>&1; then
              log_success "$proj: bundle check ok" "check" >&2
              ((pass++))
            else
              log_warn "$proj: bundle check failed (gems may need installing)" "check" >&2
              ((warn++))
            fi

            # db:migrate:status — only if ActiveRecord is enabled
            local has_activerecord=true
            if grep -q '# *require.*active_record' "$proj_dir/config/application.rb" 2>/dev/null; then
              has_activerecord=false
            fi

            if [[ "$has_activerecord" == "true" ]]; then
              if docker compose -f "$proj_dir/docker-compose.yml" run --rm \
                  "$service_name" bundle exec rake db:migrate:status &>/dev/null 2>&1; then
                log_success "$proj: db:migrate:status ok" "check" >&2
                ((pass++))
              else
                log_warn "$proj: db:migrate:status failed (pending migrations or config issue?)" "check" >&2
                ((warn++))
              fi
            else
              log_info "$proj: no ActiveRecord — skipping db:migrate:status" "check" >&2
            fi
          fi
        fi
        ;;

      node-frontend|node-backend|nextjs)
        if [[ -d "$proj_dir/node_modules" ]]; then
          log_success "$proj: node_modules exists" "check" >&2
          ((pass++))
        else
          log_warn "$proj: node_modules missing (run npm/pnpm install)" "check" >&2
          ((warn++))
        fi
        ;;

      go-service)
        if (cd "$proj_dir" && go build ./... &>/dev/null 2>&1); then
          log_success "$proj: go build ok" "check" >&2
          ((pass++))
        else
          log_warn "$proj: go build failed" "check" >&2
          ((warn++))
        fi
        ;;

      python-service)
        if (cd "$proj_dir" && pip check &>/dev/null 2>&1); then
          log_success "$proj: pip check ok" "check" >&2
          ((pass++))
        else
          log_warn "$proj: pip check failed (dependencies missing?)" "check" >&2
          ((warn++))
        fi
        ;;

      *)
        log_info "$proj: type '$proj_type' — no specific checks" "check" >&2
        ;;
    esac
  done

  echo "$pass $fail $warn"
}

# ---------------------------------------------------------------------------
# Main entry: run all 3 levels
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Level 4: Security audit (TM-002/004/005/008/010 detection ideas)
#
# Surfaces operator-actionable findings that the threat model's
# "Detection ideas" column called for but that aren't fired by the
# individual controls themselves: e.g. "MCP is in open mode" is not
# an error at MCP startup (it's an opt-in), but doctor should warn
# the operator that they are running with a relaxed default.
# ---------------------------------------------------------------------------

doctor_security() {
  local workspace="$1"
  local pass=0 fail=0 warn=0

  log_info "=== Security Audit ===" "doctor" >&2

  # TM-002: MCP allowlist posture.
  if [[ -n "${MRA_ALLOWED_WORKSPACES:-}" ]]; then
    log_success "MCP allowlist: configured ($MRA_ALLOWED_WORKSPACES)" "security" >&2
    ((pass++)) || true
  elif [[ "${MRA_MCP_OPEN_MODE:-}" == "1" ]]; then
    log_warn "MCP open mode: MRA_MCP_OPEN_MODE=1 with no MRA_ALLOWED_WORKSPACES; any caller can pass any workspace path (TM-002)" "security" >&2
    ((warn++)) || true
  else
    log_info "MCP allowlist: unset (deny-by-default; MCP tool calls will be rejected until MRA_ALLOWED_WORKSPACES is set)" "security" >&2
    ((pass++)) || true
  fi

  # TM-008: remote federation subscriptions.
  local subs_file="$workspace/.collab/contracts/subscriptions.json"
  if [[ -f "$subs_file" ]]; then
    local remote_subs
    remote_subs=$(jq -r '[.[] | select(.url | test("^[a-z][a-z0-9+.-]*://"; "i"))] | length' "$subs_file" 2>/dev/null || echo 0)
    if [[ "$remote_subs" -gt 0 ]]; then
      log_warn "federation subscriptions: $remote_subs remote URL(s); verify each is intentional (TM-008)" "security" >&2
      ((warn++)) || true
    fi
  fi

  # TM-008: remote notify webhooks.
  local notify_file="$workspace/.collab/notify.json"
  if [[ -f "$notify_file" ]]; then
    local enabled_webhooks
    enabled_webhooks=$(jq -r '[.webhooks // [] | .[] | select(.enabled == true and (.url | test("^[a-z][a-z0-9+.-]*://"; "i")))] | length' "$notify_file" 2>/dev/null || echo 0)
    if [[ "$enabled_webhooks" -gt 0 ]]; then
      log_warn "notify webhooks: $enabled_webhooks enabled remote URL(s); messages leave the host (TM-008)" "security" >&2
      ((warn++)) || true
    fi
  fi

  # TM-004: remote DB dump sources.
  local db_file="$workspace/.collab/db.json"
  if [[ -f "$db_file" ]]; then
    local remote_dumps
    remote_dumps=$(jq -r '
      [.databases // {} |
       to_entries[] |
       .value as $db |
       ((($db.schemas // {}) | to_entries[] | .value.source) // $db.source // "") |
       select(test("^[a-z][a-z0-9+.-]*://"; "i"))
      ] | length
    ' "$db_file" 2>/dev/null || echo 0)
    if [[ "$remote_dumps" -gt 0 ]]; then
      log_warn "db.json: $remote_dumps remote dump source(s); first import will pull over HTTPS (TM-004)" "security" >&2
      ((warn++)) || true
    fi
  fi

  # TM-005: trusted Docker projects list.
  local trust_file="$workspace/.collab/trusted-projects.json"
  if [[ -f "$trust_file" ]]; then
    local trusted_projects
    trusted_projects=$(jq -r '.trusted // [] | join(", ")' "$trust_file" 2>/dev/null)
    if [[ -n "$trusted_projects" && "$trusted_projects" != "null" ]]; then
      log_info "trusted Docker projects: $trusted_projects (TM-005)" "security" >&2
      ((pass++)) || true
    fi
  fi

  # TM-010: MRA install dir world-writable. A world-writable MRA_DIR
  # means anyone on the host can rewrite the dispatch scripts that
  # `mra` calls into.
  if [[ -n "${MRA_DIR:-}" && -d "$MRA_DIR" ]]; then
    local perms
    perms=$(stat -c '%a' "$MRA_DIR" 2>/dev/null || stat -f '%Lp' "$MRA_DIR" 2>/dev/null || echo "")
    if [[ -n "$perms" && "${perms: -1}" =~ [2367] ]]; then
      log_warn "MRA_DIR ($MRA_DIR) is world-writable (mode $perms); anyone on the host can rewrite mra scripts (TM-010)" "security" >&2
      ((warn++)) || true
    fi
  fi

  # Recent security events from the JSONL audit log. We summarise by
  # category/action so the operator sees "5 url-policy rejects today"
  # without scrolling through individual lines.
  local sec_log="$workspace/.collab/logs/security.log"
  if [[ -f "$sec_log" && -s "$sec_log" ]]; then
    local since
    since=$(date -u -v-7d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '7 days ago' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "")
    local summary
    if [[ -n "$since" ]]; then
      summary=$(jq -sr --arg since "$since" '
        [.[] | select(.ts >= $since)] |
        group_by(.category + "|" + .action) |
        map({key: (.[0].category + "/" + .[0].action), count: length}) |
        sort_by(.key)[] |
        "  " + .key + ": " + (.count | tostring)
      ' "$sec_log" 2>/dev/null)
    else
      summary=""
    fi
    if [[ -n "$summary" ]]; then
      log_info "recent security events (last 7d) in .collab/logs/security.log:" "security" >&2
      printf '%s\n' "$summary" >&2
      ((pass++)) || true
    fi
  fi

  echo "$pass $fail $warn"
}

# Warn if the issue-create gate could be bypassed by a tool allowlist.
# Advisory (issue #23): report codegraph presence and per-project index
# coverage so operators can see where symbol-level context is available.
_doctor_check_structural() {
  local workspace="$1"
  command -v "${MRA_CODEGRAPH_BIN:-codegraph}" >/dev/null 2>&1 || return 0
  local graph_file="$workspace/.collab/dep-graph.json"
  [[ -f "$graph_file" ]] || return 0
  local total=0 indexed=0 project
  while IFS= read -r project; do
    [[ -z "$project" ]] && continue
    total=$((total + 1))
    [[ -d "$workspace/$project/.codegraph" ]] && indexed=$((indexed + 1))
  done < <(jq -r '.projects | keys[]' "$graph_file" 2>/dev/null)
  log_info "structural: codegraph CLI present — $indexed/$total projects indexed (.codegraph/); unindexed ones can run 'codegraph init'" "doctor"
}

_doctor_check_prd_allowlist() {
  local f hit=""
  for f in "$HOME/.claude/settings.json" ".claude/settings.json"; do
    [[ -f "$f" ]] || continue
    grep -qE '"(Bash\(gh|Bash\(mra|prd-issues)' "$f" 2>/dev/null && hit="$f"
  done
  if [[ -n "$hit" ]]; then
    log_warn "doctor: '$hit' allowlists gh/mra/prd-issues — this can bypass the human gate on 'mra prd-issues'. Remove it so issue creation always prompts." "doctor"
  fi
}

run_doctor() {
  _run_doctor_report "$@" 2>&1
}

# _doctor_level <function> [args...]: print the level's counts.
# The level functions report on stderr because their stdout is the counts the
# caller captures. fd 3 is the stdout of whoever called this, and `2>&3` puts
# the report there. `3>&-` then closes it for the function, and callers open
# it only around the capture (`{ ...; } 3>&1`), so no command a check starts
# inherits it: a process left running would otherwise hold a captured report
# open and `$(run_doctor ...)` would wait for it.
_doctor_level() {
  "$@" 2>&3 3>&-
}

_run_doctor_report() {
  local workspace="$1"
  local filter_project="${2:-}"

  local total_pass=0 total_fail=0 total_warn=0

  # Level 1: Basic
  local basic_result
  { basic_result=$(_doctor_level doctor_basic); } 3>&1
  local basic_pass basic_fail
  basic_pass=$(echo "$basic_result" | awk '{print $1}')
  basic_fail=$(echo "$basic_result" | awk '{print $2}')
  ((total_pass += basic_pass)) || true
  ((total_fail += basic_fail)) || true

  # Level 1.5: schema validation for .collab/*.json
  log_info "=== Schema Checks ===" "doctor"
  if validate_collab_files "$workspace"; then
    log_success ".collab/*.json: structure ok" "doctor"
    ((total_pass++)) || true
  else
    log_error ".collab/*.json: schema validation failed" "doctor"
    ((total_fail++)) || true
  fi

  # Level 2: Databases
  local db_result
  { db_result=$(_doctor_level doctor_databases "$workspace"); } 3>&1
  local db_pass db_fail db_warn
  db_pass=$(echo "$db_result" | awk '{print $1}')
  db_fail=$(echo "$db_result" | awk '{print $2}')
  db_warn=$(echo "$db_result" | awk '{print $3}')
  ((total_pass += db_pass)) || true
  ((total_fail += db_fail)) || true
  ((total_warn += db_warn)) || true

  # Level 3: Projects
  local proj_result
  { proj_result=$(_doctor_level doctor_projects "$workspace" "$filter_project"); } 3>&1
  local proj_pass proj_fail proj_warn
  proj_pass=$(echo "$proj_result" | awk '{print $1}')
  proj_fail=$(echo "$proj_result" | awk '{print $2}')
  proj_warn=$(echo "$proj_result" | awk '{print $3}')
  ((total_pass += proj_pass)) || true
  ((total_fail += proj_fail)) || true
  ((total_warn += proj_warn)) || true

  # Level 4: Security audit (TM detection ideas)
  local sec_result
  { sec_result=$(_doctor_level doctor_security "$workspace"); } 3>&1
  local sec_pass sec_fail sec_warn
  sec_pass=$(echo "$sec_result" | awk '{print $1}')
  sec_fail=$(echo "$sec_result" | awk '{print $2}')
  sec_warn=$(echo "$sec_result" | awk '{print $3}')
  ((total_pass += sec_pass)) || true
  ((total_fail += sec_fail)) || true
  ((total_warn += sec_warn)) || true

  # PRD allowlist gate check (does not affect pass/fail counts — advisory only)
  _doctor_check_prd_allowlist

  # Structural layer visibility (issue #23) — advisory only: the layer is
  # optional, so absence is never a finding.
  _doctor_check_structural "$workspace"

  # Summary
  log_info "=== Summary ===" "doctor"
  if [[ $total_fail -eq 0 && $total_warn -eq 0 ]]; then
    log_success "$total_pass passed, $total_warn warnings, $total_fail errors" "doctor"
  elif [[ $total_fail -gt 0 ]]; then
    log_error "$total_pass passed, $total_warn warnings, $total_fail errors" "doctor"
  else
    log_warn "$total_pass passed, $total_warn warnings, $total_fail errors" "doctor"
  fi

  [[ $total_fail -eq 0 ]]
}
